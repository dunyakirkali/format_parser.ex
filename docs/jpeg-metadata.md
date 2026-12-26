# JPEG metadata coverage

The existing `FormatParser.parse(binary)` API returns an Image struct with the
primary frame dimensions and an additive `intrinsics` map. No new runtime
dependencies are needed. Repeated segments are represented by ordered lists;
tables are lists grouped by their containing segment. Metadata after entropy
scans is included. JPEG pixel data is not decompressed.

References: [ITU-T T.81](https://www.w3.org/Graphics/JPEG/itu-t81.pdf),
[JFIF T.871](https://www.itu.int/rec/T-REC-T.871/en),
[APPn registry T.86](https://www.itu.int/epublications/publication/itu-t-t-86-v2-2024-02-information-technology-digital-compression-and-coding-of-continuous-tone-still-images-appn-markers),
[CIPA Exif](https://cipa.jp/e/std/std-sec.html),
[ICC embedding](https://www.color.org/profile_embedding/),
[Adobe Photoshop resources](https://www.adobe.com/devnet-apps/photoshop/fileformatashtml/),
and [IPTC IIM](https://iptc.org/standards/IIM/).

| Standard marker / application identifier | Extracted metadata |
| --- | --- |
| SOI, EOI | Segment inventory; trailing-byte count; missing EOI warning |
| SOF0–SOF15 (allocated frame markers) | Encoding process, precision, dimensions, component IDs, sampling factors, quantization-table selectors |
| SOS | Scan component IDs, DC/AC selectors, spectral range, successive approximation |
| DQT | Quantization-table ID, precision and coefficients in file order |
| DHT | Huffman-table class/ID, per-code-length counts, symbol values |
| DAC | Arithmetic-coding conditioning entries |
| DRI | Restart interval |
| RST0–RST7 | Per-marker counts within scans |
| DNL | Number of lines; used when frame height is zero |
| DHP, EXP | Hierarchical frame parameters and expansion factors |
| COM | Comment payloads, with original bytes (no guessed encoding) |
| APP0 JFIF | Version, density unit, X/Y density, raw RGB thumbnail |
| APP0 JFXX | JPEG, indexed-color or RGB thumbnail payload, palette/dimensions when present |
| APP1 Exif | Original TIFF payload and decoded classic TIFF directories |
| APP1 XMP | Original XML packet; no XML interpretation or external entity resolution |
| APP1 extended XMP | GUID, length, offset and payload; reassembles complete non-overlapping chunks |
| APP2 ICC_PROFILE | Sequence/count, original chunks, reconstructed complete ICC profile, header and tag directory |
| APP2 MPF | Original MPF TIFF payload and typed IFD entries; no traversal of secondary images |
| APP8 SPIFF header | Version, profile, component count, dimensions, color space, sample depth, compression and resolution |
| APP11 JP | JUMBF instance/sequence and opaque packet bytes; no C2PA verification |
| APP13 Photoshop 3.0 | Reassembled 8BIM resource blocks (ID, name, data); IPTC IIM datasets, including extended lengths and repeated keywords |
| APP14 Adobe | Version, flags and color-transform code |
| Other APPn, reserved/unknown markers | Numeric marker, original payload within resource budget |

## Shared metadata decoders

`FormatParser.Metadata.Exif.parse/1` accepts a classic TIFF header in either
byte order (or an Exif-prefixed binary), as well as BigTIFF (see the [TIFF guide](tiff-metadata.md)). It walks IFD0/IFD1, Exif, GPS,
interoperability and SubIFD directories. It extracts typed values for all
classic TIFF field types 1–13, including exact numerator/denominator pairs
for rationals, signed integers, floats and opaque binary values. Common tags
have readable names; all tags keep numeric IDs and type/count, and successfully decoded entries retain their original bytes. Unknown types
and invalid offsets retain the four- or eight-byte value/offset field and a warning.
MakerNotes are opaque; vendor-specific semantics are not guessed. A JPEG
thumbnail referenced by IFD1 is extracted when its offset and length fit.

`FormatParser.Metadata.ICC.parse/1` returns the profile header, date, class,
color and connection spaces, flags, rendering intent, illuminant, profile ID,
and tag directory with offsets/lengths and bounds status. Tag content is
available in the original profile; color-transform processing is out of scope.

`FormatParser.Metadata.IPTC.resources/1` decodes Photoshop 8BIM envelopes.
Resource 0x0404 invokes the IIM dataset reader; raw values preserve their
original encoding and order, including repeated datasets.

PNG now also exposes decoded Exif and ICC metadata while retaining the existing
raw fields.

## Limits

The scanner stops at the first EOI (additional pictures/trailers are counted,
not interpreted). It is designed for classic JPEG; JPEG-LS/JPEG XT/JUMBF
inner codestreams and proprietary camera metadata are not full decoders.
The common TIFF/ICC/IPTC data structures are extracted, but complete semantic
interpretation of every legacy/private metadata standard is not claimed.
Unknown application data is retained, subject to the budget. The scanner stops
at 10,000 marker segments; metadata beyond the 16 MiB budget is skipped with warnings. Exif limits IFDs,
entries and referenced value bytes. No image decompression, XML processing,
digital signature verification or full JPEG conformance check is performed.
