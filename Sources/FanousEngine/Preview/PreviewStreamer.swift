// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import CoreImage
import CoreMedia
import CoreVideo
import Foundation
import FanousCore
import Logging
import Metal
import Synchronization
import VideoToolbox

/// Canvas preview for browsers (DESIGN.md §11.3, ADR-0014): every N-th compositor tick the canvas (or one output,
/// or one layer alone) is drawn through the output pass into a small BGRA `CVPixelBuffer` from a Metal-compatible pool (no
/// readback), encoded on the preview queue as H.264 (Baseline, no B-frames, 1 s GOP) for WebCodecs, or as
/// JPEG at 5 fps for clients without WebCodecs. One encoder, shared by every subscriber.
/// One streamer per (target, size class): `PreviewHub`.
public final class PreviewStreamer: @unchecked Sendable {
    public struct Subscriber: Sendable {
        public var connection: StateServer.Connection
        public var stream: UInt32
        public var jpeg: Bool
        /// On its canvas's stream instead of its target's at the encoder limit (B70): its `stream` descriptions say
        /// `fallback: true` (B96)
        public var fallback = false
        /// H.264, set by `subscribe`: no frame until a key frame, which goes with its `stream` description first (B42).
        /// A frame of this stream before its description would reach the browser's decoder of the stream it came from.
        var waiting = false

        func same(_ other: Subscriber) -> Bool { connection === other.connection && stream == other.stream }
    }

