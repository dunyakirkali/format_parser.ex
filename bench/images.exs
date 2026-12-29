# mix run bench/images.exs priv/test.png priv/test.jpg /path/to/large.png
# Input is already resident. Heap delta includes temporary garbage, not peak RSS.
defmodule ImageBench do
  def run(path) do
    input = File.read!(path)
    %FormatParser.Image{format: format} = FormatParser.parse(input)

    samples =
      for _ <- 1..51 do
        Task.async(fn ->
          :erlang.garbage_collect()
          before = memory()
          {us, result} = :timer.tc(fn -> FormatParser.parse(input) end)
          delta = memory() - before
          [us, delta, :erts_debug.flat_size(result) * :erlang.system_info(:wordsize)]
        end)
        |> Task.await(30_000)
      end

    [times, heap, result] = Enum.zip_with(samples, &Enum.sort/1)

    IO.inspect(%{
      path: path,
      format: format,
      bytes: byte_size(input),
      p50_us: Enum.at(times, 25),
      p95_us: Enum.at(times, 48),
      median_process_delta_bytes: Enum.at(heap, 25),
      result_flat_bytes: hd(result)
    })
  end

  defp memory, do: elem(Process.info(self(), :memory), 1)
end

Enum.each(System.argv(), &ImageBench.run/1)
