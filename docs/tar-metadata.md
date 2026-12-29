# TAR metadata

`FormatParser.parse/1` recognizes POSIX ustar and old GNU signatures, and
conservatively recognizes V7 only if a full plausible legacy header has a
valid checksum and zero unused trailer. Empty all-zero files have no
discriminator and are not classified as TAR. Returns `Archive` with
`format: :tar`.

- Sequential 512-byte header inventory, declared/unsigned and legacy signed
  checksum comparison; octal and bounded GNU/BSD base-256 numeric fields
  (including negative timestamps). Name/prefix, link names, type flags,
  mode/permissions, UID/GID, owner/group, modification and GNU access/change
  timestamps, device major/minor and volume-offset descriptors.
- Original header values plus effective metadata from GNU long-name/link
  records, POSIX PAX global/local extended records (including scoped deletion,
  effective stored size, paths, UID/GID, fractional timestamps). UTF-8 names
  use valid UTF-8; legacy invalid bytes have a reversible Latin-1 fallback.
  Unknown PAX values (including xattrs and ACLs) remain opaque key/length
  descriptors, not returned content.
- Old GNU sparse member and bounded extension maps, PAX GNU sparse
  0.0/0.1 repeated pairs/maps and 1.0 in-member map prelude. Validates
  nonnegative ordered extents, logical bounds, stored chunk sum, and
  map padding. Separates declared logical size, stored data bytes,
  physically archived size (including sparse-map prelude), data offset,
  extension headers and logical sparse extents. Never creates sparse files.
- Exact stored payload extent and 512-byte padding, two zero end blocks,
  bounded trailing padding, lexical unsafe path/link descriptors,
  aggregate file/directory/link/device/sparse and stored/logical-size counts.

No ordinary member payload is read, returned, extracted or written. Only
bounded extension metadata and a sparse-map prelude are read; links, devices
and external paths are never followed or created. Header checksum validity
does not authenticate file content. Valid header with missing data/padding
is retained with explicit extent status. Malformed header/size/sparse map
stops at the affected offset; no magic-based resync. Unrecognized old/vendor
header variants and unsupported sparse variants remain unsupported.
A GNU multi-volume/dump-directory or other unknown member is an inert
descriptor, not a reconstruction of another volume or filesystem.
`complete` indicates structural traversal of this archive through its
two end blocks and aligned trailing zero padding, not content integrity.
Concatenated archives after end markers are not followed.

Limits: 8,192 total headers (including metadata and old GNU sparse extension
headers), 4 MiB aggregate extension and sparse-prelude metadata bytes and
4 MiB trailing zero padding; at most 1 MiB per PAX record payload,
8,192 PAX records per payload/pending local metadata, 4,096-byte GNU long
text, 4,096 sparse extents, 256 old GNU sparse extension headers and
256 KiB PAX sparse 1.0 map prelude. Numeric values are bounded signed
64-bit integers (PAX sizes nonnegative). Payload offsets skip declared
size without allocating any sparse holes or content.

References: [POSIX pax/ustar interchange format](https://pubs.opengroup.org/onlinepubs/9799919799/utilities/pax.html),
[GNU tar internals and sparse formats](https://www.gnu.org/software/tar/manual/tar.pdf#page=223).
Eight original TAR fixtures were generated with Python tarfile/spec-directed
headers and independently listed by GNU tar 1.35; Python tarfile also
independently listed USTAR, GNU, PAX, V7 and old sparse specimens.
All four sparse specimens were independently verified by GNU tar
against their original synthetic reconstructed byte sequences (test tools
only, no runtime extraction). The existing AppleDouble/PAX fixture is
preserved.
