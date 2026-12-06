// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Metal
import Synchronization
import Testing
import VideoToolbox

@testable import FanousEngine

/// The whole preview path on the GPU: compositor tick → preview tap (output pass into a pooled pixel
/// buffer) → VideoToolbox H.264 → avcC + a key frame access unit in the wire layout (DESIGN.md §11.3).
struct PreviewStreamerTests {
    @Test func canvasTickProducesKeyFrameAndAVCC() async throws {
        let context = try MetalContext()
        let (compositor, parameters) = try makeCompositor(context, size: (320, 180))
        let streamer = try PreviewStreamer(context: context, width: 320, height: 180, fps: 30, canvasFPS: 60, parameters: parameters, logger: testLogger)
        let frames = Mutex<[(payload: [UInt8], avcC: [UInt8])]>([])
        streamer.onFrame = { payload, avcC in frames.withLock { $0.append((payload, avcC)) } }
        streamer.alwaysEncode = true  // no WebSocket subscriber in this test
        compositor.previewTap = { canvas, buffer, target, _ in streamer.tap(canvas: canvas, commandBuffer: buffer, target: target) }
        // the first preview frame starts making the encoder (B66) and skips H.264 while it is made
        for i in 0..<2 { compositor.tick(target: 0.5 + Double(i) / 60, drawable: nil) }
        await waitUntil(.seconds(60)) { streamer.hasEncoder }  // made on a utility-QoS queue: 9 s and more in a parallel suite run (the engine logs its ms)
        #expect(streamer.hasEncoder)
        // every second tick is a preview frame at 30 of 60 fps; at the engine's cadence, not a burst (B302: 2 in flight skip)
        for i in 0..<8 {
            compositor.tick(target: 1 + Double(i) / 60, drawable: nil)
            await waitUntil { streamer.framesInFlight == 0 }
        }
        await waitUntil { frames.withLock { $0.count } >= 2 }
        let delivered = frames.withLock { $0 }
        #expect(delivered.count >= 2, "expected encoded frames, got \(delivered.count)")
        let first = try #require(delivered.first)
        #expect(first.payload[0] == 1, "first access unit is a key frame")
        #expect(first.payload.count > 9 + 16)
        #expect(first.avcC.first == 1)
        #expect(first.avcC.count > 8 && first.avcC[1] == 0x42, "Baseline profile")
        #expect(first.avcC[4] == 0xFF && first.avcC[5] == 0xE1, "4-byte NAL lengths, one SPS")
        // the timestamp is microseconds, big-endian, after the key flag
        var micros: UInt64 = 0
        for i in 1..<9 { micros = micros << 8 | UInt64(first.payload[i]) }
        #expect(micros >= 1_000_000 && micros < 2_000_000)
        #expect(streamer.framesIn.load(ordering: .relaxed) == 1 + 4)
    }

    /// The real compositor and tap with a streamer that always encodes; `frames` holds each delivered frame's key flag,
    /// `lines` the streamer's log.
    final class EncoderRig: @unchecked Sendable {
        let compositor: Compositor
        let streamer: PreviewStreamer
        let frames = Mutex<[Bool]>([])
        let clock = Mutex(1000.0)
        let ticks = Mutex(0)
        let lines = HTTPSServerLogTests.Lines()

        init() throws {
            let context = try MetalContext()
            let (compositor, parameters) = try makeCompositor(context, size: (320, 180))
            let logger = Logger(label: "test") { [lines] _ in HTTPSServerLogTests.Capture(lines: lines) }
            let streamer = try PreviewStreamer(context: context, width: 320, height: 180, fps: 30, canvasFPS: 60, parameters: parameters, logger: logger)
            (self.compositor, self.streamer) = (compositor, streamer)
            streamer.onFrame = { [weak self] payload, _ in self?.frames.withLock { $0.append(payload[0] == 1) } }
            streamer.alwaysEncode = true
            streamer.now = { [weak self] in self?.clock.withLock { $0 } ?? 0 }
            compositor.previewTap = { canvas, buffer, target, _ in streamer.tap(canvas: canvas, commandBuffer: buffer, target: target) }
        }

