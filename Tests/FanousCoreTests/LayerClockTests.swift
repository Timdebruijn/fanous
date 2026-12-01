// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Testing

@testable import FanousCore

@Suite struct LayerClockTests {
    func run(_ clock: inout LayerClock, ticks: Int, dt: Double = 1.0 / 60, fps: Double = 30, speed: Double = 100, mode: PlayMode, inFrame: Int = 0, outFrame: Int = 999, count: Int = 100) -> [Int?] {
        (0..<ticks).map { _ in clock.advance(dt: dt, fps: fps, speed: speed, mode: mode, inFrame: inFrame, outFrame: outFrame, frameCount: count) }
    }

    @Test func loopsForwardAtNativeRate() {
        var clock = LayerClock()
        let frames = run(&clock, ticks: 240, mode: .loopForward)  // 4 s at 30 fps media = 120 frames → wraps once
        #expect(frames[0] == 0)
        #expect(frames[119] == 59 || frames[119] == 60)
        #expect(frames[239]! < 100)
        #expect(frames.compactMap { $0 }.max()! == 99)
    }

    @Test func speedAndInOutPoints() {
        var clock = LayerClock()
        let frames = run(&clock, ticks: 60, speed: 200, mode: .loopForward, inFrame: 10, outFrame: 19)
        #expect(frames.allSatisfy { (10...19).contains($0!) })
        #expect(frames[59]! >= 10)
        var slow = LayerClock()
        let slowFrames = run(&slow, ticks: 60, speed: 50, mode: .loopForward)
        #expect(slowFrames[59] == 15)
    }

    @Test func onceHoldAndOnceBlack() {
        var hold = LayerClock()
        let held = run(&hold, ticks: 400, mode: .onceHold)
        #expect(held.last! == 99)
        #expect(hold.finished)
        var black = LayerClock()
        let blacked = run(&black, ticks: 400, mode: .onceBlack)
        #expect(blacked.last! == nil)
        #expect(blacked[100]! == 50)
    }

    @Test func reverseAndBounce() {
        var reverse = LayerClock()
        reverse.retrigger(mode: .loopReverse, inFrame: 0, outFrame: 999, frameCount: 100)
        let frames = run(&reverse, ticks: 10, mode: .loopReverse)
        #expect(frames[0] == 99, "the trigger's tick shows the first frame")
        #expect(frames[9]! < 98)
        var bounce = LayerClock()
        let bounced = run(&bounce, ticks: 600, mode: .bounce, count: 50)
        #expect(bounced.compactMap { $0 }.max()! == 49)
        #expect(bounced.compactMap { $0 }.min()! == 0)
        #expect(bounced[299]! < 49)
    }

    @Test func freezeHoldsAndRetriggerRestarts() {
        var clock = LayerClock()
        _ = run(&clock, ticks: 30, mode: .loopForward)
        let frozen = run(&clock, ticks: 30, mode: .freeze)
        #expect(Set(frozen.compactMap { $0 }).count == 1)
        clock.retrigger(mode: .loopForward, inFrame: 5, outFrame: 50, frameCount: 100)
        #expect(clock.position == 5)
        var empty = LayerClock()
        let nothing = empty.advance(dt: 1, fps: 30, speed: 100, mode: .loopForward, inFrame: 0, outFrame: 10, frameCount: 0)
        #expect(nothing == nil)
    }

    // B372: the frame shown is the frame the clock is on, at every rate a show uses, with tick targets that jitter

