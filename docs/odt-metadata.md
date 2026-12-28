# ODT metadata

FormatParser.parse(binary) returns a document with format :odt. The
parser recognizes exact OpenDocument text MIME types (including text
template/master/web variants, preserving prior classification), verifies
the first-class mimetype member and reads the root ODF manifest. Other
supported ODF package MIME types remain detection-only for now. Incomplete
archives can retain legacy detection with complete: false.

## Extracted metadata

- **Package**: exact MIME type, MIME member placement/compression marker,
  manifest version and root entry, entry count, declared media types and
  sizes, package media counts, embedded object/subdocument descriptors,
  thumbnail and macro part presence. Directory lookup remains case-sensitive.
  Manifest entries are descriptors; their payloads are not retrieved.
- **Root meta.xml**: Dublin Core title/subject/description/creator/date/
  language, initial creator, creation/print dates, printed-by, generator,
  editing cycles/duration and repeated keywords; cached document statistics
  (pages, words, characters, paragraphs, tables, images and other declared
  fields), template/reload/hyperlink behavior descriptors. Typed custom
  metadata retains name, raw and converted string, boolean, numeric, date
  or fixed duration values. Dates retain original lexical representation and
  parsed UTC/offset or local date/time where available; no invented timezone.
  Calendar-relative durations retain raw value without a seconds estimate.
  Page count comes from the cached statistic, not document pagination.
- **Text structure**: paragraphs/headings/levels, lists/items/depth,
  sections (name/style/protection/display), tables, rows/cells/columns,
  text spans, bookmarks and reference/field/index/break counts, note
  classes/IDs, annotation names and counts, tracked change region IDs,
  insertion/deletion/format-change and marker counts; style usage,
  shapes/frames/images/objects/plugin counts and inert hyperlinks/resource
  reference descriptors with external/internal presence. Embedded object
  directories are recognized without reading their content.
- **Styles**: root styles.xml and content.xml automatic styles, style
  names/families/parent/master references and counts, number style counts,
  font-face and list style descriptions/levels, page layouts, page dimensions,
  margins, padding, orientation and selected lexical settings with bounded
  physical-unit conversion to points, master page/header/footer counts.
- **Settings**: config group descriptors and count, selected display, layout
  and print settings with typed values. Arbitrary settings and printer/
  connection data are not returned.
- **Protection**: manifest encryption presence, resource paths, names of
  algorithms/key derivation and iteration/key length attributes; no keys,
  IVs, salts, checksums or decryption. ZIP encrypted entry count, presence
  and structural signature count for known signature files, Basic/Scripts
  path inventory, script/execute-macro element/descriptors and change
  protection presence. No signature validation or macro execution.

Root metadata is strictly read from meta.xml. Embedded Object N/meta.xml
files never populate document properties. Counts observe markup, including
tracked deletions, notes or annotations; they are not rendered counts.

## Safety and limits

Reuses the shared bounded ZIP32/XML reader described in
[DOCX metadata](docx-metadata.md): at most 8,192 ZIP entries and an 8 MiB
directory; selected compressed/expanded parts up to 8 MiB, 32 MiB
aggregate selected part bytes and 2,048 read attempts; XML depth 64 and
250,000 events per part. Case-insensitive duplicate ZIP paths are rejected
by the shared directory; otherwise exact case-sensitive paths are used.
Internal links are normalized using package-relative safe paths; unsafe
traversal, encoded separators, invalid characters and external URLs are
not opened, inline data and JavaScript href payloads are omitted.
No DTD/entity expansion, decompression of arbitrary resources, disk
extraction, macros, network retrieval, content rendering or decryption.
Declared encrypted selected members are skipped.

Bounds: 8,192 manifest records, 512 media/embedded/macro inventory
descriptors, 512 custom properties and keywords, 16 KiB captured
metadata values, 2,048 style definitions/histogram keys, 512 page layouts,
master pages/list styles/font faces/sections, 1,024 tables/annotations/
notes/change descriptors, 2,048 resource references, 512 setting groups,
and selected scalar settings. Larger collections may truncate;
complete means recognized root content and selected parsing produced no
warnings, not schema validity or exhaustive collection. Missing required
content/manifest, encrypted or oversized selected parts, malformed XML
and MIME mismatch produce warnings. Optional metadata, styles and
settings may be absent.

No paragraph/comment/revision/field text, formula or macro instructions,
binary payloads, nested document metadata, full styling/font rendering,
RDF, arbitrary extension interpretation, actual pagination, protected
document decryption, signature trust, ZIP64 or multi-disk ZIP support.
ODF 1.2/1.3 common metadata namespaces are recognized; not every ODF
extension or feature is modeled.

## References and evidence

- [OASIS ODF 1.3 Part 2: Packages](https://docs.oasis-open.org/office/OpenDocument/v1.3/OpenDocument-v1.3-part2-packages.html).
- [OASIS ODF 1.3 Part 3: Schema](https://docs.oasis-open.org/office/OpenDocument/v1.3/os/part3-schema/OpenDocument-v1.3-os-part3-schema.html).
- [OASIS ODF 1.2](https://docs.oasis-open.org/office/v1.2/os/OpenDocument-v1.2-os.html).

Original test-generated-metadata.odt was generated with odfpy 1.4.1.
It reopened in odfpy; ElementTree independently confirmed heading, section,
table, annotation, master page and custom metadata; unzip -t verified CRC.
The odflint 1.4.1 check reports a known-in-this-run Python 3 bytes-vs-string
false positive for the mimetype comment (it compares b'' against ''). Direct
local and central header inspection confirmed no extra fields/comment,
offset zero and stored compression; the tool emitted no XML grammar errors.
This is not a claim of full ODF schema validation. Existing test.odt
retains its four-page, 913-word root metadata; tests explicitly mutate
the nested Object 1/meta.xml to show it cannot overwrite root properties.
Additional in-memory tests exercise ODF 1.3 version, unsafe links, malformed
and encrypted parts, protected change/signature descriptors and ZIP bounds.
All fixture-generation/validation tooling is test-only.
