# Gzip metadata

`FormatParser.parse/1` recognizes Gzip magic bytes and returns an
`Archive` with `format: :gz` (SVGZ continues to use the existing SVG
detection route). The parser inventories individual RFC 1952 members,
including concatenated streams, not just the final eight bytes.

- Member method, flags, reserved bits, original modification time (zero means
  unavailable), XFL compression hint, OS ID, ISO-8859-1 original filename and
  comment, optional header CRC16, and lexical filename risk descriptors.
- Extra subfields, declared lengths and identifiers, with BGZF's `BC`
  member-size descriptor, exact block boundary and 64 KiB output checks,
  canonical EOF marker and missing-marker diagnostic. Other extra payloads
  remain opaque.
- An RFC 1951 structural scan of stored, fixed and dynamic Deflate blocks
  validates bounded Huffman tables, symbols, lengths, distances and stored
  block lengths. It counts uncompressed bytes without materializing the
  output and locates the actual member trailer. Reports compressed size,
  block types/counts, literal/match counts, stored bytes, padding bits and
  work count.
- Trailer CRC32 and ISIZE, exact header/data/trailer offsets and member sizes,
  structural ISIZE comparison modulo 2^32 (the trailer alone cannot report
  larger exact lengths), optional streamed data CRC32 verification, aggregate
  member and size statistics. Zero byte padding is tolerated between and
  after members; unexpected nonzero data stops traversal without resyncing
  to a later signature.

The parser never returns, extracts or writes file contents. When the exact
structural output length fits the remaining verification budget, OTP zlib
computes CRC32 incrementally, discarding bounded output batches. A skipped
verification reports `crc32_valid: nil` rather than claiming success. A
checksum-failed member with a known structural boundary does not cause
the next member's trailer to be misattributed. Invalid headers or malformed
Deflate stop traversal; an incomplete member retains available header or
structural fields but no guessed trailer. `complete` indicates traversal
to the supplied end (including tolerated padding), whereas
`integrity_verified` requires all complete members' CRC and ISIZE checks.

Limits: 64 MiB total input walked, 8,192 members, 4 MiB aggregate headers,
4,096 bytes per filename/comment, 128 extras per header and 16,384 across
the archive, 2 million structural symbols across the archive and 8,192
Deflate blocks per member, 16 MiB aggregate expanded bytes for CRC checking.
The structural output count can exceed the CRC budget, without allocating
expanded content. Unknown compression methods and reserved flags are
reported as unsupported; no decompression is attempted.

References: [RFC 1952](https://www.rfc-editor.org/rfc/rfc1952),
[RFC 1951](https://www.rfc-editor.org/rfc/rfc1951),
[SAM/BAM BGZF format](https://samtools.github.io/hts-specs/SAMv1.pdf#page=13).
The three original Gzip fixtures were generated with Python zlib/gzip and
independently verified with Python gzip decompression and system gzip -t
(the system verifier ran on the concatenated fixture without its seven
trailing zero padding bytes). Raw Deflate vectors were independently
cross-checked with Python zlib, in addition to the pre-existing Gzip fixture.
