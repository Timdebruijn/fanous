// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Metal
import QuartzCore
import simd
import Synchronization

/// Composites all layers of one canvas and, when a drawable is given, runs the
/// output pass (DESIGN.md §4.3–4.5). Allocation-free in steady state.
public final class Compositor: @unchecked Sendable {
    public let context: MetalContext
    public private(set) var fps: Double
    public let metrics: MetricsRing
    public let parameters: TripleBuffer<ParameterSnapshotSlot>
    public private(set) var layers: [RenderLayer] = []
    /// Signalled when a layer wants other media (the media loader waits on it).
    nonisolated(unsafe) public var loaderWake: DispatchSemaphore?
    /// Runs after the canvas pass on the same command buffer (Syphon output publishes the completed canvas).
    nonisolated(unsafe) public var canvasPublished: ((MTLTexture, MTLCommandBuffer) -> Void)?
    /// Without a drawable the output pass renders into this texture instead (tests, headless previews).
    nonisolated(unsafe) public var offscreenOutput: MTLTexture?
    /// Browser previews (DESIGN.md §11.3): draws the canvas into a small pixel buffer on the same command buffer. The last
    /// argument is the output set this tick draws (B110); with an output target (drawable or offscreen) its Freeze holds
    /// are already encoded, without one the tick holds nothing.
    nonisolated(unsafe) public var previewTap: ((MTLTexture, MTLCommandBuffer, Double, OutputSet?) -> Void)?
    /// Timecode for layers in the Timecode play mode (DESIGN.md §15.1); offsets in frames of the timecode rate.
    nonisolated(unsafe) public var timecode: TimecodeClock?
    /// Replaced as one reference by Control (`timecode.set`) while the tick runs (B273): taken once per tick like
    /// `layerCanvas`, without waiting; on a busy lock the tick chases with the offsets it took last.
    public var timecodeOffsets: TimecodeOffsets {
        get { timecodeOffsetsBox.withLock { $0 } }
        set { _ = timecodeOffsetsBox.withLock { old in defer { old = newValue }; return old } }  // the old value is freed after the unlock, not under it
    }
    private let timecodeOffsetsBox = Mutex(TimecodeOffsets(project: 0, layers: [:]))
    private var tickTimecodeOffsets = TimecodeOffsets(project: 0, layers: [:])
    /// Output regions of the master display (DESIGN.md §9): nil = the whole drawable shows the canvas.
    /// Replaced as one reference by Control while the tick runs (`OutputCoordinator`, writers on the main actor): taken
    /// once per tick, before its preview tap, so the tick holds its own reference while a writer drops the old set's last
    /// one; holds, preview and output pass use that set, and a swap takes effect on the next tick (B110). The tick only
    /// tries the lock and on a busy one draws the set it took last (B309).
    public var outputSet: OutputSet? {
        get { outputSetLock.withLock { $0 } }
        set { _ = outputSetLock.withLock { old in defer { old = newValue }; return old } }  // the old set is freed after the unlock, not under it
    }
    let outputSetLock = Mutex<OutputSet?>(nil)  // internal: a test holds it (B309)
    /// The set the last tick drew: the compositor thread's, except `forgetTickOutputSet`.
    private var tickOutputSet: OutputSet?

    /// Main actor, only after every driver that ticked has joined (`OutputCoordinator.forgetDrawnSet`): the next
    /// driver's first tick must not draw the previous driver's set when its first try finds the lock busy (B309 review),
    /// nor touch the `held` of a set another display's thread may now adopt as its `previous`.
    func forgetTickOutputSet() { tickOutputSet = nil }
    /// Engine only: with nothing consuming the canvas (no drawable, secondary display, preview, Syphon client or CITP stream) a tick
    /// still runs hand-off, clocks, audio and decoder requests, but encodes no GPU work. Off by default (tests read back).
    nonisolated(unsafe) public var skipsIdleWork = false
    /// True while a browser preview or CITP console wants canvas frames.
    nonisolated(unsafe) public var previewWanted: (() -> Bool)?
    /// True while a Syphon client is attached.
    nonisolated(unsafe) public var canvasPublishedWanted: (() -> Bool)?
    /// Multi-server sync (DESIGN.md §23): the group table and the packet slot. Set before the first tick.
    nonisolated(unsafe) var sync: (receiver: SyncReceiver, sender: SyncSender)?
    /// The receiver's table as this tick reads it, with this tick's local masters added as they are prepared.
    private var syncTable = SyncTable()
    /// This tick's master clocks.
    private var syncClocks: [SyncPacket.Layer] = []
    /// Written by `prepare` for the layer being prepared.
    private var syncStatus = LayerSyncStatus()
    let mappedUniformBuffers: [MTLBuffer]
    /// The uniform set (layer, output and mapped uniforms) the next tick writes. It moves with every committed tick, not
    /// with the canvas: a preset morph changes the mapped uniforms on a tick that reuses the canvas, while an earlier
    /// tick's pass may still read them. `uniformSets` of each (B314): the CPU writes a set again only after every buffer
    /// that read it has completed.
    private var uniformIndex = 0
    /// The committed buffers that may be in flight (`inFlight`, 8: the tick waits for the oldest only beyond that) plus the
    /// tick's own. With three sets, as before B314, a headless or offscreen tick under GPU load rewrote the uniforms of the
    /// buffer three ticks back before the GPU had read them; the display paths were safe behind their three drawables.
    static let uniformSets = 9
    /// 256 bytes per draw: 64 slice or test-pattern draws across the outputs of one display, then the edit overlays' own
    /// slots (`OutputPass.overlaySlots`).
    static let mappedUniformsLength = 256 * (64 + OutputPass.overlaySlots)

    /// Encoder labels made once and at least 12 characters long (B117), each costing no allocation on the compositor
    /// thread (measured): a 13–15-byte Swift `String` bridges to a fresh `NSString` on every assignment, and on macOS 27.2
    /// a shorter label ("canvas 16", "output", "preview") allocated on every assignment even as an `NSString` made once
    /// (measured 2026-11-03; none on 27.0): the allocation is in Metal's `setLabel:` with a short, tagged-pointer
    /// `NSString` (a probe calling it directly allocated 100 in 100; Swift's bridging of the same value, none).
    /// The 16-byte literal "secondary output" bridges free; "scratch mips" (12) costs none either.
    let mappedOutputLabel: NSString = "mapped output"
    let layerPreviewLabel: NSString = "layer preview"
    let thumbnailAtlasLabel: NSString = "thumbnail atlas"
    let thumbnailCopyLabel: NSString = "thumbnail copy"  // `ThumbnailStreamer`'s copy pass, per thumbnail frame
    let scratchConvertLabel: NSString = "scratch convert"
    let scratchMipsLabel: NSString = "scratch mips"  // the downsample encoder, once per tick
    let outputLabel: NSString = "output (no output set)"  // tests, fanous-bench
    nonisolated(unsafe) static let previewLabel: NSString = "preview downscale"  // `PreviewStreamer`'s pass; immutable
    /// The convert pass into a layer's scratch texture (B2): one descriptor, its texture set per layer.
    private let scratchPass = MTLRenderPassDescriptor()

    /// One canvas: its three textures (triple-buffered, one index for all canvases) and their render passes.
    final class CanvasTarget {
        let id: Int
        let width: Int
        let height: Int
        let label: NSString  // an encoder label, made once and long enough (see `mappedOutputLabel`)
        let textures: [MTLTexture]
        let passes: [MTLRenderPassDescriptor]
        /// Passes in a row that drew nothing: after three every texture is black, so an empty canvas is not cleared again.
        var emptyPasses = 0
        init(device: MTLDevice, id: Int, width: Int, height: Int) throws {
            self.id = id
            self.width = width
            self.height = height
            label = "canvas \(id) composite" as NSString
            (textures, passes) = try Compositor.makeCanvases(device: device, width: width, height: height)
        }
    }

