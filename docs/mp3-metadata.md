# MP3 metadata

The MP3 parser reads MPEG-1, MPEG-2 and MPEG-2.5 Layer III frame headers and ID3 metadata, including common historical and extended tagging schemes. No external runtime dependency or audio sample decoding is used.

```elixir
result = FormatParser.parse(File.read!("priv/test.mp3"))
result.format                     # :mp3
result.sample_rate_hz             # 44100
result.num_audio_channels         # 2
result.intrinsics.first_frame.bitrate_kbps # 128
result.intrinsics.frame_count     # 1062
result.intrinsics.duration_seconds # 27.74204081632653
result.intrinsics.id3v2
result.intrinsics.id3v1
result.intrinsics.ape
```

## MPEG stream metadata

`first_frame`: MPEG version, layer, sample rate, bitrate index and kbps,
frame size, samples per frame, channel count/mode, mode extension, padding,
CRC protection flag, private/copyright/original flags and emphasis.

The parser follows header-derived frame lengths, reports complete
contiguous frames, samples, bytes, bitrate histogram and warnings,
and does not search for synchronization markers within frame payloads.
It recognizes ordinary tagless MP3 by corroborating the header with
the next frame or exact end of the audio region, instead of treating
all files beginning with ID3 as valid MPEG streams. Valid ID3-only files
retain historical MP3 detection with a missing-frame warning and unknown
audio properties.

`vbr` contains Xing/Info or VBRI header fields, including flags,
declared frame and byte counts, quality, seek table and its layout.
A recognized LAME-style extension retains encoder, method, lowpass,
raw peak/gain fields, flags, original bitrate hint, encoder delay and
padding, miscellaneous fields, preset, music size and stored CRCs.

`duration_seconds` uses the declared VBR count when present, otherwise
a complete frame scan; `duration_source` identifies that evidence.
`frame_count` and `sample_count` count physically observed complete
frames, including a VBR header frame if present. The separate
`gapless_duration_seconds` subtracts encoder delay and padding from
declared samples when a recognized LAME-style extension is present.
Partial streams without a usable declaration have unknown duration.
`average_bitrate_bps` reflects the declared or observed bytes and duration.
Free-format bitrate/length inference, Layer I/II and MPEG seeking beyond
observed metadata are not implemented.

## ID3 tags

`id3v2` is an ordered list of tags. It includes version 2.2, 2.3 and 2.4,
revision, raw header flags, extended header fields, optional validated v2.4
footer, declared and available lengths, padding, warnings, and ordered
frame entries. Leading tags and a trailing v2.4 tag located by its footer
are recognized. The parser reverses v2.2/v2.3 tag-level and v2.4
frame-level/global unsynchronisation as appropriate and handles v2.3
ordinary and v2.4 synchsafe frame sizes.

Frames retain original IDs, a canonical ID for common v2.2 aliases,
flags, completeness, offset/size information and typed or bounded raw values.
Frame offsets are relative to the tag body (or de-unsynchronised tag body,
indicated by `offset_space`), not necessarily seekable physical offsets.
Nested chapter/TOC frames are relative to their own subframe directory.

| Frame IDs | Decoded metadata |
| --- | --- |
| T*, TXXX, IPLS | Encoded text values, original/custom description and ordered duplicates (Latin-1, UTF-8, BOM UTF-16, UTF-16BE). |
| W*, WXXX | URL strings and custom descriptions; never opened. |
| COMM, USLT, USER, SYLT | Language, description, comments, lyrics, terms of use, timed text and timestamps. |
| APIC/PIC | MIME or legacy image format, numeric/named picture type, description and payload size; linked URI without retrieval. Embedded image bytes are not decoded. |
| GEOB, UFID, PRIV, ENCR, GRID, MCDI | Object filename/MIME/description, owner or identifier and bounded binary payload. |
| POPM, PCNT | Email, rating and play counter. |
| ETCO, RVA2, EQU2 | Timing events, signed relative gain/peak data, equalizer frequency/gain bands. |
| CHAP, CTOC | Chapter time/byte ranges, table-of-contents flags/child IDs, bounded nested ID3 frames. |
| SEEK, RBUF | Offset/buffer declarations. |
| All other IDs | Original frame ID, size, flags and bounded raw payload, marked uninterpreted. |

`tags` groups text frames by canonical ID, preserving value order and
duplicates. ID3v1/v1.1 contains title, artist, album, year, comment, genre
ID and optional track number. An enhanced TAG+ block contributes extended
title/artist/album, speed, genre and time strings. Trailing APEv1/v2
footer/item fields retain ordered keys, item flags and data type,
text/external values, binary payloads, and cover-art filename/byte size.
APE and ID3 trailers are excluded from MPEG frame scanning.

## Limits and safety

- Search at most 64 KiB for the first corroborated MPEG header after
  leading tags; walk at most 1,000,000 complete frames.
- Decode at most eight leading ID3v2 tags (16 MiB per tag) and 4,096 frames
  per tag; nested chapter/TOC directories have one level and 128 frames.
  Text value lists are capped at 256 and counted timing/gain lists at 1,024.
- APE tags are limited to 16 MiB and 4,096 items. Uninterpreted binary
  payloads retain a 64 KiB prefix with original lengths and completeness.
- Compressed and encrypted frames and compressed v2.2 tags are recognized
  but not inflated/decrypted. Optional CRC fields are recorded, not
  verified. Frame audio integrity and VBR seek offsets are not validated.
  Legacy Lyrics3, proprietary binary frame formats, free-format MPEG,
  appended tags without recognizable footer, and audio decoding are
  outside this metadata parser.

## References

- [ID3v2.2 specification](https://mutagen-specs.readthedocs.io/en/latest/id3/id3v2.2.html)
- [ID3v2.3 specification](https://id3.org/id3v2.3.0)
- [ID3v2.4 structure](https://id3.org/id3v2.4.0-structure) and [frames](https://id3.org/id3v2.4.0-frames)
- [APEv2 tag specification](https://wiki.hydrogenaudio.org/index.php?title=APEv2_specification)
- [FFmpeg MP3 demuxer reference](https://ffmpeg.org/doxygen/trunk/mp3dec_8c_source.html)
