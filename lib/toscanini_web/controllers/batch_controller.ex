defmodule ToscaniniWeb.BatchController do
  use ToscaniniWeb, :controller

  alias Toscanini.{Batches, SummaryModel}

  def create(conn, params) do
    raw_urls = params["urls"] || ""

    urls =
      raw_urls
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.filter(&(&1 != ""))

    if urls == [] do
      conn
      |> put_status(400)
      |> json(%{error: "urls is required and must not be empty"})
    else
      collector    = params["collector"] || "pocketcasts"
      extra_params =
        %{"force_retranscribe" => params["force_retranscribe"] || false}
        |> then(fn p -> if params["private"] in [true, "true"], do: Map.put(p, "private", true), else: p end)

      case SummaryModel.put_param(extra_params, params["summary_model"]) do
        {:ok, extra_params} ->
          {:ok, batch, pipeline_id} = Batches.start_batch(urls, collector, extra_params)

          conn
          |> put_status(202)
          |> json(%{
            batch_id:          batch.id,
            total:             batch.total,
            status:            batch.status,
            first_pipeline_id: pipeline_id
          })

        {:error, message} ->
          conn |> put_status(422) |> json(%{error: "invalid_summary_model", message: message})
      end
    end
  end

  def show(conn, %{"id" => id}) do
    batch = Batches.get_batch!(id)
    items = Batches.get_batch_items(id)
    slugs = Batches.slug_fields(items)

    items_json =
      Enum.map(items, fn i ->
        Map.merge(Map.get(slugs, i.pipeline_id, %{}), %{
          position:     i.position,
          url:          i.url,
          status:       i.status,
          pipeline_id:  i.pipeline_id,
          error:        i.error,
          started_at:   i.started_at,
          completed_at: i.completed_at
        })
      end)

    json(conn, %{
      batch_id: batch.id,
      total:    batch.total,
      done:     batch.done,
      failed:   batch.failed,
      status:   batch.status,
      items:    items_json
    })
  end
end
