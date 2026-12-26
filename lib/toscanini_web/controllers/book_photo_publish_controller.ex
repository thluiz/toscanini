defmodule ToscaniniWeb.BookPhotoPublishController do
  @moduledoc """
  `POST /api/orchestrator/publish/book-photo` (multipart/form-data) — publishes
  a passage of a printed book with the photo of its page.

  Required: `photo` (JPEG, PNG or WebP), `quote`, `book_title`, `author`.
  Optional: `publisher`, `page`, `alt`.

  Metadata is removed before the photo is written anywhere, because the
  Scholion repo is public. See `Toscanini.Scholion.BookPhoto`.
  """
  use ToscaniniWeb, :controller
  alias Toscanini.Scholion.{BookPhoto, Photo, QuoteJob}

  def create(conn, %{"photo" => %Plug.Upload{path: path}} = params) do
    with {:ok, fields} <- BookPhoto.parse(params),
         {:ok, ext, clean} <- path |> File.read!() |> Photo.sanitize() do
      id = start(fields, ext, clean)
      conn |> put_status(202) |> json(%{job_id: id, status: "queued"})
    else
      {:error, missing} when is_list(missing) ->
        error(conn, 400, "missing required field(s): #{Enum.join(missing, ", ")}")

      {:error, :unsupported} ->
        error(conn, 415, "photo must be JPEG, PNG or WebP")

      {:error, :corrupt} ->
        error(conn, 422, "photo is corrupt or incomplete")
    end
  end

  def create(conn, _params), do: error(conn, 400, "missing required file: photo (multipart)")

  defp start(fields, ext, clean) do
    dir = BookPhoto.upload_dir()
    File.mkdir_p!(dir)
    photo_path = Path.expand(Path.join(dir, "#{Ecto.UUID.generate()}.#{ext}"))
    File.write!(photo_path, clean)

    book = %{
      "title" => fields["book_title"],
      "author" => fields["author"],
      "publisher" => fields["publisher"],
      "page" => fields["page"],
      "alt" => fields["alt"]
    }

    QuoteJob.create(%{
      "quote" => fields["quote"],
      "presumed_author" => fields["author"],
      "context" => BookPhoto.context(book),
      "from_book" => true,
      "book" => book,
      "photo" => %{"path" => photo_path, "ext" => ext}
    })
  end

  defp error(conn, status, message), do: conn |> put_status(status) |> json(%{error: message})
end
