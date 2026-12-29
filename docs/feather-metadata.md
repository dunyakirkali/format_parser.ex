# Feather V1 metadata

`FormatParser.parse/1` returns `format: :feather` for legacy `FEA1` magic.
Feather V2 uses exactly the Arrow IPC file format, remains `:arrow`, and
is covered by [Arrow IPC metadata](arrow-ipc-metadata.md). The reader reuses
the bounded FlatBuffers reader from that implementation.

- Exact leading/trailing magic and little-endian footer metadata size;
  metadata offset/length and CTable internal version (0–2 are the legacy
  Feather V1 format), declared row count, ordered columns, bounded optional
  description and description byte count. Arbitrary table/column user
  metadata values are not copied or exposed; only byte lengths.
- Physical primitive array type and encoding ID, null count, logical array
  length, file offset/total bytes and range checks. Boolean, signed/unsigned
  8/16/32/64-bit integers, float/double, UTF-8/binary and large variants;
  metadata-only inferred validity bitmap, fixed-width values or variable-width
  offsets/value-buffer ranges. Internal version 2 uses 8-byte padded buffers,
  versions 0/1 use unpadded buffer sizes. Variable-width physical value
  bytes include padding; exact logical data length requires reading offsets,
  which this reader does not do.
- Category metadata describes integer index array, ordered flag, level count
  and separate level-array physical type, range and layout, never category
  values. Timestamp/time units and timezone, date logical descriptors.
- Aggregate column/array/category counts, logical type and null counts,
  declared array bytes, column lengths checked against table rows, physical
  extents checked against metadata start and overlap. Unknown types/encodings
  remain explicit opaque descriptors without inferred buffer layouts. Legacy
  inline dictionary encoding and unsupported type metadata are not decoded.

Limits: 8 MiB footer, 4,096 columns, 4,096-byte retained names/description,
1 MiB per FlatBuffers string, bounded table/vector/forward references and
array lengths/offsets checked against supplied bytes. `complete` means the
supported metadata inventory is structurally consistent, not that any array
values or underlying offsets have been validated. No array bytes, null bitmap,
category level values or variable-width offset values are read. No runtime
libraries, external programs, decompression or payload extraction.

References: [Arrow Feather V1 FlatBuffer schema](https://github.com/apache/arrow/blob/apache-arrow-21.0.0/cpp/src/arrow/ipc/feather.fbs),
[tagged Arrow Feather reader/writer](https://github.com/apache/arrow/blob/apache-arrow-21.0.0/cpp/src/arrow/ipc/feather.cc),
[original Feather format](https://github.com/wesm/feather/blob/master/doc/FORMAT.md),
[Arrow Feather documentation](https://arrow.apache.org/docs/python/feather.html).

Original PyArrow 21.0.0 specimens generated and read back for basic nullable
columns, primitive types, temporal/date and ordered/unordered categories,
empty table and equivalent Feather V2. A format-directed internal-version-1
unpadded int8 fixture was derived from the PyArrow V1 writer output, and its
exact three values were independently read back by PyArrow. A synthetic CTable built with the
independent FlatBuffers Python builder and read back by PyArrow exercises
table description and opaque binary user metadata. Existing signature-only
FEA1 fixture remains recognized with explicit incomplete status.
