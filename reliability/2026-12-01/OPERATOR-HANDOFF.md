# Mac operator qualification handoff

**Superseded in part:** the candidate was subsequently installed with backups,
and local build and validator checks ran. See the
[local continuation](LOCAL-NATIVE-CONTINUATION.md) for current results and
remaining gates. The instructions below retain the original handoff context.

1 December 2026. Candidate installation remains blocked, and **no product tests or host/device qualification ran during this session**. This handoff continues the existing [host qualification procedure](../2026-11-27/HOST-QUALIFICATION.md); that procedure remains authoritative. The gravitational model, mapping vocabulary, three formats and parameter identities/ranges are unchanged.

## Candidate and observed environment

| Item | Value |
| --- | --- |
| Candidate archive | `ThreeBS-Complete-da925c1f3d6d-macOS-arm64.zip` |
| Archive SHA-256 | `476cc4b9e9f298bd18c69f33f8504701c5195d08159ba9ded55aa60de167d509` |
| Embedded build commit | `da925c1f3d6d043e314f78af7d4a2ba22966750d` |
| Build | Release; arm64 macOS 13+; ad-hoc signed, not notarised |
| Observed environment | Apple M1 Max; arm64; macOS 27.2.1; Ableton Live 12 Suite 12.4.16 |
| Observed display | One 2× screen, 2056 × 1329 logical resolution; no 1× result |

The inventory helper compiled and ran successfully in 4.54 seconds. Its Accessibility and screen-capture preflights were false; those results concern the helper, not the DAWs or standalone. CoreMIDI source and destination counts were both zero, which cannot distinguish an empty inventory from every discovery failure. Logic was not found at the inspected system installation paths; availability elsewhere is unverified. pluginval was not found at the checked known path; this is not an exhaustive installation finding.

Thirty-six canonical source blobs were verified and core CMake configuration passed. The build was blocked by the execution environment before product tests ran. These observations do not establish candidate installation or product acceptance. See [Mac qualification evidence](MAC-QUALIFICATION.md), the [existing acceptance record](../../RELIABILITY-ACCEPTANCE.md), and the [candidate CI checkpoint](../2026-11-27/CHECKPOINT-6.md).

## Preparation

1. Obtain the named candidate from the [recorded CI run](https://github.com/krahd/3bs/actions/runs/46089189294), verify the archive SHA-256 above, and retain its embedded `BUILD-PROVENANCE.json`. Extract it into a separate qualification folder.
2. Save existing work and close the hosts and standalone. Preserve existing 3bs bundles outside plug-in scan directories with their original locations recorded. Preserve presets and historical releases. Use new host projects or copies of historical sessions; keep the originals unchanged.
3. Install the candidate `The Three Body Solution.component` into `~/Library/Audio/Plug-Ins/Components/` and `The Three Body Solution.vst3` into `~/Library/Audio/Plug-Ins/VST3/`. Run the candidate `.app` from the qualification folder. Retain any discovery or launch error; an unavailable format remains open.
4. In a new Ableton Set, put 3bs VST3 on one MIDI track and receive its output on a second instrument track. For standalone, select `Virtual MIDI: 3bs` and receive `The Three Body Solution`. If Logic is available, insert the AU MIDI effect before a software instrument. Record the actual routing and receiver-side event capture, following the [existing routing](../../README.md#host-routing).

Record candidate identity, host/version, sample rate, block size, audio interface, preset/seed, tempo, voice divisions, destination, capture method and actual display scale. Retain host projects, `.3bs` files, timestamped MIDI events and relevant images. Record preference changes for restoration.

## Qualification record

Replace each initial result with **passed / failed / unavailable / not run**, an evidence filename and any limitation. Keep separate results for formats and display scales. Follow the detailed cases in the canonical procedure rather than accepting this table alone as a full pass.

| Case | Minimum action and acceptance evidence | Result / evidence |
| --- | --- | --- |
| Routing | Capture all three voices at the intended receiver without duplicate routes. Exercise gate/transpose and input timing. Inspect received channel/note ownership; do not assume Ableton preserves independent voice channels. | Not run / — |
| Recall and authored files | Save, close, reopen, compare, immediately resave and reopen again in each available format. Preserve exact body/voice values, manual meters and presentation state; test authored-file operations and invalid-import rejection. Distinguish historical sessions from new fixtures. | Not run / — |
| Automation/offline | Record and replay existing parameter automation; inspect readback and saved values, preserving unrelated exact fields. Exercise the supported offline path and record host limitations. | Not run / — |
| Multiple instances | Run two differently configured/routed instances; edit, reset and reopen one. Configuration, note ownership and renderer history must remain independent. | Not run / — |
| Reopen/lifecycle | Exercise stop/start/reset, seek, loop policies, bypass/re-enable/removal, voice reconfiguration and gate closure during pending strum. Reopen with editor open/closed and playback stopped. Capture original-note cleanup and cancellation; record host behaviour when no final processing callback occurs. | Not run / — |
| Physical MIDI | With active notes, exercise panic/stop/reset, route replacement, quit and device disconnect/reconnect. Capture stable reconnection, retried cleanup, no cancelled-note replay and the old receiver's cleared ledger. | Not run / — |
| 1× and 2× displays | At each actual scale, test supported minimum/default/maximum sizes, pages/panes, numeric entry/focus, presentation escape, dialogs, resize/fullscreen and editor reopen. Compare matched scenes and confirm uninterrupted MIDI. Mark an unavailable scale explicitly. | Not run / — |
| 30-minute combined load | Capture 1,800 seconds with fixed clock-trigger settings while exercising camera/focus/zoom, pages/panes, resizing, presentation/fullscreen and maximum trails. Timestamp actions, retain full-duration counts and final ledger, and test renderer recreation separately. | Not run / — |

For the combined run, record lateness p50/p95/p99/max, interval errors, drift, note count, failures, overruns/drops and final receiver ledger. Separate CPU submission from GPU completion/frame timing. Identify instrumentation; unavailable internal counters remain unavailable. The 100 ms fault bound is not an accepted musical jitter tolerance.

Receiver channel/note ownership establishes cleanup; audible silence or a disconnected device does not. Preserve failed runs under distinct names and rerun affected cases after bounded repairs. Keep installation backups until the chosen installation is retained or originals are restored. Distribution signing/notarisation remains separate.
