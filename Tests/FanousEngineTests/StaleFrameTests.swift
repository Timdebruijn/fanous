// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Metal
import Synchronization
import Testing

@testable import FanousEngine

/// B371: a movie picture drawn with a frame other than the one its clock asked for is counted (per tick in the metrics
/// record, since start per layer). The real decoder, ring and playback on a compositor the test ticks, one frame per
/// tick; nobody watches, so no GPU work unless a test asks for the drawn path. Metal: local only, not on `--hosted`.
@Suite(.serialized, .cleansTempFiles)
struct StaleFrameTests {
    static let capacity = 8

    final class Rig {
        let compositor: Compositor
        let layer: RenderLayer
        let metrics = MetricsRing(capacity: 4096)
        let playback: LayerPlayback
        private let parameters: TripleBuffer<ParameterSnapshotSlot>
        var ticks = 0
        private var sequence: UInt64 = 0

        /// A 20-frame 25 fps movie on a 25 fps compositor, playing in `mode`; the decode thread is not started yet.
        /// `drawn`: every tick encodes and commits a command buffer (the record written after the encode), else idle ticks.
        init(mode: PlayMode, frames: Int = 20, drawn: Bool = false, inOut: (Float, Float) = (0, 1), movie: URL? = nil) async throws {
            let url = try movie ?? tempDir("fanous-ingest-tests").appending(path: "clip.mov")
            if movie == nil { try await writePatternMovie(to: url, size: (128, 64), fps: 25, frames: frames) }
            let context = try MetalContext()
            let source = try await MovieSource.open(url: url, device: context.device, poolSize: StaleFrameTests.capacity)
            let ring = FrameRing(capacity: StaleFrameTests.capacity)
            playback = LayerPlayback(
                key: MediaKey(folder: 1, file: 1), movie: source, decoder: LayerDecoder(source: source, ring: ring, logger: testLogger), ring: ring)
            (compositor, parameters) = try makeCompositor(context, size: (64, 36), fps: 25, metrics: metrics)
            compositor.skipsIdleWork = !drawn
            layer = .playing(playback)
            compositor.setLayers([layer])
            sequence += 1
            let sequence = sequence
            parameters.write { slot in
                slot.sequence = sequence
                slot.layers[0].intensity = 1
                slot.layers[0].speed = 1
                slot.layers[0].folder = 1
                slot.layers[0].file = 1
                slot.layers[0].playMode = mode
                slot.layers[0].inPoint = inOut.0
                slot.layers[0].outPoint = inOut.1
            }
        }

        func setInOut(_ i: Float, _ o: Float, mode: PlayMode, speed: Float = 1, control: LayerControl = .idle) {
            sequence += 1
            let sequence = sequence
            parameters.write { slot in
                slot.sequence = sequence
                slot.layers[0].intensity = 1
                slot.layers[0].speed = speed
                slot.layers[0].folder = 1
                slot.layers[0].file = 1
                slot.layers[0].playMode = mode
                slot.layers[0].inPoint = i
                slot.layers[0].outPoint = o
                slot.layers[0].control = control
            }
        }

        var decoder: LayerDecoder { playback.decoder! }
        var ring: FrameRing { playback.ring! }

        /// One tick; with `fed`, first waits until the decode thread has filled the ring (a decoder faster than the clock).
        func tick(fed: Bool = true) async {
            if fed {
                #expect(await waitUntil(.seconds(2)) { self.ring.count == self.ring.capacity }, "the decode thread filled the ring before tick \(ticks)")
            }
            compositor.tick(target: 3600 + Double(ticks) / 25, drawable: nil)
            ticks += 1
        }

        /// Stale and missed pictures over every tick so far.
        var stale: Int { metrics.totalStaleFrames.load(ordering: .relaxed) }
        var misses: Int { metrics.summary(seconds: 1e6, now: 3600 + 1e5).textureMisses }
        var shown: Int { playback.currentShown }
        var clockFrame: Int { playback.clock.frame(lo: 0, hi: playback.frameCount - 1) }
    }

    @Test func aLoopWithInAndOutPointsCountsNoStaleFrameAtItsWraps() async throws {
        let rig = try await Rig(mode: .loopForward, inOut: (0.25, 0.75))  // frames 5...14 of 20
        defer { rig.decoder.stop() }
        await rig.tick(fed: false)
        rig.decoder.start(name: "test.decode")
        var seen = Set<Int>()
        for _ in 0..<300 { await rig.tick(); seen.insert(rig.shown) }  // 30 wraps
        #expect(rig.stale == 0, "stale ticks at the wraps: \(rig.stale)")
        #expect(seen.min() == 5 && seen.max() == 14, "frames shown: \(seen.sorted())")
    }

