# DDS metadata coverage

`FormatParser.parse(binary)` recognizes the DirectDraw Surface (DDS) image
format. It returns an Image struct with `:dds`, width and height, and an
additive `intrinsics` map. No runtime dependencies or pixel decompression.

References: [Microsoft DDS programming guide](https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dx-graphics-dds-pguide),
[DDS_HEADER](https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header),
[DDS_PIXELFORMAT](https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-pixelformat),
[DDS_HEADER_DXT10](https://learn.microsoft.com/en-us/windows/win32/direct3ddds/dds-header-dxt10),
[DXGI_FORMAT](https://learn.microsoft.com/en-us/windows/win32/api/dxgiformat/ne-dxgiformat-dxgi_format),
and [DirectXTex pitch calculation](https://github.com/microsoft/DirectXTex/wiki/ComputePitch).

| Structure | Extracted metadata |
| --- | --- |
| Magic and 124-byte base header | Size, raw flags and decoded flag names, width/height, declared pitch/linear size, depth, mip count, all 11 reserved words |
| 32-byte DDS_PIXELFORMAT | Flag bits and names, original FourCC bytes and numeric value, bit count, RGB/alpha (or other component) masks |
| Caps | Raw caps/caps2/caps3/caps4/reserved2 and known capability/face names |
| Legacy FourCC | DXT1–5, ATI1/ATI2, BC4/5 signed/unsigned variants, RXGB, BC6H, packed RGB/YUV; conventional numeric Direct3D codes marked as ambiguous |
| Legacy uncompressed formats | Common RGB/luminance mask-to-DXGI mappings, generic masks/bit count and nominal size when no exact mapping is known |
| Legacy palettes | 256 packed DWORD entries and original bytes for P8/A8P8 (no guessed channel interpretation) |
| DX10 extension | All five raw fields, DXGI enum code/name, resource dimension code/name, cube/array information, alpha mode code/name and diagnostics for reserved alpha bits |
| Resource geometry | 1D/2D/3D, cube face names and count, partial legacy cubes, array count, effective depth, effective mip count |
| Mip layout | Per-level width/height/depth, tight row pitch, slice pitch, volume bytes for known layouts; nominal bits per pixel and block size where defined; expected total tight bytes across array members/faces, subresource count |
| Texture payload | Header length, pixel data offset (including legacy palette when present), actual available payload bytes |

All ordinary published DXGI enum values have names, including BC1–BC7,
typeless/sRGB variants, linear and packed formats, planar video formats and
opaque sampler feedback formats. Nominal layout calculation covers fixed-bit
formats, BC block formats, packed pairs, NV12/P010/P016, NV11 and P208. Opaque
or unsupported layouts retain format IDs and mip geometry without fabricated
pitches. Legacy format-name mappings are storage conventions, not color
conversion; the original FourCC/masks are retained, and numeric FourCC values
are explicitly ambiguous between Direct3D and DXGI enumeration systems.

The mip count defaults to one if zero even when a writer omits the mipmap flag.
Cube arraySize represents cubes in DX10, so each array element has six faces.
3D depth shrinks independently per mip. The calculated total is a **tight
layout estimate**, not a byte-for-byte validated surface inventory: legacy
writers may pad rows, provide inconsistent pitch fields, omit flags or store
nonstandard short DXT mip tails. Declared pitch and linear size remain separate.
Subresource count is per mip and array face, not a count of individual planes.

## Limits

Malformed magic, basic header size, pixel-format size or truncated DX10
extension returns unknown. Invalid geometry and payload-size inconsistencies
produce warnings. Mip calculations are bounded to the theoretical mip chain
(maximum 32 levels for 32-bit dimensions), with array/face counts represented
arithmetically instead of expanding potentially huge inventories. No texture
payload is copied or decompressed. Private FourCC formats, proprietary reserved
words, opaque video/feedback storage and actual GPU compatibility are not
interpreted beyond the recorded file metadata.
