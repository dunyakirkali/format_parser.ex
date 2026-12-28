defmodule FormatParser.Document.DOCFib do
  @moduledoc """
  Word Binary File Information Block (MS-DOC). Reads the fixed FIB and
  bounded version-independent portions; skips encrypted/obfuscated sections.
  """
  import Bitwise
  alias FormatParser.Document.CFB

  @versions %{
    0xC1 => :word97,
    0xD9 => :word2000,
    0x101 => :word2002,
    0x10C => :word2003,
    0x112 => :word2007
  }

  @doc "Reads a validated WordDocument stream's FIB, selected table offsets and warnings."
  @spec read(map()) :: {:ok, map(), map(), list()} | {:error, atom()}
  def read(view) do
    case CFB.read(view, 0, 32) do
      <<0xA5EC::little-16, version::little-16, _::16, language::little-16, next::little-16,
        flags::little-16, back::little-16, _key::little-32, _env, flags2, _::binary-12>> ->
        base = base(version, language, next, flags, back, flags2)
        rest(view, base)

      _ ->
        {:error, :invalid_word_fib}
    end
  end

  defp base(version, language, next, flags, back, flags2) do
    %{
      version: version,
      base_version: version,
      format_version: @versions[version],
      backward_version: back,
      language_id: language,
      autotext_attached: next != 0,
      template: bit(flags, 0),
      glossary: bit(flags, 1),
      incremental_save: bit(flags, 2),
      pictures_indicated: bit(flags, 3),
      quick_saves: band(flags >>> 4, 15),
      encrypted: bit(flags, 8),
      obfuscated: bit(flags, 8) and bit(flags, 15),
      table_stream: if(bit(flags, 9), do: "1Table", else: "0Table"),
      read_only_recommended: bit(flags, 10),
      write_reservation: bit(flags, 11),
      extended_characters: bit(flags, 12),
      override_language: bit(flags, 13),
      east_asian_install: bit(flags, 14),
      override_page_layout: bit(flags2, 2)
    }
  end

  defp bit(value, n), do: band(value, 1 <<< n) != 0

  defp rest(_, %{encrypted: true} = base), do: {:ok, base, %{}, [:encrypted_word_document]}

  defp rest(_, %{base_version: v} = base) when v < 0xC1,
    do: {:ok, base, %{}, [:unsupported_word_fib_version]}

  defp rest(view, base) do
    with <<14::little-16, _words::binary-28, 22::little-16, longs::binary-88, count::little-16>> <-
           CFB.read(view, 32, 122),
         true <- count in 93..256,
         <<pairs::binary-size(count * 8), new_count::little-16>> <-
           CFB.read(view, 154, count * 8 + 2),
         true <- new_count in 0..16,
         new when is_binary(new) <- CFB.read(view, 156 + count * 8, new_count * 2),
         {:ok, version} <- new_version(base.base_version, new_count, new),
         true <- Map.has_key?(@versions, version) do
      fib = Map.merge(base, long_values(longs))

      fib =
        Map.merge(fib, %{
          version: version,
          format_version: @versions[version],
          table_pair_count: count
        })

      warnings =
        if fib.meaningful_bytes > view.item.size or
             Enum.any?(Map.values(fib.character_positions), &(&1 < 0)),
           do: [:invalid_word_fib_counts],
           else: []

      {:ok, fib, pair_map(pairs), warnings}
    else
      _ -> {:ok, base, %{}, [:unsupported_or_truncated_word_fib]}
    end
  end

  defp new_version(base, 0, _), do: {:ok, base}

  defp new_version(_, n, <<version::little-16, rest::binary>>)
       when n in 1..16 and byte_size(rest) >= (n - 1) * 2,
       do: {:ok, version}

  defp new_version(_, _, _), do: :error

  defp long_values(
         <<size::little-32, _::binary-8, main::little-signed-32, footnotes::little-signed-32,
           headers::little-signed-32, _::32, comments::little-signed-32,
           endnotes::little-signed-32, textboxes::little-signed-32,
           header_boxes::little-signed-32, _::binary>>
       ) do
    %{
      meaningful_bytes: size,
      character_positions: %{
        main: main,
        footnotes: footnotes,
        headers: headers,
        comments: comments,
        endnotes: endnotes,
        textboxes: textboxes,
        header_textboxes: header_boxes
      }
    }
  end

  defp pair_map(data) do
    names = %{
      1 => :styles,
      2 => :footnote_refs,
      6 => :sections,
      11 => :header_ranges,
      12 => :character_format_pages,
      13 => :paragraph_format_pages,
      15 => :fonts,
      16 => :main_field_markers,
      17 => :header_field_markers,
      18 => :footnote_field_markers,
      19 => :comment_field_markers,
      22 => :bookmark_starts,
      31 => :document_properties,
      33 => :piece_table,
      46 => :endnote_refs,
      48 => :endnote_field_markers,
      50 => :drawing_info,
      51 => :revision_authors,
      57 => :textbox_field_markers,
      59 => :header_textbox_field_markers,
      60 => :document_variables,
      61 => :embedded_fonts,
      73 => :list_table,
      74 => :list_overrides
    }

    data
    |> then(fn binary ->
      for <<offset::little-32, size::little-32 <- binary>>, do: {offset, size}
    end)
    |> Enum.with_index()
    |> Enum.reduce(%{}, fn {{offset, size}, index}, acc ->
      case names[index] do
        nil -> acc
        name -> Map.put(acc, name, %{offset: offset, size: size})
      end
    end)
  end
end
