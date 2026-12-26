defmodule Toscanini.Scholion.BookPhoto do
  @moduledoc """
  Pure rules of the `POST /publish/book-photo` flow: a passage of a printed
  book sent together with the photo of its page. The note becomes a page
  bundle (`content/notes/<slug>/index.md` + `<slug>.<ext>`).

  The photo is the source: `sources` is built from what the caller informed,
  not from the web research, and "no source found online" does not make the
  note a draft (a red ghost-audit still does).

  Kindle highlights have no photo and stay on `POST /publish/scholion`.
  """

  @required ~w(quote book_title author)
  @optional ~w(publisher page alt)

  @doc "Trims the text fields. `{:ok, fields}` or `{:error, missing_fields}`."
  def parse(params) do
    fields = Map.new(@required ++ @optional, fn key -> {key, text(params[key])} end)

    case Enum.filter(@required, &is_nil(fields[&1])) do
      [] -> {:ok, fields}
      missing -> {:error, missing}
    end
  end

  @doc "Context sentence for the quote-note preset."
  def context(book) do
    publisher = if book["publisher"], do: " (#{book["publisher"]})", else: ""
    page = if book["page"], do: ", página #{book["page"]}", else: ""
    "Trecho do livro #{book["title"]}, de #{book["author"]}#{publisher}#{page}."
  end

  @doc "Alt text of the photo: the caller's, or one that states only what is known."
  def alt(%{"alt" => alt}) when is_binary(alt), do: alt

  def alt(book) do
    page = if book["page"], do: "da página #{book["page"]}", else: "de página"
    "Foto #{page} de #{book["title"]}, de #{book["author"]}, com o trecho citado."
  end

  @doc "Puts the book as the only source and the photo at the end of the body."
  def apply_to(fields, book, ext) do
    source =
      %{"title" => book["title"], "author" => book["author"], "kind" => "book"}
      |> then(&if(book["publisher"], do: Map.put(&1, "publisher", book["publisher"]), else: &1))

    image = "![#{escape_alt(alt(book))}](#{fields["slug"]}.#{ext})"
    body = String.trim(to_string(fields["body"] || ""))

    Map.merge(fields, %{
      "sources" => [source],
      "body" => String.trim(body <> "\n\n" <> image)
    })
  end

  @doc "The slug names a directory and a file, so nothing but kebab-case goes through."
  def valid_slug?(slug), do: is_binary(slug) and slug =~ ~r/\A[a-z0-9]+(-[a-z0-9]+)*\z/

  @doc "Where uploads wait until the note is pushed."
  def upload_dir, do: Path.join(Application.get_env(:toscanini, :data_dir, "data"), "book-photos")

  defp escape_alt(alt) do
    alt |> String.replace(~r/\s+/u, " ") |> String.replace(~r/([\\\[\]])/, "\\\\\\1")
  end

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      t -> t
    end
  end

  defp text(value) when is_integer(value), do: Integer.to_string(value)
  defp text(_), do: nil
end