        /// Log lines written that start with `prefix`.
        func count(_ prefix: String) -> Int { lines.all.withLock { $0.filter { $0.hasPrefix(prefix) }.count } }
        var lossLines: Int { count("preview encoder lost") }
        var endLines: Int { count("preview encoder delivering again") }

        /// The encode call returns `status` from the next frame on (nil: it encodes again).
        func refuse(_ status: OSStatus?) { streamer.queue.sync { streamer.refusedEncodeStatus = status } }

        /// One tick at 60 fps (every second one is a preview frame).
        func tick() {
            let n = ticks.withLock { n in defer { n += 1 }; return n }
            compositor.tick(target: 1 + Double(n) / 60, drawable: nil)
        }

        /// Ticks until `done` holds (at most 60 s).
        func run(until done: () -> Bool) async -> Bool {
            await waitUntil(.seconds(60)) {
                tick()
                return done()
            }
        }

        /// Ticks until `count` more frames went through the preview queue: a window counted in frames, not in time.
        func run(previewFrames count: Int) async {
            let target = streamer.framesIn.load(ordering: .relaxed) + count
            _ = await run { streamer.framesIn.load(ordering: .relaxed) >= target && streamer.framesInFlight == 0 }
        }
    }

    /// B332: a session invalidated from outside refuses every frame through its callback (-12903); the streamer drops it
    /// and makes a new one at once (the first remake is not held), whose frames arrive again from a key frame. Before,
    /// H.264 stayed dead while any H.264 viewer was left.
    @Test func anInvalidatedEncoderIsMadeAgain() async throws {
        let rig = try EncoderRig()
        #expect(await rig.run { rig.streamer.hasEncoder && rig.frames.withLock { $0.count } >= 2 }, "no frames from the first session")
        rig.streamer.invalidateSessionAsTheSystemWould()
        // a frame the old session finished just before may still arrive: wait for a key frame after this point
        let before = rig.frames.withLock { $0.count }
        #expect(await rig.run { rig.frames.withLock { $0.dropFirst(before).contains(true) } }, "no key frame after the session was invalidated")
        #expect(rig.streamer.recovery == (1, 1))
        #expect(rig.lossLines == 1 && rig.endLines == 1)
    }

    /// B332: an encode call that itself returns -12903 (its callback never runs) drops the session too. Sessions made again
    /// are at most one per `remakeEvery` on the streamer's clock, so sessions that keep going invalid are not made per
    /// frame. The loss line and its end, warnings (B42: show mode writes them), come at most once a minute on that clock
    /// (`FlapLines`), and the sessions made while a loss is open log no "ready".
    @Test func aRefusedEncodeDropsTheSessionAndRemakesAreBounded() async throws {
        let rig = try EncoderRig()
        #expect(await rig.run { rig.streamer.hasEncoder && rig.frames.withLock { $0.count } >= 2 })
        rig.refuse(kVTInvalidSessionErr)
        // dropped, made again at once (the first remake), refused again, dropped: the window starts after the second drop
        #expect(await rig.run { rig.streamer.recovery.drops >= 2 }, "the remade session was not refused and dropped")
        await rig.run(previewFrames: 20)
        #expect(rig.streamer.recovery == (2, 1), "a remake within the bound")
        #expect(!rig.streamer.hasEncoder)
        #expect(rig.endLines == 0, "a late frame of a dropped session ended the loss")
        rig.clock.withLock { $0 += 1 }
        #expect(await rig.run { rig.streamer.recovery.remakes == 2 }, "no remake once the bound passed")
        rig.refuse(nil)
        rig.clock.withLock { $0 += 1 }
        let before = rig.frames.withLock { $0.count }
        #expect(await rig.run { rig.frames.withLock { $0.dropFirst(before).contains(true) } }, "no key frame once the encoder takes frames again")
        #expect(rig.lossLines == 1, "a second loss line while the loss was open")
        #expect(rig.endLines == 1)
        let levels = rig.lines.levels.withLock { $0 }
        #expect(levels["preview encoder lost; making a new one"] == .warning && levels["preview encoder delivering again"] == .warning)
        let log = rig.lines.all.withLock { $0 }
        let lost = try #require(log.firstIndex { $0.hasPrefix("preview encoder lost") })
        let end = try #require(log.firstIndex { $0.hasPrefix("preview encoder delivering again") })
        #expect(!log[lost..<end].contains { $0.hasPrefix("preview encoder ready") }, "a session made during the loss logged ready")
        // the next loss within the minute and its recovery: no pair, so a session that flaps logs one pair a minute
        // (main logged a pair per cycle)
        let drops = rig.streamer.recovery.drops
        rig.refuse(kVTInvalidSessionErr)
        #expect(await rig.run { rig.streamer.recovery.drops > drops })
        rig.refuse(nil)
        rig.clock.withLock { $0 += 1 }
        let again = rig.frames.withLock { $0.count }
        #expect(await rig.run { rig.frames.withLock { $0.dropFirst(again).contains(true) } })
        #expect(rig.lossLines == 1 && rig.endLines == 1, "a pair within the minute of the first")
        // a minute after the first loss line: the next loss logs its pair again
        rig.clock.withLock { $0 += 60 }
        rig.refuse(kVTInvalidSessionErr)
        #expect(await rig.run { rig.lossLines == 2 }, "no loss line a minute after the first")
        rig.refuse(nil)
        rig.clock.withLock { $0 += 1 }
        #expect(await rig.run { rig.endLines == 2 }, "no end line for the second loss line")
    }

