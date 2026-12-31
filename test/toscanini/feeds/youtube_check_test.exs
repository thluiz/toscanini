defmodule Toscanini.Feeds.YoutubeCheckTest do
  @moduledoc """
  Feeds com source youtube: inferência de source no subscribe, watermark inicial e
  check/2 (job com collector youtube, parada na estreia, dedup). fetch/runner injetados.
  """
  use Toscanini.DataCase, async: false

  alias Toscanini.{Feeds, FeedSubscription, Pipeline}

  @channel "UCqBY-VQ2BxHOWnVpuC7swrw"
  @fixture Path.expand("../../support/fixtures/youtube_feed.xml", __DIR__)

  defp fetch, do: fn _url, _h -> {:ok, %{status: 200, body: File.read!(@fixture), headers: %{}}} end

  defp runner(upcoming) do
    fn args ->
      cond do
        "--flat-playlist" in args -> {"NA\n#{@channel}\n", 0}
        Enum.any?(upcoming, &String.ends_with?(List.last(args), "v=" <> &1)) -> {"is_upcoming\n", 0}
        true -> {"not_live\n", 0}
      end
    end
  end

  defp opts(upcoming \\ []), do: [fetch: fetch(), runner: runner(upcoming)]

  defp urls do
    Pipeline |> Repo.all() |> Enum.map(&Jason.decode!(&1.params)["url"]) |> Enum.sort()
  end

