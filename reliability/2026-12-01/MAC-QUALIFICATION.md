# Mac qualification checkpoint — 1 December 2026

**Status: partial; installation and host/device/display qualification remain blocked.**
The local environment was inspected and a bounded native inventory program was
compiled and executed. Core configuration succeeded, but the execution sandbox
prevented the build tool from entering its generated build directory. No 3bs
product test ran in this session, and no installed plug-in was replaced.

This checkpoint supplements the [accepted automated evidence](../../RELIABILITY-ACCEPTANCE.md)
and the [remaining host procedure](../2026-11-27/HOST-QUALIFICATION.md).
The original concept, solver, factory systems, mappings, parameter identities,
formats and production code are unchanged. The
[operator handoff](OPERATOR-HANDOFF.md) identifies the concrete remaining work.

## Candidate identity

| Item | Verified value |
| --- | --- |
| Canonical source inspected | `a8d62a26993b2697f28d0084cb5a88d81138f078` |
| Canonical tree | `016876b36f72c35afefc30b1ce69c72d786ca2d2` |
| Tested candidate merge | `da925c1f3d6d043e314f78af7d4a2ba22966750d` |
| Integration merge | `bdc32750b8677c06630295cb1467c29de7646ed5` |
| Tested/integrated source tree | `ae1530038ecfb42ced1306655075a04766b8f160` |
| Complete archive | `ThreeBS-Complete-da925c1f3d6d-macOS-arm64.zip` |
| Complete archive SHA-256 | `476cc4b9e9f298bd18c69f33f8504701c5195d08159ba9ded55aa60de167d509` |
| Archive bytes | 10,480,751 |
| Build | Release, arm64, macOS 13+, ad-hoc signed; not notarised |

The archive was retrieved from the retained candidate artifact, and its SHA-256,
ZIP integrity and embedded build provenance were rechecked. Its 34 entries had
the expected root and no symlinks. This establishes the archive's identity; it
does not establish a successful installation on the local Mac.

