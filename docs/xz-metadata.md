# XZ metadata

`FormatParser.parse/1` recognizes XZ magic and returns an
`Archive` with `format: :xz`. The parser walks backwards from validated
stream footers and Index fields, deriving exact block positions without
searching compressed bytes or requiring file payload decompression.

- Stream header and footer flags, CRC32 verification, encoded/decoded
  Backward Size, Index offset/size/CRC and record count. Canonical 63-bit
  VLIs; each Index record gives unpadded and declared uncompressed sizes.
  Concatenated streams and valid four-byte-multiple zero padding are
  inventoried in original order.
- Per-block offsets, padded/unpadded size, CRC-checked header, flags,
  optional header compressed/uncompressed sizes and consistency against the
  Index, actual compressed/check/padding extents and zero-padding checks.
- Filter IDs and property lengths; LZMA2 dictionary size, Delta distance,
  BCJ (x86, PowerPC, IA64, ARM, ARM Thumb, SPARC, ARM64, RISC-V) start offset
  and alignment where defined. Unknown filter properties are not exposed
  or interpreted. Unsupported filter chains remain opaque.
- Check ID/type, raw encoded check bytes in hexadecimal (on-disk byte order),
  CRC32, CRC64/XZ, SHA-256, no-check, and reserved ID descriptors.
  Bounded verification for LZMA2 with up to three prior Delta filters,
  reusing pure Elixir LZMA2 metadata decoder and OTP CRC/crypto primitives.
  Returned data contains only exact decoded-size and integrity-check
  verification status, never original payload.
- Aggregate stream/block counts, declared uncompressed and known compressed
  sizes, ratio, padding, verified-block counts, warnings and unparsed prefix.

Decoded size and check validity are independent of declared Index sizes.
No-check streams and unsupported checks/filters do not claim validated
data integrity. BCJ filters remain descriptive (not decoded); invalid
checks and malformed compressed data are reported without changing validated
Index boundaries. Header/footer/Index CRC failure stops backwards traversal
where an exact preceding stream boundary cannot be established; a readable
first header may still be reported. Index-derived block boundaries allow
retaining other blocks when one block header is malformed. Unknown/trailing
nonzero bytes are not silently searched for a different footer.
`complete` indicates structural traversal of all streams and blocks,
while `integrity_verified` requires all block checks to validate. No
external processes, third-party runtime dependencies, extraction, writes,
or external resource retrieval are used.

Limits: 1,024 streams, 8,192 total indexed blocks, 4 MiB aggregate Index
bytes and 4 MiB total stream padding examined. Block headers are 8–1,024
bytes; at most four filters per block. Verification only when a compressed
block is at most 2 MiB and declared output at most 512 KiB, under a 4 MiB
aggregate declared-output verification budget. The decoder never allocates
the advertised dictionary size, and original output is transient and bounded.
Larger and unsupported streams expose declared metadata, not claimed CRC
or size verification.

Reference: [Tukaani XZ file format specification](https://tukaani.org/xz/xz-file-format.txt).
Original synthetic fixtures were generated with Python liblzma and xz:
four concatenated streams with 16 bytes of valid padding, four-block
CRC64, CRC32 Delta, SHA-256 x86 BCJ and empty stream; independent CRC32,
CRC64/XZ, SHA-256 and no-check blocks; and 1 MiB expansion fixture.
All three were independently verified with `xz -tv` and Python/xz
decompression; detailed sizes and filters matched `xz --robot --list -vv`.
The bounded verifier was additionally cross-checked against 32 independent
Python liblzma vectors.
