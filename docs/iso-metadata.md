# ISO 9660 metadata

`FormatParser.parse/1` recognizes the existing ISO 9660 `CD001` signature
at 2048-byte sector 16 and returns an `Archive` with `format: :iso`.
This parser inventories a supplied raw ISO image; it does not mount a disc.

- Bounded volume descriptor set through the first terminator: primary,
  supplementary/Joliet, enhanced, boot and partition descriptors, identifiers
  (system, volume, set, publisher, preparer, application and file-reference
  IDs), volume size, sequence numbers and logical block size, path-table
  locations, file structure version, date/time and signed quarter-hour
  timezone. Both-endian numerical copies must agree.
- Primary directory hierarchy and highest supported Joliet supplementary
  hierarchy separately (UCS-2BE names); top-level entries and statistics
  are the primary hierarchy. Type-L/type-M path-table records, mandatory
  and optional mirrors, root/parent order and extent validation. Path-table
  pointers are descriptors, not traversal instructions.
- Exact bounded directory extents, sector padding and self/parent records,
  raw versioned identifiers and display names, flags, recording times,
  extended-attribute block counts, interleave and volume-sequence descriptors,
  data offsets/lengths and extent bounds, file/dir/symlink/associated and
  multi-extent counts. Adjacent consistent file sections are grouped
  in order, never assembled or read.
- SUSP/Rock Ridge SP/ER support, bounded CE continuation fields with consistent
  both-endian offsets, no cycles/overlaps, NM alternate names, SL symlink
  components, PX POSIX uid/gid/mode/link count/serial, PN devices, TF times,
  RR flags, CL/PL/RE relocation descriptors. CL links are followed only after
  validating a local directory self record and remaining traversal bounds;
  relocated physical aliases are not followed. Link targets remain inert
  metadata with lexical risks, not resolved filesystem paths.
- El Torito boot catalog LBA, checksum-validated validation record, default
  and bounded section entries, platform/media/load segment/load-sector
  counts, image extent descriptors. Boot images are never read or executed.

Only directory/path tables, SUSP continuation fields and a declared valid
boot catalog are read as metadata; ordinary file payloads, extended attribute
payloads and boot image bytes are not read, extracted or executed. No
filesystem access, remote resources, external volumes or mounting.
Unknown descriptor character sets/extensions are descriptive or opaque;
only the primary and highest recognized Joliet hierarchy are traversed.
Raw sector formats, UDF-only, High Sierra, additional sessions and other
alternate hierarchies are not decoded. Associated/interleaved file data
remain inert descriptors; interleaved or multi-section directories are
not traversed. Declared file lengths and bounds are not payload integrity
checks. `complete` indicates supported bounded metadata traversal without
reported issues, not validation of all disc contents.

Limits: 64 volume descriptors, four path table copies up to 1 MiB per copy
and 4 MiB total; at most 4,096 path table records per copy. At most two
hierarchies, 4,096 directory records, 1,024 directory extents and 4 MiB
directory bytes per hierarchy (2 MiB per extent), depth 32, paths up to
4,096 bytes. SUSP CE up to 64 KiB per record and 2 MiB per hierarchy,
8 chained areas and 512 entries per record, volume-bounded and cycle
checked. Eight boot catalogs with at most 8 KiB/256 records each. Numeric
and extent calculations are bounded to supplied image and declared volume.
Invalid metadata or exhausted bounds produces warnings, not guessed
payload or directory records.

References: [ECMA-119, 5th edition](https://ecma-international.org/publications-and-standards/standards/ecma-119/),
[Microsoft Joliet specification](https://pismotec.com/cfs/jolspec.html),
[SUSP/RRIP specifications](https://www.rockridge.org/),
[El Torito Bootable CD-ROM Format Specification](https://www.quaxio.com/files/2018/bootable_cd_retro_game_tweet/el_torito.pdf).
Four original synthetic ISO fixtures were created with xorriso 1.5.8
(primary-only, Joliet/Rock Ridge/El Torito with an inert synthetic boot
image, deep relocated Rock Ridge/long name, and a format-directed
multi-extent variant). Independently listed with xorriso volume, directory
and El Torito metadata commands; the multi-extent file independently
listed as one 2,052-byte member. The existing ISO fixture is preserved.
