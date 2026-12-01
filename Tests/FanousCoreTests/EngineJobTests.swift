// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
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
        // a pinned agent (B50) that KeepAlive keeps retrying reads as dead whatever the state line says between attempts
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled", "\truns = 14", "\tlast exit code = 78: EX_CONFIG")) == .notRunning)
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled", "\tlast exit code = 1")) == .unknown)
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled", "\tlast exit code = 78")) == .notRunning, "78 at the end of the line")
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled", "\tlast exit code = 784: ?")) == .unknown, "the whole token, not a prefix")
        // a state this code does not know (spawning), a failed launchctl, output it cannot read: alive, never stopped
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\tstate = spawn scheduled")) == .unknown)
        #expect(EngineJob(launchctlStatus: 1, output: "") == .unknown)
        #expect(EngineJob(launchctlStatus: 0, output: "") == .unknown)
        // only the job's own lines: a nested pid or state is not the job's
        #expect(EngineJob(launchctlStatus: 0, output: Self.print("\t\tpid = 9", "\t\tstate = not running")) == .unknown)
    }

    /// The app registers afresh (and so restarts) only an engine it found dead: no process in launchd's job and the
    /// engine's lock free. A running one is never touched, whether it answers or not (port 8443 held by another program,
    /// B183; still starting; hung). A job it cannot read with the lock free is left alone at launch, with a word, and
    /// registered afresh on an explicit Engine › Start Engine. Every combination, for both entry points.
    @Test func onlyADeadEngineIsRegisteredAfresh() {
        let jobs: [EngineJob] = [.running(pid: 4242), .notRunning, .notLoaded, .unknown]
        func actions(_ lock: EngineLock, explicit: Bool) -> [EngineJob.Action] { jobs.map { EngineJob.action(answers: false, job: $0, explicitStart: explicit, lock: lock) } }
        #expect(actions(.free, explicit: false) == [.tellRunning(pid: 4242), .registerAfresh, .registerAfresh, .tellUnknown])
        #expect(actions(.free, explicit: true) == [.tellRunning(pid: 4242), .registerAfresh, .registerAfresh, .registerAfresh])
        for explicit in [false, true] {
            #expect(actions(.held(pid: 77), explicit: explicit) == [.tellRunning(pid: 4242), .tellRunning(pid: 77), .tellRunning(pid: 77), .tellRunning(pid: 77)])
            #expect(actions(.held(pid: nil), explicit: explicit) == [.tellRunning(pid: 4242), .tellRunning(pid: nil), .tellRunning(pid: nil), .tellRunning(pid: nil)])
            for lock in [EngineLock.free, .held(pid: 77)] {
                #expect(jobs.allSatisfy { EngineJob.action(answers: true, job: $0, explicitStart: explicit, lock: lock) == .none })
            }
        }
    }

    @Test func theMenuSaysWhatRuns() {
        #expect(EngineJob.statusText(version: "1.0.0", job: .unknown, lock: .free) == "Engine 1.0.0 running")
        #expect(EngineJob.statusText(version: nil, job: .running(pid: 4242), lock: .free) == "Engine running (pid 4242) but not answering on port 8443")
        #expect(EngineJob.statusText(version: nil, job: .unknown, lock: .held(pid: 77)) == "Engine running (pid 77) but not answering on port 8443")
        #expect(EngineJob.statusText(version: nil, job: .unknown, lock: .held(pid: nil)) == "Engine running but not answering on port 8443")
        #expect(EngineJob.statusText(version: nil, job: .unknown, lock: .free) == "Engine state unknown")
        for job in [EngineJob.notRunning, .notLoaded] { #expect(EngineJob.statusText(version: nil, job: job, lock: .free) == "Engine not running") }
    }

    /// The probe on a temporary file, never the real `engine.lock`: free when nobody holds it (and it lets go again),
    /// held with the pid written in it while another descriptor holds the `flock` as `fanousd` does, free when missing.
    @Test func theLockProbeSeesAHeldLock() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "engine-lock-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(EngineLock.probe(url) == .free, "no file: no engine ever ran")
        #expect(!FileManager.default.fileExists(atPath: url.path), "the probe creates nothing")
        try Data("4242\n".utf8).write(to: url)
        #expect(EngineLock.probe(url) == .free)
        #expect(EngineLock.probe(url) == .free, "the first probe let go")
        let fd = open(url.path, O_RDWR)
        try #require(fd >= 0)
        defer { close(fd) }
        try #require(flock(fd, LOCK_EX | LOCK_NB) == 0)
        #expect(EngineLock.probe(url) == .held(pid: 4242))
        #expect(try String(contentsOf: url, encoding: .utf8) == "4242\n", "nor truncates it")
        flock(fd, LOCK_UN)
        #expect(EngineLock.probe(url) == .free)
    }
}
