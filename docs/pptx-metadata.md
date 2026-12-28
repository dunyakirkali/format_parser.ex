# PPTX metadata

FormatParser.parse(binary) returns a document with format :pptx. It detects
PresentationML via the root office-document relationship and declared main
part type, including templates, slide shows and macro-enabled variants,
rather than relying on a hard-coded main part path. Strict and Transitional
namespaces are recognized. Detection-only results for unverified packages
retain complete: false.

## Extracted metadata

- OPC inventory and core, extended and scalar custom properties, shared
  with [DOCX](docx-metadata.md) and [XLSX](xlsx-metadata.md). Content type
  counts, declared compressed/expanded sizes, media/embedded/custom-XML
  descriptors, macro and signature part presence. Neither embedded data
  nor executable payloads are interpreted.
- Presentation attributes, ordered slide IDs and relationship IDs, actual
  listed slide count and observed hidden slide count (not stale extended
  properties), canvas and notes dimensions in English Metric Units (EMU),
  points and inches, plus declared size type. Master/notes/handout master IDs.
- Custom shows (name, ID, ordered slide relationship IDs), PowerPoint 2010
  section names/IDs and ordered slide IDs, modification verifier presence
  (no verifier credentials or hashes).
- Slide descriptors: ID/index, hidden flag, name and selected lexical
  attributes; shape/picture/group/connector/frame, text-box, paragraph/run
  and field presence counts; placeholder types; table/row/cell and chart
  reference counts; media, audio/video, embedded object/control counts.
  Hyperlink click/hover descriptors with relationship IDs and action
  presence. No text content or action command is returned.
- Transition attributes (speed, advance time/click, selected duration
  extension) and selected effect descriptors; timing, animation, command
  and sequence element counts and time-node ID/duration/preset descriptors.
  No animation motion paths, commands or actual timing simulation.
- Related notes and legacy comments: shape, placeholder and comment
  counts without text; layouts with name/type and related master descriptors;
  chart types, series and axis counts without data, embedded sheet content
  or chart titles. Root, presentation, slide and selected related-part
  relationships retain mode, target, resolved internal part and presence.
  External relationship count covers root/presentation/slides only.
- Slide/notes/handout masters, master-related layouts/themes, directly
  linked themes and table-style parts, presentation/view property settings;
  theme scheme names and Latin font descriptors. No full theme resolution.

## Safety and limits

Uses the shared OPC ZIP/XML infrastructure documented in
[DOCX metadata](docx-metadata.md): at most 8,192 ZIP32 entries and an 8 MiB
directory; selected parts up to 8 MiB compressed and expanded, 32 MiB
aggregate selected part bytes and 2,048 read attempts; XML depth 64 and
250,000 events per part with bounded lexical attributes. No runtime
dependencies. No disk extraction, external XML DTD/entity resolution,
network retrieval, code or macro execution, decryption or rendering.

Up to 1,024 ordered slide descriptors, 512 declared master descriptors,
256 sections and custom shows with 1,024 references each, 1,024 animation
time-node and hyperlink descriptors, 128 transitions with 32 effects each,
2,048 histogram keys, 128 related parts per type, 128 layouts and 32 themes
per master. Shared OPC limits also apply. Counts are XML element observations,
not rendered shape counts; compatibility alternatives can contribute more
than once. Missing or malformed selected parts can leave partial metadata.
Complete indicates recognized main root and selected traversal with no recorded
warnings, not full schema validity or exhaustive collection. Hidden slide
count is limited to slides successfully read; unknown visibility is nil.

No Full DrawingML, SmartArt, modern threaded comments, custom/open
extension rendering, chart data, embedded workbook decoding, text
transcription, slide rendering, signature trust/verification, edit protection
enforcement or arbitrary nested relationship traversal. ZIP64, encryption,
unsupported compression and unrecognized URI schemes remain unsupported.
Other document formats retain their behavior.

## References and evidence

- [ECMA-376 / ISO/IEC 29500](https://ecma-international.org/publications-and-standards/standards/ecma-376/),
  Part 1 (PresentationML, DrawingML, document properties), Part 2 (OPC),
  Part 3 (markup compatibility), Part 4 (Transitional migration).

The synthetic test-generated-metadata.pptx was generated using python-pptx
1.0.2 with original blank slides, a synthetic image, text box, table, column
chart, notes, hidden slide and fade transition. Python ElementTree
independently validated the slide ID list, canvas dimensions, hidden flag,
picture/table/chart/hyperlink/notes/transition elements; python-pptx reopened
it with two slides and four shapes on slide one. ZIP CRC verified by unzip -t.
These tools are test-only, not runtime dependencies. Further in-memory
synthetic tests cover custom shows, sections, timing/comment descriptors,
macro/signature presence and malformed variants rather than claiming
schema-conformant executable or signed content.
