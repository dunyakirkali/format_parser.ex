[dir] = System.argv()
keys = ~w(image_type pixel_depth x_origin y_origin id_length alpha_bits top_origin right_origin)a

encode = fn
  nil -> "-"
  true -> "1"
  false -> "0"
  n when is_integer(n) -> Integer.to_string(n)
  _ -> "-999"
end

rows =
  for i <- 0..199 do
    data = File.read!(Path.join(dir, Integer.to_string(i)))

    try do
      {us, result} = :timer.tc(fn -> FormatParser.parse(data) end)

      case result do
        %{nature: :image, format: :tga, width_px: w, height_px: h, intrinsics: meta} ->
          values = [w, h | Enum.map(keys, &Map.get(meta || %{}, &1))]
          Enum.join(["ok", us | Enum.map(values, encode)], ",")

        _ ->
          Enum.join(["miss", us | List.duplicate("-", 10)], ",")
      end
    catch
      _, _ -> "crash,0"
    end
  end

File.write!(Path.join(dir, "results"), Enum.join(rows, "\n"))
