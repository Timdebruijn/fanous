# Dependencies and license compatibility

Every dependency of the server, the vendored C/ObjC code, the web build, the CI
workflow and the protocols with license conditions. Compatibility is with GPL-3.0-only.
Versions verified 2026-10-22 (web dev tools, vendored code, fonts and swift-collections re-checked 2026-11-17, web dev tools again 2026-12-01; the upstream state of every row, archived or not and the last commit, on 2026-12-08); "pinned" means an exact version/commit in the
manifest or lockfile. Adding a row is mandatory for any new dependency (reviewed by hand;
no CI job checks it).

## Server (Swift packages)

| Package | Version | License | GPLv3-compatible | Use | Pinned |
|---|---|---|---|---|---|
| apple/swift-log | 1.18.0 (2026-12-09) | Apache-2.0 | yes | logging facade (os_log + file handlers) | exact |
| apple/swift-collections | — | Apache-2.0 | yes | **not used**: not in `Package.swift`; ADR-0018 allows it once a concrete need appears (Deque/Heap) | — |
| apple/swift-atomics | — | Apache-2.0 | yes | **not used**: minimum macOS is 26 (ADR-0023; 15 or newer has it), the stdlib `Synchronization` module replaces it | — |

## Vendored C / Objective-C (SPM targets)

| Code | Version / commit | License | GPLv3-compatible | Use | Notes |
|---|---|---|---|---|---|
| Vidvox/hap (`hap.c`, `hap.h`) | master @ `d847f6b` (2024-07-25), vendored in `Sources/CHap` | BSD-2-Clause | yes | HAP encode/decode (chunk callback for parallel decode) | no commits since 2024-07 (still so on 2026-12-08); we own fixes: local bounds checks (B265, listed in `VENDORED.md`), fuzz-tested in `HAPFrameBoundsTests` |
| google/snappy | 1.3.1 = `9c28114` (2026-09-18), vendored in `Sources/CSnappy` | BSD-3-Clause (text match; COPYING unlabeled) | yes | HAP frame (de)compression | C++17 target; `snappy-stubs-public.h` generated for macOS; upstream HEAD `9466064` (2026-10-23) is two commits past the 1.3.1 tag and not vendored (B248) |
| Syphon/Syphon-Framework | main @ `f476167` (2026-09-21); last tagged release "5" is from 2019 | Syphon Framework License (BSD-3-Clause style) | yes | Syphon Metal server (output) and client (input), vendored in `Sources/Syphon` | pin to commit, not tag; `f476167` is still the head of `main` on 2026-12-08, the one commit of the last 12 months; it still shares surfaces through the deprecated `kIOSurfaceIsGlobal` (B12); alternatives looked at 2026-12-08: Resolume, TouchDesigner, QLab and VDMX document Syphon next to NDI on macOS and OBS keeps its `mac-syphon` plugin; for the one newer project found, `nozzle-io/nozzle` (MIT, started 2026-04, one author, not compatible with Syphon), no user was found; Metal path only, shaders compiled at runtime (`Sources/Syphon/VENDORED.md`) |

Not used: Vidvox/hap-in-avfoundation (multi-license file with YCoCg/EA
sections; our own sample-cursor + hap.c path makes it unnecessary).

## Apple frameworks

Metal, MetalKit (optional), AVFoundation, VideoToolbox, CoreVideo,
CoreMedia, CoreAudio/AVFAudio, CoreMIDI, Network, Security, ServiceManagement,
IOKit, ImageIO, CoreGraphics, AppKit, WebKit. System frameworks are the
platform; the GPL's system-library exception covers linking against them.

## Web (build-time; only the Svelte runtime ships in the bundle)

| Package | Version | License | GPLv3-compatible | Use |
|---|---|---|---|---|
| svelte | 5.61.1 (2026-12-15) | MIT | yes | UI framework (runtime ships) |
| @sveltejs/vite-plugin-svelte | 7.3.3 (2026-12-03) | MIT | yes | build |
| vite | 8.4.4 (2026-12-15) | MIT | yes | build/dev server |
| vitest | 5.1.2 (2026-11-25) | MIT | yes | tests |
| svelte-check | 4.8.2 (2026-12-21) | MIT | yes | type checking and Svelte diagnostics (`npm run check`) |
| @playwright/test | 1.66.0 (2026-12-10) | Apache-2.0 | yes | end-to-end tests (CI) |
| typescript | 6.0.3 (2026-04-16) | Apache-2.0 | yes | type checking (svelte-check) |

