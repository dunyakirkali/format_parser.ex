# Copy into an Ash Storage application and register as a named analyzer.
# Limit reads because FormatParser.parse/1 takes an in-memory binary.
defmodule MyApp.ImageDimensions do
  @behaviour AshStorage.Analyzer

  @impl true
  def accept?(type), do: type in ["image/png", "image/jpeg"]

  @impl true
  def analyze(path, opts) do
    limit = Keyword.get(opts, :max_bytes, 16 * 1024 * 1024)

    case File.open(path, [:read, :binary], fn io -> IO.binread(io, limit + 1) end) do
      {:ok, bytes} when is_binary(bytes) and byte_size(bytes) > limit -> {:error, :too_large}
      {:ok, bytes} when is_binary(bytes) -> dimensions(FormatParser.parse(bytes))
      {:ok, :eof} -> {:error, :empty}
      {:ok, {:error, reason}} -> {:error, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  defp dimensions(%FormatParser.Image{format: f, width_px: w, height_px: h})
       when f in [:jpg, :png] and is_integer(w) and is_integer(h) and w > 0 and h > 0,
       do: {:ok, %{"width" => w, "height" => h}}

  defp dimensions(_), do: {:error, :unknown_dimensions}
end
