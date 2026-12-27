defmodule FormatParser.Image.SVG do
  @moduledoc """
  Reads SVG and gzip-compressed SVG (SVGZ) metadata without rendering,
  expanding custom entities, executing scripts or opening external resources.
  """
  alias FormatParser.Image
  alias FormatParser.Image.{SVGGeometry, SVGXML}
  alias FormatParser.Image.SVGStructure

  @max_xml 16 * 1024 * 1024
  @max_gzip 8 * 1024 * 1024
  @svg_ns "http://www.w3.org/2000/svg"

  @doc "Recognizes a standalone SVG root and extracts bounded document metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0x1F, 0x8B, _::binary>> = file) when byte_size(file) <= @max_gzip do
    case inflate(file) do
      {:ok, xml} -> parse_xml(file, xml, true)
      _ -> {:error, file}
    end
  end

  def parse(<<first, _::binary>> = file) when first in [0, 9, 10, 13, 32, ?<, 0xEF, 0xFE, 0xFF],
    do: parse_xml(file, file, false)

  def parse(file), do: {:error, file}

  defp parse_xml(original, xml, compressed) do
    limited = byte_size(xml) > @max_xml
    sample = binary_part(xml, 0, min(byte_size(xml), @max_xml))

    with {:ok, text, encoding} <- utf8(sample, limited),
         {:ok, text, limited} <- bound_decoded(text, limited),
         {:ok, root, attrs, empty, rest, prolog, root_size} <- prolog(text, [], 0),
         namespaces = SVGStructure.namespaces(%{}, attrs),
         {"svg", ns} <- SVGStructure.qualified(root, namespaces),
         true <- ns == @svg_ns or (ns == nil and root == "svg") do
      geometry = SVGGeometry.parse(Map.new(attrs))
      offset = byte_size(text) - root_size
      info = SVGStructure.read(text, root, attrs, empty, rest, prolog, offset, limited)

      intrinsics =
        Map.merge(info, %{
          encoding: encoding,
          gzip: compressed,
          root_name: root,
          namespace: ns,
          declared_version: Map.get(Map.new(attrs), "version"),
          geometry: geometry
        })

      %Image{
        format: :svg,
        width_px: geometry.width_px,
        height_px: geometry.height_px,
        intrinsics: intrinsics
      }
    else
      _ -> {:error, original}
    end
  end

  defp utf8(<<0xEF, 0xBB, 0xBF, data::binary>>, limited),
    do: validate_utf8(data, :utf8_bom, limited)

  defp utf8(<<0xFE, 0xFF, data::binary>>, limited),
    do: convert(data, {:utf16, :big}, :utf16be, limited)

  defp utf8(<<0xFF, 0xFE, data::binary>>, limited),
    do: convert(data, {:utf16, :little}, :utf16le, limited)

  defp utf8(<<0, ?<, _::binary>> = data, limited),
    do: convert(data, {:utf16, :big}, :utf16be, limited)

  defp utf8(<<?<, 0, _::binary>> = data, limited),
    do: convert(data, {:utf16, :little}, :utf16le, limited)

  defp utf8(data, limited) do
    prefix = binary_part(data, 0, min(byte_size(data), 512))

    if Regex.match?(~r/\A<\?xml\s+[^?]*encoding\s*=\s*["'](?:iso-8859-1|latin1)["']/i, prefix) do
      convert(data, :latin1, :latin1, limited)
    else
      validate_utf8(data, :utf8, limited)
    end
  end

  defp validate_utf8(data, encoding, limited) do
    case :unicode.characters_to_binary(data, :utf8, :utf8) do
      text when is_binary(text) -> {:ok, text, encoding}
      {:incomplete, text, _} when limited -> {:ok, text, encoding}
      _ -> :error
    end
  end

  defp convert(data, from, encoding, limited) do
    case :unicode.characters_to_binary(data, from, :utf8) do
      text when is_binary(text) -> {:ok, text, encoding}
      {:incomplete, text, _} when limited -> {:ok, text, encoding}
      _ -> :error
    end
  end

  defp bound_decoded(text, limited) when byte_size(text) <= @max_xml, do: {:ok, text, limited}

  defp bound_decoded(text, _) do
    case validate_utf8(binary_part(text, 0, @max_xml), :utf8, true) do
      {:ok, valid, _} -> {:ok, valid, true}
      _ -> :error
    end
  end

  defp prolog(_, _, count) when count >= 64, do: :error

  defp prolog(data, acc, count) do
    trimmed = SVGXML.trim(data)

    case SVGXML.next(trimmed) do
      {:open, name, attrs, empty, rest} ->
        {:ok, name, attrs, empty, rest, Enum.reverse(acc), byte_size(trimmed)}

      {kind, value, rest} when kind in [:pi, :comment, :doctype] and byte_size(value) <= 65_536 ->
        prolog(rest, [%{kind: kind, value: value} | acc], count + 1)

      _ ->
        :error
    end
  end

  defp inflate(file) do
    z = :zlib.open()

    try do
      :ok = :zlib.inflateInit(z, 31)
      result = inflate_chunks(z, file, [], 0)
      if match?({:ok, _}, result), do: :zlib.inflateEnd(z)
      result
    catch
      _, _ -> :error
    after
      :zlib.close(z)
    end
  end

  defp inflate_chunks(z, input, acc, total) do
    case :zlib.safeInflate(z, input) do
      {status, chunk} when status in [:continue, :finished] ->
        size = total + IO.iodata_length(chunk)

        cond do
          size > @max_xml -> :error
          status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc]))}
          size == total and input == <<>> -> :error
          true -> inflate_chunks(z, <<>>, [chunk | acc], size)
        end

      _ ->
        :error
    end
  end
end
