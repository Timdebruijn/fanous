<!-- SPDX-License-Identifier: GPL-3.0-only -->
<!-- Copyright (c) 2026 Tim de Bruijn -->
<!-- Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md -->

# Release checklist

Everything a Fanous release needs, in order. "Owner" steps need Tim's
accounts, hardware or signature; the rest is scripted. The checklist is the
Phase 8 deliverable of `DESIGN.md` §19; v1.0 ships when every box is ticked.

## 1. Code is green

- [ ] `scripts/test.sh` (engine tests bind port 0 since B153, so a running
      `fanousd` no longer has to be stopped). Tests run in parallel and wait with a deadline,
      so a loaded Mac makes the run slower, not red, in the loads tested (load
      average up to ~100); negative checks keep fixed windows (B67)
- [ ] `scripts/check-mallocs.sh`: 0 allocations for the tick's own work, with no
      GPU encoding (DESIGN §4.6), in a release build. `fanous-bench` reports the
      GPU path's count per tick: 4 at the minimum, all Metal's own (B105). Also
      required before merging a PR that touches the compositor path (B89)
- [x] `FANOUS_NET_TESTS=1 scripts/test.sh --filter CITPServerTests` on a Mac
      whose firewall allows the test runner's outgoing UDP (the CITP beacon)
- [ ] `scripts/check-generated.sh`, `scripts/core-purity.sh`,
      `scripts/license-headers.sh`
- [ ] `cd web && npm test && npm run check && npm run build`
- [ ] `docs/BACKLOG.md` has a row for every known limitation; nothing is
      silently missing

## 2. Version

- [ ] `FanousVersion.string` in `Sources/FanousCore/Attribution.swift`
      (semver; `-rc.N` for candidates). The bundle, About window, `/healthz`,
      `caps.version` and CITP `SInf` read it.
- [ ] `CHANGELOG.md` entry with the date
- [ ] tag `v<version>` on `main` after the commit that bumps it

## 3. Measurements (per release, per machine)

- [ ] `scripts/bench.sh sweep` and `scripts/bench.sh phase3` on every
      available machine → `docs/benchmarks/<chip>-…-<date>.md/.json` and the
      tier table in `docs/benchmarks/README.md`; `docs/hardware.md` lists the
      chips verified (OPEN-6: owner verifies per generation)
- [x] `scripts/soak.sh 8` on the reference machine → `docs/benchmarks/soak-<date>.md`
      says PASS: no missed frames outside the restart windows, memory flat,
      every `kill -9` → `/healthz` under 3 s (DESIGN §2.3); late presents are
      warnings. Done for 1.0.0-rc.1 with the test agent
      (`soak-2026-10-24-0928.md`); repeat with the installed notarized agent
      (`LABEL=org.fanous.engine`) before the final release
- [ ] a second display plugged and unplugged during the soak once a Mac with
      one is available (B34)

## 4. Console interop (owner, B40)

With Fanous and the console software on one subnet (Little Snitch: allow
`fanousd` incoming UDP 6454/5568/8000 and outgoing UDP to
224.0.0.180/239.224.0.180:4809):

- [ ] grandMA3 onPC, ChamSys MagicQ PC, ETC Eos Nomad: GDTF import
      (`Patch › Export GDTF`), DMX end to end (intensity, folder/file, play
      mode). CITP on MagicQ PC only (the grandMA3 and Eos manuals document none, see
      `feature-gaps.md` §0): Fanous appears as a media server, thumbnails show,
      the canvas stream plays
- [ ] packet captures of what the consoles send go to
      `Tests/Fixtures/captures/` with provenance in its `README.md`
- [ ] Art-Net OEM code registered with Artistic Licence and set in
      `ArtPollReply` (OPEN-25; 0xFFFF until then)

## 5. Build and notarize (owner: Developer ID)

- [ ] `CODESIGN_IDENTITY="Developer ID Application: <name> (<team>)" scripts/bundle.sh`
      — hardened runtime, `scripts/entitlements.plist` (microphone for LTC,
      camera for capture devices), usage strings and `NSBonjourServices` in
      `Info.plist`, timestamped. Stop an engine that runs from `dist/Fanous.app` first
      (`Engine › Stop Engine…`): the script removes that bundle before it assembles the new one.
      Done for 1.0.0-rc.1 on 2026-11-02 (B50); repeat per release
