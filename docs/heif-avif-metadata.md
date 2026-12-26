# HEIC, HEIF and AVIF metadata

HEIC (HEVC-coded HEIF), HEIF and AVIF (AV1-coded HEIF) use ISO Base Media File
Format boxes. FormatParser shares a bounded reader across the three formats.
Identification uses the first file-type box's major and compatible brands;
a specific AVIF/HEVC brand takes precedence over generic HEIF compatibility.

| Structure | Extracted metadata |
| --- | --- |
| ISO BMFF | Ordered nested box inventory, absolute offsets, declared/effective sizes, extended sizes and UUIDs |
| File type | Major brand, minor version and compatible brands |
| Item information | Primary item ID, versioned item IDs, item types, names, flags, protection index, MIME and URI information |
| Locations | Item construction method, data-reference index, base offset, extent indices, offsets and lengths, data-reference types and names |
| Relationships | Typed item references (including derived images, thumbnails, auxiliary images and metadata), entity groups |
| Properties | Ordered one-based property indexes and essential associations, including 16/32-bit item IDs and 7/15-bit property indexes |
| Image | ispe dimensions, pixi channel depths, color (nclx/nclc and ICC), rotation, mirror axis, clean aperture, aspect ratio, relative location, auxiliary image type |
| Codec and HDR | AV1 configuration header, HEVC configuration header and raw configuration bytes, layer sizes/selection, content light levels, mastering display color volume |
| Item payloads | Bounded Exif (TIFF offset and shared decoder), XMP, grid dimensions, raw MIME/URI and selected derived-image metadata |
| Sequences | Movie/track/media headers, integer dimensions, raw matrix, time scale/duration, language, sample count, bounded timing runs and visual sample descriptions |

Top-level dimensions are the primary item's associated `ispe` dimensions,
not the first tile or thumbnail. If absent, the parser uses a valid primary
grid's output dimensions, or a visual track's integer display dimensions.
It does not apply the primary crop or rotation to these measurements;
transformation properties remain separately available. Missing dimensions are
`nil`.

```elixir
image = FormatParser.parse(File.read!("priv/test.heic"))
{image.width_px, image.height_px}
# {5712, 4284}
image.intrinsics.primary_item_id
# 46
length(image.intrinsics.items)
# 123
```

All item properties and associations are retained in order; an unknown
property's raw bytes are retained within a budget. Separate item metadata
is associated using item identifiers, not assumed to describe the primary
image. Exif/XMP bytes may contain sensitive information.

The reader supports item payloads with file-relative extents (construction
method 0) and `idat`-relative extents (method 1), including multiple extents.
It does not resolve item-relative method 2, zero-length implicit extents,
protected items or external data references. Raw MIME content is not
decompressed or interpreted as XML. Unknown/private extensions remain raw or
as box inventory. Only the first top-level meta and movie box are interpreted;
nested and other boxes remain in the inventory.

Safety limits include 10,000 boxes, 10 levels of box recursion, 4,096
item/location/association entries per table, 32,768 extents, 65,536 property
associations/references, eight association boxes, 128 entity groups and 256 data references, 64 KiB ordinary properties
(4 MiB color profiles), 8 MiB aggregate property and item metadata budgets
(each), and 2 MiB per metadata item. Track inspection is limited to 32 tracks,
eight descriptions per track, 64 KiB per description's property metadata, and
4,096 timing entries. Counts and lengths are checked against enclosing boxes
and data sources. Malformed structures yield warnings or absent fields;
recognition is not a full conformance test or decoder.

The existing HEIC fixture was independently checked with macOS sips (5712 ×
4284). The original solid-color `test-generated.avif` fixture was generated
with FFmpeg's AV1 encoder and independently checked with ffprobe (96 × 64);
the original two-frame `test-sequence.avif` fixture was generated and verified
with ffprobe as two frames over one second. Neither utility is a runtime dependency.

## References

- [AOMedia AV1 Image File Format, v1.2.0](https://aomediacodec.github.io/av1-avif/v1.2.0.html)
- [ISO/IEC 23008-12 HEIF reference implementation (Nokia)](https://github.com/nokiatech/heif)
- [libheif reference implementation](https://github.com/strukturag/libheif)
- [libavif reader implementation](https://github.com/AOMediaCodec/libavif/blob/main/src/read.c)
