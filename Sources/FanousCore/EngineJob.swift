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
    /// know): treated as alive at launch. Only exit 78 counts as "will never start"; other spawn failures read here.
    case unknown

    /// From `launchctl print gui/<uid>/org.fanous.engine`: its exit status (113 = no such service) and output. Only the
    /// job's own lines count (one tab deep); nested blocks have `state = active` lines of their own.
    public init(launchctlStatus status: Int32, output: String) {
        if status == 113 { self = .notLoaded; return }
        guard status == 0 else { self = .unknown; return }
        let lines = output.split(separator: "\n").filter { $0.hasPrefix("\t") && !$0.hasPrefix("\t\t") }
        if let pid = lines.lazy.compactMap({ $0.hasPrefix("\tpid = ") ? Int($0.dropFirst(7)) : nil }).first {
            self = .running(pid: pid)
        } else if lines.contains("\tstate = not running") || lines.contains(where: { $0 == "\tlast exit code = 78" || $0.hasPrefix("\tlast exit code = 78:") }) {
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
        /// Leave it, and say it runs but does not answer (the pid when known).
        case tellRunning(pid: Int?)
        /// Leave it, and say the app cannot tell whether it runs.
        case tellUnknown
    }

    /// Never stops an engine it found alive: a process in launchd's job, or the engine's lock held (`fanousd` holds an
    /// `flock` on `engine.lock` for its whole run), whatever keeps it from answering (port 8443 held by another program, a
    /// slow start, a hang). A job it cannot read with the lock free is left alone at launch and registered afresh on an
    /// explicit Engine › Start Engine, as the user asked.
    public static func action(answers: Bool, job: EngineJob, explicitStart: Bool, lock: EngineLock) -> Action {
        guard !answers else { return .none }
        switch (job, lock) {
        case (.running(let pid), _): return .tellRunning(pid: pid)
        case (_, .held(let pid)): return .tellRunning(pid: pid)
        case (.notRunning, .free), (.notLoaded, .free): return .registerAfresh
        case (.unknown, .free): return explicitStart ? .registerAfresh : .tellUnknown
        }
    }

    /// The first half of the Engine menu's status line; `version` is what `/healthz` answered, nil when it did not.
    public static func statusText(version: String?, job: EngineJob, lock: EngineLock) -> String {
        if let version { return "Engine \(version) running" }
        switch (job, lock) {
        case (.running(let pid), _), (_, .held(let pid?)): return "Engine running (pid \(pid)) but not answering on port 8443"
        case (_, .held(nil)): return "Engine running but not answering on port 8443"
        case (.unknown, .free): return "Engine state unknown"
        case (.notRunning, .free), (.notLoaded, .free): return "Engine not running"
        }
    }
}

/// The engine's single-instance lock (`Application Support/Fanous/engine.lock`), which `fanousd` holds with `flock` from
/// its start to its exit and in which it writes its pid (B282).
public enum EngineLock: Equatable, Sendable {
    case free
    case held(pid: Int?)

    /// Tries the lock without waiting and lets go at once if it got it; never creates or truncates the file. A file that
    /// does not exist is free (no engine ever ran here); one that cannot be opened otherwise counts as held. The lock is
    /// taken for microseconds: an engine starting in exactly that moment exits "already running" and launchd starts it
    /// again 10 s later.
    public static func probe(_ url: URL) -> EngineLock {
        let fd = open(url.path, O_RDONLY)
        guard fd >= 0 else { return errno == ENOENT ? .free : .held(pid: nil) }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            flock(fd, LOCK_UN)
            return .free
        }
        let pid = (try? String(contentsOf: url, encoding: .utf8)).flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        return .held(pid: pid)
    }
}