    /// B42: a subscriber that joins a running stream (a viewer moved at a show-mode entry or leave, a rebalance) gets no
    /// delta frame before its `stream` description: frames wait for a key frame, forced at once, which goes after the
    /// description. Time is the tick count.
    @Test func aJoiningSubscriberStartsAtAForcedKeyFrame() async throws {
        let context = try MetalContext()
        let (compositor, parameters) = try makeCompositor(context, size: (320, 180))
        let streamer = try PreviewStreamer(context: context, width: 320, height: 180, fps: 30, canvasFPS: 60, parameters: parameters, logger: testLogger)
        let (store, auth) = testStore(layers: 1) { _, _ in }
        let server = StateServer(store: store, auth: auth, caps: ["schema": 1], logger: testLogger)
        let viewer = StateServer.Connection(server: server, cookieRole: nil)
        let frames = Mutex<[(key: Bool, waiting: Bool?)]>([])
        streamer.onFrame = { [streamer] payload, _ in
            let waiting = streamer.subscriberList.first?.waiting
            frames.withLock { $0.append((payload[0] == 1, waiting)) }
        }
        streamer.alwaysEncode = true
        compositor.previewTap = { canvas, buffer, target, _ in streamer.tap(canvas: canvas, commandBuffer: buffer, target: target) }
        var tick = 0
        func run(_ n: Int) async {
            for _ in 0..<n {
                compositor.tick(target: 1 + Double(tick) / 60, drawable: nil)
                tick += 1
                await waitUntil { streamer.framesInFlight == 0 }
            }
        }
        await run(2)
        await waitUntil(.seconds(60)) { streamer.hasEncoder }
        await run(12)  // past the session's first key frame: deltas now (a 30-frame GOP)
        await waitUntil { frames.withLock { $0.count } >= 4 }
        let before = frames.withLock { $0.count }
        streamer.subscribe(.init(connection: viewer, stream: 1, jpeg: false))
        #expect(streamer.subscriberList.first?.waiting == true)
        await run(8)
        #expect(await waitUntil { streamer.subscriberList.first?.waiting == false })
        let after = frames.withLock { Array($0[before...]) }
        let start = try #require(after.firstIndex { $0.waiting == false })
        #expect(after[start].key, "it starts at a key frame")
        #expect(start <= PreviewStreamer.maxInFlight, "forced: within the frames already on their way, not at the next 1 s GOP (\(after))")
        #expect(after[..<start].allSatisfy { !$0.key }, "an earlier key frame would have started it")
    }

