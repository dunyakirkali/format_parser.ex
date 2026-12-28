# MP4 and QuickTime MOV video metadata

Recognizes MP4/MOV brands and generic ISO BMFF movies with observed visual
tracks. Existing explicit MP4 and MOV detection is preserved for recognizable
partial signatures. Known HEIF/AVIF brands are not claimed; complete generic
audio-only movies continue to be handled by the M4A parser. A legacy QuickTime
atom stream beginning with `moov`, `mdat`, `wide`, `free` or `skip` can be
identified as MOV when it has a movie header and a visual track. This does not
claim every ISO BMFF derivative or QuickTime variant.

`%FormatParser.Video{}` now has an additive `intrinsics` map (empty by default
for existing detection-only formats). `width_px` and `height_px` refer to the
first sample description of the first enabled visual track, or the first visual
track if none is enabled; integer track-header dimensions are a fallback.

| Area | Metadata |
| --- | --- |
| Container | Original major/minor/compatible brands; nested box inventory (header/payload offsets, sizes, extended 64-bit sizes, UUIDs, size zero); warnings for malformed or incomplete structures. Media payload is not copied into results. |
| Movie & tracks | Version 0/1 `mvhd`, `tkhd`, `mdhd`, timestamps, raw and decoded language, track IDs, flags, enablement, presentation and media durations, volume, matrix, handlers, video graphics mode/operation color, sound balance, edit lists and track/data references. |
| Visual sample entries | Codec FourCC, version/revision/vendor/quality and reserved fields, coded width/height, fixed-point resolution, frame count, Pascal compressor name and original bytes, depth, color table ID. Known visual entries' configuration boxes are inventoried and interpreted where supported. |
| Video decoder configuration | AVC `avcC` profile/compatibility/level, length size, SPS/PPS records with sizes, high-profile chroma/bit-depth extensions; HEVC `hvcC` profile/tier/level/bit-depth/chroma and NAL-array headers and inventories; AV1 `av1C` profile/level/tier/chroma/bit-depth flags and bounded configuration OBUs; VP `vpcC` profile, bit depth, color, range and initialization data. ProRes and other sample entry FourCCs/headers are recognized. |
| Color, aspect and display | `colr` nclx/nclc/ICC metadata, `pasp` pixel spacing, `clap` clean aperture rationals, `fiel` field count/detail, `gama`, `mdcv`, `clli`, `btrt`. Exact cardinal unit track-matrix rotations map to clockwise degrees in display coordinates; display dimensions reflect those rotations. Raw matrix and other transforms remain available. |
| Encryption & opaque records | `sinf` original code/scheme and bounded `tenc`; unknown configurations, MPEG-4 visual `esds` descriptor envelope and unsupported sample entries retained without guessing their contents. No decryption or retrieval. |
| Audio tracks | Shared [M4A reader](m4a-metadata.md): audio sample entries and codec configurations (AAC/ALAC/Opus/FLAC/AC-3/PCM, etc.), sample rate, channels, supported bit depth, media and presentation timing and sample statistics. |
| Sample tables & fragments | Shared `stts`, `ctts`, `stsz`/`stz2`, `stsc`, `stco`/`co64`, `stss`, `sdtp`, sample groups; `trex`/`moof`/`traf`/`tfhd`/`tfdt`/`trun` with timing, sample/byte aggregates and completeness. |
| Other tracks | Handlers, headers, timing, sample tables and bounded sample-description envelopes for non-audio/non-visual tracks (including text/subtitle/timecode). |
| Tags | iTunes `ilst`, QuickTime `keys`, freeform/repeated/typed values, artwork inventory, `chpl`, embedded ID3, XMP UUID prefix, legacy `udta` records including language/length-prefixed `©` textual entries, preserving original bytes and language values. |

`duration_seconds` prefers the explicit positive movie duration. When absent,
complete known audio and visual track durations provide the longest observed
presentation, not an assumed future fragment duration. `media_duration_seconds`
is the primary visual track's raw media duration. Average frame rate is derived
from the complete sample count and **summed sample timing** for entries declaring
one frame per sample (not from edited duration or a timestamp gap). Variable
sample duration reports whether complete unfragmented timing entries have more
than one distinct sample delta; it does not assert a rendered playback cadence.
Sample counts are media samples, not guaranteed displayed pictures. Average
bitrate is computed over metadata-described media sample bytes, rather than total
file size. Edited presentations, gapless audio and rendering/compositing are not
simulated. Audio-only generic files are not relabeled video.

Shared limits: 10,000 nested boxes/depth 12; 128 tracks; 32 sample descriptions
per track and 4,096 sample-directory entries; 1,000,000 sample sizes or per-run
fields aggregated; shared M4A tags/profile limits. For visual descriptions,
64 config entries with a per-description 256 KiB raw payload budget and 64 KiB
per configuration. Unknown or exceeded regions retain bounded prefixes or box
locations without copying full contents. NAL arrays are inventoried by lengths
(with at most 4,096 NALs per array), not decoded into elementary stream features.

No compressed movie atom (`cmov`) expansion, full codec bitstream decoding,
SPS-derived frame geometry, actual sample payload inspection, rendered color
transforms, arbitrary projective/mirrored matrix application, inline legacy color
table interpretation, subtitle extraction, full QuickTime legacy text variants,
XML interpretation, DRM decryption or external data access. Unknown or malformed
metadata remains missing, raw or partial rather than fabricated. A standalone
fragment lacking initialization metadata cannot determine missing track fields.

## Verification

Existing repository AVC/AAC MP4 and MOV fixtures match ffprobe: 480×270, 901
video packets, 30 fps, 48 kHz stereo AAC. New independent FFmpeg solid-color,
silent fixtures also match ffprobe: 64×48 AVC/AAC MP4, 6 video packets at 12 fps
(0.5 s); 64×48 ProRes/PCM MOV, 4 video packets at 10 fps (0.4 s), 48 kHz mono
16-bit PCM; fragmented 64×48 AVC/AAC MP4, 4 video packets at 8 fps (0.5 s),
25 audio packets and 0.625 s media presentation. No external video/music was
acquired. Synthetic box tests cover rotation/color/aperture, AVC/HEVC/AV1/VP9
configuration, encryption envelope, routing and malformed/truncated boxes.

References: [ISO/IEC 14496-12](https://www.iso.org/standard/85596.html),
[Apple QuickTime video sample description](https://developer.apple.com/documentation/quicktime-file-format/video_sample_description),
[Apple transformation matrices](https://developer.apple.com/documentation/quicktime-file-format/matrices),
[Apple color parameters](https://developer.apple.com/documentation/quicktime-file-format/color_parameter_atom),
[AV1 ISO BMFF binding](https://aomediacodec.github.io/av1-isobmff/) and
[MP4 Registration Authority codec codes](https://mp4ra.org/registered-types/codecs).