    // B293 review: a seek the decoder did not make. The out point drops below the clock on the up leg, the clock reflects and
    // runs down; a decoder that kept its old leg would decode up against it for the whole leg (18 of 18 ticks stale)
    @Test func anOutPointBelowTheClockMidBounceHoldsAtMostTwoTicks() async throws {
        let rig = try await Rig(mode: .bounce, frames: 100)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<60 { await rig.tick() }
        let before = rig.stale
        rig.setInOut(0, 0.4, mode: .bounce)  // out frame 40: the clock at about 60 reflects to about 20, going down
        for _ in 0..<18 { await rig.tick() }
        #expect(rig.stale - before <= 2)
    }

    // B293 review: a range shorter than the ring fills it with repeated indices; with every head a shown index the pop loop
    // keeps, a still outside the range froze the layer (30 of 30 ticks on the old frame) until the full ring drains
    @Test(arguments: 50..<56) func aShortBounceThenAStillPastItHoldsAtMostTwoTicks(lead: Int) async throws {
        let rig = try await Rig(mode: .bounce, frames: 100, inOut: (0.10, 0.13))  // frames 10...13
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 10, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<lead { await rig.tick() }
        let before = rig.stale
        rig.setInOut(0.15, 0.15, mode: .bounce)  // in == out == frame 15: a still two past the old range
        for _ in 0..<30 { await rig.tick() }
        #expect(rig.stale - before <= 2, "lead \(lead)")
    }

    // B293 review: above about 1.2x the old leg's frames sat behind a shown head at a turn (about 5 held ticks per turn at 2x,
    // as before the fix); the starved-ring drain holds about one tick per turn (measured 9 to 15 over ten turns)
    @Test func aBounceAtDoubleSpeedHoldsAboutOneTickPerTurn() async throws {
        let rig = try await Rig(mode: .bounce)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        rig.setInOut(0, 1, mode: .bounce, speed: 2)
        for _ in 0..<20 { await rig.tick() }
        let before = rig.stale
        for _ in 0..<100 { await rig.tick() }  // 20 frames at 2 frames a tick: ten turns
        #expect(rig.stale - before <= 15, "\(rig.stale - before) held ticks over ten turns")
    }

    // B293 review: a frame that fails to decode (B278) is skipped by the thread, so the ring holds its neighbours but not
    // it; the full-ring drain must not turn that one held tick into a restart at the bad frame on every pass
    @Test func aLoopWithOneUndecodableFrameHoldsOneTickAtIt() async throws {
        let movie = try await LayerDecoderErrorTests.movie("one-bad.mov", bad: [7])  // 16 HAP frames at 25 fps
        let rig = try await Rig(mode: .loopForward, frames: 16, movie: movie)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        var held: [Int] = []
        for _ in 0..<96 { await rig.tick(); if rig.shown != rig.clockFrame { held.append(rig.clockFrame) } }  // six passes
        #expect(held.count <= 6, "\(held)")  // one tick per pass, as before this change (measured on main: the same six)
        #expect(held.allSatisfy { $0 == 7 }, "\(held)")
    }

    @Test func aTwoFrameLoopThenInPastOutHoldsAtMostTwoTicks() async throws {
        let rig = try await Rig(mode: .loopForward, frames: 100, inOut: (0.10, 0.11))  // frames 10...11
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 10, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<40 { await rig.tick() }
        let before = rig.stale
        rig.setInOut(0.12, 0.11, mode: .loopForward)  // in past out: a still at frame 12
        for _ in 0..<30 { await rig.tick() }
        #expect(rig.stale - before <= 2)
    }

    // a tick with no frame at all is a texture miss and not also stale; a healthy layer then counts nothing, across
    // 15 loop wraps
    // B293: a loop with in and out points: the decoder reads across the wrap itself, so the ring never holds the frame
    // past the out point and a wrap is neither a seek nor a held tick (before: one stale tick at every wrap, the drain)
    @Test func aHealthyLayerCountsNoStaleFrameAcrossLoopWraps() async throws {
        let rig = try await Rig(mode: .loopForward)
        defer { rig.decoder.stop() }
        await rig.tick(fed: false)  // the decode thread is not running: an empty ring
        #expect(rig.misses == 1 && rig.stale == 0)
        rig.decoder.start(name: "test.decode")  // the tick above requested frame 0: the thread starts on it (B294)
        for _ in 0..<300 { await rig.tick() }
        #expect(rig.misses == 1)
        #expect(rig.stale == 0)
        #expect(rig.layer.staleFrames.load(ordering: .relaxed) == 0)
    }

