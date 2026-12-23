defmodule Toscanini.EpisodeSlug do
  @moduledoc """
  Slug de cada episódio, com um dono só.

  O slug dá nome ao MP3 e ao JSON coletados, ao arquivo no Vox e à chave no S3. Ele
  sai do título cortado em 80 caracteres, então "… pt1" e "… pt2" de um título longo
  ficavam iguais, e o segundo episódio era descartado como duplicado, sem aviso.

  `claim/3` reserva o slug para o episódio (tabela `episode_slugs`, única por slug e
  por episódio). Slug ocupado por OUTRO episódio não descarta nada: o episódio recebe
  outro (`candidates/2`) e a troca é informada em `slug_adjusted`/`slug_conflict_with`.
  Duplicata é só o mesmo episódio, já processado ou em processo por outro pipeline.

  Slugs anteriores à tabela são achados em `pipelines` (`results.collect.slug`).
  """
  use Ecto.Schema
  import Ecto.Query
  alias Toscanini.{Pipeline, Repo}

  @max 80
  @tail_max 28
  # Um pipeline nestes estados tem (ou vai ter) o episódio publicado.
  @active ~w(queued running retrying parked done)

  @primary_key {:slug, :string, autogenerate: false}
  schema "episode_slugs" do
    field :episode_key,   :string
    field :pipeline_id,   :string
    field :wanted_slug,   :string
    field :conflict_with, :string
    timestamps()
  end

  # ── Slugs a partir do título ────────────────────────────────────────────────

  @doc "Slug padrão: título normalizado, cortado em 80 caracteres."
  def default(title), do: title |> normalize() |> String.slice(0, @max)

  @doc "Slugs a tentar, em ordem: o padrão, o que preserva o fim do título e o com id."
  def candidates(title, episode_key) do
    Enum.uniq([default(title), keep_tail(title), with_id(title, episode_key)])
  end

  @doc "Slug proposto por um cliente: minúsculas, números e hífens simples, até 80."
  def valid?(slug) do
    is_binary(slug) and String.length(slug) <= @max and
      Regex.match?(~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/, slug)
  end

  defp normalize(title) do
    title
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/[^a-z0-9 ]+/, "")
    |> String.replace(~r/\s+/, "-")
    |> String.trim("-")
  end

  # Título longo: encurta o meio e guarda o fim, onde fica o "ep-108-interview-41-pt2".
  defp keep_tail(title) do
    full = normalize(title)

    if String.length(full) <= @max do
      full
    else
      words = String.split(full, "-", trim: true)
      tail = words |> Enum.reverse() |> take_words(@tail_max) |> Enum.reverse()
      head = words |> Enum.drop(-length(tail)) |> take_words(@max - 1 - joined_length(tail))

      case Enum.join(head ++ tail, "-") do
        "" -> default(title)
        slug -> slug
      end
    end
  end

  defp with_id(title, episode_key) do
    id =
      if Regex.match?(~r/\A[0-9a-f]{8}-/, episode_key),
        do: String.slice(episode_key, 0, 8),
        else: :crypto.hash(:sha256, episode_key) |> Base.encode16(case: :lower) |> String.slice(0, 8)

    base = title |> normalize() |> String.slice(0, @max - 9) |> String.trim("-")
    String.trim("#{base}-#{id}", "-")
  end

  defp take_words(words, max) do
    words
    |> Enum.reduce_while({[], -1}, fn word, {acc, size} ->
      size = size + 1 + String.length(word)
      if size <= max, do: {:cont, {[word | acc], size}}, else: {:halt, {acc, size}}
    end)
    |> elem(0)
    |> Enum.reverse()
  end

  defp joined_length(words), do: words |> Enum.join("-") |> String.length()

  # ── Reserva ─────────────────────────────────────────────────────────────────

  @doc "Identidade do episódio: UUID do PocketCasts ou id do YouTube; sem isso, a URL."
  def episode_key(%{uuid: uuid}) when is_binary(uuid) and uuid != "", do: uuid
  def episode_key(%{source_url: url}), do: url

  @doc """
  Reserva o slug de `meta` para o pipeline. Opções: `:slug` (proposto pelo cliente),
  `:force` (reprocessar o mesmo episódio) e `:strict` (slug proposto ocupado é erro em
  vez de ajuste).

    * `{:ok, info}` — `info` vai para `results.slug` (ver `info/1`)
    * `{:duplicate, slug, pipeline_id}` — mesmo episódio, outro pipeline
    * `{:conflict, %{slug, conflict_with, suggested_slug}}` — só com `:strict`
  """
  def claim(meta, pipeline_id, opts \\ []) do
    key = episode_key(meta)
    proposed = opts[:slug]

    case current(meta, key) do
      nil ->
        reserve(meta, key, pipeline_id, proposed, opts)

      %{pipeline_id: ^pipeline_id} = row ->
        {:ok, info(row)}

      %{pipeline_id: owner} = row ->
        cond do
          not active?(owner) and proposed not in [nil, row.slug] ->
            # Nunca chegou a sair: o episódio pode trocar de slug.
            Repo.delete_all(from s in __MODULE__, where: s.slug == ^row.slug and s.pipeline_id == ^owner)
            reserve(meta, key, pipeline_id, proposed, opts)

          active?(owner) and opts[:force] != true ->
            {:duplicate, row.slug, owner}

          opts[:strict] == true and proposed not in [nil, row.slug] ->
            {:conflict, %{slug: proposed, conflict_with: key, suggested_slug: row.slug}}

          true ->
            take_over(row, pipeline_id)
        end
    end
  end

  @doc "Slug proposto sem metadados do episódio: só dá para saber se está ocupado."
  def taken?(slug), do: owner(slug, nil, nil) != nil

  defp reserve(meta, key, pipeline_id, proposed, opts) do
    conflict = proposed && owner(proposed, key, meta.title)

    cond do
      conflict && conflict.episode_key != key && opts[:strict] == true ->
        {free, _} = first_free(meta, key, candidates(meta.title, key))
        {:conflict, %{slug: proposed, conflict_with: conflict.episode_key, suggested_slug: free}}

      true ->
        list = Enum.reject([proposed | candidates(meta.title, key)], &(&1 in [nil, ""]))
        {slug, blocked_by} = first_free(meta, key, list)

        row = %{
          slug: slug,
          episode_key: key,
          pipeline_id: pipeline_id,
          wanted_slug: if(blocked_by, do: hd(list)),
          conflict_with: blocked_by
        }

        insert(row, meta, pipeline_id, opts)
    end
  end

  # Primeiro candidato livre e, se o preferido estava ocupado, de quem ele é.
  defp first_free(meta, key, [first | _] = list) do
    slug =
      Enum.find(list, List.last(list), fn candidate ->
        case owner(candidate, key, meta.title) do
          nil -> true
          %{episode_key: k} -> k == key
        end
      end)

    if slug == first, do: {slug, nil}, else: {slug, owner(first, key, meta.title).episode_key}
  end

  # Os índices únicos decidem entre dois envios simultâneos: quem perde recomeça e já
  # encontra a reserva do outro.
  defp insert(row, meta, pipeline_id, opts) do
    now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)
    entry = Map.merge(row, %{inserted_at: now, updated_at: now})
    tries = Keyword.get(opts, :tries, 5)

    case Repo.insert_all(__MODULE__, [entry], on_conflict: :nothing) do
      {1, _} -> {:ok, info(row)}
      {0, _} when tries > 0 -> claim(meta, pipeline_id, Keyword.put(opts, :tries, tries - 1))
      {0, _} -> raise "não foi possível reservar slug para #{row.episode_key} (#{row.slug})"
    end
  end

  defp take_over(row, pipeline_id) do
    from(s in __MODULE__, where: s.slug == ^row.slug)
    |> Repo.update_all(set: [pipeline_id: pipeline_id])

    {:ok, info(row)}
  end

  # Reserva atual do episódio. Se ele é anterior à tabela, a reserva nasce aqui.
  defp current(meta, key) do
    case Repo.get_by(__MODULE__, episode_key: key) do
      nil ->
        slug = default(meta.title)

        case owner(slug, key, meta.title) do
          %{episode_key: ^key, pipeline_id: pid} ->
            now = NaiveDateTime.utc_now() |> NaiveDateTime.truncate(:second)

            Repo.insert_all(
              __MODULE__,
              [%{slug: slug, episode_key: key, pipeline_id: pid, inserted_at: now, updated_at: now}],
              on_conflict: :nothing
            )

            Repo.get_by(__MODULE__, episode_key: key)

          _ ->
            nil
        end

      row ->
        row
    end
  end

  defp active?(pipeline_id) do
    case Repo.get(Pipeline, pipeline_id) do
      %Pipeline{status: status} = p when status in @active ->
        not skipped?(Pipeline.get_results(p))

      _ ->
        false
    end
  end

  # Dono do slug: a reserva ou, antes da tabela, o pipeline que o usou.
  defp owner("", _key, _title), do: nil

  defp owner(slug, key, title) do
    case Repo.get(__MODULE__, slug) do
      nil -> legacy_owner(slug, key, title)
      row -> %{episode_key: row.episode_key, pipeline_id: row.pipeline_id}
    end
  end

  defp legacy_owner(slug, key, title) do
    sql = """
    SELECT id FROM pipelines
    WHERE status IN ('queued', 'running', 'retrying', 'parked', 'done')
      AND json_valid(results)
      AND json_extract(results, '$.collect.slug') = ?
      AND json_extract(results, '$.skipped_reason') IS NULL
    ORDER BY inserted_at ASC
    LIMIT 1
    """

    case Repo.query!(sql, [slug]).rows do
      [[id]] ->
        pipeline = Repo.get!(Pipeline, id)
        %{episode_key: legacy_key(pipeline, key, title), pipeline_id: id}

      [] ->
        nil
    end
  end

  # O JSON publicado vem primeiro: o da coleta podia ser regravado pelo episódio que
  # colidia (a coleta escrevia antes de procurar a duplicata). Sem id em lugar nenhum,
  # título igual conta como o mesmo episódio.
  defp legacy_key(pipeline, key, title) do
    results = Pipeline.get_results(pipeline)
    collect = results["collect"] || %{}

    json_uuid(get_in(results, ["write_files", "dest_json"])) ||
      url_key(Pipeline.get_params(pipeline)["url"]) ||
      json_uuid(collect["json"]) ||
      if(title && collect["title"] == title, do: key) ||
      "pipeline:#{pipeline.id}"
  end

  defp json_uuid(path) when is_binary(path) do
    with {:ok, raw} <- File.read(path),
         {:ok, %{"metadata" => %{"uuid" => uuid}}} when is_binary(uuid) and uuid != "" <- Jason.decode(raw) do
      uuid
    else
      _ -> nil
    end
  end

  defp json_uuid(_), do: nil

  defp url_key(url) when is_binary(url) do
    case Regex.run(~r"/episode/([0-9a-f-]{36})", url) || Regex.run(~r"(?:[?&]v=|youtu\.be/)([\w-]{11})", url) do
      [_, id] -> id
      _ -> nil
    end
  end

  defp url_key(_), do: nil

  # ── O que os clientes veem ──────────────────────────────────────────────────

  @doc "Campos guardados em `results.slug` do pipeline."
  def info(row) do
    %{
      "slug" => row.slug,
      "slug_adjusted" => Map.get(row, :wanted_slug) != nil,
      "slug_wanted" => Map.get(row, :wanted_slug),
      "slug_conflict_with" => Map.get(row, :conflict_with)
    }
  end

  @doc """
  Slug e desfecho de um pipeline, iguais em `/jobs`, `/batch` e `/pipelines/find`.
  `outcome`: `"processed"`, `"duplicate"` (mesmo episódio, ver `duplicate_of`),
  `"skipped"` (descartado por slug antes da 0.2.72; pode ser reenviado) ou `nil`
  enquanto não termina.
  """
  def public_fields(%Pipeline{} = pipeline) do
    results = Pipeline.get_results(pipeline)
    info = results["slug"] || %{}

    %{
      slug: info["slug"] || get_in(results, ["collect", "slug"]),
      slug_adjusted: info["slug_adjusted"] == true,
      slug_conflict_with: info["slug_conflict_with"],
      outcome: outcome(pipeline.status, results),
      duplicate_of: results["duplicate_of"]
    }
  end

  defp outcome("done", %{"skipped_reason" => "duplicate_episode"}), do: "duplicate"
  defp outcome("done", %{"skipped_reason" => _}), do: "skipped"
  defp outcome("done", _), do: "processed"
  defp outcome(_, _), do: nil

  defp skipped?(results), do: Map.has_key?(results, "skipped_reason")
end
