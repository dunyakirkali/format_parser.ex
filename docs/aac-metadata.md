# AAC metadata

`FormatParser.parse/1` returns `%FormatParser.Audio{format: :aac}` for raw AAC
ADTS (MPEG-2 or MPEG-4) and ADIF. ID3v2-leading AAC is checked before the MP3
fallback; ID3-only inputs keep their historical MP3 behavior. MP4/M4A container
metadata, LOAS/LATM multiplexes and headerless raw AAC are separate formats.

## ADTS

* Fixed/variable header: MPEG version, profile and audio object type, sampling
  frequency index and core sample rate, channel configuration, private,
  original/home and copyright flags, frame length, buffer fullness, raw data
  block count and CRC presence. Protected frame directory entries include the
  header CRC and any raw-data-block position table (not CRC verification).
* Complete-frame accounting: frame and raw-data-block counts, core sample count
  (1024 per raw block), bytes including transport headers, per-rate sample
  counts, configuration/frame-size/fullness histograms and measured average
  bitrate. A change in frame size is not necessarily a change in encoding
  bitrate; VBR indication is reported separately from the fullness field.
* The first complete 72-bit copyright ID is collected from the copyright bits.
* A leading Program Config Element (PCE) can provide channel counts when the
  ADTS configuration is zero. Its element tags, channel pairs, mixdown flags,
  associations, couplings and comment are exposed.
* The first 4096 complete header entries are retained, with absolute offsets;
  the contiguous scan continues for up to 1 million frames. Partial frames are
  never counted. Truncated or incomplete streams provide partial statistics
  and warnings, but no whole-file duration.

ADTS durations refer to the **AAC core timeline**, not gapless playback. SBR/PS
and other in-band codec extension signalling, encoder priming/padding, raw
data-block syntax, CRC verification and spectral payload decoding are not
interpreted. Format metadata can differ from the final decoded sample rate or
channel count for HE-AAC.

## ADIF

Copyright ID, original/home flags, bitstream type and declared bitrate, CBR
buffer fullness and each declared program's PCE are parsed. The first
program supplies the summary sample rate/channel count. ADIF has no
per-frame lengths; the header is parsed without decoding its payload, so
duration and stream completeness are not inferred from a bitrate hint.

## File tags

Leading ID3v2.2/.3/.4 (including duplicate values and structured frames),
trailing ID3v2.4 footers, ID3v1/TAG+ and APE metadata use the existing bounded
tag readers. Tag bytes do not contribute to AAC frame/bitrate statistics.

## References

* ISO/IEC 13818-7 and ISO/IEC 14496-3, AAC ADTS, ADIF and program configuration syntax.
* [FFmpeg ADTS header reader](https://ffmpeg.org/doxygen/trunk/adts__header_8c_source.html)
* [FFmpeg PCE decoder](https://ffmpeg.org/doxygen/trunk/aacdec__template_8c_source.html)
