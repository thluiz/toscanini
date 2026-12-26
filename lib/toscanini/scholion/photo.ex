defmodule Toscanini.Scholion.Photo do
  @moduledoc """
  Prepares a photo for the public Scholion repo: detects the real format from
  the bytes (never from the file name) and rewrites the file without metadata
  (GPS, camera, timestamps, thumbnails, data appended after the image).

  Lossless: pixels are not re-encoded. Only an allowlist of segments/chunks
  survives. A JPEG's EXIF orientation is kept, alone, or the page would show
  up sideways.
  """

  import Bitwise

  @png_signature <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>>
  @png_ancillary ~w(gAMA cHRM sRGB iCCP cICP tRNS sBIT bKGD pHYs)
  @webp_chunks ["VP8 ", "VP8L", "VP8X", "ALPH", "ICCP", "ANIM", "ANMF"]

  @doc """
  Returns `{:ok, ext, clean_binary}` (`ext` is `"jpg"`, `"png"` or `"webp"`),
  `{:error, :unsupported}` for any other format, or `{:error, :corrupt}`.
  """
  def sanitize(<<0xFF, 0xD8, _::binary>> = bin), do: wrap("jpg", jpeg(bin))
  def sanitize(<<@png_signature, rest::binary>>), do: wrap("png", png(rest, []))

  def sanitize(<<"RIFF", _size::little-32, "WEBP", rest::binary>>),
    do: wrap("webp", webp(rest, []))

  def sanitize(_), do: {:error, :unsupported}

  defp wrap(ext, {:ok, iodata}), do: {:ok, ext, IO.iodata_to_binary(iodata)}
  defp wrap(_ext, :error), do: {:error, :corrupt}

  # ---- JPEG --------------------------------------------------------------------

  defp jpeg(bin) do
    case jpeg_segments(bin, 2, [], 1) do
      {:ok, segments, orientation} ->
        {jfif, others} = Enum.split_with(segments, &match?(<<0xFF, 0xE0, _::binary>>, &1))
        {:ok, [<<0xFF, 0xD8>>, jfif, orientation_segment(orientation), others, <<0xFF, 0xD9>>]}

      :error ->
        :error
    end
  end

  # Walks the markers up to the first EOI; whatever follows it is dropped.
  defp jpeg_segments(bin, pos, acc, orientation) do
    case bin do
      # fill byte
      <<_::binary-size(pos), 0xFF, 0xFF, _::binary>> ->
        jpeg_segments(bin, pos + 1, acc, orientation)

      <<_::binary-size(pos), 0xFF, 0xD9, _::binary>> ->
        if acc == [], do: :error, else: {:ok, Enum.reverse(acc), orientation}

      <<_::binary-size(pos), 0xFF, marker, len::16, _::binary>> when len >= 2 ->
        size = len + 2

        case bin do
          <<_::binary-size(pos), segment::binary-size(size), _::binary>> ->
            jpeg_segment(bin, pos + size, marker, segment, acc, orientation)

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  # SOS: the segment is followed by entropy-coded data up to the next marker.
  defp jpeg_segment(bin, pos, 0xDA, segment, acc, orientation) do
    case next_marker(bin, pos) do
      nil ->
        :error

      next ->
        jpeg_segments(bin, next, [[segment, binary_part(bin, pos, next - pos)] | acc], orientation)
    end
  end

  defp jpeg_segment(bin, pos, marker, segment, acc, orientation) do
    <<_marker::16, _len::16, payload::binary>> = segment

    orientation =
      case {marker, payload} do
        {0xE1, <<"Exif", 0, 0, tiff::binary>>} -> tiff_orientation(tiff) || orientation
        _ -> orientation
      end

    acc = if keep_jpeg?(marker, payload), do: [segment | acc], else: acc
    jpeg_segments(bin, pos, acc, orientation)
  end

  defp keep_jpeg?(0xE0, <<"JFIF", 0, _::binary>>), do: true
  defp keep_jpeg?(0xE2, <<"ICC_PROFILE", 0, _::binary>>), do: true
  # Adobe: says how the color channels are encoded; dropping it shifts colors.
  defp keep_jpeg?(0xEE, <<"Adobe", _::binary>>), do: true
  defp keep_jpeg?(marker, _) when marker in 0xE0..0xEF, do: false
  # COM (comment)
  defp keep_jpeg?(0xFE, _), do: false
  defp keep_jpeg?(_, _), do: true

  # Inside entropy data, FF00 is a stuffed byte and FFD0..FFD7 are restarts.
  defp next_marker(bin, pos) when pos < byte_size(bin) - 1 do
    case :binary.match(bin, <<0xFF>>, scope: {pos, byte_size(bin) - pos - 1}) do
      {at, 1} ->
        case :binary.at(bin, at + 1) do
          b when b == 0x00 or b in 0xD0..0xD7 -> next_marker(bin, at + 2)
          0xFF -> next_marker(bin, at + 1)
          _ -> at
        end

      :nomatch ->
        nil
    end
  end

  defp next_marker(_bin, _pos), do: nil

  defp orientation_segment(o) when o in 2..8 do
    tiff = <<"MM", 42::16, 8::32, 1::16, 0x0112::16, 3::16, 1::32, o::16, 0::16, 0::32>>
    payload = <<"Exif", 0, 0, tiff::binary>>
    <<0xFF, 0xE1, byte_size(payload) + 2::16, payload::binary>>
  end

  defp orientation_segment(_), do: []

  defp tiff_orientation(<<"MM", 42::16, offset::32, _::binary>> = tiff) do
    case tiff do
      <<_::binary-size(offset), n::16, entries::binary>> -> orientation_entry(entries, n, :big)
      _ -> nil
    end
  end

  defp tiff_orientation(<<"II", 42::little-16, offset::little-32, _::binary>> = tiff) do
    case tiff do
      <<_::binary-size(offset), n::little-16, entries::binary>> ->
        orientation_entry(entries, n, :little)

      _ ->
        nil
    end
  end

  defp tiff_orientation(_), do: nil

  defp orientation_entry(_entries, 0, _endian), do: nil

  defp orientation_entry(<<0x0112::16, 3::16, _::32, o::16, _::16, _::binary>>, _n, :big), do: o

  defp orientation_entry(
         <<0x0112::little-16, 3::little-16, _::32, o::little-16, _::16, _::binary>>,
         _n,
         :little
       ),
       do: o

  defp orientation_entry(<<_::binary-size(12), rest::binary>>, n, endian),
    do: orientation_entry(rest, n - 1, endian)

  defp orientation_entry(_, _, _), do: nil

  # ---- PNG ---------------------------------------------------------------------

  defp png(<<len::32, type::binary-size(4), data::binary-size(len), crc::32, rest::binary>>, acc) do
    acc = if keep_png?(type), do: [<<len::32, type::binary, data::binary, crc::32>> | acc], else: acc
    if type == "IEND", do: {:ok, [@png_signature | Enum.reverse(acc)]}, else: png(rest, acc)
  end

  defp png(_, _), do: :error

  # An uppercase first letter marks a critical chunk.
  defp keep_png?(<<c, _::binary>>) when c in ?A..?Z, do: true
  defp keep_png?(type), do: type in @png_ancillary

  # ---- WebP --------------------------------------------------------------------

  defp webp(<<>>, []), do: :error

  defp webp(<<type::binary-size(4), size::little-32, rest::binary>>, acc)
       when type in @webp_chunks or type in ["EXIF", "XMP "] do
    pad = rem(size, 2)

    case rest do
      <<data::binary-size(size), _::binary-size(pad), rest::binary>> ->
        webp(rest, webp_chunk(type, size, data, pad) ++ acc)

      _ ->
        :error
    end
  end

  # End of the chunks we know: anything from here on is not needed.
  defp webp(_rest, []), do: :error

  defp webp(_rest, acc) do
    body = acc |> Enum.reverse() |> IO.iodata_to_binary()
    {:ok, ["RIFF", <<byte_size(body) + 4::little-32>>, "WEBP", body]}
  end

  defp webp_chunk(type, _size, _data, _pad) when type in ["EXIF", "XMP "], do: []

  # VP8X announces which chunks exist: clear the EXIF (0x08) and XMP (0x04) bits.
  defp webp_chunk("VP8X", size, <<flags, data::binary>>, pad),
    do: [["VP8X", <<size::little-32, band(flags, 0xF3), data::binary>>, <<0::size(pad)-unit(8)>>]]

  defp webp_chunk(type, size, data, pad),
    do: [[type, <<size::little-32>>, data, <<0::size(pad)-unit(8)>>]]
end