    public let width: Int
    public let height: Int
    public let fps: Double
    /// The canvas this streamer shows ("canvas:<id>" targets); output streamers sample canvas 1 here and the others
    /// through `tap`'s lookup.
    public var canvasID = 1
    /// When set, the preview shows this output (post-warp/blend) instead of the canvas; compiled for the preview size.
    /// Swapped by `Engine.previewOutput` at every mapping edit while the compositor taps (B273): the writer locks, `tap`
    /// only tries and on a busy lock draws the set it took last.
    public var outputSet: OutputSet? {
        get { outputSetBox.withLock { $0 } }
        set { _ = outputSetBox.withLock { old in defer { old = newValue }; return old } }  // the old set is freed after the unlock, not under it
    }
    private let outputSetBox = Mutex<OutputSet?>(nil)
    private var tapOutputSet: OutputSet?  // compositor thread only
    /// Target "layer:<n>": the 0-based layer this preview shows alone (`showLayer`); nil = canvas or output.
    public private(set) var layer: Int?
    private weak var layerCompositor: Compositor?
    private let layerPass = MTLRenderPassDescriptor()
    private var layerUniforms: MTLBuffer?
    private var layerRing = 0
    private let parameters: TripleBuffer<ParameterSnapshotSlot>
    /// One per preview frame that may be on the GPU (`maxInFlight`, B314): a tap writes the next while earlier frames may
    /// still read theirs.
    private let mappedUniforms: [MTLBuffer]
    private var mappedRing = 0
    private let context: MetalContext
    private let logger: Logger
    let queue = DispatchQueue(label: "org.fanous.preview", qos: .utility)  // tests block it (B302)
    let subscribers = Mutex<[Subscriber]>([])  // internal: a test holds it (B309)
    /// Subscribers and H.264 subscribers, stored by the writers under `subscribers`' lock, so the compositor thread reads
    /// them without it (B309).
    private let subscriberCount = Atomic<Int>(0)
    private let h264Count = Atomic<Int>(0)
    private var pool: CVPixelBufferPool?
    private var textureCache: CVMetalTextureCache?
    /// Preview queue: the H.264 session, made on the first H.264 consumer and released with the last (B66).
    private var session: VTCompressionSession?
    /// Preview queue: a session is being made (`ensureSession`).
    private var creating = false
    /// Preview queue: creations started, so a late "not ready" timer names only its own.
    private var creations = 0
    /// Preview queue: the last attempt failed; frames do not retry it, a new H.264 subscriber does.
    private var sessionFailed = false
    /// Preview queue: a new H.264 subscriber waits for a key frame; the next frame encoded is one, at most one forced
    /// key frame per `forceKeyEvery` seconds of stream time (a reconnect loop must not make every frame a key frame, B42).
    private var forceKey = false
    private var lastForcedKey = -Double.infinity
    static let forceKeyEvery = 0.25
    /// Preview queue: "preview encoder not ready after 5 s" was logged, so "ready" ends it at warning (B42).
    private var slowSession = false
    /// Preview queue: a session the system ended was dropped (`dropLost`) and the next one is not made yet. Sessions made
    /// again after a loss are at most one per `remakeEvery` (as `MovieSource.rebuildEvery`), so an encoder service in a
    /// crash loop is not hit at the preview frame rate; meanwhile H.264 viewers get no frames and hold their last picture.
    private var remakePending = false
    private var lastRemake: ContinuousClock.Instant?
    /// Tests: the bound and the clock it is measured on.
    var remakeEvery: Duration = .seconds(1)
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    /// Preview queue: sessions made again after a loss (tests).
    private(set) var remakes = 0
    /// Preview queue: "preview encoder lost" was logged and no frame was delivered since: further losses and the "ready"
    /// of the sessions made again log nothing until one is, which logs "preview encoder delivering again" (B42: warning).
    private var lossLogged = false
    /// Preview queue: lines "preview encoder lost" written, sessions dropped (tests).
    private(set) var lossesLogged = 0
    private(set) var drops = 0
    /// Tests: the encode call returns this status instead of encoding (a refused call, whose callback never runs).
    var refusedEncodeStatus: OSStatus?
    private let uniforms: MTLBuffer
    private let pass = MTLRenderPassDescriptor()
    private var tickCounter = 0
    private let everyNth: Int
    /// Tap interval while only JPEG consumers (5 fps) are listening: the GPU copy is throttled too, not just the encode.
    private let jpegEveryNth: Int
    private var avcC: [UInt8] = []
    private var lastJPEG = 0.0
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    public let framesIn = Atomic<Int>(0)
    public let framesOut = Atomic<Int>(0)
    public let skipped = Atomic<Int>(0)
    /// B302: preview frames tapped whose encode on the preview queue has not finished, counted from the tap, so a frame
    /// still on the GPU counts. At `maxInFlight` the tap skips (`skipped`), so a stalled queue (a JPEG encode that hangs,
    /// B99; starved utility QoS) holds that many pixel buffers, not one per preview frame allocated on the compositor
    /// thread; a GPU several ticks behind delays the completions and reaches the cap too. The pool refuses more than
    /// `poolLimit` in use besides (VideoToolbox holds the frames it encodes).
    private let inFlight = Atomic<Int>(0)
    /// The display paths keep at most 3 frames in flight (DESIGN.md §4.6), each may carry a tapped frame, plus one being
    /// encoded; headless ticking can run 8 deep (the compositor's ring), so a GPU several ticks behind also reaches the cap
    /// and skips. Measured by the coordinator: a cap of 2 skipped about 1.4 frames a second in normal use (an H.264 640 and
    /// a JPEG 320 preview open, 61 fps headless canvas), a cap of 4 none.
    static let maxInFlight = 4
    private let poolLimit = BGRAPixelPool.threshold(8)
    /// Tests: `inFlight`.
    var framesInFlight: Int { inFlight.load(ordering: .relaxed) }
    /// JPEG frames made (`/metrics` `preview.jpegOut`), frames whose JPEG encode returned nil (`preview.jpegFailed`,
    /// logged once per streamer) and JPEG sends a subscriber's connection refused (`preview.jpegDropped`): a JPEG viewer
    /// that gets nothing tells the encoder from the send queue and from what comes after it (B99).
    public let jpegOut = Atomic<Int>(0)
    public let jpegFailed = Atomic<Int>(0)
    public let jpegDropped = Atomic<Int>(0)
    /// Set by the first JPEG encode that had not returned 3 s after it started, which is logged: on CI's "Apple M1 (Virtual)"
    /// runners the refused viewer's streamer's first `jpegRepresentation` never returned and its serial queue stayed
    /// blocked (B99, measured).
    private let jpegHangLogged = Atomic<Bool>(false)
    /// The latest JPEG (bytes, width, height) for CITP streaming frames; produced at 5 fps while anyone wants it.
    public let latestJPEG = Mutex<([UInt8], Int, Int)?>(nil)
    /// Set by the CITP server while a console streams; nil = only WebSocket JPEG subscribers count.
    nonisolated(unsafe) public var externalJPEGWanted: (@Sendable () -> Bool)?
    /// Tests: every delivered H.264 access unit with the current avcC.
    nonisolated(unsafe) var onFrame: (([UInt8], [UInt8]) -> Void)?
    /// The compositor's Freeze copies (B315), for an output preview that holds on its own (an output not on the clock-master
    /// display). Set by the engine; without it such a preview draws a frozen output black.
    nonisolated(unsafe) public var freezePool: FreezePool?
    /// Tests: encode even without subscribers.
    nonisolated(unsafe) var alwaysEncode = false

