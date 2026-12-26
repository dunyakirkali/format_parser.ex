defmodule FormatParser.Image.XCF do
  @moduledoc """
  Reads GIMP's XCF document header, properties, drawable directories, path
  structures and embedded metadata without rendering or decoding image pixels.
  """
  alias FormatParser.Image
  alias FormatParser.Image.XCFBinary, as: B
  alias FormatParser.Image.XCFObjects
  alias FormatParser.Image.XCFProperties
  alias FormatParser.Metadata.{Exif, ICC}

  @doc "Parses a versioned XCF header and bounded document metadata."
  @spec parse(binary()) :: Image.t() | {:error, binary()}
  def parse(<<"gimp xcf ", tag::binary-size(4), 0, w::32, h::32, base::32, rest::binary>> = file) do
    case version(tag) do
      nil ->
        %Image{
          format: :xcf,
          width_px: w,
          height_px: h,
          intrinsics: %{version_tag: tag, warnings: [:unknown_version_tag]}
        }

      version ->
        document(file, rest, w, h, base, version)
    end
  end

  def parse(<<"gimp xcf ", _tag::binary-size(4), 0, w::32, h::32, _::binary>>),
    do: %Image{
      format: :xcf,
      width_px: w,
      height_px: h,
      intrinsics: %{warnings: [:truncated_header]}
    }

  def parse(<<"gimp xcf ", _::binary>>),
    do: %Image{format: :xcf, intrinsics: %{warnings: [:truncated_header]}}

  def parse(file), do: {:error, file}

  defp version("file"), do: 0

  defp version(<<"v", a, b, c>>) when a in ?0..?9 and b in ?0..?9 and c in ?0..?9,
    do: (a - ?0) * 100 + (b - ?0) * 10 + c - ?0

  defp version(_), do: nil

  defp document(file, rest, w, h, base, version) do
    bits = if version >= 11, do: 64, else: 32

    state = %{
      version: version,
      bits: bits,
      bytes: 16 * 1024 * 1024,
      records: 8192,
      objects: 512,
      refs: 4096,
      tiles: 100_000,
      visited: MapSet.new(),
      warnings: [],
      floor: 26
    }

    state = if version > 26, do: warn(state, :unknown_version), else: state

    intrinsics = %{
      version: version,
      pointer_bits: bits,
      color_mode: B.enum([:rgb, :grayscale, :indexed], base),
      color_mode_code: base
    }

    intrinsics =
      case precision(rest, version) do
        {:ok, code, rest} ->
          offset = byte_size(file) - byte_size(rest)
          {header, rest, state} = XCFProperties.read(rest, offset, state)
          details = contents(file, rest, header, state)
          Map.merge(intrinsics, Map.merge(details, %{precision: precision_info(code, version)}))

        _ ->
          Map.put(intrinsics, :warnings, [:truncated_precision])
      end

    %Image{format: :xcf, width_px: w, height_px: h, intrinsics: intrinsics}
  end

  defp precision(data, version) when version < 4, do: {:ok, 150, data}
  defp precision(<<code::32, rest::binary>>, _), do: {:ok, code, rest}
  defp precision(_, _), do: :error

  defp precision_info(code, 4) do
    mapped = Map.get(%{0 => 150, 1 => 250, 2 => 300, 3 => 500, 4 => 600}, code)
    Map.put(precision_info(mapped, 7), :code, code)
  end

  defp precision_info(code, version) when version in [5, 6] do
    mapped = Map.get(%{400 => 500, 450 => 550, 500 => 600, 550 => 650}, code, code)
    Map.put(precision_info(mapped, 7), :code, code)
  end

  defp precision_info(code, _) when is_integer(code) do
    family = div(code, 100)

    {bits, type} =
      case family do
        1 -> {8, :integer}
        2 -> {16, :integer}
        3 -> {32, :integer}
        5 -> {16, :float}
        6 -> {32, :float}
        7 -> {64, :float}
        _ -> {nil, nil}
      end

    encoding = Map.get(%{0 => :linear, 50 => :gamma, 75 => :perceptual}, rem(code, 100))
    %{code: code, bits_per_channel: bits, sample_type: type, encoding: encoding}
  end

  defp precision_info(code, _),
    do: %{code: code, bits_per_channel: nil, sample_type: nil, encoding: nil}

  defp contents(file, data, header, state) do
    {directories, state} = directories(file, data, header.properties_complete, state)
    {layers, state} = XCFObjects.read_all(file, directories.layers, :layer, state, 0)
    {channels, state} = XCFObjects.read_all(file, directories.channels, :channel, state, 0)
    {paths, state} = XCFObjects.read_all(file, directories.paths, :path, state, 0)

    parasites =
      for %{id: 21, status: :decoded, value: values} <- header.properties, p <- values, do: p

    values = header.values
    legacy_paths = (values[:vectors] || values[:paths] || %{}) |> Map.get(:paths, [])

    Map.merge(header, %{
      directories: directories,
      layers: layers,
      channels: channels,
      paths: paths,
      layer_count: length(directories.layers),
      channel_count: length(directories.channels),
      legacy_paths: legacy_paths,
      path_count: length(directories.paths) + length(legacy_paths),
      parasites: parasites,
      metadata: embedded(parasites),
      compression: Map.get(values, :compression, :none),
      resolution: values[:resolution],
      warnings: Enum.reverse(state.warnings)
    })
  end

  defp directories(file, data, true, state) do
    {layers, rest, state} = directory(data, :layers, state)
    {channels, rest, state} = directory(rest, :channels, state)

    {paths, rest, state} =
      if state.version >= 18, do: directory(rest, :paths, state), else: {[], rest, state}

    # A broken directory does not establish a valid lower bound for its targets.
    incomplete = Enum.any?(state.warnings, &match?({:invalid_directory, _}, &1))
    floor = byte_size(file) - byte_size(if(incomplete, do: data, else: rest))
    {%{layers: layers, channels: channels, paths: paths}, %{state | floor: floor}}
  end

  defp directories(_, _, false, state), do: {%{layers: [], channels: [], paths: []}, state}

  defp directory(data, kind, state) do
    case B.pointers(data, state.bits, 512) do
      {:ok, offsets, rest} -> {offsets, rest, state}
      {:error, offsets} -> {offsets, <<>>, warn(state, {:invalid_directory, kind})}
    end
  end

  defp embedded(parasites) do
    data = Map.new(parasites, &{&1.name, &1.data})

    %{
      comment: text(data["gimp-comment"]),
      xmp: data["gimp-metadata"] || data["xmp-data"],
      icc_profile: data["icc-profile"],
      icc: decode_profile(ICC, data["icc-profile"]),
      exif_data: data["exif-data"],
      exif: decode_profile(Exif, data["exif-data"]),
      icc_profile_name: text(data["icc-profile-name"])
    }
  end

  defp decode_profile(_, nil), do: nil

  defp decode_profile(module, data) do
    case module.parse(data) do
      {:ok, value} -> value
      _ -> nil
    end
  end

  defp text(nil), do: nil

  defp text(data) when byte_size(data) > 0 do
    if :binary.last(data) == 0, do: binary_part(data, 0, byte_size(data) - 1), else: data
  end

  defp text(data), do: data

  defp warn(state, warning), do: %{state | warnings: [warning | state.warnings]}
end