# --- lives -------------------------------------------------------------------

  @live_fixture Path.expand("../../support/fixtures/youtube_live_feed.xml", __DIR__)

  # UULF → vídeos longos; UULV → lives. Manda {:get, url} pro teste que chamou.
  defp fetch_both(overrides) do
    parent = self()

    fn url, _headers ->
      send(parent, {:get, url})
      kind = if url =~ "playlist_id=UULV", do: :live, else: :long

      case Map.get(overrides, kind) do
        nil -> {:ok, %{status: 200, body: File.read!(if(kind == :live, do: @live_fixture, else: @fixture)), headers: %{}}}
        {:status, s} -> {:ok, %{status: s, body: "", headers: %{}}}
      end
    end
  end

  # Runner com a saída do `--print live_status --print release_timestamp` por videoId.
  defp runner_by_id(outputs) do
    fn args ->
      cond do
        "--flat-playlist" in args -> {"NA\n#{@channel}\n", 0}
        true ->
          id = args |> List.last() |> String.split("v=") |> List.last()
          {Map.get(outputs, id, "not_live\nNA\n"), 0}
      end
    end
  end

  defp live_opts(outputs \\ %{}, overrides \\ %{}), do: [fetch: fetch_both(overrides), runner: runner_by_id(outputs)]

  # include_lives true, watermark em `watermark`
  defp live_sub_at(watermark) do
    {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "check_days" => []}, live_opts())
    assert sub.include_lives
    {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: watermark}) |> Repo.update()
    flush_gets()
    sub
  end

  defp flush_gets do
    receive do
      {:get, _} -> flush_gets()
    after
      0 -> :ok
    end
  end

  defp gets do
    receive do
      {:get, url} -> [url | gets()]
    after
      0 -> []
    end
  end

  describe "include_lives" do
    test "assinatura nova de YouTube já nasce com lives; watermark inicial conta as lives (sem backfill)" do
      assert {:ok, sub} = Feeds.subscribe(%{"url" => "https://www.youtube.com/@normose"}, live_opts())

      assert sub.include_lives
      # a live de 20/11 é mais nova que o vídeo longo mais recente (18/11): o watermark tem de passar por ela
      assert sub.last_published_at == ~U[2026-11-20 00:30:00Z]
      assert sub.last_episode_uuid == "vid_live_003"
      assert urls() == []
    end

    test "include_lives: false explícito → só a UULF, comportamento de antes" do
      assert {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "include_lives" => false}, live_opts())

      refute sub.include_lives
      assert sub.last_published_at == ~U[2026-11-18 15:00:06Z]
      assert [url] = gets()
      assert url =~ "playlist_id=UULF"
    end

    test "assinatura sem lives continua só na UULF e não submete live" do
      {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "include_lives" => false, "check_days" => []}, live_opts())
      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: ~U[2026-11-12 00:00:00Z]}) |> Repo.update()
      flush_gets()

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, live_opts())
      assert urls() == ["https://www.youtube.com/watch?v=vid_new_002"]
      assert [url] = gets()
      assert url =~ "playlist_id=UULF"
    end

    test "live encerrada (was_live) entra junto com o vídeo longo; watermark vai até ela" do
      sub = live_sub_at(~U[2026-11-12 00:00:00Z])

      assert {:ok, {:submitted, 2}} = Feeds.check(sub, live_opts(%{"vid_live_003" => "was_live\n1795624244\n"}))

      # 2 vídeos → batch: itens na ordem de publicação (só o primeiro vira pipeline já)
      assert [batch] = Repo.all(Toscanini.Batch)

      assert Enum.map(Toscanini.Batches.get_batch_items(batch.id), & &1.url) == [
               "https://www.youtube.com/watch?v=vid_new_002",
               "https://www.youtube.com/watch?v=vid_live_003"
             ]

      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-20 00:30:00Z]
      assert updated.last_episode_uuid == "vid_live_003"
    end

    test "live ainda no ar (recente) é segurada; o vídeo longo anterior sai e o watermark para nele" do
      sub = live_sub_at(~U[2026-11-12 00:00:00Z])
      recent = System.os_time(:second) - 3600

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_live\n#{recent}\n"}))

      assert urls() == ["https://www.youtube.com/watch?v=vid_new_002"]
      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-18 15:00:06Z]
    end

    test "live no ar, sem timestamp (yt-dlp deu NA): segura, como sempre" do
      sub = live_sub_at(~U[2026-11-19 00:00:00Z])

      assert {:ok, :no_change} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_live\nNA\n"}))
      assert urls() == []
      assert Repo.get!(FeedSubscription, sub.id).last_published_at == ~U[2026-11-19 00:00:00Z]
    end

    test "live agendada ainda por vir (timestamp no futuro) é segurada" do
      sub = live_sub_at(~U[2026-11-19 00:00:00Z])
      future = System.os_time(:second) + 86_400

      assert {:ok, :no_change} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_upcoming\n#{future}\n"}))
      assert urls() == []
      assert Repo.get!(FeedSubscription, sub.id).last_published_at == ~U[2026-11-19 00:00:00Z]
    end

    test "live que passou de 72h do horário e segue no ar (24/7) é abandonada: não submete, watermark passa" do
      sub = live_sub_at(~U[2026-11-19 00:00:00Z])
      old = System.os_time(:second) - 73 * 3600

      assert {:ok, :no_change} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_live\n#{old}\n"}))

      assert urls() == []
      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-20 00:30:00Z]
      assert updated.last_episode_uuid == "vid_live_003"
    end

    test "abandonada no meio: o vídeo longo anterior é submetido e o watermark passa pelas duas" do
      sub = live_sub_at(~U[2026-11-12 00:00:00Z])
      old = System.os_time(:second) - 100 * 3600

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_live\n#{old}\n"}))

      assert urls() == ["https://www.youtube.com/watch?v=vid_new_002"]
      assert Repo.get!(FeedSubscription, sub.id).last_published_at == ~U[2026-11-20 00:30:00Z]
    end

    test "dentro das 72h ainda segura (limite não estoura antes da hora)" do
      sub = live_sub_at(~U[2026-11-19 00:00:00Z])
      almost = System.os_time(:second) - 71 * 3600

      assert {:ok, :no_change} = Feeds.check(sub, live_opts(%{"vid_live_003" => "is_live\n#{almost}\n"}))
      assert Repo.get!(FeedSubscription, sub.id).last_published_at == ~U[2026-11-19 00:00:00Z]
    end

    test "UULV fora do ar (5xx) → erro, nada submetido e watermark intacto" do
      sub = live_sub_at(~U[2026-11-12 00:00:00Z])

      assert {:error, "youtube feed HTTP 503"} = Feeds.check(sub, live_opts(%{}, %{live: {:status, 503}}))
      assert urls() == []
      assert Repo.get!(FeedSubscription, sub.id).last_published_at == ~U[2026-11-12 00:00:00Z]
    end

    test "canal só com lives (UULF 404) assina e checa normalmente" do
      {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "check_days" => []}, live_opts(%{}, %{long: {:status, 404}}))
      assert sub.last_published_at == ~U[2026-11-20 00:30:00Z]

      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: ~U[2026-11-12 00:00:00Z]}) |> Repo.update()
      assert {:ok, {:submitted, 1}} = Feeds.check(sub, live_opts(%{}, %{long: {:status, 404}}))
      assert urls() == ["https://www.youtube.com/watch?v=vid_live_003"]
    end

    test "ligar lives numa assinatura antiga empurra o watermark até a live mais recente (sem backfill)" do
      {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "include_lives" => false, "check_days" => []}, live_opts())
      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: ~U[2026-11-05 00:00:00Z]}) |> Repo.update()

      assert {:ok, updated} = Feeds.update_subscription(sub, %{"include_lives" => true}, live_opts())

      assert updated.include_lives
      assert updated.last_published_at == ~U[2026-11-20 00:30:00Z]

      # nada para submeter: as lives antigas não viram backlog
      assert {:ok, :no_change} = Feeds.check(updated, live_opts())
      assert urls() == []
    end

    test "ligar lives com o feed fora do ar → watermark vai para agora (nunca backfill)" do
      {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "include_lives" => false, "check_days" => []}, live_opts())
      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: ~U[2026-11-05 00:00:00Z]}) |> Repo.update()

      broken = [fetch: fn _, _ -> {:ok, %{status: 503, body: "", headers: %{}}} end, runner: runner_by_id(%{})]
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          send(self(), {:r, Feeds.update_subscription(sub, %{"include_lives" => true}, broken)})
        end)

      assert_received {:r, {:ok, updated}}

      assert log =~ "reprime de lives falhou"
      assert updated.include_lives
      assert DateTime.diff(DateTime.utc_now(), updated.last_published_at, :second) < 10
    end

    test "update que não mexe em lives (ou desliga) não toca no watermark nem consulta o feed" do
      sub = live_sub_at(~U[2026-11-12 00:00:00Z])
      boom = [fetch: fn _, _ -> raise "não devia buscar o feed" end]

      assert {:ok, a} = Feeds.update_subscription(sub, %{"title" => "Outro"}, boom)
      assert a.last_published_at == ~U[2026-11-12 00:00:00Z]

      assert {:ok, b} = Feeds.update_subscription(a, %{"include_lives" => false}, boom)
      refute b.include_lives
      assert b.last_published_at == ~U[2026-11-12 00:00:00Z]

      # já estava ligado: religar é no-op
      {:ok, c} = Feeds.update_subscription(b, %{"include_lives" => false}, boom)
      refute c.include_lives
    end
  end

  describe "infer_source/1" do
    test "URL do YouTube e feed_ref UC… → youtube; Pocket Casts e source explícito ficam" do
      assert %{source: "youtube"} = Feeds.infer_source(%{url: "https://www.youtube.com/@normose"})
      assert %{source: "youtube"} = Feeds.infer_source(%{url: "https://youtu.be/abc"})
      assert %{source: "youtube"} = Feeds.infer_source(%{feed_ref: @channel})
      refute Map.has_key?(Feeds.infer_source(%{url: "https://pocketcasts.com/podcast/x/uuid"}), :source)
      refute Map.has_key?(Feeds.infer_source(%{feed_ref: "8a3f0e1c-1111-2222-3333-444455556666"}), :source)
      assert %{source: "rss"} = Feeds.infer_source(%{source: "rss", url: "https://www.youtube.com/@x"})
    end
  end

  describe "subscribe/2 youtube" do
    test "@handle → feed_ref UC…, título do canal, watermark no vídeo mais recente, sem backfill" do
      assert {:ok, sub} = Feeds.subscribe(%{"url" => "https://www.youtube.com/@normose"}, opts())

      assert sub.source == "youtube"
      assert sub.feed_ref == @channel
      assert sub.title == "NORMOSE"
      assert sub.last_published_at == ~U[2026-11-18 15:00:06Z]
      assert sub.last_episode_uuid == "vid_new_002"
      # 3 vídeos < amostra mínima de 4 → sem janela quente
      assert FeedSubscription.check_days(sub) == []
      assert urls() == []
    end
  end

  describe "check/2 youtube" do
    defp sub_at(watermark) do
      {:ok, sub} = Feeds.subscribe(%{"feed_ref" => @channel, "check_days" => []}, opts())
      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_published_at: watermark}) |> Repo.update()
      sub
    end

    test "um vídeo novo → job avulso com collector youtube e URL watch?v=" do
      sub = sub_at(~U[2026-11-12 00:00:00Z])

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, opts())

      assert [p] = Repo.all(Pipeline)
      assert p.collector == "youtube"
      assert p.content_type == "podcast"
      assert %{"url" => "https://www.youtube.com/watch?v=vid_new_002", "auto_annotate" => false} = Jason.decode!(p.params)

      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-18 15:00:06Z]
      assert updated.last_episode_uuid == "vid_new_002"
    end

    test "assinatura com premium_summary → o job pede o resumo premium; sem ela, não pede modelo" do
      sub = sub_at(~U[2026-11-12 00:00:00Z])
      {:ok, sub} = sub |> FeedSubscription.changeset(%{premium_summary: true}) |> Repo.update()
      assert {:ok, {:submitted, 1}} = Feeds.check(sub, opts())
      assert [p] = Repo.all(Pipeline)
      assert Jason.decode!(p.params)["summary_model"] == "premium"
    end

    test "estreia depois de um vídeo pronto → submete só o anterior; watermark para nele" do
      sub = sub_at(~U[2026-11-05 00:00:00Z])

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, opts(["vid_new_002"]))
      assert urls() == ["https://www.youtube.com/watch?v=vid_new_001"]

      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-11 15:00:00Z]
      assert updated.last_episode_uuid == "vid_new_001"
    end

    test "estreia como primeiro vídeo novo → segura ela e os seguintes; watermark parado" do
      sub = sub_at(~U[2026-11-05 00:00:00Z])

      assert {:ok, :no_change} = Feeds.check(sub, opts(["vid_new_001"]))
      assert urls() == []

      updated = Repo.get!(FeedSubscription, sub.id)
      assert updated.last_published_at == ~U[2026-11-05 00:00:00Z]
      assert updated.last_checked_at != nil
    end

    test "vídeo já submetido à mão (pipeline não-falho com a mesma URL) não duplica" do
      sub = sub_at(~U[2026-11-12 00:00:00Z])

      Repo.insert!(%Pipeline{
        id: Ecto.UUID.generate(),
        content_type: "podcast",
        collector: "youtube",
        status: "running",
        params: Jason.encode!(%{"url" => "https://www.youtube.com/watch?v=vid_new_002"})
      })

      assert {:ok, {:submitted, 1}} = Feeds.check(sub, opts())
      assert Repo.aggregate(Pipeline, :count) == 1
    end
  end

  describe "consecutive_failures" do
    test "soma a cada check falho, sem tocar em last_checked_at; zera no primeiro que dá certo" do
      sub = live_sub_at(~U[2030-01-01 00:00:00Z])
      checked_before = ~U[2026-01-01 00:00:00Z]
      {:ok, sub} = sub |> FeedSubscription.changeset(%{last_checked_at: checked_before}) |> Repo.update()
      assert sub.consecutive_failures == 0

      down = live_opts(%{}, %{live: {:status, 503}})
      assert {:error, _} = Feeds.check(sub, down)
      sub = Repo.get!(FeedSubscription, sub.id)
      assert sub.consecutive_failures == 1
      assert sub.last_checked_at == checked_before

      assert {:error, _} = Feeds.check(sub, down)
      sub = Repo.get!(FeedSubscription, sub.id)
      assert sub.consecutive_failures == 2

      assert {:ok, :no_change} = Feeds.check(sub, live_opts())
      sub = Repo.get!(FeedSubscription, sub.id)
      assert sub.consecutive_failures == 0
      assert sub.last_checked_at != checked_before
    end

    test "não é aceito pela API (update_subscription ignora)" do
      sub = live_sub_at(~U[2030-01-01 00:00:00Z])
      {:ok, updated} = Feeds.update_subscription(sub, %{"consecutive_failures" => 7})
      assert updated.consecutive_failures == 0
    end
  end
end
