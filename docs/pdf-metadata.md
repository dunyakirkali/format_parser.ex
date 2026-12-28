# PDF metadata

`FormatParser.parse(binary)` returns a document with format `:pdf`.
The original `:page_count` intrinsic remains an integer, now supported on
ordinary PDFs as well as linearized files.

## Coverage

- Header and effective catalog PDF version, linearization dictionary and
  document IDs.
- Classic xref tables, xref streams, hybrid xrefs and incremental `Prev`
  chains, including generation checks, compressed objects and free entries.
  Newer entries take precedence. No guessed offsets or recovery scans.
- Page tree declared and observed counts, count source, inherited page boxes
  and rotation, page-specific user units, displayed crop dimensions in points,
  annotation type counts, metadata/transition presence.
- Info title, author, subject, keywords, creator, producer, dates, trapped flag
  and custom string attributes. PDFDocEncoding and UTF-16/UTF-8 BOM strings;
  dates retain original values, precision and supplied timezone, and provide
  UTC only when full valid date/time and timezone are known.
- Document XMP packet and common Dublin Core, XMP, PDF, PDF/A, PDF/UA and
  XMP Media Management properties. XML is inert; external entities, DTDs and
  external resources are never resolved. Identifiers are claims, not conformance
  validation.
- Catalog language, layout, mode, marking, viewer preferences, outline count,
  structural/name/page-label and action presence. AcroForm field types, names,
  flags, child counts, widget indicators and value presence; signature filter,
  subfilter, byte range and date descriptors (no trust/signature validation).
- Embedded/associated files: name, MIME type, relationship, declared size,
  stream length and dates from file specification, catalog and page references.
  Neither attachment payloads nor field values are returned.
- Encryption dictionary descriptors, crypt filter method, permissions and
  revision/key length. Encrypted strings and compressed/encrypted object streams
  are not read as metadata; no password handling/decryption.

`complete` indicates successful xref and page tree traversal without recorded
resolver warnings, not completeness of all possible PDF features. Inspect
individual `complete` flags, warnings, `page_tree`, `page_count_source` and
`cross_reference` to distinguish partial metadata. Counts fall back to the
declared page tree or linearization header, then zero when unknown.

## Bounds and limitations

Input bytes are supplied by the caller. The reader limits xref discovery to the
last 128 KiB, up to 32 xref revisions and 100,000 total entries, each lexical
object to a 1 MiB window, 16,384 tokens, nesting depth 32 and 16 KiB strings,
and resolves at most 8,192 objects with a 64 MiB lexical byte budget. Individual
structural streams are limited to 8 MiB input/output, four filters, with a
32 MiB shared object/metadata-stream budget; XMP XML is limited to 256 KiB,
10,000 events and 32 nested elements. Page traversal is limited to 4,096
pages/8,192 nodes, 128 annotations per page, 512 forms and attachment
descriptors, and bounded name-tree depth. Oversized or invalid metadata can be
omitted; extraction is best effort rather than a PDF validator.

Flate, ASCIIHex, ASCII85 and RunLength structural streams are supported with
8-bit TIFF and PNG predictors. Unsupported filters (including LZW and
image-specific encodings), indirect filter parameters and unconventional
stream boundaries may limit extraction. No rendering, OCR, fonts, content
streams, page text, JavaScript, actions, attachments or external resources
are executed or decoded. Signature certificates and cryptographic validity,
full outline trees, page labels, XFA XML, logical structure and arbitrary RDF
are not interpreted. Encrypted documents with compressed structural objects
may have limited or unavailable counts.

## References and fixtures

- [ISO 32000-1 (Adobe PDF 1.7 reference)](https://opensource.adobe.com/dc-acrobat-sdk-docs/pdfstandards/PDF32000_2008.pdf), especially 7.3–7.5, 7.7, 7.9, 12.7–12.8 and 14.3.
- [ISO 32000-2 (PDF Association)](https://pdfa.org/resource/iso-32000-2/).

The original linearized fixture is retained. The generated fixtures contain
two blank pages, synthetic Info/XMP, a field and a tiny synthetic attachment.
The classic fixture was generated directly; the object-stream and AES-256
variants were generated using qpdf 12.4.2 (test password `test`). All three
pass qpdf's syntax/stream checks; Apple's PDFKit independently confirmed
the classic fixture's page count, title, page boxes and rotation. The
parser does not require either tool at runtime.
