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
        for t in stride(from: 10.0, through: 13, by: 0.5) {
            state.beat.wrappingAdd(1, ordering: .relaxed)
            watchdog.poll(now: t)
        }
        #expect(state.exits.withLock { $0 } == [], "the frame loop moves; the control queue only stands still for 3 s")
        state.beat.wrappingAdd(1, ordering: .relaxed)
        watchdog.poll(now: 15)
        #expect(state.exits.withLock { $0 } == ["control queue"])
        let all = lines.all.withLock { $0 }
        #expect(all.contains { $0.hasPrefix("watchdog: the control queue has not moved for 2.0 s") }, "\(all)")
        #expect(!all.contains { $0.contains("frame loop") }, "\(all)")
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
