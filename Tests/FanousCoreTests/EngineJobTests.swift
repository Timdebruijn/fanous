// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Testing

/// B282, B183: what the app makes of the engine's launchd job, and what it does at launch.
struct EngineJobTests {
    /// The shape of `launchctl print gui/<uid>/<label>` on macOS 27, cut down; nested blocks carry their own `state`.
    static func print(_ lines: String...) -> String {
        (["gui/501/org.fanous.engine = {", "\tactive count = 1", "\ttype = LaunchAgent"] + lines
            + ["\tendpoints = {", "\t\t\"org.fanous.x\" = {", "\t\t\tstate = active", "\t\t}", "\t}", "}"]).joined(separator: "\n")
    }

    @Test func readsTheJobFromLaunchctl() {
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = running", "\tpid = 4242", "\tlast exit code = (never exited)")) == .running(pid: 4242))
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = not running", "\tlast exit code = 78: EX_CONFIG")) == .notRunning)
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = not running", "\tlast exit code = 0")) == .notRunning)
        #expect(EngineJob(launchctlStatus: 113, output: "") == .notLoaded, "Could not find service")
        // a state this code does not know (spawning), a failed launchctl, output it cannot read: alive, never stopped
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled")) == .unknown)
        #expect(EngineJob(launchctlStatus: 1, output: "") == .unknown)
        #expect(EngineJob(launchctlStatus: 0, output: "") == .unknown)
        // only the job's own lines: a nested pid or state is not the job's
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\t\tpid = 9", "\t\tstate = not running")) == .unknown)
    }

    /// The app registers afresh (and so restarts) only an engine it found dead; a running one is never touched, whether
    /// it answers or not (port 8443 held by another program, B183; still starting; hung).
    @Test func onlyADeadEngineIsRegisteredAfresh() {
        let jobs: [EngineJob] = [.running(pid: 4242), .notRunning, .notLoaded, .unknown]
        #expect(jobs.filter { EngineJob.reRegisters(answers: false, job: $0) } == [.notRunning, .notLoaded])
        #expect(jobs.filter { EngineJob.reRegisters(answers: true, job: $0) }.isEmpty)
    }

    @Test func theMenuSaysWhatRuns() {
        #expect(EngineJob.statusText(version: "1.0.0", job: .unknown) == "Engine 1.0.0 running")
        #expect(EngineJob.statusText(version: nil, job: .running(pid: 4242)) == "Engine running (pid 4242) but not answering on port 8443")
        for job in [EngineJob.notRunning, .notLoaded, .unknown] { #expect(EngineJob.statusText(version: nil, job: job) == "Engine not running") }
    }
}
