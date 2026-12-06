// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// B283: the watchdog on a counter the test moves or stalls, with the test's clock; no sleeps, no real loop.
@Suite(.cleansTempFiles)
struct WatchdogTests {
    typealias Verdict = Watchdog.Verdict

    /// Looks at a counter every 0.5 s from `from` to `to` (test seconds); `moves(t)` says whether it moved by then.
    static func run(_ watch: inout Watchdog.Watch, from: Double, to: Double, exitAfter: Double? = nil, armed: (Double) -> Bool = { _ in true }, moves: (Double) -> Bool) -> [(Double, Verdict)] {
        var beat: UInt64 = 0
        var out: [(Double, Verdict)] = []
        var t = from
        while t <= to {
            if moves(t) { beat += 1 }
            let verdict = watch.look(beat: beat, armed: armed(t), now: t, exitAfter: exitAfter)
            if verdict != .fine { out.append((t, verdict)) }
            t += 0.5
        }
        return out
    }

    @Test func aMovingCounterNeverWarns() {
        var watch = Watchdog.Watch()
        #expect(Self.run(&watch, from: 100, to: 3700) { _ in true }.isEmpty)
        // a sleeping master display: the drawable loop comes round once a second (nextDrawable's 1 s timeout)
        var asleep = Watchdog.Watch()
        #expect(Self.run(&asleep, from: 100, to: 3700) { $0.truncatingRemainder(dividingBy: 1) == 0 }.isEmpty)
        // a reconfigure or a slow tick under 2 s
        var slow = Watchdog.Watch()
        #expect(Self.run(&slow, from: 100, to: 200) { $0 < 150 || $0 >= 151.5 }.isEmpty)
    }

    /// Stalled at 150: a warning at 2 s and every 10 s after, one line when it moves again, then quiet.
    @Test func aStallWarnsAt2sThenEvery10sAndOnceWhenItMovesAgain() {
        var watch = Watchdog.Watch()
        let verdicts = Self.run(&watch, from: 100, to: 200) { $0 <= 150 || $0 >= 175 }
        let expected: [(Double, Verdict)] = [(152, .warn(2)), (162, .warn(12)), (172, .warn(22)), (175, .recovered(25))]
        #expect(verdicts.map(\.0) == expected.map(\.0))
        #expect(verdicts.map(\.1) == expected.map(\.1))
    }

    @Test func theExitComesOnlyWhenSetAndAfterItsBound() {
        var off = Watchdog.Watch()
        #expect(!Self.run(&off, from: 100, to: 1000) { $0 < 150 }.contains { if case .exit = $0.1 { true } else { false } }, "off: warnings only")
        var on = Watchdog.Watch()
        let verdicts = Self.run(&on, from: 100, to: 200, exitAfter: 30) { $0 <= 150 }
        #expect(verdicts.first { if case .exit = $0.1 { true } else { false } }?.0 == 180)
    }

    /// Start-up and stop: a disarmed watch says nothing, and arming starts the count afresh.
    @Test func aDisarmedWatchIsQuietAndStartsAfresh() {
        var watch = Watchdog.Watch()
        // stalled all along; armed only from 150 (the engine's start finished) to 170 (stop began)
        let verdicts = Self.run(&watch, from: 100, to: 300, exitAfter: 30, armed: { $0 >= 150 && $0 < 170 }) { _ in false }
        #expect(verdicts.map(\.0) == [152, 162], "\(verdicts)")
    }

    /// The thread's look: names the loop in the log, and calls the exit with it once past the bound.
    @Test func pollLogsAndEnds() {
        final class State: @unchecked Sendable {
            let beat = Atomic<UInt64>(0)
            let exits = Mutex<[String]>([])
        }
        let state = State()
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let watchdog = Watchdog(
            loops: [("frame loop", { state.beat.load(ordering: .relaxed) }), ("control queue", { 7 })], exitAfter: { 5 }, armed: { true },
            logger: logger, exit: { name in state.exits.withLock { $0.append(name) } })
        for t in stride(from: 10.0, through: 14.5, by: 0.5) {
            state.beat.wrappingAdd(1, ordering: .relaxed)
            watchdog.poll(now: t)
        }
        #expect(state.exits.withLock { $0 } == [], "the frame loop moves; the control queue only stands still for 4.5 s")
        state.beat.wrappingAdd(1, ordering: .relaxed)
        watchdog.poll(now: 15)
        #expect(state.exits.withLock { $0 } == ["control queue"])
        let all = lines.all.withLock { $0 }
        #expect(all.contains { $0.hasPrefix("watchdog: the control queue has not moved for 2.0 s") }, "\(all)")
        #expect(!all.contains { $0.contains("frame loop") }, "\(all)")
    }

