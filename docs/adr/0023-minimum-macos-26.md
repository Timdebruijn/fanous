# ADR-0023: Minimum macOS version 26

Status: Accepted · 2026-12-08 (owner approved: minimum macOS 26). Supersedes the version number of
[ADR-0020](0020-minimum-macos.md); its choice of the stdlib `Synchronization` module stands.

## Context
ADR-0020 set the deployment target to macOS 15 and named a supported matrix of macOS 15, 26 and 27. What was found on
2026-12-08:

- **macOS 15 was never built on or tested.** CI builds and tests on `macos-26` runners; the development Mac runs
  macOS 27. No run of the suite, the e2e tests or a release candidate has been on macOS 15.
- **One function already needed macOS 26.** Ingest of a clip with an audio track sets
  `AVAssetWriterInput.mediaDataLocation = .sparselyInterleavedWithMainMediaData` (macOS 26+); with the default
  interleave the writer stalls (`MovieWriter.swift`). On macOS 15 the ingest failed with "an audio track needs macOS 26
  or newer", and the user guide did not say so.
- **No supported Mac is lost.** Fanous needs Apple silicon with a ProRes engine (every M-series chip except the base
  M1). Apple's list for macOS 26 (support.apple.com/122867, read 2026-12-08) holds every such Mac, from the MacBook
  Pro (14-inch and 16-inch, 2021) and the Mac Studio (2022) on.
- **Nothing is installed anywhere yet** (owner): 1.0.0 is not released, so no show machine runs Fanous on macOS 15.
- Apple still updates macOS 15 (15.8.3, 2026-11-09; endoflife.date, read 2026-12-08), so this is not a decision about
  Apple's support window: macOS 15 would by the pattern of earlier releases get updates until macOS 28 ships.

## Decision
Set the deployment target to **macOS 26** (`Package.swift` and `LSMinimumSystemVersion` of both bundles). Supported
matrix: macOS 26 and 27 (and later), which is what CI and the development Mac run.

## Consequences
+ The supported matrix is the tested one.
+ The `#available(macOS 26.0, *)` guard of the audio track goes: ingest of a clip with audio works on every supported
  Mac.
− A Mac still on macOS 15 needs an update before it runs Fanous; the system refuses to open the app below the minimum.
− The binaries' build version changes with the target: `vtool -show-build` reads `minos 15.0`, `sdk 15.0` on the
  1.0.0-rc.21 binaries and `minos 26.0`, `sdk 26.0` on a build of this change. What macOS does differently for a
  program built for 26 was not measured one by one; the full local suite, CI and the owner's tests on the next release
  candidate are the check, and the shell app's look is the owner's to see.
− `AVMutableVideoComposition` is deprecated from macOS 26 on, so `Transcoder.swift` built with two deprecation
  warnings (row B564) until PR #696 built its composition with `AVVideoComposition.Configuration`.
- Metal 4 (macOS 26+) becomes available. This ADR does not adopt it: the renderer stays on the Metal 3 APIs.
