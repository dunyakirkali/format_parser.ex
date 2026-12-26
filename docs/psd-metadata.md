# Photoshop metadata (PSD / PSB)

The reader recognizes valid `8BPS` version 1 (PSD) and version 2 (PSB) headers,
returning `:psd` or `:psb`, respectively. Existing PSD dimensions and `nature: :image`
are preserved. It reads the structural metadata of a document, not its pixel
values or rendered appearance. Adobe's [Photoshop file format specification](https://www.adobe.com/devnet-apps/photoshop/fileformatashtml/)
is the reference for the file envelope and metadata records.

| Area | Coverage |
| --- | --- |
| File header | Version, dimensions, channel count, bit depth, color mode (numeric code and known name), reserved bytes, file size. |
| Color mode | Section offset and length; indexed RGB palette (256 entries); raw bounded data for other modes, including undocumented duotone specifications. |
| Image resources | Ordered `8BIM` inventory, numeric ID, Pascal name (original bytes), original payload offset/length and bounded raw payload. Repeated and unknown IDs retained. |
| Common resources | Resolution and unit codes, alpha names (Pascal and UTF-16BE), caption, background color, grid and guides, copyright, URL, indexed color count and transparency index, global angle/altitude, layer-ID seed and target index, version/writer/reader, pixel aspect ratio. |
| Profiles | IPTC IIM datasets, ICC header/tag directory, Exif classic TIFF/BigTIFF directories; both Exif resource IDs preserved. XMP packet and caption digest retained as original bytes. |
| Thumbnail | Format code, dimensions, row bytes, total/compressed size, bits/planes and RGB/BGR order; resource retains the thumbnail bytes within the raw-payload limit. |
| Layer information | Signed layer count and merged-alpha indication, layer order, dimensions and signed bounds, channel identifiers/lengths/offsets and compression, raw blend key, opacity, clipping, flags, original Pascal name and preferred valid Unicode name. |
| Layer masks | Mask rectangle, default color, flags, user/vector mask densities and raw IEEE-754 feather bits, real mask rectangle/flags/background when present; blending range pairs. |
| Global mask | Color space, component values, opacity and kind. |
| Additional information | Ordered `8BIM`/`8B64` key inventories with offsets, lengths and bounded opaque payloads; Unicode names, layer IDs, section dividers, fill opacity, protection flags and selected boolean settings interpreted. |
| PSB | 64-bit layer/mask, layer info, channel and designated tag lengths. Alternate `Layr`, `Lr16`, `Lr32` layer information used if primary layer records are empty, without copying their channel data. |
| Composite | Compression code/name (raw, RLE, ZIP, ZIP with prediction) and compressed-data location/length. |
| Diagnostics | Malformed/truncated sections, invalid resource/tag signatures and traversal/retention limits produce warnings. Invalid/truncated file headers are rejected. |

Limits: at most 4,096 image resources with 16 MiB aggregate raw resource payload;
1,024 layers, 64 channels per layer, 128 tagged blocks per layer/document scope;
8 KiB opaque tag payload per layer and 16 MiB document-level tag payload. Larger
payloads stay represented by offsets and lengths with a `nil` retained payload;
the alternate layer record tags are intentionally not retained as raw bytes.
Indexed palettes use 768 bytes, and other color-mode payloads are capped at 64 KiB.
Unicode strings are limited to 32,768 code units (and the enclosing payload budget).
The shared Exif/ICC/IPTC readers apply their own limits.

This is not a full Photoshop renderer or conformance validator. It does not
unpack raw/RLE/ZIP pixel data, decompress thumbnails, evaluate color transforms,
parse XMP XML, expand proprietary descriptors/effects, resolve linked smart
objects or interpret private resources; raw identifiers, offsets, and bounded
payloads remain available for those resources. Layer names in legacy encodings
are not guessed. Data offsets refer to the original input; they are not paths,
and no external file referenced by a document is opened. Additional blocks of
unrecognized structure remain opaque rather than being interpreted speculatively.
