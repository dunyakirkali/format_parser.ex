defmodule FormatParser.Document.PDFText do
  @moduledoc """
  PDF text strings (PDFDocEncoding, UTF-16BE and PDF 2.0 UTF-8 BOM) and
  dates. Partial dates retain precision; no timezone is invented.
  """
  @pdf_doc %{
    0x18 => 0x02D8,
    0x19 => 0x02C7,
    0x1A => 0x02C6,
    0x1B => 0x02D9,
    0x1C => 0x02DD,
    0x1D => 0x02DB,
    0x1E => 0x02DA,
    0x1F => 0x02DC,
    0x80 => 0x2022,
    0x81 => 0x2020,
    0x82 => 0x2021,
    0x83 => 0x2026,
    0x84 => 0x2014,
    0x85 => 0x2013,
    0x86 => 0x0192,
    0x87 => 0x2044,
    0x88 => 0x2039,
    0x89 => 0x203A,
    0x8A => 0x2212,
    0x8B => 0x2030,
    0x8C => 0x201E,
    0x8D => 0x201C,
    0x8E => 0x201D,
    0x8F => 0x2018,
    0x90 => 0x2019,
    0x91 => 0x201A,
    0x92 => 0x2122,
    0x93 => 0xFB01,
    0x94 => 0xFB02,
    0x95 => 0x0141,
    0x96 => 0x0152,
    0x97 => 0x0160,
    0x98 => 0x0178,
    0x99 => 0x017D,
    0x9A => 0x0131,
    0x9B => 0x0142,
    0x9C => 0x0153,
    0x9D => 0x0161,
    0x9E => 0x017E,
    0xA0 => 0x20AC,
    0x7F => 0xFFFD,
    0x9F => 0xFFFD,
    0xAD => 0xFFFD
  }

  @doc "Decodes a PDF string as text; omitted or ill-formed strings return nil."
  @spec text(term()) :: String.t() | nil
  def text({:string, <<0xFE, 0xFF, data::binary>>}), do: unicode(data, {:utf16, :big})
  def text({:string, <<0xFF, 0xFE, data::binary>>}), do: unicode(data, {:utf16, :little})
  def text({:string, <<0xEF, 0xBB, 0xBF, data::binary>>}), do: unicode(data, :utf8)

  def text({:string, data}) do
    data |> :binary.bin_to_list() |> Enum.map(&Map.get(@pdf_doc, &1, &1)) |> List.to_string()
  end

  def text(_), do: nil

  defp unicode(data, encoding) do
    case :unicode.characters_to_binary(data, encoding, :utf8) do
      value when is_binary(value) -> :binary.copy(value)
      _ -> nil
    end
  end

  @doc "Returns the textual form of a PDF name."
  @spec name(term()) :: binary() | nil
  def name({:name, value}), do: value
  def name(_), do: nil

  @doc "Parses a PDF date while preserving raw text, supplied components and timezone."
  @spec date(term()) :: map() | nil
  def date(value) do
    case text(value) do
      nil -> nil
      raw -> parse_date(raw)
    end
  end

  defp parse_date(raw) when byte_size(raw) <= 64 do
    case Regex.run(
           ~r/^(?:D:)?(\d{4})(\d{2})?(\d{2})?(\d{2})?(\d{2})?(\d{2})?(Z|[+-]\d{2}'?\d{2}'?)?$/,
           raw,
           capture: :all_but_first
         ) do
      nil -> %{raw: raw, valid: false}
      captures -> date_parts(raw, captures ++ List.duplicate("", 7 - length(captures)))
    end
  end

  defp parse_date(raw), do: %{raw: raw, valid: false}

  defp date_parts(raw, [year, month, day, hour, minute, second, zone]) do
    values =
      Enum.map([year, month, day, hour, minute, second], fn x ->
        if x == "", do: nil, else: String.to_integer(x)
      end)

    [y, m, d, h, mi, s] = values
    precision = Enum.count(values, &is_integer/1)
    tz = timezone(zone)
    valid = valid_date?(y, m, d, h, mi, s) and (zone == "" or is_integer(tz))

    base = %{
      raw: raw,
      valid: valid,
      precision: Enum.at([:year, :month, :day, :hour, :minute, :second], precision - 1),
      year: y,
      month: m,
      day: d,
      hour: h,
      minute: mi,
      second: s,
      timezone_offset_minutes: tz
    }

    Map.put(
      base,
      :utc,
      if(valid and precision == 6 and is_integer(tz), do: datetime(y, m, d, h, mi, s, tz))
    )
  end

  defp timezone("Z"), do: 0

  defp timezone(<<sign, h::binary-size(2), rest::binary>>) when sign in [?+, ?-] do
    hours = String.to_integer(h)
    minutes = rest |> String.replace("'", "") |> String.to_integer()
    if hours <= 23 and minutes <= 59, do: (hours * 60 + minutes) * if(sign == ?-, do: -1, else: 1)
  end

  defp timezone(_), do: nil

  defp valid_date?(y, m, d, h, mi, s) do
    match?({:ok, _}, Date.new(y, m || 1, d || 1)) and
      match?({:ok, _}, Time.new(h || 0, mi || 0, s || 0))
  end

  defp datetime(y, m, d, h, mi, s, tz) do
    with {:ok, date} <- Date.new(y, m, d),
         {:ok, time} <- Time.new(h, mi, s),
         {:ok, dt} <- DateTime.new(date, time, "Etc/UTC") do
      DateTime.add(dt, -tz * 60, :second)
    else
      _ -> nil
    end
  end
end
