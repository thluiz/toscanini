defmodule Toscanini.Repo.Migrations.AddConsecutiveFailuresToFeedSubscriptions do
  use Ecto.Migration

  # Checks seguidos que falharam (zera no primeiro que dá certo). O FeedCheckWorker
  # não re-tenta em segundos: a falha espera o próximo sweep, e o aviso no Telegram
  # só sai quando o mesmo feed acumula falhas seguidas, não a cada 503 passageiro.
  def change do
    alter table(:feed_subscriptions) do
      add :consecutive_failures, :integer, null: false, default: 0
    end
  end
end