    /// SplitMix64: the same jitter on every run.
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    /// The frames a layer shows on `ticks` ticks of a canvas at `hz` from a trigger, with the compositor's `dt` (target
    /// minus last target), each target up to ±`jitter` s off its ideal host time three days after boot.
    func shown(
        fps: Double, hz: Double, speed: Double = 100, jitter: Double = 0, mode: PlayMode = .loopForward, inFrame: Int = 0,
        outFrame: Int = .max, count: Int = 1_000_000, ticks: Int = 3600
    ) -> [Int?] {
        var clock = LayerClock()
        clock.retrigger(mode: mode, inFrame: inFrame, outFrame: outFrame, frameCount: count)
        var rng = Seeded(state: 372)
        let t0 = 259_200.0
        var last = t0 - 1 / hz
        return (0..<ticks).map { k in
            let target = t0 + Double(k) / hz + (jitter > 0 ? Double.random(in: -jitter...jitter, using: &rng) : 0)
            defer { last = target }
            return clock.advance(
                dt: target - last, fps: fps, speed: speed, mode: mode, inFrame: inFrame, outFrame: outFrame, frameCount: count)
        }
    }

    /// How many ticks each frame shows, in order (the last run is cut off by the end of the sequence and left out).
    func holds(_ frames: [Int?]) -> [Int] {
        var runs: [Int] = []
        var count = 0
        for (i, f) in frames.enumerated() {
            if i > 0 && f != frames[i - 1] {
                runs.append(count)
                count = 0
            }
            count += 1
        }
        return runs
    }

    static let jitters: [Double] = [0, 1e-6, 200e-6]

    static let cadences: [(Double, Double, Double, Set<Int>)] = [
        // fps, hz, speed, and the ticks every frame after the first shows for (the first: at most the longest of them)
        (60.0, 60.0, 100.0, [1]),  // matched: main repeated 891 and skipped 891 of 3600 with ±1 µs
        (50, 50, 100, [1]),
        (60000 / 1001, 60000 / 1001, 100, [1]),
        (60, 60, 0, []),  // speed 0: frame 0 throughout
        (25, 50, 100, [2]),  // every frame exactly twice, not 1-3
        (30, 60, 100, [2]),
        (60, 60, 50, [2]),
        (60, 60, 25, [4]),
        (25, 50, 25, [8]),
        (24, 60, 100, [2, 3]),  // 3-2 pulldown
        (25, 60, 100, [2, 3]),
        (50, 60, 100, [1, 2]),
        (60, 60, 200, [1]),
        (25, 60, 300, [1]),
    ]

