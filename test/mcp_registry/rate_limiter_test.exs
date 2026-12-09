defmodule McpRegistry.RateLimiterTest do
  # DataCase, not ExUnit.Case: the counters live in Postgres now, so that every
  # instance of the release shares them.
  use McpRegistry.DataCase, async: true

  alias McpRegistry.RateLimiter
  alias McpRegistry.RateLimiter.Counter

  test "allows up to the limit per window, then reports when to retry" do
    key = {:test, make_ref()}
    assert :ok = RateLimiter.hit(key, 2, 3600)
    assert :ok = RateLimiter.hit(key, 2, 3600)
    assert {:error, retry_after} = RateLimiter.hit(key, 2, 3600)
    assert retry_after in 1..3600
    assert :ok = RateLimiter.hit({:test, make_ref()}, 2, 3600)
  end

  test "the count is a row, not process memory, so every instance shares it" do
    key = {:test, make_ref()}
    assert :ok = RateLimiter.hit(key, 5, 3600)
    assert :ok = RateLimiter.hit(key, 5, 3600)

    # This is the whole point of the change: a second instance behind the load
    # balancer reads this row, so it starts from 2 rather than from 0. While the
    # counters were in a local ETS table it saw its own, and the caller got the
    # limit once per instance.
    assert Repo.one(from c in Counter, where: c.key == ^inspect(key), select: c.count) == 2
  end

  test "separate window lengths of the same key count independently" do
    key = {:test, make_ref()}
    assert :ok = RateLimiter.hit(key, 1, 3600)
    assert {:error, _} = RateLimiter.hit(key, 1, 3600)
    # A different window length is a different counter.
    assert :ok = RateLimiter.hit(key, 1, 60)
  end

  test "a key given as a plain string is stored verbatim" do
    key = "ip:198.51.100.7"
    assert :ok = RateLimiter.hit(key, 1, 3600)
    assert Repo.one(from c in Counter, where: c.key == ^key, select: c.count) == 1
  end

  test "the sweep removes expired windows and leaves live ones" do
    live = {:test, make_ref()}
    assert :ok = RateLimiter.hit(live, 5, 3600)

    expired = inspect({:test, make_ref()})

    Repo.insert_all(Counter, [
      %{key: expired, window: 0, count: 3, expires_at: System.system_time(:second) - 60}
    ])

    # Called directly rather than by messaging the application's own limiter
    # process: that process is shared, and these tests are async.
    assert {:noreply, nil} = RateLimiter.handle_info(:sweep, nil)

    assert Repo.one(from c in Counter, where: c.key == ^expired, select: c.count) == nil
    assert Repo.one(from c in Counter, where: c.key == ^inspect(live), select: c.count) == 1
  end
end
