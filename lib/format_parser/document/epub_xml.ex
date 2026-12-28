defmodule FormatParser.Document.EPUBXML do
  @moduledoc """
  Selected EPUB XML parts via the shared bounded namespace scanner. The
  HTML5 and standard NCX doctype declarations are inertly stripped when
  reading navigation; other DTD declarations remain rejected.
  """
  alias FormatParser.Document.{EPUBPath, OPCXML, OPCZIP}

  @doc "Reads an exact case-sensitive EPUB XML member with an event reducer."
  @spec read(map(), binary(), term(), (term(), term() -> term()), atom()) :: {term(), map()}
  def read(zip, path, initial, reducer, mode \\ :strict) do
    if path in Map.get(zip, :encrypted_parts, []) do
      {initial, OPCZIP.warn(zip, {path, :encrypted_epub_part})}
    else
      read_unencrypted(zip, path, initial, reducer, mode)
    end
  end

  defp read_unencrypted(zip, path, initial, reducer, mode) do
    case EPUBPath.entry(zip, path) do
      nil -> {initial, OPCZIP.warn(zip, {path, :missing_epub_part})}
      _ -> decode(zip, path, initial, reducer, mode)
    end
  end

  defp decode(zip, path, initial, reducer, mode) do
    {data, zip} = OPCZIP.read(zip, path)

    if is_binary(data) do
      {value, complete} = OPCXML.reduce(doctype(data, mode), initial, reducer)
      {value, if(complete, do: zip, else: OPCZIP.warn(zip, {path, :incomplete_xml}))}
    else
      {initial, zip}
    end
  end

  defp doctype(data, :nav),
    do:
      Regex.replace(
        ~r/\A((?:\xEF\xBB\xBF)?\s*(?:<\?xml[^?]*\?>\s*)?)<!DOCTYPE\s+html\s*>/,
        data,
        "\\1",
        global: false
      )

  defp doctype(data, :ncx) do
    Regex.replace(
      ~r/\A((?:\xEF\xBB\xBF)?\s*(?:<\?xml[^?]*\?>\s*)?)<!DOCTYPE\s+ncx\s+PUBLIC\s+["']-\/\/NISO\/\/DTD ncx 2005-1\/\/EN["']\s+["']http:\/\/www\.daisy\.org\/z3986\/2005\/ncx-2005-1\.dtd["']\s*>/,
      data,
      "\\1",
      global: false
    )
  end

  defp doctype(data, _), do: data
end