- [ ] `xcrun notarytool store-credentials fanous --apple-id … --team-id … --password <app-specific>` once, then
      `NOTARY_PROFILE=fanous scripts/notarize.sh` → `dist/Fanous-<version>.dmg`, signed with the app's Developer ID,
      notarized and stapled; the script ends with `spctl --assess --type execute` on the app and
      `spctl --assess --type open --context context:primary-signature` on the dmg, both `accepted`,
      `source=Notarized Developer ID`
      (the app-specific password: account.apple.com › Sign-In and Security › App-Specific Passwords).
      Done for 1.0.0-rc.1 on 2026-11-02: zip and dmg accepted, stapled, Gatekeeper: Notarized
      Developer ID for the app (B50, PR #182); repeat per release. The rc.1 and rc.2 dmgs themselves were not signed
      (measured 2026-11-03: `codesign -dv` "not signed at all", the dmg check "rejected, source=no usable signature",
      `syspolicy_check distribution` flagged the dmg, the app inside passed); the script signs it since PR #234.
      Done again for 1.0.0-rc.2 on 2026-11-03 from main 845948f: zip and signed dmg accepted, both stapled, both
      `spctl` checks `accepted`, `source=Notarized Developer ID`, `syspolicy_check distribution` passes the dmg.
      Done again for 1.0.0-rc.3 on 2026-11-03 from main 07ac24b (the built tree, 661c4b7): zip and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`,
      `syspolicy_check distribution` passes the dmg. The notarytool profile had to be stored again first.
      Done again for 1.0.0-rc.4 on 2026-11-05 from main 178eae5 (the built tree, ff3bb2e8): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`. The notarytool
      profile had vanished again and was stored again first.
      Done again for 1.0.0-rc.5 on 2026-11-06 from main fffe74c (the built tree, c8367c7): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; the notarytool
      profile was still there this time.
      Done again for 1.0.0-rc.6 on 2026-11-16 from main 6adbc5c (the built tree, 7498358): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`. The notarytool
      profile had vanished again and was stored again first.
      Done again for 1.0.0-rc.7 on 2026-11-16 from main 4b5906f (the built tree, 48c681e): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; the notarytool
      profile stored that morning was still there.
      Done again for 1.0.0-rc.8 on 2026-11-16 from main 40400ef (the built tree, beff65c): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`.
      Done again for 1.0.0-rc.9 on 2026-11-16 from main e99c648 (the built tree, d26c44e): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`.
      Done again for 1.0.0-rc.10 on 2026-11-16 from main 8531e6c (the built tree, 5583eeb): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; the engine ran
      from `dist/Fanous.app` and was stopped for the bundle step.
      Done again for 1.0.0-rc.11 on 2026-11-17 from main 3471202 (the built tree, 2e311ba): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.12 on 2026-11-17 from main 5b0bf6a (the built tree, f962d3e): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.13 on 2026-11-17 from main 53387a2 (the built tree, cf5dd66): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.14 on 2026-11-17 from main bcdb5f3 (the built tree, b423501): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.15 on 2026-11-18 from main 074d960 (the built tree, 712554e): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; the owner stopped
      the engine before the bundle was built.
      Done again for 1.0.0-rc.16 on 2026-11-21 from main dddebc3 (the built tree, 7451d8b): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.17 on 2026-11-23 from main f32b202 (the built tree, 75a3751): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.18 on 2026-11-24 from main 62ba63d (the built tree, 068525c): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built.
      Done again for 1.0.0-rc.19 on 2026-11-25 from main 59c1f2e (the built tree, 037fc42): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; the engine
      service was not loaded when the bundle was built.
      Done again for 1.0.0-rc.20 on 2026-12-02 from main 4685ab3 (the built tree, 573e239): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built, and it was built in a worktree of its own, not in the checkout that
      holds the installed app.
      Done again for 1.0.0-rc.21 on 2026-12-07 from main f659dad (the built tree, 6048f0f): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; built in a
      worktree of its own again; whether the installed engine was running at the time was not checked.
      Done again for 1.0.0-rc.22 on 2026-12-09 from main 30285c7 (the built tree, 25a676d), the first built
      for macOS 26 (ADR-0023): app and signed dmg accepted, both stapled, both `spctl` checks `accepted`,
      `source=Notarized Developer ID`; no engine was running when the bundle was built, and it was built in a
      worktree of its own.
      Done again for 1.0.0-rc.23 on 2026-12-16 from main 2cd97f1 (the built tree, bbba950), the first built
      on macOS 27.3 with Xcode 27.3: app and signed dmg accepted, both stapled, both `spctl` checks
      `accepted`, `source=Notarized Developer ID`; no engine was running when the bundle was built, and it
      was built in a worktree of its own.
      Done again for 1.0.0-rc.24 on 2026-12-23 from main cbf3480 (the built tree, 8ea4d76): app and signed dmg
      accepted, both stapled, both `spctl` checks `accepted`, `source=Notarized Developer ID`; no engine was
      running when the bundle was built, and it was built in a worktree of its own.
- [ ] `shasum -a 256 dist/Fanous-<version>.dmg` goes into the release notes
- [ ] only on a developer Mac that ran ad-hoc builds: the first Developer ID open re-registers the agent (B50), and
      the old Screen Recording switch stays on while the engine reads `denied` after the signature change:
      `tccutil reset ScreenCapture org.fanous.app`, ask again, switch the fresh row on, restart the engine
      (measured 2026-11-02: `granted` after the restart)

## 6. Clean-account install test (owner)

On a fresh macOS user account (or a fresh Mac) with the notarized dmg:

- [ ] drag to Applications, first launch opens without a Gatekeeper warning
- [ ] "Allow in the Background" appears once; after approval `fanousd` runs
      (`launchctl print gui/$(id -u)/org.fanous.engine`) and the UI loads
- [ ] the Local Network prompt appears on first Art-Net/sACN receive and the
      microphone prompt when an LTC input is chosen; both attributed to Fanous
- [ ] `kill -9` of the engine: outputs back within 3 s (`scripts/soak.sh 0.1`)
- [ ] the readiness probes read on the macOS release the notes name (B38): on the clean account, Show Mode's checks
      (`docs/user/reference/readiness.md`) answer for Spotlight (`mdutil -s`), Time Machine (`tmutil status`), display
      sleep (`pmset -g`), none "unknown" (an "unknown" from one of these three tools is a failure: the output format changed);
      automatic updates (a preference read, no tool) may read "unknown" when the key `AutomaticallyInstallMacOSUpdates` was
      never set on the fresh account: note it; the build's output format is pinned to that release, and a newer macOS is
      rechecked here before the notes claim it
- [ ] an iPad on the same network reaches `https://<mac>.local:8443`, accepts
      the certificate once (fingerprint under System › Network), WebCodecs
      preview plays (B46: done once on 2026-10-26, repeat per release)
- [ ] Quit the app with the engine running: "Quit Fanous?" appears as a sheet;
      Return (Keep Engine Running) quits and the engine keeps running; Cancel
      keeps the app; Stop Engine and Quit removes the service (outputs black);
      "Don't ask again" with Keep skips the question next time; with the
      engine stopped the app quits without asking
- [ ] `Engine › Stop Engine…` removes the service; the next launch installs
      it again

## 7. Legal and naming (owner)

- [x] remove `docs/BRIEF.md` (DESIGN §17): removed from the repository and its whole history on 2026-10-26, before the first push; kept outside the repo by the owner
- [x] employment contract checked by the owner: Fanous is his own project
      (2026-10-26)
- [x] owner checked the name "Fanous" in TMview/BOIP (2026-10-26)
- [ ] lawyer review of `docs/licensing/PLUGIN-EXCEPTION.md`, `CLA.md`,
      `ATTRIBUTION.md` (all marked DRAFT until then); not needed to make the
      repository public, needed before the first external pull request is
      merged (README and CONTRIBUTING say pull requests are not accepted yet)
- [ ] trademark search for "Fanous" (OPEN-21); `TRADEMARKS.md` final.
      The project was called Lanthorn until 2026-10-25 and was renamed
      because of collisions found in a web survey (Lanthorn.ai claims the mark,
      USPTO serial 99907978 "LANTHORN", the GPL Android player
      `hrmasss/lanthorn`). Web check of "Fanous" on 2026-10-25 (not a legal
      search): no software, media server or live mark; one cancelled US mark
      for jewelry (FANOUS JEWELERS, filed 2002, cancelled). The word is the
      Egyptian decorative lantern (fanous), also used for Ramadan. EUIPO and
      the Benelux register still to check
- [x] positioning (`docs/marketing/positioning.md`; the README has no "Why another media server" section any more, 2026-10-26): the survey found no open-source media server with DMX
      fixtures + GDTF + CITP + timecode chase together; closest are
      OpenVideoServer (Apache-2.0, Debian/Windows, 2026) and ossia score; the
      free Katrin Media Server (Logvinov, Mac, last release 2013, closed
      source) is the historical precedent, named in `positioning.md`
- [x] `docs/licensing/DEPENDENCIES.md` and `THIRD-PARTY-NOTICES.md` match
      `Package.resolved` and `web/package-lock.json` (checked 2026-10-26; the app
      bundle now carries the license texts in `Resources/licenses/`)
- [ ] cla-assistant enabled on the public repository

## 8. Docs

- [x] `README.md` install paragraph points at the dmg and `docs/user/`. Done 2026-11-03 with 1.0.0-rc.2: README
      "Download or build" and getting-started point at the Releases page, not at one version
- [ ] `docs/user/*` read through against the build (button labels, paths). The guide was rewritten
      against main with every picture from a running engine on 2026-11-05 (PRs #298–#306); the
      read-through of the next candidate is still this box
- [ ] `docs/DESIGN.md`: every phase has its "as built" notes; `[OPEN-n]`
      rows are decided, resolved or marked v1.x; §19 scope guard lists the
      v1.x candidates
- [ ] `docs/BACKLOG.md`: rows that shipped are struck through with the date
      and PR, the rest carry a trigger

## 9. Publish

- [ ] GitHub release `v<version>` with the dmg, its SHA-256, the CHANGELOG
      section and the interop/benchmark notes. 1.0.0-rc.2 was published as a pre-release on 2026-11-03 with the
      signed dmg, its SHA-256, a link to the CHANGELOG and what is not tested yet; no interop or benchmark notes
      (no console measured yet). 1.0.0-rc.3 the same way on 2026-11-03; an anonymous download matches the SHA-256 and
      a quarantined copy of the dmg is `accepted`, `source=Notarized Developer ID`. 1.0.0-rc.4 the same way on
      2026-11-05 (no anonymous download checked this time). 1.0.0-rc.5 the same way on 2026-11-06 (no
      anonymous download checked). 1.0.0-rc.6, 1.0.0-rc.7, 1.0.0-rc.8, 1.0.0-rc.9 and 1.0.0-rc.10 the same way
      on 2026-11-16 (no anonymous download checked). 1.0.0-rc.11 and 1.0.0-rc.12 the same way on 2026-11-17 (no
      anonymous download checked; for rc.12 the `swift` job on the release commit failed once on the flaky test
      of B230 and passed on the rerun before publishing). 1.0.0-rc.13 the same way on 2026-11-17 (no anonymous
      download checked; all three jobs on the release commit passed at the first attempt). 1.0.0-rc.14 the same
      way on 2026-11-17 UTC (no anonymous download checked; all three jobs on the release commit passed at the
      first attempt). 1.0.0-rc.15 the same way on 2026-11-18 UTC (no anonymous download checked; all three
      jobs on the release commit passed at the first attempt). 1.0.0-rc.16 the same way on 2026-11-21 UTC (no
      anonymous download checked; all three jobs on the release commit passed at the first attempt).
      1.0.0-rc.17 the same way on 2026-11-23 UTC (no anonymous download checked; all three jobs on the
      release commit passed at the first attempt). 1.0.0-rc.18 the same way on 2026-11-24 UTC (no anonymous
      download checked; all three jobs on the release commit passed at the first attempt). 1.0.0-rc.19 the same
      way on 2026-11-25 UTC (no anonymous download checked); its release commit was published before CI had
      reached it (the day's queue of about 80 runs on one runner): the full suite, the four scripts and the web
      checks had passed locally on the merged tree, and the CI result on main is read afterwards.
      1.0.0-rc.20 the same way on 2026-12-02 UTC (no anonymous download checked; the four jobs on the release
      commit, the thread sanitizer's among them, had passed before it was published). 1.0.0-rc.21 the same
      way on 2026-12-08 UTC (no anonymous download checked; the four jobs on the release commit had passed
      before it was published). 1.0.0-rc.22 the same way on 2026-12-09 UTC (no anonymous download checked;
      the four jobs on the release commit had passed at the first attempt before it was published).
      1.0.0-rc.23 the same way on 2026-12-16 UTC (no anonymous download checked; the four jobs on the release
      commit had passed at the first attempt before it was published). 1.0.0-rc.24 the same way on 2026-12-22
      UTC (no anonymous download checked; the four jobs on the release commit had passed at the first attempt
      before it was published)
- [ ] the release notes name the drawable-loop driver and the macOS 27.0.1
      stall (R17, ADR-0006) so early adopters know why it is the default
