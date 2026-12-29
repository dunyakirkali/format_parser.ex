# FormatParser

[![Continuous Integration](https://github.com/dunyakirkali/format_parser.ex/actions/workflows/continuous-integration.yml/badge.svg?branch=master)](https://github.com/dunyakirkali/format_parser.ex/actions/workflows/continuous-integration.yml)
[![Code Quality](https://github.com/dunyakirkali/format_parser.ex/actions/workflows/code-quality.yml/badge.svg?branch=master)](https://github.com/dunyakirkali/format_parser.ex/actions/workflows/code-quality.yml)
[![Hex.pm version](https://img.shields.io/hexpm/v/format_parser.svg)](https://hex.pm/packages/format_parser)
[![Hex.pm downloads](https://img.shields.io/hexpm/dt/format_parser.svg)](https://hex.pm/packages/format_parser)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](LICENSE)

**Dependency-free file format detection and metadata extraction for Elixir.**

FormatParser inspects file contents, not filenames, to identify images, audio,
video, documents, fonts, archives and data files. Where supported, it extracts
format-specific metadata, including dimensions, camera information, color profiles,
animation timing, document layers and ebook metadata.

It has no runtime package dependencies and does not shell out to external
programs. The goal is to extract metadata directly from the file rather than to
render, convert or decode its entire contents.

## Installation

Add FormatParser to your `mix.exs`:

```elixir
def deps do
  [
    {:format_parser, "~> 2.21"}
  ]
end
```

Then run `mix deps.get`.

The [Hex package](https://hex.pm/packages/format_parser) and
[HexDocs](https://hexdocs.pm/format_parser) describe published releases.
To try the latest development version, use the Git dependency instead
(pin a commit for reproducible builds):

```elixir
{:format_parser, github: "dunyakirkali/format_parser.ex", branch: "master"}
```

## Usage

Pass a binary to `FormatParser.parse/1`. Every recognized file returns a
category-specific struct with `nature` and `format`. Format-specific fields
such as dimensions are available directly on the struct, and additional
metadata is available in `intrinsics` where supported.

### Image

```elixir
image = FormatParser.parse(File.read!("priv/test.png"))

image.nature                     #=> :image
image.format                     #=> :png
{image.width_px, image.height_px} #=> {300, 300}
image.intrinsics.filter_method   #=> 0
```

For JPEG, PNG, TIFF and other detailed image readers, the intrinsics may
also contain Exif and GPS data, ICC profiles, text, animation frames and
other structural metadata when present. See the format-specific guides below.

### Ebook

```elixir
book = FormatParser.parse(File.read!("priv/test.mobi"))

book.nature                      #=> :document
book.format                      #=> :mobi
book.intrinsics.full_name.value  #=> "FormatParser sample"
book.intrinsics.metadata.author  #=> ["FormatParser Test"]
book.intrinsics.edition          #=> :hybrid
```

### Audio

```elixir
audio = FormatParser.parse(File.read!("priv/test.wav"))

audio.format                     #=> :wav
audio.sample_rate_hz             #=> 48000
audio.num_audio_channels         #=> 2
```

### Unknown files

```elixir
FormatParser.parse(<<"not a recognized file">>)
#=> {:error, "Unknown"}
```

Recognition does not guarantee that a file is valid. Not every format exposes
the same fields. Missing optional dimensions or sample rates are `nil`, and
intrinsics may be empty. The more detailed readers report structural warnings
and have explicit metadata and record limits; older signature-based readers
have limited validation. FormatParser is not a file sanitizer, a complete
conformance checker or a media decoder.

## Supported formats

Coverage distinguishes **detailed metadata**, **basic metadata** and
**detection only**. A detailed reader documents what it extracts, including
known limitations; a detected format is not necessarily fully parsed.

### Images

| Format atom(s) | File extensions | Extracted metadata |
| --- | --- | --- |
| `:png` | .png, .apng | [Detailed](docs/png-metadata.md): dimensions, color, text, Exif, ICC, APNG frames and timing |
| `:jpg` | .jpg, .jpeg | [Detailed](docs/jpeg-metadata.md): dimensions, coding headers, Exif/GPS, ICC, XMP, IPTC, thumbnails |
| `:tif`, `:cr2`, `:nef` | .tif, .tiff, .tf8, .cr2, .nef | [Detailed](docs/tiff-metadata.md): TIFF/BigTIFF pages, typed tags, Exif, GeoTIFF, camera and preview metadata |
| `:gif` | .gif | [Detailed](docs/gif-metadata.md): palettes, frames, animation timing, loop count, comments, ICC/XMP |
| `:webp` | .webp | [Detailed](docs/webp-metadata.md): VP8/VP8L, canvas, alpha, animation, Exif, ICC, XMP |
| `:bmp` | .bmp | [Detailed](docs/bmp-metadata.md): DIB variants, dimensions, palettes, masks, embedded profiles |
| `:dds` | .dds | [Detailed](docs/dds-metadata.md): texture dimensions, DXGI formats, mipmaps, arrays, cubemaps, pitches |
| `:psd`, `:psb` | .psd, .psb | [Detailed](docs/psd-metadata.md): document header, layers, names, masks, blend modes, image resources and profiles |
| `:jb2` | .jb2, .jbig2 | [Detailed](docs/jbig2-metadata.md): pages, dimensions, resolution, stripes, profiles, comments, segments |
| `:ico`, `:cur` | .ico, .cur | [Detailed](docs/ico-cur-metadata.md): all directory entries, embedded PNG/DIB metadata, palettes, XOR/AND masks and cursor hotspots |
| `:xcf` | .xcf | [Detailed](docs/xcf-metadata.md): canvas, precision, layers, masks, channels, paths, effects and embedded metadata |
| `:heic`, `:heif`, `:avif` | .heic, .heif, .avif | [Detailed](docs/heif-avif-metadata.md): primary dimensions, item tables, codec properties, auxiliary images, profiles, Exif/XMP and sequence headers |
| `:exr` | .exr | [Detailed](docs/exr-metadata.md): display/data windows, channels, multipart and deep headers, typed attributes, color, camera and timeline metadata |
| `:svg` | .svg, .svgz | [Detailed](docs/svg-metadata.md): intrinsic dimensions, viewBox, XML metadata, element hierarchy and references |
| `:jxl` | .jxl | [Detailed](docs/jxl-metadata.md): image headers, orientation, color, extra channels, animation, Exif/XML and box inventory |

RAW camera formats share the TIFF reader; proprietary maker notes are not
fully interpreted. Embedded metadata varies by file and format.

### Audio

| Format atom(s) | Extracted metadata |
| --- | --- |
| `:wav` | [Detailed](docs/wav-metadata.md): RIFF/RIFX/RF64/BW64, codec, channels, duration, cue/loop, broadcast, ADM and chunk inventory |
| `:vorbis` | [Detailed](docs/ogg-metadata.md): sample properties, bitrate hints, tags, pictures, duration and Ogg streams/pages |
| `:opus` | [Detailed](docs/ogg-metadata.md): input rate, 48 kHz timeline, channel mappings, gain, tags, pictures and duration |
| `:aiff`, `:aifc` | [Detailed](docs/aiff-metadata.md): extended sample rate, codec, duration, markers, comments, instrument loops, ID3 and chunk inventory |
| `:flac` | [Detailed](docs/flac-metadata.md): stream properties, duration, tags, seek/cue tables, pictures and block inventory |
| `:midi` | [Detailed](docs/midi-metadata.md): SMF tracks, tempo, SMPTE timing, duration, meta-events, channel summaries and SysEx |
| `:oggflac` | [Detailed](docs/ogg-metadata.md): Ogg FLAC mapping and native FLAC blocks, tags and duration |
| `:mp3` | [Detailed](docs/mp3-metadata.md): MPEG Layer III properties, CBR/VBR and gapless durations, ID3v2/v1 and APE metadata |
| `:aac` | [Detailed](docs/aac-metadata.md): ADTS headers, frame duration and bitrate, ADIF programs, channel configuration and ID3/APE metadata |
| `:m4a` | [Detailed](docs/m4a-metadata.md): ISO BMFF audio tracks, AAC/ALAC codec configuration, sample tables, durations, fragments and iTunes/QuickTime metadata |

### Documents

| Format atom(s) | Extracted metadata |
| --- | --- |
| `:mobi` (.mobi, .azw, .azw3) | [Detailed](docs/mobi-metadata.md): MOBI/KF8/hybrid headers, EXTH metadata, title, authors, publisher, ISBN, language, cover references |
| `:pdf` | [Detailed PDF metadata](docs/pdf-metadata.md): page tree, Info/XMP, geometry, forms, attachments and encryption descriptors |
| `:docx` | [Detailed DOCX metadata](docs/docx-metadata.md): OPC package, properties, document structure, settings and relationships |
| `:xlsx` | [Detailed XLSX metadata](docs/xlsx-metadata.md): workbook and sheets, properties, styles, structure and relationships |
| `:pptx` | [Detailed PPTX metadata](docs/pptx-metadata.md): presentation and slides, properties, geometry, structure and relationships |
| `:epub` | [Detailed EPUB metadata](docs/epub-metadata.md): OPF 2/3 properties, manifest, spine, navigation and protection descriptors |
| `:odt` | [Detailed ODT metadata](docs/odt-metadata.md): ODF package, root properties, structure, styles, geometry and security descriptors |
| `:ods` | [Detailed ODS metadata](docs/ods-metadata.md): workbook and sheets, properties, arithmetic repeat dimensions, styles and structural descriptors |
| `:odp` | [Detailed ODP metadata](docs/odp-metadata.md): presentation and slides, properties, geometry, styles, structure and resources |
| `:odf` (formula, formula-template) | [Detailed ODF formula metadata](docs/odf-formula-metadata.md): package and root properties, MathML counts, table/case descriptors, security descriptors |
| `:rtf` | [Detailed RTF metadata](docs/rtf-metadata.md): document information, layout, font/color/style/list tables, structural and protection descriptors |
| `:doc` | [Detailed legacy DOC metadata](docs/doc-metadata.md): compound-file directory, FIB, OLE properties, cached statistics, section descriptors |
| Other `:odf` subtypes | Detection only |

### Video

| Format atom(s) | Extracted metadata |
| --- | --- |
| `:mp4`, `:mov` | [Detailed](docs/mp4-mov-metadata.md): movie/track timing, coded/display dimensions, visual and audio codec metadata, color, aspect, sample tables, fragmentation and QuickTime/iTunes tags |
| `:webm`, `:mkv` | [Detailed](docs/matroska-webm-metadata.md): EBML header, segment/track timing, coded/display dimensions, color/HDR, codec configuration, tags, chapters, attachments and cue/seek indexes |
| `:avi` | [Detailed](docs/avi-metadata.md): RIFF/OpenDML headers, stream timing, DIB/WAVE codec formats, INFO metadata, field and sample indexes, AVIX segments |
| `:wmv` | [Detailed](docs/wmv-asf-metadata.md): ASF object/stream headers, durations, codec formats, typed and scoped tags, index tables, markers and protection descriptors |
| `:flv` | [Detailed](docs/flv-metadata.md): FLV/Enhanced RTMP tags and tracks, AMF0 metadata, codec configuration and geometry, time stamps and declared/observed keyframes |

### Fonts, archives and data

TrueType, OpenType CFF, WOFF1 and Windows FON fonts support detailed metadata extraction. WOFF2 provides container and table-directory metadata. ZIP, RAR, 7z, Gzip, Bzip2, XZ, TAR, ISO and Zstandard archives provide detailed header and member/entry inventory. Parquet provides bounded footer, schema and row-group metadata. SQLite provides bounded header, freelist and schema metadata. DuckDB provides version-aware checkpoint, allocation and supported catalog metadata. Arrow IPC provides file/stream, schema and batch metadata. Feather V1 provides footer, column and array descriptors.

| Category | Format atoms |
| --- | --- |
| Font | `:ttf` ([detailed metadata](docs/ttf-metadata.md): SFNT directory/checksums, names, global metrics, cmap ranges, layout, variations and color descriptors) |
| Font | `:otf` ([detailed metadata](docs/otf-metadata.md): shared SFNT metadata and CFF1/CFF2 outline descriptors) |
| Font | `:woff` ([detailed metadata](docs/woff-metadata.md): WOFF1 directory, compression, checksums, XML metadata and embedded SFNT metadata) |
| Font | `:woff2` ([container metadata](docs/woff2-metadata.md): header, table/collection directories, transforms and compression descriptors; Brotli payload not decoded) |
| Font | `:fon` ([detailed metadata](docs/fon-metadata.md): Windows resource-only NE/FNT headers, names, character ranges, bitmap/vector inventory and FONTDIR) |
| Archive | `:zip` ([detailed metadata](docs/zip-metadata.md): ZIP32/ZIP64 directories, entries, extras, timestamps, methods, local headers and split/descriptor inventory) |
| Archive | `:rar` ([detailed metadata](docs/rar-metadata.md): RAR4/RAR5 headers, entry metadata, encryption, timestamps and service records) |
| Archive | `:"7z"` ([detailed metadata](docs/7z-metadata.md): plain, LZMA/LZMA2 metadata headers, file and coder graph metadata, solid and encryption flags) |
| Archive | `:gz` ([detailed metadata](docs/gzip-metadata.md): concatenated members, Deflate structure, BGZF, timestamps and trailer verification) |
| Archive | `:bz2` ([detailed metadata](docs/bzip2-metadata.md): exact bit-level blocks and concatenated streams, BWT/Huffman structure, bounded CRC verification) |
| Archive | `:xz` ([detailed metadata](docs/xz-metadata.md): concatenated streams, backwards Index, block filters and bounded LZMA2 integrity verification) |
| Archive | `:tar` ([detailed metadata](docs/tar-metadata.md): ustar/V7/GNU/PAX, signed checksums, long names and sparse extents) |
| Archive | `:iso` ([detailed metadata](docs/iso-metadata.md): volume descriptors, primary/Joliet path tables, Rock Ridge, multi-extent and El Torito catalogs) |
| Archive | `:zstd` ([bounded frame and seek table metadata](docs/zstd-metadata.md)) |
| Data | `:pqt` ([Parquet footer metadata](docs/parquet-metadata.md)), `:sqlite3` ([SQLite schema metadata](docs/sqlite-metadata.md)), `:duckdb` ([DuckDB checkpoint metadata](docs/duckdb-metadata.md)), `:arrow` ([Arrow IPC file/stream metadata, including Feather V2](docs/arrow-ipc-metadata.md)), `:feather` ([Feather V1 metadata](docs/feather-metadata.md)) |

Detection is based on recognized signatures and selected container markers, not
every possible variant or extension. FON detection requires a resource-only
Windows NE module with a readable FNT resource; bare MZ/DOS, PE and
code-bearing NE executables are not treated as fonts.

## Contributing

The goal is dependency-free metadata extraction, one format at a time.
When extending a parser:

- Refer to the file format specification or an original reference implementation.
- Extract known metadata and preserve bounded raw values when interpretation is uncertain.
- Test real fixtures, synthetic edge cases and malformed input using [independent test oracles](docs/testing.md).
- Document the supported structures and explicit limitations.
- Keep existing format atoms and public fields compatible, and avoid runtime dependencies.

Run the same checks as CI:

```sh
mix deps.get
mix format --check-formatted
mix test
mix code_quality
```

CI tests the latest stable Elixir 1.19 and 1.20 release lines with OTP 28
and 29 where [officially supported](https://elixir.hexdocs.pm/compatibility-and-deprecations.html#compatibility-between-elixir-and-erlang-otp).
Elixir 1.19 runs on OTP 28; Elixir 1.20 runs on both OTP 28 and 29. Code
quality checks use the newest supported pair.
Pull requests and [issues](https://github.com/dunyakirkali/format_parser.ex/issues)
are welcome.

## License and credits

Apache 2.0. See [LICENSE](LICENSE).

Inspired heavily by WeTransfer's [format_parser](https://github.com/WeTransfer/format_parser/).