    public init(context: MetalContext, width: Int, height: Int, fps: Double, canvasFPS: Double, parameters: TripleBuffer<ParameterSnapshotSlot>, logger: Logger) throws {
        self.context = context
        self.parameters = parameters
        mappedUniforms = try (0..<Self.maxInFlight).map { _ in
            guard let mapped = context.device.makeBuffer(length: Compositor.mappedUniformsLength, options: .storageModeShared) else { throw RenderError.pipeline("preview mapped uniforms") }
            return mapped
        }
        self.width = width & ~1
        self.height = height & ~1
        self.fps = fps
        self.logger = logger
        everyNth = max(1, Int((canvasFPS / fps).rounded()))
        jpegEveryNth = max(1, Int((canvasFPS / 5).rounded()))
        guard let uniforms = context.device.makeBuffer(length: 256, options: .storageModeShared) else { throw RenderError.pipeline("preview uniforms") }
        self.uniforms = uniforms
        uniforms.contents().assumingMemoryBound(to: OutputUniforms.self).pointee = {
            var o = OutputUniforms()
            o.size = SIMD2(Float(self.width), Float(self.height))
            return o
        }()
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        guard let pool = BGRAPixelPool.make(width: self.width, height: self.height, minimumBufferCount: 4) else { throw RenderError.pipeline("preview pixel buffer pool") }
        self.pool = pool
        guard let cache = BGRAPixelPool.textureCache(device: context.device) else { throw RenderError.pipeline("preview texture cache") }
        textureCache = cache
    }

    deinit {
        if let session { VTCompressionSessionInvalidate(session) }
    }

    /// Shows layer `index` (0-based) alone instead of the canvas: each preview frame `Compositor.drawLayer` renders it
    /// into a canvas-format texture at the preview size, which then goes through the same downscale and encode as the
    /// canvas. Called before the streamer is published (the hub's `configure`).
    public func showLayer(_ index: Int, of compositor: Compositor) throws {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalContext.canvasFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = [.renderTarget, .shaderRead]
        descriptor.storageMode = .private
        guard let texture = context.device.makeTexture(descriptor: descriptor),
            let uniforms = context.device.makeBuffer(length: Compositor.uniformStride * 2 * Self.maxInFlight, options: .storageModeShared)
        else { throw RenderError.pipeline("layer preview texture") }
        texture.label = "layer preview"
        layerPass.colorAttachments[0].texture = texture
        layerPass.colorAttachments[0].loadAction = .clear  // to opaque black, the default clear colour
        layerPass.colorAttachments[0].storeAction = .store
        layerUniforms = uniforms
        layerCompositor = compositor
        layer = index
    }

    /// The layer picture of the last preview frame (tests).
    var layerTexture: MTLTexture? { layerPass.colorAttachments[0].texture }

    // MARK: Subscribers

    public var hasSubscribers: Bool { subscriberCount.load(ordering: .acquiring) > 0 }
    var subscriberList: [Subscriber] { subscribers.withLock { $0 } }
    private var wantsH264: Bool { alwaysEncode || h264Count.load(ordering: .acquiring) > 0 }