TypeScript stays on 6.0.3, the last 6.x release (2026-04-16), while npm's `latest` is 7.1.2 (2026-12-17).
`svelte-check` 4.8.2 accepts it (peer range `^5.0.0 || ^6.0.0 || ^7.1.0`), but only with
`@sveltejs/ts-content-mapper` as an extra dev dependency, and calls that support experimental (B247).

Rejected alternative: preact 11.0.1 + @preact/signals 2.11.3 (MIT) — see
ADR-0012.

## CI (GitHub Actions; nothing of them ships)

`.github/workflows/ci.yml` names each action by its full commit, with the release in a comment beside it: a tag can
be moved to other code, a commit cannot. On 2026-12-08 each of these commits was where the action's major tag and its
latest release pointed, so pinning changed nothing that runs. To update one: take the commit of the new release
(`gh api repos/actions/<name>/commits/<tag> --jq .sha`), change every line that names the action and its comment, and
the row here.

| Action | Version / commit | License | Use |
|---|---|---|---|
| actions/checkout | v7.0.1 = `3d3c42e` (2026-07-20) | MIT | every job: the checkout |
| actions/setup-node | v7.2.0 = `8fccf15` (2026-12-02) | MIT | web and e2e jobs: Node |
| actions/cache | v6.1.0 = `55cc834` (2026-06-26) | MIT | e2e job: the debug build and the Playwright browser between runs |
| actions/upload-artifact | v7.0.2 = `cf430e0` (2026-10-07) | MIT | e2e job: the report of a failed run |

## Fonts (shipped with the web UI)

| Font | Version / source | License | GPLv3-compatible | Use |
|---|---|---|---|---|
| Atkinson Hyperlegible Next | font version 2.001 (`head`/`name` tables; 2.66 is the WOFF2 header of the file), `fonts/webfonts/AtkinsonHyperlegibleNext[wght].woff2` of `googlefonts/atkinson-hyperlegible-next`, byte-identical to its HEAD `7925f50` (2025-02-21) on 2026-11-17 (fetched 2026-10-25); the repository is archived (read-only) on GitHub, seen 2026-12-08 | SIL OFL 1.1 (`web/public/fonts/OFL-Next.txt`; "Atkinson" and "Hyperlegible" are reserved names) | yes (font files ship unmodified next to the code) | UI text |
| Atkinson Hyperlegible Mono | font version 2.001 (`head`/`name` tables; 2.66 is the WOFF2 header of the file), `fonts/webfonts/AtkinsonHyperlegibleMono[wght].woff2` of `googlefonts/atkinson-hyperlegible-next-mono`, byte-identical to its HEAD `154d503` (2024-11-20) on 2026-11-17 (fetched 2026-10-25); the repository is archived (read-only) on GitHub, seen 2026-12-08 | SIL OFL 1.1 (`web/public/fonts/OFL-Mono.txt`) | yes | values, addresses, timecode |

## Protocols and specifications with conditions

| Protocol | Spec | Conditions |
|---|---|---|
| Art-Net 4 | Artistic Licence, protocol version 14 (document revision to be cited from the PDF at Phase 1) | royalty-free subject to conditions: credit "Art-Net™ Designed by and Copyright Artistic Licence Engineering Ltd" in the product; OEM code registration (free) for `ArtPollReply` — 0xFFFF until registered |
| sACN | ANSI E1.31-2025 (supersedes E1.31-2018), ESTA TSP, free download under EULA | none for implementers |
| CITP / MSEX | CITP spec (MSEX 1.0–1.2); canonical host unclear in 2026, spec mirrored by Capture/third parties | "open for anyone, free of charge" (Capture) |
| GDTF | GDTF 1.2 = DIN SPEC 15800:2022; `mvrdevelopment/spec` on GitHub | open specification |
| OSC 1.0 | opensoundcontrol.org | open |
| LTC (SMPTE 12M), MTC (MIDI 1.0 spec) | standards | implementation from the public descriptions; no code copied |

## Explicitly excluded from the server

FFmpeg (any form), Vapor/Hummingbird/any web framework, game engines,
creative-coding frameworks, NDI SDK, Blackmagic DeckLink SDK (plugins only,
ADR-0016), NotchLC SDK (proprietary; no public spec — verified 2026-10-22).
