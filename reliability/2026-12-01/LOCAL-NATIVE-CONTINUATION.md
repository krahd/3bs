# Local native continuation — 1 December 2026

This record supplements the earlier [Mac checkpoint](MAC-QUALIFICATION.md).
The local checkout was clean at `a084e628c4a7ed6e4a32afb7a27cae338a5a7ac7`,
matching fetched `origin/main`. The retained qualification worktree was clean
at `a8d62a26993b2697f28d0084cb5a88d81138f078`; neither it nor its generated
diagnostics was overwritten. No production source, factory preset, solver,
mapping, parameter identity or format was changed.

## Candidate and preservation

The complete archive from run 46089189294 was downloaded again. Its SHA-256
was `476cc4b9e9f298bd18c69f33f8504701c5195d08159ba9ded55aa60de167d509`;
all four archive checksums, complete ZIP integrity and the embedded
`da925c1f3d6d043e314f78af7d4a2ba22966750d` provenance were verified.
All three extracted bundles passed strict code-signature verification.

The existing user AU and VST3 were copied and compared before replacement,
then the original bundles were also moved intact outside scan directories.
Backups and the extracted candidate standalone are retained under
`~/Library/Application Support/ThreeBS Qualification/20261201-da925c1f3d6d/`.
No system-wide 3bs bundles were found at the standard paths. The original
executable SHA-256 values were AU
`f9ccdbcc4499db5fec5f304e3aae408acc0dcfc636eaf7af4a0cd951c566a405`
and VST3 `a044b0409ed475689215836967ce9fb9da7c391319ba9d55c7dbc1b128a490c4`.
The installed candidate binaries have SHA-256 values AU
`94e95d6e86911faaa8f091088f3d2408275e02c35416351b5a3593f05d176b92`
and VST3 `dd7c146b074f829d8a84070e5adb95914ca2b6e4fc6ce6380fa451bea8143737`;
both are arm64 and passed signature verification. The candidate remains
installed. No existing project, preset or historical release was overwritten.

## Local checks

Environment: Apple M1 Max, macOS 27.2.1 (26B131), Xcode 27.2, AppleClang
21.0.0.21000401, CMake 4.5.0 and Python 3.15.2. This execution was not subject
to the earlier workspace bridge restriction.

| Check | Result and boundary |
| --- | --- |
| Release build | `cmake --preset plugin-debug -B build/native-qualification-20261201 -DCMAKE_BUILD_TYPE=Release` and `cmake --build build/native-qualification-20261201 --parallel 4` passed; AU, VST3 and standalone were built. [Build log](local-native-20261201/build.log). |
| Core and native tests | `MTL_DEBUG_LAYER=1 ctest --test-dir build/native-qualification-20261201 --output-on-failure --output-junit ...` passed 18/18 with no skips. [Summary](local-native-20261201/ctest.txt), [full log](local-native-20261201/LastTest.log), [JUnit](local-native-20261201/native-results.xml). Real Metal test reported 27 completed frames, 13,824 glyph bytes and zero GPU errors. The two-second CoreMIDI runtime test is not a sustained interactive session. |
| AU | `auval -v aumi Tbs1 Tmlz` exited 0 and reported `AU VALIDATION SUCCEEDED`; [log](local-native-20261201/auval.txt). The installed candidate hash was verified, but the exact executable actually loaded by auval was not independently traced. Four AU validation-script unit tests also passed. |
| VST3 | pluginval 1.0.4 at strictness 5 validated the installed candidate path and reported `SUCCESS`; [log](local-native-20261201/pluginval.txt). The optional separate Steinberg validator was not configured. |
| Standalone launch | The archived candidate executable was observed running from its extracted path; the interface reported Metal rendering and MIDI output ready. This is not complete interaction or routing qualification. |
| Ableton | Live 12 Suite 12.4.16 launched into an untitled set. Its VST3 system-folder option was on and a rescan was requested. The accessible filtered browser reported no result, and no candidate binary was observed loaded in the Live process. No routing or host acceptance is claimed. |

The native test produced 20 UI capture files in session-local storage. They
were not visually inspected and do not qualify display-scale interaction.
The installed application and plugins are ad-hoc signed, not notarised.

## Interrupted standalone receiver observation

A separate CoreMIDI input connected to the single source named `The Three Body
Solution`, after the candidate application was already running. The
[receiver source](local-native-20261201/midi_capture.mm) and
[timestamped packets](local-native-20261201/standalone-partial-events.tsv)
are retained. The capture records Mach receive ticks and CoreMIDI packet
timestamps; its first header gives the timebase ratio. Across approximately
6.08 seconds between first and last packets, a three-byte note-message count
found 35 note-ons, 35 note-offs, no unmatched note-offs and an empty ledger
for events seen during capture. Since connection occurred after playback had
started, this is not proof of the complete pre-existing ledger.

The standalone then terminated normally; the system log showed AppKit
termination after a key-equivalent action, but the initiating actor is
unknown. No crash was established. The receiver and attempted UI automation
were stopped. This interrupted observation is not the requested 1,800-second
combined UI/render/MIDI session, and no lateness percentiles, complete timing
intervals or internal failure/drop counters were established.

## Remaining work

Repeat with an uninterrupted, controllable interactive session and a receiver
attached before playback: complete the full fixed-clock 1,800-second
UI/render/MIDI procedure with action timestamps and final note ledger. Verify
the actual loaded plugin binary in Live and perform routing, automation,
multiple instances, exact save/reopen, offline and lifecycle tests. Logic was
not found in the standard system or user Applications paths or by the bundle
identifier search; qualification remains unavailable until an actual host is
available. Physical MIDI availability and its disconnect/reconnect cleanup
remain unverified. Complete authored `.3bs` workflows and visual interaction
at 2x and at an available 1x display. The optional distribution signing and
notarisation gate remains separate.
