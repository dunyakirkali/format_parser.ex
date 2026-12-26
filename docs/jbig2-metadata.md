# JBIG2 metadata coverage

Standalone JBIG2 files (.jb2 or .jbig2) return an Image with format `:jb2`.
The top-level dimensions describe page 1, not the combined document or an
arbitrary region. A missing or unresolved dimension is `nil`.

| Structure | Extracted metadata |
| --- | --- |
| File header | Organization (sequential or random access), flags, unknown/declared page count, extended template and colour-extension flags |
| Segment headers | Number, type and name, flags, page association and field size, references and raw retain bits, header/data byte offsets, declared length and actual known length |
| Page information (48) | Per-page width, height, X/Y pixels per metre (zero means unspecified), lossless/refinement flags, default pixel value and combination operator, auxiliary buffers, colour and striping flags |
| End of stripe/page/file (49–51) | Stripe end-row coordinates, completed page and EOF markers, trailing bytes |
| Profiles (52) | Numeric profile identifiers |
| Regions | Common width, height, location and combination/colour flags |
| Colour palette (54) | Header flags, colour-space code, component count/size and number of values |
| Extensions (62) | Type, necessary/dependent/reserved bits, bounded raw bytes; ordered Latin-1 or UCS-2BE comment name/value pairs as original encoded bytes |
| Other segment types | Named or numeric inventory with offsets and sizes; no bitmap or coding-table decoding |

The segment inventory is in input segment order. Pages are ordered by page
number. The observed page count is separate from the header's declared count;
a missing declaration remains `nil`. For an initially unknown striped
height, the final stripe's zero-based row plus one becomes the height only
after an end-of-page marker and valid stripe progression, without a region
after the final stripe. Unknown-length streaming segments are not decoded or
searched for speculative subsequent headers; scanning stops with a warning
and previously extracted metadata is retained.

Random-access files use the EOF header to locate the first body. For
interoperability, the repository's existing real-world fixture (800 × 1200)
has a nonzero EOF page association and comments before page information;
these do not prevent extraction when the EOF body is empty. The parser
reports structural irregularities. Sequential files may omit the EOF
segment. `complete` indicates the scan finished, not that every JBIG2
conformance rule has been validated.

Safety limits: 10,000 segment headers, 65,536 references in total, 1 MiB
aggregate extension/profile metadata, 64 KiB per extension, and 1,024
profile identifiers per profiles segment. The parser bounds declared
lengths by remaining bytes and does not allocate page-sized bitmaps or
follow segment reference chains. Unmapped extensions and coding segments
are preserved as inventory (or bounded raw extension bytes), without
interpreting arithmetic, MMR, Huffman, dictionary, palette-value or
colour-section codestreams. Embedded PDF JBIG2 streams lack the standalone
file header and are outside this parser's scope. This is metadata inspection,
not an image decoder or a conformance checker.

## References

* [ITU-T T.88 (2000)](https://www.itu.int/rec/T-REC-T.88-200002-S/en),
  sections 7.2–7.4 and Annex D.
* [Amendment 2 (extended adaptive templates)](https://www.itu.int/ITU-T/recommendations/rec.aspx?rec=6389).
* [Amendment 3 (colour extension)](https://www.itu.int/ITU-T/recommendations/rec.aspx?id=11312).
* [ITU-T T.88 (2018 consolidated edition)](https://www.itu.int/rec/T-REC-T.88-201808-I/en).
