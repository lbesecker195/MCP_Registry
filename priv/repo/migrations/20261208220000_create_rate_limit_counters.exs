defmodule McpRegistry.Repo.Migrations.CreateRateLimitCounters do
  use Ecto.Migration

  def change do
    create table(:rate_limit_counters, primary_key: false) do
      add :key, :text, null: false
      add :window, :bigint, null: false
      add :count, :integer, null: false, default: 0
      add :expires_at, :bigint, null: false
    end

    # The upsert in McpRegistry.RateLimiter conflicts on this pair, so it has
    # to be unique for ON CONFLICT to have a target.
    create unique_index(:rate_limit_counters, [:key, :window])

    # The periodic sweep deletes by expiry.
    create index(:rate_limit_counters, [:expires_at])
  end
end