    /// Under `subscribers`' lock, after a change.
    private func count(_ subscribers: [Subscriber]) {
        subscriberCount.store(subscribers.count, ordering: .releasing)
        h264Count.store(subscribers.reduce(0) { $0 + ($1.jpeg ? 0 : 1) }, ordering: .releasing)
    }
    /// Anyone who needs canvas frames: a WebSocket subscriber or a CITP console that streams.
    public var wantsFrames: Bool { alwaysEncode || hasSubscribers || externalJPEGWanted?() == true }

    /// Adds a subscriber; an H.264 one gets its `stream` description (avcC) with its first frame, a key frame: the next
    /// one encoded, forced (B42), or the first of the session its subscription starts making.
    public func subscribe(_ subscriber: Subscriber) {
        var subscriber = subscriber
        subscriber.waiting = !subscriber.jpeg
        subscribers.withLock { [subscriber] in
            $0.append(subscriber)
            count($0)
        }
        if !subscriber.jpeg {
            queue.async { [self] in
                sessionFailed = false  // a new viewer tries again
                ensureSession()
                forceKey = true
            }
        }
    }

    /// Replaced or released by the hub (B309 review): its subscribers moved on or left, and its encoder session goes on the
    /// preview queue, so whichever thread lets go of it last (the compositor's tick list, after its next free try)
    /// invalidates no session there. The rest of its teardown (pixel buffer pool, texture cache, textures) can still run on
    /// the compositor thread when the tick's list lets go of it last, as before.
    func retire() {
        subscribers.withLock {
            $0.removeAll()
            count($0)
        }
        queue.async { [self] in releaseSessionIfUnwanted() }
    }

    /// Preview queue: an H.264 session is open (tests).
    var hasSession: Bool { session != nil }

    /// Drops `stream` of `connection`, or every stream of it when `stream` is nil.
    public func remove(connection: StateServer.Connection, stream: UInt32? = nil) {
        subscribers.withLock {
            $0.removeAll { $0.connection === connection && (stream == nil || $0.stream == stream) }
            count($0)
        }
        queue.async { [self] in releaseSessionIfUnwanted() }
    }

    // MARK: Compositor thread

