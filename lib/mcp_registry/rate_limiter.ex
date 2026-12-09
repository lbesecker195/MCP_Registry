defmodule McpRegistry.RateLimiter do
  @moduledoc """
  Fixed-window counters held in Postgres, so every instance of the release
  shares them.

  They used to live in a local ETS table, which was correct while the registry
  ran as a single node. It no longer does: two instances sit behind the nginx
  upstream, each kept counters of its own, and an anonymous caller got the
  whole limit once per instance. Counters also reset whenever an instance
  restarted, which rolling restarts made routine.

  Each call is one `INSERT ... ON CONFLICT DO UPDATE` that returns the
  post-increment count, so counting stays atomic without taking a lock. The
  only caller throttles anonymous submissions at ten per IP per hour, so a
  round trip per call costs nothing worth saving.

  A database failure raises rather than failing open. The callers all write to
  the same database immediately afterwards, so there is no case where letting
  the request through would succeed anyway.
  """
  use GenServer

  import Ecto.Query

  alias McpRegistry.RateLimiter.Counter
  alias McpRegistry.Repo

  @sweep_every :timer.minutes(5)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Records one hit for `key` in the current window. Returns `:ok` while the
  count is within `limit`, otherwise `{:error, seconds_until_the_window_resets}`.
  """
  def hit(key, limit, window_seconds) when limit > 0 and window_seconds > 0 do
    now = System.system_time(:second)
    window = div(now, window_seconds)
    resets_at = (window + 1) * window_seconds

    row = %{
      key: encode_key(key),
      window: window,
      count: 1,
      expires_at: resets_at
    }

    {1, [%{count: count}]} =
      Repo.insert_all(Counter, [row],
        on_conflict: [inc: [count: 1]],
        conflict_target: [:key, :window],
        returning: [:count]
      )

    if count <= limit, do: :ok, else: {:error, max(resets_at - now, 1)}
  end

  # Keys are arbitrary terms, so they are stored as their inspected form: it is
  # stable for the tuples of atoms and strings callers actually pass, and it
  # stays readable in the table. The limits are short-lived, so a change in
  # formatting between releases would at worst start a fresh window.
  defp encode_key(key) when is_binary(key), do: key
  defp encode_key(key), do: inspect(key, limit: :infinity, printable_limit: :infinity)

  @impl true
  def init(_opts) do
    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    now = System.system_time(:second)
    # Idempotent, so it does not matter that every instance sweeps.
    Repo.delete_all(from c in Counter, where: c.expires_at < ^now)
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_every)
end
