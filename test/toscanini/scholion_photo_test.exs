defmodule Toscanini.ScholionPhotoTest do
  use ExUnit.Case, async: true

  alias Toscanini.Scholion.Photo

  defp fixture(name), do: File.read!(Path.join("test/fixtures/photos", name))

  for {file, ext} <- [{"page.jpg", "jpg"}, {"page.png", "png"}, {"page.webp", "webp"}] do
    test "#{file}: metadata is gone and cleaning twice changes nothing" do
      original = fixture(unquote(file))
      assert original =~ "Secret"

      assert {:ok, unquote(ext), clean} = Photo.sanitize(original)
      refute clean =~ "Secret"
      assert {:ok, unquote(ext), ^clean} = Photo.sanitize(clean)
    end
  end

  test "JPEG keeps the orientation, and only that, from the EXIF" do
    {:ok, "jpg", clean} = Photo.sanitize(fixture("page.jpg"))

    assert <<0xFF, 0xD8, 0xFF, 0xE0, _::binary>> = clean
    assert [_, <<"MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, 6::16, 0::16, 0::32, _::binary>>] =
             :binary.split(clean, <<"Exif", 0, 0>>)

    assert binary_part(clean, byte_size(clean), -2) == <<0xFF, 0xD9>>
  end

  test "every image still decodes to the same pixels" do
    dir = Path.join(System.tmp_dir!(), "photo-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    for name <- ["page.jpg", "page.png", "page.webp"] do
      {:ok, _ext, clean} = Photo.sanitize(fixture(name))
      out = Path.join(dir, name)
      File.write!(out, clean)
      assert framemd5(out) == framemd5(Path.join("test/fixtures/photos", name))
    end
  end

  defp framemd5(path) do
    {out, 0} =
      System.cmd("ffmpeg", ["-v", "error", "-noautorotate", "-i", path, "-f", "md5", "-"])

    out
  end

  test "rejects other formats and truncated files" do
    assert Photo.sanitize("not an image") == {:error, :unsupported}
    assert Photo.sanitize(<<0, 0, 0, 24, "ftypheic", 0::64>>) == {:error, :unsupported}

    for name <- ["page.jpg", "page.png", "page.webp"] do
      half = binary_part(fixture(name), 0, 120)
      assert Photo.sanitize(half) == {:error, :corrupt}
    end
  end
end
