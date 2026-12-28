defmodule FormatParser.Document.EPUBPath do
  @moduledoc """
  Case-sensitive EPUB ZIP resource references. Resolves only safe internal
  paths; external URIs and fragments remain inert metadata.
  """
  alias FormatParser.Document.OPCZIP

  @doc "Looks up the exact case-sensitive EPUB archive entry."
  @spec entry(map(), binary()) :: map() | nil
  def entry(zip, path) do
    case OPCZIP.entry(zip, path) do
      %{name: ^path} = value -> value
      _ -> nil
    end
  end

  @doc "Describes an internal or remote resource IRI without accessing it."
  @spec reference(map(), term(), binary() | nil) :: map()
  def reference(zip, href, base) when is_binary(href) do
    [path | fragments] = String.split(href, "#", parts: 2)
    fragment = List.first(fragments)
    external = external?(path)
    part = if not external, do: resolve(path, base)
    entry = if part, do: entry(zip, part)

    redacted = Regex.match?(~r/^(data|javascript):/i, href)

    %{
      href: if(redacted, do: nil, else: href),
      fragment: if(redacted, do: nil, else: fragment),
      external: external,
      part: part,
      present: not is_nil(entry),
      size: if(entry, do: entry.size),
      compressed_size: if(entry, do: entry.compressed_size)
    }
  end

  def reference(_, _, _),
    do: %{
      href: nil,
      fragment: nil,
      external: false,
      part: nil,
      present: false,
      size: nil,
      compressed_size: nil
    }

  defp external?(path),
    do: String.starts_with?(path, "//") or Regex.match?(~r/^[A-Za-z][A-Za-z0-9+.-]*:/, path)

  defp resolve("", base), do: base

  defp resolve(path, base) do
    if String.starts_with?(path, "/") or String.contains?(path, ["?", "\\", <<0>>]) do
      nil
    else
      normalize(path, base)
    end
  end

  defp normalize(path, base) do
    start = if base, do: base |> String.split("/") |> Enum.drop(-1) |> Enum.reverse(), else: []

    case Enum.reduce_while(String.split(path, "/"), start, &segment/2) do
      :invalid ->
        nil

      segments ->
        joined = segments |> Enum.reverse() |> Enum.join("/")
        if match?({:ok, _}, OPCZIP.key(joined)), do: joined
    end
  end

  defp segment(".", acc), do: {:cont, acc}
  defp segment("..", [_ | tail]), do: {:cont, tail}
  defp segment(part, _) when part in ["..", ""], do: {:halt, :invalid}

  defp segment(part, acc) do
    decoded = URI.decode(part)

    if safe_segment?(decoded) and not Regex.match?(~r/%(?![0-9a-fA-F]{2})/, part),
      do: {:cont, [decoded | acc]},
      else: {:halt, :invalid}
  end

  defp safe_segment?(part),
    do:
      String.valid?(part) and part not in ["", ".", ".."] and
        not String.contains?(part, ["/", "\\", ":", <<0>>])
end
