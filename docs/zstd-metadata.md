# Zstandard metadata

`FormatParser.parse/1` returns an Archive with `format: :zstd` for standard
and skippable Zstandard magic numbers. It walks concatenated frames by exact
lengths, with no searching for magic inside compressed data.

- Frame descriptor flags, single-segment indicator, dictionary ID and field
  widths, declared content size, window descriptor and size, header size,
  optional XXH64 low-32 checksum, exact offsets and total frame lengths.
- Raw/RLE/compressed block headers, logical (raw/RLE) or compressed (compressed
  block) sizes, physical stored size, offsets and last-block marker. Reserved
  flags/types and invalid lengths are rejected; unused flags are descriptive.
- Skippable frame ID and length; no custom payload is returned.
- Terminal seekable table in skippable frame 0x184D2A5E, with footer magic,
  count/flags, exact entry sizes and offsets, optional checksums; cross-checks
  all preceding frame extents, known decompressed sizes and available hashes.
- Aggregate frame/block counts, declared and verified uncompressed sizes, and
  compression ratio when declared sizes are known.

On OTP 28+ with the built-in `:zstd` module, bounded single-frame decompression
may transiently verify content size, compressed data and optional checksum;
output is discarded, never returned or written. Older OTP versions still
provide structural inventory. Verification is separate from structural
traversal (`complete`): `verification` explicitly indicates verified, invalid,
unsupported, dictionary required, or limit. A dictionary is never fetched or
supplied. An unsupported or budget-limited frame can be structurally complete
without proving content validity; seek table validity likewise does not imply
checksum verification if original content was not decoded. Unknown content
sizes remain unknown unless verified. Skippable payload bytes are not validated.

Bounds: 1,024 frames, 8,192 block headers, 1,024 seek table entries; verification
has an 8 MiB aggregate output budget and 8 MiB window limit. Native verification
is attempted only when the conservative maximum output derived from every
block fits the remaining budget. No extraction, mounting, external access,
third-party dependency, decoding of custom skippable data, or dictionary loading.

References: [RFC 8878](https://www.rfc-editor.org/rfc/rfc8878.html),
[official Zstandard format](https://github.com/facebook/zstd/blob/dev/doc/zstd_compression_format.md),
[seekable format](https://github.com/facebook/zstd/blob/dev/contrib/seekable_format/zstd_seekable_compression_format.md),
[OTP zstd](https://www.erlang.org/docs/28/apps/stdlib/zstd.html).

Original synthetic raw, multiblock, unknown-size frames generated with the
Zstandard reference CLI v1.5.7; concatenation, skippable frames and spec-directed
seek table composed from those frames. All six files independently validated
using `zstd -lv` and `zstd -t`; the dictionary fixture uses a locally trained
synthetic dictionary (ID 12345) used for test validation only, not supplied
to FormatParser.
