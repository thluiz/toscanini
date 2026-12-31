defmodule Toscanini.Feeds.Backup do
  @moduledoc """
  Espelho em Markdown da configuração das assinaturas de feed (`SUBSCRIPTIONS.md`,
  na raiz do repositório) e a restauração a partir dele.

  O banco (`data/orchestrator.db`) não tem backup: quase tudo nele é transacional
  (`oban_jobs`), exceto `feed_subscriptions`, que é configuração. Sempre que uma
  assinatura é criada, alterada ou removida (`Feeds.subscribe/2`,
  `Feeds.update_subscription/2`, `Feeds.delete_subscription/1`), `sync/0` agenda o
  `Workers.SubscriptionsMirrorWorker`, que regrava o arquivo a partir do banco num
  clone só dele (`mirror_dir/0`, por padrão `data/subscriptions-mirror`) e faz commit
  e push. O clone de onde o serviço roda não é tocado: nem fica modificado, nem
  puxa código. `restore/2` (via `mix toscanini.restore_subscriptions`) recria as
  assinaturas a partir do arquivo.

  O arquivo não guarda o watermark (`last_published_at`, `last_episode_uuid`,
  `last_checked_at`, etag): muda a cada checagem e geraria ruído. Na restauração
  cada assinatura passa por `Feeds.subscribe/2`, que grava um watermark novo
  (episódio mais recente do feed) sem processar o catálogo (backfill off).

  Agendar o espelho nunca derruba a operação que o chamou: falha só vira log.
  """
  import Ecto.Query
  require Logger

  alias Toscanini.{Repo, Feeds, FeedSubscription}
  alias Toscanini.Workers.SubscriptionsMirrorWorker

  @file_name "SUBSCRIPTIONS.md"
  @default_mirror_dir "data/subscriptions-mirror"
  # Atraso do job: mudanças seguidas (ex.: várias assinaturas de uma vez) caem no
  # mesmo job `unique` e viram um commit só.
  @debounce_s 30
  # 10 colunas desde a v0.2.78 (`premium` no fim); eram 9 desde a v0.2.62 (`lives`) e 8 antes.
  # Os arquivos antigos ainda são aceitos na leitura: coluna que falta = não, que era o
  # comportamento daquela época.
  @columns 10
  @legacy_columns [8, 9]

  @doc "Nome do arquivo, igual no clone espelho e na raiz do repo."
  def file_name, do: @file_name

  @doc """
  Diretório do clone espelho (relativo ao WorkingDirectory do serviço, que é a raiz
  do repo; `data/` está no `.gitignore`). `nil` desliga o espelho; o ambiente de
  teste faz isso.
  """
  def mirror_dir, do: Application.get_env(:toscanini, :subscriptions_mirror_dir, @default_mirror_dir)

  @doc "Caminho do `SUBSCRIPTIONS.md` dentro do clone espelho, ou `nil` com o espelho desligado."
  def path do
    case mirror_dir() do
      nil -> nil
      dir -> Path.join(dir, @file_name)
    end
  end

  # ---- Escrita --------------------------------------------------------------

  @doc """
  Agenda a atualização do espelho (`Workers.SubscriptionsMirrorWorker`, fila
  `git_commit`). Devolve `:ok`, `:disabled` ou `{:error, reason}`; nunca levanta.
  Chamadas seguidas dentro da janela do `unique` reaproveitam o job já agendado.
  """
  def sync do
    case mirror_dir() do
      nil ->
        :disabled

      _dir ->
        case Oban.insert(SubscriptionsMirrorWorker.new(%{}, schedule_in: @debounce_s)) do
          {:ok, _job} ->
            :ok

          {:error, reason} = e ->
            Logger.warning("[Feeds.Backup] não consegui agendar o espelho: #{inspect(reason)}")
            e
        end
    end
  rescue
    e ->
      Logger.warning("[Feeds.Backup] sync falhou: #{Exception.message(e)}")
      {:error, e}
  end

  @doc "Conteúdo do `SUBSCRIPTIONS.md` para o estado atual do banco."
  def current_content, do: render(list())

  defp list do
    Repo.all(from s in FeedSubscription, order_by: [asc: fragment("lower(?)", s.title), asc: s.feed_ref])
  end

  # ---- Formato --------------------------------------------------------------

  @doc "Renderiza a lista de assinaturas como o conteúdo do `SUBSCRIPTIONS.md`."
  def render(subs) do
    header = """
    # Inscrições de feeds

    Backup da configuração da tabela `feed_subscriptions`, regravado a partir do banco e enviado ao git automaticamente quando uma assinatura é criada, alterada ou removida. Não editar à mão: a próxima escrita sobrescreve.

    Não inclui a marca do último episódio visto (`last_episode_uuid`, `last_published_at`, `last_checked_at`), que muda a cada checagem. Na restauração, cada assinatura ganha uma marca nova (o episódio mais recente do feed), sem reprocessar o catálogo.

    Restaurar: `mix ecto.migrate` num banco vazio e depois `mix toscanini.restore_subscriptions` (opções `--file` e `--dry-run`).

    `lives` (só YouTube): sim = lê também as lives do canal e processa a gravação depois que acabam. `premium`: sim = o resumo usa o modelo do caso `podcast/episode-premium`.

    | Título | source | feed_ref | active | auto_annotate | check_days | hot (min) | idle (min) | lives | premium |
    |---|---|---|---|---|---|---|---|---|---|
    """

    rows =
      Enum.map(subs, fn s ->
        "| #{esc(s.title)} | #{s.source} | `#{s.feed_ref}` | #{yn(s.active)} | #{yn(s.auto_annotate)} | " <>
          "#{days(s)} | #{s.hot_interval_min} | #{s.idle_interval_min} | #{yn(s.include_lives)} | #{yn(s.premium_summary)} |\n"
      end)

    header <> Enum.join(rows)
  end

  defp yn(true), do: "sim"
  defp yn(_), do: "não"

  defp days(sub) do
    case FeedSubscription.check_days(sub) do
      [] -> "nenhum"
      list -> Enum.join(list, ",")
    end
  end

  defp esc(nil), do: ""
  defp esc(s), do: s |> to_string() |> String.replace("|", "\\|") |> String.replace(~r/\s*\n\s*/, " ")

  # ---- Leitura --------------------------------------------------------------

  @doc """
  Lê as linhas da tabela de um `SUBSCRIPTIONS.md`. Devolve `{:ok, [attrs]}` com os
  campos prontos para `Feeds.subscribe/2`, ou `{:error, {numero_da_linha, motivo}}`.
  """
  def parse(content) when is_binary(content) do
    content
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _} -> data_row?(line) end)
    |> Enum.reduce_while({:ok, []}, fn {line, n}, {:ok, acc} ->
      case parse_row(line) do
        {:ok, attrs} -> {:cont, {:ok, [attrs | acc]}}
        {:error, reason} -> {:halt, {:error, {n, reason}}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp data_row?("| Título" <> _), do: false
  defp data_row?("|---" <> _), do: false
  defp data_row?("|" <> _), do: true
  defp data_row?(_), do: false

  defp parse_row(line) do
    cells =
      line
      |> String.trim()
      |> String.trim_leading("|")
      |> String.trim_trailing("|")
      |> String.split(~r/(?<!\\)\|/)
      |> Enum.map(&(&1 |> String.trim() |> String.replace("\\|", "|")))

    with true <- length(cells) in [@columns | @legacy_columns] || {:error, {:expected_columns, @columns, length(cells)}},
         [title, source, feed_ref, active, auto, days, hot, idle | rest] = cells,
         feed_ref = String.trim(feed_ref, "`"),
         true <- feed_ref != "" || {:error, :empty_feed_ref},
         {:ok, active} <- yn_parse(active),
         {:ok, auto} <- yn_parse(auto),
         {:ok, hot} <- int_parse(hot),
         {:ok, idle} <- int_parse(idle),
         {:ok, lives} <- optional_yn(Enum.at(rest, 0)),
         {:ok, premium} <- optional_yn(Enum.at(rest, 1)) do
      {:ok,
       %{
         title: if(title == "", do: nil, else: title),
         source: source,
         feed_ref: feed_ref,
         active: active,
         auto_annotate: auto,
         premium_summary: premium,
         # explícito também no arquivo antigo (false): sem isso o subscribe/2 criaria
         # as de YouTube com lives ligadas
         include_lives: lives,
         # lista explícita (mesmo []): impede a inferência de janela no subscribe
         check_days: days_parse(days),
         hot_interval_min: hot,
         idle_interval_min: idle
       }}
    else
      {:error, _} = e -> e
    end
  end

  defp yn_parse("sim"), do: {:ok, true}
  defp yn_parse("não"), do: {:ok, false}
  defp yn_parse(other), do: {:error, {:bad_boolean, other}}

  # Coluna que o arquivo antigo não tem.
  defp optional_yn(nil), do: {:ok, false}
  defp optional_yn(cell), do: yn_parse(cell)

  defp int_parse(str) do
    case Integer.parse(str) do
      {n, ""} when n > 0 -> {:ok, n}
      _ -> {:error, {:bad_integer, str}}
    end
  end

  defp days_parse("nenhum"), do: []
  # Rótulo antigo de check_days vazio (antes da v0.2.56, quando vazio = hot sempre ligado).
  defp days_parse("sempre"), do: []
  defp days_parse(str), do: str |> String.split(",", trim: true) |> Enum.map(&String.trim/1)

  # ---- Restauração ----------------------------------------------------------

  @doc """
  Recria as assinaturas de `rows` (saída de `parse/1`). Pula as que já existem
  (mesmo `source` + `feed_ref`). Não reescreve o arquivo durante a restauração.

  Opções: `:dry_run` (só conta), `:subscribe` (função de 2 aridades, para teste).
  Devolve `%{restored: n, skipped: n, failed: [{feed_ref, motivo}]}`.
  """
  def restore(rows, opts \\ []) do
    dry_run? = Keyword.get(opts, :dry_run, false)
    subscribe = Keyword.get(opts, :subscribe, &Feeds.subscribe/2)

    Enum.reduce(rows, %{restored: 0, skipped: 0, failed: []}, fn attrs, acc ->
      cond do
        Repo.get_by(FeedSubscription, source: attrs.source, feed_ref: attrs.feed_ref) ->
          %{acc | skipped: acc.skipped + 1}

        dry_run? ->
          %{acc | restored: acc.restored + 1}

        true ->
          case subscribe.(attrs, sync: false) do
            {:ok, _sub} -> %{acc | restored: acc.restored + 1}
            {:error, reason} -> %{acc | failed: acc.failed ++ [{attrs.feed_ref, reason}]}
          end
      end
    end)
  end
end
