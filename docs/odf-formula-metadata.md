# ODF formula metadata

`FormatParser.parse(binary)` returns a document with format `:odf`,
with `intrinsics.subtype == :formula` for exactly recognized OpenDocument
formula (.odf) and formula-template (.otf) package MIME types. Other
OpenDocument subtypes previously represented by `:odf` remain detection only.
ODF 1.3 §2.2.9 specifies a root MathML math element in the root content.xml.
This is also the LibreOffice Math serialization shape (typically with
a semantics element and a StarMath 5.0 annotation).

## Extracted metadata

- Shared ODF manifest, root metadata (Dublin Core, typed custom properties,
  generator/statistics), styles and selected settings, MIME/version,
  embedded-resource inventory, encryption/signature/macros indicators
  as documented in [ODT metadata](odt-metadata.md). Embedded subdocuments
  are never opened or allowed to override the root metadata.
  Allowlisted LibreOffice Math numeric/boolean settings include base font
  height, margins, baseline/alignment, spacing, relative heights, bracket
  scaling, font bold/italic flags and text/RTL mode. No printer setup,
  font strings, arbitrary configuration or binary values.
- Formula presence/count (one standalone MathML root), explicit display
  mode (block/inline or legacy mode=display/inline, otherwise nil).
  Presentation/content/mixed markup type is inferred from recognized
  element counts, not a schema or semantics verdict.
- Element, token and operator counts; known MathML presentation, content,
  structure, operator and constant name histogram, unknown element bucket,
  maximum observed depth. Operator count includes presentation mo and
  recognized content operator elements; actual operator glyphs, identifiers,
  literal values and expression order are not returned.
- Annotation count including annotation-xml and recognized encoding
  histogram (unknown or unspecified encodings grouped). Annotation subtrees
  are excluded from expression counts. Foreign namespaces and their
  descendants are excluded. Link/definitionURL attribute presence count
  only; no target values or dereferencing.
- Ordered mtable, matrix and piecewise descriptors: explicit rows
  (piece/otherwise for piecewise), labeled rows, non-label direct cells/
  expressions, maximum declared columns per row, spanning-cell count,
  otherwise count, including nested tables. Column spans contribute to
  maximum declared columns, but rowspans are not expanded or laid out.
  These are encoded structural measures, not rendered matrix dimensions.

## Safety and limits

Uses the shared bounded ODF/ZIP/XML reader, see
[ODT metadata](odt-metadata.md): at most 8,192 ZIP entries and an 8 MiB
directory; selected compressed/expanded parts up to 8 MiB, 32 MiB sum
and 2,048 read attempts; XML depth 64 and 250,000 events per part.
No runtime dependencies; no extraction to disk.

Up to 512 ordered table descriptors; explicit row/column spans are clipped
to 1,000,000 or replaced with one if invalid, without expansion, and
reported by warning. Invalid content root, malformed XML and incomplete
package metadata report warnings. Complete means recognized MathML root
and no recorded parsing warnings, not schema conformance. Missing/invalid
archive directory may retain detection-only format with complete false.
No schema validation, DTD/entity expansion, raw expression/annotation text,
TeX or StarMath conversion, computation, rendering, macro execution,
decryption, remote retrieval, arbitrary extension interpretation,
embedded-file extraction or signature verification. Standalone non-package
MathML detection is outside this scope.

## References and evidence

- [OASIS ODF 1.3 Part 2: Packages](https://docs.oasis-open.org/office/OpenDocument/v1.3/OpenDocument-v1.3-part2-packages.html).
- [OASIS ODF 1.3 Part 3: Schema, §2.2.9 and §14.6](https://docs.oasis-open.org/office/OpenDocument/v1.3/os/part3-schema/OpenDocument-v1.3-os-part3-schema.html).
- [OASIS ODF 1.2](https://docs.oasis-open.org/office/v1.2/os/OpenDocument-v1.2-os.html).
- [W3C MathML 2.0](https://www.w3.org/TR/MathML2/).
- [W3C MathML 3.0, second edition](https://www.w3.org/TR/MathML3/).

There was no preexisting standalone .odf fixture. The original synthetic
test-generated-metadata.odf package was assembled with Python's zipfile,
with native MathML root, a simple fraction/root and 2-by-2 table,
StarMath annotation, root title/creator/custom property, view setting and
manifest. Python ElementTree independently checked the MathML root and
display, table row/cell counts, annotation, root title and namespace.
ZIP member CRCs, first stored MIME and local header layout were checked.
Also checked the official [LibreOffice core font-styles.odf test specimen](https://github.com/LibreOffice/core/blob/master/starmath/qa/cppunit/data/font-styles.odf)
without adding it to this repository. Independent XML element count
(53), 13 operator elements, display block and native MathML root matched
FormatParser.parse/1; ODF 1.3, StarMath encoding and no parse warnings.
No LibreOffice executable was available locally; these are structural
checks, not a LibreOffice round trip or full schema validation.