    /// A rig of one stalled loop (`beat` stays at 7 unless the test sets it; nil = not watched) with a 5 s exit.
    final class Rig: @unchecked Sendable {
        final class State: Sendable {
            let beat = Mutex<UInt64?>(7)
            let exitAfter = Mutex<Double?>(nil)
            let exits = Mutex<[String]>([])
        }
        let state = State()
        let lines = HTTPSServerLogTests.Lines()
        let watchdog: Watchdog
        var said: [String] { lines.all.withLock { $0 } }

        init(exitAfter: Double? = 5, logFile: URL? = nil) {
            let (state, lines) = (self.state, self.lines)
            state.exitAfter.withLock { $0 = exitAfter }
            watchdog = Watchdog(
                loops: [("frame loop", { state.beat.withLock { $0 } })], exitAfter: { state.exitAfter.withLock { $0 } }, armed: { true },
                logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }, logFile: logFile,
                exit: { name in state.exits.withLock { $0.append(name) } })
        }
    }

    /// A debugger pause or SIGSTOP of the whole process: the watchdog did not run either, so the span counts for nothing;
    /// what it did observe before and after still adds up.
    @Test func aGapInTheWatchdogsOwnLooksIsNoStall() {
        let rig = Rig()
        rig.watchdog.poll(now: 10)
        rig.watchdog.poll(now: 10.5)
        rig.watchdog.poll(now: 70.5)  // 60 s without a look: 0.5 s of it observed (one period)
        rig.watchdog.poll(now: 71)
        #expect(rig.said.isEmpty && rig.state.exits.withLock { $0 }.isEmpty, "\(rig.said)")
        for t in stride(from: 71.5, through: 74, by: 0.5) { rig.watchdog.poll(now: t) }
        #expect(rig.said.count == 1 && rig.state.exits.withLock { $0 }.isEmpty, "2 s observed at 71.5: \(rig.said)")
        rig.watchdog.poll(now: 74.5)
        #expect(rig.state.exits.withLock { $0 } == ["frame loop"], "5 s observed at 74.5")
    }

    /// A starved watchdog thread whose look comes 0.8 s late keeps the stall it saw and its warning series.
    @Test func aLateLookKeepsTheStall() {
        let rig = Rig(exitAfter: nil)
        for t in stride(from: 100.0, through: 120, by: 0.5) { rig.watchdog.poll(now: t) }
        for t in stride(from: 121.3, through: 123, by: 0.5) { rig.watchdog.poll(now: t) }  // 0.8 s late, then on time
        #expect(rig.said.map { $0.prefix(40) } == ["watchdog: the frame loop has not moved f", "watchdog: the frame loop has not moved f", "watchdog: the frame loop has not moved f"], "\(rig.said)")
        #expect(rig.said.last?.hasPrefix("watchdog: the frame loop has not moved for 22.0 s") == true, "\(rig.said)")
    }

    /// The exit line goes to the log file too (stderr is not kept under launchd), appended without the log sink.
    @Test func theExitLineIsAppendedToTheLogFile() throws {
        let log = tempFile("watchdog", ext: "log")
        try Data("earlier line\n".utf8).write(to: log)
        let rig = Rig(logFile: log)
        for t in stride(from: 10.0, through: 15, by: 0.5) { rig.watchdog.poll(now: t) }
        #expect(rig.state.exits.withLock { $0 } == ["frame loop"])
        #expect(try String(contentsOf: log, encoding: .utf8) == "earlier line\nfanousd watchdog: the frame loop has not moved for 5 s: abort\n")
    }

    /// The exit line is composed with no heap (a stalled thread may hold the malloc lock): the stall's age as digits, the
    /// exact bytes, and zero allocations in an optimised build (`scripts/check-mallocs.sh`).
    @Test(.mallocCounter)
    func mallocCounterExitLineAllocatesNothing() throws {
        try requireMallocCounter()
        let log = tempFile("watchdog", ext: "log")
        try Data().write(to: log)
        let path = Array(log.path.utf8CString), prefix = Array("stalled for ".utf8)
        var counts: [Int] = [], expected = ""
        _ = String(describing: Watchdog.self)  // the class's metadata, made once per process (an engine has it long before an exit)
        for seconds in [0, 9, 10, 30, 3600, 1_000_000_000] {
            counts.append(MallocCounter.count { Watchdog.writeExitLine(prefix, seconds: seconds, logPath: path) })
            expected += "stalled for \(seconds) s: abort\n"
        }
        #expect(try Data(contentsOf: log) == Data(expected.utf8))
        print("exit line allocations: \(counts)")
        #if !DEBUG
            #expect(counts == [0, 0, 0, 0, 0, 0])
        #endif
    }

    /// System › Watchdog (`watchdog.set`) applies at once: the bound is read at every look, and the exit line names it.
    @Test func aNewExitBoundAppliesAtTheNextLook() throws {
        let log = tempFile("watchdog", ext: "log")
        try Data().write(to: log)
        let rig = Rig(exitAfter: nil, logFile: log)
        for t in stride(from: 10.0, through: 200, by: 0.5) { rig.watchdog.poll(now: t) }
        #expect(rig.state.exits.withLock { $0 }.isEmpty, "off: 190 s of stall, warnings only")
        rig.state.exitAfter.withLock { $0 = 120 }
        rig.watchdog.poll(now: 200.5)
        #expect(rig.state.exits.withLock { $0 } == ["frame loop"], "set to 120 s during a 190 s stall: the next look ends it")
        #expect(try String(contentsOf: log, encoding: .utf8) == "fanousd watchdog: the frame loop has not moved for 190 s: abort\n", "the stall's age, not the bound")
    }

    /// The frame loop before its first tick, and while the coordinator stops and starts its drivers (nil), is not
    /// watched; after a change the new drawable loop's first tick may take one period plus `nextDrawable()`'s 1 s.
    @Test func noFirstTickAndADriverChangeAreNoStall() {
        let rig = Rig()
        rig.state.beat.withLock { $0 = nil }  // no tick yet: start-up takes 30 s
        for t in stride(from: 10.0, through: 40, by: 0.5) { rig.watchdog.poll(now: t) }
        var t = 40.5
        func run(_ seconds: Double, moving: Bool) {
            let end = t + seconds
            while t < end {
                if moving { rig.state.beat.withLock { $0 = ($0 ?? 0) + 1 } }
                rig.watchdog.poll(now: t)
                t += 0.5
            }
        }
        rig.state.beat.withLock { $0 = 1 }
        run(10, moving: true)
        rig.state.beat.withLock { $0 = nil }  // a rebind with the master asleep: 8 s of driver changes
        run(8, moving: false)
        rig.state.beat.withLock { $0 = 100 }  // the change ended; the new loop's first tick 1.5 s later
        run(1.5, moving: false)
        run(10, moving: true)
        #expect(rig.said.isEmpty && rig.state.exits.withLock { $0 }.isEmpty, "\(rig.said)")
    }

    /// The thread itself looks, with a short period, until it is disarmed.
    @Test func theThreadLooksUntilDisarmed() async {
        final class State: @unchecked Sendable {
            let looks = Atomic<Int>(0)
            let armed = Atomic<Bool>(true)
        }
        let state = State()
        let watchdog = Watchdog(
            loops: [("frame loop", { UInt64(state.looks.add(1, ordering: .relaxed).newValue) })], exitAfter: { nil },
            armed: { state.armed.load(ordering: .relaxed) }, logger: Logger(label: "test"), period: 0.01)
        watchdog.start()
        #expect(await waitUntil { state.looks.load(ordering: .relaxed) >= 3 })
        state.armed.store(false, ordering: .relaxed)
    }

    /// The control queue's beat moves while the queue runs blocks and stands still while one block holds it.
    @Test func theQueueBeatStopsWithItsQueue() async {
        let queue = DispatchQueue(label: "test.watchdog")
        let beat = Watchdog.beat(of: queue)
        #expect(await waitUntil { beat() >= 3 }, "an idle queue runs each block at once")
        let release = DispatchSemaphore(value: 0)
        queue.async { release.wait() }
        // a block posted before the holder may still run; nothing after it can, however long the test looks
        let held = beat()
        var most = held
        for _ in 0..<1000 {
            most = max(most, beat())
            await Task.yield()
        }
        #expect(most <= held + 1, "\(held) → \(most) while the queue was held")
        release.signal()
        #expect(await waitUntil { beat() > most }, "it moves again once the queue runs")
    }
}