    @Test func cadenceFollowsTheClock() {
        for (fps, hz, speed, rest) in Self.cadences {
            let rate = fps * speed / 100 / hz  // frames per tick
            let label = "\(fps) on \(hz) Hz at \(speed) %"
            for jitter in Self.jitters {
                let frames = shown(fps: fps, hz: hz, speed: speed, jitter: jitter).map { $0! }
                // the rule: the clock's position at an ideal tick k, turned over `lead` early
                #expect(frames.indices.allSatisfy { k in frames[k] == Int((Double(k) * rate + LayerClock.lead).rounded(.down)) }, "\(label) ±\(jitter) s")
                // and what any good rule must give: the first frame at the trigger, never a frame away from the clock, even holds
                #expect(frames[0] == 0, "\(label)")
                #expect(frames.indices.allSatisfy { abs(Double(frames[$0]) - Double($0) * rate) < 1 }, "\(label)")
                let runs = holds(frames)
                #expect((runs.first ?? 0) <= (rest.max() ?? 0), "\(label): \(runs.prefix(3))")
                #expect(Set(runs.dropFirst()) == rest, "\(label): \(Set(runs.dropFirst()))")
                if rest == [2, 3] { #expect(zip(runs.dropFirst(), runs.dropFirst(2)).allSatisfy { $0 + $1 <= 5 }, "never 3-3: \(runs)") }
            }
        }
    }

    /// Steps outside the two a rate allows (⌊rate⌋, ⌈rate⌉ frames per tick) and, below one frame per tick, holds outside
    /// ⌊1/rate⌋…⌈1/rate⌉ ticks (the first and the cut-off last hold left out): one per repeat or skip the rate does not need.
    func cadenceBreaks(_ frames: [Int], rate: Double) -> Int {
        let steps = zip(frames, frames.dropFirst()).map { $1 - $0 }
        var breaks = steps.filter { Double($0) < rate.rounded(.down) || Double($0) > rate.rounded(.up) }.count
        if rate < 1 { breaks += holds(frames).dropFirst().filter { Double($0) < (1 / rate).rounded(.down) || Double($0) > (1 / rate).rounded(.up) }.count }
        return breaks
    }

    // B381/B382: ten minutes of ticks with ±0.5 ms of target jitter (a display link's or a slave's; `PacedThread` has none).
    // Ratios whose cadence repeats after a whole number of ticks keep the jitter-free sequence frame for frame: each lands at least 0.75 ms from
    // the turnover (24p on 50 Hz, 12/25, by 0.018 frame), more than the jitter. 25p at half speed on 60 Hz (5/24) lands on
    // it: the jitter swaps a 5-4 for a 4-5 there, every hold stays 4 or 5 and nothing is skipped (B382). A slow drift across
    // the turnover does add repeat-skip pairs (B381): printed, not asserted, the cure is open
    @Test func halfAMillisecondOfJitterKeepsTheCadenceOfWholeRatios() {
        let whole: [(fps: Double, hz: Double)] = [(25, 60), (24, 60), (50, 60), (60, 60), (30, 60), (25, 50), (24, 50), (24, 25), (24000 / 1001.0, 60000 / 1001.0)]
        for (fps, hz) in whole {
            let ticks = Int(600 * hz)
            #expect(shown(fps: fps, hz: hz, jitter: 0.0005, ticks: ticks) == shown(fps: fps, hz: hz, ticks: ticks), "\(fps) on \(hz) Hz")
        }
        let onTheTurnover = shown(fps: 25, hz: 60, speed: 50, jitter: 0.0005, ticks: 36000).map { $0! }
        #expect(cadenceBreaks(onTheTurnover, rate: 12.5 / 60) == 0)
        #expect(Set(holds(onTheTurnover).dropFirst()) == [4, 5])
        let drifting: [(fps: Double, hz: Double)] = [(60000 / 1001.0, 60), (60, 60000 / 1001.0), (24000 / 1001.0, 24), (30000 / 1001.0, 30), (30000 / 1001.0, 60), (50, 60000 / 1001.0)]
        for (fps, hz) in drifting {
            let frames = shown(fps: fps, hz: hz, jitter: 0.0005, ticks: Int(600 * hz)).map { $0! }
            print("B381: \(fps) fps on \(hz) Hz, ±0.5 ms: \(Double(cadenceBreaks(frames, rate: fps / hz)) / 10) repeat-skip pairs a minute")
        }
    }

    // Scrub shows the frame at the In point (DESIGN.md §6, channel 5). In moved down with Out above the position scrubs back
    // (before: the clock clamped it into In…Out like Freeze and stayed), In moved up scrubs forward. Out at or below In goes
    // through the single-frame branch, which set the In point before this fix too: kept as guards, unchanged by it.
    // Switching into Scrub cuts to the In point (before: a running position stayed, like Freeze); leaving it, play goes on
    // from there
    @Test func scrubShowsTheFrameAtTheInPoint() {
        var clock = LayerClock()
        clock.retrigger(mode: .scrub, inFrame: 50, outFrame: 99, frameCount: 100)
        func scrub(_ inFrame: Int, out: Int = 99) -> Int? {
            clock.advance(dt: 1.0 / 60, fps: 25, speed: 100, mode: .scrub, inFrame: inFrame, outFrame: out, frameCount: 100)
        }
        for inFrame in [50, 49, 40, 30, 31, 60, 0] { #expect(scrub(inFrame) == inFrame, "In at \(inFrame)") }
        #expect(scrub(20, out: 10) == 20)
        #expect(scrub(30, out: 30) == 30)
        #expect(scrub(10, out: 99) == 10 && clock.position == 10)
        var play = LayerClock()
        func advance(_ mode: PlayMode) -> Int? { play.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: mode, inFrame: 10, outFrame: 99, frameCount: 100) }
        play.retrigger(mode: .loopForward, inFrame: 10, outFrame: 99, frameCount: 100)
        for _ in 0..<20 { _ = advance(.loopForward) }
        #expect(advance(.loopForward) == 30)  // the trigger tick shows 10, each tick after one frame more
        #expect(advance(.scrub) == 10, "into Scrub: the In point's frame")
        #expect(advance(.loopForward) == 11, "out of Scrub: play goes on from the In point")
        // a once run that finished (held on its out frame) goes on from the In point too: Scrub clears the end
        for _ in 0..<120 { _ = advance(.onceHold) }
        #expect(play.finished && advance(.onceHold) == 99)
        #expect(advance(.scrub) == 10)
        #expect(!play.finished && advance(.loopForward) == 11, "out of Scrub after a finished once run")
        // the same with In = Out during the scrub (the single-frame branch): a once-then-black run that finished goes on too
        var black = LayerClock()
        func step(_ mode: PlayMode, _ i: Int, _ o: Int) -> Int? {
            black.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: mode, inFrame: i, outFrame: o, frameCount: 100)
        }
        black.retrigger(mode: .onceBlack, inFrame: 0, outFrame: 99, frameCount: 100)
        for _ in 0..<120 { _ = step(.onceBlack, 0, 99) }
        #expect(black.finished && step(.onceBlack, 0, 99) == nil)
        #expect(step(.scrub, 20, 20) == 20 && !black.finished, "Scrub with In = Out clears the end")
        #expect(step(.onceBlack, 20, 99) == 21, "out of Scrub: plays on from the In point, not black")
    }

