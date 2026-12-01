// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

/// The engine's launchd job as the app sees it (B282, B183): the app never stops an engine it did not find dead.
public enum EngineJob: Equatable, Sendable {
    case running(pid: Int)
    /// Loaded, no process: exited (78 = EX_CONFIG, the agent pinned to an old binary's signature, B50) or between restarts.
    case notRunning
    /// launchd does not know the job.
    case notLoaded
    /// `launchctl` could not be read: treated as alive.
    case unknown

    /// From `launchctl print gui/<uid>/org.fanous.engine`: its exit status (113 = no such service) and output. Only the
    /// job's own lines count (one tab deep); nested blocks have `state = active` lines of their own.
    public init(launchctlStatus status: Int32, output: String) {
        if status == 113 { self = .notLoaded; return }
        guard status == 0 else { self = .unknown; return }
        let lines = output.split(separator: "\n").filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") }
        if let pid = lines.lazy.compactMap({ $0.hasPrefix("\tpid = ") ? Int($0.dropFirst(7)) : nil }).first {
            self = .running(pid: pid)
        } else if lines.contains("\tstate = not running") {
            self = .notRunning
        } else {
            self = .unknown  // spawning, or a format this code does not know
        }
    }

    /// Whether the app registers the installed service afresh at launch (which restarts a running engine): only when
    /// `/healthz` did not answer within 10 s and launchd shows no engine process. One that runs is left alone, whatever
    /// keeps it from answering (port 8443 held by another program, a slow start, a hang).
    public static func reRegisters(answers: Bool, job: EngineJob) -> Bool { !answers && (job == .notRunning || job == .notLoaded) }

    /// The first half of the Engine menu's status line; `version` is what `/healthz` answered, nil when it did not.
    public static func statusText(version: String?, job: EngineJob) -> String {
        if let version { return "Engine \(version) running" }
        if case .running(let pid) = job { return "Engine running (pid \(pid)) but not answering on port 8443" }
        return "Engine not running"
    }
}
