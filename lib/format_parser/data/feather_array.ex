defmodule FormatParser.Data.FeatherArray do
  @moduledoc "Feather V1 primitive array extents and inferred buffer ranges, without reading data."
  alias FormatParser.Data.FlatBuffer, as: FB

  @types %{
    0 => :bool,
    1 => :int8,
    2 => :int16,
    3 => :int32,
    4 => :int64,
    5 => :uint8,
    6 => :uint16,
    7 => :uint32,
    8 => :uint64,
    9 => :float32,
    10 => :float64,
    11 => :utf8,
    12 => :binary,
    13 => :category,
    14 => :timestamp,
    15 => :date,
    16 => :time,
    17 => :large_utf8,
    18 => :large_binary
  }
  @widths %{
    bool: 1,
    int8: 8,
    int16: 16,
    int32: 32,
    int64: 64,
    uint8: 8,
    uint16: 16,
    uint32: 32,
    uint64: 64,
    float32: 32,
    float64: 64
  }
  @variable %{utf8: 4, binary: 4, large_utf8: 8, large_binary: 8}

  @doc "Read one PrimitiveArray metadata table and validate its physical extent."
  @spec parse(map(), non_neg_integer(), non_neg_integer()) :: {:ok, map()} | {:error, atom()}
  def parse(table, version, footer) do
    with {:ok, type} <- FB.scalar(table, 0, :i8, 0),
         {:ok, encoding} <- FB.scalar(table, 1, :i8, 0),
         {:ok, offset} <- FB.scalar(table, 2, :i64, 0),
         {:ok, length} <- FB.scalar(table, 3, :i64, 0),
         {:ok, nulls} <- FB.scalar(table, 4, :i64, 0),
         {:ok, bytes} <- FB.scalar(table, 5, :i64, 0),
         true <-
           length >= 0 and nulls >= 0 and nulls <= length and bytes >= 0 and
             offset >= minimum(version) and offset + bytes <= footer do
      fields = %{
        physical_type: Map.get(@types, type, {:unknown, type}),
        type_code: type,
        encoding: Map.get(%{0 => :plain, 1 => :dictionary}, encoding, {:unknown, encoding}),
        encoding_code: encoding,
        offset: offset,
        length: length,
        null_count: nulls,
        total_bytes: bytes,
        end_offset: offset + bytes,
        in_bounds: true,
        aligned: version < 2 or (rem(offset, 8) == 0 and rem(bytes, 8) == 0)
      }

      {:ok, Map.merge(fields, layout(fields, version))}
    else
      false -> {:error, :feather_array_extent_or_count}
      {:error, issue} -> {:error, issue}
    end
  end

  defp minimum(version) when version < 2, do: 4
  defp minimum(_), do: 8

  defp layout(%{encoding: :plain, physical_type: type} = fields, version)
       when is_map_key(@widths, type),
       do: fixed_layout(fields, version, Map.fetch!(@widths, type))

  defp layout(%{encoding: :plain, physical_type: type} = fields, version)
       when is_map_key(@variable, type),
       do: variable_layout(fields, version, Map.fetch!(@variable, type))

  defp layout(_, _),
    do: %{buffers: [], layout_valid: nil, warning: :feather_unsupported_array_layout}

  defp fixed_layout(fields, version, width) do
    validity = validity_bytes(fields, version)
    logical = div(fields.length * width + 7, 8)
    stored = padded(logical, version)

    buffers =
      validity_buffer(fields, validity) ++
        [buffer(:values, fields.offset + validity, stored, logical)]

    valid = fields.aligned and validity + stored == fields.total_bytes

    %{
      buffers: if(valid, do: buffers, else: []),
      bit_width: width,
      layout_valid: valid,
      warning: if(valid, do: nil, else: :feather_invalid_fixed_width_layout)
    }
  end

  defp variable_layout(fields, version, width) do
    validity = validity_bytes(fields, version)
    logical_offsets = (fields.length + 1) * width
    offsets = padded(logical_offsets, version)
    remaining = fields.total_bytes - validity - offsets
    valid = fields.aligned and remaining >= 0

    buffers =
      if valid do
        validity_buffer(fields, validity) ++
          [
            buffer(:offsets, fields.offset + validity, offsets, logical_offsets),
            buffer(:values, fields.offset + validity + offsets, remaining, nil)
          ]
      else
        []
      end

    %{
      buffers: buffers,
      offset_width: width,
      layout_valid: valid,
      warning: if(valid, do: nil, else: :feather_invalid_variable_width_layout)
    }
  end

  defp validity_bytes(%{null_count: 0}, _), do: 0
  defp validity_bytes(fields, version), do: padded(div(fields.length + 7, 8), version)
  defp validity_buffer(_, 0), do: []

  defp validity_buffer(fields, size),
    do: [buffer(:validity, fields.offset, size, div(fields.length + 7, 8))]

  defp buffer(kind, offset, stored, logical),
    do: %{
      kind: kind,
      offset: offset,
      stored_bytes: stored,
      logical_bytes: logical,
      end_offset: offset + stored
    }

  defp padded(size, version) when version < 2, do: size
  defp padded(size, _), do: div(size + 7, 8) * 8
end