    // a decoder that stops delivering: the frames already in the ring are shown on time, every tick after that holds the
    // last one and is stale (the tick record, the total and the layer's count agree). On the drawn path: the record
    // written after the encode carries the count
    @Test func aDecoderThatFallsBehindCountsEveryHeldTick() async throws {
        let rig = try await Rig(mode: .loopForward, drawn: true)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)  // the compositor's first request: a started decoder waits for one (B294)
        for _ in 0..<10 { await rig.tick() }
        #expect(rig.stale == 0)
        await waitUntil { rig.ring.count == rig.ring.capacity }
        // the ring is full: the shown frame, the two before it (the select keeps the last two shown when it pops) and 5 ahead
        rig.decoder.stop()
        var held = 0
        for _ in 0..<20 {
            await rig.tick(fed: false)
            if rig.shown != rig.clockFrame { held += 1 }
        }
        // the 5 frames ahead are on time, the rest held; one more on time when the decode thread read `running` just
        // before `stop()` and found the slot the first tick freed (it decodes at most that one frame, then exits)
        #expect([15, 14].contains(held), "\(held)")
        #expect(rig.stale == held)
        #expect(rig.layer.staleFrames.load(ordering: .relaxed) == held)
        #expect(rig.metrics.summary(seconds: 1e6, now: 3600 + 1e5).staleFrames == held)
        #expect(rig.misses == 0, "a held frame is not a miss")
        #expect(rig.metrics.summary(seconds: 1e6, now: 3600 + 1e5).idle == 0, "every tick took the drawn path")
    }

    // B293: at a bounce turn the ring used to be full of frames on the old side with the decode thread asleep on it, and
    // the layer held one frame until the clock was `capacity + 2` frames past it and the ring drained. Now the decoder
    // turns at the ends itself and the playback pops the old leg's frames behind the clock, so a turn holds nothing (the
    // shown frame is read after each tick)
    @Test func aBounceTurnHoldsNoFrame() async throws {
        let rig = try await Rig(mode: .bounce)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)  // the compositor's first request: a started decoder waits for one (B294)
        defer { rig.decoder.stop() }
        var seen = Set<Int>()
        var held: [Int] = []
        for _ in 0..<100 {  // 20 frames: four turns
            await rig.tick()
            seen.insert(rig.clockFrame)
            if rig.shown != rig.clockFrame { held.append(rig.clockFrame) }
        }
        #expect(seen.contains(0) && seen.contains(19), "both ends were played: \(seen.sorted())")
        #expect(held.isEmpty, "\(held)")
        #expect(rig.stale == 0)
        #expect(rig.layer.staleFrames.load(ordering: .relaxed) == 0)
        #expect(rig.misses == 0)
    }

    /// One synchronous tick for a test that ticks from a thread of its own (the compositor thread may block in its wait for
    /// the GPU); never at the same time as `tick`.
    func tickNow(_ rig: Rig) { rig.compositor.tick(target: 3600 + Double(rig.ticks) / 25, drawable: nil); rig.ticks += 1 }

    final class Drawn: @unchecked Sendable {
        var pictures: [(texture: any MTLTexture, frame: Int)] = []
        let stage = Atomic<Int>(0)
    }

    // B405: a picture a tick drew stays the playback's (in a ring slot or its held frame) until that tick's command buffer
    // has completed; the decode thread gets it only then. The GPU is held by a command buffer that waits for an event on
    // the compositor's queue; the layer seeks, lands, and seeks again (the held frame drawn on the first tick, its old
    // picture handed to a slot by the second drain, two ticks later). The ticks run on a thread of their own: the third
    // may wait for the GPU after its selection, however many command buffers the compositor keeps in flight. Before: a
    // drain freed pictures two ticks after their last draw whatever the GPU, and the decode thread refilled them
    @Test func aPictureTheGPUHasNotReadIsNotHandedToTheDecoder() async throws {
        let rig = try await Rig(mode: .loopForward, frames: 100, drawn: true)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<10 { await rig.tick() }
        let context = rig.compositor.context
        let gate = try #require(context.device.makeSharedEvent())
        let hold = try #require(context.queue.makeCommandBuffer())
        hold.encodeWaitForEvent(gate, value: 1)
        hold.commit()
        defer { gate.signaledValue = 1 }
        let drawn = Drawn()
        nonisolated(unsafe) let unsafeRig = rig
        let tickNow: @Sendable () -> Void = { self.tickNow(unsafeRig) }
        @Sendable func ringFull() -> Bool { unsafeRig.ring.count == unsafeRig.ring.capacity }
        Thread {
            for (t, position) in [(0, 60.0), (1, nil), (2, 20.0)] {
                if let position { unsafeRig.playback.clock.position = position }
                drawn.stage.store(t + 1, ordering: .releasing)
                tickNow()  // the third may wait here for the GPU
                if t < 2, let held = unsafeRig.playback.holdFrame, let texture = held.texture0 { drawn.pictures.append((texture, held.frameIndex)) }
                let until = Date().addingTimeInterval(0.3)
                while !ringFull() && Date() < until { Thread.sleep(forTimeInterval: 0.005) }  // the decode thread took every slot it got
            }
            drawn.stage.store(4, ordering: .releasing)
        }.start()
        #expect(await waitUntil(.seconds(3)) { drawn.stage.load(ordering: .acquiring) >= 3 })
        // the third tick's drain, and the decode thread's refill after it. The windows here are fixed (300 ms): on a loaded Mac
        // the decoder may not refill in time, and then the old code passes too (a false pass of the old code, not a flake
        // of the new)
        _ = await waitUntil(.milliseconds(300)) { false }
        #expect(hold.status != .completed, "the GPU was held throughout")
        // a texture still carries the frame it was drawn with: VideoToolbox reuses the surfaces of its pool (and the texture
        // cache their textures), so a picture handed back can return as the same texture with another frame in it
        let pictures = rig.ring.slots + [rig.playback.held]
        let rewritten = drawn.pictures.filter { d in !pictures.contains { $0.texture0 === d.texture && $0.frameIndex == d.frame } }.map(\.frame)
        #expect(drawn.pictures.count == 2)
        #expect(rewritten.isEmpty, "pictures of frames \(rewritten) drawn while the GPU was held went back to the decode thread")
        gate.signaledValue = 1
        await hold.completed()
        #expect(await waitUntil(.seconds(3)) { drawn.stage.load(ordering: .acquiring) == 4 })
        for _ in 0..<12 { await rig.tick() }
        #expect(rig.shown == rig.clockFrame, "the layer caught up once the GPU was done")
    }

    // B373: a scrub going back (In = Out moved down a frame per tick) played forward: every frame the decoder read lay
    // ahead of it, so the ring drained on each tick and the layer held one picture until the scrub stopped, and a clip
    // shorter than 2 × capacity + 2 frames could show a frame from its other end instead. The decoder now reads in the
    // direction the position moves, turned once the position is 2.5 frames back from the furthest point it reached: at most
    // 4 held ticks where the scrub turns, then each frame on its tick
    @Test(arguments: [16, 100]) func aScrubGoingBackShowsEachFrame(frames: Int) async throws {
        let rig = try await Rig(mode: .scrub, frames: frames, inOut: (1, 1))
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: frames - 1, direction: 1)
        defer { rig.decoder.stop() }
        await rig.tick()
        var held: [Int] = []
        for f in stride(from: frames - 2, through: 0, by: -1) {
            let point = Float(f) / Float(frames - 1)
            rig.setInOut(point, point, mode: .scrub)
            await rig.tick()
            #expect(rig.clockFrame == f)
            if rig.playback.holdFrameIndex != f { held.append(f) }
        }
        #expect(held.count <= 4, "frames not shown on their tick: \(held)")
        // and forward again: the same at the turn
        held = []
        for f in 1..<frames {
            let point = Float(f) / Float(frames - 1)
            rig.setInOut(point, point, mode: .scrub)
            await rig.tick()
            if rig.playback.holdFrameIndex != f { held.append(f) }
        }
        #expect(held.count <= 4, "frames not shown on their tick: \(held)")
    }

    // B373 review: a scrub moving forward a third of a frame a tick with ±1 frame of noise (a fader's jitter, a chase stepping
    // back over a frame boundary) must not turn the decoder on every step back: the motion turns only once the position is
    // 2.5 frames back from the furthest point it reached. Turning on every move back held 28 ticks here where main holds 1
    @Test func aNoisyScrubForwardKeepsTheDecoderGoingForward() async throws {
        let rig = try await Rig(mode: .scrub, frames: 100, inOut: (0.1, 0.1))
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 10, direction: 1)
        defer { rig.decoder.stop() }
        await rig.tick()
        var noise: UInt64 = 373
        for t in 1..<150 {
            noise = noise &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let f = min(99, max(0, 10 + t / 3 + Int(noise >> 62 % 3) - 1))
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
            #expect(rig.decoder.direction.load(ordering: .relaxed) == 1, "tick \(t)")
        }
        #expect(rig.stale <= 4, "\(rig.stale) stale ticks")
    }

    // B373 review: where play leaves the clock is no motion. Loop forward at 35, then Scrub at 30 (In = Out: the position is
    // the In point) and forward from there: the cut of 5 frames back turned the decoder backward, and the forward scrub after
    // it paid with drains
    @Test func aScrubEnteredPastTheInPointThenMovedForwardFetchesForward() async throws {
        let rig = try await Rig(mode: .loopForward, frames: 100)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<36 { await rig.tick() }
        #expect(rig.clockFrame >= 34)
        let before = rig.stale
        for f in [30, 30, 31, 32, 33, 34] {
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
            #expect(rig.decoder.direction.load(ordering: .relaxed) == 1, "In at \(f)")
        }
        #expect(rig.stale - before <= 1, "the cut holds one tick, the scrub after it none: \(rig.stale - before)")
    }

    // B373 review: a retrigger is no motion either. Freeze at about 35, Retrigger (the In point, 30), then Loop forward: the
    // retrigger's 5 frames back turned the decoder, the ring held 30…23, and frame 31 was never shown (a hitch at a cue's start)
    @Test func aRetriggerInFreezeThenPlayShowsTheNextFrameOnItsTick() async throws {
        let rig = try await Rig(mode: .loopForward, frames: 100)
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 0, direction: 1)
        defer { rig.decoder.stop() }
        for _ in 0..<36 { await rig.tick() }
        rig.setInOut(30.0 / 99, 1, mode: .freeze)
        await rig.tick()
        rig.setInOut(30.0 / 99, 1, mode: .freeze, control: .retrigger)
        await rig.tick()
        #expect(rig.clockFrame == 30)
        rig.setInOut(30.0 / 99, 1, mode: .loopForward)
        await rig.tick()
        #expect(rig.clockFrame == 31 && rig.playback.holdFrameIndex == 31, "shown \(rig.playback.holdFrameIndex) for \(rig.clockFrame)")
    }

    // B373 review: in Scrub a seek takes its own sign. A scrub back, a flick forward past the ring's reach, then slowly forward:
    // keeping the backward direction over the flick cost 3 stale ticks on the slow part
    @Test func aFlickForwardAfterAScrubBackFetchesForward() async throws {
        let rig = try await Rig(mode: .scrub, frames: 100, inOut: (60.0 / 99, 60.0 / 99))
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 60, direction: 1)
        defer { rig.decoder.stop() }
        await rig.tick()
        for f in stride(from: 59, through: 50, by: -1) {
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
        }
        #expect(rig.decoder.direction.load(ordering: .relaxed) == -1)
        rig.setInOut(70.0 / 99, 70.0 / 99, mode: .scrub)
        await rig.tick()
        let before = rig.stale
        for f in 71...75 {
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
            #expect(rig.decoder.direction.load(ordering: .relaxed) == 1, "In at \(f)")
        }
        #expect(rig.stale == before, "\(rig.stale - before) stale ticks after the flick")
    }

    // B373 review: the mirror of the flick: a scrub forward, a jump back past the ring's reach, then slowly forward. The first
    // move after the seek sets the direction outright; waiting for the 2.5-frame turn cost about 3 stale ticks
    @Test func aJumpBackThenAScrubForwardFetchesForward() async throws {
        let rig = try await Rig(mode: .scrub, frames: 100, inOut: (40.0 / 99, 40.0 / 99))
        rig.decoder.start(name: "test.decode")
        rig.decoder.request(frame: 40, direction: 1)
        defer { rig.decoder.stop() }
        await rig.tick()
        for f in 41...50 {
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
        }
        rig.setInOut(30.0 / 99, 30.0 / 99, mode: .scrub)
        await rig.tick()
        let before = rig.stale
        for f in 31...35 {
            rig.setInOut(Float(f) / 99, Float(f) / 99, mode: .scrub)
            await rig.tick()
            #expect(rig.decoder.direction.load(ordering: .relaxed) == 1, "In at \(f)")
        }
        #expect(rig.stale - before <= 1, "\(rig.stale - before) stale ticks after the jump")
    }

    final class Live: LiveTextureSource, @unchecked Sendable {
        let frame: LiveFrame
        init(_ texture: MTLTexture) { frame = LiveFrame(texture0: texture, texture1: nil, kind: .rgba, bottomUp: false) }
        var latestFrame: LiveFrame? { frame }
        func stop() {}
    }

    // a live input has no clock frame: its picture is never stale (its frame number is −1, the clock's 0)
    @Test func aLiveInputNeverCounts() throws {
        let context = try MetalContext()
        let metrics = MetricsRing(capacity: 64)
        let (compositor, parameters) = try makeCompositor(context, size: (64, 36), fps: 25, metrics: metrics)
        compositor.skipsIdleWork = true
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: 16, height: 9, mipmapped: false)
        let texture = try #require(context.device.makeTexture(descriptor: descriptor))
        let layer = RenderLayer.playing(LayerPlayback(key: MediaKey(folder: 0, file: 1), live: Live(texture)))
        compositor.setLayers([layer])
        parameters.write { slot in
            slot.sequence = 1
            slot.layers[0].intensity = 1
            slot.layers[0].folder = 0
            slot.layers[0].file = 1
        }
        for i in 0..<10 { compositor.tick(target: 3600 + Double(i) / 25, drawable: nil) }
        #expect(metrics.totalStaleFrames.load(ordering: .relaxed) == 0)
        #expect(metrics.summary(seconds: 1e6, now: 3600 + 1e5).textureMisses == 0, "it was drawn")
    }
}

