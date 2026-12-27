# WAVE metadata

FormatParser recognizes RIFF/WAVE, big-endian RIFX/WAVE, RF64 and BW64 as
`:wav`. It walks the chunk directory rather than assuming that `fmt ` is the
first chunk. Metadata before and after the audio is accessible. No audio
samples are decoded, copied into the result, played or analyzed.

```elixir
audio = FormatParser.parse(File.read!("priv/test.wav"))
audio.sample_rate_hz                    # 48000
audio.num_audio_channels                # 2
audio.intrinsics.codec                  # :pcm
audio.intrinsics.sample_count           # 302712 frames (per channel)
audio.intrinsics.duration_seconds       # 6.3065
```

The legacy `byte_rate`, `block_align` and `bits_per_sample` intrinsic keys are
unchanged. `wave_format` includes the numeric format tag, recognized codec,
format extension bytes, valid PCM/float sample resolution, channel mask,
ordered known speaker positions and subtype GUID (extensible format), plus
samples per block and coefficient pairs where applicable (IMA/MS ADPCM).
Unknown codecs keep their original code and extension rather than guessing.

`container`, `byte_order`, `riff_size`, `trailing_bytes` and `ds64` describe the
container. RF64 and BW64 use the initial `ds64` chunk for 64-bit sizes,
including additional table entries. BW64's compatibility field is not a
sample count. `sample_count_source` distinguishes RF64 `ds64`, `fact`, and
complete observed block-aligned PCM, float, A-law or mu-law data. The latter
includes silence runs in `LIST/wavl`. Compressed formats without a valid count
have `nil` duration instead of an estimate from byte rate. Zero sample rate
also produces `nil` duration. Counts supplied in headers are metadata, not
independently validated against decoded samples.

## Chunk coverage

Each ordered `intrinsics.chunks` entry has its FourCC `id`, absolute header
and data offsets, original declared 32-bit size, resolved size, available
size and `complete` flag. For bounded metadata payloads, `raw` preserves
original bytes and `value` contains the interpreted fields (or `nil` for
opaque chunks). Duplicate IDs remain distinct. Find a chunk, for example:

```elixir
Enum.find(audio.intrinsics.chunks, &(&1.id == "bext"))
```

| Chunk | Extraction |
| --- | --- |
| `fmt ` | WAVEFORMAT, WAVEFORMATEX, WAVEFORMATEXTENSIBLE; PCM/float, known codec IDs and ADPCM parameters |
| `data`, `LIST/wavl`, `slnt` | Audio data sizes and offsets, nested wave entries, silent sample counts; no sample payload |
| `fact`, `ds64` | Sample count where defined, large container/data sizes and ordered size table |
| `LIST/INFO` | Ordered text FourCC entries, including repeated titles, artist, comments, creation date and other tags; raw bytes retained |
| `LIST/adtl` | Cue ID with label/note, text region length/purpose/locale, embedded file reference and bounded bytes |
| `cue `, `plst` | Cue records and playlist segment lengths/repeats |
| `smpl`, `inst` | Sampler header, loop points, opaque sampler-specific bytes; instrument base note, tuning, gain, note/velocity ranges |
| `bext` | Broadcast description, originator/reference, origination date/time, sample time reference, version-specific UMID and signed loudness, coding history |
| `cart` | AES cart text fields, start/end timestamps, producer, signed level reference, eight timers, URL and tag text |
| `chna` | ADM track/UID count and ordered audio ID, track and pack references (including reserved slots) |
| `iXML`, `axml`, `_PMX`, `XMP `, `aXML` | Original XML bytes, not executed or interpreted |
| `bxml`, `sxml` | Compression ID; uncompressed XML or opaque compressed bytes; timed XML segment sample counts, table size and alignment points |
| `PEAK`, `levl` | Version, timestamp, peak values/raw float bits and positions; BWF peak-envelope header, expected data length and availability |
| `CSET`, `DISP` | Character-set metadata and clipboard display format/text |
| `MD5 ` | Stored checksum (not recomputed) |
| `id3 `, `ID3 ` | ID3v2 header/version/flags/size and original bounded tag bytes; individual frames not decoded |
| `JUNK`, `PAD `, `FLLR` | Inventory only, including padding size |
| Other IDs or non-standard LIST types | Ordered bounded raw metadata and offsets; no proprietary interpretation |

Text fields drop the NUL terminator without guessing a character encoding;
raw fields preserve original bytes. XML is not parsed or expanded, and URLs,
file references, ADM IDs and link chunks are never dereferenced. Wave64 (the
separate GUID-based Sony format), codec-specific bitstreams, compressed XML
inflation, ID3 frame decoding, proprietary chunks, and peak-envelope point
arrays are not interpreted by this parser. Unknown metadata remains
inspectable where bounded.

## Robustness

Chunk payloads respect the RIFF size and word padding. Truncated chunks,
missing/invalid `ds64`, malformed metadata, trailing data and traversal limits
produce `warnings` or completeness flags rather than exceptions. The
inventory is capped at 4,096 top-level chunks and 1,024 entries per LIST;
individual interpreted metadata payloads are capped at 1 MiB and aggregate
retained payload/`wavl` directory budget at 8 MiB. Counted metadata tables
are capped at 4,096 entries; large peak envelopes retain only the 120-byte
payload header. Large audio chunks are skipped by offset without computing
waveform data. This is metadata inspection, not full file conformance checking.

## References

- [IBM/Microsoft RIFF and WAVE specification (1991)](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/riffmci.pdf)
- [Microsoft Multimedia Data Standards Update (1994)](https://www.mmsp.ece.mcgill.ca/Documents/AudioFormats/WAVE/Docs/RIFFNEW.pdf)
- [Microsoft WAVEFORMATEX](https://learn.microsoft.com/windows/win32/api/mmreg/ns-mmreg-waveformatex) and [WAVEFORMATEXTENSIBLE](https://learn.microsoft.com/windows/win32/api/mmreg/ns-mmreg-waveformatextensible)
- [EBU Tech 3285 (Broadcast Wave)](https://tech.ebu.ch/docs/tech/tech3285.pdf) and [Supplement 3 (peak envelope)](https://tech.ebu.ch/docs/tech/tech3285s3.pdf)
- [EBU Tech 3306 (RF64)](https://tech.ebu.ch/docs/tech/tech3306v1_1.pdf)
- [ITU-R BS.2088-2 (BW64/ADM)](https://www.itu.int/dms_pubrec/itu-r/rec/bs/R-REC-BS.2088-2-202511-I!!PDF-E.pdf)
- [Cart chunk specification](https://www.cartchunk.org/cc_spec.htm)
