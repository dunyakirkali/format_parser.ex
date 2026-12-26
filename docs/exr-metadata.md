# OpenEXR metadata

`FormatParser.parse/1` recognizes OpenEXR's magic bytes and reads version 2
headers without an OpenEXR installation or runtime dependency.

## Result

Top-level dimensions describe the first part's display window (inclusive
coordinates), falling back to its valid data window if necessary. The pixel
data window may be smaller or larger than the display window, or start at a
negative coordinate. Both are exposed per part.

`intrinsics` contains the version field, tile/long-name/deep/multipart flags,
ordered `parts`, observed part count, header completeness and end offset,
and warnings. Each part has an ordered `attributes` list (name, wire type,
payload offset, byte count, status and value), a `fields` map of successfully
decoded values keyed by their original names, the two windows, channels,
compression, name, storage type, tile description, declared chunk count,
and missing required common attributes. Repeated names remain in the
ordered inventory; the last decoded value is used in the map.

## Attribute coverage

| Wire types | Extracted values |
| --- | --- |
| int, float, double, string | Signed integer, IEEE floating point, original string bytes |
| box2i, box2f | Minimum/maximum coordinates; inclusive dimensions for integer boxes |
| v2i, v3i, v2f, v3f, v2d, v3d | Ordered vector components |
| m33f, m44f, m33d, m44d | Ordered matrix components (file order) |
| floatvector, stringvector | Ordered values, including view names |
| chlist | Channel names, pixel type, perceptual-linearity flag, sampling, reserved bytes |
| chromaticities | Red/green/blue/white chromaticity coordinates |
| compression, lineOrder, envmap, deepImageState | Named values; unknown numeric codes preserved |
| tiledesc | Tile dimensions, level mode and rounding |
| rational | Numerator, denominator, approximate ratio if denominator is nonzero |
| keycode | Seven film/key-code fields |
| timecode | Raw words plus BCD time, TV60 flags and binary groups |
| preview | Dimensions and RGBA byte count, not pixels |
| bytes | Type hint and payload bytes |
| idmanifest | Declared decompressed size and compressed byte payload; not inflated |
| Custom attribute types | Opaque bytes retained with the original name and type |

Standard optional attributes (color space, camera/lens/position, capture
time, exposure, software/owner, comments, frame rate, multi-view, etc.)
are decoded according to their wire types. No fixed name whitelist discards
application-defined metadata. Nonfinite floats retain their original bit
pattern as `{:non_finite, bits}`. Strings are binary, not guaranteed UTF-8.

For complete headers, the reader uses declared chunk counts or derives them
from the data window, scanline compression, and tiled mip/rip levels. It
exposes each chunk-offset table's location, count, offsets, and number of
offsets outside the pixel-data region. This is not chunk conformance
validation; no image/deep-sample data is read or decompressed.

## Limits and malformed input

Header parsing stops before 16 MiB, 4096 attributes in total or 128 parts.
Name lengths honor the version flag (31 or 255 bytes). Attributes over
2 MiB remain in the inventory with their size and offset, not their value.
Lists are capped at 4096 channels and 16,384 strings/floats. Up to 100,000
chunk offsets are read across all parts. Invalid typed payloads are kept
opaque within the size cap; truncated headers return available metadata and
a warning. The reader does not evaluate arbitrary custom data, inflate ID
manifests, decode previews/pixels or validate every OpenEXR constraint.

References: [OpenEXR file layout](https://openexr.com/en/latest/OpenEXRFileLayout.html),
[standard attributes](https://openexr.com/en/latest/StandardAttributes.html),
and [OpenEXR's upstream implementation](https://github.com/AcademySoftwareFoundation/openexr/tree/main/src/lib/OpenEXR).
