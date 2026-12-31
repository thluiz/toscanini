defmodule Toscanini.Feeds do
  @moduledoc """
  Assinaturas de feed: cadastro de podcasts e deteção periódica de episódios
  novos. Produtor a montante do pipeline — não toca no núcleo (Pipeline/Batch).

  Regras de desenho:

    * **Backfill off**: `subscribe/1` grava um watermark (`last_published_at`) e
      NÃO processa o catálogo. Só episódios publicados depois entram.
    * **Janela quente**: `due?/2` checa de `hot_interval_min` em `hot_interval_min`
      nos dias de `check_days` (1 a 3 dias fixos de publicação). Fora deles, e em
      toda assinatura sem `check_days`, só a rede de segurança nas horas
      `FeedsConfig.safety_hours_utc/0` (default 03:00 e 15:00 UTC).
    * **Conditional GET**: `check/1` reusa etag/last_modified pra baratear o poll.
  """
  import Ecto.Query
  require Logger

  alias Toscanini.{Repo, FeedSubscription, Batches, Pipeline, SummaryModel}
  alias Toscanini.Feeds.Backup
  alias Toscanini.Pipeline.Dispatcher
  alias Toscanini.Collectors.{Pocketcasts, YoutubeFeed}

  @day_abbr {"mon", "tue", "wed", "thu", "fri", "sat", "sun"}

  # Janela quente só faz sentido para quem publica em até 3 dias fixos da semana,
  # ou para programa diário (≥ @daily_per_week episódios/semana), que fica quente
  # nos dias em que publica. Fora isso, só a rede de segurança.
  @max_hot_days 3
  @daily_per_week 4
  @daily_window_days 28
  # Sem episódio há mais que isso → dormente: sem janela quente, qualquer que tenha
  # sido a cadência antiga.
  @dormant_days 60

  # ---- CRUD -----------------------------------------------------------------

  def list_subscriptions do
    Repo.all(from s in FeedSubscription, order_by: [desc: s.inserted_at])
  end

  def list_active do
    Repo.all(from s in FeedSubscription, where: s.active == true)
  end

  def get_subscription(id), do: Repo.get(FeedSubscription, id)
  def get_subscription!(id), do: Repo.get!(FeedSubscription, id)

  # Update vindo do HTTP (input não-confiável): aplica a allowlist de campos que
  # o utilizador pode alterar. Campos internos (watermark, etag) NÃO passam aqui.
  def update_subscription(%FeedSubscription{} = sub, attrs, opts \\ []) do
    attrs = attrs |> normalize_attrs() |> reprime_for_lives(sub, opts)

    with {:ok, updated} <- do_update(sub, attrs) do
      Backup.sync()
      {:ok, updated}
    end
  end

  # Ligar include_lives numa assinatura que já existia: as lives anteriores a hoje
  # ainda estariam acima do watermark e entrariam todas de uma vez (backfill). Empurra
  # o watermark até a live mais recente que já está no feed (ou até agora, se o feed
  # não responder). Só avança, nunca recua. O custo é um vídeo longo publicado entre a
  # última checagem e a live mais recente não ser visto: no máximo algumas horas.
  defp reprime_for_lives(%{include_lives: v} = attrs, %FeedSubscription{source: "youtube", include_lives: false} = sub, opts)
       when v in [true, "true"] do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    current = sub.last_published_at || now

    mark =
      case YoutubeFeed.fetch_channel_episodes(sub.feed_ref, Keyword.put(opts, :include_lives, true)) do
        {:ok, %{episodes: episodes}} ->
          case episodes |> Enum.filter(& &1["live"]) |> latest_episode() do
            {nil, _} -> current
            {live_dt, _} -> Enum.max([current, live_dt], DateTime)
          end

        other ->
          Logger.warning("[Feeds] reprime de lives falhou p/ #{sub.feed_ref}: #{inspect(other)}; watermark vai para agora")
          now
      end

    Map.put(attrs, :last_published_at, mark)
  end

  defp reprime_for_lives(attrs, _sub, _opts), do: attrs

  # Update interno (confiável): grava watermark/etag/last_checked_at diretamente,
  # sem a allowlist. O changeset ainda é o guarda (só casta @castable).
  defp do_update(%FeedSubscription{} = sub, attrs) do
    sub
    |> FeedSubscription.changeset(encode_check_days(attrs))
    |> Repo.update()
  end

  def delete_subscription(%FeedSubscription{} = sub) do
    with {:ok, _} = ok <- Repo.delete(sub) do
      Backup.sync()
      ok
    end
  end

  # ---- Subscribe (watermark init, sem submeter) -----------------------------

  @doc """
  Cria uma assinatura. Aceita `feed_ref` (podcast_uuid / channel id `UC…`) ou
  `url` (de podcast/episódio PocketCasts, ou de canal/vídeo do YouTube). Sem
  `source` explícito, URL de youtube.com/youtu.be ou `feed_ref` `UC…` viram
  `"youtube"`. Faz um fetch inicial só pra gravar o watermark e os headers de
  cache — **não submete nenhum episódio**.

  `opts` repassa `:fetch`/`:runner` ao `YoutubeFeed` (seams de teste).

  Agenda o espelho do `SUBSCRIPTIONS.md` ao final (`Feeds.Backup.sync/0`);
  `sync: false` pula isso (a restauração em lote não mexe no espelho).
  """
  def subscribe(attrs, opts \\ []) do
    attrs = attrs |> normalize_attrs() |> infer_source() |> default_include_lives()
    # Sem check_days explícito → inferir a janela quente da cadência do feed no
    # priming (ver infer_check_days/2). check_days presente (mesmo []) é respeitado.
    infer_schedule? = not Map.has_key?(attrs, :check_days)

    with {:ok, feed_ref} <- resolve_feed_ref(attrs, opts) do
      attrs = Map.put(attrs, :feed_ref, feed_ref)

      %FeedSubscription{id: Ecto.UUID.generate()}
      |> FeedSubscription.changeset(attrs)
      |> Repo.insert()
      |> case do
        {:ok, sub} ->
          primed = prime_watermark(sub, infer_schedule?, opts)
          if Keyword.get(opts, :sync, true), do: Backup.sync()
          {:ok, primed}

        {:error, _} = e -> e
      end
    end
  end

  # Grava o watermark inicial = data do episódio mais recente atual (ou "agora"
  # se o feed falhar/vier vazio), garantindo que só o PRÓXIMO episódio entra.
  defp prime_watermark(%FeedSubscription{} = sub, infer_schedule?, opts) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    updates =
      case fetch_episodes(sub, opts) do
        {:ok, %{episodes: episodes} = feed} ->
          {latest_dt, latest_uuid} = latest_episode(episodes)

          base = %{
            last_published_at: latest_dt || now,
            last_episode_uuid: latest_uuid,
            etag:              feed[:etag],
            last_modified:     feed[:last_modified],
            last_checked_at:   now,
            title:             sub.title || get_in(feed, [:podcast_info, :title])
          }

          # Janela quente automática: sem check_days explícito, deriva os dias
          # dominantes de publicação. Os episódios já vêm em UTC — mesmo
          # referencial de hot?/2 e due?/2. do_update serializa a lista→JSON.
          if infer_schedule?,
            do: Map.put(base, :check_days, schedule_for(episodes, latest_dt, now)),
            else: base

        other ->
          Logger.warning("[Feeds] fetch inicial falhou p/ #{sub.feed_ref}: #{inspect(other)}")
          %{last_published_at: now, last_checked_at: now}
      end

    {:ok, primed} = do_update(sub, updates)
    primed
  end

  # ---- Despacho por source --------------------------------------------------

  defp fetch_episodes(%FeedSubscription{source: "pocketcasts"} = sub, opts),
    do: Pocketcasts.fetch_podcast_episodes(sub.feed_ref, Keyword.take(opts, [:etag, :last_modified]))

  defp fetch_episodes(%FeedSubscription{source: "youtube"} = sub, opts),
    do: YoutubeFeed.fetch_channel_episodes(sub.feed_ref, Keyword.put(opts, :include_lives, sub.include_lives))

  defp fetch_episodes(%FeedSubscription{source: source}, _opts), do: {:error, {:unsupported_source, source}}

  defp episode_url(%FeedSubscription{source: "youtube"}, ep), do: YoutubeFeed.episode_url(ep["uuid"])
  defp episode_url(%FeedSubscription{} = sub, ep), do: Pocketcasts.episode_url(sub.feed_ref, ep["uuid"])

  # Nome do collector no mapa de pipelines.ex — coincide com o source.
  defp collector(%FeedSubscription{source: source}), do: source

  # YouTube: estreia (premiere) ou live aparece no feed antes de o vídeo existir. Corta
  # a lista (asc) no primeiro vídeo `upcoming?`: o watermark só avança até o último
  # decidido e a estreia/live volta a ser "nova" na próxima checagem. Trade-off: segura
  # também os vídeos publicados depois dela até ela ir ao ar (ou encerrar).
  #
  # Prazo: estreia/live que passou mais de @max_overdue_hours do horário (agendado ou de
  # início) e segue upcoming/ao vivo é abandonada, senão uma transmissão 24/7 (ou uma
  # live agendada que nunca começou) congelaria o canal para sempre. A abandonada não é
  # submetida, mas o watermark passa por ela.
  #
  # Devolve `{ready, skipped}`: `ready` é submetido; o watermark avança até o mais
  # recente de `ready ++ skipped`.
  @max_overdue_hours 72

  defp hold_upcoming(%FeedSubscription{source: "youtube"} = sub, new, opts) do
    now_s = System.os_time(:second)
    {ready, skipped, held} = split_decided(new, opts, now_s, [], [])

    case held do
      [{ep, _} | _] ->
        Logger.info("[Feeds] #{sub.feed_ref}: estreia/live #{ep["uuid"]} ainda não exibida; segurando #{length(held)} vídeo(s)")

      [] ->
        :ok
    end

    for {ep, _} <- skipped do
      Logger.warning("[Feeds] #{sub.feed_ref}: estreia/live #{ep["uuid"]} passou de #{@max_overdue_hours}h do horário e segue sem terminar; abandonando")
    end

    {ready, skipped}
  end

  defp hold_upcoming(_sub, new, _opts), do: {new, []}

  defp split_decided([], _opts, _now_s, ready, skipped), do: {Enum.reverse(ready), Enum.reverse(skipped), []}

  defp split_decided([{ep, _} = item | rest] = all, opts, now_s, ready, skipped) do
    case YoutubeFeed.live_state(ep["uuid"], opts) do
      :ready ->
        split_decided(rest, opts, now_s, [item | ready], skipped)

      {:upcoming, ts} when is_integer(ts) and now_s - ts > @max_overdue_hours * 3600 ->
        split_decided(rest, opts, now_s, ready, [item | skipped])

      {:upcoming, _ts} ->
        {Enum.reverse(ready), Enum.reverse(skipped), all}
    end
  end

  # ---- Inferência da janela quente ------------------------------------------

  @doc """
  Deriva os `check_days` (janela quente) da cadência de publicação do feed.

  Olha os até `sample` episódios mais recentes:

    * **Diário** (≥ 4 episódios/semana na amostra) → os dias da semana em que houve
      episódio nos últimos 28 dias (ex.: seg–sex). Programa diário fica quente.
    * Senão, monta o histograma de dia-da-semana (UTC) e devolve o menor conjunto de
      dias no topo que cobre ≥ 80% da amostra, incluindo um vizinho ±1 dia com ≥ 25%
      da amostra (drift de meia-noite / fuso). Amostra pequena (< 4), espalhada por
      ≥ 5 dias distintos ou resultado com mais de 3 dias → `[]` (sem janela quente:
      só a rede de segurança).

  Devolve abreviações em ordem natural da semana. Função pura: recebe a lista de episódios já buscada no priming.
  """
  def infer_check_days(episodes, sample \\ 12) do
    all_dated =
      episodes
      |> Enum.map(fn ep -> parse_published(ep["published"]) end)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort({:desc, DateTime})

    dated = Enum.take(all_dated, sample)
    n = length(dated)
    hist = Enum.frequencies(Enum.map(dated, &day_abbr/1))

    cond do
      n < 4 -> []
      daily?(dated) -> recent_days(all_dated)
      map_size(hist) >= 5 -> []
      true ->
        days = dominant_days(hist, n)
        if length(days) > @max_hot_days, do: [], else: days
    end
  end

  @doc false
  # Janela quente inferida no subscribe; feed dormente (ou vazio) → [].
  def schedule_for(episodes, latest_dt, now) do
    if dormant?(latest_dt, now), do: [], else: infer_check_days(episodes)
  end

  @doc "true se o episódio mais recente tem mais de 60 dias (ou não há nenhum)."
  def dormant?(nil, _now), do: true
  def dormant?(%DateTime{} = latest, now), do: DateTime.diff(now, latest, :day) > @dormant_days

  # Episódios/semana na amostra (desc): (n-1) intervalos no período coberto.
  defp daily?([newest | _] = dated) do
    span_days = DateTime.diff(newest, List.last(dated), :second) / 86_400
    span_days > 0 and (length(dated) - 1) * 7 / span_days >= @daily_per_week
  end

  # Dias da semana com episódio na janela recente (a partir do mais recente).
  defp recent_days([newest | _] = all_dated) do
    cutoff = DateTime.add(newest, -@daily_window_days, :day)

    all_dated
    |> Enum.filter(&(DateTime.compare(&1, cutoff) == :gt))
    |> Enum.map(&day_abbr/1)
    |> Enum.uniq()
    |> Enum.sort_by(&day_index/1)
  end

  # Menor conjunto de dias no topo cobrindo ≥ 80% (cap 3) + vizinhos de drift.
  defp dominant_days(hist, n) do
    ordered = Enum.sort_by(hist, fn {_d, c} -> -c end)
    target = ceil(n * 0.8)

    {pick, _} =
      Enum.reduce_while(ordered, {[], 0}, fn {d, c}, {acc, cum} ->
        if length(acc) >= 3 and cum >= target do
          {:halt, {acc, cum}}
        else
          acc2 = acc ++ [d]
          cum2 = cum + c
          if cum2 >= target, do: {:halt, {acc2, cum2}}, else: {:cont, {acc2, cum2}}
        end
      end)

    thr = ceil(n * 0.25)

    pick
    |> Enum.reduce(pick, fn d, acc ->
      Enum.reduce([-1, 1], acc, fn off, acc2 ->
        nb = neighbor_day(d, off)
        if Map.get(hist, nb, 0) >= thr and nb not in acc2, do: acc2 ++ [nb], else: acc2
      end)
    end)
    |> Enum.sort_by(&day_index/1)
  end

  defp day_abbr(%DateTime{} = dt) do
    idx = dt |> DateTime.to_date() |> Date.day_of_week()
    elem(@day_abbr, idx - 1)
  end

  defp day_index(abbr), do: Enum.find_index(Tuple.to_list(@day_abbr), &(&1 == abbr))

  defp neighbor_day(abbr, off), do: elem(@day_abbr, Integer.mod(day_index(abbr) + off, 7))

  # ---- Cadência -------------------------------------------------------------

  @doc """
  Decide se a assinatura deve ser checada agora. Dentro da janela quente
  (dia ∈ check_days) usa `hot_interval_min` menos
  `FeedsConfig.hot_grace_min/0` de folga (senão o sweep horário era pulado por
  segundos — ver [[FeedsConfig]]).
  Fora dela (e sempre, com check_days vazio) roda a **rede de segurança nas horas
  UTC configuradas** (`FeedsConfig.safety_hours_utc/0`, default 03:00 e 15:00 UTC,
  editável em runtime, sem redeploy): âncoras de relógio, não intervalo à deriva.
  """
  def due?(%FeedSubscription{} = sub, now \\ DateTime.utc_now()) do
    if hot?(sub, now) do
      case sub.last_checked_at do
        nil  -> true
        last -> DateTime.diff(now, last, :minute) >= sub.hot_interval_min - Toscanini.FeedsConfig.hot_grace_min()
      end
    else
      safety_due?(sub, now)
    end
  end

  # Rede de segurança: só dispara numa hora-âncora e com pelo menos metade do
  # intervalo entre âncoras desde o último check (FeedsConfig.safety_min_gap_hours/1;
  # evita rechecar o que foi visto há pouco, ex.: no fim de um dia quente).
  defp safety_due?(sub, now) do
    hours = Toscanini.FeedsConfig.safety_hours_utc()

    cond do
      now.hour not in hours       -> false
      is_nil(sub.last_checked_at) -> true
      true -> DateTime.diff(now, sub.last_checked_at, :hour) >= Toscanini.FeedsConfig.safety_min_gap_hours(hours)
    end
  end

  defp hot?(%FeedSubscription{} = sub, now) do
    case FeedSubscription.check_days(sub) do
      [] -> false
      days -> today_abbr(now) in Enum.map(days, &String.slice(&1, 0, 3))
    end
  end

  defp today_abbr(now) do
    idx = now |> DateTime.to_date() |> Date.day_of_week()
    elem(@day_abbr, idx - 1)
  end

  # ---- Check (delta por watermark → batch) ----------------------------------

  @doc """
  Checa uma assinatura por episódios novos. Em `304`/sem novidade não submete
  nada; havendo episódios com `published > watermark`, dispara um batch com eles
  e avança o watermark. Devolve `{:ok, :no_change}` | `{:ok, {:submitted, n}}` |
  `{:error, reason}`.
  """
  def check(sub, opts \\ [])

  def check(%FeedSubscription{source: source} = sub, opts) when source in ["pocketcasts", "youtube"] do
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    opts = Keyword.merge(opts, etag: sub.etag, last_modified: sub.last_modified)

    case fetch_episodes(sub, opts) do
      {:not_modified, _} ->
        touch_checked(sub, now)
        {:ok, :no_change}

      {:ok, %{episodes: episodes} = feed} ->
        {new, skipped} = sub |> hold_upcoming(new_episodes(episodes, sub.last_published_at), opts)

        base = %{
          etag:                 feed[:etag],
          last_modified:        feed[:last_modified],
          last_checked_at:      now,
          consecutive_failures: 0
        }

        if new == [] do
          # Nada a submeter; se só sobrou live/estreia abandonada, o watermark passa por ela.
          {:ok, _} = do_update(sub, Map.merge(base, watermark_for(skipped)))
          {:ok, :no_change}
        else
          urls = Enum.map(new, fn {ep, _dt} -> episode_url(sub, ep) end)
          # Propaga a flag do feed para os params do pipeline. O AnnotateWorker lê
          # "auto_annotate" e faz no-op se falso.
          extra = %{"auto_annotate" => sub.auto_annotate}

          extra =
            if sub.premium_summary,
              do: Map.put(extra, "summary_model", SummaryModel.premium()),
              else: extra

          # Um episódio só (caso comum em regime estável) → job avulso, sem batch:
          # evita a notificação redundante de "batch concluído 1/1" empilhada sobre
          # a notificação do próprio episódio. Vários de uma vez (backlog inicial ou
          # catch-up da rede de segurança) → batch, que serializa o processamento e
          # manda um resumo agregado (via extra_params herdados no BatchAdvanceWorker).
          ref =
            case urls do
              [single] ->
                "job #{submit_single(single, collector(sub), extra)}"

              _ ->
                {:ok, batch, _pid} = Batches.start_batch(urls, collector(sub), extra)
                "batch #{batch.id}"
            end

          {:ok, _} = do_update(sub, Map.merge(base, watermark_for(new ++ skipped)))

          Logger.info("[Feeds] #{sub.feed_ref}: #{length(new)} episódio(s) novo(s) → #{ref}")
          {:ok, {:submitted, length(new)}}
        end

      {:error, reason} ->
        # Conta a falha; last_checked_at fica intacto, então o feed segue devido e o
        # próximo sweep tenta de novo.
        {:ok, _} = do_update(sub, %{consecutive_failures: (sub.consecutive_failures || 0) + 1})
        Logger.warning("[Feeds] check falhou p/ #{sub.feed_ref} (#{(sub.consecutive_failures || 0) + 1}ª seguida): #{inspect(reason)}")
        {:error, reason}
    end
  end

  def check(%FeedSubscription{source: source}, _opts), do: {:error, {:unsupported_source, source}}

  # Submete um episódio avulso ao pipeline (sem batch). Mesmo caminho do
  # JobController: cria o Pipeline "queued" com os params e dispara o dispatcher.
  # Sem batch_id nos params, o NotifyWorker notifica só o episódio e não avança
  # nenhum batch nem manda resumo (ver NotifyWorker.notify_podcast).
  #
  # Dedup: se já existe pipeline não-falho com a mesma URL (ex.: submetida à mão
  # pouco antes do check), devolve o id dele em vez de rodar de novo.
  defp submit_single(url, collector, extra_params) do
    case existing_pipeline(url) do
      nil -> insert_single(url, collector, extra_params)
      id -> id
    end
  end

  defp existing_pipeline(url) do
    Repo.one(
      from p in Pipeline,
        where: like(p.params, ^"%#{url}%") and p.status != "failed",
        limit: 1,
        select: p.id
    )
  end

  defp insert_single(url, collector, extra_params) do
    pipeline_id = Ecto.UUID.generate()
    params = Map.put(extra_params, "url", url)

    Repo.insert!(%Pipeline{
      id:           pipeline_id,
      content_type: "podcast",
      collector:    collector,
      status:       "queued",
      params:       Jason.encode!(params)
    })

    Dispatcher.advance(pipeline_id)
    pipeline_id
  end

  # Novo watermark a partir de itens `{ep, dt}`: o episódio mais recente. [] → sem mudança.
  defp watermark_for([]), do: %{}

  defp watermark_for(items) do
    {latest_dt, latest_uuid} = latest_episode(Enum.map(items, fn {ep, _} -> ep end))
    %{last_published_at: latest_dt, last_episode_uuid: latest_uuid}
  end

  defp touch_checked(sub, now) do
    {:ok, _} = do_update(sub, %{last_checked_at: now, consecutive_failures: 0})
    :ok
  end

  # Episódios com published estritamente > watermark, ordenados asc. Se o
  # watermark for nil (não deveria após subscribe), nada entra — backfill off.
  @doc false
  def new_episodes(_episodes, nil), do: []

  def new_episodes(episodes, watermark) do
    episodes
    |> Enum.map(fn ep -> {ep, parse_published(ep["published"])} end)
    |> Enum.filter(fn {_ep, dt} -> dt != nil and DateTime.compare(dt, watermark) == :gt end)
    |> Enum.sort_by(fn {_ep, dt} -> DateTime.to_unix(dt) end)
  end

  # Devolve {max_published_dt | nil, uuid_do_mais_recente | nil}
  @doc false
  def latest_episode([]), do: {nil, nil}

  def latest_episode(episodes) do
    episodes
    |> Enum.map(fn ep -> {ep, parse_published(ep["published"])} end)
    |> Enum.filter(fn {_ep, dt} -> dt != nil end)
    |> Enum.max_by(fn {_ep, dt} -> DateTime.to_unix(dt) end, fn -> nil end)
    |> case do
      nil -> {nil, nil}
      {ep, dt} -> {dt, ep["uuid"]}
    end
  end

  defp parse_published(nil), do: nil

  defp parse_published(str) when is_binary(str) do
    case DateTime.from_iso8601(str) do
      {:ok, dt, _offset} -> DateTime.truncate(dt, :second)
      _ -> nil
    end
  end

  defp parse_published(_), do: nil

  # ---- Helpers ---------------------------------------------------------------

  defp resolve_feed_ref(%{feed_ref: ref}, _opts) when is_binary(ref) and ref != "", do: {:ok, ref}

  defp resolve_feed_ref(%{source: "youtube", url: url}, opts) when is_binary(url) and url != "" do
    YoutubeFeed.resolve_channel_id(url, opts)
  end

  defp resolve_feed_ref(%{url: url}, _opts) when is_binary(url) and url != "" do
    # Segue redirects (short links pca.st/CODE → pocketcasts.com/podcast/slug/uuid).
    Pocketcasts.resolve_podcast_uuid(url)
  end

  defp resolve_feed_ref(_, _opts), do: {:error, :missing_feed_ref}

  # Sem source explícito: URL do YouTube ou feed_ref `UC…` → "youtube". O resto
  # cai no default do schema ("pocketcasts").
  @doc false
  def infer_source(%{source: s} = attrs) when is_binary(s) and s != "", do: attrs

  def infer_source(attrs) do
    cond do
      YoutubeFeed.channel_id?(attrs[:feed_ref]) -> Map.put(attrs, :source, "youtube")
      YoutubeFeed.youtube_url?(attrs[:url]) -> Map.put(attrs, :source, "youtube")
      true -> attrs
    end
  end

  # Assinatura nova de YouTube lê também as lives, salvo pedido em contrário. As que já
  # existiam ficam como estão (a migration põe false).
  defp default_include_lives(%{source: "youtube"} = attrs), do: Map.put_new(attrs, :include_lives, true)
  defp default_include_lives(attrs), do: attrs

  @allowed_keys ~w(source feed_ref url title active auto_annotate premium_summary include_lives check_days
                   hot_interval_min idle_interval_min)a

  # Aceita chaves string (HTTP/JSON) ou atom; ignora chaves desconhecidas;
  # serializa check_days lista→JSON.
  defp normalize_attrs(attrs) do
    attrs
    |> Enum.reduce(%{}, fn {k, v}, acc ->
      case safe_atom(k) do
        key when key in @allowed_keys -> Map.put(acc, key, v)
        _ -> acc
      end
    end)
    |> encode_check_days()
  end

  defp encode_check_days(%{check_days: days} = attrs) when is_list(days) do
    %{attrs | check_days: Jason.encode!(Enum.map(days, &String.downcase(to_string(&1))))}
  end

  defp encode_check_days(attrs), do: attrs

  defp safe_atom(k) when is_atom(k), do: k

  defp safe_atom(k) when is_binary(k) do
    String.to_existing_atom(k)
  rescue
    ArgumentError -> nil
  end
end
