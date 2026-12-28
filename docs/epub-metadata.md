# EPUB metadata

FormatParser.parse(binary) returns a document with format :epub. EPUB 2 and
3 are recognized from the exact case-sensitive mimetype member with the
value application/epub+zip, not arbitrary archive bytes. Nonconformant
mimetype placement/compression is reported. Incomplete archives can retain
legacy detection with complete: false. Read all bounded rootfile declarations
from META-INF/container.xml, including multiple renditions, and access
only safe locally present OPF package paths.

## Extracted metadata

- OCF version, exact rootfile paths, declared media types and selected
  rendition attributes, manifest/ZIP entry counts and declared sizes.
- OPF version, package identifier reference, language/direction, vocabulary
  prefixes, Dublin Core title/creator/contributor/publisher/description,
  subject, type, format, identifier, language, source, relation, rights,
  coverage and dates. EPUB 2 role, file-as, identifier scheme and date
  event attributes; EPUB 3 property/refines/scheme records and DC-linked
  refinements, creator/contributor roles. Preserve repeated entries,
  language/direction, raw custom metadata and typed full ISO dates/timestamps
  where parseable. Primary identifier resolved by ID.
- Manifest resource descriptors: ID, href, content type, properties (nav,
  cover-image, scripted, remote-resources and media hints), fallback and
  media-overlay IDs, exact local target presence and declared compressed/
  expanded size. External targets are inert descriptors, not fetched.
  Resource type/property counts and missing/external counts.
- Ordered spine ID references, linear/nonlinear status, properties, page
  progression, toc ID and resolved resource descriptors. EPUB2 guide,
  collection/binding descriptors, metadata links, EPUB2 cover meta
  reference and EPUB3 cover-image properties. Rendition/media-overlay
  metadata properties remain lexical records.
- EPUB3 XHTML navigation groups (TOC, page-list, landmarks or other
  declared semantic types), item/link counts, nesting depth and target
  descriptors; EPUB2 NCX head metadata, navPoint/pageTarget/navTarget
  descriptors and counts, declared page/depth info and ordered
  playOrder/target/fragment information. Navigation labels and book text
  are not returned; no page content is opened.
- Encryption.xml resource reference and algorithm descriptors, signature
  count and signature/rights/LCP license presence; ZIP encrypted entry count.
  DRM indication is not proof of DRM or signature validity (font obfuscation
  also uses encryption.xml). Encrypted selected part references are skipped.
  Rights/license text, certificates, signature values, keys and encrypted
  payloads are not interpreted.

## Safety and limits

Uses the shared bounded ZIP32/XML reader described in
[DOCX metadata](docx-metadata.md): 8,192 directory entries, 8 MiB directory,
8 MiB selected compressed and expanded part limit, 32 MiB aggregate selected
part bytes/2,048 read attempts, XML depth 64 and 250,000 events per part.
No filesystem extraction, external access, script execution or decryption.

EPUB paths are resolved relative to their source document, normalized
without crossing the archive root and looked up case-sensitively. Safe
percent-encoded characters (e.g. space) are decoded per segment, while
encoded traversal/separators, absolute internal paths, queries, invalid
UTF-8, backslashes and drive paths are rejected. The shared ZIP directory
rejects case-folded duplicate entries even though EPUB itself uses
case-sensitive names. External IRI targets are not opened; inline data and
JavaScript href payloads are redacted. Fragment targets are descriptors
only, not validated within content documents.

XML uses built-in and numeric entities only. The known simple HTML5 and
standard EPUB2 NCX doctype declarations in UTF-8 navigation prologues
are inertly removed without fetching any DTD, and other DTD declarations,
internal subsets and arbitrary entities are not expanded. BOM-declared UTF16
supported for ordinary XML without doctype preprocessing. No browser
rendering, actual pagination, book text, chapter labels, media decoding,
script or CSS interpretation, nested archives, remote resources, XInclude,
arbitrary vocabulary expansion, EPUB CFI resolution or ZIP64 support.

Bounded collections: up to 32 rootfiles, 4,096 manifest and spine entries,
1,024 each DC and meta descriptors and metadata links, 16 KiB per value,
512 guide/collection/binding descriptors, 64 navigation groups and 4,096
links per group/NCX entries, 2,048 encryption descriptors. Larger metadata
may be omitted; manifest/spine/rootfile/nav limits and invalid or missing
selected resources produce warnings. Complete means bounded parsing of
recognized container/package and selected parts without recorded warnings,
not exhaustive validation of EPUB conformance, content or resources.

## References and evidence

- [W3C EPUB 3.3](https://www.w3.org/TR/epub-33/) (OCF, package, manifest,
  spine, navigation, metadata, rendition and resource requirements).
- [IDPF OPF 2.0.1](https://idpf.org/epub/20/spec/OPF_2.0_latest.htm)
  (OPF metadata, NCX and reading order).

Original synthetic test-generated-epub2.epub and test-generated-epub3.epub
were generated with Python ZIP, XML and a tiny synthetic cover image.
Both passed official EPUBCheck 5.3.0 against EPUB 2.0.1 and EPUB 3.3 rules
with zero fatals/errors/warnings/infos. EbookLib 0.20, Python ElementTree and
unzip -t independently confirmed metadata, manifest/spine, navigation and
CRC. These are test-only tools, not runtime dependencies. The repository's
pre-existing test.epub is deliberately incomplete (missing referenced OPF)
and remains recognized with partial metadata.
