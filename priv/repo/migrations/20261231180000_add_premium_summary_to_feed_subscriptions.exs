defmodule Toscanini.Repo.Migrations.AddPremiumSummaryToFeedSubscriptions do
  use Ecto.Migration

  # Flag por-feed: quando true, o resumo dos episódios novos usa a cadeia do caso
  # podcast/episode-premium em vez da podcast/episode.
  def change do
    alter table(:feed_subscriptions) do
      add :premium_summary, :boolean, null: false, default: false
    end
  end
end
