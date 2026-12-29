# Apache Arrow IPC metadata

`FormatParser.parse/1` returns `format: :arrow` for Arrow IPC files (`ARROW1`)
and recognized IPC streams. A stream is recognized only after validating its
initial zero-body schema message; the continuation marker alone is not enough.
Feather V2 uses exactly the IPC file format, so it remains `:arrow` without
inventing a distinction. Feather V1 has a separate `FEA1` signature.

- File footer magic, length and location, metadata version, schema, ordered
  record/dictionary block offsets, metadata/body lengths and custom metadata.
  Cross-checks footer blocks against the physically traversed message stream,
  schema descriptors and metadata version. Modern continuation marker and
  legacy four-byte metadata length framing, explicit EOS or stream closure.
- Schema endianness, feature flags, field names/nullability, nested fields,
  all 26 logical type union IDs known to Arrow 21, integer and floating point
  widths, decimal precision/scale, temporal units/timezones, binary/list
  variants and fixed sizes, maps, dense/sparse unions, run-end encoding, views,
  dictionary ID/index type/order and value-type layout. Unknown future union
  types retain an ID and opaque layout. Metadata keys and byte lengths only;
  values (including opaque binary values) are never copied or returned.
- Record and dictionary batch lengths, dictionary IDs/delta flags, ordered
  field nodes and declared lengths/null counts, buffer offsets/lengths and
  bounds relative to message body, alignment and nonoverlap, variadic buffer
  counts, LZ4-frame/Zstandard body compression descriptors. Cross-checks
  known V5 physical field/buffer layouts, root field lengths, dictionary
  references and dictionary value layout. V4 supports frame and batch metadata
  without applying V5-specific union buffer assumptions.
- Aggregate message and batch counts, declared row and dictionary value counts,
  field-node/buffer counts, body bytes and compression codec counts.

Reusable FlatBuffers reader validates signed vtable offsets (including reused
vtables), object and field extents, forward offsets, scalar widths, vectors,
structs, bounded UTF-8 strings and opaque string-length descriptors. Limits:
8 MiB footer or message metadata, 16 MiB aggregate message metadata, 4,096
messages/footer blocks, 65,536 aggregate schema/message/batch descriptors,
4,096 total fields and schema KV entries each, schema depth 32, vector counts
100,000 (further bounded by caller), 1 MiB per string, 4,096-byte retained
field names/metadata keys. Errors or exceeded limits are explicit warnings;
`complete` means the supported metadata inventory and structural checks passed,
not that the underlying arrays or data payloads were validated. Metadata values
are described by lengths, so descriptor comparison is not bytewise equality.

No body bytes, actual record values, dictionary values or compressed buffer
prefix/data are read or decoded; no dictionary expansion, decompression,
external access or memory mapping. Unknown/unsupported messages (including
tensor/sparse tensor) and older unsupported metadata versions are inventoried
as incomplete descriptors, not interpreted. Alignment and ranges do not prove
payload validity. No runtime dependencies.

References: [Arrow Columnar Format IPC](https://arrow.apache.org/docs/format/Columnar.html),
[Arrow 21 Schema.fbs](https://github.com/apache/arrow/blob/apache-arrow-21.0.0/format/Schema.fbs),
[Message.fbs](https://github.com/apache/arrow/blob/apache-arrow-21.0.0/format/Message.fbs),
[File.fbs](https://github.com/apache/arrow/blob/apache-arrow-21.0.0/format/File.fbs),
[FlatBuffers wire internals](https://flatbuffers.dev/internals/).

Nine original PyArrow 21.0.0-generated fixtures independently read by PyArrow:
nested mixed logical types, dictionary and three compressed batches (7 rows);
LZ4 stream; legacy framing file and V4 legacy stream; empty; Feather V2;
variadic string view/run-end encoding; schema covering all type unions (34
fields, 49 total fields including nesting, dictionary-of-list, binary metadata);
V4 file. The independently readable PyArrow V4 file has a V5 footer and V4
messages, which is an explicit footer-version mismatch warning (metadata still
inventoried). The existing signature-only fixture remains recognized but
incomplete. Actual body mutation test confirms metadata inventory does not
decode or verify body payloads.
