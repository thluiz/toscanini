defmodule Toscanini.Workers.ScholionWriteWorker do
  @moduledoc """
  Escreve a nota composta em `content/notes/<slug>.md` dentro do clone do repo
  de conteúdo Scholion (`TOSCANINI_SCHOLION_DIR`). O preset já entrega markdown
  pronto — sem renderer, diferente do WriteFilesWorker (que renderiza JSON→MD).

  Com foto (`POST /publish/book-photo`), a nota é um page bundle:
  `content/notes/<slug>/index.md` + `<slug>.<ext>`. Slug já usado, no clone ou
  no remoto, falha o pipeline e avisa, em vez de sobrescrever a nota existente.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  alias Toscanini.{Git, Repo, Pipeline, Pipeline.Dispatcher, WebclipFlow}
  alias Toscanini.Clients.GossipGate
  alias Toscanini.Scholion.BookPhoto

  @impl Oban.Worker
  def perform(%{args: %{"pipeline_id" => pid}}) do
    scholion_dir = System.fetch_env!("TOSCANINI_SCHOLION_DIR")

    pipeline = Repo.get!(Pipeline, pid)
    results = Pipeline.get_results(pipeline)
    synth = results["scholion_synthesize"]
    slug = synth["slug"]
    note = synth["note"]

    case get_in(results, ["input", "photo"]) do
      %{"path" => _} = photo ->
        write_bundle(pipeline, scholion_dir, slug, note, photo)

      _ ->
        dest = Path.join([scholion_dir, "content", "notes", slug <> ".md"])
        File.mkdir_p!(Path.dirname(dest))
        File.write!(dest, note)
        finish(pipeline, slug, dest, [dest])
    end
  end

  defp write_bundle(pipeline, scholion_dir, slug, note, photo) do
    with true <- BookPhoto.valid_slug?(slug) || {:reject, "slug inválido: #{inspect(slug)}"},
         {:ok, false} <- taken?(scholion_dir, slug, note) do
      dir = Path.join([scholion_dir, "content", "notes", slug])
      dest = Path.join(dir, "index.md")
      image = Path.join(dir, "#{slug}.#{photo["ext"]}")

      # index.md por último: é ele que diz, numa nova tentativa, que a pasta é nossa.
      File.mkdir_p!(dir)
      File.cp!(photo["path"], image)
      File.write!(dest, note)
      finish(pipeline, slug, dest, [dest, image])
    else
      {:ok, true} -> reject(pipeline, "já existe nota com o slug #{slug}")
      {:reject, reason} -> reject(pipeline, reason)
      {:error, reason} -> {:error, reason}
    end
  end

  defp taken?(scholion_dir, slug, note) do
    dir = Path.join([scholion_dir, "content", "notes", slug])

    cond do
      # Tentativa anterior deste mesmo job, interrompida depois de escrever.
      File.read(Path.join(dir, "index.md")) == {:ok, note} -> {:ok, false}
      File.exists?(dir <> ".md") or File.exists?(Path.join(dir, "index.md")) -> {:ok, true}
      true -> Git.on_remote?(scholion_dir, ["content/notes/#{slug}", "content/notes/#{slug}.md"])
    end
  end

  defp finish(pipeline, slug, dest, files) do
    Pipeline.save_result(pipeline, "scholion_write", %{
      "dest" => dest,
      "slug" => slug,
      "files" => files
    })

    Dispatcher.advance(pipeline.id)
    :ok
  end

  # Repetir não muda o resultado: falha na hora e avisa. A foto fica em
  # data/book-photos.
  defp reject(pipeline, reason) do
    Pipeline.fail(pipeline, reason)

    GossipGate.send(
      "❌ <b>Scholion — foto de livro não publicada</b>\n#{WebclipFlow.escape(reason)}\n" <>
        "🔎 job: <code>#{WebclipFlow.escape(pipeline.id)}</code>"
    )

    {:cancel, reason}
  end
end