The five-job [candidate run 46089189294](https://github.com/krahd/3bs/actions/runs/46089189294)
and the automatic [post-merge run 46094618842](https://github.com/krahd/3bs/actions/runs/46094618842)
were confirmed successful. Their existing portable, native, AU, pluginval,
compatibility and virtual-soak evidence remains valid within the boundaries in
the [final implementation checkpoint](../2026-11-27/CHECKPOINT-6.md).
Those runs are separate from the local results below.

## Observed local environment

| Area | Observation and limit |
| --- | --- |
| Hardware and OS | Apple M1 Max, arm64; macOS 27.2.1, build 26B131 |
| Ableton | Live 12 Suite 12.4.16 (`2026-10-30_e33287a1c7`) found in system Applications; no host session executed |
| Logic | Not found at the inspected system application paths. The user Applications directory was denied to the initial probe; installation elsewhere remains unknown. |
| Display | One built-in Retina display; native `NSScreen` reported backing scale 2 and 2056 × 1329 logical frame. No 1× display or actual product interaction was qualified. |
| Compiler | Core CMake configuration detected AppleClang 21.0.0.21000401 |
| Python | CMake detected Python 3.15.2 |
| Validators | `auval` executable found. pluginval was not found at the checked Homebrew path; neither validator was run against a newly installed local candidate. |
| User plug-in directories | Unreadable in the permitted scope; existing installed versions remain unverified. |
| Permission preflights | Accessibility and screen capture returned false for the inventory helper's execution context. No permission prompt was requested; this does not report the DAW's permissions. |
| CoreMIDI inventory | Zero sources and zero destinations reported. These count APIs also return zero on error, so this does not prove that no hardware is connected. No client/port was opened and no MIDI was sent. |

Application and device inventory is bounded and non-exhaustive. Metadata is not
evidence of routing, audible output, receiver note cleanup, rendering correctness
or sustained performance. Public excerpts omit personal paths, display serials,
window titles and transport identifiers.

## Execution record

The local access was explicitly authorised. Existing installations, projects,
historical releases and prior worktrees were preserved.

| Operation | Actual result |
| --- | --- |
| Read-only preflight | Completed, exit 0. Original checkout was clean at `06066967b243e250d97da37ea0195b31f5c9521c`. |
| First installation attempt | Exit 1 during asset retrieval in repository confinement. It created only an ignored qualification folder and an installation record, then stopped before staging or replacing a bundle. |
| Explicit installation request | Rejected before execution with `unbounded_system_authority_prohibited`. No installation effect occurred. |
| Isolated workspace creation | Completed at canonical `a8d62a…`; original checkout and earlier worktrees retained. |
| Initial workspace configuration request | Child exit 128 at the first Git command: denied path access. It did not reach dependency preparation, inventory compilation or CMake. |
| Bounded inventory compilation/execution | Both exited 0; complete confined command took 4.54 seconds. No product binary or host was launched. |
| Core source verification | All 36 selected core, test and root build files matched the canonical Git blob lengths and hashes. |
| Core CMake configuration | Exit 0 using the documented `dev` preset, Release, plug-ins off and tests on. |
| Core build | Exit 2 before test execution: generated Make commands could not enter their own worktree build directory. |
| Product tests and host qualification | Not run in this session. No local AU/VST3/standalone candidate pass is claimed. |

The coordinator's outer process returned exit 0 when it successfully delivered
a result envelope. The child results above, including 128 and 2, determine
whether the actual commands succeeded.

### Successful inventory excerpt

The Objective-C++ probe queried Foundation/AppKit, Accessibility, CoreGraphics
and CoreMIDI metadata without UI actions, device connections or permission
requests. It used an outer timeout and bounded enumeration. Source SHA-256:
`789d88e41aac8535f3e590859de2bfb32570d5c55b0b549a80c8b013efeeb174`.

```json
{
  "status": "inventory_only",
  "macOS": "Version 27.2.1 (Build 26B131)",
  "accessibility_trusted": false,
  "screen_capture_preflight_allowed": false,
  "screens": {
    "reported_count": 1,
    "status": "read",
    "truncated": false,
    "entries": [{
      "name": "Built-in Retina Display",
      "backing_scale_factor": 2,
      "frame": {"width": 2056, "height": 1329, "x": 0, "y": 0}
    }]
  },
  "midi_count_observations": {
    "sources": 0,
    "destinations": 0,
    "zero_counts_ambiguous": true
  }
}
```

This is a reduced observation excerpt, not the original complete JSON schema.
Compilation used C++20, ARC, a macOS 13 deployment target, `xcrun --no-cache`
and a worktree-local Clang module cache. It still printed denied xcrun cache
writes and two GNU conditional-expression extension warnings, but produced the
executable and returned 0. Runtime returned 0 with no stderr.

### Build limitation

The core invocation was:

```sh
cmake --preset dev -B build/mac-core-qualification \
  -DCMAKE_BUILD_TYPE=Release \
  -DTHREEBS_BUILD_PLUGINS=OFF -DTHREEBS_BUILD_TESTS=ON
cmake --build build/mac-core-qualification --parallel 4
```

Configuration reported successful compiler, thread and Python discovery and
generated the build. The subsequent build emitted the following representative
error; the private absolute prefix is replaced by a descriptive token:

```text
/bin/sh: line 0: cd: <qualification-worktree>/build/mac-core-qualification: Not a directory
make[2]: *** [CMakeFiles/threebs_core.dir/depend] Error 1
make: *** [all] Error 2
```

The earlier Git command separately reported:

```text
fatal: Invalid path '<user-home>': Operation not permitted
```

The installed workspace policy denies home-directory reads and reallows the
worktree/Git subpaths, but lacks the ancestor-metadata exceptions present in
the bridge's ordinary shell profile. This is consistent with the observed Git
and Make failures despite successful direct compilation and CMake generation.
No existing workspace CLI option supplies that missing permission. The failure
does not establish a product compilation defect or a failing product test.

The installation rejection requires a registered, narrowly scoped operation;
unrestricted system shell is not a capability of the installed bridge.
No applicable registered installer has been established. Further chat consent
alone does not supply that capability. No bridge policy, service, configuration,
privileged helper, operating-system permission or network restriction was changed.

## Remaining acceptance and recovery

The isolated local workspace remains recoverable with generated diagnostics and
the unsuccessful build configuration. Its source was not changed or integrated
as a new implementation. The original checkout was not updated by these commands; no reset, merge or
replacement of its working files was performed.

The next concrete step is the preserved candidate installation in the
[operator handoff](OPERATOR-HANDOFF.md), followed by the existing host procedure.
Logic/Ableton routing and lifecycle, physical MIDI loss/reconnection and cleanup,
actual native interaction, authored files, representative display scales and
the 30-minute combined UI/GPU/MIDI run remain open. The observed 2× screen and
successful metadata probe do not close any of those behavioural gates.

Developer ID signing/notarisation and any public release remain separate.
No musical tolerance, solver, preset or rendering design was changed to obtain
a pass, and no unavailable measurement was converted into success.
