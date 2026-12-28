# Web Open Font Format 2.0 container metadata

`FormatParser.parse(binary)` returns `:woff2` and an
`intrinsics.woff2` inventory. Unlike WOFF1, a WOFF2 file stores the
font tables in one Brotli stream, potentially with additional table
transforms. This parser deliberately reads only metadata that is
available before decompression. It does **not** decode Brotli or
reconstruct SFNT; names, cmap coverage, global metrics, layout,
CFF data and other embedded SFNT metadata are not available here.

## Extracted metadata

- WOFF2 header: flavor (numeric and printable descriptor; recognizes
  standalone TrueType, CFF/OpenType, TTC collections), version, declared
  length, table count, reserved field, reference uncompressed SFNT
  size, compressed stream size, optional metadata/private block
  offsets and sizes.
- Ordered variable-length table directory: all 63 known tags and
  explicit custom tags, flag byte, transform version/type, original
  length, transformed length when present, entry byte offset/length,
  declared offset and length in the **decompressed** stream. This is
  not a file offset into the compressed bytes. WOFF2 does not store
  original table checksums; per-table verification status is nil.
  Canonical UIntBase128 uint32 encodings are checked for leading zero
  groups, overlong values, truncation and overflow; cumulative stream
  sizes use non-wrapping integer arithmetic.
- Transform descriptors: null/non-null versions of glyf/loca,
  hmtx version 1 and unsupported transform versions; checks zero
  transformed loca length, order and pairing. No transformed payload
  is examined, and no glyph data or charstrings are returned.
- TTC collection directory: TTC version, ordered face records with
  SFNT flavor, table indices and tags, per-face byte totals, shared
  and unreferenced table indices. Validates bounds, duplicate indices/
  tags, glyf/loca pairing and adjacency in the collection directory,
  and that two fonts sharing an outline table do not link to different
  partner tables. All valid alternate 255UInt16 encodings are accepted.
- Compressed block position and range, expected decompressed byte
  count from directory lengths, compression ratios (compressed /
  transformed stream or original table bytes); RFC 7932 window header
  WBITS/maximum window size. A valid block descriptor indicates only
  valid container range and header prefix, not a valid Brotli stream.
- Optional separately Brotli-compressed XML metadata block:
  compressed/original sizes, ratio, offset, range/header validation
  and WBITS. Its properties are nil; XML is not decoded.
- Private data: offset, length and range validity, never content.
  Checks alignment, zero padding, overlap/truncation, and trailing data;
  accepts up to three terminal zero padding bytes used by reference
  encoders when no private block follows.
- Totals: original vs transformed/untransformed table bytes, table
  counts, a directory-derived reference reconstructed size including
  SFNT/TTC directory overhead, and whether the declared SFNT size
  matches this reference. A mismatch alone is not an error: WOFF2's
  totalSfntSize is advisory, especially for transformed tables.

## Bounds and limitations

Up to 1024 table entries, 256 collection faces, 8192 total table
references, and at most five bytes for any UIntBase128 value. The
parser does not allocate memory based on declared font/table
uncompressed sizes. Unknown transforms and malformed or incomplete
directory records emit diagnostics; a truncated directory prevents
locating the compressed stream.

`container_complete` indicates that the supported container checks
found no issues. It does NOT prove that the compressed stream,
embedded font or reconstructed offsets/checksums are valid.
`complete` is false, `payload_decoded` and
`sfnt_metadata_available` are false, and
`:woff2_brotli_payload_not_decoded` is always present in warnings.

A dependency-free full Brotli implementation would need RFC 7932's
context-dependent Huffman coding, LZ77 history, static dictionary and
transforms, then WOFF2-specific table transforms. OTP has zlib but no
Brotli decoder. No runtime library, NIF, external command, unimplemented
partial Brotli decoder, glyph reconstruction/rendering or network
retrieval is used. WOFF1/TTF/OTF behavior is unchanged.

## Independent validation

The pre-existing 52-byte fixture contains an invalid empty directory
and is recognized with explicit diagnostics. Original real compressed
fixtures were generated using fontTools 4.60.2 with Brotli 1.2.1 and
independently reopened/decompressed by fontTools:

| Fixture | Tables | Original table bytes | Decompressed stream bytes |
| --- | ---: | ---: | ---: |
| TrueType, glyf/loca/hmtx transformed | 25 | 2834 | 2791 |
| CFF1 OpenType (no transforms) | 13 | 1289 | 1289 |
| TrueType, all null transforms | 25 | 2834 | 2834 |

A two-face TTC with shared synthetic tables was generated with
fontTools and then encoded/decompressed using the independent Google
WOFF2 1.0.2 reference tools. The decoded TTC has two six-glyph fonts
with 25 tables apiece; 24 table offsets are shared, names are distinct
table entries. The WOFF2 contains 26 unique tables, 50 table references,
4155 original table bytes and 4123 decompressed stream bytes.
Reference codecs are test-generation tools only, never runtime
dependencies. Tests additionally construct malformed directories,
collection references and Brotli headers as structural fixtures;
they are not claimed to be valid compressed fonts.

## References

- [W3C WOFF File Format 2.0 (2022 Recommendation)](https://www.w3.org/TR/2022/REC-WOFF2-20220310/)
- [RFC 7932, Brotli Compressed Data Format](https://www.rfc-editor.org/rfc/rfc7932.html)
