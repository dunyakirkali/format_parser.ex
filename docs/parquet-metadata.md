# Apache Parquet metadata

`FormatParser.parse/1` returns `format: :pqt` for recognized `PAR1` and
`PARE` signatures, including partial/malformed inputs (warnings rather than
invented metadata). It reads only the length- and magic-validated footer.

- File version, creator, declared row count and footer offset/size, ordered
  schema elements and leaf paths, primitive types, legacy converted types
  and modern logical type unions separately, field IDs, length, precision,
  scale, repetition and definition levels. Logical parameters include
  timestamp/time unit and UTC adjustment, decimal precision and scale,
  integer width and signedness, geometry/geography and newer type descriptors.
- Ordered row groups, sorting column indices, counts, offsets and sizes,
  schema associations, column chunk physical types, codecs, encodings and
  page-type/encoding counts, data/dictionary/index page offsets, local data
  extent bounds, offset/column-index and bloom-filter descriptors. External
  paths are inert, never resolved or inspected. Empty-column offset zero is
  supported when no data pages exist.
- Column statistics: null/distinct/NaN counts, min/max presence, byte lengths
  and exactness flags. Min/max bytes are deliberately **not returned** since
  they can contain original table values. Size histograms, unencoded byte
  array counts, geospatial type codes and bounding-box presence. No coordinates
  or table values returned. Metadata key names, value presence and byte lengths
  are retained, but arbitrary values, including embedded Arrow schemas, are
  intentionally omitted. Unknown field IDs are informational; unknown enum
  values retain their numeric IDs.
- Declared aggregate row/column and codec/encoding counts, compressed and
  uncompressed column sizes, known-only totals separately from complete
  totals when encrypted metadata is unavailable.
- Encryption: `PARE` FileCryptoMetaData algorithm/AAD/key material **lengths**
  and exact encrypted module bounds; the remainder is opaque. For `PAR1`,
  encrypted column descriptors and optional 28-byte footer signature length
  are inventoried. Neither encryption nor signatures are decrypted, verified,
  or keys loaded. Cryptographic bytes are not exposed.

The reusable Thrift Compact Protocol reader rejects malformed and noncanonical
varints, overflowing field IDs, duplicates, unknown wire types, malformed
collections and excessive input. Limits: 8 MiB footer, 1 MiB per binary value,
100,000 field/collection tokens, depth 32, 4,096 schema nodes with 4,096-byte
paths, 4,096 row groups, and 16,384 total column chunks. Structural errors and
limits yield warnings. `complete` indicates supported metadata inventory and
basic structural consistency only, never complete data or cryptographic
validation. Encrypted footer contents are not accessible (`complete: false`).

No page, column-index, bloom-filter or dictionary payloads are read; page-level
checksums are not in the file footer and are not inspected or verified. The
parser does not decode compression or encryption, evaluate code, query data,
read table records, load arbitrary metadata values, or follow external paths.

References: [Parquet format](https://parquet.apache.org/docs/file-format/),
[official parquet.thrift](https://github.com/apache/parquet-format/blob/master/src/main/thrift/parquet.thrift),
[logical types](https://github.com/apache/parquet-format/blob/master/LogicalTypes.md),
[encryption](https://github.com/apache/parquet-format/blob/master/Encryption.md),
[Thrift Compact Protocol](https://github.com/apache/thrift/blob/master/doc/specs/thrift-compact-protocol.md).

The original DuckDB-produced `priv/test.pqt` was independently inspected using
PyArrow 21.0.0 (32 rows, 12 leaves, 986-byte footer). Five original synthetic
specimens generated and checked with PyArrow 21.0.0: nested mixed-codec/sorted
and indexed table, zero-row table, metadata-only external path references,
signed plaintext footer with encrypted column, and encrypted footer. The last
two were independently read using an in-memory test-only key wrapper and
synthetic data before those keys were discarded; no key handling is implemented
in FormatParser. An independently Python Apache Thrift-generated golden vector
validates the Compact Protocol reader.
