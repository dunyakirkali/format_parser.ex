# ODP metadata

FormatParser.parse(binary) returns a document with format :odp.
OpenDocument presentation and presentation-template package MIME types
are recognized exactly, with package manifest checks. Incomplete archives
can retain detection-only format with complete: false.

## Extracted metadata

- Shared ODF manifest, root meta.xml properties and typed custom metadata,
  cached document statistics, styles, page layout, settings, media and
  embedded descriptors, encryption/signature/macros presence as documented
  in [ODT metadata](odt-metadata.md). Embedded subdocument metadata never
  overwrites the root document's properties.
- Ordered presentation pages (name, ID, index, drawing style, master page,
  presentation layout and header/footer/date-time declaration references).
  Slide count derives from the actual page list, not cached metadata.
  Hidden visibility derives from an explicit page flag or drawing-page
  style and bounded style parent lookup; absent visibility defaults visible.
- Master page and page-layout descriptors with slide and notes canvas
  geometry (raw length/unit and numeric points, orientation). Top-level
  canvas is the first resolved slide canvas, each slide retains its own.
  Presentation page layout placeholder type and selected geometry,
  named styles and drawing-page property descriptors.
- Presentation show settings, custom show names and ordered slide name
  references, title/header/footer/date-time declaration metadata without
  text contents; scripts-container presence.
- Page structural counts of frames, text-boxes, shapes, images,
  connectors, groups, hyperlinks, media/embed/object refs, controls,
  plugin and chart/series elements, paragraphs/spans/lists and tables.
  Notes and annotation structure are counted separately from main page
  content. Placeholder class and style usage histograms, annotation names.
  Local resources and embedded object directories are inert descriptors;
  no chart data, embedded object or image/audio/video payload is read.
- Table descriptors reuse [ODS repeat arithmetic](ods-metadata.md):
  encoded row/cell counts, logical rows/columns/represented cells, typed/
  formula-presence bounds, merged spans, without expanding repeated cells
  or returning cell values. Tables within notes or annotations indicate
  their scope.
- Drawing-page transition mode/style/speed/duration, background and
  visibility flags and selected SMIL transition properties.
  Animation, parallel/sequence/iterate/set/color/motion/transform/audio/
  command/transition element counts and bounded timing, target ID and
  preset descriptors; transition-filter effect type/subtype/direction.
  Legacy animation element presence/counts. No commands, motion paths,
  animation values or scripts are interpreted or exposed.

## Safety and limits

Uses the shared bounded ODF/ZIP/XML reader, see
[ODT metadata](odt-metadata.md): at most 8,192 ZIP entries and an 8 MiB
directory; selected compressed/expanded parts up to 8 MiB, 32 MiB sum
and 2,048 read attempts; XML depth 64 and 250,000 events per part.
No runtime dependencies; no extraction to disk.

Up to 1,024 ordered page descriptors, 256 custom shows (1,024 names
each), 512 declarations/master/page/presentation layout descriptors,
128 placeholders per presentation layout, 2,048 drawing style records
and histogram keys, 512 unique table/annotation descriptors per slide,
2,048 resource references, 1,024 timing nodes and 128 transition
descriptors per slide. Style ancestry resolution stops at 16.
Table repeat/span attributes use the shared ODS reader: invalid becomes
one, parsed positive repeat above 1 trillion clips there, no expansion.
Invalid/clipped explicit repeats and slide/show/declaration limits emit
warnings. Metadata collections may truncate; counts observe markup,
not rendered slides or shapes. Complete means recognized presentation body
and selected parsing without recorded warnings, not schema validity
or exhaustive collections. Hidden count covers observed page descriptors.

No slide, notes, annotation, header/footer, table or embedded text,
actual media/audio/video, formula evaluation, transition simulation,
animation motion paths/commands, arbitrary extension interpretation,
rendering or theme resolution beyond bounded style ancestry and layout
references. XML DTD/entity expansion, external resource retrieval,
macro execution, decryption, arbitrary settings values, ZIP64,
signature trust/verification and nested object extraction not supported.
Other formats preserve existing behavior.

## References and evidence

- [OASIS ODF 1.3 Part 2: Packages](https://docs.oasis-open.org/office/OpenDocument/v1.3/OpenDocument-v1.3-part2-packages.html).
- [OASIS ODF 1.3 Part 3: Schema](https://docs.oasis-open.org/office/OpenDocument/v1.3/os/part3-schema/OpenDocument-v1.3-os-part3-schema.html).
- [OASIS ODF 1.2](https://docs.oasis-open.org/office/v1.2/os/OpenDocument-v1.2-os.html).

Original test-generated-metadata.odp was generated with odfpy 1.4.1
using two slides, original tiny synthetic PNG, shapes, a repeated-cell
table, notes, annotation, hidden drawing-page style, master and notes layout,
transition properties and custom show. odfpy reopened it; ElementTree
independently verified slide order, image/table/notes, repeats,
custom-show order and master-layout reference. unzip -t CRC passed,
and direct MIME header inspection confirmed stored first, no extra
fields/comment (odflint 1.4.1 Python3 bytes-vs-string false positive
documented in [ODT metadata](odt-metadata.md), no XML grammar errors
reported). No claim of full schema conformance. Further in-memory tests
cover inherited visibility and animation/transition descriptors, embedded
chart metadata isolation, trillion repeats, encryption/signature/macros,
unsafe links, malformed/oversized XML, truncation and ODF 1.3/UTF16.
All fixture validation/generation tools are test-only.
