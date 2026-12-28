# ZIP archive metadata

`FormatParser.parse(binary)` returns `:zip` for generic ZIP archives.
ZIP-based document formats continue to be recognized by the document
parsers first. The generic archive inventory is separate from the
strict, path-normalizing OPC ZIP package reader: arbitrary ZIP entries
may have duplicate or unsafe names, and generic metadata extraction
must retain their inert descriptors rather than use them for lookup.
No file contents are opened or extracted.

## Extracted metadata

- EOCD and ZIP64 EOCD/locator: central directory offset, size, record
  count, disk numbers, entries on this disk, total disk count,
  archive comment, legacy versus ZIP64 values, record extent and
  extensible-data length. The final EOCD is sought within its legal
  comment window, with preference for candidates backed by a central
  header. The comment is decoded as legacy CP437.
- Central directory: ordered entries, producer platform and version,
  extraction version, compression method ID/name, general-purpose
  flags (encryption, data descriptor, UTF-8, strong/masked header
  indicators and compression option bits), CRC32 descriptor,
  compressed/original byte sizes and ratio, entry disk/local offset,
  internal/external attributes, DOS date/time and file comment.
  Numeric CRC values are reported with `crc_verified: false`; they
  are not checked against payload bytes. UNIX permissions and file,
  directory, symlink or special-file descriptors use encoded attributes
  and name suffix. No symlink targets are read.
- ZIP64 extra fields conditionally resolve sentinels for uncompressed/
  compressed size, local offset and disk number. Local ZIP64 and ZIP64
  data descriptors are also recognized even if classic central values
  fit in uint32. Integer arithmetic does not wrap at 32 or 64 bits.
- Extra fields: ID/type/length inventory (including unknown fields);
  extended timestamp (0x5455), NTFS FILETIME, Info-ZIP/PKWARE UNIX times
  and available UID/GID, Info-ZIP UNIX UID/GID (0x7875), CRC-validated
  Unicode path/comment (0x7075/0x6375), WinZip AES vendor version,
  key strength and actual compression method. Strong-encryption and
  certificate fields are descriptors only. Unknown/duplicate/malformed
  extra data is not retained as raw bytes. DOS timestamps are naive
  local time; extended Unix/NTFS values are UTC.
- Local headers: exact range, name, flags, method, version, timestamps,
  CRC/size, extra descriptors and checks against central declarations;
  computed payload start/end without accessing the payload.
  Data descriptors are inspected only at the declared compressed
  extent end, with signed/unsigned and 32/64-bit variants compared
  to central CRC/sizes. Overlapping local extents are diagnosed and
  their local header descriptors withheld.
- Optional archive-extra-data and central digital signature extents;
  no payload or signature authenticity verification.
- Aggregate entry totals and method counts, uncompressed/compressed
  byte totals (only entries with both sizes known), compression ratio,
  file/directory/symlink/special and encrypted counts, exact duplicate
  name count, lexical unsafe-path count. UTF-8 is used when indicated
  and valid, otherwise CP437; CRC-valid Unicode extra fields can
  supply a name/comment. Names are inert, not used as filesystem
  paths. Both stored and Unicode-resolved names are assessed for
  absolute paths, backslashes, parent/dot segments, drive/stream
  separators and NUL. These diagnostics are **not** a comprehensive
  extraction-security validator.

## Partial and split archives

Classic ZIP start signatures retain detection even when truncated.
A final valid empty EOCD is recognized, as are explicit span markers
with a local header. A final split segment with a structurally valid
central directory starting on the supplied disk can be recognized
even if it starts in a compressed/data continuation. Offsets on
unavailable disks are never followed; earlier-disk directory or file
data is not retrieved. Split archives are explicitly partial.

With no EOCD candidate, local-only inventory starts at the initial local
header (or span marker), advances by declared compressed lengths,
and stops when sizes are unknown, a streamed data descriptor is
indicated, input is truncated or structure is invalid. An inconsistent EOCD that can be read is retained with directory diagnostics instead of inventing offsets. No payload
scan for signatures or descriptor discovery is attempted. Streamed
local-only sizes are nil rather than guessed. Arbitrary prefixed/
self-extracting and encrypted central directories are not decoded.

## Resource limits and safety

The EOCD search window is 65,557 bytes; ZIP64 EOCD record size capped
at 1 MiB, directory reads 8 MiB, retained entries 8192, local
variable-header bytes 8 MiB. Up to 128 extra fields per header and
16,384 across each central/local inventory; global advisory warnings
bounded, with per-entry diagnostics retained. Names/comments are
bounded by their uint16 record lengths and those byte budgets.
Declared uncompressed sizes are never used for allocation or to
access payload. All reads are checked slices of the supplied binary.
No decompression, decryption, extraction, filesystem traversal,
command execution or reading archive payloads/linked targets.
`payloads_read` is false. `complete` indicates that the supported
metadata inventory finished without warnings; not proof of validity,
CRC integrity or safe extraction.

## Independent validation

The existing fixture was cross-checked with unzip/zipinfo: one stored
13-byte file, 90-byte central directory at offset 91. Original
generated specimens independently checked with Python's standard
library ZIP test/read APIs and/or unzip include a ten-entry ZIP32
archive (650 original bytes, 117 compressed; stored, deflate, bzip2
and LZMA; Unicode and time/UID extras, a symbolic link and deliberate
unsafe/duplicate paths), 32- and 64-bit streamed descriptors, actual
ZIP64 EOCD/locator, empty archive, and a ZipCrypto-encrypted original
test file. A generated two-part split archive was independently
reassembled/tested with zip/unzip; only its final segment is retained
as a fixture. Tests also construct malformed headers, offset overflow,
extras, descriptor variants and overlap without accessing file data.
Reference tools are fixture-generation/validation tools only.

## Reference

- [PKWARE APPNOTE.TXT ZIP File Format Specification](https://pkware.cachefly.net/webdocs/casestudies/APPNOTE.TXT) (record layouts, ZIP64, encoding, methods, split archives and extra-field identifiers).
