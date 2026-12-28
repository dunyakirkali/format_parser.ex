defmodule FormatParser.Document.OPCXML do
  @moduledoc """
  Namespace-aware bounded XML event traversal for OPC. No DTDs or arbitrary
  entities, no external resources, no document-text collection by default.
  """
  alias FormatParser.Image.{SVGStructure, SVGXML}

  @doc "Reads XML events through a reducer; returns accumulated metadata and completeness."
  @spec reduce(binary(), term(), (term(), term() -> term())) :: {term(), boolean()}
  def reduce(binary, acc, fun) do
    case utf8(binary) do
      data when is_binary(data) ->
        walk(data, [], acc, fun, 0, 0)

      _ ->
        {acc, false}
    end
  end

  defp utf8(<<0xEF, 0xBB, 0xBF, data::binary>>), do: utf8(data)
  defp utf8(<<0xFE, 0xFF, data::binary>>), do: unicode(data, {:utf16, :big})
  defp utf8(<<0xFF, 0xFE, data::binary>>), do: unicode(data, {:utf16, :little})
  defp utf8(data), do: if(String.valid?(data), do: data)

  defp unicode(data, enc) do
    case :unicode.characters_to_binary(data, enc, :utf8) do
      result when is_binary(result) -> result
      _ -> nil
    end
  end

  defp walk(_, _, acc, _, events, _) when events >= 250_000, do: {acc, false}

  defp walk(data, stack, acc, fun, events, roots),
    do: event(SVGXML.next(data), stack, acc, fun, events, roots)

  defp event({:eof}, stack, acc, _, _, roots), do: {acc, stack == [] and roots == 1}

  defp event({:open, name, attrs, empty, rest}, stack, acc, fun, events, roots)
       when length(stack) < 64 and (stack != [] or roots == 0) do
    parent = List.first(stack)
    ns = SVGStructure.namespaces(if(parent, do: parent.ns, else: %{}), attrs)
    qualified = SVGStructure.qualified(name, ns)
    attributes = attributes(attrs, ns)
    frame = %{raw: name, tag: qualified, ns: ns}
    path = [qualified | Enum.map(stack, & &1.tag)]
    acc = fun.({:start, path, attributes}, acc)
    roots = if stack == [], do: roots + 1, else: roots

    if empty do
      walk(rest, stack, fun.({:end, path}, acc), fun, events + 1, roots)
    else
      walk(rest, [frame | stack], acc, fun, events + 1, roots)
    end
  end

  defp event({:close, name, rest}, [%{raw: name} | tail] = stack, acc, fun, events, roots),
    do: walk(rest, tail, fun.({:end, Enum.map(stack, & &1.tag)}, acc), fun, events + 1, roots)

  defp event({:text, data, rest}, [], acc, fun, events, roots) do
    if SVGXML.trim(data) == <<>>,
      do: walk(rest, [], acc, fun, events + 1, roots),
      else: {acc, false}
  end

  defp event({kind, data, rest}, stack, acc, fun, events, roots) when kind in [:text, :cdata] do
    value = if kind == :text, do: SVGXML.entities(data), else: data

    walk(
      rest,
      stack,
      fun.({:text, Enum.map(stack, & &1.tag), value}, acc),
      fun,
      events + 1,
      roots
    )
  end

  defp event({kind, _, rest}, stack, acc, fun, events, roots) when kind in [:pi, :comment],
    do: walk(rest, stack, acc, fun, events + 1, roots)

  defp event(_, _, acc, _, _, _), do: {acc, false}

  defp attributes(attrs, ns) do
    attrs
    |> Enum.reject(fn {name, _} -> name == "xmlns" or String.starts_with?(name, "xmlns:") end)
    |> Map.new(fn {name, value} ->
      key =
        if String.contains?(name, ":"), do: SVGStructure.qualified(name, ns), else: {name, nil}

      {key, if(byte_size(value) <= 16_384, do: :binary.copy(value))}
    end)
  end
end
