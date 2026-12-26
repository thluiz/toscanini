defmodule Toscanini.Workers.ScholionSynthesizeWorker do
  @moduledoc """
  Compõe a nota de citação: chama o preset quote-note do vox-intelligence (que
  devolve os CAMPOS estruturados), serializa o markdown Scholion via
  `Toscanini.Scholion.Note`, e aplica o portão de voz (ghost-audit).

  - verdict != red → segue e publica.
  - verdict == red → re-serializa com `draft: true` e segue mesmo assim: a nota
    fica versionada em content/notes/, mas o Hugo não a publica (draft).
  - `authorship.verified == false` (sem fonte verificável para a atribuição) →
    também `draft: true`, com o que a pesquisa encontrou, para revisão. Não vale
    para foto de livro (`POST /publish/book-photo`): a foto é a fonte.
  """
  use Oban.Worker, queue: :default, max_attempts: 3

  alias Toscanini.{Repo, Pipeline, Pipeline.Dispatcher}
  alias Toscanini.Clients.VoxIntelligence
  alias Toscanini.Scholion.{BookPhoto, Note}

  @impl Oban.Worker
  def perform(%{args: %{"pipeline_id" => pid}}) do
    pipeline = Repo.get!(Pipeline, pid)
    input = Pipeline.get_results(pipeline)["input"]

    synth_input = %{
      quote: input["quote"],
      presumed_author: input["presumed_author"],
      context: input["context"],
      source_url: input["source_url"],
      from_book: input["from_book"]
    }

    case VoxIntelligence.synthesize_quote(synth_input,
           session_id: VoxIntelligence.pipeline_session(pid)) do
      {:ok, fields} ->
        handle_result(pipeline, pid, with_photo(fields, input), input)

      {:error, reason} ->
        # Transitório (LLM/rede) — deixa o Oban retentar.
        {:error, reason}
    end
  end

  defp with_photo(fields, %{"photo" => %{"ext" => ext}, "book" => book}),
    do: BookPhoto.apply_to(fields, book, ext)

  defp with_photo(fields, _input), do: fields

  defp handle_result(pipeline, pid, fields, input) do
    date       = input["date"]
    slug       = fields["slug"]
    title      = fields["title"] || slug
    authorship = fields["authorship"] || %{}
    lexical    = fields["lexicalWarnings"] || []

    # Serializa (sem draft) e roda o portão de voz sobre a nota.
    note = Note.to_markdown(fields, date)

    audit =
      case VoxIntelligence.ghost_audit(note, slug,
             session_id: VoxIntelligence.pipeline_session(pid)) do
        {:ok, parsed} -> parsed
        {:error, _} -> %{"verdict" => "unknown", "findings" => [], "summary" => "ghost-audit indisponível"}
      end

    verdict = audit["verdict"]
    reason = draft_reason(verdict, authorship, photo?: is_map(input["photo"]))
    is_draft = reason != nil

    # Red ou autoria sem fonte → re-serializa com draft: true (nota fica fora do ar).
    final_note = if is_draft, do: Note.to_markdown(fields, date, draft: true), else: note

    Pipeline.save_result(pipeline, "scholion_synthesize", %{
      "slug"             => slug,
      "note"             => final_note,
      "title"            => title,
      "authorship"       => authorship,
      "verdict"          => verdict,
      "draft"            => is_draft,
      "draft_reason"     => reason,
      "findings"         => audit["findings"] || [],
      "summary"          => audit["summary"],
      "lexical_warnings" => lexical
    })

    Dispatcher.advance(pid)
    :ok
  end

  @doc """
  Por que a nota vai como rascunho, ou `nil` se publica: `"audit_red"` (portão
  de voz) ou `"unverified"` (o preset não achou fonte verificável para a
  atribuição: `authorship.verified == false`). Com `photo?: true` a foto da
  página é a fonte, e só o portão de voz segura a nota.
  """
  def draft_reason(verdict, authorship, opts \\ [])
  def draft_reason("red", _authorship, _opts), do: "audit_red"

  def draft_reason(_verdict, %{"verified" => false}, opts),
    do: if(opts[:photo?], do: nil, else: "unverified")

  def draft_reason(_verdict, _authorship, _opts), do: nil
end