    /// `Compositor.previewTap`: encodes the downscale into the tick's command buffer when a frame is due.
    /// `canvases` looks up the other canvases of this tick (outputs whose slices use them); `live` is the set the tick
    /// draws (its one read of `Compositor.outputSet`, B110), whose held frames an output preview shows (B107).
    public func tap(canvas: MTLTexture, commandBuffer: MTLCommandBuffer, target: Double, canvases: ((Int) -> MTLTexture?)? = nil, live: OutputSet? = nil) {
        tickCounter &+= 1
        guard wantsFrames, tickCounter % (wantsH264 ? everyNth : jpegEveryNth) == 0, let pool, let textureCache else { return }
        guard inFlight.load(ordering: .relaxed) < Self.maxInFlight,
            let (pixelBuffer, cvTexture) = BGRAPixelPool.buffer(from: pool, cache: textureCache, width: width, height: height, limit: poolLimit),
            let texture = CVMetalTextureGetTexture(cvTexture)
        else {
            skipped.wrappingAdd(1, ordering: .relaxed)
            return
        }
        var canvas = canvas
        if let layer {
            guard let compositor = layerCompositor, let layerUniforms, let layerTexture,
                compositor.drawLayer(layer, into: layerPass, uniforms: layerUniforms, ring: layerRing, commandBuffer: commandBuffer)
            else {
                skipped.wrappingAdd(1, ordering: .relaxed)
                return
            }
            layerRing = (layerRing + 1) % Self.maxInFlight  // one uniform slot per preview frame that may be on the GPU (B314)
            canvas = layerTexture
        }
        // Freeze holds the output preview too (B107); before the render encoder, as `holdFrozen` blits
        if let taken = outputSetBox.withLockIfAvailable({ $0 }) { tapOutputSet = taken }  // busy: the set taken last (B273); the replaced one is released after the unlock
        let outputSet = tapOutputSet
        if let set = outputSet, let plan = set.plans.first {
            if let shown = live?.plans.first(where: { $0.id == plan.id }) {
                // on the clock-master display: the frame its projector holds, no copy. The tick holds before it taps
                // (B110), so on the engage tick this is the copy blitted earlier on the same command buffer
                // its own pooled holds (from an earlier own hold) go back first; the projector's are copied only while the
                // output is frozen and held, so the live plan's dictionary is not shared while it inserts (an engage, or a
                // retry while `missed` or `pending`, would copy it on write)
                if plan.pooled { OutputPass.release(plan, to: freezePool) }
                let frozen = OutputPass.fixture(for: plan, in: parameters.current().outputs).control == .freeze
                if frozen, !shown.missed, !shown.pending {
                    (plan.held, plan.heldMaster, plan.pooled, plan.missed, plan.pending) = (shown.held, shown.heldMaster, false, false, false)
                } else {
                    if !plan.held.isEmpty { plan.held = [:] }
                    (plan.pooled, plan.missed, plan.pending) = (false, frozen && shown.missed, frozen && shown.pending)
                }
                // the live plan carries the hold across a recompile (B111); a replaced preview set's own pooled holds go back
                // to the pool, as nothing adopts them on this path (B315)
                if !set.adopted {  // the lock once per set (B309)
                    set.adopted = true
                    if let previous = set.previous.withLock({ p -> OutputSet? in defer { p = nil }; return p }) {
                        for old in previous.plans where old.pooled { OutputPass.release(old, to: freezePool) }
                    }
                }
            } else {
                // a secondary display holds on its own thread, an unbound output nowhere: a copy of its own, from the
                // first preview frame after Freeze engaged
                // holds copied from the live plan while this output was on the clock-master display are not this plan's
                // to give back: drop them and hold its own (B315)
                if !plan.pooled, !plan.held.isEmpty { (plan.held, plan.missed, plan.pending) = ([:], false, false) }
                let snapshot = parameters.current()
                OutputPass.holdFrozen(
                    set, canvas: { $0 == canvasID ? canvas : canvases?($0) }, outputs: snapshot.outputs,
                    master: snapshot.masterControl == .blackout ? 0 : snapshot.master, buffer: commandBuffer, pool: freezePool)
            }
        }
        pass.colorAttachments[0].texture = texture
        guard let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: pass) else {
            skipped.wrappingAdd(1, ordering: .relaxed)
            return
        }
        encoder.label = Compositor.previewLabel as String
        if let set = outputSet {
            // called from the compositor tick: the slot that tick read, never a second `read()`, which could hand
            // the tick's slot back to the writer while the tick still draws from it (B71)
            let snapshot = parameters.current()
            OutputPass.draw(
                set, canvas: { $0 == canvasID ? canvas : canvases?($0) }, encoder: encoder, context: context, uniforms: mappedUniforms[mappedRing],
                master: snapshot.masterControl == .blackout ? 0 : snapshot.master, masterPattern: snapshot.testPattern, outputs: snapshot.outputs,
                keystones: [], presets: [], morphs: [], now: target)  // the edited mapping, without keystone, preset or morph, so the editor's handles stay where the drag lands (§9.10 item 3); `target` for a pattern lease's end (B102)
            mappedRing = (mappedRing + 1) % Self.maxInFlight
        } else {
            encoder.setRenderPipelineState(context.outputPipeline)
            encoder.setFragmentBuffer(uniforms, offset: 0, index: 0)
            encoder.setFragmentTexture(canvas, index: 0)
            encoder.setFragmentSamplerState(context.linearSampler, index: 0)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        }
        encoder.endEncoding()
        framesIn.wrappingAdd(1, ordering: .relaxed)
        // the CVMetalTexture must outlive the GPU work; neither is touched on this thread again
        nonisolated(unsafe) let keep = cvTexture, frame = pixelBuffer
        inFlight.wrappingAdd(1, ordering: .relaxed)
        commandBuffer.addCompletedHandler { [self] buffer in
            _ = keep
            guard buffer.status == .completed else {
                inFlight.wrappingSubtract(1, ordering: .relaxed)
                return
            }
            queue.async { [self] in
                encode(frame, target: target)
                inFlight.wrappingSubtract(1, ordering: .relaxed)
            }
        }
    }

    // MARK: Preview queue

    /// Tests: the H.264 session exists.
    var hasEncoder: Bool { queue.sync { session != nil } }

    /// Preview queue: starts making the H.264 session, off this queue. B66: on CI's macOS VM `VTCompressionSessionCreate`
    /// sometimes never returned when it ran in `init` at engine start; made here it holds neither engine start nor
    /// this streamer's JPEG frames, and H.264 frames are skipped until it is in.
    private func ensureSession() {
        guard session == nil, !creating, wantsH264 else { return }
        creating = true
        creations &+= 1
        let mine = creations
        let started = Date()
        let (width, height, fps, queue) = (width, height, fps, queue)
        let size = "\(width)x\(height)"
        queue.asyncAfter(deadline: .now() + 5) { [weak self] in
            guard let self, creating, creations == mine else { return }
            slowSession = true
            logger.warning("preview encoder not ready after 5 s", metadata: ["size": "\(size)"])
        }
        // the streamer is not captured: a create that never returns pins one thread, not the streamer's buffers
        DispatchQueue.global(qos: .utility).async { [weak self] in
            nonisolated(unsafe) let result = Result { try Self.makeSession(width: width, height: height, fps: fps) }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard self != nil else {
                if case .success(let made) = result { VTCompressionSessionInvalidate(made) }
                return
            }
            queue.async { [weak self] in
                guard let self else {
                    if case .success(let made) = result { VTCompressionSessionInvalidate(made) }
                    return
                }
                creating = false
                switch result {
                case .success(let made) where wantsH264:
                    session = made
                    // a frame of a released session can deliver after the release and leave its avcC here; this
                    // session's parameter sets may be byte-identical, so without a reset no description would go out
                    avcC = []
                    if !lossLogged { logger.log(level: slowSession ? .warning : .info, "preview encoder ready", metadata: ["size": "\(size)", "ms": "\(ms)"]) }  // B42
                    slowSession = false
                case .success(let made):
                    VTCompressionSessionInvalidate(made)  // its viewers left meanwhile
                case .failure(let error):
                    // viewers fall back to JPEG when no `stream` description arrives (Preview.svelte)
                    sessionFailed = true
                    logger.warning("preview encoder failed", metadata: ["size": "\(size)", "ms": "\(ms)", "error": "\(error)"])
                }
            }
        }
    }

    /// Preview queue: the session, or nil while there is none (this frame has no H.264; a missing one is started).
    private func readySession() -> VTCompressionSession? {
        if remakePending {
            let at = now()
            guard lastRemake.map({ $0.duration(to: at) >= remakeEvery }) ?? true else { return nil }
            lastRemake = at
            remakePending = false
            remakes += 1
        }
        if !sessionFailed { ensureSession() }
        return session
    }

    /// Preview queue: the last H.264 viewer left, so the session goes (the canvas streamer lives as long as the engine).
    private func releaseSessionIfUnwanted() {
        guard !wantsH264 else { return }
        lossLogged = false  // the viewers left: the next session's "ready" is logged again
        guard let session else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        avcC = []  // the next session's first frame sends its description
        logger.info("preview encoder released", metadata: ["size": "\(width)x\(height)"])
    }

    /// Any thread.
    private static func makeSession(width: Int, height: Int, fps: Double) throws -> VTCompressionSession {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(
            allocator: nil, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
            imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard status == noErr, let session else { throw RenderError.pipeline("VTCompressionSession \(status)") }
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: Int(fps) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: 1 as CFNumber)
        // 1.5 Mbit/s at 640×360 (DESIGN.md §11.3); the other size classes in proportion to their pixels, 0.5–4 Mbit/s
        let bitRate = min(4_000_000, max(500_000, 1_500_000 * width * height / (640 * 360)))
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: bitRate as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: fps as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(session)
        return session
    }

    private func encode(_ pixelBuffer: CVPixelBuffer, target: Double) {
        let (h264, jpeg) = subscribers.withLock { subs in (subs.filter { !$0.jpeg }, subs.filter { $0.jpeg }) }
        if !jpeg.isEmpty || externalJPEGWanted?() == true, target - lastJPEG >= 0.18 {  // taps come every 0.2 s when only JPEG listens
            lastJPEG = target
            // off this queue, which the hang blocks; encodes run one at a time and each ends in jpegOut or jpegFailed
            let finished = jpegOut.load(ordering: .relaxed) + jpegFailed.load(ordering: .relaxed)
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self, jpegOut.load(ordering: .relaxed) + jpegFailed.load(ordering: .relaxed) == finished else { return }
                if !jpegHangLogged.exchange(true, ordering: .relaxed) {
                    logger.warning("preview JPEG encode did not return within 3 s; this streamer's JPEG and H.264 frames wait until it does", metadata: ["size": "\(width)x\(height)", "target": "\(layer.map { "layer:\($0)" } ?? (outputSet != nil ? "output" : "canvas:\(canvasID)"))"])
                }
            }
            if let data = ciContext.jpegRepresentation(of: CIImage(cvPixelBuffer: pixelBuffer), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.7]) {
                let bytes = Array(data)
                latestJPEG.withLock { $0 = (bytes, width, height) }
                for s in jpeg where !s.connection.send(stream: s.stream, kind: .jpeg, payload: bytes) { jpegDropped.wrappingAdd(1, ordering: .relaxed) }
                jpegOut.wrappingAdd(1, ordering: .relaxed)
            } else if jpegFailed.wrappingAdd(1, ordering: .relaxed).oldValue == 0 {
                logger.warning("preview JPEG encode failed", metadata: ["size": "\(width)x\(height)"])
            }
        }
        guard !h264.isEmpty || alwaysEncode, let session = readySession() else { return }
        let pts = CMTime(value: Int64(target * 1_000_000), timescale: 1_000_000)
        let force = forceKey && target - lastForcedKey >= Self.forceKeyEvery
        if force {
            forceKey = false
            lastForcedKey = target
        }
        let properties = force ? [kVTEncodeFrameOptionKey_ForceKeyFrame: kCFBooleanTrue] as CFDictionary : nil
        nonisolated(unsafe) let encoding = session
        let status = refusedEncodeStatus ?? VTCompressionSessionEncodeFrame(session, imageBuffer: pixelBuffer, presentationTimeStamp: pts, duration: .invalid, frameProperties: properties, infoFlagsOut: nil) {
            [self] status, _, sampleBuffer in
            guard status == noErr, let sampleBuffer else {
                skipped.wrappingAdd(1, ordering: .relaxed)
                if status == kVTInvalidSessionErr { queue.async { [self] in dropLost(encoding) } }
                return
            }
            deliver(sampleBuffer, target: target, from: encoding)
        }
        if status != noErr { skipped.wrappingAdd(1, ordering: .relaxed) }
        if status == kVTInvalidSessionErr { dropLost(session) }  // refused by the call itself: its callback may never run
    }

    /// Preview queue: the system ended `lost` (its encoder service went away) and it refuses every frame, also while
    /// H.264 viewers stay; it goes, and a new session is made within `remakeEvery` (B332). The frames in flight report it
    /// too. `ensureSession` resets `avcC`, so the new session's first frame sends its description to every viewer.
    private func dropLost(_ lost: VTCompressionSession) {
        guard let session, session === lost else { return }
        VTCompressionSessionInvalidate(session)
        self.session = nil
        remakePending = true
        drops += 1
        guard !lossLogged else { return }
        lossLogged = true
        lossesLogged += 1
        logger.warning("preview encoder lost; making a new one", metadata: ["size": "\(width)x\(height)"])
    }

    /// Tests: ends the session from outside, on the preview queue (the callbacks then report -12903; what the system does
    /// may differ: `refusedEncodeStatus` stands in for a refused call).
    func invalidateSessionAsTheSystemWould() { queue.sync { if let session { VTCompressionSessionInvalidate(session) } } }
    /// Tests: `remakes` and `lossesLogged`, read on the preview queue.
    var recovery: (remakes: Int, lossesLogged: Int) { queue.sync { (remakes, lossesLogged) } }
    /// Tests: `drops`, read on the preview queue.
    var dropCount: Int { queue.sync { drops } }
    /// Tests: sets `refusedEncodeStatus` on the preview queue.
    func refuseEncodes(_ status: OSStatus?) { queue.sync { refusedEncodeStatus = status } }

    /// Output callback (VideoToolbox's own thread): avcC on change, then the access unit as a binary frame.
    private func deliver(_ sampleBuffer: CMSampleBuffer, target: Double, from encoding: VTCompressionSession) {
        guard let format = CMSampleBufferGetFormatDescription(sampleBuffer), let dataBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) else { return }
        let record = Self.avcC(from: format)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        let micros = UInt64(max(0, target * 1_000_000))
        var payload: [UInt8] = [key ? 1 : 0] + withUnsafeBytes(of: micros.bigEndian, Array.init)  // flag, big-endian µs
        let length = CMBlockBufferGetDataLength(dataBuffer)
        payload.reserveCapacity(9 + length)
        payload.append(contentsOf: [UInt8](repeating: 0, count: length))
        _ = payload.withUnsafeMutableBufferPointer { CMBlockBufferCopyDataBytes(dataBuffer, atOffset: 0, dataLength: length, destination: $0.baseAddress! + 9) }
        nonisolated(unsafe) let encoding = encoding
        queue.async { [self, payload] in
            let subs = subscribers.withLock { $0.filter { !$0.jpeg } }
            let changed = !record.isEmpty && record != avcC
            if changed {
                avcC = record
                sendDescription(to: subs)
            }
            let (start, send) = Self.route(subs, key: key, description: !avcC.isEmpty)
            if !start.isEmpty {
                if !changed { sendDescription(to: start) }  // a changed one went to every subscriber just now
                subscribers.withLock { list in for i in list.indices where start.contains(where: list[i].same) { list[i].waiting = false } }
            }
            framesOut.wrappingAdd(1, ordering: .relaxed)
            if lossLogged, encoding === session {  // a frame the dropped session finished late does not count
                lossLogged = false
                logger.warning("preview encoder delivering again", metadata: ["size": "\(width)x\(height)"])
            }
            onFrame?(payload, avcC)
            for s in send { _ = s.connection.send(stream: s.stream, kind: .h264, payload: payload) }
        }
    }

    /// Who gets this access unit (B42): `send`; a waiting subscriber only a key frame with a description to go first,
    /// and then it starts (`start`: its description goes before the frame and it waits no more).
    static func route(_ subs: [Subscriber], key: Bool, description: Bool) -> (start: [Subscriber], send: [Subscriber]) {
        let start = key && description ? subs.filter(\.waiting) : []
        return (start, subs.filter { !$0.waiting || start.contains(where: $0.same) })
    }

    private func sendDescription(to subs: [Subscriber]) {
        let message: JSONValue = [
            // profile, constraints and level as encoded (the larger size classes are above level 3.0)
            "t": "stream", "codec": .string(String(format: "avc1.%02X%02X%02X", avcC[1], avcC[2], avcC[3])), "description": .string(Data(avcC).base64EncodedString()),
            "w": .number(Double(width)), "h": .number(Double(height)), "fps": .number(fps),
        ]
        for s in subs {
            var object = message.object ?? [:]
            object["id"] = .number(Double(s.stream))
            object["fallback"] = .bool(s.fallback)
            _ = s.connection.send(text: JSONValue.encodeCompact(.object(object)), droppable: false)
        }
    }

    /// The AVCDecoderConfigurationRecord VideoToolbox attaches to the format description (empty when there is none).
    static func avcC(from format: CMFormatDescription) -> [UInt8] {
        let atoms = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms) as? [String: Any]
        return (atoms?["avcC"] as? Data).map(Array.init) ?? []
    }
}
