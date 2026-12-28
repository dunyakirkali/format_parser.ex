defmodule FormatParser.Archive.ZIPFields do
  @moduledoc """
  Shared ZIP metadata field decoders: legacy text, date/time, method,
  platform, flags, external attributes and lexical path-risk descriptors.
  Does not extract, normalize for access, or resolve archive paths.
  """
  import Bitwise
  alias FormatParser.Document.RTFText

  @doc "Returns an exact in-bounds binary range."
  @spec slice(binary(), integer(), integer()) :: binary() | nil
  def slice(file, offset, length)
      when is_integer(offset) and is_integer(length) and offset >= 0 and length >= 0 and
             offset + length <= byte_size(file),
      do: binary_part(file, offset, length)

  def slice(_, _, _), do: nil

  @doc "Decodes ZIP strings as UTF-8 if flagged, otherwise CP437."
  @spec text(binary(), boolean()) :: {binary(), atom(), list()}
  def text(data, true) do
    if String.valid?(data),
      do: {:binary.copy(data), :utf8, []},
      else: {RTFText.decode_bytes(data, 437), :cp437_fallback, [:invalid_zip_utf8]}
  end

  def text(data, false), do: {RTFText.decode_bytes(data, 437), :cp437, []}

  @doc "Decodes a DOS local timestamp, without inventing a timezone."
  @spec dos_time(non_neg_integer(), non_neg_integer()) :: NaiveDateTime.t() | nil
  def dos_time(date, time) do
    with {:ok, day} <- Date.new(1980 + bsr(date, 9), band(bsr(date, 5), 15), band(date, 31)),
         {:ok, clock} <- Time.new(bsr(time, 11), band(bsr(time, 5), 63), band(time, 31) * 2),
         {:ok, result} <- NaiveDateTime.new(day, clock) do
      result
    else
      _ -> nil
    end
  end

  @doc "Decodes a bounded Unix timestamp."
  @spec unix_time(integer()) :: DateTime.t() | nil
  def unix_time(seconds) do
    case DateTime.from_unix(seconds) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  @doc "Decodes Windows FILETIME to UTC with microsecond precision."
  @spec filetime(non_neg_integer()) :: DateTime.t() | nil
  def filetime(0), do: nil

  def filetime(value) do
    case DateTime.from_unix(div(value, 10) - 11_644_473_600_000_000, :microsecond) do
      {:ok, time} -> time
      _ -> nil
    end
  end

  @doc "Returns the ZIP compression method name for a known method ID."
  @spec method(non_neg_integer()) :: atom()
  def method(id) do
    Map.get(
      %{
        0 => :stored,
        1 => :shrunk,
        2 => :reduced_1,
        3 => :reduced_2,
        4 => :reduced_3,
        5 => :reduced_4,
        6 => :imploded,
        7 => :tokenized,
        8 => :deflate,
        9 => :deflate64,
        10 => :dcl_implode,
        12 => :bzip2,
        14 => :lzma,
        16 => :ibm_zos_cmpsc,
        18 => :ibm_terse,
        19 => :ibm_lz77,
        20 => :zstd_deprecated,
        93 => :zstd,
        94 => :mp3,
        95 => :xz,
        96 => :jpeg,
        97 => :wavpack,
        98 => :ppmd,
        99 => :aes_or_vendor_specific
      },
      id,
      :unknown
    )
  end

  @doc "Returns the producer platform name from the high version-made-by byte."
  @spec platform(non_neg_integer()) :: atom()
  def platform(id) do
    Map.get(
      %{
        0 => :ms_dos,
        1 => :amiga,
        2 => :openvms,
        3 => :unix,
        4 => :vm_cms,
        5 => :atari_st,
        6 => :os2,
        7 => :macintosh,
        8 => :z_system,
        9 => :cp_m,
        10 => :windows_ntfs,
        11 => :mvs,
        12 => :vse,
        13 => :acorn_risc,
        14 => :vfat,
        15 => :alternate_mvs,
        16 => :beos,
        17 => :tandem,
        18 => :os400,
        19 => :osx
      },
      id,
      :unknown
    )
  end

  @doc "Returns ZIP numeric version and its major/minor components."
  @spec version(non_neg_integer()) :: map()
  def version(raw),
    do: %{raw: raw, major: div(band(raw, 255), 10), minor: rem(band(raw, 255), 10)}

  @doc "Returns flags describing encryption, descriptors and encoding."
  @spec flags(non_neg_integer()) :: map()
  def flags(raw) do
    %{
      raw: raw,
      encrypted: band(raw, 1) != 0,
      compression_option_bits: band(bsr(raw, 1), 3),
      data_descriptor: band(raw, 8) != 0,
      enhanced_deflate: band(raw, 16) != 0,
      patched_data: band(raw, 32) != 0,
      strong_encryption: band(raw, 64) != 0,
      utf8: band(raw, 0x800) != 0,
      masked_local_header: band(raw, 0x2000) != 0
    }
  end

  @doc "Interprets DOS and Unix external attributes without following links."
  @spec attributes(non_neg_integer(), non_neg_integer(), binary()) :: map()
  def attributes(external, platform, name) do
    mode = if platform in [3, 19], do: bsr(external, 16)
    dos = band(external, 255)
    kind = kind(mode, dos, name)

    %{
      raw: external,
      unix_mode: mode,
      permissions: if(mode, do: band(mode, 0o7777)),
      dos: %{
        read_only: band(dos, 1) != 0,
        hidden: band(dos, 2) != 0,
        system: band(dos, 4) != 0,
        directory: band(dos, 16) != 0,
        archive: band(dos, 32) != 0
      },
      kind: kind
    }
  end

  defp kind(mode, _, _) when is_integer(mode) and band(mode, 0xF000) == 0xA000, do: :symlink
  defp kind(mode, _, _) when is_integer(mode) and band(mode, 0xF000) == 0x4000, do: :directory

  defp kind(mode, _, _)
       when is_integer(mode) and band(mode, 0xF000) in [0x1000, 0x2000, 0x6000, 0xC000],
       do: :special

  defp kind(_, dos, _) when band(dos, 16) != 0, do: :directory
  defp kind(_, _, name), do: if(String.ends_with?(name, "/"), do: :directory, else: :file)

  @doc "Reports unsafe lexical archive paths; names are returned as inert metadata only."
  @spec path_issues(binary()) :: list()
  def path_issues(name) do
    segments = :binary.split(name, ["/", "\\"], [:global])

    checks = [
      {name == "", :empty_name},
      {String.starts_with?(name, ["/", "\\"]), :absolute_path},
      {String.contains?(name, "\\"), :backslash},
      {String.contains?(name, ":"), :drive_or_stream_separator},
      {String.contains?(name, <<0>>), :nul},
      {".." in segments, :parent_segment},
      {"." in segments, :dot_segment}
    ]

    for {true, warning} <- checks, do: warning
  end

  @doc "Returns compressed/uncompressed ratio when the latter is known and positive."
  @spec ratio(non_neg_integer() | nil, non_neg_integer() | nil) :: float() | nil
  def ratio(a, b) when is_integer(a) and is_integer(b) and b > 0, do: a / b
  def ratio(_, _), do: nil
end
