// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import FanousCore
import Foundation
import Logging
import Metal
import QuartzCore
import Synchronization
import Testing

@testable import FanousEngine

/// Work that nobody sees is not done: unwatched ticks, unchanged pictures, generators that cannot change.
@Suite(.serialized)
struct CompositorIdleTests {
    /// B11: the shader clock's wrap is a whole number of strobe cycles for every 8-bit rate step (1 + 29k/255 Hz), in the
    /// shader's Float arithmetic; an hour (the old wrap) is not: k = 6 (1.68 Hz) jumped 8/17 of a cycle there.
    @Test func strobePhaseIsContinuousAcrossTheClockWrap() {
        func jump(_ wrap: Double, _ k: Int) -> Float {
            let a = Float(Float(100 * Double(k) / 255) / 100)  // the parameter's path: percent in Double, Float, / 100 (ParameterSnapshot)
            let rate = 1 + 29 * a
            let phase = (Float(wrap) * rate).truncatingRemainder(dividingBy: 1)
            return min(phase, 1 - phase)
        }
        for k in 0...255 { #expect(jump(Compositor.timeWrap, k) < 0.002, "rate step \(k)") }
        #expect(jump(3600, 6) > 0.4)
    }

    static let width = 160, height = 90

    /// A compositor with one layer showing a solid still, parameters at intensity 1.
    struct Rig {
        let context: MetalContext
        let compositor: Compositor
        let layer: RenderLayer
        let parameters: TripleBuffer<ParameterSnapshotSlot>
        let metrics = MetricsRing(capacity: 256)
        var sequence: UInt64 = 1

        init(playback: LayerPlayback? = nil, idleWork: Bool, offscreen: Bool, size: (Int, Int) = (CompositorIdleTests.width, CompositorIdleTests.height)) throws {
            context = try MetalContext()
            (compositor, parameters) = try makeCompositor(context, size: size, metrics: metrics)
            layer = .playing(try playback ?? Self.stillPlayback(context))
            compositor.setLayers([layer])
            compositor.skipsIdleWork = idleWork
            if offscreen { compositor.attachOffscreenOutput(size) }
            setIntensity(1)
        }

        static func stillPlayback(_ context: MetalContext) throws -> LayerPlayback {
            LayerPlayback(key: MediaKey(folder: 1, file: 1), still: try .rgba(context.device, 16, 9, [UInt8](repeating: 200, count: 16 * 9 * 4)))
        }

        mutating func setIntensity(_ value: Float) {
            sequence += 1
            let sequence = sequence
            parameters.write { slot in
                slot.sequence = sequence
                slot.layers[0].play(intensity: value)
            }
        }

        func tick(_ n: Int, from start: Int = 0) {
            for i in 0..<n { compositor.tick(target: 3600 + Double(start + i) / 60, drawable: nil) }
        }

        /// Green channel at the centre of the offscreen output (blocks until the GPU is done).
        func centre() -> Int {
            let image = compositor.readbackOutput()
            return Int(image.bgra[(image.height / 2 * image.width + image.width / 2) * 4 + 1])
        }
    }

    /// B314: headless ticking keeps up to 8 command buffers in flight, and each tick writes its own uniform set, so no set is
    /// rewritten while a buffer that read it is still uncompleted. The GPU is held by a command buffer that waits for an
    /// event; each tick copies its canvas on its own command buffer. Eight ticks run on without waiting; the ninth reuses
    /// the first tick's set and waits for that buffer (the ring's own wait) before it writes. Before, the uniforms rotated
    /// through three sets: each buffer drew with the last of the ticks that shared its set (three or six later), only the
    /// last three with their own.
    @Test func headlessTicksNeverRewriteUniformsTheGPUHasNotRead() async throws {
        let rig = try Rig(idleWork: false, offscreen: true)
        let device = rig.context.device
        let bytesPerRow = Self.width * 8  // rgba16Float
        let ticks = 9
        let copies = try (0..<ticks).map { _ in try #require(device.makeBuffer(length: bytesPerRow * Self.height, options: .storageModeShared)) }
        let gate = try #require(device.makeSharedEvent())
        let hold = try #require(rig.context.queue.makeCommandBuffer())
        hold.encodeWaitForEvent(gate, value: 1)
        hold.commit()
        defer { gate.signaledValue = 1 }  // never leave the rig's queue blocked
        let ticked = Atomic<Int>(0)
        rig.compositor.canvasPublished = { canvas, buffer in
            guard let blit = buffer.makeBlitCommandEncoder() else { return }
            blit.copy(
                from: canvas, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0), sourceSize: MTLSize(width: Self.width, height: Self.height, depth: 1),
                to: copies[ticked.load(ordering: .relaxed)], destinationOffset: 0, destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * Self.height)
            blit.endEncoding()
        }
        let intensities: [Float] = (1...ticks).map { Float($0) / Float(ticks) }
        let (compositor, parameters) = (rig.compositor, rig.parameters)
        Thread {
            for (i, intensity) in intensities.enumerated() {
                parameters.write { slot in
                    slot.sequence = UInt64(100 + i)
                    slot.layers[0].play(intensity: intensity)
                }
                compositor.tick(target: 3600 + Double(i) / 60, drawable: nil)
                ticked.wrappingAdd(1, ordering: .relaxed)
            }
        }.start()
        #expect(await waitUntil(.seconds(5)) { ticked.load(ordering: .relaxed) == 8 }, "eight buffers in flight: no tick waited for the GPU")
        // the ninth tick reuses the first tick's set: it must wait for that buffer, which the held GPU has not run
        #expect(!(await waitUntil(.milliseconds(200)) { ticked.load(ordering: .relaxed) > 8 }), "the ninth tick did not wait for the first buffer")
        let whileHeld = ticked.load(ordering: .relaxed)
        gate.signaledValue = 1
        #expect(await waitUntil(.seconds(5)) { ticked.load(ordering: .relaxed) == ticks })
        let done = try #require(rig.context.queue.makeCommandBuffer())
        done.commit()
        #expect(await waitUntil(.seconds(5)) { done.status == .completed }, "the queue drained")
        // the centre's green, which the layer intensity scales (the last tick at 100 % wrote its own uniforms last)
        let greens = copies.map { Float($0.contents().assumingMemoryBound(to: Float16.self)[(Self.height / 2 * Self.width + Self.width / 2) * 4 + 1]) }
        print("B314: ticks done while the GPU was held: \(whileHeld), canvas greens \(greens)")
        for (green, intensity) in zip(greens, intensities) { #expect(abs(green - greens[ticks - 1] * intensity) < 0.01, "\(greens)") }
    }

    /// A bottom-up frame (Syphon) is sampled with v0 and v1 swapped, and the crop sides swap with them.
    @Test func bottomUpFramesSampleFlipped() {
        #expect(Compositor.uvRect(cropLeft: 0, cropTop: 0, cropRight: 0, cropBottom: 0, bottomUp: false) == SIMD4(0, 0, 1, 1))
        #expect(Compositor.uvRect(cropLeft: 0, cropTop: 0, cropRight: 0, cropBottom: 0, bottomUp: true) == SIMD4(0, 1, 1, 0))
        // 10 % off the top of the picture: v0 moves down from the top in Metal order, up from v = 1 in GL order
        #expect(Compositor.uvRect(cropLeft: 0.2, cropTop: 0.1, cropRight: 0.3, cropBottom: 0.4, bottomUp: false) == SIMD4(0.2, 0.1, 0.7, 0.6))
        #expect(Compositor.uvRect(cropLeft: 0.2, cropTop: 0.1, cropRight: 0.3, cropBottom: 0.4, bottomUp: true) == SIMD4(0.2, 0.9, 0.7, 0.4))
    }

    @Test func unwatchedTicksEncodeNothingAndTheFirstWatchedFrameIsComplete() throws {
        let rig = try Rig(idleWork: true, offscreen: false)
        rig.tick(30)
        #expect(rig.compositor.idleTicks.load(ordering: .relaxed) == 30)
        #expect(rig.compositor.completed.load(ordering: .relaxed) == 0, "no command buffer for an unwatched canvas")
        #expect(rig.metrics.summary(seconds: 10, now: 3601).idle == 30, "frames still counted, marked idle")
        // somebody starts watching: the very next canvas holds the picture
        rig.compositor.previewWanted = { true }
        rig.compositor.tick(target: 3600.6, drawable: nil)
        let canvas = rig.compositor.readback()
        let mid = (canvas.height / 2 * canvas.width + canvas.width / 2) * 4
        #expect(canvas.rgba[mid] > 150, "first watched frame is complete, got \(canvas.rgba[mid])")
    }

    /// B105: later ticks book finished command buffers (no completion handler): the records get their GPU time and
    /// `completed` catches up while ticking.
    @Test func ticksBookFinishedCommandBuffers() throws {
        let rig = try Rig(idleWork: false, offscreen: true)
        rig.tick(10)
        _ = rig.centre()  // the GPU is done with all 10
        var ticked = 10
        while rig.compositor.completed.load(ordering: .relaxed) < 10 && ticked < 15 {
            rig.tick(1, from: ticked)
            ticked += 1
        }
        #expect(rig.compositor.completed.load(ordering: .relaxed) >= 10, "booked within \(ticked - 10) more ticks")
        let records = rig.metrics.recent(seconds: 10, now: 3601)
        #expect(records.count == ticked)
        #expect(records.prefix(10).filter(\.complete).count == 10, "the first 10 records have their GPU time")
        #expect(rig.compositor.gpuErrors.load(ordering: .relaxed) == 0)
    }

    /// B275: a display driver whose `nextDrawable()` returns nil still ticks the compositor and counts the miss; before, it
    /// returned without ticking. A layer with no device hands out nil at once (0.1 ms measured), so the test waits out no
    /// 1 s timeout; nothing is on screen and no output is bound. The stop joins the driver's thread.
    @Test func aDisplayDriverWithoutDrawablesStillTicksAndCountsTheMisses() async throws {
        let rig = try Rig(idleWork: false, offscreen: false)
        let driver = DrawableLoopDriver(layer: CAMetalLayer(), fps: 60, compositor: rig.compositor)
        let ticks = { rig.compositor.ticks.load(ordering: .relaxed) }, missed = { rig.compositor.missedDrawables.load(ordering: .relaxed) }
        let ran = await waitUntil { ticks() >= 2 && missed() >= 2 }
        let stopped = driver.stop(timeout: 10)
        #expect(ran, "ticks \(ticks()), missed \(missed())")
        #expect(stopped, "the driver's thread exited")
    }

    @Test func handOffStillRunsWhileUnwatched() throws {
        let rig = try Rig(idleWork: true, offscreen: false)
        let next = try Rig.stillPlayback(rig.context)
        rig.layer.pending.withLock { box in
            box.set = true
            box.playback = next
        }
        rig.tick(2)
        #expect(rig.layer.current === next, "the loader's playback was taken while idle")
        #expect(rig.compositor.idleTicks.load(ordering: .relaxed) == 2)
    }

    @Test func anUnchangedPictureIsNotDrawnAgain() throws {
        var rig = try Rig(idleWork: true, offscreen: true)
        rig.tick(10)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) == 9, "first tick draws, the rest reuse")
        let before = rig.centre()
        #expect(before > 150)
        rig.setIntensity(0.5)
        rig.tick(1, from: 10)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) == 9, "a parameter change draws")
        #expect(rig.centre() < before - 30, "the new intensity is on screen")
        rig.tick(5, from: 11)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) == 14)
        // at least one real redraw per second
        rig.tick(200, from: 20)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) < 14 + 200 - 2)
    }

    /// Printed, not asserted: GPU time of 600 ticks of a 1080p still, watched (drawn every tick / reused) and unwatched.
    /// `FANOUS_BENCH=1 scripts/test.sh --filter printIdleSavings`.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["FANOUS_BENCH"] != nil)) func printIdleSavings() throws {
        func run(idleWork: Bool, offscreen: Bool) throws -> (cpu: Double, gpu: Double) {
            let rig = try Rig(idleWork: idleWork, offscreen: offscreen, size: (1920, 1080))
            rig.tick(30)
            if offscreen { _ = rig.centre() }
            let start = CACurrentMediaTime()
            rig.tick(600, from: 30)
            let wall = CACurrentMediaTime() - start
            _ = rig.compositor.readback()
            let summary = rig.metrics.summary(seconds: 1e9, now: 1e9)
            return (wall / 600 * 1000, summary.gpuP50)
        }
        let always = try run(idleWork: false, offscreen: true)
        let reuse = try run(idleWork: true, offscreen: true)
        let unwatched = try run(idleWork: true, offscreen: false)
        print(String(format: "TIMING 1080p still per tick: every tick drawn cpu %.3f ms gpu p50 %.3f ms | reused cpu %.3f ms gpu p50 %.3f ms | unwatched cpu %.3f ms", always.cpu, always.gpu, reuse.cpu, reuse.gpu, unwatched.cpu))
    }

    @Test func withoutTheEngineFlagEveryTickDraws() throws {
        let rig = try Rig(idleWork: false, offscreen: true)
        rig.tick(5)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) == 0)
        #expect(rig.compositor.idleTicks.load(ordering: .relaxed) == 0)
    }

    @Test func staticGeneratorsDrawOnceTheClockOncePerSecondTheRestEveryFrame() throws {
        let context = try MetalContext()
        func draws(_ file: Int, ticks: Int) throws -> Int {
            let generator = try #require(GeneratorSource(context: context, file: file, width: Self.width, height: Self.height))
            let rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: file), live: generator), idleWork: false, offscreen: true)
            rig.tick(ticks)
            return generator.encodeCount
        }
        #expect(try draws(101, ticks: 20) == 1, "grid: only the creation draw")
        #expect(try draws(107, ticks: 20) == 1)
        #expect(try draws(110, ticks: 20) == 21, "test card: every frame")
        #expect(try draws(111, ticks: 20) == 21)
        #expect(try draws(113, ticks: 20) == 21)
        let clock = try draws(112, ticks: 20)
        #expect(clock >= 2 && clock <= 3, "clock: once per wall-clock second, got \(clock)")
    }

    /// B56: a static generator and the clock between its seconds let the canvas be reused; a moving generator never does.
    @Test func staticGeneratorsAndTheClockLetTheCanvasBeReused() throws {
        let context = try MetalContext()
        func reused(_ file: Int, ticks: Int) throws -> Int {
            let generator = try #require(GeneratorSource(context: context, file: file, width: Self.width, height: Self.height))
            let rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: file), live: generator), idleWork: true, offscreen: true)
            rig.tick(ticks)
            return rig.compositor.reusedCanvases.load(ordering: .relaxed)
        }
        #expect(try reused(101, ticks: 10) == 9, "grid: the first tick draws, the rest reuse")
        #expect(try reused(110, ticks: 10) == 0, "test card: every tick draws")
        let clock = try reused(112, ticks: 10)
        #expect(clock >= 7, "clock: reused except when the second changes, got \(clock)")
        // the second-change path itself: a clock whose drawn second is behind the wall clock draws on the next tick
        let generator = try #require(GeneratorSource(context: context, file: 112, width: Self.width, height: Self.height))
        let rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: 112), live: generator), idleWork: true, offscreen: true)
        rig.tick(3)
        let (reusedBefore, drawsBefore) = (rig.compositor.reusedCanvases.load(ordering: .relaxed), generator.encodeCount)
        generator.drawnSecond -= 1
        rig.tick(1, from: 3)  // targets move forward: a target behind the last tick's is a stopped driver's, skipped (B276)
        #expect(rig.compositor.reusedCanvases.load(ordering: .relaxed) == reusedBefore && generator.encodeCount == drawsBefore + 1)
    }

    @Test func aGeneratorOnAnInvisibleLayerIsNotRedrawnUntilItShows() throws {
        let context = try MetalContext()
        let generator = try #require(GeneratorSource(context: context, file: 110, width: Self.width, height: Self.height))
        var rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: 110), live: generator), idleWork: false, offscreen: true)
        rig.setIntensity(0)
        rig.tick(10)
        #expect(generator.encodeCount == 1)
        rig.setIntensity(1)
        rig.tick(1, from: 10)
        #expect(generator.encodeCount == 2, "drawn in the tick it becomes visible")
    }

    /// B309 review: a master takes over from the headless driver: once it joined, the compositor forgets the set it drew
    /// last. Every rebind with the master display unchanged takes the same path with no headless driver: then nothing
    /// may be forgotten, as the master's own driver is ticking (the forget would race its tick). Before, `headless?.stop()
    /// == false` was false for a nil driver too, and every mapping edit forgot.
    @MainActor @Test func onlyAJoinedHeadlessDriverMakesTheCompositorForgetItsSet() throws {
        let rig = try Rig(idleWork: false, offscreen: false)
        let coordinator = OutputCoordinator(compositor: rig.compositor, context: rig.context, fps: 60, displays: [], logger: testLogger)
        coordinator.apply(outputs: [], clockMaster: nil)  // no display: the headless driver ticks
        defer { coordinator.stop() }
        let before = coordinator.drawnSetForgets
        coordinator.stopHeadless(display: "test")
        #expect(coordinator.drawnSetForgets == before + 1, "the headless driver joined: forgotten once")
        coordinator.stopHeadless(display: "test")  // a rebind with the master unchanged: no headless driver
        #expect(coordinator.drawnSetForgets == before + 1, "no headless driver: nothing forgotten")
    }

    /// B309 review: a driver whose stop did not join (a tick over 1 s) is a stray. While it may still tick, no forget runs,
    /// even with no driver reference left; asking it again does not wait (one hung thread must not freeze the main actor
    /// at every later forget); and a canvas reconfigure is refused, so its textures are not replaced under that thread.
    /// Once the stray has exited, the next forget runs.
    @MainActor @Test func aStrayDriverKeepsTheCompositorsSet() throws {
        let rig = try Rig(idleWork: false, offscreen: false)
        let coordinator = OutputCoordinator(compositor: rig.compositor, context: rig.context, fps: 60, displays: [], logger: testLogger)
        coordinator.apply(outputs: [], clockMaster: nil)  // the headless driver ticks
        defer { coordinator.stop() }
        let hang = DispatchSemaphore(value: 0), entered = DispatchSemaphore(value: 0)
        let stuck = PacedThread(name: "test.stuck", hz: 60) { _ in  // a tick that hangs
            entered.signal()
            _ = hang.wait(timeout: .now() + 30)
        }
        entered.wait()
        #expect(!coordinator.stopTicking(stuck.stop(timeout:)), "its stop does not join: a stray")
        let before = coordinator.drawnSetForgets
        let start = ContinuousClock.now
        coordinator.stopHeadless(display: "test")
        let asked = ContinuousClock.now - start
        #expect(coordinator.drawnSetForgets == before, "a stray may still tick: nothing forgotten")
        #expect(asked < .milliseconds(500), "asking the stray did not wait: \(asked)")
        #expect(throws: RenderError.self, "no new canvases under a stray") {
            try coordinator.setCanvases(.init(fps: 60, canvases: [.init(id: 1, width: Self.width, height: Self.height)]))
        }
        hang.signal()
        #expect(stuck.stop(timeout: 2), "the stray exits")
        try coordinator.setCanvases(.init(fps: 60, canvases: [.init(id: 1, width: Self.width, height: Self.height)]))
        #expect(coordinator.drawnSetForgets > before, "the stray joined: the reconfigure forgets")
    }

    /// B276: a driver whose stop did not join is a stray, and the coordinator starts the next one anyway (here the headless
    /// driver, in the rebind after a refused canvas change). While the stray is inside a tick, the new driver's ticks return
    /// at once and are counted; once it has left, the new driver ticks. Before, both threads ran the tick's state (in-flight
    /// ring, uniform sets, layers) at the same time: the new driver's tick ran while the stray's was blocked in it.
    @MainActor @Test func aNewDriverDoesNotTickWhileAStrayIsInsideATick() async throws {
        final class Probe: Sendable {
            /// `stuck`: the thread held inside its tick (0 = none yet); `overlapped`: another thread's tick reached here meanwhile.
            let state = Mutex((armed: false, stuck: UInt(0), inside: false, overlapped: false))
            let hang = DispatchSemaphore(value: 0)
        }
        let rig = try Rig(idleWork: false, offscreen: true)  // every tick encodes, so every tick reaches `canvasPublished`
        let compositor = rig.compositor
        let probe = Probe()
        compositor.canvasPublished = { @Sendable _, _ in  // render thread; the first tick after arming hangs inside the tick, as on a GPU wait
            let me = UInt(bitPattern: pthread_self())
            let hold = probe.state.withLock { s in
                if s.inside, s.stuck != me { s.overlapped = true }
                guard s.armed, s.stuck == 0 else { return false }
                s.stuck = me
                s.inside = true
                return true
            }
            guard hold else { return }
            _ = probe.hang.wait(timeout: .now() + 30)
            probe.state.withLock { $0.inside = false }
        }
        let coordinator = OutputCoordinator(compositor: compositor, context: rig.context, fps: 60, displays: [], logger: testLogger)
        coordinator.apply(outputs: [], clockMaster: nil)  // the headless driver ticks
        defer { coordinator.stop() }
        probe.state.withLock { $0.armed = true }
        #expect(await waitUntil { probe.state.withLock { $0.inside } }, "the headless driver's tick hangs")
        let ticksAtStuck = compositor.ticks.load(ordering: .relaxed)
        #expect(throws: RenderError.self, "its stop does not join: a stray, and the canvas change is refused") {
            try coordinator.setCanvases(.init(fps: 60, canvases: [.init(id: 1, width: Self.width, height: Self.height)]))
        }
        // the rebind after the refusal started a new headless driver: its ticks are turned away while the stray is inside one
        #expect(
            await waitUntil { compositor.overlappingTicks.load(ordering: .relaxed) >= 3 || probe.state.withLock { $0.overlapped } },
            "the new driver tried to tick")
        #expect(!probe.state.withLock { $0.overlapped }, "a second thread ran the tick while the stray was inside it")
        #expect(compositor.ticks.load(ordering: .relaxed) == ticksAtStuck, "no tick began while the stray was inside one")
        probe.hang.signal()
        #expect(await waitUntil { compositor.ticks.load(ordering: .relaxed) >= ticksAtStuck + 3 }, "the stray left: the new driver ticks")
        #expect(!probe.state.withLock { $0.overlapped })
    }

    /// An output bound to a display that has no `NSScreen` yet (a hot-plug window: the display is listed, its screen not)
    /// makes that display the clock master, which then gets no window and no driver. Before, nothing ticked the compositor
    /// at all (clocks, audio, preview, Syphon) until the next rebind; the headless driver now runs until a master driver does.
    @MainActor @Test func aMasterDisplayWithoutAScreenLeavesTheHeadlessDriverTicking() async throws {
        let rig = try Rig(idleWork: false, offscreen: false)
        let compositor = rig.compositor
        let absent = DisplayInfo(  // an id no NSScreen has: no window is opened
            id: 0x7EAD_BEEF, uuid: "no-screen", name: "No screen", pixelWidth: 1920, pixelHeight: 1080, scale: 1, hz: 60, isMain: false, isBuiltin: false,
            modes: [])
        let coordinator = OutputCoordinator(compositor: compositor, context: rig.context, fps: 60, displays: [absent], logger: testLogger)
        var output = OutputConfig(id: 1)
        output.display = DisplayIdentity(uuid: "no-screen", name: "No screen")
        var statuses: [OutputStatus] = []
        coordinator.onStatus = { statuses = $0 }
        coordinator.apply(outputs: [output], clockMaster: 1)
        defer { coordinator.stop() }
        let start = compositor.ticks.load(ordering: .relaxed)
        #expect(await waitUntil { compositor.ticks.load(ordering: .relaxed) >= start + 5 }, "the compositor ticks without a master window")
        #expect(statuses.map(\.state) == [.lost] && statuses.first?.display == "No screen", "its output shows as lost, not missing: \(statuses)")
    }

    /// A headless tick with nothing watching skips the canvas; while secondary displays are bound (they present the latest
    /// canvas, and with a screenless master the headless driver ticks for them) it renders.
    @Test func boundSecondaryDisplaysMakeAHeadlessTickRender() throws {
        let rig = try Rig(idleWork: true, offscreen: false)
        rig.tick(3)
        let idle = rig.compositor.idleTicks.load(ordering: .relaxed)
        #expect(idle > 0, "nothing watches: idle")
        rig.compositor.secondaryOutputs.store(true, ordering: .relaxed)
        rig.tick(3, from: 3)
        #expect(rig.compositor.idleTicks.load(ordering: .relaxed) == idle, "a secondary display presents the canvas: rendered")
    }

    /// AppKit can list a hot-plugged display's screen after CoreGraphics' callbacks settled; its own notification then
    /// reports the change, but only when the set of screens differs (it is also sent for the menu bar and the Dock).
    @MainActor @Test func aScreenListChangeAfterTheCallbacksIsReported() async throws {
        let manager = DisplayManager(logger: testLogger)
        var reports = 0
        manager.onChange = { _ in reports += 1 }
        manager.start()
        defer { manager.stop() }
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        try await Task.sleep(for: .milliseconds(600))
        #expect(reports == 0, "the same screens: no rebind")
        manager.lastScreens = []  // a screen appeared since the last report
        NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: nil)
        #expect(await waitUntil { reports == 1 }, "a different screen set: reported once, after the 300 ms settle")
    }

    /// B31: the headless loop of an output coordinator without displays keeps running through a canvas change, at the
    /// new size and rate; a canvas that cannot be made leaves the old one running.
    @MainActor @Test func setCanvasesRunsTheCompositorAtTheNewSizeAndRate() async throws {
        let rig = try Rig(idleWork: false, offscreen: false)
        let compositor = rig.compositor
        let coordinator = OutputCoordinator(compositor: compositor, context: rig.context, fps: 60, displays: [], logger: testLogger)
        coordinator.apply(outputs: [], clockMaster: nil)
        defer { coordinator.stop() }
        func ticksAdvance() async throws {
            let start = compositor.completed.load(ordering: .relaxed)
            await waitUntil { compositor.completed.load(ordering: .relaxed) >= start + 5 }
            #expect(compositor.completed.load(ordering: .relaxed) >= start + 5, "the render loop runs")
        }
        try await ticksAdvance()

        try coordinator.setCanvases(.init(fps: 50, canvases: [.init(id: 1, width: 320, height: 180)]))
        try await ticksAdvance()
        let canvas = compositor.readback()
        #expect((canvas.width, canvas.height, compositor.fps) == (320, 180, 50))
        #expect(canvas.rgba[(canvas.height / 2 * canvas.width + canvas.width / 2) * 4] > 150, "the layer is drawn on the new canvas")

        // a canvas that cannot be made: refused before anything changes, the loop runs on at the old size and rate
        #expect(throws: RenderError.self) { try coordinator.setCanvases(.init(fps: 60, canvases: [.init(id: 1, width: 20_000, height: 180)])) }
        try await ticksAdvance()
        #expect((compositor.latestCanvas.width, compositor.canvasSizeSnapshot.width, compositor.fps) == (320, 320, 50))
    }

    /// B31: a generator on a layer follows the canvas size; new ones are made at the snapshot size.
    @Test func generatorsFollowTheCanvasSize() throws {
        let context = try MetalContext()
        let generator = try #require(GeneratorSource(context: context, file: 110, width: Self.width, height: Self.height))
        let rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: 110), live: generator), idleWork: false, offscreen: false)
        rig.tick(2)
        try rig.compositor.reconfigure(.init(fps: 25, canvases: [.init(id: 1, width: 320, height: 240)]))
        #expect(rig.compositor.canvasSizeSnapshot == (320, 240))
        let canvas = rig.compositor.readback()
        #expect(canvas.width == 320 && canvas.rgba.allSatisfy { $0 == 0 || $0 == 255 }, "new canvases are cleared before the first tick")
        rig.tick(1, from: 2)
        #expect((generator.texture.width, generator.texture.height) == (320, 240))
        // a layer on another canvas: the generator takes that canvas's size
        try rig.compositor.reconfigure(.init(fps: 25, canvases: [.init(id: 1, width: 320, height: 240), .init(id: 2, width: 640, height: 360)]))
        rig.compositor.layerCanvas = [2]
        rig.tick(1, from: 3)
        #expect((generator.texture.width, generator.texture.height) == (640, 360))
    }

    /// B112: after a canvas change a generator draws into its new texture, not the one its render pass was made for.
    /// Colour bars (102) draw only when made and resized, so they are compared byte for byte with a fresh generator at
    /// the new size: with the re-point left out, the never-drawn texture still read as lit.
    @Test func aStaticGeneratorIsDrawnAgainAtTheNewCanvasSize() throws {
        let context = try MetalContext()
        let generator = try #require(GeneratorSource(context: context, file: 102, width: Self.width, height: Self.height))
        let rig = try Rig(playback: LayerPlayback(key: MediaKey(folder: 0, file: 102), live: generator), idleWork: false, offscreen: false)
        rig.tick(2)
        try rig.compositor.reconfigure(.init(fps: 25, canvases: [.init(id: 1, width: 320, height: 240)]))
        rig.tick(1, from: 2)
        let fresh = try #require(GeneratorSource(context: context, file: 102, width: 320, height: 240))
        #expect(generator.encodeCount == 2, "the creation draw and the one at the new size")
        #expect(try Self.bytes(generator.texture, context) == Self.bytes(fresh.texture, context))
    }

    /// The pixels of a `.private` `bgra8Unorm` texture (blocks until the GPU is done).
    static func bytes(_ texture: MTLTexture, _ context: MetalContext) throws -> [UInt8] {
        let bytesPerRow = texture.width * 4
        let buffer = try #require(context.device.makeBuffer(length: bytesPerRow * texture.height, options: .storageModeShared))
        let commandBuffer = try #require(context.queue.makeCommandBuffer())
        let blit = try #require(commandBuffer.makeBlitCommandEncoder())
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: buffer, destinationOffset: 0,
            destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * texture.height)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return Array(UnsafeBufferPointer(start: buffer.contents().assumingMemoryBound(to: UInt8.self), count: buffer.length))
    }

    /// Multiple canvases: a layer on canvas 2 is drawn there and not on canvas 1; an output slice takes its picture from
    /// the canvas it names, and a slice on a canvas that does not render stays black instead of failing.
    @Test func aLayerRendersIntoItsCanvasAndSlicesSampleTheirCanvas() throws {
        let rig = try Rig(idleWork: false, offscreen: true)
        try rig.compositor.reconfigure(.init(fps: 60, canvases: [.init(id: 1, width: Self.width, height: Self.height), .init(id: 2, width: 320, height: 240)]))
        #expect(rig.compositor.canvasIDs == [1, 2])
        func centre(_ image: (width: Int, height: Int, rgba: [UInt8])) -> UInt8 { image.rgba[(image.height / 2 * image.width + image.width / 2) * 4] }

        rig.tick(2)
        #expect(centre(rig.compositor.readback(canvas: 1)) > 150, "canvas 1 by default")
        #expect(centre(rig.compositor.readback(canvas: 2)) == 0)

        rig.compositor.layerCanvas = [2]
        rig.tick(2, from: 2)
        #expect(centre(rig.compositor.readback(canvas: 1)) == 0, "absent from canvas 1")
        let second = rig.compositor.readback(canvas: 2)
        #expect((second.width, second.height) == (320, 240) && centre(second) > 150, "present on canvas 2")
        #expect(rig.compositor.readback(canvas: 3).rgba.isEmpty)

        let compiler = OutputCompiler(device: rig.context.device)
        func show(canvas: Int) throws -> Int {
            var config = OutputConfig(id: 1)
            config.slices[0].canvas = canvas
            rig.compositor.outputSet = OutputSet(plans: [try compiler.compile(config, index: 1, drawable: (Self.width, Self.height))])
            rig.tick(1, from: 10)
            return rig.centre()
        }
        #expect(try show(canvas: 2) > 150, "the slice takes canvas 2")
        #expect(try show(canvas: 1) <= 1, "canvas 1 is black now")
        #expect(try show(canvas: 3) <= 1, "a removed canvas fails safe: black")

        // the layer leaves canvas 2: cleared in all three textures, then no longer cleared, and black whatever is read
        rig.compositor.layerCanvas = [1]
        for i in 0..<6 {
            rig.tick(1, from: 20 + i)
            #expect(centre(rig.compositor.readback(canvas: 2)) == 0, "empty canvas 2 is black (tick \(i))")
        }
        rig.compositor.layerCanvas = [2]
        rig.tick(1, from: 30)
        #expect(centre(rig.compositor.readback(canvas: 2)) > 150, "drawn again when a layer comes back")

        // removing canvas 2 again: the layer is not drawn anywhere, canvas 1 stays black, the slice on 2 is black
        try rig.compositor.reconfigure(.init(fps: 60, canvases: [.init(id: 1, width: Self.width, height: Self.height)]))
        #expect(try show(canvas: 2) <= 1)
        rig.compositor.layerCanvas = [1]
        #expect(try show(canvas: 1) > 150, "back on canvas 1")
    }

    @Test func invisibleLayersStopAskingForFramesAfterTwoSecondsAndResumeWhenVisible() {
        var hold = InvisibilityHold()
        let visible = hold.allowsRequests(visible: true, at: 0)
        let start = hold.allowsRequests(visible: false, at: 1)  // invisible since 1
        let before = hold.allowsRequests(visible: false, at: 2.9)
        let held = hold.allowsRequests(visible: false, at: 3.0)
        let stillHeld = hold.allowsRequests(visible: false, at: 60)
        let resumed = hold.allowsRequests(visible: true, at: 61)
        let again = hold.allowsRequests(visible: false, at: 62)  // a new invisible period starts a new timer
        let heldAgain = hold.allowsRequests(visible: false, at: 64.5)
        #expect(visible && start && before && !held && !stillHeld && resumed && again && !heldAgain)
    }
}
