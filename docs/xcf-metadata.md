# GIMP XCF metadata

The dependency-free XCF reader recognizes GIMP documents, including the
original `file` header and versioned headers through v026. It reports canvas
dimensions, color model, sample precision (including historical precision
codes), pointer size, compression, resolution and document metadata.

## Intrinsics

- `properties`: ordered property records with their numeric ID, known name,
  declared/actual size, absolute value offset, status and value. Unknown
  or unsupported payloads remain opaque. `values` gives the last decoded
  value by property name. Repeated properties, including item sets and
  individual filter arguments, remain available in the ordered list.
- `directories`: absolute layer/channel/path offsets in file order.
- `layers`, `channels`: their names, dimensions, color type, properties,
  hierarchy and first-level tile directory, mask and effects where present.
  Layer group paths preserve the nested order; layer positions can be negative.
  Hierarchy metadata reports dimensions, bytes per pixel, level offsets,
  expected tile count, bounded tile pointers and out-of-range pointer count.
- `paths`, `legacy_paths`: modern path objects and legacy path/vector
  properties, including names, editing flags, tattoos, strokes, coordinate
  axes and control points. If older files contain both legacy encodings,
  the vector property is preferred for the summary.
- `parasites`: arbitrary named image payloads, flags and lengths; drawable
  parasites are in their property lists. `metadata` exposes the image comment,
  raw XMP, ICC and Exif plus shared decoded ICC/Exif structures.
- Layer/effect properties include selection, visibility, color tags, opacity,
  blend modes, composite modes/spaces, locks, offsets, masks, group flags,
  text flags, linked items, item sets, filter region/arguments, vector fill
  and stroke parameters, linked-file reference and transformation matrix.
- Image properties include RGB palettes, horizontal/vertical guides,
  units, resolution, color tags, sample points and parasites.

The GEGL operation name and version are extracted, but operations are never
executed. Color encodings and embedded color bytes/ICC are preserved.
Gradients/configuration payloads and serialized text, grid and plugin
parasites are not interpreted as executable or structured configuration.
Linked paths are never opened; their strings are stored as metadata.

## Compatibility and bounds

XCF 0–10 uses 32-bit pointers; 11+ uses 64-bit. Precision is present from
version 4. Modern path directories appear from version 18, layer effects
from 20, effect version strings from 22, link layers from 25 and channel
effects from 26. An unfamiliar future version carries a warning. The reader
corrects known colormap and linked-layer length inconsistencies, preserves
other unrecognized/malformed property payloads, and returns partial results
for truncated structures.

Resource limits: 16 MiB aggregate inspected property/path payload bytes,
2 MiB per property or modern path, 8192 property records, 512 unique
objects, 4096 object references and nesting depth four. Strings are capped
at 64 KiB; each variable list is capped at 4096 records. Top-level and effect
directories have at most 512 pointers, hierarchy levels at most 64; first-level
tile offsets are capped at 4096 per hierarchy and 100,000 per file. Repeated,
invalid or excessive pointers and truncated structures are reported.
Oversized properties retain only their directory metadata.

No raster, tile decompression, image compositing, font rendering, layer
effect execution or external file access takes place. This is metadata
extraction, not validation of all GIMP rendering semantics.

References: [GIMP XCF layout](https://developer.gimp.org/core/standards/xcf/),
[GIMP parasite registry](https://developer.gimp.org/core/specifications/parasites/)
and the [upstream writer](https://github.com/GNOME/gimp/blob/master/app/xcf/xcf-save.c).