    /// Canvas 1 first (DESIGN.md §4.3: one render pass per canvas per tick). Replaced only by `reconfigure`.
    private var targets: [CanvasTarget]
    /// Canvas id per layer index (a project setting, `layer.set`); layers beyond the list are on canvas 1, a layer on a
    /// canvas that does not exist (yet) is not drawn. Replaced as a whole by Control.
    public var layerCanvas: [Int] {
        get { layerCanvasBox.withLock { $0 } }
        set { layerCanvasBox.withLock { $0 = newValue } }
    }
    private let layerCanvasBox = Mutex<[Int]>([])
    /// `layerCanvas` as this tick reads it: taken once per tick (no lock wait on the render thread).
    private var tickLayerCanvas: [Int] = []
    /// Canvas ids that render, canvas 1 first.
    public var canvasIDs: [Int] { targets.map(\.id) }
    /// Texture index the outputs and taps of the running tick read (the drawn one, or the latest on reuse).
    private var tickIndex = 2
    private let outputPass = MTLRenderPassDescriptor()
    /// Freeze's canvas copies (B315): a spare per canvas, made here and refilled by the media loader; only for a compositor
    /// that draws outputs (`freezes`, the render service's) it makes spares; the thumbnailer's pool stays empty.
    public let freezePool: FreezePool
    private let freezes: Bool
    private let uniformBuffers: [MTLBuffer]
    private let outputUniformBuffers: [MTLBuffer]
    static let uniformStride = 256
    private let maxLayers: Int
    private var canvasIndex = 0
    private var lastTarget = 0.0
    private var lastNow = 0.0
    /// The thread that ran the last tick (the driver's); the bench counts its allocations (§4.6, B97).
    /// `pthread_t` bits, 0 before the first tick.
    package let tickThread = Atomic<UInt>(0)
    /// Held by the tick in progress (B276). A driver that did not join within its stop's 1 s (a stray) may still be
    /// ticking when the coordinator starts the next one; the second entry returns at once and is counted, so two threads
    /// never run the tick's state at the same time. A stray can be blocked inside a tick wherever the tick can wait: the
    /// GPU wait for the oldest command buffer in flight, `makeCommandBuffer()` at the queue's limit, a live source's frame
    /// slot (ADR-0002, B73), a tap (Syphon's publish takes its own lock, the preview encodes). For as long as it is, the
    /// next driver's ticks are skipped (`overlappingTicks` in `/metrics`); a block that never ends stops the ticking, where
    /// a second thread in the tick would corrupt its state.
    private let ticking = Atomic<Bool>(false)
    /// Ticks that returned at once because another thread was inside the tick (B276).
    public let overlappingTicks = Atomic<Int>(0)
    /// Ticks skipped because their target was a whole interval or more behind the last tick's: a stopped driver's late tick (B276).
    public let staleTargets = Atomic<Int>(0)
    private var lastSequence: UInt64 = 0
    /// Static-picture reuse (nothing visible changed since the canvas was last drawn): what the last drawn canvas showed.
    private var drawItems: [DrawItem] = []
    private var drawnItems: [DrawItem] = []
    private var drawnSequence: UInt64 = 0
    private var drawnTime: Float = 0
    /// The shader's clock (`texel.w`, the strobe's `fract(time * rate)`) wraps here. 255 s, not an hour (B11): the strobe
    /// rate is an 8-bit step, 1 + 29k/255 Hz, so 255 × rate = 255 + 29k is a whole number of cycles for every k and the wrap
    /// moves the phase by Float rounding only (under 0.001 cycle, the rate reaches the shader through a percent in Float); at
    /// 3600 s 240 of the 256 rates jumped, up to half a cycle. A smaller wrap also keeps the Float
    /// clock fine: about 0.0005 cycle at 30 Hz. The 255 belongs to the 8-bit grid: a 16-bit rate would need its own wrap.
    static let timeWrap: Double = 255
    /// The generators' clock (`GeneratorUniforms.time`) in seconds since the first one was drawn, wrapped at
    /// `generatorTimeWrap`. Wrapped at a day, Float steps grew to 3.9 ms after 9.1 h (7.8 ms after 18.2 h), and the test
    /// card's bar judders at 60 fps (B332).
    static func generatorTime(_ elapsed: Double) -> Float { Float(elapsed.truncatingRemainder(dividingBy: generatorTimeWrap)) }
    /// 60 s: a whole number of every period of `g.time` in `generator_fragment` (the colour sweep's `g.time * 0.05`, 20 s;
    /// the test card's bar `fract(g.time)`, 1 s), so the wrap moves neither picture; `GeneratorClockTests` pins the list.
    static let generatorTimeWrap: Double = 60
    /// Seconds as whole microseconds for a metrics record, clamped to 0…4e9, NaN to 0: a negative, infinite or NaN
    /// difference, or one past 4294.97 s (a command buffer that never started reports GPU start 0, so end − start is the
    /// host uptime), would trap the plain `UInt32` conversion on the render thread (B263).
    static func micros(_ seconds: Double) -> UInt32 { UInt32(max(0, min(seconds * 1e6, 4e9))) }  // this argument order sends NaN to 0
    /// This tick reused the last canvas: its own selection is still in `drawItems` (`drawLayer`).
    private var reusedThisTick = false
    /// The items the last canvas pass drew: `drawItems` when this tick reused the canvas, else `drawnItems`.
    private var shownItems: [DrawItem] { reusedThisTick ? drawItems : drawnItems }
    private var canvasValid = false
    /// `drawThumbnails`: 3 × `maxLayers` × 2 uniform slots, made on first use; the third the next call writes.
    private var thumbnailUniforms: MTLBuffer?
    private var thumbnailRing = 0
    private var reuseStreak = 0
    private var drawnGPUErrors = 0
    public let ticks = Atomic<Int>(0)
    public let encoderFailures = Atomic<Int>(0)
    public let completed = Atomic<Int>(0)
    public let gpuErrors = Atomic<Int>(0)
    public let outputEncoderFailures = Atomic<Int>(0)
    /// Display ticks that got no drawable from `nextDrawable()` (its 1 s timeout: display asleep, master unplugged, GPU hung) and ran
    /// without one, counted by `DrawableLoopDriver` (B275).
    public let missedDrawables = Atomic<Int>(0)
    /// Above 0 while `OutputCoordinator` stops and starts the drivers (a rebind or a canvas change): the watchdog does not
    /// watch the frame loop meanwhile, and counts afresh once it ends (B283). Never touched by a tick.
    public let driversChanging = Atomic<Int>(0)
    /// Ticks that encoded no GPU work because nobody watched, and ticks that reused the last canvas (nothing changed).
    public let idleTicks = Atomic<Int>(0)
    public let reusedCanvases = Atomic<Int>(0)
    /// Ring index and Master intensity (Float bits) of the latest completed canvases, from one tick: a secondary display's
    /// Freeze keeps the Master its canvases were drawn with, which can be a tick older than the Master it reads (B100).
    /// Stored just before `canvasIndex` moves on. Master 0 until a tick completes (start, new canvases): a Freeze waits.
    private let completedCanvas = Atomic<UInt64>(Compositor.packCompleted(index: 2, master: 0))
    private static func packCompleted(index: Int, master: Float) -> UInt64 { UInt64(index) << 32 | UInt64(master.bitPattern) }
    nonisolated(unsafe) public var lastGPUError: String = ""
    /// Committed command buffers not yet booked, with their metrics slot and target time (B105): a completion handler
    /// costs 3 mallocs per tick, polling the status costs none. Filled round-robin, so the entry at `nextInFlight` is
    /// the oldest. Each tick books the finished ones first, so GPU time, late flags, `completed` and `gpuErrors` arrive
    /// a few ticks late. Holding a completed buffer pins nothing: Metal releases its drawable and textures at completion
    /// (measured, PR #88 review). When ticks stop, the last buffers stay unbooked: dropped on purpose, nothing waits on them.
    private struct InFlight {
        var buffer: MTLCommandBuffer?
        var slot = 0
        var target = 0.0
        /// The tick that committed it (`ticks`): its movie pictures go back to their decoders only once it completed (B405).
        var tick = 0
    }
    private var inFlight = [InFlight](repeating: InFlight(), count: Compositor.uniformSets - 1)
    private var nextInFlight = 0
    /// Ticks that found all 8 entries unfinished and waited for the oldest (the GPU 8 buffers behind).
    public let completionWaits = Atomic<Int>(0)

    public init(
        context: MetalContext, canvasWidth: Int, canvasHeight: Int, fps: Double, maxLayers: Int, metrics: MetricsRing,
        parameters: TripleBuffer<ParameterSnapshotSlot>, freezes: Bool = false
    ) throws {
        self.context = context
        self.freezes = freezes
        self.fps = fps
        canvasSize = Atomic(Self.pack(canvasWidth, canvasHeight))
        self.maxLayers = maxLayers
        self.metrics = metrics
        self.parameters = parameters
        drawItems.reserveCapacity(maxLayers * 2)
        drawnItems.reserveCapacity(maxLayers * 2)
        syncClocks.reserveCapacity(SyncPacket.maxLayers)
        targets = [try CanvasTarget(device: context.device, id: 1, width: canvasWidth, height: canvasHeight)]
        freezePool = FreezePool(queue: context.queue)
        if freezes { freezePool.configure([(1, canvasWidth, canvasHeight)]) }
        outputPass.colorAttachments[0].loadAction = .dontCare
        outputPass.colorAttachments[0].storeAction = .store
        // two uniform slots per layer: the playing media and the outgoing one during a dissolve
        uniformBuffers = try (0..<Self.uniformSets).map { _ in
            guard let buffer = context.device.makeBuffer(length: Self.uniformStride * maxLayers * 2, options: .storageModeShared) else { throw RenderError.pipeline("uniforms") }
            return buffer
        }
        outputUniformBuffers = try (0..<Self.uniformSets).map { _ in
            guard let buffer = context.device.makeBuffer(length: 256, options: .storageModeShared) else { throw RenderError.pipeline("output uniforms") }
            return buffer
        }
        mappedUniformBuffers = try (0..<Self.uniformSets).map { _ in
            guard let buffer = context.device.makeBuffer(length: Self.mappedUniformsLength, options: .storageModeShared) else { throw RenderError.pipeline("mapped uniforms") }
            return buffer
        }
        outputPass.colorAttachments[0].loadAction = .clear  // to opaque black, the default clear colour
        scratchPass.colorAttachments[0].loadAction = .dontCare  // every texel is written
        scratchPass.colorAttachments[0].storeAction = .store
    }

