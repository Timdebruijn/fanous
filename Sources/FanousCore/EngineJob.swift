// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

/// The engine's launchd job as the app sees it (B282, B183): the app never stops an engine it did not find dead.
public enum EngineJob: Equatable, Sendable {
    case running(pid: Int)
    /// Loaded, no process: `state = not running`, or any state with exit 78 (EX_CONFIG: the agent pinned to an old
    /// binary's signature, B50, which launchd keeps refusing to spawn).
    case notRunning
    /// launchd does not know the job.
    case notLoaded
    /// Anything else (`launchctl` failed, a state such as `spawn scheduled` without exit 78, a format this code does not
    /// know): treated as alive at launch.
    case unknown

    /// From `launchctl print gui/<uid>/org.fanous.engine`: its exit status (113 = no such service) and output. Only the
    /// job's own lines count (one tab deep); nested blocks have `state = active` lines of their own.
    public init(launchctlStatus status: Int32, output: String) {
        if status == 113 { self = .notLoaded; return }
        guard status == 0 else { self = .unknown; return }
        let lines = output.split(separator: "\n").filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") }
        if let pid = lines.lazy.compactMap({ $0.hasPrefix("\tpid = ") ? Int($0.dropFirst(7)) : nil }).first {
            self = .running(pid: pid)
        } else if lines.contains("\tstate = not running") || lines.contains(where: { $0.hasPrefix("\tlast exit code = 78") }) {
            self = .notRunning
        } else {
            self = .unknown
        }
    }

    /// What the app does about an installed service whose `/healthz` did not answer within 10 s.
    public enum Action: Equatable, Sendable {
        case none
        /// Unregister and register again, which starts the engine (and would restart a running one).
        case registerAfresh
        /// Leave it, and say it runs but does not answer.
        case tellRunning(pid: Int)
        /// Leave it, and say the app cannot tell whether it runs.
        case tellUnknown
    }

    /// Never stops an engine it found running (port 8443 held by another program, a slow start, a hang). At launch an
    /// `unknown` job is left alone too; an explicit Engine › Start Engine registers it afresh, as the user asked.
    public static func action(answers: Bool, job: EngineJob, explicitStart: Bool) -> Action {
        guard !answers else { return .none }
        switch job {
        case .running(let pid): return .tellRunning(pid: pid)
        case .notRunning, .notLoaded: return .registerAfresh
        case .unknown: return explicitStart ? .registerAfresh : .tellUnknown
        }
    }

    /// The first half of the Engine menu's status line; `version` is what `/healthz` answered, nil when it did not.
    public static func statusText(version: String?, job: EngineJob) -> String {
        if let version { return "Engine \(version) running" }
        if case .running(let pid) = job { return "Engine running (pid \(pid)) but not answering on port 8443" }
        return "Engine not running"
    }
}
