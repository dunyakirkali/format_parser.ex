# SQLite 3 metadata

`FormatParser.parse/1` returns `format: :sqlite3` when the existing SQLite
signature is recognized. Parsing requires the complete 100-byte SQLite 3
header, validates page geometry, and never opens a database connection.

- Full header fields: page size (including 64 KiB encoding), reserved and
  usable bytes, read/write versions and rollback/WAL mode, payload fractions,
  file-change counter, declared/physical/accessible page counts,
  freelist trunk/count, schema cookie and format, suggested signed cache size,
  largest root page, text encoding, user/application IDs, auto-vacuum and
  incremental-vacuum flags, version-valid-for and writer SQLite version.
  The in-header page count is trusted only if nonzero and the change counter
  matches version-valid-for, and then bounded by the physical image.
- `sqlite_schema` table b-tree rooted at page one (100-byte header offset),
  table interior/leaf page headers and cell pointers, freeblocks, rowid order,
  local payload size calculation and bounded overflow chains. Only schema
  records are decoded, in UTF-8/UTF-16LE/UTF-16BE. Object type, name, table
  association, root page, internal `sqlite_` indicator, rowid and DDL byte
  length/presence/leading CREATE classification. SQL text itself is never
  returned; default values or trigger bodies may contain private data.
- Root page headers for listed application tables/indexes only, including
  index b-tree roots of WITHOUT ROWID tables. No read or traversal of root
  page cell pointers or application records. Virtual table entries and views/
  triggers have no physical b-tree root. Aggregate object/root type counts
  describe only the observed schema and its roots, not all database pages.
- Freelist trunk links and leaf page numbers/counts (not leaf content),
  actual vs declared free counts and repeated-page checks; computed pointer-map
  locations/count and capacity in auto-vacuum mode, excluding pending-byte
  lock page. Pointer-map payload contents are not read.

Bounds: 1,024 schema b-tree pages, 8,192 cell pointers per schema page,
8,192 schema records, depth 32, 4,096 overflow pages, 1 MiB per schema
record, 8 MiB aggregate schema payload bytes, 4,096-byte object name limit,
1,024 freeblocks per schema page and 8,192 in total, 1,024 freelist trunks and 8,192 total
freelist pages. Metadata is bounded to declared/physical accessible pages.
Repeated pages, malformed offsets, overlapping schema cell/freeblock spans,
invalid record types and encodings, inconsistent leaf depth and mismatched
counts produce explicit warnings. `complete` means the supported metadata
inventory succeeded; it is not equivalent to SQLite's `integrity_check`, a
full b-tree or database validation, or a transactionally consistent snapshot.

No SQLite library or external process at runtime, no opening or mounting
supplied paths, no SQL execution, no application cell/record extraction,
no arbitrary page scanning, no reading free leaf or pointer-map payloads,
no WAL/rollback journal replay, no encrypted SQLite extension support.
WAL-mode headers may describe a main database that is stale relative to a
separate WAL; supply a checkpointed database for the current schema.

References: [SQLite database file format](https://www.sqlite.org/fileformat2.html),
[SQLite schema table](https://www.sqlite.org/schematab.html).

Five original SQLite fixtures created with Python's SQLite 3.54.0 and each
checked via `PRAGMA integrity_check` and schema/PRAGMA queries: empty database,
UTF-16LE incremental vacuum with freelist, UTF-16BE with 77 schema objects,
7 schema overflow pages and multiple interior/leaf pages, 64 KiB WAL-mode
checkpointed database, and FULL auto-vacuum FTS5 virtual/shadow tables.
Existing `priv/test.sqlite3` independently checked with SQLite CLI 3.53.3.
The record decoder was also directly checked against independently generated
real UTF-8/UTF-16LE/UTF-16BE schema cell vectors.
