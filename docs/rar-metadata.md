# RAR metadata

`FormatParser.parse/1` recognizes the exact RAR 1.5–4.x (RAR4) and RAR 5/7
(RAR5) signatures and returns an `Archive` with `format: :rar`. The
`intrinsics.version` is the header family (4 or 5), not the producer's release.

- Sequential block inventory: type, flags, header/data sizes and offsets,
  header CRC status, data extent, main/end metadata, volume/solid/recovery and
  locked flags, unknown/skippable records and unparsed trailing bytes.
- File entries and service records separately: names, lexical path issues,
  Unix/DOS attributes, directory and link kinds, compressed and declared
  uncompressed sizes, method, dictionary size, required unpack version or
  compression algorithm version, file CRC and its split-file scope.
- RAR4: legacy names (best-effort UTF-8/CP437), Unicode delta names, large-file
  sizes, DOS local and extended timestamps, file encryption/salt presence,
  archive header encryption, old embedded comment descriptors (verified
  stored comments only), recovery and authenticity indicators.
- RAR5: header and file encryption descriptors (without salts, IVs or
  password-check bytes), BLAKE2sp hash descriptors, Unix/FILETIME timestamps
  and nanosecond fractions, redirections, owners, file versions, service data,
  quick-open/recovery locators, original archive metadata. Unknown extras
  retain IDs and lengths only. An explicit stored, unencrypted archive CMT
  record with matching CRC and valid UTF-8 is eligible for plaintext metadata.
- Entry counts, known sizes, file/directory/link/encrypted/split counts and
  compressed/uncompressed ratios (per entry and aggregate only when sizes are known and not split; split sizes are declarations,
  not reconstructed archive-wide totals).

The supplied bytes are not unpacked or decrypted. CRC verification covers
headers, not file data; stored plaintext comment CRCs are checked separately.
No external paths, link targets, neighboring volumes, quick-open cache or
recovery payloads are opened. Compressed comments, legacy service comments
with ambiguous encodings, unknown extras, and encrypted headers are opaque.
RAR 1.4 and self-extracting executables are not recognized. Nonstandard
legacy header CRC conventions may stop parsing. Legacy code pages are
heuristic, no timestamp timezone is invented, and malformed extra fields
may be reported as invalid rather than decoded.

Limits: 8,192 blocks, 16 MiB aggregate headers, RAR5 header-length vint at
most three bytes (body at most 2,097,151 bytes), 64-bit variable integers,
128 extras per header and 16,384 across the archive, 4,096-byte names and
4,096 UTF-16 name units, one eligible RAR5 plaintext comment up to 64 KiB,
and 256 warnings. An end block means the current volume header traversal
reached its end, not that contents or a complete multi-volume set were
verified. Invalid CRCs and out-of-bounds headers stop traversal; an intact
header with missing data is retained as a truncated extent.

References: [RARLab RAR 5 format](https://www.rarlab.com/technote.htm),
[legacy RAR format technical note](https://sources.debian.org/src/rar/2%3A4.0.b3-1/technote.txt/),
[UnRAR reference header definitions](https://sources.debian.org/src/unrar-nonfree/1%3A7.1.8-1/headers.hpp/).
Original fixtures were generated with RARLab RAR 7.23 (RAR5), and a
handwritten stored RAR4 archive. RARLab tested the stored, solid and encrypted fixtures and the full original
three-volume set (only its first volume is retained here); libarchive
(`bsdtar -tvf`) independently listed both unencrypted archives. Encrypted
fixtures use the synthetic passphrase `fixture-only` for test-tool
verification only; no runtime decompression or decryption dependency.
