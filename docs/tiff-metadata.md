# TIFF metadata coverage

`FormatParser.parse(binary)` recognizes classic TIFF (version 42) and BigTIFF
(version 43), in both byte orders. The result uses the existing Image struct
and exposes the first directory's dimensions; the `intrinsics` map records
the container (:classic or :bigtiff), byte order, directories, page offsets,
observed page count, optional referenced JPEG thumbnail and warnings.

TIFF is extensible. Numeric tag IDs, field types, element counts and raw bytes
are retained even when a private tag's meaning is unknown. This is metadata
extraction, not a TIFF renderer or a conformance checker.

| Area | Extracted metadata |
| --- | --- |
| Header and IFD chains | Byte order, TIFF/BigTIFF container, offsets, linked pages, nested Exif, GPS, interoperability, SubIFD and global-parameters directories |
| TIFF field types | BYTE, ASCII, SHORT, LONG, RATIONAL, SBYTE, UNDEFINED, SSHORT, SLONG, SRATIONAL, FLOAT, DOUBLE, IFD; BigTIFF LONG8, SLONG8, IFD8 |
| Image and sample structure | Width, height, samples, sample format, bit depth, photometric interpretation, color map, extra samples, orientation, predictor, planar configuration, compression |
| Storage | Strip/tile dimensions, offsets and lengths, rows per strip, JPEG-related tags/tables, fill order, free offsets/counts; no strip/tile payload decoding |
| Document, fax and printing | Page names/numbers, X/Y position and resolution, description, artist, copyright, software, device model, fax options and color/ink tags |
| Exif and GPS | Named standard/common camera, lens, timestamps, rational exposure and location fields; unknown/vendor tags retained |
| XMP | Original packet bytes; no XML interpretation or external entities |
| ICC | Original field bytes and decoded profile header/tag directory |
| IPTC | IIM datasets in byte streams or TIFF LONGs, including little-endian word order and zero padding |
| Photoshop | Image resource block IDs, names, original data and IPTC datasets |
| GeoTIFF | Model scale/tiepoint/transformation values, GeoKey directory revision and key IDs, inline values and typed parameter references (SHORT, DOUBLE, ASCII); no projection evaluation |
| Camera RAW / DNG | Existing CR2/NEF fixtures retain their format, dimensions and legacy preview/model/date fields; shared typed TIFF metadata, selected DNG tag names, other tags retained numerically |
| Private / unknown extension | Numeric ID, type/count, raw bytes and typed value for supported types; unknown types retain raw value/offset |

Each entry retains its original position in the directory's ordered entry list,
so repeated tags are not collapsed. ASCII values remove at most one final NUL;
`raw_data` preserves the exact bytes. Rationals are exact numerator/denominator
pairs. Large BYTE arrays are returned as binaries instead of lists. Invalid
offsets and unsupported types retain the inline value/offset word and a warning.
Directories' `profiles` lists associate embedded metadata with its owning IFD.
Page offsets follow only the primary next-IFD chain, not nested SubIFDs.

## Limits

The shared reader bounds directories (128), total entries (4,096), individual
numeric arrays (65,536 values) and referenced metadata bytes (8 MiB or twice
the input size, whichever is smaller). Cycles and invalid offsets generate
warnings; a malformed header returns an unknown format. Page counts reflect
successfully traversed primary directories, not a guarantee of total pages.
GeoKey decoding limits keys and referenced values. The binary API still requires
the entire input in memory; BigTIFF offsets are supported, not streaming I/O.

CR2 detection uses the Canon CR2 header. NEF detection is a heuristic requiring
Nikon Make plus RAW image tags; ordinary TIFFs with a Nikon or Canon Make
remain TIFF. Complete RAW-specific metadata, MakerNote semantics, DNG
calibration, EPSG definitions, ICC tag payload interpretation, image decoding
and private format semantics are outside this parser's scope. Known numeric
tags are named, not all private tag values semantically interpreted.

References: [TIFF 6.0 and technical notes](https://libtiff.gitlab.io/libtiff/specification/),
[BigTIFF design](https://libtiff.gitlab.io/libtiff/specification/bigtiff.html),
[OGC GeoTIFF 1.1](https://docs.ogc.org/is/19-008r4/19-008r4.html),
[Adobe Photoshop resources](https://www.adobe.com/devnet-apps/photoshop/fileformatashtml/),
and [IPTC IIM](https://iptc.org/standards/IIM/).
