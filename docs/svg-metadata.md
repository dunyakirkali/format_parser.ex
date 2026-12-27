# SVG and SVGZ metadata

FormatParser recognizes a standalone SVG root (including namespace prefixes,
XML declarations, comments, DTD declarations and BOMs). A gzip file is
classified as SVG only when bounded decompression reveals an SVG root;
ordinary gzip files remain archives. UTF-8, UTF-16 and declared ISO-8859-1
are supported.

## Intrinsic sizing

The root width and height are represented as original strings, numeric
values, units and exact CSS-pixel values in `intrinsics.geometry`.
Absolute lengths convert at 96 CSS px/in (px, in, cm, mm, Q, pt, pc);
unitless user units are treated as CSS pixels. Top-level integer dimensions
are rounded. Simple inline width/height declarations are considered,
including priority. Relative lengths (percentages, em, viewport units),
auto and omitted sizes have no fixed pixel dimension. The viewBox is
reported independently (minimum x/y, width/height), and the intrinsic
aspect ratio is derived from absolute dimensions or the viewBox when
available. No host viewport or CSS cascade is guessed.

## Document and vector metadata

- Root attributes, declared SVG version, namespace bindings, XML encoding
  and gzip flag.
- Ordered `elements` with qualified and local names, namespace, parent
  index, depth, all attributes (including geometry, IDs, transforms,
  style, accessibility, custom data), direct text, ordered text/CDATA segments and UTF-8 byte spans.
  Offsets refer to normalized, decompressed XML, not the original
  compressed or UTF-16 bytes. Counts summarize SVG elements by name.
- Root-level title and description, comments, processing instructions,
  prolog, complete metadata element XML, and bounded Dublin Core and
  Creative Commons field summaries (including nested text values).
  Foreign/RDF metadata remains visible in the element inventory.
- References from href (including namespace-resolved XLink) and simple
  CSS `url(...)` in attributes and style text. Fragment, embedded data,
  empty and other references are distinguished. Long URLs are described
  by byte count; original bounded attributes/text remain available.
- Flags for script/foreignObject elements and event-like attributes.
  These are informational, **not an SVG sanitizer or security audit**.

## Safety and limits

This is a non-rendering lexical XML reader. It does not expand custom
entities, load external or internal DTDs, execute scripts, resolve XInclude,
open linked files, fetch network resources, evaluate CSS, expand use
references or interpret SVG paths as geometry. DTD declarations are recorded
and warned about; only predefined XML entities and valid numeric character
references are decoded once. Unknown entities remain literal. CDATA
is retained without entity decoding. Malformed or truncated document
bodies return partial metadata with warnings once an SVG root is recognized.

Input inspection is limited to 16 MiB (SVGZ compressed input 8 MiB and
inflated output 16 MiB). XML names are limited to 256 bytes, attributes to
256 per element and 100,000 per document; attribute values to 1 MiB,
elements to 10,000, depth to 128 and events to 50,000. Text capture is
limited to 4 MiB; comments/prolog and processing instructions have bounded
counts and lengths. Metadata blocks are capped at 2 MiB each and 4 MiB
total, with bounded field summaries. Up to 4096 reference records are
returned; simple CSS URL scans inspect at most 64 KiB per value.
No arbitrary atoms are created from XML input. Other XML encodings,
full XML conformance, CSS layout, complex CSS URL syntax and rendered
bounds are outside scope.

References: [SVG 2 intrinsic sizing](https://www.w3.org/TR/SVG2/coords.html#IntrinsicSizing),
[SVG 2 document structure](https://www.w3.org/TR/SVG2/struct.html),
[XML 1.0](https://www.w3.org/TR/xml/) and
[CSS absolute lengths](https://www.w3.org/TR/css-values-4/#absolute-lengths).
