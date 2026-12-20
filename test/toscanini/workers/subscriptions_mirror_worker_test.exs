defmodule Toscanini.Workers.SubscriptionsMirrorWorkerTest do
  @moduledoc """
  Roda o worker contra um remote local (`git init --bare` num diretório
  temporário), sem rede. O banco é o sandbox de teste.
  """
  use Toscanini.DataCase, async: false

  alias Toscanini.{Repo, FeedSubscription}
  alias Toscanini.Feeds.Backup
  alias Toscanini.Workers.SubscriptionsMirrorWorker, as: Worker

  @moduletag :tmp_dir

  setup %{tmp_dir: tmp} do
    remote = Path.join(tmp, "remote.git")
    seed = Path.join(tmp, "seed")
    mirror = Path.join(tmp, "mirror")

    git!(tmp, ["init", "--quiet", "--bare", "--initial-branch=main", remote])
    git!(tmp, ["clone", "--quiet", remote, seed])
    File.write!(Path.join(seed, "SUBSCRIPTIONS.md"), "versão antiga\n")
    File.write!(Path.join(seed, "README.md"), "repo de código\n")
    git!(seed, ["add", "."])
    commit!(seed, "seed")
    git!(seed, ["push", "--quiet", "origin", "HEAD:main"])

    Application.put_env(:toscanini, :subscriptions_mirror_remote, remote)
    on_exit(fn -> Application.delete_env(:toscanini, :subscriptions_mirror_remote) end)

    %{remote: remote, seed: seed, mirror: mirror}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    String.trim(out)
  end

  # Identidade explícita: o teste não depende do ~/.gitconfig de quem roda.
  @identity [
    {"GIT_AUTHOR_NAME", "Test"},
    {"GIT_AUTHOR_EMAIL", "test@example.com"},
    {"GIT_COMMITTER_NAME", "Test"},
    {"GIT_COMMITTER_EMAIL", "test@example.com"}
  ]

  defp commit!(dir, msg) do
    {_, 0} = System.cmd("git", ["commit", "--quiet", "-m", msg], cd: dir, env: @identity)
    :ok
  end

  defp remote_file(remote, path), do: git!(remote, ["show", "main:" <> path])

  defp remote_commits(remote),
    do: remote |> git!(["rev-list", "--count", "main"]) |> String.to_integer()

  defp insert_sub!(title, feed_ref) do
    %FeedSubscription{id: Ecto.UUID.generate()}
    |> FeedSubscription.changeset(%{title: title, feed_ref: feed_ref, source: "pocketcasts"})
    |> Repo.insert!()
  end

  # O worker herda o ambiente do processo: os commits dele usam esta identidade.
  defp with_identity(fun) do
    Enum.each(@identity, fn {k, v} -> System.put_env(k, v) end)

    try do
      fun.()
    after
      Enum.each(@identity, fn {k, _} -> System.delete_env(k) end)
    end
  end

  test "sem clone: clona, regrava do banco, commita e dá push", %{remote: remote, mirror: mirror} do
    insert_sub!("Naruhodo", "naru-1")

    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    assert File.dir?(Path.join(mirror, ".git"))
    assert remote_file(remote, "SUBSCRIPTIONS.md") == String.trim(Backup.current_content())
    assert remote_file(remote, "SUBSCRIPTIONS.md") =~ "`naru-1`"
    assert remote_commits(remote) == 2
    # só o espelho muda: o resto do repo fica como estava
    assert remote_file(remote, "README.md") == "repo de código"
  end

  test "sem mudança no banco não cria commit", %{remote: remote, mirror: mirror} do
    insert_sub!("Naruhodo", "naru-1")

    assert with_identity(fn -> Worker.run(mirror) end) == :ok
    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    assert remote_commits(remote) == 2
  end

  test "push de outro clone no meio: a execução seguinte parte do remoto novo",
       %{remote: remote, seed: seed, mirror: mirror} do
    insert_sub!("Naruhodo", "naru-1")
    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    # alguém (a máquina de desenvolvimento) dá push de código
    git!(seed, ["pull", "--quiet", "--rebase"])
    File.write!(Path.join(seed, "lib.ex"), "código novo\n")
    git!(seed, ["add", "lib.ex"])
    commit!(seed, "código")
    git!(seed, ["push", "--quiet", "origin", "HEAD:main"])

    insert_sub!("NerdCast", "nerd-2")
    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    assert remote_commits(remote) == 4
    assert remote_file(remote, "lib.ex") == "código novo"
    assert remote_file(remote, "SUBSCRIPTIONS.md") =~ "`nerd-2`"
  end

  test "lixo local no espelho é descartado", %{remote: remote, mirror: mirror} do
    insert_sub!("Naruhodo", "naru-1")
    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    File.write!(Path.join(mirror, "SUBSCRIPTIONS.md"), "editado à mão\n")
    assert with_identity(fn -> Worker.run(mirror) end) == :ok

    assert remote_commits(remote) == 2
    assert File.read!(Path.join(mirror, "SUBSCRIPTIONS.md")) == Backup.current_content()
  end

  test "remote inacessível devolve erro (o Oban tenta de novo)", %{mirror: mirror} do
    Application.put_env(:toscanini, :subscriptions_mirror_remote, "/nao/existe.git")

    assert {:error, msg} = Worker.run(mirror)
    assert msg =~ "git clone falhou"
  end

  test "espelho desligado: perform não faz nada" do
    assert Backup.mirror_dir() == nil
    assert Worker.perform(%Oban.Job{args: %{}}) == :ok
  end
end
