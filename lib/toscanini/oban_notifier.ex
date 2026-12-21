defmodule Toscanini.ObanNotifier do
  require Logger

  alias Toscanini.{Repo, Pipeline}
  alias Toscanini.Workers.BatchAdvanceWorker

  def attach do
    :telemetry.attach_many(
      "toscanini-oban-notifier",
      [
        [:oban, :job, :stop],
        [:oban, :job, :exception]
      ],
      &__MODULE__.handle_event/4,
      nil
    )
  end

  # Job descartado (esgotou tentativas)
  def handle_event([:oban, :job, :stop], _measurements, %{state: :discard, job: job}, _config) do
    safe_close_pipeline(job, last_error_text(job))
    notify_failure(job, "descartado (esgotou tentativas)")
    check_batch_on_failure(job)
  end

  # Exceção ou {:error, _} num job. O Oban emite :exception a cada tentativa
  # que falha; só a última vira aviso no Telegram (as anteriores são retry
  # normal e só poluíam o canal com "1/3", "2/3").
  def handle_event([:oban, :job, :exception], _measurements, %{job: job, reason: reason}, _config) do
    if last_attempt?(job) do
      error_text = Exception.format(:error, reason) |> String.slice(0, 400)
      safe_close_pipeline(job, error_text)
      notify_failure(job, "excepção: #{error_text}")
      check_batch_on_failure(job)
    end
  end

  def handle_event(_, _, _, _), do: :ok

  @doc false
  def last_attempt?(%{attempt: attempt, max_attempts: max}), do: attempt >= max

  @open_statuses ~w(running retrying)

  @doc """
  Fecha como `failed` o pipeline de um job que esgotou as tentativas.

  O Oban descarta o job, mas o pipeline é outro registro: sem isto ele ficava
  `running` para sempre na etapa do job (caso real: 61fc8f59, 2026-12-04, o
  TranscribeWorker devolveu `{:error, _}` três vezes e o pipeline ficou como
  transcribe "em processo" no `/status` por duas semanas). Só mexe em pipeline
  ainda aberto (`running`/`retrying`): se o worker já chamou `Pipeline.fail/2`,
  se o pipeline estacionou ou terminou, não faz nada. O lote continua sendo
  avançado por `check_batch_on_failure/1`, como antes.
  """
  def close_pipeline(job, error_text) do
    with pipeline_id when is_binary(pipeline_id) <- Map.get(job.args, "pipeline_id"),
         %Pipeline{status: status} = pipeline when status in @open_statuses <-
           Repo.get(Pipeline, pipeline_id) do
      worker = job.worker |> to_string() |> String.split(".") |> List.last()

      reason =
        "#{worker}: #{error_text} (job #{job.id} esgotou #{job.attempt}/#{job.max_attempts} tentativas)"

      pipeline |> Pipeline.changeset(%{status: "failed", error: reason}) |> Repo.update!()
      :closed
    else
      _ -> :noop
    end
  end

  # Handler de telemetria que levanta exceção é desligado pelo :telemetry, e
  # com ele iriam os avisos de falha: o fechamento nunca pode derrubá-lo.
  defp safe_close_pipeline(job, error_text) do
    close_pipeline(job, error_text)
  rescue
    e -> Logger.warning("ObanNotifier: falha ao fechar pipeline do job #{job.id}: #{Exception.message(e)}")
  end

  defp last_error_text(job) do
    case List.last(job.errors) do
      nil -> "(sem detalhes)"
      err -> Map.get(err, "error", inspect(err)) |> String.slice(0, 400)
    end
  end

  defp notify_failure(job, reason_label) do
    last_error =
      case List.last(job.errors) do
        nil -> "(sem detalhes)"
        err -> Map.get(err, "error", inspect(err)) |> String.slice(0, 600)
      end

    pipeline_id = Map.get(job.args, "pipeline_id", "—")

    msg = """
    <b>❌ Toscanini — falha no pipeline</b>

    <b>Pipeline:</b> <code>#{pipeline_id}</code>
    <b>Worker:</b> <code>#{job.worker}</code>
    <b>Tentativas:</b> #{job.attempt}/#{job.max_attempts}
    <b>Estado:</b> #{reason_label}

    <b>Erro:</b>
    <pre>#{html_escape(last_error)}</pre>
    """

    case Toscanini.Clients.GossipGate.send(String.trim(msg), "HTML") do
      :ok -> :ok
      {:error, e} -> Logger.warning("ObanNotifier: falha ao notificar GossipGate: #{inspect(e)}")
    end
  end

  # Se o job falhou e pertence a um batch, avança o batch mesmo em falha
  defp check_batch_on_failure(job) do
    with pipeline_id when not is_nil(pipeline_id) <- Map.get(job.args, "pipeline_id"),
         pipeline when not is_nil(pipeline) <- Repo.get(Pipeline, pipeline_id),
         params = Pipeline.get_params(pipeline),
         batch_id when not is_nil(batch_id) <- params["batch_id"],
         item_id when not is_nil(item_id) <- params["batch_item_id"] do
      last_error =
        case List.last(job.errors) do
          nil -> nil
          err -> Map.get(err, "error", inspect(err)) |> String.slice(0, 300)
        end

      BatchAdvanceWorker.new(%{
        "batch_id"      => batch_id,
        "batch_item_id" => item_id,
        "result"        => "error",
        "error"         => last_error
      })
      |> Oban.insert!()
    else
      _ -> :ok
    end
  end

  defp html_escape(str) do
    str
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
  end
end
