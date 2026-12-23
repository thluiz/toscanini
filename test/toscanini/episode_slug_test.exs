defmodule Toscanini.EpisodeSlugTest do
  use Toscanini.DataCase, async: false
  import Phoenix.ConnTest

  @endpoint ToscaniniWeb.Endpoint

  alias Toscanini.{Batches, BatchItem, EpisodeSlug, Pipeline, Repo}
  alias Toscanini.Workers.CollectWorker

  @prefix "Wing Chun, Teaching and Training, Carina Cirrincione and Jim Dees - Southern Arizona Wing Chun/ Raven Studios - Ep #108 - Interview #41 "
  @base "wing-chun-teaching-and-training-carina-cirrincione-and-jim-dees-southern-arizona"
  @pt2_slug "wing-chun-teaching-and-training-carina-cirrincione-and-ep-108-interview-41-pt2"
  @uuid1 "c3f506e8-2061-448a-9ea7-c7ae93c1aa53"
  @uuid2 "82a47a4c-cc79-462e-9740-4fe52d3789ea"
  @url1 "https://pca.st/episode/#{@uuid1}"
  @url2 "https://pca.st/episode/#{@uuid2}"

  defp meta(uuid, title), do: %{uuid: uuid, title: title, slug: "x", source_url: "u"}

  defp pipeline(attrs \\ %{}) do
    Repo.insert!(struct(%Pipeline{id: Ecto.UUID.generate(), content_type: "podcast", collector: "pocketcasts", status: "running"}, attrs))
  end

  setup do
    old = Application.get_env(:toscanini, :base_url)
    # Porta fechada: o aviso no Telegram falha na hora, sem sair da máquina.
    Application.put_env(:toscanini, :base_url, "http://127.0.0.1:1")
    Application.put_env(:toscanini, :gossipgate_api_key, "x")
    Application.put_env(:toscanini, :collectors, %{"pocketcasts" => Toscanini.FakeCollector})
    Application.put_env(:toscanini, :fake_collector_pid, self())
    Application.put_env(:toscanini, :fake_episodes, %{@url1 => meta(@uuid1, @prefix <> "pt1"), @url2 => meta(@uuid2, @prefix <> "pt2")})

    on_exit(fn ->
      Application.delete_env(:toscanini, :collectors)
      if old, do: Application.put_env(:toscanini, :base_url, old), else: Application.delete_env(:toscanini, :base_url)
    end)
  end

  defp submit(body), do: post(build_conn(), "/api/orchestrator/jobs", body)
  defp run(id), do: CollectWorker.perform(%Oban.Job{args: %{"pipeline_id" => id}, attempt: 3, max_attempts: 3})

  test "slugs: padrão igual ao antigo, fim do título preservado, id por último" do
    assert [@base, @pt2_slug, with_id] = EpisodeSlug.candidates(@prefix <> "pt2", @uuid2)
    assert String.ends_with?(with_id, "-82a47a4c")
    assert Enum.all?([@base, @pt2_slug, with_id], &(String.length(&1) <= 80))
    assert EpisodeSlug.default("Olá, Mundo") == "ola-mundo"
    assert ["episode-1", "episode-1-" <> _] = EpisodeSlug.candidates("Episode 1", "dQw4w9WgXcQ")
  end

  test "valid?" do
    assert EpisodeSlug.valid?("a-b-2")
    for bad <- ["", "A", "a--b", "-a", "a/b", "../x", "a\n", String.duplicate("a", 81), 1], do: refute(EpisodeSlug.valid?(bad))
  end

  test "título curto repetido noutro episódio cai no slug com id" do
    assert {:ok, %{"slug" => "episode-1"}} = EpisodeSlug.claim(meta(@uuid1, "Episode 1"), pipeline().id)
    assert {:ok, %{"slug" => "episode-1-82a47a4c", "slug_adjusted" => true}} = EpisodeSlug.claim(meta(@uuid2, "Episode 1"), pipeline().id)
  end

  test "mesmo episódio: duplicata se ativo, retomado se falhou ou com force, estável no retry" do
    p1 = pipeline()
    m = meta(@uuid1, "Episode 1")
    assert {:ok, info} = EpisodeSlug.claim(m, p1.id)
    assert {:ok, ^info} = EpisodeSlug.claim(m, p1.id)
    assert {:duplicate, "episode-1", id} = EpisodeSlug.claim(m, pipeline().id)
    assert id == p1.id
    assert {:ok, %{"slug" => "episode-1"}} = EpisodeSlug.claim(m, pipeline().id, force: true)

    Repo.update_all(Pipeline, set: [status: "failed"])
    assert {:ok, %{"slug" => "episode-1"}} = EpisodeSlug.claim(m, pipeline().id)
  end

  test "episódio anterior à tabela: identidade vem do JSON publicado, não do da coleta" do
    dir = Path.join(System.tmp_dir!(), "slug_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    published = Path.join(dir, "vox.json")
    sidecar = Path.join(dir, "side.json")
    File.write!(published, Jason.encode!(%{metadata: %{uuid: @uuid1}}))
    # A colisão de junho deixou o uuid da pt2 no JSON da coleta da pt1.
    File.write!(sidecar, Jason.encode!(%{metadata: %{uuid: @uuid2}}))

    old =
      pipeline(%{
        status: "done",
        params: Jason.encode!(%{url: "https://pca.st/abc"}),
        results: Jason.encode!(%{collect: %{slug: @base, json: sidecar}, write_files: %{dest_json: published}})
      })

    # pt2 descartada antes: `done` com skipped_reason não barra o reenvio.
    pipeline(%{
      status: "done",
      params: Jason.encode!(%{url: @url2}),
      results: Jason.encode!(%{collect: %{slug: @base}, duplicate_of: old.id, skipped_reason: "duplicate_slug"})
    })

    body = json_response(submit(%{"url" => @url2}), 202)
    assert %{"slug" => @pt2_slug, "slug_adjusted" => true, "slug_conflict_with" => @uuid1} = body

    assert %{"duplicate" => true, "job_id" => id, "slug" => @base} = json_response(submit(%{"url" => @url1}), 200)
    assert id == old.id
  end

  test "POST /jobs: slug proposto, conflito, inválido e duplicata em processo" do
    assert %{"slug" => "carina-pt1", "slug_adjusted" => false, "job_id" => id} =
             json_response(submit(%{"url" => @url1, "slug" => "carina-pt1"}), 202)

    count = Repo.aggregate(Pipeline, :count)

    assert %{"error" => "slug_conflict", "suggested_slug" => @base, "conflict_with" => @uuid1} =
             json_response(submit(%{"url" => @url2, "slug" => "carina-pt1"}), 409)

    assert json_response(submit(%{"url" => @url2, "slug" => "../x"}), 422)
    assert %{"duplicate" => true, "job_id" => ^id} = json_response(submit(%{"url" => @url1}), 200)
    assert Repo.aggregate(Pipeline, :count) == count
  end

  test "sem metadados na hora: entra pendente e a coleta resolve" do
    url = "https://pca.st/episode/offline"
    assert %{"slug_pending" => true, "job_id" => id} = json_response(submit(%{"url" => url, "slug" => "meu-slug"}), 202)

    # Outro episódio pegou o slug antes da coleta: ajusta em vez de falhar.
    {:ok, _} = EpisodeSlug.claim(meta(@uuid1, "Outro"), pipeline().id, slug: "meu-slug")
    Application.put_env(:toscanini, :fake_episodes, %{url => meta(@uuid2, "Curto")})

    assert :ok = run(id)
    assert_received {:download, "curto"}

    assert %{"slug" => "curto", "slug_adjusted" => true, "slug_conflict_with" => @uuid1} =
             json_response(get(build_conn(), "/api/orchestrator/jobs/#{id}"), 200)
  end

  test "coleta: colisão é processada com outro slug; duplicata não baixa e não falha no lote" do
    {:ok, batch} = Batches.create_batch([@url1, @url2, @url1], "pocketcasts", %{})

    ids =
      for item <- Batches.get_batch_items(batch.id) do
        p = pipeline(%{status: "queued", params: Jason.encode!(%{url: item.url, batch_id: batch.id, batch_item_id: item.id})})
        Batches.mark_item_running(item, p.id)
        assert :ok = run(p.id)
        p.id
      end

    assert_received {:download, @base}
    assert_received {:download, @pt2_slug}
    refute_received {:download, _}

    %{"items" => items} = json_response(get(build_conn(), "/api/orchestrator/batch/#{batch.id}"), 200)
    assert [%{"slug_adjusted" => false}, %{"slug_adjusted" => true}, %{"outcome" => "duplicate", "duplicate_of" => dup}] = items
    assert dup == hd(ids)

    # O avanço do lote pela duplicata conta como concluído.
    [job] = Repo.all(from j in Oban.Job, where: j.worker == "Toscanini.Workers.BatchAdvanceWorker")
    assert job.args["result"] == "ok"
    assert :ok = Toscanini.Workers.BatchAdvanceWorker.perform(%Oban.Job{args: job.args})
    assert Repo.get!(BatchItem, job.args["batch_item_id"]).status == "done"

    assert %{"slug" => @pt2_slug, "slug_adjusted" => true} =
             json_response(get(build_conn(), "/api/orchestrator/pipelines/find", %{url: @url2}), 200)
  end

  test "aviso do Telegram escapa HTML e diz o motivo" do
    info = %{"slug" => "b", "slug_wanted" => "a", "slug_conflict_with" => @uuid1}
    msg = CollectWorker.slug_message(info, %{title: "A & <B>"})
    assert msg =~ "A &amp; &lt;B&gt;"
    assert msg =~ @uuid1
  end
end
