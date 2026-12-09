defmodule McpRegistry.RateLimiter.Counter do
  @moduledoc """
  One fixed-window counter, shared by every instance of the release.

  `key` is the inspected form of the caller's key, `window` is the window index
  (`div(unix_seconds, window_seconds)`), and `expires_at` is the unix second the
  window ends, which the periodic sweep in `McpRegistry.RateLimiter` deletes by.
  """
  use Ecto.Schema

  @primary_key false
  schema "rate_limit_counters" do
    field :key, :string
    field :window, :integer
    field :count, :integer
    field :expires_at, :integer
  end
end
