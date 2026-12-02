// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import Synchronization

/// B283: a thread that notices when the frame loop or the control queue stops moving. A stuck loop leaves the last frame
/// on the projectors while `/healthz` (its own queue) still answers and launchd only reacts to an exit. It logs a stall at
/// 2 s and every 10 s after, and once when the loop moves again; it ends the process (`abort()`, so launchd starts the
/// engine again and a crash report holds every thread's stack) only after `exitAfter` seconds, which is off unless
/// settings.json sets `watchdog.exitAfterSeconds` (or System › Watchdog, `watchdog.set`, which applies at once). A loop whose beat is nil is not watched at that look (the frame loop
/// before its first tick and while its drivers change), and time the watchdog did not observe itself (a look later than
/// one period: a debugger, SIGSTOP, a starved thread) does not count as stall time.
final class Watchdog: @unchecked Sendable {
    static let firstWarning = 2.0
    static let warningEvery = 10.0

    enum Verdict: Equatable {
        case fine
        case warn(Double)  // the stall's age, s
        case recovered(Double)  // after a stall that was warned about
        case exit(Double)
    }

    /// One watched loop: its counter as last seen and since when it stood still. Pure: tests drive it with any clock.
    struct Watch {
        var beat: UInt64?
        var since = 0.0
        var nextWarning = Watchdog.firstWarning

        mutating func look(beat: UInt64?, armed: Bool, now: Double, exitAfter: Double?) -> Verdict {
            let armed = armed && beat != nil
            guard armed, beat == self.beat else {
                let (age, warned) = (now - since, nextWarning > Watchdog.firstWarning)
                (self.beat, since, nextWarning) = (armed ? beat : nil, now, Watchdog.firstWarning)
                return armed && warned ? .recovered(age) : .fine
            }
            let age = now - since
            if let exitAfter, age >= exitAfter { return .exit(age) }
            guard age >= nextWarning else { return .fine }
            nextWarning += Watchdog.warningEvery
            return .warn(age)
        }
    }

    private let loops: [(name: String, beat: () -> UInt64?)]
    private var watches: [Watch]
    private var lastPoll: Double?
    /// Read at every look, so `watchdog.set` applies at once.
    private let exitAfter: () -> Double?
    private let armed: () -> Bool
    private let logger: Logger
    private let period: Double
    /// Per loop, the start of the line written straight to stderr and appended to the log file before the exit, made here:
    /// at the exit the log sink (a lock and a blocking write) may be what is stuck, and nothing there may allocate.
    private let exitPrefixes: [[UInt8]]
    /// The log file's path as a C string, opened at the exit with `O_APPEND` (so after a rotation the line still lands in
    /// the current file), nil without one.
    private let logPath: [CChar]?
    private let exit: (String) -> Void

    /// `loops`: a name and a counter that moves while the loop runs (nil: not watched now). `armed` false (the engine
    /// stops) ends the thread. `period`: between looks (tests shorten it).
    init(
        loops: [(name: String, beat: () -> UInt64?)], exitAfter: @escaping () -> Double?, armed: @escaping () -> Bool, logger: Logger, logFile: URL? = nil,
        period: Double = 0.5, exit: @escaping (String) -> Void = { _ in abort() }
    ) {
        logPath = logFile.map { Array($0.path.utf8CString) }
        self.loops = loops
        watches = Array(repeating: Watch(), count: loops.count)
        self.exitAfter = exitAfter
        self.armed = armed
        self.logger = logger
        self.period = period
        exitPrefixes = loops.map { Array("fanousd watchdog: the \($0.name) has not moved for ".utf8) }
        self.exit = exit
    }

