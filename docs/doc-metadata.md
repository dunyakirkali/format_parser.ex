# Legacy Word DOC metadata

`FormatParser.parse(binary)` returns a document with format `:doc`
when a compound file has a reachable root WordDocument stream with the
MS-DOC FIB identifier (0xA5EC). Other CFB files are not identified as DOC
solely from their container signature. Metadata extraction covers Word
97/2000/2002/2003/2007 binary FIB layouts; earlier or unsupported versions
with that identifier retain the format and a warning.

## Extracted metadata

- CFB v3 (512-byte sectors) and v4 (4,096-byte sectors), standard 64-byte
  mini sectors, header revision, FAT/DIFAT/miniFAT counts, reachable
  directory inventory, root storage and root child descriptors (name,
  kind, size, class identifier raw bytes, state flags, FILETIME and
  converted UTC dates). Counts of reachable streams/storage, ObjectPool
  and direct embedded-object storage count, VBA/Macros storage presence.
  Embedded files are not opened or unpacked.
- WordDocument FIB version/backward version, optional nFibNew override,
  installation language, the selected 0Table or 1Table stream,
  template/glossary/AutoText/incremental save/picture flags, read-only
  recommendation/write reservation, encryption and XOR obfuscation
  indicators, meaningful stream size and character-position counts for
  main/footnote/header/comment/endnote/textbox subdocuments. Character
  positions are declared counts, not extracted or decoded body text.
- OLE SummaryInformation and DocumentSummaryInformation known properties:
  title, subject, author, keywords, comments, template, last saved by,
  revision, application, content type/status/language, category,
  company/manager, recorded counts and edit duration, creation/print/
  save timestamps, suggested security flags. Root user-defined property
  set dictionary names and typed values keyed by numeric property IDs.
  Duplicate offsets/IDs and overlapping sets are rejected; mismatched
  stream FMTIDs do not populate unrelated metadata.
- Supported scalar property types: signed/unsigned integers, floating
  point, currency scaled integer, boolean, DATE automation serial/local
  date-time, FILETIME raw 100 ns ticks/UTC (zero has no timestamp),
  ANSI/Unicode strings, raw GUID bytes. Total edit time FILETIME is
  interpreted as a duration. Explicit codepage identifiers are unsigned
  (including 65001). Strings support UTF-16, UTF-8, Windows 1250–1258,
  OEM 437/850, Mac Roman and ISO-8859-1; unsupported byte codepages
  replace high bytes and report a warning. Malformed strings/dictionary
  entries are bounded. Thumbnail, digital signature, vector/array,
  blob and referenced stream/clipboard/object types remain opaque
  descriptors of encoded size and declared length/count, not payloads
  or contents. Unknown types report warnings.
- DOP base cached page/word/character/paragraph/line counts, revision,
  editing minutes, exact-count/include-subdocuments flags and corresponding
  subdocument counts, local creation/revision/print DTTM timestamps,
  default tab/hyphenation settings, saved view/zoom, facing/mirror margin,
  revision/protection/VBA-lock/font embedding flags. No password hash
  or encryption identifier/key/verifier returned.
- Selected FIB table extent descriptors and structural counts (declared
  font/style/list/list-override slots; PLC length-derived footnote/endnote,
  header-range, field marker, bookmark start and format-page records).
  Field marker records are not a count of complete fields. Ordered
  sections from PlcfSed (character-position bounds), safe explicit
  section modifiers from Sepx (page width/height, margins, gutter,
  header/footer distance, columns, orientation, page numbering, break,
  alignment, title page, right-to-left and protection flags); measurements
  in twips and points. Undefined/default layout is not invented.
  Style/font names, full formatting runs, lists, actual text/field
  instructions, drawing objects and page layouts are not reconstructed.

## Safety and limits

The shared read-only CFB reader validates directory reachability and
allocation chain length, cyclic/invalid/out-of-bounds sectors, FAT and
DIFAT marker ownership, root mini stream bounds, root names and selected
stream chain overlap. It never uses an untrusted offset without bounds
checking. MacOS textutil writes an EOC marker for its FAT sector rather
than FATSECT: accept this specific nonconformance with a warning and
reserve the sector so it cannot be used as stream data.

Maximum 16 MiB allocation table each, 1,024 DIFAT sectors, 65,536
sectors per regular or mini chain, 8,192 directory entries, and 8 MiB
per selected stream range. Exact FIB reads cover fixed documented
fields, up to 256 fc/lcb pairs and 16 version words. At most 1,024
OLEPS property entries per set (up to two sets per selected property
stream), 16 KiB per string/name, 1,024 section records and 8 KiB per
section property list. CFB allocation and selected metadata ranges are
read without extracting to disk or joining full Word/table/object
payloads. Selected section properties are read only within declared
meaningful WordDocument bytes. Encryption/obfuscation skips Word
variable FIB/table data; unencrypted standard property sets can still
be inspected, without decrypting anything.

Malformed recognized FIB/table/metadata may return partial descriptors
and warnings. If container/root directory topology or Word stream/FIB
identification cannot be validated, the file is not classified as DOC.
Complete means recognized metadata read without recorded warnings, not
full CFB/Word schema or document validity. Counts from stored headers or
PLC sizes are not independently validated against actual document text.
This is not a full CFB allocation audit (unselected stream chains are
not traversed), red-black tree ordering/color verifier, Word 6/95 reader,
full Word render/text extractor, field interpreter, style resolver,
macro scanner/executor, object parser, signature verifier, decryption
tool, or external resource retriever. No runtime dependencies.

## References and evidence

- [Microsoft MS-CFB](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-cfb/)
  header, FAT/DIFAT/miniFAT, directory and stream structures.
- [Microsoft MS-OLEPS](https://learn.microsoft.com/en-us/openspecs/windows_protocols/ms-oleps/)
  property stream, dictionary, types and standard summary property sets.
- [Microsoft MS-DOC](https://learn.microsoft.com/en-us/openspecs/office_file_formats/ms-doc/)
  FIB, FibRgLw97, FibRgFcLcb97, DopBase, PlcfSed, Sepx and section modifiers.
- Existing `priv/test.doc`: Python olefile 0.47 independently confirmed
  root WordDocument/1Table sizes (85,601 and 4,698 bytes), 512-byte
  sectors, FILETIME creation date; Python struct reads confirmed FIB
  6,244 main CPs and 43 textbox CPs, cached DOP 913 words/6,122
  characters/4 pages/40 paragraphs, one section and A4 page width/
  height (11,906 × 16,838 twips). The public parser matched.
- Original `priv/test-generated-metadata.doc` created with macOS textutil
  from two original plain-text lines and title/author/subject/keywords;
  textutil -info and olefile independently confirmed the four metadata
  properties and type. Parser identifies its nonconformant FAT self
  marker, retains metadata and reports a warning.
- Original `priv/test-generated-cfb-v4.doc` constructed with Python
  struct/UUID and checked with olefile: independent regular/miniFAT
  stream bytes and 4,096-byte sector size, summary properties and
  UTF-16 custom dictionary/scalars independently checked by reading
  property-set offsets via Python struct. This is a deliberately
  metadata-focused synthetic CFB with minimal FIB/table/section
  structures, not a fully renderable Word document.
- Tests include sparse v3 CFB with 110 FAT sectors plus DIFAT extension,
  encryption flags, overlapping allocations and directory/FAT cycles,
  huge/truncated sizes, invalid property/dictionary offsets, seeded
  malformed mutations and non-DOC CFB discriminator.
