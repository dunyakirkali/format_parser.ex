defmodule FormatParser.Audio.OggPages do
  @moduledoc """
  Reads Ogg version-zero pages and lacing tables without decoding media.
  """
  import Bitwise

  @doc "Reads one complete page, with its stored header fields and payload."
  @spec read(binary(), non_neg_integer()) :: {:ok, map(), binary(), binary()} | {:error, atom()}
  def read(
        <<"OggS", 0, flags, granule::little-signed-64, serial::little-32, sequence::little-32,
          checksum::little-32, count, rest::binary>>,
        offset
      )
      when byte_size(rest) >= count do
    lacing = binary_part(rest, 0, count)
    sizes = :binary.bin_to_list(lacing)
    size = Enum.sum(sizes)
    available = byte_size(rest) - count

    if size <= available do
      body = binary_part(rest, count, size)
      tail = binary_part(rest, count + size, available - size)

      page = %{
        offset: offset,
        size: 27 + count + size,
        payload_size: size,
        serial: serial,
        sequence: sequence,
        checksum: checksum,
        header_type: flags,
        continued: band(flags, 1) != 0,
        bos: band(flags, 2) != 0,
        eos: band(flags, 4) != 0,
        granule_position: if(granule >= 0, do: granule),
        segment_count: count,
        lacing: :binary.copy(lacing),
        completed_packets: Enum.count(sizes, &(&1 < 255))
      }

      {:ok, page, body, tail}
    else
      {:error, :truncated_page_body}
    end
  end

  def read(<<"OggS", version, _::binary>>, _) when version != 0,
    do: {:error, :unsupported_ogg_version}

  def read(<<"OggS", _::binary>>, _), do: {:error, :truncated_page_header}
  def read(_, _), do: {:error, :invalid_page_capture}
end
