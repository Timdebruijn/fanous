// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// B283: the watchdog on a counter the test moves or stalls, with the test's clock; no sleeps, no real loop.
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
            loops: [("frame loop", { state.beat.load(ordering: .relaxed) }), ("control queue", { 7 })], exitAfter: 5, armed: { true },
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
        let beat = Mutex<UInt64?>(7)
        let exits = Mutex<[String]>([])
        let lines = HTTPSServerLogTests.Lines()
        lazy var watchdog = Watchdog(
            loops: [("frame loop", { self.beat.withLock { $0 } })], exitAfter: 5, armed: { true },
            logger: Logger(label: "test") { [lines] _ in HTTPSServerLogTests.Capture(lines: lines) },
            exit: { name in self.exits.withLock { $0.append(name) } })
        var said: [String] { lines.all.withLock { $0 } }
    }

    /// A debugger pause or SIGSTOP of the whole process: the watchdog did not run either, so the span counts for nothing.
    @Test func aGapInTheWatchdogsOwnLooksIsNoStall() {
        let rig = Rig()
        rig.watchdog.poll(now: 10)
        rig.watchdog.poll(now: 10.5)
        rig.watchdog.poll(now: 70.5)  // 60 s without a look
        #expect(rig.said.isEmpty && rig.exits.withLock { $0 }.isEmpty, "\(rig.said)")
        rig.watchdog.poll(now: 71)
        rig.watchdog.poll(now: 71.5)
        #expect(rig.said.isEmpty, "counted from the first look after the gap")
        for t in stride(from: 72.0, through: 75.5, by: 0.5) { rig.watchdog.poll(now: t) }
        #expect(rig.exits.withLock { $0 } == ["frame loop"], "a stall after the gap still counts: 5 s from 70.5")
    }

    /// The frame loop before its first tick, and while the coordinator stops and starts its drivers (nil), is not
    /// watched; after a change the new drawable loop's first tick may take one period plus `nextDrawable()`'s 1 s.
    @Test func noFirstTickAndADriverChangeAreNoStall() {
        let rig = Rig()
        rig.beat.withLock { $0 = nil }  // no tick yet: start-up takes 30 s
        for t in stride(from: 10.0, through: 40, by: 0.5) { rig.watchdog.poll(now: t) }
        var t = 40.5
        func run(_ seconds: Double, moving: Bool) {
            let end = t + seconds
            while t < end {
                if moving { rig.beat.withLock { $0 = ($0 ?? 0) + 1 } }
                rig.watchdog.poll(now: t)
                t += 0.5
            }
        }
        rig.beat.withLock { $0 = 1 }
        run(10, moving: true)
        rig.beat.withLock { $0 = nil }  // a rebind with the master asleep: 8 s of driver changes
        run(8, moving: false)
        rig.beat.withLock { $0 = 100 }  // the change ended; the new loop's first tick 1.5 s later
        run(1.5, moving: false)
        run(10, moving: true)
        #expect(rig.said.isEmpty && rig.exits.withLock { $0 }.isEmpty, "\(rig.said)")
    }

    /// The thread itself looks, with a short period, until it is disarmed.
    @Test func theThreadLooksUntilDisarmed() async {
        final class State: @unchecked Sendable {
            let looks = Atomic<Int>(0)
            let armed = Atomic<Bool>(true)
        }
        let state = State()
        let watchdog = Watchdog(
            loops: [("frame loop", { UInt64(state.looks.add(1, ordering: .relaxed).newValue) })], exitAfter: nil,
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
