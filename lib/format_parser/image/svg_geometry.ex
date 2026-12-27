defmodule FormatParser.Image.SVGGeometry do
  @moduledoc false

  @number ~r/\A[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/
  @length ~r/\A([+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)([A-Za-z%]*)\z/
  @absolute %{
    "" => 1.0,
    "px" => 1.0,
    "in" => 96.0,
    "cm" => 96.0 / 2.54,
    "mm" => 96.0 / 25.4,
    "q" => 96.0 / 101.6,
    "pt" => 96.0 / 72,
    "pc" => 16.0
  }

  @doc "Extracts declared intrinsic dimensions and aspect ratio without a rendering context."
  @spec parse(map()) :: map()
  def parse(attrs) do
    style = sizing_style(attrs["style"])
    width = dimension(style["width"] || attrs["width"])
    height = dimension(style["height"] || attrs["height"])
    box = view_box(attrs["viewBox"])

    %{
      width: width,
      height: height,
      view_box: box,
      raw_view_box: attrs["viewBox"],
      aspect_ratio: ratio(width, height, box),
      preserve_aspect_ratio: attrs["preserveAspectRatio"],
      width_px: pixels(width),
      height_px: pixels(height)
    }
  end

  defp dimension(nil), do: %{raw: nil, value: nil, unit: nil, css_px: nil}

  defp dimension(raw) do
    case Regex.run(@length, String.trim(raw)) do
      [_, value, unit] ->
        n = number(value)
        unit = String.downcase(unit)
        factor = Map.get(@absolute, unit)
        css_px = if is_number(n) and n >= 0 and factor, do: n * factor
        %{raw: raw, value: n, unit: unit, css_px: css_px}

      _ ->
        %{raw: raw, value: nil, unit: nil, css_px: nil}
    end
  end

  defp number(data) when byte_size(data) <= 64 do
    if Regex.match?(@number, data) do
      data = Regex.replace(~r/\A([+-]?)\./, data, "\\g{1}0.")
      data = Regex.replace(~r/\.([eE]|\z)/, data, ".0\\g{1}")

      case Float.parse(data) do
        {n, ""} when abs(n) <= 1.0e12 and (n == 0 or abs(n) >= 1.0e-12) -> n
        _ -> nil
      end
    end
  end

  defp number(_), do: nil

  defp view_box(nil), do: nil

  defp view_box(data) when byte_size(data) <= 256 do
    case Regex.split(~r/(?:[\x20\t\r\n]*,[\x20\t\r\n]*|[\x20\t\r\n]+)/, String.trim(data))
         |> Enum.map(&number/1) do
      [x, y, w, h]
      when is_number(x) and is_number(y) and is_number(w) and is_number(h) and w >= 0 and h >= 0 ->
        %{min_x: x, min_y: y, width: w, height: h}

      _ ->
        nil
    end
  end

  defp view_box(_), do: nil

  defp ratio(%{css_px: w}, %{css_px: h}, _)
       when is_number(w) and is_number(h) and h > 0 and w > 0,
       do: w / h

  defp ratio(_, _, %{width: w, height: h}) when w > 0 and h > 0, do: w / h
  defp ratio(_, _, _), do: nil

  defp pixels(%{css_px: n}) when is_number(n), do: round(n)
  defp pixels(_), do: nil

  # Only simple inline declarations are handled. Complex CSS requires a
  # stylesheet/cascade engine; retaining the original attribute avoids guesses.
  defp sizing_style(nil), do: %{}

  defp sizing_style(data) when byte_size(data) <= 8192 do
    if :binary.match(data, ["(", ")", "\"", "'", "{", "}", "/*"]) == :nomatch do
      data
      |> :binary.split(";", [:global])
      |> Enum.reduce(%{}, &style_declaration/2)
      |> Map.new(fn {key, {value, _important}} -> {key, value} end)
    else
      %{}
    end
  end

  defp sizing_style(_), do: %{}

  defp style_declaration(data, acc) do
    case :binary.split(data, ":") do
      [key, value] -> put_style(acc, String.downcase(String.trim(key)), value)
      _ -> acc
    end
  end

  defp put_style(acc, key, value) when key in ["width", "height"] do
    important = Regex.match?(~r/!\s*important\s*$/i, value)
    value = Regex.replace(~r/!\s*important\s*$/i, value, "") |> String.trim()

    case Map.get(acc, key) do
      {_, true} when not important -> acc
      _ -> Map.put(acc, key, {value, important})
    end
  end

  defp put_style(acc, _, _), do: acc
end
