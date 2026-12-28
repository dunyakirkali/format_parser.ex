# Standard MIDI File 1.0 metadata

Recognizes `MThd` Standard MIDI Files (SMF) and preserves the existing
`:midi` format and `format`, `num_tracks`, `time_division` intrinsics. No
runtime dependency, audio synthesis or MIDI performance reconstruction.

| Area | Coverage |
| --- | --- |
| Header | SMF format 0, 1, 2; declared tracks; raw division; header length and bounded extension; actual track count; diagnostics for invalid format/count/division. |
| Chunks | Ordered `MTrk` and unknown chunk directory with absolute file offsets, declared and available lengths and completeness. Unknown chunks skipped by length rather than guessed. |
| Timing | PPQN metrical division, signed SMPTE -24/-25/-29/-30 frame codes with ticks/frame; exact 30,000/1,001 nominal drop-frame rate for code -29. Millisecond-resolution assumptions are not made. |
| Duration | Delta-time VLQ scan to end-of-track (including its delta); default 500,000 µs per quarter note (120 BPM), encountered tempo changes and accumulated ticks. Format 0 uses its track, format 1 uses the first track tempo map and longest track, format 2 uses separate tempo maps per track and has no assumed shared duration. SMPTE durations use the time division regardless of tempo. |
| Channel messages | All seven MIDI 1.0 channel message families (note messages, poly/channel pressure, program changes, control change, pitch bend) and running status. Counts by channel and status family, note-on/off totals including velocity-zero note-ons, unique observed program/controller numbers and bank select MSB/LSB values. No timed note/controller stream is emitted. |
| Meta events | Sequence number; text, copyright, track/instrument/program/device names, lyrics, markers and cue points; channel prefix, MIDI port; end-of-track; tempo (µs/quarter and BPM), SMPTE offset, time signature, key signature, sequencer-specific manufacturer identifier. Original raw bytes retained within limits, including repetitions, unknown types and malformed payloads. |
| System exclusive | `F0` and `F7` SMF packet/escaped envelopes, timestamps, offsets, length, bounded raw prefix and manufacturer identifier for `F0` when available. External device messages are never executed. |
| Diagnostics | Header/chunk/track completeness, observed elapsed ticks, stop offset, end-of-track and trailing bytes, malformed VLQ, running status violations, truncated event payload/invalid data and resource-limit warnings. File-level duration is withheld if incomplete or ambiguous. |

`midi_channels` is a sorted list of **zero-based** channel numbers observed in
channel messages; it is not the number of rendered audio channels. MIDI neither
specifies a PCM sample rate nor a PCM channel count, so those outer struct fields
remain `nil`. Program/controller values are raw MIDI numbers, not guessed General
MIDI instrument names; bank select values are observed sets, not inferred patch
associations. Note summaries do not match note lifetimes or reconstruct a score.
Text metadata remains binary (including non-UTF-8 encodings); no encoding is
guessed or content interpreted as markup or instructions.

Track `duration_ticks` describes the end-of-track tick when present;
`observed_ticks` is the latest successfully parsed delta accumulation even on
partial tracks. A track's `complete` flag requires a valid end-of-track with no
trailing bytes and a complete chunk. A file's flag also requires a valid header,
matching track count and complete traversal. Invalid/truncated tempo maps withhold
metrical duration; an otherwise structurally complete track may have unknown
duration. Tempo events outside format 1's first track are preserved with a warning
but not used as the conductor. SMPTE offset is metadata, not added as playback
duration. Type 2 tracks are independent sequences, so a file-wide duration would
require a playback policy not defined here.

Limits: 4,096 chunk entries, 1,024 parsed tracks, 1,000,000 traversed events,
8,192 retained meta/SysEx event records, 8,192 retained tempo events, and 16 MiB
aggregate raw event bytes with a 4 KiB prefix per payload. Budgets are shared
across tracks. A retained-event or payload budget may be exhausted without
preventing continued timing traversal; a missing tempo or event budget can
prevent a complete time calculation. VLQs are at most four bytes. Unknown system
statuses not encoded as SMF `F0`, `F7` or `FF` records stop parsing rather than
attempting resynchronization.

The reader covers SMF 1.0 only, not MIDI 2.0 UMP clip files or container wrappers
such as RMID, live MIDI streams, MIDI device state, manufacturer-specific
semantics, complete conformance validation, lyrics rendering, synthesis or DSP.
No external device, file or software is opened. Unknown chunk payloads are not
copied; their offsets and lengths remain available for the caller's own source.

Verification uses the repository's existing silent end-of-track fixture plus
synthetic metadata/isolated channel messages: 0/1/2 format timing, tempo changes,
29.97 drop-frame, unknown/extended chunks, standard meta-events, running status,
SysEx cancellation, malformed prefixes and resource limits. No external song or
recording was downloaded or added.

References: [MIDI Association Standard MIDI Files specification and recommended practices](https://midi.org/standard-midi-files)
and [MIDI Association overview of MIDI files](https://midi.org/about-midi-part-4midi-files).