    @Test func aDMXSpeedStepSlipsOnlyByTheDrift() {
        // a 16-bit speed fader one step off 100 % or 50 %: the clock drifts; the picture slips only where the drift says
        for (fps, hz, speed) in [(60.0, 60.0, 98.999), (25.0, 50.0, 49.9985)] {
            let rate = fps * speed / 100 / hz
            let frames = shown(fps: fps, hz: hz, speed: speed).map { $0! }
            let steps = zip(frames, frames.dropFirst()).map { $1 - $0 }
            #expect(steps.allSatisfy { $0 == 0 || $0 == 1 })
            #expect(frames.indices.allSatisfy { abs(Double(frames[$0]) - Double($0) * rate) < 1 })
            let runs = holds(frames).dropFirst()
            let usual = Int((1 / rate).rounded())
            let odd = runs.indices.filter { runs[$0] != usual }
            if speed > 90 {
                // one repeat per 1 / (1 − rate) ≈ 100 ticks, none closer together
                let repeats = steps.indices.filter { steps[$0] == 0 }
                #expect(zip(repeats, repeats.dropFirst()).allSatisfy { $1 - $0 >= 99 }, "\(repeats)")
            } else {
                #expect(odd.count <= 1, "\(Array(runs))")
            }
        }
    }

    @Test func aChasePositionShowsTheFrameItIsCentredOn() {
        // timecode chase interpolates with host time: the position's phase within a frame is arbitrary
        for k in [0, 7, 98] {
            for phase in stride(from: 0.0, to: 1.0, by: 0.05) {
                var clock = LayerClock()
                clock.position = Double(k) + phase
                let shown = clock.advance(dt: 0.04, fps: 25, speed: 100, mode: .timecode, inFrame: 0, outFrame: 99, frameCount: 100)
                #expect(shown == min(99, phase + LayerClock.lead < 1 ? k : k + 1), "\(k) + \(phase)")
            }
        }
    }

