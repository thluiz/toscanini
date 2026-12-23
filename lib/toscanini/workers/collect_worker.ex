defmodule Toscanini.Workers.CollectWorker do
  use Oban.Worker, queue: :collectors, max_attempts: 3

  require Logger
  alias Toscanini.{Repo, Pipeline, Pipelines, Pipeline.Dispatcher, EpisodeSlug}
  alias Toscanini.Clients.GossipGate

  # Backoff longo para falhas transientes: a API PocketCasts sem o episódio no
  # feed ({:transient_feed, msg}) e o YouTube pedindo para diminuir o ritmo
  # ({:throttled, msg}: verificação anti-robô, 429). Em vez de re-tentar em
  # segundos, ou bloquear o worker com Process.sleep (o que seguraria um
  # slot da fila :collectors), reagenda um NOVO job com schedule_in. O job actual
  # termina com :ok e liberta o slot na hora; a fila continua a coletar outros
  # episódios. 1ª nova tentativa em 30min, 2ª em 1h, depois falha de vez.
  @feed_retry_delays [1800, 3600]

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"pipeline_id" => pid} = args} = job) do
    pipeline   = Repo.get!(Pipeline, pid)
    collector  = Pipelines.collector(pipeline.collector)
    params     = Pipeline.get_params(pipeline)
    feed_retry = Map.get(args, "feed_retry", 0)

    # O slug é reservado ANTES do download: numa colisão nada do outro episódio é
    # sobrescrito, e uma duplicata não baixa o áudio de novo.
    result =
      with {:ok, meta} <- collector.metadata(params["url"]),
           {:ok, info} <- claim_slug(meta, pipeline, params) do
        save_slug(pipeline, info, meta)
        collector.collect(%{meta | slug: info["slug"]}, params["url"])
      end

    case result do
      {:ok, collected} ->
        Pipeline |> Repo.get!(pid) |> Pipeline.save_result("collect", collected)
        Dispatcher.advance(pid)
        :ok

      {:duplicate, slug, existing_id} ->
        Pipeline.mark_duplicate(pipeline, existing_id, slug)
        :ok

      # Falha transitória conhecida: lista de episódios do PocketCasts truncada/em
      # cache, ou YouTube pedindo para diminuir o ritmo. Reagenda (30min, depois
      # 1h) sem segurar a fila.
      {:error, {kind, msg}} when kind in [:transient_feed, :throttled] ->
        case Enum.at(@feed_retry_delays, feed_retry) do
          nil ->
            # Esgotou as re-tentativas longas → falha definitiva (notifica).
            Pipeline.fail(pipeline, msg)
            {:error, msg}

          delay ->
            Logger.info(
              "[CollectWorker] #{pid}: #{kind}, reagendando colecta em #{delay}s (tentativa longa #{feed_retry + 1}/#{length(@feed_retry_delays)})"
            )

            mark_retrying(pipeline, msg)

            __MODULE__.new(
              %{"pipeline_id" => pid, "feed_retry" => feed_retry + 1},
              schedule_in: delay,
              max_attempts: 1
            )
            |> Oban.insert!()

            :ok
        end

      # Falha genérica (ex.: 403 do YouTube). Só marca falha definitiva (e
      # portanto só notifica) na última tentativa do Oban. Nas intermediárias
      # fica em "retrying" e deixa o Oban re-tentar em silêncio.
      {:error, reason} ->
        if job.attempt >= job.max_attempts do
          Pipeline.fail(pipeline, reason)
        else
          Logger.warning(
            "[CollectWorker] #{pid}: tentativa #{job.attempt}/#{job.max_attempts} falhou, re-tentando: #{String.slice(to_string(reason), 0, 160)}"
          )

          mark_retrying(pipeline, reason)
        end

        {:error, reason}
    end
  end

  defp claim_slug(meta, pipeline, params) do
    EpisodeSlug.claim(meta, pipeline.id,
      slug: params["slug"],
      force: params["force_retranscribe"] == true
    )
  end

  # Grava o slug e, na primeira vez que ele sai diferente do pedido, avisa no Telegram.
  # É o único aviso de quem envia e não consulta depois (scripts, assinaturas).
  defp save_slug(pipeline, info, meta) do
    notified? = get_in(Pipeline.get_results(pipeline), ["slug", "notified"]) == true
    notify? = info["slug_adjusted"] and not notified?

    Pipeline.save_result(pipeline, "slug", Map.put(info, "notified", notified? or notify?))
    if notify?, do: GossipGate.send(slug_message(info, meta), "HTML")
    :ok
  end

  @doc false
  def slug_message(info, meta) do
    """
    <b>ℹ️ Toscanini — slug trocado</b>

    <b>Episódio:</b> #{html_escape(meta.title)}
    <b>Slug:</b> <code>#{info["slug"]}</code>
    <b>Motivo:</b> <code>#{info["slug_wanted"]}</code> já é de outro episódio (<code>#{html_escape(info["slug_conflict_with"])}</code>)

    O episódio segue em processamento.
    """
    |> String.trim()
  end

  defp html_escape(str) do
    str
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end

  # Marca o pipeline como "retrying" enquanto espera a re-tentativa longa, para
  # não aparecer como "failed" no dashboard durante a janela de backoff.
  defp mark_retrying(pipeline, msg) do
    pipeline
    |> Pipeline.changeset(%{status: "retrying", error: msg})
    |> Repo.update!()
  end
end
