defmodule FormatParser.Image.XCFPaths do
  @moduledoc false
  alias FormatParser.Image.XCFBinary, as: B

  @doc "Decodes the pre-XCF-18 path and vector properties."
  @spec legacy(integer(), binary()) :: map() | nil
  def legacy(23, <<active::32, count::32, data::binary>>) do
    case B.repeat(data, count, &legacy_path/1) do
      {:ok, paths, <<>>} -> %{active_index: active, paths: paths}
      _ -> nil
    end
  end

  def legacy(25, <<1::32, active::32, count::32, data::binary>>) do
    case B.repeat(data, count, &vector/1) do
      {:ok, paths, <<>>} -> %{version: 1, active_index: active, paths: paths}
      _ -> nil
    end
  end

  def legacy(_, _), do: nil

  @doc "Reads strokes and control points from a modern path structure."
  @spec strokes(binary()) :: {:ok, list(), binary()} | :error
  def strokes(<<1::32, count::32, data::binary>>), do: B.repeat(data, count, &stroke/1)
  def strokes(_), do: :error

  @doc "Reads a single arbitrary named parasite."
  @spec parasite(binary()) :: {:ok, map(), binary()} | :error
  def parasite(data) do
    with {:ok, name, <<flags::32, rest::binary>>} <- B.string(data),
         {:ok, value, tail} <- B.blob(rest) do
      {:ok, %{name: name, flags: flags, data: value, size: byte_size(value)}, tail}
    else
      _ -> :error
    end
  end

  defp vector(data) do
    with {:ok, name,
          <<tattoo::32, visible::32, linked::32, parasites::32, strokes::32, rest::binary>>} <-
           B.string(data),
         {:ok, parasites, rest} <- B.repeat(rest, parasites, &parasite/1),
         {:ok, strokes, tail} <- B.repeat(rest, strokes, &stroke/1) do
      {:ok,
       %{
         name: name,
         tattoo: tattoo,
         visible: visible != 0,
         linked: linked != 0,
         parasites: parasites,
         strokes: strokes
       }, tail}
    else
      _ -> :error
    end
  end

  defp stroke(<<type::32, closed::32, axes::32, count::32, rest::binary>>)
       when axes in 2..6 and count <= 4096 and byte_size(rest) >= count * (axes + 1) * 4 do
    size = count * (axes + 1) * 4
    <<points::binary-size(size), tail::binary>> = rest

    points =
      for <<kind::32, coords::binary-size(axes * 4) <- points>>,
        do: %{type: kind, coordinates: for(<<n::binary-size(4) <- coords>>, do: B.float(n))}

    {:ok, %{type: type, closed: closed != 0, axis_count: axes, points: points}, tail}
  end

  defp stroke(_), do: :error

  defp legacy_path(data) do
    with {:ok, name, <<linked::32, state, closed::32, count::32, version::32, rest::binary>>} <-
           B.string(data),
         {:ok, extra, points} <- legacy_extra(version, rest),
         {:ok, points, tail} <- B.repeat(points, count, &legacy_point(&1, version)) do
      {:ok,
       Map.merge(extra, %{
         name: name,
         linked: linked != 0,
         state: state,
         closed: closed != 0,
         version: version,
         points: points
       }), tail}
    else
      _ -> :error
    end
  end

  defp legacy_extra(1, rest), do: {:ok, %{}, rest}
  defp legacy_extra(2, <<dummy::32, rest::binary>>), do: {:ok, %{dummy: dummy}, rest}

  defp legacy_extra(3, <<dummy::32, tattoo::32, rest::binary>>),
    do: {:ok, %{dummy: dummy, tattoo: tattoo}, rest}

  defp legacy_extra(_, _), do: :error

  defp legacy_point(<<kind::32, x::signed-32, y::signed-32, rest::binary>>, 1),
    do: {:ok, %{type: kind, coordinates: [x, y]}, rest}

  defp legacy_point(<<kind::32, x::binary-size(4), y::binary-size(4), rest::binary>>, version)
       when version in [2, 3],
       do: {:ok, %{type: kind, coordinates: [B.float(x), B.float(y)]}, rest}

  defp legacy_point(_, _), do: :error
end
