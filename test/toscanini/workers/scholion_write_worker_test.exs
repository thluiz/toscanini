defmodule Toscanini.Workers.ScholionWriteWorkerTest do
  use Toscanini.DataCase, async: false

  alias Toscanini.Pipeline
  alias Toscanini.Workers.{ScholionCommitWorker, ScholionWriteWorker}

  setup do
    tmp = Path.join(System.tmp_dir!(), "scholion-#{System.unique_integer([:positive])}")
    remote = Path.join(tmp, "remote.git")
    clone = Path.join(tmp, "clone")
    other = Path.join(tmp, "other")
    File.mkdir_p!(tmp)
    git(tmp, ["init", "-q", "--bare", "-b", "main", remote])
    git(tmp, ["clone", "-q", remote, clone])
    configure(clone)
    File.write!(Path.join(clone, "README.md"), "x")
    git(clone, ["add", "."])
    git(clone, ["commit", "-qm", "init"])
    git(clone, ["push", "-q", "-u", "origin", "HEAD:main"])
    git(tmp, ["clone", "-q", remote, other])
    configure(other)

    photo = Path.join(tmp, "upload.jpg")
    File.write!(photo, "photo-bytes")

    previous = System.get_env("TOSCANINI_SCHOLION_DIR")
    System.put_env("TOSCANINI_SCHOLION_DIR", clone)
    base_url = Application.get_env(:toscanini, :base_url)
    # Nothing listens here: the failure notice must not reach the real Telegram.
    Application.put_env(:toscanini, :base_url, "http://127.0.0.1:1")

    on_exit(fn ->
      if previous,
        do: System.put_env("TOSCANINI_SCHOLION_DIR", previous),
        else: System.delete_env("TOSCANINI_SCHOLION_DIR")

      Application.put_env(:toscanini, :base_url, base_url)
      File.rm_rf!(tmp)
    end)

    {:ok, clone: clone, other: other, remote: remote, photo: photo}
  end

  defp git(dir, args) do
    {out, status} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
    assert status == 0, out
    out
  end

  defp configure(dir) do
    git(dir, ["config", "user.name", "Test"])
    git(dir, ["config", "user.email", "test@example.com"])
  end

  defp pipeline(input) do
    Repo.insert!(%Pipeline{
      id: Ecto.UUID.generate(),
      content_type: "scholion_quote",
      collector: "publish_quote",
      status: "running",
      current_step: "scholion_write",
      results:
        Jason.encode!(%{
          "input" => input,
          "scholion_synthesize" => %{"slug" => "um-trecho", "note" => "nota\n", "title" => "T"}
        })
    }).id
  end

  defp run(worker, id), do: worker.perform(%Oban.Job{args: %{"pipeline_id" => id}, attempt: 1, max_attempts: 3})

  test "text quote is still a single file", %{clone: clone, remote: remote} do
    id = pipeline(%{"quote" => "q"})
    assert :ok = run(ScholionWriteWorker, id)
    assert File.read!(Path.join(clone, "content/notes/um-trecho.md")) == "nota\n"

    assert :ok = run(ScholionCommitWorker, id)
    assert git(remote, ["ls-tree", "-r", "--name-only", "main"]) =~ "content/notes/um-trecho.md"
  end

  test "photo quote is a bundle, pushed in one commit, and the upload goes away",
       %{remote: remote, photo: photo} do
    id = pipeline(%{"quote" => "q", "photo" => %{"path" => photo, "ext" => "jpg"}})
    assert :ok = run(ScholionWriteWorker, id)
    assert File.exists?(photo)
    assert :ok = run(ScholionCommitWorker, id)

    assert git(remote, ["show", "--name-only", "--format=", "main"]) |> String.split() |> Enum.sort() ==
             ["content/notes/um-trecho/index.md", "content/notes/um-trecho/um-trecho.jpg"]

    assert git(remote, ["show", "main:content/notes/um-trecho/um-trecho.jpg"]) == "photo-bytes"
    refute File.exists?(photo)
  end

  test "a retry after writing is not mistaken for a conflict", %{photo: photo} do
    id = pipeline(%{"quote" => "q", "photo" => %{"path" => photo, "ext" => "jpg"}})
    assert :ok = run(ScholionWriteWorker, id)
    assert :ok = run(ScholionWriteWorker, id)
  end

  test "slug taken in the clone fails without touching the note", %{clone: clone, photo: photo} do
    existing = Path.join(clone, "content/notes/um-trecho.md")
    File.mkdir_p!(Path.dirname(existing))
    File.write!(existing, "antiga")

    id = pipeline(%{"quote" => "q", "photo" => %{"path" => photo, "ext" => "jpg"}})
    assert {:cancel, "já existe nota" <> _} = run(ScholionWriteWorker, id)
    assert File.read!(existing) == "antiga"
    refute File.exists?(Path.join(clone, "content/notes/um-trecho"))
    assert Repo.get!(Pipeline, id).status == "failed"
    assert File.exists?(photo)
  end

  test "slug taken only on the remote is seen too", %{other: other, photo: photo} do
    File.mkdir_p!(Path.join(other, "content/notes/um-trecho"))
    File.write!(Path.join(other, "content/notes/um-trecho/index.md"), "antiga")
    git(other, ["add", "."])
    git(other, ["commit", "-qm", "other"])
    git(other, ["push", "-q"])

    id = pipeline(%{"quote" => "q", "photo" => %{"path" => photo, "ext" => "jpg"}})
    assert {:cancel, _} = run(ScholionWriteWorker, id)
  end
end
