defmodule FormatParser.Image.EXR do
  @moduledoc """
  Reads OpenEXR version flags, typed attributes and multipart headers, including
  channel layouts, display and data windows, color and production metadata.
  Pixel samples are never decoded.
  """
  import Bitwise
  alias FormatParser.Image
  alias FormatParser.Image.EXRAttributes
  alias FormatParser.Image.EXRChunks

  @max_header 16 * 1024 * 1024
  @max_attribute 2 * 1024 * 1024
  @max_attributes 4096
  @max_parts 128
  @required ~w(channels compression dataWindow displayWindow lineOrder pixelAspectRatio screenWindowCenter screenWindowWidth)

  @doc "Extracts bounded OpenEXR metadata, preserving the format on truncated headers."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<0x76, 0x2F, 0x31, 0x01, version::little-32, data::binary>> = file) do
    flags = flags(version)
    name_limit = if flags.long_names, do: 255, else: 31

    state = %{
      parts: [],
      attributes: [],
      offset: 8,
      count: 0,
      warnings: [],
      name_limit: name_limit
    }

    {state, complete} = headers(data, state, flags.multipart)
    parts = Enum.reverse(state.parts)
    parts = if state.attributes == [], do: parts, else: parts ++ [part(state.attributes, false)]
    {parts, table_warning} = EXRChunks.tables(file, parts, state.offset, complete, flags)
    primary = List.first(parts, %{})
    display = Map.get(primary, :display_window)
    data_window = Map.get(primary, :data_window)

    %Image{
      format: :exr,
      width_px: dimension(display, data_window, :width),
      height_px: dimension(display, data_window, :height),
      intrinsics: %{
        version: version &&& 255,
        version_field: version,
        flags: flags,
        parts: parts,
        part_count: length(parts),
        header_complete: complete,
        header_end_offset: if(complete, do: state.offset),
        warnings:
          Enum.reverse(state.warnings) ++ version_warnings(version, flags) ++ table_warning
      }
    }
  end

  def parse(<<0x76, 0x2F, 0x31, 0x01, _::binary>>),
    do: %Image{format: :exr, intrinsics: %{warnings: [:truncated_version]}}

  def parse(file), do: {:error, file}

  defp flags(version) do
    %{
      tiled: (version &&& 0x200) != 0,
      long_names: (version &&& 0x400) != 0,
      deep: (version &&& 0x800) != 0,
      multipart: (version &&& 0x1000) != 0,
      unknown_bits: version &&& bnot(0x1EFF)
    }
  end

  defp version_warnings(version, flags) do
    []
    |> warn_if((version &&& 255) != 2, :unknown_version)
    |> warn_if(flags.unknown_bits != 0, :unknown_version_flags)
    |> warn_if(flags.tiled and (flags.deep or flags.multipart), :inconsistent_version_flags)
  end

  defp warn_if(warnings, true, warning), do: [warning | warnings]
  defp warn_if(warnings, false, _), do: warnings

  defp headers(_, %{offset: offset} = state, _) when offset >= @max_header,
    do: stop(state, :header_limit)

  defp headers(<<0, _::binary>>, %{attributes: [], parts: parts} = state, true) do
    state = %{state | offset: state.offset + 1}
    if parts == [], do: stop(state, :missing_headers), else: {state, true}
  end

  defp headers(<<0, rest::binary>>, state, multipart) do
    state = %{
      state
      | parts: [part(state.attributes, true) | state.parts],
        attributes: [],
        offset: state.offset + 1
    }

    if multipart, do: headers(rest, state, true), else: {state, true}
  end

  defp headers(_, %{parts: parts} = state, _) when length(parts) >= @max_parts,
    do: stop(state, :part_limit)

  defp headers(_, %{count: count} = state, _) when count >= @max_attributes,
    do: stop(state, :attribute_count_limit)

  defp headers(data, state, multipart) do
    with {:ok, name, rest} <- EXRAttributes.name(data, state.name_limit),
         {:ok, type, <<size::little-signed-32, value::binary-size(size), tail::binary>>} <-
           EXRAttributes.name(rest, state.name_limit) do
      consumed = byte_size(data) - byte_size(tail)

      if state.offset + consumed >= @max_header do
        stop(state, :header_limit)
      else
        state = add_attribute(state, name, type, value, consumed)
        headers(tail, state, multipart)
      end
    else
      _ -> stop(state, :truncated_or_invalid_attribute)
    end
  end

  defp stop(state, warning), do: {%{state | warnings: [warning | state.warnings]}, false}

  defp add_attribute(state, name, type, value, consumed) do
    attribute = %{
      name: name,
      type: type,
      size: byte_size(value),
      offset: state.offset + consumed - byte_size(value)
    }

    {attribute, warning} = decode(attribute, value, state.name_limit)
    warnings = if warning, do: [{warning, name} | state.warnings], else: state.warnings

    %{
      state
      | attributes: [attribute | state.attributes],
        count: state.count + 1,
        offset: state.offset + consumed,
        warnings: warnings
    }
  end

  defp decode(attribute, value, _) when byte_size(value) > @max_attribute,
    do: {Map.merge(attribute, %{status: :size_limit, value: nil}), :attribute_size_limit}

  defp decode(attribute, value, limit) do
    case EXRAttributes.decode(attribute.type, value, limit) do
      {:ok, decoded} -> {Map.merge(attribute, %{status: :decoded, value: decoded}), nil}
      :unknown -> {Map.merge(attribute, %{status: :opaque, value: value}), nil}
      :invalid -> {Map.merge(attribute, %{status: :invalid, value: value}), :invalid_attribute}
    end
  end

  defp part(attributes, complete) do
    ordered = Enum.reverse(attributes)

    fields =
      Map.new(for %{name: name, status: :decoded, value: value} <- ordered, do: {name, value})

    %{
      attributes: ordered,
      complete: complete,
      fields: fields,
      missing_required: Enum.reject(@required, &Map.has_key?(fields, &1)),
      display_window: window(fields["displayWindow"]),
      data_window: window(fields["dataWindow"]),
      channels: fields["channels"],
      compression: fields["compression"],
      name: fields["name"],
      type: fields["type"],
      tiles: fields["tiles"],
      declared_chunk_count: fields["chunkCount"]
    }
  end

  defp window(%{width: w, height: h} = value) when w > 0 and h > 0, do: value
  defp window(_), do: nil

  defp dimension(display, data, key), do: Map.get(display || data || %{}, key)
end
