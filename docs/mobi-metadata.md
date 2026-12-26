# MOBI / Kindle ebook metadata

`FormatParser.parse/1` recognizes Palm databases with type `BOOK` and creator
`MOBI` and returns a `FormatParser.Document` with format `:mobi`. This includes
Mobipocket, Kindle KF8 (AZW3), and hybrid MOBI/KF8 books; the filename extension
alone is not used. Generic PalmDOC databases and KFX are not MOBI.

| Structure | Extracted metadata |
| --- | --- |
| Palm database header | Raw name, version, attributes, creation/modification/backup timestamp words, modification number, app/sort-info offsets, unique-ID seed, record count, next-list pointer |
| Record directory | Ordered zero-based index, file offset, length, attributes, unique ID |
| PalmDOC | Compression code/name, text length, text record count/size, encryption code and flag, reserved fields |
| MOBI header | Header length, type/version/encoding/ID, index references, full-name offset/length, locale and dictionary languages, image and compression record indices, EXTH flags, DRM header fields, KF8-specific indices, raw header |
| EXTH | Declared length/count, ordered records (numeric ID, length, optional known name, raw data, decoded value), grouped named metadata preserving repeated entries |
| Ebook metadata | Author, publisher, ISBN, subjects, date, descriptions, rights, contributors, ASIN, language, title, layout flags, creator version, and other known tags |
| Cover/thumbnail | Record references relative to the first image record, including offsets, lengths and recognized image signatures when present |
| Hybrid files | Secondary KF8 header and metadata after a verified BOUNDARY record |

Example:

```elixir
book = FormatParser.parse(File.read!("priv/test.mobi"))
book.intrinsics.edition
# :hybrid
book.intrinsics.metadata.author
# ["FormatParser Test"]
book.intrinsics.full_name.value
# "FormatParser sample"
book.intrinsics.kf8.mobi_header.version
# 8
```

All EXTH group values are lists, even for singleton fields, so repeated authors
or subjects are never discarded. Unknown or ambiguous tag IDs remain in the
ordered record list with raw bytes rather than speculative field names.
Windows-1252 and valid UTF-8 strings are decoded; invalid UTF-8 has a nil display
value and retains its original bytes. Other encodings are preserved without
guessing endianness or a code page. Palm timestamp words remain raw because
files use differing timestamp conventions. Locale and all index values are
numeric; no assumption is made that every index is valid. The returned
`warnings` describe structural problems, not complete format conformance.

Limits: 10,000 database records, 64 KiB MOBI header/full name, 4 MiB EXTH
metadata and 4,096 EXTH entries per edition. Reads stay within declared file
and record boundaries; malformed data returns safely extracted metadata with
diagnostics. Unknown records, proprietary data and compressed text are not
decoded. No DRM removal, book text extraction, font extraction, network
access, or external dependencies. Cover references do not decompress images.
Hybrid metadata stays separate rather than overwriting the first edition.

The original test fixture was created using Calibre's ebook-convert with
`--mobi-file-type both`, from a short original HTML document entitled
"FormatParser sample". Calibre's ebook-meta independently verifies its author,
publisher, ISBN and tags. Calibre is a test-fixture creation tool only, not a
dependency of FormatParser.

## References

The MOBI distribution layout was not fully published by the format creator.
The field layout and identifiers were cross-checked against the original
open-source format readers (independent Elixir implementation):

- [libmobi header structures and EXTH IDs](https://github.com/bfabiszewski/libmobi/blob/public/src/mobi.h)
- [libmobi record/header parsing](https://github.com/bfabiszewski/libmobi/blob/public/src/read.c)
- [libmobi hybrid boundary and EXTH metadata](https://github.com/bfabiszewski/libmobi/blob/public/src/util.c)
- [KindleUnpack header and EXTH mappings](https://github.com/kevinhendricks/KindleUnpack/blob/master/lib/mobi_header.py)
