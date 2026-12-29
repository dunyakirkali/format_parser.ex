# Testing metadata parsers

Tests should catch incorrect metadata, not merely confirm that two outputs of the
same implementation agree. See Matt Pocock's [TDD guidance on tautological
assertions](https://github.com/mattpocock/skills/blob/main/docs/engineering/tdd.md).

## Independent expected values

- Prefer `FormatParser.parse/1`, the public entry point. Test internal protocols
  directly when they have an independent, specified contract.
- Use fixed expected values from a format specification, a worked wire-format
  example, or a separately generated and verified fixture. Leave a short comment
  explaining where a less obvious value came from. Reference tools are for fixture
  creation and verification, not new runtime or test installation requirements.
- A test fixture builder may encode deliberately chosen input values (dimensions,
  counts, timestamps, offsets, checksums); compare the parser against those known
  inputs. Using the same standard library CRC or compression primitive to build a
  valid fixture does not by itself make a test circular. Do not copy the parser's
  own decoding or calculations into expected results, or call the parser to locate
  a field to corrupt in a negative test unless the location is independently
  anchored.
- Cross-field consistency, round trips, metamorphic relations and bounded no-crash
  fuzz tests are useful properties but do not alone prove correct decoded values.
  Anchor them to at least one independently known example. Where an inventory is
  expected, check cardinality before using `Enum.all?/2` (which accepts an empty list).
- For fixed malformed inputs, assert the specific diagnostic and any relevant
  absence of metadata. For arbitrary random input, assert the actual safety
  contract rather than inventing an exact decoded result.
- Payload non-disclosure assertions should inspect the entire metadata, not
  ExUnit's default truncated display: use `inspect(value, limit: :infinity,
  printable_limit: :infinity)` for textual canaries and explicit binary or field
  absence checks for opaque payloads.
- When improving an oracle, temporarily introduce a plausible parser defect and
  check that the focused test fails for the intended reason; revert the defect
  and rerun. Do not commit mutant code.

## Audit scope and findings

The audit reviewed the complete suite at the Feather V1 baseline (`fce2f82`):
82 `.exs` files under `test/`, comprising 796 test declarations, two doctests,
fixture builders, and protocol/helper tests. All 70 recognized format atoms are
represented by metadata and/or routing tests; this audit improves test oracles,
not parser feature coverage. It doesn't claim every possible field or malformed
variant is tested.

Confirmed weaknesses included:

- **Self-referential offsets or mutations:** TIFF, WebP, Ogg, ZIP, XZ, Feather,
  WOFF/WOFF2, 7z, SQLite, Parquet, Arrow, Bzip2, Gzip, DuckDB and TAR. Replaced with wire-format arithmetic,
  direct fixture offsets, or independent command output. For example, the WebP
  ANMF begins at byte 44 and its first child at byte 68; the older assertion
  derived the child offset solely from the reported parent offset. A shared shift
  could therefore pass both sides.
- **Production-dependent fixture construction:** synthetic MPEG audio frames used
  the production MP3 frame-size parser to set their own length, masking some
  incorrect frame-size calculations. Replaced with independent MPEG Layer III
  worked frame lengths.
- **Incomplete known-fixture assertions:** image/compression types, dimensions,
  archive timestamps/sizes, text/profile and container metadata, and cross-sector
  reads. Strengthened with literal expectations or independent byte-level checks
  (see individual test comments for provenance).
- **Wrong-module routing tests:** copied assertions called the document parser
  instead of the parser described by the test. They now exercise the intended
  parser's pass-through behavior.
- **Truncated privacy oracles:** negative `inspect/1` canary assertions could omit
  later nested metadata. Full inspection and explicit binary checks prevent that
  blind spot without reading protected payloads.

Independent evidence used in this audit includes reference file tools (`file`,
`xz --robot -lvv`, `7zz`), Python standard-library `struct`, `zipfile` and `zlib`,
FlatBuffers wire layout, fontTools, Apache Thrift and raw container headers.
Existing independently generated vectors, legitimate builder-based expectations,
metamorphic checks and no-crash fuzz tests remain in place. No production parser
or dependency was changed.

### Mutations checked during this audit

Two plausible defects were loaded in isolated Elixir VMs without modifying the
repository's production files. For the individual focused test in each case:

| Temporary defect | Original test | Revised test |
| --- | --- | --- |
| WebP top-level RIFF scan begins at byte 13 instead of 12 | Passed | Failed: ANMF offset 45, expected 44 |
| Video pass-through returns `nil` instead of the incoming image | Passed (called Document instead) | Failed: `nil`, expected the incoming image |

The mutant modules were discarded after each VM exited. The final suite is run
against the unchanged production implementation.
