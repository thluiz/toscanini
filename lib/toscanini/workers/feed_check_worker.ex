defmodule Toscanini.Workers.FeedCheckWorker do
  @moduledoc """
  Checa UMA assinatura por episódios novos (via `Feeds.check/1`). Enfileirado
  pelo `FeedSweepWorker` ou por `POST /subscriptions/:id/check`.

  Uma tentativa só (`max_attempts: 1`). Um check que falha não é re-tentado em
  segundos: o `last_checked_at` fica intacto, o feed segue devido e o próximo
  sweep tenta de novo. As 3 tentativas rápidas do Oban batiam no mesmo host que
  acabara de responder 503 (96 checks do YouTube descartados assim em 10 dias até
  2026-12-20), e cada descarte virava um aviso no Telegram.

  O job termina `:ok` mesmo com o check falho, para o `ObanNotifier` não avisar a
  cada 503 passageiro. Quem avisa é este worker, por feed, pelo contador
  `consecutive_failures` que `Feeds.check/2` mantém (ver `notification/2`): uma
  vez ao chegar a `@alert_after` falhas seguidas, e outra quando o feed volta.
  """
  use Oban.Worker, queue: :feeds, max_attempts: 1

  require Logger
  alias Toscanini.Feeds
  alias Toscanini.Clients.GossipGate

  @alert_after 3

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"subscription_id" => id}}) do
    case Feeds.get_subscription(id) do
      nil ->
        Logger.warning("[FeedCheck] assinatura #{id} não encontrada — ignorando")
        :ok

      sub ->
        result = Feeds.check(sub)

        case notification(sub.consecutive_failures || 0, result) do
          :none -> :ok
          msg -> notify(sub, msg)
        end

        :ok
    end
  end

  @doc """
  Decide o aviso a partir das falhas seguidas ANTES deste check e do resultado
  dele: `{:failing, n, reason}` quando este check é a `@alert_after`-ésima falha
  seguida (só nessa, não a cada uma depois), `{:recovered, n}` quando o feed volta
  depois de ter avisado (`n` = falhas acumuladas), `:none` no resto.
  """
  def notification(prev, {:error, reason}) when prev + 1 == @alert_after, do: {:failing, prev + 1, reason}
  def notification(_prev, {:error, _}), do: :none
  def notification(prev, {:ok, _}) when prev >= @alert_after, do: {:recovered, prev}
  def notification(_prev, _), do: :none

  defp notify(sub, msg) do
    text =
      case msg do
        {:failing, n, reason} ->
          """
          <b>⚠️ Toscanini — feed sem resposta</b>

          <b>Feed:</b> #{html_escape(sub.title || sub.feed_ref)} (#{sub.source})
          <b>Falhas seguidas:</b> #{n} (sigo tentando a cada sweep; aviso de novo quando voltar)

          <b>Erro:</b>
          <pre>#{html_escape(reason |> inspect() |> String.slice(0, 400))}</pre>
          """

        {:recovered, n} ->
          "<b>✅ Toscanini — feed voltou</b>\n\n<b>Feed:</b> #{html_escape(sub.title || sub.feed_ref)} (#{sub.source}), depois de #{n} falhas seguidas"
      end

    case GossipGate.send(String.trim(text), "HTML") do
      :ok -> :ok
      {:error, e} -> Logger.warning("[FeedCheck] falha ao notificar GossipGate: #{inspect(e)}")
    end
  end

  defp html_escape(str) do
    str
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