/// B371: the per-tick stale count in the summary and the total since start; no GPU.
struct MetricsStaleFramesTests {
    @Test func theSummaryAndTheTotalAddTheTicksCounts() {
        let ring = MetricsRing(capacity: 8)
        for (i, stale) in [0, 2, 0, 1, 3].enumerated() {
            var record = FrameRecord()
            record.target = 100 + Double(i) / 10
            record.staleFrames = UInt16(stale)
            _ = ring.write(record)
        }
        #expect(ring.totalStaleFrames.load(ordering: .relaxed) == 6)
        #expect(ring.summary(seconds: 1, now: 100.5).staleFrames == 6)
        #expect(ring.summary(seconds: 0.15, now: 100.4).staleFrames == 4, "the window: the last two ticks")
        #expect(ring.summary(seconds: 1, now: 100.5).description.contains("staleFrames 6"))
        // B384: the live document's metrics carry the second's count for the status bar
        #expect(Engine.liveMetrics(ring.summary(seconds: 1, now: 100.5))["staleFrames"]?.int == 6)
    }

    /// B391: consecutive stale ticks are one run, a clean tick ends it, and the window cuts a run.
    @Test func staleTicksInARowAreOneRun() {
        let ring = MetricsRing(capacity: 8)
        for (i, stale) in [0, 2, 0, 1, 3, 0].enumerated() {
            var record = FrameRecord()
            record.target = 100 + Double(i) / 10
            record.staleFrames = UInt16(stale)
            _ = ring.write(record)
        }
        #expect(ring.staleRuns(seconds: 1, now: 100.6) == [StaleRun(start: 100 + 1.0 / 10, ticks: 1, frames: 2), StaleRun(start: 100 + 3.0 / 10, ticks: 2, frames: 4)])
        #expect(ring.staleRuns(seconds: 0.25, now: 100.6) == [StaleRun(start: 100 + 4.0 / 10, ticks: 1, frames: 3)], "the window starts inside the run")
        #expect(MetricsRing(capacity: 8).staleRuns(seconds: 1, now: 100).isEmpty)
    }

    /// Two stale ticks with a skipped tick between them were not drawn one after the other: two runs.
    @Test func aSkippedTickEndsARun() {
        let ring = MetricsRing(capacity: 8)
        for (target, missed) in [(100.0, 0), (100.5, 1)] {
            var record = FrameRecord()
            record.target = target
            record.missed = UInt16(missed)
            record.staleFrames = 1
            _ = ring.write(record)
        }
        #expect(ring.staleRuns(seconds: 1, now: 100.6).map(\.ticks) == [1, 1])
    }
}
