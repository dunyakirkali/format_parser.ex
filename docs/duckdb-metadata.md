# DuckDB database metadata

`FormatParser.parse/1` returns `format: :duckdb` for the established `DUCK`
magic at byte 8. This metadata reader does not open a DuckDB connection,
execute SQL, inspect table records, load extensions, or replay a WAL.

- Main 4 KiB header, checksum, storage version, writer library/source ID,
  flags and descriptive encryption algorithm/KDF/version/key length where
  available. Versions 64–68 have known plaintext header layouts; unknown
  versions/flags and encrypted checkpoint headers remain opaque.
- Both 4 KiB checkpoint headers, verified DuckDB checksums, iterations,
  packed catalog/free-list pointers, declared and physical block counts,
  block allocation/header size, vector size, serialization compatibility,
  and selected newest valid checkpoint (header 2 wins a tie). Invalid
  alternate headers are reported and not used as metadata pointers. The
  main stored version is distinct from the checkpoint compatibility level.
- Physical metadata block checksums and 64 aligned metadata subblocks per
  block, packed block ID/slot and exact linked chain traversal. The free-list
  chain inventories free block IDs, shared block reference counts and
  metadata block allocation bitmaps; free slot and physical free counts.
  The catalog chain is read only from registered allocated metadata slots.
  No arbitrary block scanning. Free/shared data blocks are never read.
  DuckDB can truncate a contiguous free tail after writing its checkpoint
  header: absent declared blocks are accounted for using the actual free
  list, rather than automatically treating a valid compacted file as corrupt.
- Compatible field-ID catalog subset verified for storage version 64,
  serialization compatibility 1 (DuckDB v1.1.0), and version 67,
  compatibility 6 (DuckDB v1.4.3). Schema names, tables and columns, known
  logical type descriptors (including decimal/enum type descriptors),
  supported constraint and index allocator counts, row-count metadata and
  validated table metadata pointer descriptors (not followed), sequence
  names/usage/cycle, types, view name/aliases/type descriptors, and known
  index or macro entry prefixes. SQL, comments, tags and enum literals are
  not returned as raw values; lengths/counts and inert identifiers only.
  Unknown/untyped catalog field layouts, expressions, complex query trees,
  unsupported types or unsupported catalog compatibility stop parsing at
  that exact boundary. A named partial entry may be retained and later
  entries remain opaque. There is no guessing or delimiter/magic scanning.
  Because the internal storage format is versioned, this is not a general
  complete DuckDB catalog deserializer.

Limits: 64 physical checksum-verified metadata blocks and 2,048 metadata
subblocks per chain; 8 MiB metadata-chain payload; free/shared lists up to
16,384 entries each and metadata allocation list up to 4,096 entries; bounded
catalog input 8 MiB, at most 4,096 entries/list elements and 4,096 aggregate
completed table columns, 24 nested type levels, 1 MiB per string and 4,096-byte
name limit. All pointers constrained to declared and physical bounds; catalog
slots checked against allocated metadata, with cycle/reuse and checksum
validation. `complete` means the supported checkpoint metadata inventory
succeeded, not a database integrity audit or query result. Encrypted or
unsupported portions explicitly remain incomplete.

No runtime dependencies; no native DuckDB bindings or external program;
no decryption, SQL/expressions/extension execution, WAL replay, data page
reads, row/column data extraction or arbitrary external path access.

References: [DuckDB storage versions](https://duckdb.org/docs/stable/internals/storage),
[tagged v1.1.0 block manager](https://github.com/duckdb/duckdb/blob/v1.1.0/src/storage/single_file_block_manager.cpp),
[tagged metadata manager](https://github.com/duckdb/duckdb/blob/v1.1.0/src/storage/metadata/metadata_manager.cpp),
[tagged catalog/checkpoint manager](https://github.com/duckdb/duckdb/blob/v1.1.0/src/storage/checkpoint_manager.cpp),
[tagged create-info serialization](https://github.com/duckdb/duckdb/blob/v1.1.0/src/storage/serialization/serialize_create_info.cpp),
[v1.4.3 block manager](https://github.com/duckdb/duckdb/blob/v1.4.3/src/storage/single_file_block_manager.cpp),
[DuckDB encryption](https://duckdb.org/2025/11/19/encryption-in-duckdb).

Existing `priv/test.duckdb` independently opened read-only using DuckDB 1.1.0:
19 physical 256 KiB blocks, 17 user tables with matching declared row counts;
all 22 header/block checksums independently reproduced in Python. Six original
synthetic fixtures generated and read-only validated with Python DuckDB 1.1.0
and 1.4.3: empty checkpoint, simple schema/sequence/table, complex enum/PK
catalog with unsupported view query, two 16 KiB block databases (one with
actual free blocks and one with a compacted free tail), and an encrypted
storage file using a synthetic test-only key. No runtime DuckDB code used.
