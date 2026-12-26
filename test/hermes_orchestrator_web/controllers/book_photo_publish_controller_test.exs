defmodule ToscaniniWeb.BookPhotoPublishControllerTest do
  use Toscanini.DataCase, async: false
  import Plug.Conn
  import Phoenix.ConnTest

  @endpoint ToscaniniWeb.Endpoint
  @path "/api/orchestrator/publish/book-photo"

  alias Toscanini.Pipeline

  setup do
    dir = Path.join(System.tmp_dir!(), "book-photo-#{System.unique_integer([:positive])}")
    previous = Application.get_env(:toscanini, :data_dir)
    Application.put_env(:toscanini, :data_dir, dir)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:toscanini, :data_dir, previous),
        else: Application.delete_env(:toscanini, :data_dir)

      File.rm_rf!(dir)
    end)

    {:ok, conn: build_conn() |> put_req_header("accept", "application/json"), dir: dir}
  end

  defp photo(path \\ "test/fixtures/photos/page.jpg"),
    do: %Plug.Upload{path: path, filename: "IMG.HEIC", content_type: "image/heic"}

  defp body(extra \\ %{}),
    do: Map.merge(%{"photo" => photo(), "quote" => "Um trecho.", "book_title" => "O livro", "author" => "Ana"}, extra)

  test "queues the quote pipeline with a clean copy of the photo", %{conn: conn, dir: dir} do
    %{"job_id" => id, "status" => "queued"} = json_response(post(conn, @path, body(%{"page" => "12"})), 202)

    p = Repo.get!(Pipeline, id)
    assert p.content_type == "scholion_quote"
    assert p.current_step == "scholion_synthesize"

    input = Pipeline.get_results(p)["input"]
    assert input["from_book"] == true
    assert input["presumed_author"] == "Ana"
    assert input["context"] == "Trecho do livro O livro, de Ana, página 12."
    assert input["photo"]["ext"] == "jpg"
    assert Path.dirname(input["photo"]["path"]) == Path.join(dir, "book-photos")
    refute File.read!(input["photo"]["path"]) =~ "Secret"
  end

  test "rejects missing fields, missing photo and other formats, storing nothing", %{conn: conn, dir: dir} do
    assert %{"error" => "missing required field(s): book_title, author"} =
             json_response(post(conn, @path, Map.drop(body(), ["book_title", "author"])), 400)

    assert json_response(post(conn, @path, Map.delete(body(), "photo")), 400)
    assert json_response(post(conn, @path, body(%{"photo" => "texto"})), 400)
    assert json_response(post(conn, @path, body(%{"photo" => photo("mix.exs")})), 415)
    refute File.exists?(dir)
  end
end
