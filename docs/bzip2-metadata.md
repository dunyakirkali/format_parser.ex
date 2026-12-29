# Bzip2 metadata

`FormatParser.parse/1` recognizes the existing BZh signature and returns an
`Archive` with `format: :bz2`. The level digit 1–9 declares the transformed
block-size ceiling (100–900 kB). Invalid or truncated level/header bytes
are reported instead of guessing block boundaries.

- Exact bit-level block markers and end-of-stream marker; concatenated
  streams at the next byte boundary, stream/marker offsets, compressed
  bit lengths, stream size, final pad bits and nonzero-pad diagnostic.
- Per-block declared CRC-32/BZIP2, randomized flag, original BWT pointer,
  alphabet size, Huffman group and selector counts, groups consumed,
  header-length bits, decoded MTF symbol and bounded work counts.
- Huffman/MTF/RLE2 traversal determines the exact transformed size and
  EOB bit position, never searches for marker-like bytes. For non-randomized
  blocks, bounded reverse BWT and first-stage RLE yield the exact original
  data size; CRC-32/BZIP2 is computed incrementally using small bit-reversed
  CRC batches. No original file content is returned, extracted or written.
- Declared block CRCs are folded into the rotated/XOR combined checksum
  and compared to the end marker; the independently computed combined CRC
  is separate. If any block cannot be verified, the computed combined CRC
  is unknown, even when stored declarations are consistent. Block CRC
  failure is distinct from stream structural completion.
- Aggregate counts, transformed/original known sizes, compressed sizes and
  ratios, verified blocks, unparsed bytes and warnings.

Legacy randomized blocks retain the structure, CRC declaration and flag but
their original size and CRC verification are opaque. Non-randomized expansion
can exceed the CRC budget: the exact size is still counted without
materializing the original content, and CRC is explicitly marked unverified.
Malformed/truncated Huffman, selector, BWT pointer, run or marker data stops
at the failed block, never resynchronizes to a later magic sequence.
Unrecognized trailing bytes are not silently parsed. `complete` describes
traversal to the supplied end; `integrity_verified` requires all block CRCs
and computed combined CRCs to validate.

Limits: 64 MiB total input walked, 1,024 streams, 8,192 blocks, 2 million
Huffman/selector work units and 4 MiB transformed BWT bytes across the
archive; no block exceeds its declared 100–900 kB limit. At most 16 MiB
original bytes are CRC-checked across the archive. One bounded transformed
block and its inverse permutation are held transiently, while original
data are counted or CRC-checked in small batches and discarded.
No external decompressor, NIF or runtime package is needed.

Reference: [bzip2/libbzip2 manual](https://sourceware.org/bzip2/manual/manual.html),
[original decompression source](https://github.com/libarchive/bzip2/blob/master/decompress.c),
[block/combined CRC reference](https://github.com/libarchive/bzip2/blob/master/bzlib.c).
Three original synthetic fixtures were generated with Python bz2
(compression levels 1, 5 and 9; concatenated multiblock and empty streams,
17 MiB high expansion, standard CRC check) and independently validated
with system bzip2 -tv. Raw block scanner vectors were independently
cross-checked with Python bz2.
