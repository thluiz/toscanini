defmodule Toscanini.Collectors.Pocketcasts do
  @api_base "https://podcast-api.pocketcasts.com"

  # Re-tentativas curtas (inline) quando o episódio não aparece no feed.
  # Apanha blips de segundos sem segurar o slot da fila por muito tempo
  # (máx ~6s: 2s + 4s). Backoffs longos (30min/1h) são feitos no CollectWorker
  # via reagendamento Oban, para não bloquear a fila. Só se aplica ao caminho
  # principal (fetch_episode_with_retry), NÃO à busca especulativa em podcasts
  # conhecidos (search_known_podcasts usa fetch_episode single-shot).
  @inline_feed_attempts 3
  @inline_feed_backoff_ms 2000

  @doc "Metadados do episódio (título, uuid, áudio...), sem baixar nada."
  def metadata(url), do: fetch_metadata(url)

  @doc "Baixa o áudio e grava o JSON com o `meta.slug` já reservado (`Toscanini.EpisodeSlug`)."
  def collect(meta, url, outdir \\ nil) do
    outdir = outdir || Application.get_env(:toscanini, :collected_dir)

    with {:ok, mp3_path}  <- download_audio(meta.audio_url, outdir, meta.slug),
         meta             = with_measured_duration(meta, mp3_path),
         {:ok, json_path} <- write_json(outdir, meta) do
      {:ok, %{
        "mp3"                => mp3_path,
        "json"               => json_path,
        "slug"               => meta.slug,
        "title"              => meta.title,
        "podcast"            => meta.podcast,
        "duration_secs"      => meta.duration_secs,
        "duration_secs_meta" => meta.duration_secs_meta,
        "source_url"         => url
      }}
    end
  end

  @doc """
  Extrai o podcast_uuid (1º UUID) de uma URL de podcast/episódio PocketCasts que
  JÁ contém UUIDs no path. Não segue redirects — use `resolve_podcast_uuid/1`
  para short links pca.st/CODE.
  """
  def podcast_uuid_from_url(url) do
    case extract_uuids(url) do
      {:ok, podcast_uuid, _episode_uuid} -> {:ok, podcast_uuid}
      {:error, _} = err                  -> err
    end
  end

  @doc """
  Resolve o podcast_uuid a partir de qualquer URL PocketCasts, incluindo short
  links `pca.st/CODE` — que fazem 302 para `pocketcasts.com/podcast/{slug}/{uuid}`.
  Tenta extrair o UUID direto; se não houver, segue o redirect e extrai da URL
  final. Devolve `{:ok, uuid}` ou `{:error, reason}`.
  """
  def resolve_podcast_uuid(url) do
    case extract_uuids(url) do
      {:ok, podcast_uuid, _} ->
        {:ok, podcast_uuid}

      {:error, _} ->
        with {:ok, final} <- resolve_url(url) do
          case extract_uuids(final) do
            {:ok, podcast_uuid, _} -> {:ok, podcast_uuid}
            {:error, _} = err      -> err
          end
        end
    end
  end

  @doc """
  Monta uma URL de episódio submetível ao pipeline. O collector resolve o par
  podcast/episode diretamente por `extract_uuids` (ambos UUIDs no path).
  """
  def episode_url(podcast_uuid, episode_uuid) do
    "https://pocketcasts.com/podcast/#{podcast_uuid}/episode/#{episode_uuid}"
  end

  @doc """
  Link público do episódio, gravado em `metadata.source_url`. A URL de
  `episode_url/2` não abre no site (a página canônica exige os slugs do podcast
  e do episódio, que mudam quando o título muda); o share link `pca.st/episode`
  só precisa do episode_uuid e redireciona para a página canônica atual.
  """
  def share_url(episode_uuid) do
    "https://pca.st/episode/#{episode_uuid}"
  end

  # 1. Seguir redirect para URL canónica com UUIDs (sem descarregar o body da página)
  defp fetch_metadata(url) do
    # Tenta extrair UUIDs da URL original antes de seguir redirects.
    # URLs pocketcasts.com/podcast/.../episode/... têm os UUIDs no path mas
    # redirecionam para /discover — resolve_url retornaria uma URL sem UUIDs.
    {resolved_url, podcast_uuid, episode_uuid} =
      case extract_uuids(url) do
        {:ok, p, e} when p != e ->
          {url, p, e}
        _ ->
          resolve_or_search(url)
      end

    if is_nil(podcast_uuid) do
      {:error, "nenhum UUID na URL: #{resolved_url}"}
    else
      with {:ok, ep, podcast_info} <- fetch_episode_with_retry(podcast_uuid, episode_uuid) do
        build_meta(ep, resolved_url, podcast_uuid, podcast_info)
      end
    end
  end

  # Segue redirects manualmente via Location header (até 5 saltos).
  # Evita descarregar body de páginas SPA que podem retornar 4xx/5xx.
  defp resolve_url(url, depth \\ 0)
  defp resolve_url(_url, 5), do: {:error, "too many redirects"}

  defp resolve_url(url, depth) do
    opts = [headers: [{"user-agent", "Mozilla/5.0"}], redirect: false, retry: false]

    safe_url = encode_nonascii_path(url)
    case Req.get(safe_url, opts) do
      {:ok, %{status: s, headers: headers}} when s in [301, 302, 303, 307, 308] ->
        loc = List.first(headers["location"] || [])

        if loc do
          # Suporta Location relativo
          next =
            if String.starts_with?(loc, "http"),
              do: loc,
              else: URI.merge(URI.parse(url), loc) |> URI.to_string()

          resolve_url(next, depth + 1)
        else
          {:error, "redirect (#{s}) sem header Location de #{url}"}
        end

      {:ok, _} ->
        # 200 ou outro — URL atual é a final
        {:ok, url}

      {:error, e} ->
        {:error, inspect(e)}
    end
  end

  # Extrai podcast_uuid (1º UUID) e episode_uuid (último UUID) da URL final
  defp extract_uuids(url) do
    uuids =
      ~r/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/
      |> Regex.scan(url)
      |> List.flatten()

    case uuids do
      [_ | _] -> {:ok, List.first(uuids), List.last(uuids)}
      []      -> {:error, "nenhum UUID na URL: #{url}"}
    end
  end

  # Caminho principal: busca o episódio com re-tentativas curtas inline para
  # absorver respostas truncadas/em cache da API PocketCasts. Persistindo,
  # devolve {:error, {:transient_feed, msg}} para o CollectWorker reagendar.
  defp fetch_episode_with_retry(podcast_uuid, episode_uuid, attempt \\ 1) do
    case fetch_episode(podcast_uuid, episode_uuid) do
      {:error, :not_in_feed} ->
        if attempt < @inline_feed_attempts do
          Process.sleep(@inline_feed_backoff_ms * attempt)
          fetch_episode_with_retry(podcast_uuid, episode_uuid, attempt + 1)
        else
          {:error, {:transient_feed, "episódio #{episode_uuid} não encontrado no feed"}}
        end

      other ->
        other
    end
  end

  # 2. Chamar API PocketCasts → CDN (redirect automático) → JSON com episódios.
  # Single-shot, sem retry — usado tanto pelo caminho principal (via wrapper)
  # como pela busca especulativa em podcasts conhecidos.
  # Req descomprime gzip e faz JSON decode automaticamente.
  defp fetch_episode(podcast_uuid, episode_uuid) do
    case fetch_podcast_episodes(podcast_uuid) do
      {:ok, %{episodes: episodes, podcast_info: podcast_info}} ->
        case Enum.find(episodes, &(&1["uuid"] == episode_uuid)) do
          nil -> {:error, :not_in_feed}
          ep  -> {:ok, ep, podcast_info}
        end

      {:not_modified, _} ->
        {:error, :not_in_feed}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Busca o feed completo de um podcast na API PocketCasts e devolve todos os
  episódios (não só um). Partilhado por `fetch_episode/2` (filtra por UUID) e
  pelo `FeedCheckWorker` (deteta episódios novos).

  Suporta conditional GET: passe `:etag` e/ou `:last_modified` em `opts` e, se o
  servidor honrar, devolve `{:not_modified, %{etag: ..., last_modified: ...}}`
  sem re-parsear o corpo. Devolve:

    * `{:ok, %{episodes: [...], podcast_info: %{...}, etag: ..., last_modified: ...}}`
    * `{:not_modified, %{etag: ..., last_modified: ...}}`
    * `{:error, reason}`
  """
  def fetch_podcast_episodes(podcast_uuid, opts \\ []) do
    headers =
      [{"user-agent", "Mozilla/5.0"}]
      |> maybe_header("if-none-match", Keyword.get(opts, :etag))
      |> maybe_header("if-modified-since", Keyword.get(opts, :last_modified))

    case Req.get("#{@api_base}/podcast/full/#{podcast_uuid}", headers: headers, retry: false) do
      {:ok, %{status: 304, headers: resp_headers}} ->
        {:not_modified, cache_headers(resp_headers)}

      {:ok, %{status: 200, body: data, headers: resp_headers}} ->
        parsed = ensure_map(data)
        podcast = parsed["podcast"] || %{}
        podcast_info = %{
          title:     podcast["title"],
          author:    podcast["author"],
          url:       podcast["url"],
          category:  podcast["category"],
          show_type: podcast["show_type"]
        }

        {:ok,
         Map.merge(cache_headers(resp_headers), %{
           episodes:     podcast["episodes"] || [],
           podcast_info: podcast_info
         })}

      {:ok, %{status: s}} ->
        {:error, "podcast API HTTP #{s}"}

      {:error, e} ->
        {:error, inspect(e)}
    end
  end

  defp maybe_header(headers, _name, nil), do: headers
  defp maybe_header(headers, _name, ""), do: headers
  defp maybe_header(headers, name, value), do: [{name, value} | headers]

  defp cache_headers(headers) do
    %{
      etag:          headers |> Map.get("etag", []) |> List.first(),
      last_modified: headers |> Map.get("last-modified", []) |> List.first()
    }
  end

  # Suporta tanto body já decodificado (map) quanto binary (gzip ou JSON raw)
  defp ensure_map(data) when is_map(data), do: data

  defp ensure_map(data) when is_binary(data) do
    case Jason.decode(data) do
      {:ok, map} -> map
      {:error, _} -> :zlib.gunzip(data) |> Jason.decode!()
    end
  end

  defp build_meta(ep, source_url, podcast_uuid, podcast_info) do
    title     = (ep["title"] || "unknown") |> String.replace(~r/[\r\n]+/, " ") |> String.trim()
    audio_url = ep["url"]
    dur_secs  = ep["duration"] |> then(&if(is_number(&1), do: trunc(&1), else: nil))
    published = ep["published"]
    author    = ep["author"] || podcast_info.author
    podcast   = ep["podcastTitle"] || podcast_info.title

    slug = Toscanini.EpisodeSlug.default(title)

    meta = %{
      title:            title,
      audio_url:        audio_url,
      podcast:          podcast,
      author:           author,
      uuid:             ep["uuid"],
      podcast_uuid:     podcast_uuid,
      podcast_url:      podcast_info.url,
      podcast_category: podcast_info.category,
      podcast_show_type: podcast_info.show_type,
      published:        published,
      duration_secs:    dur_secs,
      slug:             slug,
      source_url:       if(ep["uuid"], do: share_url(ep["uuid"]), else: source_url)
    }

    if audio_url, do: {:ok, meta}, else: {:error, "episódio sem URL de áudio"}
  end

  # The API duration is feed metadata and can be wrong (see Toscanini.AudioDuration).
  defp with_measured_duration(meta, mp3_path) do
    measured = Toscanini.AudioDuration.effective(meta.duration_secs, mp3_path, meta.slug)
    Map.merge(meta, %{duration_secs: measured, duration_secs_meta: meta.duration_secs})
  end

  defp download_audio(audio_url, outdir, slug) do
    path = Path.join(outdir, "#{slug}.mp3")
    File.mkdir_p!(outdir)

    # verify: :verify_none SÓ no download do áudio. O Erlang/OTP 27 (:ssl) rejeita
    # certos certs de CDNs (ex.: anchor.fm) que o OpenSSL aceita, com
    # {:tls_alert, {:unsupported_certificate, key_usage_mismatch}}. O conteúdo é
    # áudio público e não enviamos credenciais, então o risco é baixo. As chamadas
    # de API (resolve_url/fetch_episode) mantêm verificação de certificado total.
    opts = [
      into: File.stream!(path),
      max_redirects: 10,
      connect_options: [transport_opts: [verify: :verify_none]]
    ]

    case Req.get(audio_url, opts) do
      {:ok, %{status: 200}} -> {:ok, path}
      {:ok, %{status: s}}   -> {:error, "download HTTP #{s}"}
      {:error, e}           -> {:error, inspect(e)}
    end
  end

  defp write_json(outdir, meta) do
    json_path = Path.join(outdir, "#{meta.slug}.json")

    existing =
      case File.read(json_path) do
        {:ok, raw} ->
          case Jason.decode(raw) do
            {:ok, map} when is_map(map) -> map
            _ -> %{}
          end
        _ -> %{}
      end

    # JSON de outro episódio (coletas anteriores à 0.2.72 gravavam por cima numa
    # colisão de slug): não herdar a transcrição nem o resumo dele.
    existing =
      if get_in(existing, ["metadata", "uuid"]) in [nil, meta.uuid], do: existing, else: %{}

    # Campos frescos da API — nil significa "não disponível": preservar existente
    fresh_metadata = %{
      "podcast"            => meta.podcast,
      "podcast_uuid"       => meta.podcast_uuid,
      "podcast_site"       => meta.podcast_url,
      "podcast_type"       => meta.podcast_show_type,
      "podcast_categories" => meta.podcast_category,
      "title"              => meta.title,
      "author"             => meta.author,
      "published"          => meta.published,
      "duration"           => format_duration(meta.duration_secs),
      "uuid"               => meta.uuid,
      "source_url"         => meta.source_url,
      "source"             => "pocketcasts"
    }

    # Frescos não-nil têm prioridade; nil preserva o valor existente
    merged_metadata =
      Map.merge(
        Map.get(existing, "metadata", %{}),
        Map.reject(fresh_metadata, fn {_, v} -> is_nil(v) end)
      )

    # Preservar todos os campos existentes (title/lang/summary/etc. do summarize)
    # Só sobrescrever version e metadata com dados frescos
    data =
      existing
      |> Map.merge(%{"version" => 1, "metadata" => merged_metadata})
      |> Map.put_new("transcript", nil)

    File.write!(json_path, Jason.encode!(data, pretty: true))
    {:ok, json_path}
  end

  defp format_duration(nil), do: nil

  defp format_duration(secs) do
    h = div(secs, 3600)
    m = secs |> rem(3600) |> div(60)
    s = rem(secs, 60)
    :io_lib.format("~2..0B:~2..0B:~2..0B", [h, m, s]) |> to_string()
  end

  # Percent-encodes non-ASCII bytes in the URL path, byte by byte.
  # Handles Latin-1 bytes (e.g. 0xE3 from Location headers) and invalid UTF-8 without crashing.
  # Already-encoded sequences (%C3%A3) are all ASCII and are left untouched.
  defp encode_nonascii_path(url) do
    uri = URI.parse(url)
    encoded_path =
      (uri.path || "/")
      |> :binary.bin_to_list()
      |> Enum.map_join(fn
        byte when byte > 127 -> "%" <> (byte |> Integer.to_string(16) |> String.upcase())
        byte -> <<byte>>
      end)
    %{uri | path: encoded_path} |> URI.to_string()
  end

  # Fallback para URLs como pca.st/episode/UUID onde só existe o episode UUID
  # no path. Faz GET à página e extrai o og:url que contém ambos os UUIDs.
  defp fetch_og_url(url) do
    opts = [headers: [{"user-agent", "Mozilla/5.0"}]]
    case Req.get(url, opts) do
      {:ok, %{body: body}} when is_binary(body) ->
        case Regex.run(~r/property="og:url"\s+content="([^"]+)"/, body) do
          [_, og_url] ->
            case extract_uuids(og_url) do
              {:ok, p, e} when p != e -> {og_url, p, e}
              _                       -> {url, nil, nil}
            end
          _ -> {url, nil, nil}
        end
      _ -> {url, nil, nil}
    end
  end

  # Tenta resolver a URL via redirects/og:url. Se falhar e houver um UUID único,
  # procura o episódio nos podcasts já conhecidos (ficheiros colectados).
  defp resolve_or_search(url) do
    # Primeiro: tentar redirect + og:url (caminho original)
    resolved =
      case resolve_url(url) do
        {:ok, final} ->
          case extract_uuids(final) do
            {:ok, p, e} when p != e -> {final, p, e}
            _ -> fetch_og_url(final)
          end
        _ -> {url, nil, nil}
      end

    case resolved do
      {_, p, _} when not is_nil(p) ->
        resolved

      _ ->
        # Fallback: UUID único → tentar como episode_uuid nos podcasts conhecidos
        case extract_uuids(url) do
          {:ok, ep_uuid, ep_uuid} ->
            case search_known_podcasts(ep_uuid) do
              {:ok, podcast_uuid} -> {url, podcast_uuid, ep_uuid}
              _ -> {url, nil, nil}
            end
          _ -> {url, nil, nil}
        end
    end
  end

  # Procura um episódio pelo UUID em todos os podcasts já colectados.
  # Lê podcast_uuids dos JSONs locais, depois tenta cada um na API.
  defp search_known_podcasts(episode_uuid) do
    require Logger
    collected_dir = Application.get_env(:toscanini, :collected_dir)

    podcast_uuids =
      Path.wildcard(Path.join(collected_dir, "*.json"))
      |> Enum.reduce(MapSet.new(), fn path, acc ->
        case File.read(path) do
          {:ok, raw} ->
            case Jason.decode(raw) do
              {:ok, %{"metadata" => %{"podcast_uuid" => puuid}}} when is_binary(puuid) ->
                MapSet.put(acc, puuid)
              _ -> acc
            end
          _ -> acc
        end
      end)
      |> MapSet.to_list()

    Logger.info("[Pocketcasts] searching #{length(podcast_uuids)} known podcasts for episode #{episode_uuid}")

    # Tenta cada podcast em paralelo (max 10 concorrentes) — single-shot, sem retry.
    podcast_uuids
    |> Task.async_stream(
      fn puuid ->
        case fetch_episode(puuid, episode_uuid) do
          {:ok, _, _} -> {:found, puuid}
          _ -> :not_found
        end
      end,
      max_concurrency: 10,
      timeout: 15_000,
      on_timeout: :kill_task
    )
    |> Enum.find_value(fn
      {:ok, {:found, puuid}} -> {:ok, puuid}
      _ -> nil
    end)
    |> case do
      {:ok, puuid} ->
        Logger.info("[Pocketcasts] found episode #{episode_uuid} in podcast #{puuid}")
        {:ok, puuid}
      nil ->
        Logger.warning("[Pocketcasts] episode #{episode_uuid} not found in any known podcast")
        {:error, "episode not found in known podcasts"}
    end
  end

end
