defmodule Toscanini.Workers.SubscriptionsMirrorWorker do
  @moduledoc """
  Leva o `SUBSCRIPTIONS.md` ao GitHub a partir de um clone só dele
  (`Feeds.Backup.mirror_dir/0`, por padrão `data/subscriptions-mirror`), para não
  deixar modificado nem puxar código no clone de onde o serviço roda.

  Cada execução:

    1. clona o repo se o clone espelho não existir (remote = o `origin` do clone
       do serviço, ou `:subscriptions_mirror_remote`);
    2. `fetch` + `reset --hard` no branch remoto. Ninguém edita o espelho à mão,
       então descartar o estado local é seguro e evita rebase;
    3. regrava o arquivo a partir do banco (`Backup.current_content/0`);
    4. commita e dá push só se o arquivo mudou.

  Push rejeitado (outro push entrou no meio) volta como erro e o Oban tenta de
  novo; a tentativa seguinte recomeça do `fetch`, então o resultado é sempre o
  estado do banco em cima do branch remoto mais novo.

  Agendado por `Feeds.Backup.sync/0` com atraso e `unique`: mudanças seguidas
  viram um commit só. Fila `git_commit` (limite 1), a mesma dos outros commits
  do serviço. A autenticação é a do remote (host alias em `~/.ssh/config`).
  """
  use Oban.Worker,
    queue: :git_commit,
    max_attempts: 10,
    unique: [period: 60, states: [:available, :scheduled]]

  require Logger

  alias Toscanini.{Repo, FeedSubscription}
  alias Toscanini.Feeds.Backup

  @git_env [{"GIT_TERMINAL_PROMPT", "0"}]

  @impl Oban.Worker
  def perform(_job) do
    case Backup.mirror_dir() do
      nil -> :ok
      dir -> run(dir)
    end
  end

  @doc """
  Sincroniza o espelho em `dir`. Devolve `:ok` (com ou sem commit) ou
  `{:error, reason}`. Público para os testes.
  """
  def run(dir) do
    branch = Application.get_env(:toscanini, :subscriptions_mirror_branch, "main")
    file = Backup.file_name()

    with :ok <- ensure_clone(dir),
         {:ok, _} <- git(dir, ["fetch", "--quiet", "origin", branch]),
         {:ok, _} <- git(dir, ["reset", "--hard", "--quiet", "origin/" <> branch]),
         :ok <- write(Path.join(dir, file), Backup.current_content()),
         {:ok, status} <- git(dir, ["status", "--porcelain", "--", file]) do
      if status == "" do
        Logger.info("[SubscriptionsMirror] #{file} já está em dia")
        :ok
      else
        commit_and_push(dir, file, branch)
      end
    end
  end

  defp ensure_clone(dir) do
    if File.dir?(Path.join(dir, ".git")) do
      :ok
    else
      with {:ok, remote} <- remote_url(),
           :ok <- File.mkdir_p(Path.dirname(dir)),
           {:ok, _} <- git(File.cwd!(), ["clone", "--quiet", remote, dir]) do
        Logger.info("[SubscriptionsMirror] clone criado em #{dir}")
        :ok
      end
    end
  end

  defp remote_url do
    case Application.get_env(:toscanini, :subscriptions_mirror_remote) do
      nil -> git(File.cwd!(), ["remote", "get-url", "origin"])
      url -> {:ok, url}
    end
  end

  defp write(path, content) do
    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, "não consegui gravar #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp commit_and_push(dir, file, branch) do
    n = Repo.aggregate(FeedSubscription, :count)

    msg =
      "#{file}: espelho atualizado (#{n} assinaturas, gerado de data/orchestrator.db em #{Date.utc_today()})"

    with {:ok, _} <- git(dir, ["add", "--", file]),
         {:ok, _} <- git(dir, ["commit", "--quiet", "-m", msg]),
         {:ok, _} <- git(dir, ["push", "--quiet", "origin", "HEAD:" <> branch]) do
      Logger.info("[SubscriptionsMirror] #{file} enviado (#{n} assinaturas)")
      :ok
    end
  end

  defp git(dir, args) do
    case System.cmd("git", args, cd: dir, env: @git_env, stderr_to_stdout: true) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, status} -> {:error, "git #{hd(args)} falhou (#{status}): #{String.trim(out)}"}
    end
  end
end