    /// B42: who gets an access unit. Waiting subscribers only a key frame with a description to send first.
    @Test func waitingSubscribersGetOnlyAKeyFrameWithItsDescription() throws {
        let (store, auth) = testStore(layers: 1) { _, _ in }
        let server = StateServer(store: store, auth: auth, caps: ["schema": 1], logger: testLogger)
        var running = PreviewStreamer.Subscriber(connection: StateServer.Connection(server: server, cookieRole: nil), stream: 1, jpeg: false)
        var joining = running
        joining.stream = 2
        joining.waiting = true
        running.waiting = false
        let streams = { (subs: [PreviewStreamer.Subscriber]) in subs.map(\.stream) }
        let delta = PreviewStreamer.route([running, joining], key: false, description: true)
        #expect(streams(delta.start) == [] && streams(delta.send) == [1])
        let key = PreviewStreamer.route([running, joining], key: true, description: true)
        #expect(streams(key.start) == [2] && streams(key.send) == [1, 2])
        let none = PreviewStreamer.route([running, joining], key: true, description: false)
        #expect(streams(none.start) == [] && streams(none.send) == [1], "no description yet: it waits on")
    }

    /// B302: with the preview queue stalled, the tap hands at most 4 pixel buffers to it (`maxInFlight`) and skips the other
    /// frames (`skipped`); once the queue runs again, frames go through. On the old code every preview frame took a new buffer.
    @Test func aStalledPreviewQueueHoldsAtMostFourFrames() async throws {
        let context = try MetalContext()
        let (compositor, parameters) = try makeCompositor(context, size: (320, 180))
        let streamer = try PreviewStreamer(context: context, width: 320, height: 180, fps: 60, canvasFPS: 60, parameters: parameters, logger: testLogger)
        streamer.alwaysEncode = true  // every tick a preview frame
        compositor.previewTap = { canvas, buffer, target, _ in streamer.tap(canvas: canvas, commandBuffer: buffer, target: target) }
        let gate = DispatchSemaphore(value: 0)
        streamer.queue.async { gate.wait() }  // the stall
        for i in 0..<10 { compositor.tick(target: 1 + Double(i) / 60, drawable: nil) }
        #expect(streamer.framesIn.load(ordering: .relaxed) == 4)
        #expect(streamer.skipped.load(ordering: .relaxed) == 6)
        gate.signal()
        var ticks = 10
        let resumed = await waitUntil {
            compositor.tick(target: 1 + Double(ticks) / 60, drawable: nil)
            ticks += 1
            return streamer.framesIn.load(ordering: .relaxed) > 4
        }
        #expect(resumed, "no frame after the queue ran again")
    }

    /// B66: no VideoToolbox session at init (engine start makes the canvas streamer); JPEG works without one, the first
    /// H.264 subscriber makes it, the last one leaving releases it, and a streamer that never had one goes away fine.
    @Test func theH264SessionIsMadeOnTheFirstH264SubscriberAndReleasedWithTheLast() async throws {
        let rig = try PreviewHubTests.Rig()
        let streamer = rig.hub.canvas
        #expect(!streamer.hasEncoder, "init makes no encoder")
        let viewer = rig.connection()
        #expect(rig.attach("canvas", viewer, stream: 1, jpeg: true))
        for _ in 0..<50 where streamer.latestJPEG.withLock({ $0 }) == nil {
            rig.tick(12)
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(streamer.latestJPEG.withLock { $0 } != nil, "JPEG before any H.264 subscriber")
        #expect(streamer.jpegOut.load(ordering: .relaxed) > 0 && streamer.jpegFailed.load(ordering: .relaxed) == 0)
        #expect(streamer.jpegDropped.load(ordering: .relaxed) > 0, "the rig's connection has no socket: each send is refused")
        #expect(!streamer.hasEncoder)
        #expect(rig.attach("canvas", viewer, stream: 2))
        await waitUntil(.seconds(60)) { streamer.hasEncoder }  // made on a utility-QoS queue: 9 s and more in a parallel suite run (the engine logs its ms)
        #expect(streamer.hasEncoder, "the first H.264 subscriber makes the encoder")
        rig.hub.remove(connection: viewer, stream: 2)
        #expect(!streamer.hasEncoder, "released with the last H.264 subscriber")
        #expect(streamer.hasSubscribers, "the JPEG viewer stays")
        // never had a session: deinit has nothing to invalidate
        weak var gone: PreviewStreamer?
        do {
            let parameters = TripleBuffer { ParameterSnapshotSlot(maxLayers: 1) }
            let unused = try PreviewStreamer(context: rig.context, width: 320, height: 180, fps: 30, canvasFPS: 60, parameters: parameters, logger: testLogger)
            gone = unused
            #expect(!unused.hasEncoder)
        }
        #expect(gone == nil)
    }
}
