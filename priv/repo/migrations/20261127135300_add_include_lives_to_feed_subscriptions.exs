defmodule Toscanini.Repo.Migrations.AddIncludeLivesToFeedSubscriptions do
  use Ecto.Migration

  # Flag por-feed (só faz efeito em source "youtube"): quando true, o feed lê também a
  # playlist de lives (UULV) e a gravação entra depois que a live acaba. Default false:
  # as assinaturas que já existem mantêm o comportamento anterior (só vídeos longos).
  def change do
    alter table(:feed_subscriptions) do
      add :include_lives, :boolean, null: false, default: false
    end
  end
end