    fileprivate static func makeCanvases(device: MTLDevice, width: Int, height: Int) throws -> ([MTLTexture], [MTLRenderPassDescriptor]) {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalContext.canvasFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        let textures = try (0..<3).map { i in
            guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.pipeline("canvas texture \(width)×\(height)") }
            texture.label = "canvas \(i)"
            return texture
        }
        let passes = textures.map { texture in
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = texture
            pass.colorAttachments[0].loadAction = .clear  // to opaque black, the default clear colour
            pass.colorAttachments[0].storeAction = .store
            return pass
        }
        return (textures, passes)
    }

    /// New canvases, sizes and rate (B31, multiple canvases). Only while no driver ticks or presents
    /// (`OutputCoordinator.setCanvases` stops them); throws before changing anything when the textures cannot be made,
    /// so the old canvases keep running. A canvas whose size did not change keeps its textures.
    public func reconfigure(_ layout: ProjectDocument.CanvasLayout) throws {
        // Metal asserts (instead of returning nil) beyond its texture limit; refuse here so the old canvas runs on
        guard !layout.canvases.isEmpty, layout.fps > 0 else { throw RenderError.pipeline("a layout needs a canvas and a rate") }
        for c in layout.canvases where !(1...16384).contains(c.width) || !(1...16384).contains(c.height) {
            throw RenderError.pipeline("canvas \(c.width)×\(c.height) at \(layout.fps) fps is not possible")
        }
        let made = try layout.canvases.map { c in
            try targets.first { $0.id == c.id && $0.width == c.width && $0.height == c.height } ?? CanvasTarget(device: context.device, id: c.id, width: c.width, height: c.height)
        }
        // Clear the new canvases to black (latestCanvas is defined before the first tick) on the shared queue and
        // wait: command buffers on one queue run in commit order, so every in-flight tick has finished with the
        // old textures and the uniform slots when this one completes.
        guard let commandBuffer = context.queue.makeCommandBuffer() else { throw RenderError.pipeline("canvas clear") }
        for target in made where !targets.contains(where: { $0 === target }) {
            for pass in target.passes {
                guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { throw RenderError.pipeline("canvas clear") }
                encoder.endEncoding()
            }
        }
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        targets = made
        if freezes { freezePool.configure(made.map { ($0.id, $0.width, $0.height) }) }
        self.fps = layout.fps
        canvasSize.store(Self.pack(made[0].width, made[0].height), ordering: .releasing)
        completedCanvas.store(Self.packCompleted(index: 2, master: 0), ordering: .releasing)
        canvasIndex = 0
        tickIndex = 2
        canvasValid = false
        lastTarget = 0
    }

    private let canvasSize: Atomic<UInt64>
    private static func pack(_ width: Int, _ height: Int) -> UInt64 { UInt64(width) << 32 | UInt64(height) }
    /// Canvas size for other threads (the media loader making generators): both values from one change.
    public var canvasSizeSnapshot: (width: Int, height: Int) {
        let packed = canvasSize.load(ordering: .acquiring)
        return (Int(packed >> 32), Int(packed & 0xFFFF_FFFF))
    }

    /// A generator made before a canvas change (or at canvas 1's size for a layer on another canvas) is re-made at the
    /// size of its layer's canvas.
    private func fitGenerator(_ playback: LayerPlayback?, to target: CanvasTarget) {
        guard let generator = playback?.live as? GeneratorSource,
            generator.texture.width != target.width || generator.texture.height != target.height
        else { return }
        generator.resize(width: target.width, height: target.height)
    }

    /// Index into `targets` of a layer's canvas, nil when that canvas does not render.
    private func target(forLayer index: Int) -> Int? {
        let id = index < tickLayerCanvas.count ? tickLayerCanvas[index] : 1
        return targets.firstIndex { $0.id == id }
    }

    public func setLayers(_ layers: [RenderLayer]) { self.layers = Array(layers.prefix(maxLayers)) }

    private var firstTarget = 0.0

    /// Folder 0 generators that are visible this tick, redrawn on its command buffer before the canvas pass samples them.
    /// Kinds 100–107 never change (drawn once when created), the clock (112) only when the second changes; a generator
    /// on a layer at intensity 0 is not in `drawItems`, and is drawn on the first tick it becomes visible.
    private func encodeGenerators(_ commandBuffer: MTLCommandBuffer, target: Double) {
        var u = GeneratorUniforms()
        var prepared = false
        var local = tm()
        var localSecond = -1
        for item in drawItems {
            guard let generator = item.playback.live as? GeneratorSource, !generator.isStatic else { continue }
            if generator.kind == 112 {
                if localSecond < 0 {
                    var now = time(nil)
                    localtime_r(&now, &local)
                    localSecond = Int(now)
                }
                if generator.drawnSecond == localSecond { continue }
                generator.drawnSecond = localSecond
            }
            if !prepared {
                prepared = true
                if firstTarget == 0 { firstTarget = target }
                let frame = ticks.load(ordering: .relaxed)
                u.frame = UInt32(truncatingIfNeeded: frame)
                u.time = Self.generatorTime(target - firstTarget)
                // test card: incoming timecode when it runs, otherwise the running time at the canvas rate
                if let timecode, let frames = timecode.frames(at: target) {
                    let tc = Timecode(frameCount: Int(frames), rate: timecode.read(at: target).rate)
                    u.putTime(h: tc.hours, m: tc.minutes, s: tc.seconds, f: tc.frames, at: 0)
                } else {
                    let elapsed = max(0, target - firstTarget)
                    let whole = Int(elapsed)
                    u.putTime(h: whole / 3600 % 24, m: whole / 60 % 60, s: whole % 60, f: Int((elapsed - Double(whole)) * fps), at: 0)
                }
                var n = frame % 1_000_000
                for i in (11..<17).reversed() {
                    u.put(n % 10, at: i)
                    n /= 10
                }
            }
            if generator.kind == 112 {
                var clock = u
                clock.putTime(h: Int(local.tm_hour), m: Int(local.tm_min), s: Int(local.tm_sec), f: -1, at: 0)
                generator.encode(into: commandBuffer, uniforms: clock)
            } else {
                generator.encode(into: commandBuffer, uniforms: u)
            }
        }
    }

    private func needsPixels(drawable: CAMetalDrawable?) -> Bool {
        !skipsIdleWork || drawable != nil || offscreenOutput != nil || secondaryOutputs.load(ordering: .relaxed) || previewWanted?() == true
            || canvasPublishedWanted?() == true
    }

    /// Secondary displays present the latest canvas (set by the coordinator at every rebind): a headless tick renders it
    /// for them, as when the master display has no screen yet the headless driver ticks in its place.
    public let secondaryOutputs = Atomic<Bool>(false)

    /// Canvas 1 as completed by the previous tick (for previews and other outputs).
    public var latestCanvas: MTLTexture { targets[0].textures[(canvasIndex + 2) % 3] }

    /// A canvas as completed by the previous tick; nil when it does not render.
    public func latestCanvas(id: Int) -> MTLTexture? { targets.first { $0.id == id }?.textures[(canvasIndex + 2) % 3] }

    /// Every canvas of one completed tick, by id, and the Master they were drawn with: the targets and one load of the
    /// index and Master (secondary displays).
    private func completedCanvases() -> (targets: [CanvasTarget], index: Int, master: Float) {
        let packed = completedCanvas.load(ordering: .acquiring)
        return (targets, Int(packed >> 32), Float(bitPattern: UInt32(truncatingIfNeeded: packed)))
    }

    /// Compositor thread, during a tick (previews, taps): the canvas this tick shows; nil when it does not render.
    public func tickCanvas(_ id: Int) -> MTLTexture? { targets.first { $0.id == id }?.textures[tickIndex] }

    /// One compositor tick. `target` is the target presentation time (host seconds).
    public func tick(target: Double, drawable: CAMetalDrawable?) {
        guard ticking.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            overlappingTicks.wrappingAdd(1, ordering: .relaxed)
            return
        }
        defer { ticking.store(false, ordering: .releasing) }  // every return below
        // a target a whole interval or more behind the last one comes from a driver that was stopped and ran late (B276):
        // every driver's targets are host time and move forward, and a canvas change resets `lastTarget`
        if lastTarget > 0, target <= lastTarget - 1 / fps {
            staleTargets.wrappingAdd(1, ordering: .relaxed)
            return
        }
        let signpost = Signposts.id(self)  // a thumbnail's compositor ticks on the library thread meanwhile
        Signposts.begin("tick", id: signpost)
        defer { Signposts.end("tick", id: signpost) }
        let tick = ticks.wrappingAdd(1, ordering: .relaxed).newValue
        tickThread.store(UInt(bitPattern: pthread_self()), ordering: .relaxed)
        for i in inFlight.indices { harvest(i) }
        // B405: every tick before `finished` has completed on the GPU or committed nothing (the oldest entry not yet booked
        // as finished bounds it); a movie picture drawn by such a tick may be refilled by its decoder
        var finished = tick
        for i in inFlight.indices where inFlight[i].buffer != nil { finished = min(finished, inFlight[i].tick) }
        let cpuStart = CACurrentMediaTime()
        var record = FrameRecord()
        record.target = target
        let interval = 1 / fps
        let dt: Double
        if lastTarget > 0 {
            let ticks = ((target - lastTarget) / interval).rounded()
            record.missed = UInt16(max(0, min(65535, ticks - 1)))
            dt = target - lastTarget
        } else {
            dt = interval
        }
        lastTarget = target
        let hostElapsed = lastNow > 0 ? cpuStart - lastNow : 0  // not reset with `lastTarget`: a reconfigure's gap is real time the clock ran
        lastNow = cpuStart

        let snapshot = parameters.read()
        if snapshot.sequence != lastSequence {
            lastSequence = snapshot.sequence
            if snapshot.receivedAt > 0 { record.dmxToPhotonMicros = Self.micros(target - snapshot.receivedAt) }
        }

        let wantsPixels = needsPixels(drawable: drawable)
        var frame = TickContext(
            dt: snapshot.masterControl == .freezeAll ? 0 : dt, target: target, masterIntensity: snapshot.masterControl == .blackout ? 0 : snapshot.master,
            masterSpeed: snapshot.masterSpeed, time: Float(target.truncatingRemainder(dividingBy: Self.timeWrap)), now: cpuStart, elapsed: hostElapsed,
            tick: tick, finished: finished)
        drawItems.removeAll(keepingCapacity: true)

        layerCanvasBox.withLockIfAvailable { tickLayerCanvas = $0 }  // busy: last tick's assignment once more
        timecodeOffsetsBox.withLockIfAvailable { tickTimecodeOffsets = $0 }  // busy: the offsets taken last
        sync?.receiver.table.withLockIfAvailable { syncTable.copy(from: $0) }  // busy: last tick's table once more
        syncClocks.removeAll(keepingCapacity: true)
        // Everything that is not GPU work: hand-off, clocks, audio, decoder requests, frame selection.
        for layer in layers {
            let p = layer.index < snapshot.layers.count ? snapshot.layers[layer.index] : LayerParameters()
            handOff(layer: layer, p: p, target: target, now: frame.now)
            if Self.usesTaps(p) {
                requestScratch(for: layer.current, layer: layer)
                requestScratch(for: layer.outgoing, layer: layer)
            }
            let canvas = self.target(forLayer: layer.index) ?? -1
            if canvas >= 0 {
                fitGenerator(layer.current, to: targets[canvas])
                fitGenerator(layer.outgoing, to: targets[canvas])
            }
            var progress: Float = 1
            if let outgoing = layer.outgoing {
                let elapsed = target - layer.dissolveStart
                if layer.dissolveDuration <= 0 || elapsed >= layer.dissolveDuration {
                    retire(outgoing, from: layer, at: target)
                    layer.outgoing = nil
                } else {
                    progress = Float(elapsed / layer.dissolveDuration)
                }
            }
            // Control is edge-triggered: an action runs on the tick its band is entered, not while the value stays
            let control = p.control != layer.controlLatched ? p.control : .idle
            layer.controlLatched = p.control
            let retrigger = control == .retrigger
            if control == .clearError {  // B363: the loader clears the status and opens a failed selection again
                layer.clearErrorRequested.store(true, ordering: .relaxed)
                loaderWake?.signal()
            }
            syncStatus = LayerSyncStatus(role: p.sync)
            let staleBefore = frame.stale
            if let outgoing = layer.outgoing {
                // normal: the old picture stays underneath while the new fades in; other modes (and a fade to
                // no media at all) crossfade the weights. The sound crossfades in every mode: under a picture that
                // stays at full weight it played at full volume and cut off at the dissolve's end
                let underneath = p.blendMode == .normal && layer.current != nil
                prepare(
                    outgoing, p, weight: underneath ? 1 : 1 - progress, audioWeight: 1 - progress, retrigger: false, resync: false, slot: layer.index * 2 + 1,
                    canvas: canvas, in: &frame)
            }
            if let current = layer.current {
                prepare(current, p, weight: progress, retrigger: retrigger, resync: control == .resyncAudio, slot: layer.index * 2, canvas: canvas, in: &frame)
                if case .master(let group) = p.sync { publishMaster(current, p, group: group, layer: layer.index, in: frame) }
            }
            if frame.stale != staleBefore { layer.staleFrames.wrappingAdd(Int(frame.stale - staleBefore), ordering: .relaxed) }
            layer.shownFrame.store(layer.current.map { $0.clock.frame(lo: 0, hi: $0.frameCount - 1) } ?? 0, ordering: .relaxed)  // B356
            if syncStatus != layer.syncStatusWritten {  // a layer with Sync off costs no lock
                let status = syncStatus
                if layer.syncStatus.withLockIfAvailable({ $0 = status }) != nil { layer.syncStatusWritten = status }
            }
            if !layer.retireLater.isEmpty {
                layer.retired.withLockIfAvailable { list in
                    list.append(contentsOf: layer.retireLater)
                    layer.retireLater.removeAll(keepingCapacity: true)
                }
            }
        }
        if let sync, !syncClocks.isEmpty {
            // the sender thread sends the slot; local slaves read the table from the next tick on
            let tick = UInt32(truncatingIfNeeded: ticks.load(ordering: .relaxed))
            let now = frame.now  // the tick's host time, as for the local table below; the positions are for its target, and the sender adds the time since (B425)
            sync.sender.slots.write { slot in
                slot.packet.tick = tick
                slot.packet.sendTime = now
                slot.packet.layers.removeAll(keepingCapacity: true)
                slot.packet.layers.append(contentsOf: syncClocks)
            }
            sync.sender.wake.signal()
            sync.receiver.table.withLockIfAvailable { table in
                for clock in syncClocks { table.offer(clock, from: sync.receiver.machine, at: frame.now) }
            }
        }

        guard wantsPixels else {
            // nobody watches: no command buffer; the metrics still count the frame, marked idle
            canvasValid = false
            idleTicks.wrappingAdd(1, ordering: .relaxed)
            record.idle = true
            record.textureMisses = frame.misses
            record.staleFrames = frame.stale
            record.cpuMicros = Self.micros(CACurrentMediaTime() - cpuStart)
            _ = metrics.write(record)
            return
        }

        guard let commandBuffer = context.queue.makeCommandBuffer() else {
            encoderFailures.wrappingAdd(1, ordering: .relaxed)
            return
        }
        // a picture that did not change since the canvas was drawn is not drawn again (but at least once a second)
        let reuse = skipsIdleWork && canvasValid && !frame.dynamic && snapshot.sequence == drawnSequence && reuseStreak < Int(fps) && drawItems == drawnItems
            && gpuErrors.load(ordering: .relaxed) == drawnGPUErrors
        reusedThisTick = reuse
        if reuse {
            reuseStreak += 1
            reusedCanvases.wrappingAdd(1, ordering: .relaxed)
        } else {
            reuseStreak = 0
            encodeGenerators(commandBuffer, target: target)
            encodeScratch(commandBuffer)
            // one pass per canvas; each draws only the layers assigned to it (a canvas without any still clears)
            let uniforms = uniformBuffers[uniformIndex]
            for (index, canvas) in targets.enumerated() {
                // an empty canvas that is already black in all three textures is not cleared again
                let empty = !drawItems.contains { $0.canvas == index }
                canvas.emptyPasses = empty ? canvas.emptyPasses + 1 : 0
                if empty && canvas.emptyPasses > 3 { continue }
                guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: canvas.passes[canvasIndex]) else {
                    encoderFailures.wrappingAdd(1, ordering: .relaxed)
                    canvasValid = false
                    return
                }
                encoder.label = canvas.label as String
                encoder.setFragmentSamplerState(context.linearSampler, index: 0)
                encoder.setFragmentSamplerState(context.nearestSampler, index: 1)
                encoder.setFragmentSamplerState(context.mipSampler, index: 2)
                for item in drawItems where item.canvas == index {
                    encode(item, uniforms: uniforms, time: frame.time, canvasWidth: canvas.width, canvasHeight: canvas.height, with: encoder)
                }
                encoder.endEncoding()
            }
            Swift.swap(&drawnItems, &drawItems)
            drawnSequence = snapshot.sequence
            drawnTime = frame.time
            drawnGPUErrors = gpuErrors.load(ordering: .relaxed)
            canvasValid = true
        }
        tickIndex = reuse ? (canvasIndex + 2) % 3 : canvasIndex
        let canvas = targets[0].textures[tickIndex]
        // busy: the set taken last (B110, B309); a replaced set is released here, after the unlock, on this thread
        if let taken = outputSetLock.withLockIfAvailable({ $0 }) { tickOutputSet = taken }
        let set = tickOutputSet
        let outputTarget = drawable?.texture ?? offscreenOutput
        canvasPublished?(canvas, commandBuffer)
        // the hold before the tap: on the engage tick the preview of an output on this display shows the frame just held
        if outputTarget != nil, let set {
            OutputPass.holdFrozen(set, canvas: { tickCanvas($0) }, outputs: snapshot.outputs, master: frame.masterIntensity, buffer: commandBuffer, pool: freezePool)
        }
        previewTap?(canvas, commandBuffer, target, set)

        if let target = outputTarget {
            outputPass.colorAttachments[0].texture = target
            if let set, let output = commandBuffer.makeRenderCommandEncoder(descriptor: outputPass) {
                output.label = mappedOutputLabel as String
                OutputPass.draw(
                    set, canvas: { tickCanvas($0) }, encoder: output, context: context, uniforms: mappedUniformBuffers[uniformIndex],
                    master: snapshot.masterControl == .blackout ? 0 : snapshot.master, masterPattern: snapshot.testPattern, outputs: snapshot.outputs,
                    keystones: snapshot.keystones, presets: snapshot.presets, morphs: snapshot.morphs, now: frame.target)
                output.endEncoding()
            } else if let output = commandBuffer.makeRenderCommandEncoder(descriptor: outputPass) {
                // the Master pattern at full level only here, without an output set (tests, fanous-bench); the engine's
                // displays always have one (OutputCoordinator), so on stage patterns follow the Dimmer and Blackout
                output.label = outputLabel as String
                let buffer = outputUniformBuffers[uniformIndex]
                buffer.contents().assumingMemoryBound(to: OutputUniforms.self).pointee = {
                    var o = OutputUniforms()
                    o.size = SIMD2(Float(target.width), Float(target.height))
                    o.pattern = UInt32(snapshot.testPattern.rawValue)
                    o.index = 1
                    return o
                }()
                output.setRenderPipelineState(context.outputPipeline)
                output.setFragmentBuffer(buffer, offset: 0, index: 0)
                output.setFragmentTexture(canvas, index: 0)
                output.setFragmentSamplerState(context.linearSampler, index: 0)
                output.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
                output.endEncoding()
            } else {
                outputEncoderFailures.wrappingAdd(1, ordering: .relaxed)
            }
            if let drawable { commandBuffer.present(drawable) }
        }

        record.textureMisses = frame.misses
        record.staleFrames = frame.stale
        record.cpuMicros = Self.micros(CACurrentMediaTime() - cpuStart)
        let slot = metrics.write(record)
        commandBuffer.commit()
        if let oldest = inFlight[nextInFlight].buffer {
            completionWaits.wrappingAdd(1, ordering: .relaxed)
            Signposts.begin("gpu wait")
            oldest.waitUntilCompleted()
            Signposts.end("gpu wait")
            harvest(nextInFlight)
        }
        inFlight[nextInFlight] = InFlight(buffer: commandBuffer, slot: slot, target: target, tick: tick)
        nextInFlight = (nextInFlight + 1) % inFlight.count
        uniformIndex = (uniformIndex + 1) % Self.uniformSets  // this set's next writer is 9 commits away, beyond the 8 in flight
        if !reuse {
            completedCanvas.store(Self.packCompleted(index: canvasIndex, master: frame.masterIntensity), ordering: .releasing)
            canvasIndex = (canvasIndex + 1) % 3
        }
    }

    /// Books entry `i` of `inFlight` if its buffer finished: GPU time and lateness into its metrics record, the counters.
    private func harvest(_ i: Int) {
        guard let buffer = inFlight[i].buffer, buffer.status == .completed || buffer.status == .error else { return }
        completed.wrappingAdd(1, ordering: .relaxed)
        if buffer.status == .error {
            gpuErrors.wrappingAdd(1, ordering: .relaxed)
            lastGPUError = "\(buffer.error.map { "\($0)" } ?? "unknown")"
        }
        // GPU start 0 = it never started (Metal header): no GPU time to book
        let gpuMicros = buffer.gpuStartTime > 0 ? Self.micros(buffer.gpuEndTime - buffer.gpuStartTime) : 0
        metrics.complete(slot: inFlight[i].slot, gpuMicros: gpuMicros, late: buffer.gpuEndTime > inFlight[i].target)
        inFlight[i].buffer = nil
    }

    struct TickContext {
        let dt: Double
        let target: Double
        let masterIntensity: Float
        let masterSpeed: Float
        let time: Float
        /// Host time at the start of the tick: the age of sync entries is taken against it.
        let now: Double
        /// Host seconds since the previous tick's `now` (0 at the first): with `dt`, a slave's clock jump is judged in host
        /// time and in target time (B395).
        let elapsed: Double
        /// This tick (`ticks`) and the first tick whose command buffer may still run on the GPU (B405).
        let tick: Int
        let finished: Int
        var misses: UInt16 = 0
        /// Movie pictures queued with a frame other than the clock's (B371); see `prepare`.
        var stale: UInt16 = 0
        /// Something on the canvas changes without its frame or the parameters changing (live texture, strobe).
        var dynamic = false
    }

    /// One layer picture to composite this tick; two equal lists mean the same canvas.
    struct DrawItem: Equatable {
        var playback: LayerPlayback
        var frame: DecodedFrame
        var frameIndex: Int
        var p: LayerParameters
        /// Layer intensity × crossfade weight: the alpha. The Master scales the colour instead (B108).
        var intensity: Float
        var master: Float
        var slot: Int
        /// Index into `targets`; −1 = the layer's canvas does not render.
        var canvas: Int
        /// The playback's scratch texture when this draw blurs or edges (B2): the convert pass fills it before the
        /// canvas pass and the draw reads it as RGBA; nil draws the source itself. Implied by `playback` and `p`.
        var scratch: MTLTexture?
        /// The mip level the blur taps read from `scratch` (B2): above 0 only with a blur over 4 px and the levels made.
        var lod: Float = 0

        static func == (l: DrawItem, r: DrawItem) -> Bool {
            l.playback === r.playback && l.frame === r.frame && l.frameIndex == r.frameIndex && l.intensity == r.intensity && l.master == r.master && l.slot == r.slot && l.canvas == r.canvas
        }
    }

    /// Media hand-off with the loader: ask for what the parameters want, take what has been loaded.
    private func handOff(layer: RenderLayer, p: LayerParameters, target: Double, now: Double) {
        let wanted = p.mediaKey.packed
        if layer.wanted.load(ordering: .relaxed) != wanted {
            layer.wanted.store(wanted, ordering: .relaxed)
            loaderWake?.signal()
        }
        layer.pendingScratch.withLockIfAvailable { box in
            guard let (playback, answer) = box.take() else { return }
            playback.adopt(answer)  // the playback owns the textures from here: whoever releases it releases them
            // B402: retired while the loader answered, and the loader may have let go of its copy already: this box could
            // hold the last reference, and dropping it here would run the playback's deinit and its textures' release on
            // this thread. Back to the loader, which stops it once and releases it on its own thread.
            if !(playback === layer.current || playback === layer.outgoing || playback === layer.staged) { retire(playback, from: layer, at: target) }
        }
        let taken: PendingPlayback? = layer.pending.withLockIfAvailable { box in
            guard box.set else { return nil }
            let copy = box
            box.set = false
            box.playback = nil
            return copy
        } ?? nil
        if let taken {
            if let replaced = layer.staged { retire(replaced, from: layer, at: target) }
            // B334: a position saved before a restart in show mode waits for the layer's first hand-off only, whatever it
            // brings (no file, a missing one, another one): one atomic exchange, then never again
            let resume = LayerResume(packed: layer.resume.exchange(0, ordering: .acquiring))
            if let incoming = taken.playback {
                // start where the swap tick's `prepare` will put the clock and let the decoder fill the ring before the swap:
                // the in point (the out point in a reverse mode), a slave's master position and direction, the chased
                // frame (B404)
                let last = incoming.frameCount - 1
                let inFrame = Int((p.inPoint * Float(last)).rounded()), outFrame = Int((p.outPoint * Float(last)).rounded())
                incoming.clock.retrigger(mode: p.playMode, inFrame: inFrame, outFrame: outFrame, frameCount: incoming.frameCount)
                var direction = p.playMode.isReverse ? -1 : 1
                if case .slave(let group) = p.sync, incoming.frameCount > 1, incoming.live == nil, let master = syncTable.entries[group - 1] {
                    _ = SlaveClock.follow(
                        &incoming.clock, entry: master.clock, age: now - master.receivedAt, dt: 0, interval: 1 / fps, fps: incoming.frameRate,
                        frameCount: incoming.frameCount)
                    direction = incoming.clock.direction < 0 ? -1 : 1
                    incoming.following = true  // the master's direction and end: a swap tick without a master resets them
                } else if p.playMode == .timecode, let chased = chasePosition(incoming, layer: layer.index, inFrame: inFrame, outFrame: outFrame, at: target) {
                    incoming.clock.position = chased
                }
                // that first file plays on where it was when it is the saved file and runs on its own clock: not in Timecode
                // mode, not following a sync master already heard here
                if let resume, resume.key == incoming.key,
                    resume.frames == incoming.frameCount, incoming.live == nil, !incoming.following, p.playMode != .timecode {
                    incoming.clock.resume(at: resume.frame, mode: p.playMode, inFrame: inFrame, outFrame: outFrame, frameCount: incoming.frameCount)
                }
                let ranged = !incoming.following && p.playMode != .timecode && (p.playMode == .loopForward || p.playMode == .loopReverse || p.playMode == .bounce) && outFrame > inFrame
                incoming.decoder?.request(frame: incoming.clock.frame(lo: 0, hi: last), direction: direction, loop: ranged ? inFrame...outFrame : nil, bounce: p.playMode == .bounce)
                layer.staged = incoming
            } else {
                layer.staged = nil
                swap(in: nil, layer: layer, p: p, target: target)  // no media: cut or fade to nothing now
            }
        }
        if let staged = layer.staged, staged.hasFrame {
            layer.staged = nil
            swap(in: staged, layer: layer, p: p, target: target)
        }
    }

    /// A scratch texture for a playback that blurs or edges without one (B2): asked of the loader once, adopted here on a
    /// later tick (`handOff` takes the answer). A live input never gets one.
    private func requestScratch(for playback: LayerPlayback?, layer: RenderLayer) {
        guard let playback, playback.scratch == nil, !playback.scratchRequested, playback.live == nil else { return }
        if layer.scratchRequest.withLockIfAvailable({ $0 = playback }) != nil {
            playback.scratchRequested = true
            loaderWake?.signal()
        }
    }

    /// The previous frame stays until the first new one is ready, then the cut or dissolve starts.
    private func swap(in incoming: LayerPlayback?, layer: RenderLayer, p: LayerParameters, target: Double) {
        var retiredNow: LayerAudioChannel?  // its thread may still be inside a fill: avoided when the other channel is free too
        if let current = layer.current {
            if p.dissolve > 0 {
                if let old = layer.outgoing { retire(old, from: layer, at: target); retiredNow = old.audioChannel }
                layer.outgoing = current
                layer.dissolveStart = target
                layer.dissolveDuration = Double(p.dissolve)
            } else {
                retire(current, from: layer, at: target)
                retiredNow = current.audioChannel
            }
        }
        layer.current = incoming
        if let decoder = incoming?.decoder, decoder.audioReader != nil {
            // B399: the channel is chosen here, not at load, so a load that was replaced before it was shown cannot leave
            // the next file on the channel another playback still plays on. The outgoing (a dissolve, also one that
            // started with a fade to no media) keeps its channel, whatever this swap is.
            let onAir = layer.outgoing?.audioChannel
            decoder.audioChannel = decoder.audioChannels.first { $0 !== onAir && $0 !== retiredNow } ?? decoder.audioChannels.first { $0 !== onAir }
            // B396/B397: the ring still holds the file that had the channel, and its thread may still be inside a fill;
            // nothing of either plays for this one, and that thread finishes before this one's first fill
            if let channel = decoder.audioChannel { decoder.audioToken = channel.handOver() }
            decoder.audioEnabled.store(true, ordering: .releasing)  // publishes the channel to the decode thread
            decoder.nudge()  // the decode thread sleeps without audio to feed
        }
    }

    /// `target`: the tick's, from which the picture no longer shows `playback`; its sound plays on until then (B472).
    private func retire(_ playback: LayerPlayback, from layer: RenderLayer, at target: Double) {
        playback.releaseAudio(atHostNanos: UInt64(max(0, target * 1e9)))
        layer.retireLater.append(playback)  // flushed to the loader at the end of the tick
    }

    /// The chase position: (tc − project offset − layer offset) at the file's rate, looped within in/out like a loop's
    /// clock, so the out and in frames each show for a whole frame (B372); nil without usable timecode. `prepare` sets
    /// it every tick, `handOff` for a staged file's first request (B404).
    private func chasePosition(_ playback: LayerPlayback, layer: Int, inFrame: Int, outFrame: Int, at target: Double) -> Double? {
        guard playback.frameCount > 1, let timecode, let frames = timecode.frames(at: target) else { return nil }
        let offsets = tickTimecodeOffsets
        let seconds = (frames - offsets.project - (offsets.layers[layer + 1] ?? 0)) / timecode.read(at: target).rate.exactFrameRate
        let lo = Double(min(inFrame, outFrame)), hi = Double(max(inFrame, outFrame))
        return min(hi, max(lo, LayerClock.looped(seconds * playback.frameRate, lo: lo, hi: hi)))
    }

    /// Advances the clock, drives audio and the decoder, picks the frame; queues the picture when it is visible.
    /// `audioWeight`: the sound's share when it differs from the picture's `weight` (a dissolve's outgoing under the
    /// Normal blend: the picture stays whole underneath, the sound fades out).
    private func prepare(
        _ playback: LayerPlayback, _ p: LayerParameters, weight: Float, audioWeight: Float? = nil, retrigger: Bool, resync: Bool, slot: Int, canvas: Int,
        in ctx: inout TickContext
    ) {
        let last = playback.frameCount - 1
        let inFrame = Int((p.inPoint * Float(last)).rounded())
        let outFrame = Int((p.outPoint * Float(last)).rounded())
        let before = playback.clock.position  // B373: where the position moves from this tick
        // a slave file follows its group's master and ignores its own play mode, speed, in/out, chase and retrigger;
        // only the current file: a dissolve's outgoing picture keeps its own clock
        var master: SyncTable.Entry?
        var slaveJumped = false  // the clock was set more than 20 ms from where it ran (a master retrigger, a lock-on): its audio reseeks (B395)
        var slaveHeld = false  // the clock stands clamped at the file's end under a longer master: its audio is silent (B400)
        if case .slave(let group) = p.sync, slot % 2 == 0, playback.frameCount > 1, playback.live == nil {
            master = syncTable.entries[group - 1]
            syncStatus.state = .noMaster  // no entry ever: its own clock, as if Sync were off
            if let master {
                let age = ctx.now - master.receivedAt
                var state = SlaveClock.state(age: age, interval: 1 / fps)
                if ctx.dt > 0 {  // freeze-all holds a slave like every other layer; the first tick after relocks
                    let follow = SlaveClock.follow(
                        &playback.clock, entry: master.clock, age: age, dt: ctx.dt, elapsed: ctx.elapsed, interval: 1 / fps, fps: playback.frameRate,
                        frameCount: playback.frameCount)
                    state = follow.state
                    syncStatus.offsetMs = follow.offsetMs
                    slaveJumped = follow.jumped
                    slaveHeld = follow.held
                }
                syncStatus.state = syncTable.conflict(group: group, now: ctx.now) == nil ? state : .conflict
                syncStatus.master = master
            }
        }
        if master == nil, playback.following {
            // the master's direction and end were never this layer's own
            playback.clock.direction = 1
            playback.clock.finished = false
        }
        if master != nil { playback.clock.triggered = false }  // a slave never advances: its own clock moves at once
        playback.following = master != nil
        if retrigger && master == nil { playback.clock.retrigger(mode: p.playMode, inFrame: inFrame, outFrame: outFrame, frameCount: playback.frameCount) }
        if master == nil, p.playMode == .timecode, let chased = chasePosition(playback, layer: slot / 2, inFrame: inFrame, outFrame: outFrame, at: ctx.target) {
            playback.clock.position = chased
        }
        let speed: Double
        let frameIndex: Int?
        let direction: Int
        if let master {
            speed = Double(abs(master.clock.rate / master.clock.fps)) * 100
            frameIndex = playback.clock.finished && p.playMode.endsBlack ? nil : playback.clock.frame(lo: 0, hi: last)
            // B373: a master that sends rate 0 (scrub, timecode, freeze, a stopped clip) moves its position from outside, as
            // a scrub does here: the direction is the one it moves in, the turn measured in the master's frames (a file at
            // twice its rate sees its jitter twice as large). Otherwise the master's own
            if master.clock.rate == 0 {
                // a master chasing timecode wraps within its range: a wrap is a seek for the slave too (B426's range block)
                var reach = Double(playback.ring?.capacity ?? 0)
                if let range = master.clock.range, PlayMode(rawValue: Int(range.playMode)) == .timecode {
                    reach = min(reach, (Double(range.outFrame) - Double(range.inFrame) + 1) * playback.frameRate / Double(master.clock.fps) / 2)
                }
                direction = playback.followMotion(
                    from: before, reach: reach,
                    // ponytail: a master's retrigger within reach reads as a move (the entry has no retrigger flag; one would be a
                    // wire change): a retrigger back in Scrub or Freeze can turn the slave until its next moves
                    turn: LayerPlayback.motionTurnFrames * max(1, playback.frameRate / Double(master.clock.fps)), seekTakesSign: false, retriggered: false)
            } else {
                direction = playback.clock.direction < 0 ? -1 : 1
                playback.moves(direction)
            }
        } else {
            speed = Double(p.speed * ctx.masterSpeed) * 100
            frameIndex = playback.clock.advance(
                dt: ctx.dt, fps: playback.frameRate, speed: speed, mode: p.playMode, inFrame: inFrame, outFrame: outFrame, frameCount: playback.frameCount)
            if p.playMode == .scrub || p.playMode == .timecode || p.playMode == .freeze {
                // B373: a position the console or the timecode moves plays in the direction it moves. Always forward, a scrub
                // or chase going back found every decoded frame ahead of it: the ring drained each tick and the layer held
                // one picture until the motion stopped (on a short clip it could show one from the other end). A chase's
                // wrap within in and out is a seek, not a move back
                let reach = min(Double(playback.ring?.capacity ?? 0), p.playMode == .timecode ? Double(abs(outFrame - inFrame) + 1) / 2 : .infinity)
                direction = playback.followMotion(from: before, reach: reach, seekTakesSign: p.playMode != .timecode, retriggered: retrigger)
            } else {
                direction = (p.playMode.isReverse ? -1 : 1) * (playback.clock.direction < 0 ? -1 : 1)
                playback.moves(direction)  // a switch to scrub, chase or freeze starts in the direction play had
            }
        }
        if let channel = playback.audioChannel {
            // audio only at 100 % forward (ADR-0019); freeze/scrub/timecode and once-finished are silent
            let playing = frameIndex != nil && !playback.clock.finished && ctx.dt > 0
                && (master != nil || !(p.playMode == .freeze || p.playMode == .scrub || p.playMode == .timecode))
            let active = playing && direction > 0 && abs(speed - 100) < 0.5 && !slaveHeld
            // a forward loop plays [in, out + 1) frames; the audio reads across its wrap (not when the audio is shorter than that)
            var loop: (start: Double, end: Double)?
            if master == nil, p.playMode == .loopForward, outFrame > inFrame, let reader = playback.decoder?.audioReader,
                Double(outFrame + 1) / playback.frameRate <= reader.duration + 1 / playback.frameRate
            {
                loop = (Double(inFrame) / playback.frameRate, Double(outFrame + 1) / playback.frameRate)
            }
            // stamped with the target, the tick's nominal presentation time, not now (B320); resync: Resync audio, a reseek to
            // the clock (B363)
            channel.setState(
                wantedPTS: playback.clock.position / max(1, playback.frameRate), active: active,
                volume: p.audioVolume * (audioWeight ?? weight), pan: p.audioPan, loop: loop,
                jumped: (retrigger && master == nil) || slaveJumped || resync, atHostNanos: UInt64(max(0, ctx.target * 1e9)))
        }
        guard let frameIndex else { return }  // once-then-black has finished
        let intensity = p.intensity * weight
        let visible = intensity * ctx.masterIntensity > 0
        // invisible for a while: the ring and the last frame stay, the clock keeps running, decoding resumes when visible
        guard playback.hold.allowsRequests(visible: visible, at: ctx.target) else { return }
        // a loop's or bounce's frames, so the decoder reads across the wrap or turns at the ends itself and the ring never
        // holds a frame past the range (B293)
        let ranged = master == nil && (p.playMode == .loopForward || p.playMode == .loopReverse || p.playMode == .bounce) && outFrame > inFrame
        playback.decoder?.request(frame: frameIndex, direction: direction, loop: ranged ? inFrame...outFrame : nil, bounce: p.playMode == .bounce)
        guard visible else { return }
        guard let frame = playback.frame(at: frameIndex, direction: direction, tick: ctx.tick, finished: ctx.finished), frame.texture0 != nil else {
            ctx.misses += 1
            return
        }
        // stale (B371): a movie queued with a frame other than the clock's (a ring still refilling after a start, seek or
        // turn, a decoder behind the clock, a held frame). A movie's frame is always its `holdFrame` (B371). Stills and
        // live inputs have no clock frame; a miss is counted above. Counted whether or not the canvas is consumed or
        // assigned.
        if playback.ring != nil, playback.holdFrameIndex != frameIndex { ctx.stale += 1 }
        // a live source changes every tick, except a static generator (drawn once) and the clock between its seconds: those
        // let the canvas be reused like a still (B56); `encodeGenerators` makes the same call when it draws
        let changing = if let g = playback.live as? GeneratorSource { !g.isStatic && (g.kind != 112 || g.drawnSecond != Int(time(nil))) } else { playback.live != nil }
        if changing || p.effect1 == .strobe || p.effect2 == .strobe { ctx.dynamic = true }
        let scratch = Self.usesTaps(p) && frame.texture0 != nil ? playback.scratch : nil
        let lod = scratch == nil ? 0 : Self.blurLevel(p, mediaHeight: playback.height, levels: playback.scratchLevels.count)
        drawItems.append(
            DrawItem(
                playback: playback, frame: frame, frameIndex: frameIndex, p: p, intensity: intensity, master: ctx.masterIntensity, slot: slot, canvas: canvas,
                scratch: scratch, lod: lod))
    }

    /// Blur with a radius, or edge: the effects that sample the picture more than once per pixel (B2).
    static func usesTaps(_ p: LayerParameters) -> Bool {
        (p.effect1 == .blur && p.effect1A > 0) || (p.effect2 == .blur && p.effect2A > 0) || p.effect1 == .edge || p.effect2 == .edge
    }

    /// The convert pass of every draw that reads its scratch texture this tick (B2): the frame as upright RGBA into
    /// level 0, then one compute encoder writes the mip levels of the draws that blur. Before the canvas passes, on
    /// the same command buffer. Allocations: about 2 per converted draw (its render encoder) and the compute encoder
    /// once per tick (§4.6).
    private func encodeScratch(_ commandBuffer: MTLCommandBuffer) {
        var wantsMips = false
        defer { scratchPass.colorAttachments[0].texture = nil }  // not kept alive past the tick
        for i in drawItems.indices {  // one encoder at a time on a command buffer: every convert pass first, then the mips
            let item = drawItems[i]
            guard let scratch = item.scratch, let texture0 = item.frame.texture0 else { continue }
            scratchPass.colorAttachments[0].texture = scratch
            guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: scratchPass) else {
                encoderFailures.wrappingAdd(1, ordering: .relaxed)
                drawItems[i].scratch = nil  // unwritten: the draw takes the source path
                drawItems[i].lod = 0
                continue
            }
            encoder.label = scratchConvertLabel as String
            var u = LayerUniforms()
            u.kind = item.frame.kind.rawValue
            u.deep = texture0.pixelFormat == .rgba16Unorm || texture0.pixelFormat == .r16Unorm ? 1 : 0
            u.effect1.w = item.frame.bottomUp ? 1 : 0
            u.texel = SIMD4(1 / Float(max(1, scratch.width)), 1 / Float(max(1, scratch.height)), 1, 0)
            encoder.setRenderPipelineState(context.convertPipeline)
            encoder.setFragmentBytes(&u, length: MemoryLayout<LayerUniforms>.stride, index: 0)
            encoder.setFragmentTexture(texture0, index: 0)
            encoder.setFragmentTexture(item.frame.texture1 ?? texture0, index: 1)
            encoder.setFragmentTexture(item.frame.texture2 ?? texture0, index: 2)
            encoder.setFragmentSamplerState(context.linearSampler, index: 0)
            encoder.setFragmentSamplerState(context.nearestSampler, index: 1)
            encoder.setFragmentSamplerState(context.mipSampler, index: 2)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
            if item.lod > 0 { wantsMips = true }
        }
        guard wantsMips else { return }
        guard let mips = commandBuffer.makeComputeCommandEncoder() else {
            encoderFailures.wrappingAdd(1, ordering: .relaxed)
            for i in drawItems.indices where drawItems[i].lod > 0 { drawItems[i].lod = 0 }  // level 0 is written
            return
        }
        mips.label = scratchMipsLabel as String
        mips.setComputePipelineState(context.downsamplePipeline)
        mips.setSamplerState(context.linearSampler, index: 0)
        for item in drawItems where item.scratch != nil && item.lod > 0 {
            let levels = item.playback.scratchLevels
            for level in 1..<levels.count {
                mips.setTexture(levels[level - 1], index: 0)
                mips.setTexture(levels[level], index: 1)
                mips.dispatchThreads(
                    MTLSize(width: levels[level].width, height: levels[level].height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            }
        }
        mips.endEncoding()
    }

    /// The blur radius as the shader sums it: slot A values, 0–1 of 5 % of the height.
    static func blurRadius(_ p: LayerParameters) -> Float {
        (p.effect1 == .blur ? p.effect1A : 0) + (p.effect2 == .blur ? p.effect2A : 0)
    }

    /// The mip level the blur taps read (B2): about one level per halving of the radius in pixels from 4 px, at most
    /// level 3 (1/8). 0 without the levels, without blur, or with a blur of 4 px or less (level 0 is enough: no mips then).
    static func blurLevel(_ p: LayerParameters, mediaHeight: Int, levels: Int) -> Float {
        let radiusPixels = blurRadius(p) * 0.05 * Float(mediaHeight)
        guard radiusPixels > 4, levels > 1 else { return 0 }
        return min(Float(levels - 1), log2(radiusPixels / 4))
    }

    /// A master file's clock after this tick's advance (DESIGN.md §23.2): into the packet, and into this tick's table so
    /// a local slave prepared after it sees the same tick. `rate` is how the clock really moves, 0 when it does not.
    private func publishMaster(_ playback: LayerPlayback, _ p: LayerParameters, group: Int, layer: Int, in ctx: TickContext) {
        guard let sync, playback.frameCount > 1, playback.live == nil, syncClocks.count < SyncPacket.maxLayers else { return }
        let clock = playback.clock
        let direction: Double = (p.playMode.isReverse ? -1 : 1) * (clock.direction < 0 ? -1 : 1)
        let last = Float(playback.frameCount - 1)
        let inFrame = Int((p.inPoint * last).rounded()), outFrame = Int((p.outPoint * last).rounded())  // as `prepare`; in ≥ out: the clock stands
        let moving = ctx.dt > 0 && outFrame > inFrame && !clock.finished && !(p.playMode == .freeze || p.playMode == .scrub || p.playMode == .timecode)
            && !SlaveClock.showsEndFrame(clock, mode: p.playMode, lo: inFrame, hi: outFrame)
        let (lo, hi) = LayerClock.range(inFrame, outFrame, playback.frameCount)  // the frames the clock stays within (B426)
        let entry = SyncPacket.Layer(
            group: UInt8(group), layer: UInt8(layer + 1), mediaKey: UInt16(truncatingIfNeeded: playback.key.packed), fps: Float(playback.frameRate),
            position: clock.position, direction: Int8(direction), finished: clock.finished,
            rate: moving ? Float(Double(p.speed * ctx.masterSpeed) * playback.frameRate * direction) : 0,
            range: SyncPacket.Range(inFrame: UInt32(lo), outFrame: UInt32(hi), playMode: UInt8(p.playMode.rawValue)))
        syncClocks.append(entry)
        syncTable.offer(entry, from: sync.receiver.machine, at: ctx.now)
    }

    /// u0 v0 u1 v1 after crop, v0 at the picture's top: for a bottom-up texture (Syphon) the top of the picture
    /// is at v = 1, so v0 and v1 swap and the crop sides swap with them.
    static func uvRect(cropLeft: Float, cropTop: Float, cropRight: Float, cropBottom: Float, bottomUp: Bool) -> SIMD4<Float> {
        bottomUp
            ? SIMD4(cropLeft, 1 - cropTop, 1 - cropRight, cropBottom)
            : SIMD4(cropLeft, cropTop, 1 - cropRight, 1 - cropBottom)
    }

    private func encode(_ item: DrawItem, uniforms: MTLBuffer, time: Float, canvasWidth: Int, canvasHeight: Int, with encoder: MTLRenderCommandEncoder) {
        let p = item.p, playback = item.playback, frame = item.frame
        guard let texture0 = frame.texture0 else { return }
        // a live frame's size is its texture's; packed 4:2:2 (`2vuy` as `.v216`, `yuvs` as `.yuy2`) holds two pixels per texel
        let mediaWidth = playback.live != nil ? texture0.width * (frame.kind == .v216 || frame.kind == .yuy2 ? 2 : 1) : playback.width
        let mediaHeight = playback.live != nil ? texture0.height : playback.height
        let (transform, quad) = Self.geometry(
            for: p, mediaWidth: mediaWidth, mediaHeight: mediaHeight, pixelAspect: Float(playback.pixelAspect), canvasWidth: canvasWidth, canvasHeight: canvasHeight)
        var u = LayerUniforms()
        u.transform = transform
        u.quadRect = quad
        u.uvRect = Self.uvRect(cropLeft: p.cropLeft, cropTop: p.cropTop, cropRight: p.cropRight, cropBottom: p.cropBottom, bottomUp: frame.bottomUp)
        u.colour = SIMD4(p.red, p.green, p.blue, item.intensity)
        u.adjust = SIMD4(p.brightness, p.contrast, p.saturation, p.hue)
        u.effect1 = SIMD4(Float(p.effect1.rawValue), p.effect1A, p.effect1B, frame.bottomUp ? 1 : 0)  // w: rows bottom-up
        u.effect2 = SIMD4(Float(p.effect2.rawValue), p.effect2A, p.effect2B, 0)
        // xy: one coded texel (the Sobel step); z: the aspect as shown, so blur, pixelate and kaleidoscope stay round on an anamorphic layer
        u.texel = SIMD4(1 / Float(max(1, mediaWidth)), 1 / Float(max(1, mediaHeight)), Float(Double(mediaWidth) * playback.pixelAspect) / Float(max(1, mediaHeight)), time)
        u.kind = frame.kind.rawValue
        u.deep = texture0.pixelFormat == .rgba16Unorm || texture0.pixelFormat == .r16Unorm ? 1 : 0  // v216/y416, r16 planes (B119)
        if item.scratch != nil {  // converted upright this tick (B2): one RGBA texel per tap, the blur at a mip level
            u.kind = SourcePixelKind.rgba.rawValue
            u.deep = 0
            u.effect1.w = 0
            u.uvRect = Self.uvRect(cropLeft: p.cropLeft, cropTop: p.cropTop, cropRight: p.cropRight, cropBottom: p.cropBottom, bottomUp: false)
            u.lod = item.lod
        }
        u.blend = UInt32(p.blendMode.rawValue)
        u.master = item.master
        let offset = item.slot * Self.uniformStride
        (uniforms.contents() + offset).assumingMemoryBound(to: LayerUniforms.self).pointee = u
        let blur = (p.effect1 == .blur && p.effect1A > 0) || (p.effect2 == .blur && p.effect2A > 0)
        let edge = p.effect1 == .edge || p.effect2 == .edge
        encoder.setRenderPipelineState(context.layerPipelines[(blur ? 1 : 0) | (edge ? 2 : 0) | (item.scratch != nil ? 4 : 0)])
        encoder.setVertexBuffer(uniforms, offset: offset, index: 0)
        encoder.setFragmentBuffer(uniforms, offset: offset, index: 0)
        let source = item.scratch ?? texture0
        encoder.setFragmentTexture(source, index: 0)
        encoder.setFragmentTexture(item.scratch ?? frame.texture1 ?? texture0, index: 1)
        encoder.setFragmentTexture(item.scratch ?? frame.texture2 ?? texture0, index: 2)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
    }

    /// Layer quad in canvas units (half-height = 1, x spans ±aspect) and the
    /// perspective transform to clip space: fit → crop → scale → rotate XYZ →
    /// translate → camera at z = 2 (DESIGN.md §4.3). `pixelAspect` widens each
    /// media pixel (anamorphic movies, 1 for square pixels; B19).
    static func geometry(for p: LayerParameters, mediaWidth: Int, mediaHeight: Int, pixelAspect: Float = 1, canvasWidth: Int, canvasHeight: Int) -> (simd_float4x4, SIMD4<Float>) {
        let aspect = Float(canvasWidth) / Float(max(1, canvasHeight))
        let shownWidth = Float(mediaWidth) * pixelAspect
        let mediaAspect = shownWidth / Float(max(1, mediaHeight))
        var w: Float, h: Float
        switch p.fitMode {
        case .fit:
            if mediaAspect > aspect { w = aspect; h = aspect / mediaAspect } else { h = 1; w = mediaAspect }
        case .fill:
            if mediaAspect > aspect { h = 1; w = mediaAspect } else { w = aspect; h = aspect / mediaAspect }
        case .stretch:
            w = aspect; h = 1
        case .native:
            h = Float(mediaHeight) / Float(max(1, canvasHeight)); w = shownWidth / Float(max(1, canvasHeight))
        }
        let quad = SIMD4(-w + 2 * w * p.cropLeft, -h + 2 * h * p.cropBottom, w - 2 * w * p.cropRight, h - 2 * h * p.cropTop)
        let scale = simd_float4x4(diagonal: SIMD4(p.scaleX, p.scaleY, 1, 1))
        // X first, then Y, then Z
        let rotation = simd_float4x4(
            simd_quatf(angle: p.rotationZ, axis: SIMD3(0, 0, 1)) * simd_quatf(angle: p.rotationY, axis: SIMD3(0, 1, 0)) * simd_quatf(angle: p.rotationX, axis: SIMD3(1, 0, 0)))
        var translate = matrix_identity_float4x4
        translate.columns.3 = SIMD4(p.positionX * 2 * aspect, p.positionY * 2, p.positionZ, 1)
        // camera distance 2: z = +1 doubles the size, z = −1 shows it at two thirds; near plane 0.2 in front of the camera
        let distance: Float = 2, near: Float = 0.1
        let projection = simd_float4x4(SIMD4(1 / aspect, 0, 0, 0), SIMD4(0, 1, 0, 0), SIMD4(0, 0, -1 / distance, -1 / distance), SIMD4(0, 0, 1 - near, 1))
        return (projection * translate * rotation * scale, quad)
    }

    // MARK: Layer preview

    /// Draws layer `index` (0-based) alone as the last canvas pass drew it (transform, crop, colour, effects, intensity,
    /// both quads of a dissolve), with normal blending over black, into `pass` (canvas format, canvas aspect, any size).
    /// Render thread, after the canvas pass of the tick (`previewTap`); a layer with nothing on the canvas stays black.
    /// `uniforms` (the caller's) holds 3 × 2 slots of `uniformStride`; `ring` (0…2) picks the pair this call writes.
    /// False (nothing encoded, the caller keeps its last frame) while the target's aspect is not the canvas aspect: after
    /// `reconfigure` and before `PreviewHub.rebuild` makes the streamer again at the new size.
    ///
    /// Frame lifetime: the items are this tick's `prepare` selection (`drawItems` on a reuse tick, which equals the
    /// drawn list; `drawnItems` right after a canvas pass, swapped in from `drawItems`), never an older list. A ring
    /// frame selected this tick goes back to its decoder only once this tick's command buffer has completed
    /// (`LayerPlayback.select`, B405), and stills and live textures are held by their playback, so they outlive this
    /// command buffer exactly as they do for the canvas pass encoded on it.
    func drawLayer(_ index: Int, into pass: MTLRenderPassDescriptor, uniforms: MTLBuffer, ring: Int, commandBuffer: MTLCommandBuffer) -> Bool {
        // drawn as on its own canvas (multiple canvases): that canvas's aspect and geometry
        guard let target = pass.colorAttachments[0].texture, let t = self.target(forLayer: index) else { return false }
        let canvasWidth = targets[t].width, canvasHeight = targets[t].height
        guard abs(Double(target.width * canvasHeight) / Double(max(1, target.height * canvasWidth)) - 1) < 0.02,
            let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass)
        else { return false }
        encoder.label = layerPreviewLabel as String
        encodeAlone(index, uniforms: uniforms, slotBase: ring * 2, canvasWidth: canvasWidth, canvasHeight: canvasHeight, with: encoder)
        encoder.endEncoding()
        return true
    }

    /// Layer `index`'s items of this tick (see `drawLayer`) with Normal blending; their uniforms at `slotBase` and, for
    /// the outgoing picture of a dissolve, `slotBase + 1`.
    private func encodeAlone(_ index: Int, uniforms: MTLBuffer, slotBase: Int, canvasWidth: Int, canvasHeight: Int, with encoder: MTLRenderCommandEncoder) {
        encoder.setFragmentSamplerState(context.linearSampler, index: 0)
        encoder.setFragmentSamplerState(context.nearestSampler, index: 1)
        encoder.setFragmentSamplerState(context.mipSampler, index: 2)
        for var item in shownItems where item.slot / 2 == index {
            item.p.blendMode = .normal  // multiply or darken over black would show nothing
            item.slot = slotBase + item.slot % 2
            encode(item, uniforms: uniforms, time: drawnTime, canvasWidth: canvasWidth, canvasHeight: canvasHeight, with: encoder)
        }
    }

    // MARK: Thumbnail atlas (B29)

    /// Render thread, after the canvas pass of the tick: per render layer the size of its canvas (canvas 1's when that
    /// canvas does not render) and whether it shows something this tick (media with intensity > 0 on a canvas that renders).
    func thumbnailCanvases() -> [(width: Int, height: Int, visible: Bool)] {
        let items = shownItems
        return layers.map { layer in
            if let item = items.first(where: { $0.slot / 2 == layer.index && $0.canvas >= 0 }) {
                return (targets[item.canvas].width, targets[item.canvas].height, true)
            }
            let t = targets[target(forLayer: layer.index) ?? 0]
            return (t.width, t.height, false)
        }
    }

    /// Draws each layer with a cell (`cells` indexed like `thumbnailCanvases`) alone into that cell of `pass`'s texture
    /// (canvas format), as `drawLayer` does, in one render pass that clears everything else to black. Same frame
    /// lifetime as `drawLayer`. Uniforms: three rotating thirds of a buffer the compositor keeps for this.
    func drawThumbnails(_ cells: [ThumbnailAtlas.Cell?], into pass: MTLRenderPassDescriptor, commandBuffer: MTLCommandBuffer) -> Bool {
        if thumbnailUniforms == nil { thumbnailUniforms = context.device.makeBuffer(length: Self.uniformStride * maxLayers * 2 * 3, options: .storageModeShared) }
        guard let uniforms = thumbnailUniforms, let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else { return false }
        encoder.label = thumbnailAtlasLabel as String
        let items = shownItems
        for (i, layer) in layers.enumerated() where i < cells.count {
            guard let cell = cells[i], let canvas = items.first(where: { $0.slot / 2 == layer.index && $0.canvas >= 0 })?.canvas else { continue }
            encoder.setViewport(MTLViewport(originX: Double(cell.x), originY: Double(cell.y), width: Double(cell.width), height: Double(cell.height), znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: cell.x, y: cell.y, width: cell.width, height: cell.height))
            encodeAlone(
                layer.index, uniforms: uniforms, slotBase: (thumbnailRing * maxLayers + i) * 2, canvasWidth: targets[canvas].width, canvasHeight: targets[canvas].height,
                with: encoder)
        }
        encoder.endEncoding()
        thumbnailRing = (thumbnailRing + 1) % 3
        return true
    }

    // MARK: Secondary displays

    /// The DMX side's copy (B71: not the compositor thread, so never `read()`) into `scratch`, whose arrays have their
    /// size already: the lock covers only the copy, and nothing is allocated on the display's thread.
    func copyLatest(into scratch: PresentParameters) {
        parameters.withLatest { slot in
            (scratch.master, scratch.masterPattern) = (slot.masterControl == .blackout ? 0 : slot.master, slot.testPattern)
            for i in scratch.outputs.indices {
                (scratch.outputs[i], scratch.keystones[i], scratch.presets[i], scratch.morphs[i]) = (slot.outputs[i], slot.keystones[i], slot.presets[i], slot.morphs[i])
            }
        }
    }

    /// Draws the latest completed canvas through `set` into a drawable of another display (DESIGN.md §4.5):
    /// its own command buffer on the caller's thread; `uniforms` and `scratch` belong to that caller. `now` (host time,
    /// the frame's target) is where a preset morph stands.
    public func present(_ set: OutputSet, to drawable: CAMetalDrawable, uniforms: MTLBuffer, scratch: PresentParameters, at now: Double) {
        guard let commandBuffer = context.queue.makeCommandBuffer() else {
            outputEncoderFailures.wrappingAdd(1, ordering: .relaxed)
            return
        }
        guard encodePresent(set, into: drawable.texture, uniforms: uniforms, scratch: scratch, at: now, commandBuffer: commandBuffer) else {
            commandBuffer.commit()  // a Freeze may have encoded its copies: they must run, or the held textures stay undefined
            return
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }

    /// `present` up to the drawable (tests draw into a texture of their own): holds and draws into `texture` on
    /// `commandBuffer`; false (counted) when no encoder could be made.
    func encodePresent(_ set: OutputSet, into texture: MTLTexture, uniforms: MTLBuffer, scratch: PresentParameters, at now: Double, commandBuffer: MTLCommandBuffer) -> Bool {
        copyLatest(into: scratch)
        let outputs = scratch.outputs
        // one tick's canvases for the whole draw (the compositor may complete another meanwhile) and their Master
        let (frame, index, canvasMaster) = completedCanvases()
        func canvas(_ id: Int) -> MTLTexture? { frame.first { $0.id == id }?.textures[index] }
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = texture
        pass.colorAttachments[0].loadAction = .clear  // to opaque black, the default clear colour
        pass.colorAttachments[0].storeAction = .store
        OutputPass.holdFrozen(set, canvas: canvas, outputs: outputs, master: canvasMaster, buffer: commandBuffer, pool: freezePool)
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            outputEncoderFailures.wrappingAdd(1, ordering: .relaxed)
            return false
        }
        encoder.label = "secondary output"
        OutputPass.draw(
            set, canvas: canvas, encoder: encoder, context: context, uniforms: uniforms,
            master: scratch.master, masterPattern: scratch.masterPattern, outputs: outputs, keystones: scratch.keystones, presets: scratch.presets,
            morphs: scratch.morphs, now: now)
        encoder.endEncoding()
        return true
    }

    // MARK: Diagnostics

    /// Reads the most recently completed canvas back as 8-bit RGBA (tests and thumbnails; allocates, blocks on the GPU).
    public func readback(canvas id: Int? = nil) -> (width: Int, height: Int, rgba: [UInt8]) {
        guard let texture = id.map({ latestCanvas(id: $0) }) ?? Optional(latestCanvas), let buffer = blitToShared(texture, bytesPerPixel: 8)
        else { return (0, 0, []) }
        let halves = buffer.contents().assumingMemoryBound(to: Float16.self)
        var rgba = [UInt8](repeating: 0, count: texture.width * texture.height * 4)
        for i in rgba.indices { rgba[i] = UInt8(max(0, min(255, (Float(halves[i]) * 255).rounded()))) }
        return (texture.width, texture.height, rgba)
    }

    /// `texture` copied into a new shared buffer, rows packed; blocks until the GPU is done. Internal for the tests'
    /// `readbackOutput`.
    func blitToShared(_ texture: MTLTexture, bytesPerPixel: Int) -> MTLBuffer? {
        let bytesPerRow = texture.width * bytesPerPixel
        guard let buffer = context.device.makeBuffer(length: bytesPerRow * texture.height, options: .storageModeShared),
            let commandBuffer = context.queue.makeCommandBuffer(), let blit = commandBuffer.makeBlitCommandEncoder()
        else { return nil }
        blit.copy(
            from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
            sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1), to: buffer, destinationOffset: 0,
            destinationBytesPerRow: bytesPerRow, destinationBytesPerImage: bytesPerRow * texture.height)
        blit.endEncoding()
        commandBuffer.commit()
        commandBuffer.waitUntilCompleted()
        return buffer
    }
}

/// A secondary display's copy of the Master and output values (`Compositor.copyLatest`), owned by its driver and reused
/// every frame: the arrays keep their size, so a copy allocates nothing.
public final class PresentParameters: @unchecked Sendable {
    var master: Float = 1
    var masterPattern: TestPattern = .off
    var outputs = [OutputParameters](repeating: OutputParameters(), count: ParameterSnapshotSlot.maxOutputs)
    var keystones = [simd_float3x3](repeating: matrix_identity_float3x3, count: ParameterSnapshotSlot.maxOutputs)
    var presets = [UInt8](repeating: 0, count: ParameterSnapshotSlot.maxOutputs)
    var morphs = [PresetMorph](repeating: PresetMorph(), count: ParameterSnapshotSlot.maxOutputs)
    public init() {}
}
