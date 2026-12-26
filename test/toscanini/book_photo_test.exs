defmodule Toscanini.BookPhotoTest do
  use ExUnit.Case, async: true

  alias Toscanini.Scholion.{BookPhoto, Note}

  @book %{"title" => "O livro", "author" => "Ana Lima", "publisher" => nil, "page" => nil, "alt" => nil}

  test "parse/1 trims, and names what is missing" do
    assert {:error, ["quote", "author"]} = BookPhoto.parse(%{"book_title" => "X", "author" => "  "})

    assert {:ok, %{"quote" => "q", "page" => "12", "publisher" => nil}} =
             BookPhoto.parse(%{"quote" => " q ", "book_title" => "X", "author" => "Y", "page" => 12, "publisher" => ""})
  end

  test "context/1 and alt/1 say only what was informed" do
    assert BookPhoto.context(@book) == "Trecho do livro O livro, de Ana Lima."
    assert BookPhoto.alt(@book) == "Foto de página de O livro, de Ana Lima, com o trecho citado."

    full = %{@book | "publisher" => "Editora", "page" => "12"}
    assert BookPhoto.context(full) == "Trecho do livro O livro, de Ana Lima (Editora), página 12."
    assert BookPhoto.alt(full) == "Foto da página 12 de O livro, de Ana Lima, com o trecho citado."
    assert BookPhoto.alt(%{full | "alt" => "minha"}) == "minha"
  end

  test "apply_to/3 makes the book the only source and appends the photo" do
    fields = %{
      "slug" => "um-trecho",
      "title" => "Um trecho",
      "body" => "Situa.\n",
      "sources" => [%{"title" => "site qualquer", "url" => "https://x.com", "kind" => "web"}]
    }

    book = %{@book | "publisher" => "Editora", "alt" => "a [b]\nc"}
    md = fields |> BookPhoto.apply_to(book, "jpg") |> Note.to_markdown("2026-12-26T10:00:00+00:00")

    refute md =~ "site qualquer"
    assert md =~ "sources:\n  - title: \"O livro\"\n    author: \"Ana Lima\"\n    publisher: \"Editora\"\n    kind: book\n---"
    assert String.ends_with?(md, "Situa.\n\n![a \\[b\\] c](um-trecho.jpg)\n")
  end

  test "valid_slug?/1 blocks anything that could leave the notes directory" do
    assert BookPhoto.valid_slug?("a-ciencia-2")
    for bad <- [nil, "", "../x", "a/b", "a--b", "A", "a\n"], do: refute(BookPhoto.valid_slug?(bad))
  end
end