    @Test func aBounceAtHalfRateShowsEveryFrameEachWay() {
        for jitter in Self.jitters {
            let frames = shown(fps: 25, hz: 50, jitter: jitter, mode: .bounce, inFrame: 10, outFrame: 19, count: 100, ticks: 360).map { $0! }
            #expect(zip(frames, frames.dropFirst()).allSatisfy { abs($1 - $0) <= 1 }, "\(frames)")
            #expect(holds(frames).allSatisfy { $0 <= 3 }, "\(holds(frames))")
            for pass in 0..<9 { #expect(Set(frames[pass * 36..<pass * 36 + 36]) == Set(10...19), "pass \(pass)") }
        }
    }

    @Test func aLoopingClockStaysInsideItsShownFramesWindow() {
        // the in point's frame starts 11/24 before the in point: a sync slave, the audio and a switch to freeze read the
        // position of the frame on screen (on 13798aee the position sat at 99.99… while frame 0 showed)
        for (fps, hz) in [(25.0, 60.0), (24, 60), (60, 60)] {
            var clock = LayerClock()
            clock.retrigger(mode: .loopForward, inFrame: 0, outFrame: 9, frameCount: 10)
            for _ in 0..<600 {
                let shown = clock.advance(dt: 1 / hz, fps: fps, speed: 100, mode: .loopForward, inFrame: 0, outFrame: 9, frameCount: 10)
                #expect(clock.position >= -LayerClock.lead && clock.position < 10 - LayerClock.lead, "\(clock.position)")
                #expect(clock.frame(lo: 0, hi: 9) == shown)
            }
        }
        var clock = LayerClock()
        clock.position = 9.5
        let playing = clock.advance(dt: 0.2 / 25, fps: 25, speed: 100, mode: .loopForward, inFrame: 0, outFrame: 9, frameCount: 10)
        #expect(playing == 0, "9.7 is in frame 0's window")
        let frozen = clock.advance(dt: 1 / 60.0, fps: 25, speed: 100, mode: .freeze, inFrame: 0, outFrame: 9, frameCount: 10)
        #expect(frozen == 0, "freeze holds the frame that was shown")
    }

    @Test func aNaNOrInfinitePositionShowsTheFirstFrame() {
        for position in [Double.nan, .infinity, -.infinity] {
            var clock = LayerClock()
            clock.position = position
            #expect(clock.frame(lo: 3, hi: 9) == 3, "\(position)")
        }
    }

    @Test func aRateMismatchSkipsOnlyWhatTheRatesDiffer() {
        // 60p on 59.94 Hz: one frame more per 1000 ticks (16.7 s); 59.94p on 60 Hz: one frame less. The position drifts
        // through each boundary at 1/1000 frame per tick, so target jitter of more than about 1/1000 frame (17 µs) can
        // add a repeat-and-skip at a crossing; the engine's targets are whole periods of the mach clock (`PacedThread`).
        for (fps, hz, step) in [(60.0, 60000 / 1001.0, 2), (60000 / 1001.0, 60.0, 0)] {
            for jitter in [0, 1e-6] {
                let frames = shown(fps: fps, hz: hz, jitter: jitter, ticks: 4000).map { $0! }
                let steps = zip(frames, frames.dropFirst()).map { $1 - $0 }
                let odd = steps.indices.filter { steps[$0] != 1 }
                #expect(odd.allSatisfy { steps[$0] == step }, "\(fps) on \(hz): \(odd.map { steps[$0] })")
                #expect((3...4).contains(odd.count))
                #expect(zip(odd, odd.dropFirst()).allSatisfy { $1 - $0 >= 990 }, "\(odd)")
            }
        }
    }

    @Test func loopsWrapOnTheClockWithInAndOutPoints() {
        for jitter in Self.jitters {
            let forward = shown(fps: 60, hz: 60, jitter: jitter, inFrame: 10, outFrame: 19, count: 100, ticks: 200)
            #expect(forward == (0..<200).map { 10 + $0 % 10 })
            let reverse = shown(fps: 60, hz: 60, jitter: jitter, mode: .loopReverse, inFrame: 10, outFrame: 19, count: 100, ticks: 200)
            #expect(reverse == (0..<200).map { 19 - $0 % 10 })
            let half = shown(fps: 25, hz: 50, jitter: jitter, inFrame: 10, outFrame: 19, count: 100, ticks: 200)
            #expect(half == (0..<200).map { 10 + $0 / 2 % 10 })
            let bounce = shown(fps: 60, hz: 60, jitter: jitter, mode: .bounce, inFrame: 10, outFrame: 19, count: 100, ticks: 200)
            #expect(bounce == (0..<200).map { 10 + ($0 % 18 <= 9 ? $0 % 18 : 18 - $0 % 18) }, "each end frame once per turn")
        }
    }

    @Test func onceModesShowTheEndFrameForAWholeFrame() {
        for jitter in Self.jitters {
            let black = shown(fps: 60, hz: 60, jitter: jitter, mode: .onceBlack, count: 10, ticks: 14)
            #expect(black == Array(0...9) + [nil, nil, nil, nil])
            let hold = shown(fps: 60, hz: 60, jitter: jitter, mode: .onceHold, count: 10, ticks: 14)
            #expect(hold == Array(0...9) + [9, 9, 9, 9])
            let reverse = shown(fps: 60, hz: 60, jitter: jitter, mode: .onceBlackReverse, count: 10, ticks: 12)
            #expect(reverse == Array((0...9).reversed()) + [nil, nil])
            let slow = shown(fps: 25, hz: 50, jitter: jitter, mode: .onceBlack, inFrame: 2, outFrame: 5, count: 10, ticks: 10)
            #expect(slow == [2, 2, 3, 3, 4, 4, 5, 5, nil, nil])
        }
    }

    @Test func aPositionSetFromOutsideShowsTheFrameItIsOn() {
        // a sync slave sets the position each tick from its master's: a whole frame plus float noise at matched rates
        for k in [1, 7, 98] {
            for position in [Double(k).nextDown, Double(k).nextUp, Double(k) - 0.4, Double(k) + 0.5] {
                var clock = LayerClock()
                clock.position = position
                #expect(clock.frame(lo: 0, hi: 99) == k, "\(position)")
                #expect(clock.advance(dt: 0.04, fps: 25, speed: 100, mode: .timecode, inFrame: 0, outFrame: 99, frameCount: 100) == k)
            }
        }
        var wrap = LayerClock()
        wrap.position = 99.6  // a slave's wrap within the file, a loop's last 11/24 frame
        #expect(wrap.frame(lo: 0, hi: 99) == 0)
    }

    /// B334: a resume after a restart shows the saved frame first and plays on from it; it stays within the range, and a
    /// once mode at its end has finished, as it had (a once-then-black one stays black instead of flashing its last frame).
    @Test func aResumeShowsTheSavedFrameAndPlaysOn() {
        func resumed(_ frame: Int, mode: PlayMode, inFrame: Int = 0, outFrame: Int = 99) -> LayerClock {
            var clock = LayerClock()
            clock.retrigger(mode: mode, inFrame: inFrame, outFrame: outFrame, frameCount: 100)
            clock.resume(at: frame, mode: mode, inFrame: inFrame, outFrame: outFrame, frameCount: 100)
            return clock
        }
        var loop = resumed(40, mode: .loopForward)
        #expect(loop.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: .loopForward, inFrame: 0, outFrame: 99, frameCount: 100) == 40)
        #expect(loop.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: .loopForward, inFrame: 0, outFrame: 99, frameCount: 100) == 41)
        #expect(resumed(80, mode: .loopForward, outFrame: 50).position == 50 && resumed(3, mode: .loopForward, inFrame: 10).position == 10)
        var paused = resumed(40, mode: .loopForward)
        for _ in 0..<3 { #expect(paused.advance(dt: 1.0 / 25, fps: 25, speed: 0, mode: .loopForward, inFrame: 0, outFrame: 99, frameCount: 100) == 40) }
        var black = resumed(99, mode: .onceBlack)
        #expect(black.finished && black.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: .onceBlack, inFrame: 0, outFrame: 99, frameCount: 100) == nil)
        var hold = resumed(99, mode: .onceHold)
        #expect(hold.finished && hold.advance(dt: 1.0 / 25, fps: 25, speed: 100, mode: .onceHold, inFrame: 0, outFrame: 99, frameCount: 100) == 99)
        #expect(resumed(0, mode: .onceBlackReverse).finished && !resumed(98, mode: .onceBlack).finished && !resumed(99, mode: .loopForward).finished)
    }
}
