# 7z metadata

`FormatParser.parse/1` recognizes the six-byte 7z signature and returns an
`Archive` with `format: :"7z"`. Supported version-major 0 start and next header
CRCs are checked before metadata is returned.

- Start/next header sizes, offsets, version, CRCs, trailing bytes and warnings.
- Main, additional, and encoded-header packed stream inventory: offsets,
  sizes, declared CRCs, extent checks, folder coder IDs and known methods,
  LZMA dictionary sizes, input/output stream indices, bindings, packed
  indices, final output sizes, substream sizes/CRC32s, solid and AES flags.
  Packed streams shared by solid files are not attributed to individual files.
- Plain and supported encoded headers: file names (UTF-16LE), created,
  accessed and modified FILETIME timestamps, Windows and Unix mode attributes,
  empty-stream, empty-file, directory, anti and Unix symlink descriptors,
  start positions, lexical path risks, folder associations, uncompressed and
  where independently available compressed sizes, CRCs, methods and counts.
- Pure BEAM Copy, LZMA1 and LZMA2 decoding of a **single-coder metadata
  header stream only**, with exact decoded length, range decoder validation,
  and CRC checks (where defined). No runtime library, NIF or external process.
  Encrypted header graphs remain opaque; encrypted file data can still be
  inventoried when the header is readable.

File payloads are never decoded, decrypted, opened, extracted, or validated;
CRC32s are declarations except for validated start/next and decoded metadata
headers. Link target payloads are not read. No paths or volumes are followed.
External file properties are recorded as incomplete descriptors without
decoding secondary streams; external folder definitions, multi-coder encoded
headers, unsupported encoded methods, malformed graphs and SFX are not
decoded. Unknown sized archive/file properties retain identifiers and sizes,
except repeatable alignment padding. No full integrity or completeness
guarantee is implied by header metadata; the `complete` flag denotes a
readable supported header with no recorded unsupported field or extent issue.

Limits: next header and compressed metadata header at most 2 MiB; decoded
metadata header at most 512 KiB; up to 8,192 files, packed streams or total
substreams per stream section, 1,024 folders, 16 coders and 32 input/output
streams per folder, 256 property records and 4,096 UTF-16 units per name.
LZMA1 contexts with lc+lp > 4 and unsupported coder graphs are left opaque.
LZMA dictionary references are bounded by actual output rather than allocating
the declared dictionary. Malformed/truncated input returns warnings and does
not expose checksum-failed header contents.

Reference: [7-Zip SDK 7z format specification](https://github.com/ip7z/7zip/blob/main/DOC/7zFormat.txt),
[method IDs](https://github.com/ip7z/7zip/blob/main/DOC/Methods.txt),
[LZMA SDK](https://www.7-zip.org/sdk.html). Original synthetic fixture
archives were created and tested using 7-Zip 26.06; an LZMA2 metadata-header
variant was encoded with Python liblzma and independently tested with 7-Zip.
Encrypted fixtures use the synthetic passphrase `fixture-only` for external
test-tool verification only. The pure Elixir decoder is also independently
cross-checked against raw Python liblzma LZMA1 and LZMA2 vectors.
