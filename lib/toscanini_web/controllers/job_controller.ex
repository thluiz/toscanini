defmodule ToscaniniWeb.JobController do
  use ToscaniniWeb, :controller
  alias Toscanini.{Repo, Pipeline, Pipelines, Pipeline.Dispatcher, EpisodeSlug, SummaryModel}
  import Ecto.Query

  # Schema-level fields — excluded from flat pipeline params
  @schema_keys ~w[content_type collector]

  # Quanto o POST espera pelos metadados do episódio para já responder com o slug.
  # Passou disso, o job entra do mesmo jeito e o slug é resolvido na coleta.
  @metadata_timeout_ms 10_000

  def create(conn, params) do
    pipeline_params =
      case params["params"] do
        nested when is_map(nested) -> nested
        _ -> Map.drop(params, @schema_keys)
      end

    url = Map.get(pipeline_params, "url", "")

    if pipeline_params["slug"] != nil and not EpisodeSlug.valid?(pipeline_params["slug"]) do
      conn
      |> put_status(422)
      |> json(%{error: "invalid_slug", message: "slug: a-z, 0-9 e hífens simples, até 80 caracteres"})
    else
      case SummaryModel.put_param(pipeline_params, pipeline_params["summary_model"]) do
        {:ok, pipeline_params} ->
          create_job(conn, params, pipeline_params, url)

        {:error, message} ->
          conn |> put_status(422) |> json(%{error: "invalid_summary_model", message: message})
      end
    end
  end

  defp create_job(conn, params, pipeline_params, url) do
    # Deduplication: return existing done pipeline for same URL. Descartado por slug
    # (`skipped_reason`) não conta: o episódio não chegou a sair.
    existing =
      if url != "" do
        Repo.one(
          from p in Pipeline,
            where: like(p.params, ^"%#{url}%") and p.status == "done" and
                     fragment("json_extract(?, '$.skipped_reason') IS NULL", p.results),
            limit: 1,
            select: p.id
        )
      end

    if existing do
      duplicate(conn, existing)
    else
      id = Ecto.UUID.generate()

      pipeline = %Pipeline{
        id:           id,
        content_type: params["content_type"] || "podcast",
        collector:    params["collector"] || "pocketcasts",
        status:       "queued",
        params:       Jason.encode!(pipeline_params)
      }

      meta = fetch_metadata(pipeline, url)
      pipeline = Repo.insert!(pipeline)

      case claim_slug(meta, pipeline, pipeline_params) do
        {:ok, info} ->
          Pipeline.save_result(pipeline, "slug", info)
          Dispatcher.advance(id)

          conn
          |> put_status(202)
          |> json(%{
            job_id: id,
            status: "queued",
            slug: info["slug"],
            slug_adjusted: info["slug_adjusted"],
            slug_conflict_with: info["slug_conflict_with"]
          })

        :pending ->
          Dispatcher.advance(id)

          conn
          |> put_status(202)
          |> json(%{job_id: id, status: "queued", slug: nil, slug_pending: true})

        {:duplicate, _slug, existing_id} ->
          Repo.delete!(pipeline)
          duplicate(conn, existing_id)

        {:conflict, conflict} ->
          Repo.delete!(pipeline)

          conn
          |> put_status(409)
          |> json(Map.merge(conflict, %{error: "slug_conflict", message: "slug já é de outro episódio, ou o episódio já tem outro slug"}))
      end
    end
  end

  # Mesmo episódio, já processado ou em processo: devolve o job que existe.
  defp duplicate(conn, id) do
    p = Repo.get!(Pipeline, id)

    conn
    |> put_status(200)
    |> json(
      p
      |> EpisodeSlug.public_fields()
      |> Map.merge(%{job_id: id, status: p.status, duplicate: true, outcome: "duplicate", duplicate_of: id})
    )
  end

  defp fetch_metadata(%Pipeline{content_type: "podcast", collector: name}, url) when url != "" do
    case Pipelines.collector(name) do
      nil ->
        nil

      collector ->
        # O rescue fica dentro da task: ela é ligada a este processo, e uma exceção
        # nela derrubaria a requisição.
        task =
          Task.async(fn ->
            try do
              collector.metadata(url)
            rescue
              _ -> nil
            end
          end)

        case Task.yield(task, @metadata_timeout_ms) || Task.shutdown(task, :brutal_kill) do
          {:ok, {:ok, meta}} -> meta
          _ -> nil
        end
    end
  end

  defp fetch_metadata(_pipeline, _url), do: nil

  # Sem metadados não dá para saber qual é o episódio, só se o slug proposto está livre.
  defp claim_slug(nil, _pipeline, %{"slug" => slug}) when is_binary(slug) do
    if EpisodeSlug.taken?(slug),
      do: {:conflict, %{slug: slug, conflict_with: nil, suggested_slug: nil}},
      else: :pending
  end

  defp claim_slug(nil, _pipeline, _params), do: :pending

  defp claim_slug(meta, pipeline, params) do
    EpisodeSlug.claim(meta, pipeline.id,
      slug: params["slug"],
      force: params["force_retranscribe"] == true,
      strict: true
    )
  end

  def show(conn, %{"id" => id}) do
    p = Repo.get!(Pipeline, id)
    json(conn, Map.merge(EpisodeSlug.public_fields(p), %{
      id:           p.id,
      status:       p.status,
      current_step: p.current_step,
      results:      Pipeline.get_results(p),
      error:        p.error
    }))
  end
end