    /// One look at every loop at `now` (seconds of an uptime clock that stands still while the Mac sleeps). The
    /// watchdog's thread only; tests call it with their own clock.
    func poll(now: Double) {
        // Time not observed (beyond one period since the last look) is moved out of every count rather than resetting it: a
        // 60 s process pause is no stall, and a look 0.8 s late keeps a 20 s stall and its warning series. The cost: a
        // stall that spans a pause is reported that much later.
        if let lastPoll {
            let unobserved = max(0, now - lastPoll - period)
            for i in watches.indices { watches[i].since += unobserved }
        }
        lastPoll = now
        let armed = armed()
        let exitAfter = exitAfter()
        for i in loops.indices {
            let name = loops[i].name
            switch watches[i].look(beat: loops[i].beat(), armed: armed, now: now, exitAfter: exitAfter) {
            case .fine: break
            case .warn(let age):
                logger.warning("watchdog: the \(name) has not moved for \(String(format: "%.1f", age)) s", metadata: ["exitAfter": "\(exitAfter.map { "\($0) s" } ?? "off")"])
            case .recovered(let age): logger.warning("watchdog: the \(name) moves again after \(String(format: "%.1f", age)) s")
            case .exit(let age):
                Self.writeExitLine(exitPrefixes[i], seconds: Int(min(age, 1e9)), logPath: logPath)
                exit(name)
            }
        }
    }

    /// `prefix`, the stall's age in whole seconds and " s: abort" as one line on stderr and appended to the log file, composed in a temporary
    /// buffer (on the stack at this size): no lock, no heap.
    private static func writeExitLine(_ prefix: [UInt8], seconds: Int, logPath: [CChar]?) {
        let suffix: StaticString = " s: abort\n"
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: prefix.count + 20 + suffix.utf8CodeUnitCount) { line in
            var count = 0
            for byte in prefix { line[count] = byte; count += 1 }
            var digits = 1, rest = max(0, seconds) / 10
            while rest > 0 { digits += 1; rest /= 10 }
            rest = max(0, seconds)
            for k in stride(from: count + digits - 1, through: count, by: -1) { line[k] = UInt8(48 + rest % 10); rest /= 10 }
            count += digits
            for k in 0..<suffix.utf8CodeUnitCount { line[count] = suffix.utf8Start[k]; count += 1 }
            _ = write(2, line.baseAddress, count)
            logPath?.withUnsafeBufferPointer { path in
                let fd = open(path.baseAddress!, O_WRONLY | O_APPEND)
                if fd >= 0 {
                    _ = write(fd, line.baseAddress, count)
                    close(fd)
                }
            }
        }
    }

    func start() {
        let thread = Thread { [self] in
            while armed() {
                poll(now: ProcessInfo.processInfo.systemUptime)
                Thread.sleep(forTimeInterval: period)
            }
        }
        thread.name = "org.fanous.watchdog"
        thread.qualityOfService = .userInteractive  // a load that starves the compositor must not starve its watchdog
        thread.start()
    }

    /// A counter that moves while `queue` runs blocks: each call posts one block when the last one has run, and returns
    /// how many have run. A queue that is stuck keeps it still; an idle one runs each block at once.
    static func beat(of queue: DispatchQueue) -> () -> UInt64 {
        final class Count: Sendable { let value = Atomic<UInt64>(0) }  // blocks run × 2, +1 while one is posted
        let count = Count()
        return {
            let now = count.value.load(ordering: .relaxed)
            if now & 1 == 0, count.value.compareExchange(expected: now, desired: now + 1, ordering: .relaxed).exchanged {
                queue.async { count.value.wrappingAdd(1, ordering: .relaxed) }
            }
            return now >> 1
        }
    }
}

extension Watchdog {
    /// The exit bounds `watchdog.set` and settings.json accept, seconds.
    static let exitBounds = 5.0...3600.0
}

/// settings.json `watchdog` (B283).
public struct WatchdogSettings: Codable, Sendable, Equatable {
    /// After how many seconds of a stall the watchdog ends the engine so launchd starts it again; nil = never (the default).
    public var exitAfterSeconds: Double?
}
