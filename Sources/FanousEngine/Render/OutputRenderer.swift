// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import CoreGraphics
import Foundation
import FanousCore
import Logging
import Metal
import QuartzCore
import simd
import Synchronization

/// Uniforms of the mapped output pass; layout matches `MappedUniforms` in Shaders.swift.
struct MappedUniforms {
    var size: SIMD2<Float> = .zero
    var intensity: Float = 1
    var opacity: Float = 1
    var flags: UInt32 = 0
    var pattern: UInt32 = 0
    var index: UInt32 = 0
    /// Content only: the canvas sample's factor, before the blend map and lift (`OutputPass.contentScale`).
    var scale: Float = 1
    /// Per-output colour: gain r, g, b and the black offset (`OutputPlan.color`).
    var color: SIMD4<Float> = SIMD4(1, 1, 1, 0)
    /// The Keystone homography after the warp (`ParameterSnapshotSlot.keystones`); the identity in raw.
    var keystone = matrix_identity_float3x3
    /// A preset morph's progress (`PresetMorph.progress`): below 1 the vertex mixes in the other side's (vertex buffer 2
    /// and vertex texture 1, flag 16 its warp field); 1 draws this side alone.
    var morph: Float = 1
}

/// One slice ready to draw: tessellated mesh and an optional mask texture.
public final class SlicePlan: @unchecked Sendable {
    /// `SliceConfig.id`: a preset morph pairs slices by it (DESIGN.md §9.10 item 3).
    let id: Int
    let vertices: MTLBuffer
    let indices: MTLBuffer
    let indexCount: Int
    let mask: MTLTexture?
    let opacity: Float
    /// Canvas id the slice samples (DESIGN.md §9.1).
    let canvas: Int
    /// The decoded image masks the mask texture was made from, kept while the plan lives so a recompile of the slice finds
    /// them in the compile cache (§9.10 item 5).
    let images: [ImageRaster]
    init(id: Int, vertices: MTLBuffer, indices: MTLBuffer, indexCount: Int, mask: MTLTexture?, opacity: Float, canvas: Int, images: [ImageRaster]) {
        self.id = id
        self.canvas = canvas
        self.vertices = vertices
        self.indices = indices
        self.indexCount = indexCount
        self.mask = mask
        self.opacity = opacity
        self.images = images
    }
}

/// An image mask's file decoded as luminance on an output (DESIGN.md §9.10 item 5), row-major from the top-left; nil when
/// it does not decode.
final class ImageRaster: @unchecked Sendable {  // immutable
    let bytes: [UInt8]?
    init(_ bytes: [UInt8]?) { self.bytes = bytes }
}

/// What a mapping preset changes on an output (DESIGN.md §9.10 item 3): its warp field and slices, masks included.
struct PresetGeometry {
    let warpField: MTLTexture?
    let slices: [SlicePlan]
}

/// Everything the render thread needs for one output region (DESIGN.md §9.5): GPU resources compiled on
/// Control by `OutputCompiler`, immutable afterwards, swapped in as a whole.
public final class OutputPlan: @unchecked Sendable {
    public let id: Int
    /// 1-based output number (Output fixture, "output ID" pattern).
    public let index: Int
    /// Region on the drawable, in pixels.
    public let region: MTLRegion
    public let intensity: Float
    public let testPattern: TestPattern
    /// Colour gain r, g, b and the black offset (`OutputConfig.color`).
    let color: SIMD4<Float>
    let blendMap: MTLTexture?
    let warpField: MTLTexture?
    let slices: [SlicePlan]
    /// The whole output (unit quad) tessellated like a slice: test patterns are drawn through it, so they follow the warp.
    let patternMesh: SlicePlan
    /// The output's mapping presets by number, each through the compile cache; the blend map, colour and region are the
    /// output's own, shared by every preset.
    let presets: [Int: PresetGeometry]
    /// Every canvas the edited mapping or a preset samples: what Freeze holds, so a preset change while frozen keeps the frame.
    let canvases: [Int]
    /// The edit overlay (§9.10 item 4), whose entry for this output the coordinator swaps without a recompile; nil on a
    /// preview, which shows the editor's own handles.
    let overlay: EditOverlay?
    /// The coordinator's test pattern leases (`output.pattern`, B102), drawn over the output's own pattern; the output
    /// preview's too.
    let patterns: PatternLeases?
    /// Canvas copies (by canvas id) taken when the Output fixture's Control engaged Freeze; the content pass samples them
    /// instead of the live canvases. Only touched by the one thread that renders this plan's set.
    nonisolated(unsafe) var held: [Int: MTLTexture] = [:]
    /// The Master intensity `held` was drawn with (the canvas carries it); same thread as `held`.
    nonisolated(unsafe) var heldMaster: Float = 1
    /// The lease pattern and overlay lines this plan read last, drawn again while Control holds their lock (B309); same
    /// thread as `held`.
    nonisolated(unsafe) var leased: TestPattern = .off
    nonisolated(unsafe) var overlayLines: EditOverlay.Lines?
    /// `held` came from the `FreezePool` (B315) and goes back to it at release; false for a preview's copy of the live
    /// plan's holds. Same thread as `held`.
    nonisolated(unsafe) var pooled = false
    /// Freeze is engaged but a canvas it samples has no hold (no spare and no hold to share, B315): its slices draw black,
    /// never live, and the hold is tried again every frame. Same thread as `held`.
    nonisolated(unsafe) var missed = false
    /// Freeze is engaged but a canvas's copy, made by another thread this frame, is not on the queue yet (B315): it draws
    /// live this frame and is held from the next. Same thread as `held`.
    nonisolated(unsafe) var pending = false

    init(
        id: Int, index: Int, region: MTLRegion, intensity: Float, testPattern: TestPattern, color: SIMD4<Float>, blendMap: MTLTexture?, warpField: MTLTexture?,
        slices: [SlicePlan], patternMesh: SlicePlan, presets: [Int: PresetGeometry], overlay: EditOverlay?, patterns: PatternLeases?
    ) {
        self.patternMesh = patternMesh
        self.presets = presets
        self.overlay = overlay
        self.patterns = patterns
        var canvases: [Int] = []
        for slice in slices + presets.values.flatMap(\.slices) where !canvases.contains(slice.canvas) { canvases.append(slice.canvas) }
        self.canvases = canvases
        held.reserveCapacity(canvases.count)  // engaging Freeze inserts without allocating while the storage is this plan's alone (B315)
        self.color = color
        self.id = id
        self.index = index
        self.region = region
        self.intensity = intensity
        self.testPattern = testPattern
        self.blendMap = blendMap
        self.warpField = warpField
        self.slices = slices
    }

    /// What to draw for `preset` (the snapshot's `presets`): that preset's geometry, else (0, or a number this output
    /// does not have) the edited mapping. No allocation: a dictionary lookup and a struct of references.
    func geometry(_ preset: UInt8) -> PresetGeometry { presets[Int(preset)] ?? PresetGeometry(warpField: warpField, slices: slices) }
}

/// The plans of one display, swapped into the compositor as one reference.
public final class OutputSet: @unchecked Sendable {
    public let plans: [OutputPlan]
    /// The set this one replaces, whose Freeze holds its plans take over (`OutputPass.adopt`, B111); the thread that
    /// renders this set takes and clears it. Pass `holdSource` of the replaced set, so the chain stays one set long.
    let previous: Mutex<OutputSet?>
    /// `previous` was taken (`OutputPass.adopt`): the thread that renders this set locks it once, not every frame (B309).
    nonisolated(unsafe) var adopted = false
    public init(plans: [OutputPlan], previous: OutputSet? = nil) {
        self.plans = plans
        self.previous = Mutex(previous)
    }

    /// Where a set replacing this one takes its holds from: the set this one replaces while this one has not rendered
    /// (it holds nothing yet, and drops out instead of keeping every later edit's set alive), else this one.
    public var holdSource: OutputSet { previous.withLock { $0 } ?? self }
}

/// Freeze's canvas copies, made off the render threads (B315): one spare per canvas, made with the canvases and again by
/// the media loader after a freeze took it, so engaging Freeze makes no texture on a render thread and cannot fail open.
/// A freeze takes the spare and blits the canvas into it; freezes on the same command buffer share that copy; a freeze
/// that finds no spare shares the canvas's newest hold while it is fresh (its copy still in flight, or made within
/// `shareWindow`), waits a frame (live) while that copy's command buffer is not yet committed, and else has nothing (its
/// slices draw black). A released newest copy becomes the spare when the slot has none, else it is parked in `retired`
/// for the loader to drop, so its last release is not on a render thread. With the loader running, the spare is back
/// within milliseconds of a take: each engage costs one canvas-sized texture made on the loader thread. Memory: one
/// canvas-sized texture per canvas besides the holds in use (rgba16Float: 16.6 MB at 1920 × 1080, 66.4 MB at 3840 × 2160).
public final class FreezePool: @unchecked Sendable {
    struct Slot: @unchecked Sendable {  // textures and command buffers move only under the lock
        let id: Int
        let width: Int
        let height: Int
        var spare: MTLTexture?
        /// The newest hold, the Master its canvas was drawn with, the command buffer that copies it and when (host time).
        var newest: MTLTexture?
        var newestMaster: Float = 1
        /// Dropped by the loader once it has run (`refill`, B315 review): a completed buffer is not kept by a render thread's
        /// slot for as long as Freeze is held (it may retain that tick's drawable). `newestOK`: it completed without error.
        var newestBuffer: MTLCommandBuffer?
        var newestOK = false
        var newestTime = 0.0
        /// Plans holding `newest` (counted holds only, `OutputPlan.pooled`).
        var holders = 0
        /// Released copies the loader drops on its next pass (room for four without allocating on a render thread).
        var retired: [MTLTexture]

        init(id: Int, width: Int, height: Int, spare: MTLTexture?) {
            (self.id, self.width, self.height, self.spare) = (id, width, height, spare)
            retired = []
            retired.reserveCapacity(4)
        }
    }
    /// What a freeze engaging now gets for one canvas.
    enum Taken {
        case hold(Hold)
        /// Another thread's copy is not on the queue yet: draw live this frame and ask again next frame.
        case pending
        /// Nothing to hold: the canvas draws black.
        case none
    }
    struct Hold: @unchecked Sendable {
        let texture: MTLTexture
        let master: Float
        /// The caller blits the canvas into `texture` on its command buffer.
        let copy: Bool
    }
    /// A newest copy whose buffer completed is shared this long after it was taken (about the loader's interval, which
    /// brings a spare).
    nonisolated(unsafe) var shareWindow = 0.5  // tests widen it, so a loaded Mac does not decide them

    // ponytail: a blocking lock that render threads take when Freeze engages or ends, every frame while a frozen plan has
    // nothing to hold (`missed`, retried) and in the output preview's tap; its critical sections move references and read
    // a command buffer's status (the loader allocates outside it)
    let slots = Mutex<[Slot]>([])  // internal: tests empty it (B315)
    private let queue: MTLCommandQueue
    /// Signalled when a spare is taken, so the loader makes the next one at once (the media loader's `wake`).
    nonisolated(unsafe) public var wake: DispatchSemaphore?
    /// Says on the loader thread, at most every 10 s, that frozen outputs drew black for lack of a copy.
    nonisolated(unsafe) public var logger: Logger?
    /// Frames a frozen plan drew black because there was nothing to hold (`/metrics` `freezeMisses`).
    public let misses = Atomic<Int>(0)
    private var missesLogged = 0  // the loader's (`refill`)
    private var missLoggedAt = -Double.infinity

    init(queue: MTLCommandQueue) { self.queue = queue }

    /// The canvases now (init, reconfigure; no render thread runs): a canvas whose size did not change keeps its slot,
    /// a new one gets a spare here. A spare Metal refuses is retried by `refill`.
    func configure(_ canvases: [(id: Int, width: Int, height: Int)]) {
        let old = slots.withLock { $0 }
        let made = canvases.map { c in
            old.first { $0.id == c.id && $0.width == c.width && $0.height == c.height }
                ?? Slot(id: c.id, width: c.width, height: c.height, spare: Self.makeCopy(queue, c.width, c.height))
        }
        _ = slots.withLock { s in defer { s = made }; return s }  // the old slots are released after the unlock
    }

    /// Media loader, every pass: drops the retired copies and the newest copy's finished command buffer, makes a spare for
    /// every canvas without one (outside the lock), and logs frozen outputs that drew black.
    public func refill(now: Double = CACurrentMediaTime()) {
        let missed = misses.load(ordering: .relaxed)
        if missed != missesLogged, now - missLoggedAt >= 10 {
            logger?.warning("Freeze had no copy to hold: frozen outputs drew black", metadata: ["frames": "\(missed - missesLogged)"])
            (missesLogged, missLoggedAt) = (missed, now)
        }
        func finished(_ buffer: MTLCommandBuffer?) -> Bool { buffer.map { $0.status == .completed || $0.status == .error } ?? false }
        guard slots.withLock({ $0.contains { $0.spare == nil || !$0.retired.isEmpty || finished($0.newestBuffer) } }) else { return }
        var dropped: [MTLTexture] = []
        var buffers: [MTLCommandBuffer] = []
        let wanted = slots.withLock { s -> [(Int, Int, Int)] in
            for i in s.indices {
                if !s[i].retired.isEmpty {
                    dropped += s[i].retired
                    s[i].retired.removeAll(keepingCapacity: true)
                }
                if let buffer = s[i].newestBuffer, finished(buffer) {
                    s[i].newestOK = buffer.status == .completed
                    s[i].newestBuffer = nil
                    buffers.append(buffer)
                }
            }
            return s.filter { $0.spare == nil }.map { ($0.id, $0.width, $0.height) }
        }
        (dropped, buffers) = ([], [])  // released here, on the loader thread
        for (id, width, height) in wanted {
            guard let copy = Self.makeCopy(queue, width, height) else { continue }
            slots.withLock { s in
                if let i = s.firstIndex(where: { $0.id == id && $0.width == width && $0.height == height }), s[i].spare == nil { s[i].spare = copy }
            }
        }
    }

    /// A render thread engaging Freeze on `buffer` for canvas `id` (of `width` × `height`, drawn at `master`). Allocates
    /// nothing.
    func hold(_ id: Int, width: Int, height: Int, master: Float, buffer: MTLCommandBuffer, now: Double = CACurrentMediaTime()) -> Taken {
        nonisolated(unsafe) let buffer = buffer
        let taken: Taken = slots.withLock { s in
            guard let i = s.firstIndex(where: { $0.id == id && $0.width == width && $0.height == height }) else { return .none }
            if let newest = s[i].newest, s[i].newestBuffer === buffer {  // the same tick: one copy
                s[i].holders += 1
                return .hold(Hold(texture: newest, master: s[i].newestMaster, copy: false))
            }
            if let spare = s[i].spare {
                s[i].spare = nil
                // a superseded newest still counted (a set dropped with pooled holds) may lose its last reference here:
                // parked, the loader drops it instead of this render thread
                if let old = s[i].newest, s[i].holders > 0 { s[i].retired.append(old) }
                (s[i].newest, s[i].newestMaster, s[i].newestBuffer, s[i].newestOK, s[i].newestTime, s[i].holders) = (spare, master, buffer, false, now, 1)
                return .hold(Hold(texture: spare, master: master, copy: true))
            }
            guard let newest = s[i].newest else { return .none }
            let fresh = now - s[i].newestTime < shareWindow
            switch s[i].newestBuffer?.status {
            case .notEnqueued?:
                return .pending  // another thread's tick has not committed its copy yet: ours could run before it
            case .enqueued?, .committed?, .scheduled?:
                break  // on the queue before ours: share
            case .completed? where fresh, nil where fresh && s[i].newestOK:  // nil: completed, and the loader let go of the buffer
                break
            default:
                return .none  // an old copy (a stranded newest, or Metal refusing spares) or a failed one: black, not stale
            }
            s[i].holders += 1
            return .hold(Hold(texture: newest, master: s[i].newestMaster, copy: false))
        }
        if case .hold(let h) = taken, h.copy { wake?.signal() }
        return taken
    }

    /// A plan that took `texture` through `hold` lets go of it: the last holder of the newest copy makes it the spare (when
    /// the slot has none) or parks it for the loader. An older copy is only dropped by its holders.
    func release(_ id: Int, _ texture: MTLTexture) {
        nonisolated(unsafe) let texture = texture
        slots.withLock { s in
            guard let i = s.firstIndex(where: { $0.id == id }), s[i].newest === texture else { return }
            s[i].holders -= 1
            guard s[i].holders <= 0 else { return }
            if s[i].spare == nil, texture.width == s[i].width, texture.height == s[i].height { s[i].spare = texture } else { s[i].retired.append(texture) }
            (s[i].newest, s[i].newestBuffer, s[i].holders) = (nil, nil, 0)
        }
    }

    /// A spare, touched once on the GPU here (a blit on `queue`), so Metal's work for a texture's first use is done on this
    /// thread rather than the render thread's at engage.
    static func makeCopy(_ queue: MTLCommandQueue, _ width: Int, _ height: Int) -> MTLTexture? {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalContext.canvasFormat, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .private
        guard let copy = queue.device.makeTexture(descriptor: descriptor) else { return nil }
        copy.label = "freeze copy"
        if let buffer = queue.makeCommandBuffer(), let blit = buffer.makeBlitCommandEncoder() {
            blit.optimizeContentsForGPUAccess(texture: copy)
            blit.endEncoding()
            buffer.commit()
        }
        return copy
    }
}

/// Compiles `OutputConfig` into textures and meshes (edit-time cost only, DESIGN.md §9.2–9.4). Keep one per caller:
/// its cache (§9.10 item 0) makes a recompile rebuild only the textures and slice meshes whose settings or size changed.
public final class OutputCompiler: @unchecked Sendable {
    public static let sliceSubdivisions = 64
    public static let fieldDivisor = 4
    private let device: MTLDevice
    /// An image mask's file in the media library, nil when it has none (§9.10 item 5).
    private let media: @Sendable (MaskImage) -> URL?
    /// Decodes an image mask's file; the engine's guards it with a marker (B348: a mask is decoded at every start).
    private let read: @Sendable (URL) -> CGImage?

    /// What a texture or slice plan is made of; a changed region, display mode or drawable size gives new keys.
    enum Key: Hashable {
        case blend(BlendSettings, width: Int, height: Int)
        case warp(WarpSettings, cols: Int, rows: Int)
        /// A slice's masks as one raster, keyed by the masks alone (a moved slice keeps it) and the files of its image masks
        /// as the library has them (`stamp`), so a changed file is a new key.
        case masks([MaskShape], files: [String], width: Int, height: Int)
        /// A slice's mesh buffers with its mask texture, which is also cached on its own: a moved slice keeps its raster.
        case slice(SliceConfig, files: [String], width: Int, height: Int)
        /// An image mask's file (its stamp) decoded as luminance on a w × h output (`ImageRaster`).
        case image(String, width: Int, height: Int)
    }
    private struct Entry: @unchecked Sendable { weak var object: AnyObject? }  // textures and slice plans are immutable once compiled
    /// Held weakly: a texture or slice plan lives exactly as long as a plan holds it (every display's set, the set a frozen
    /// output still takes its hold from, B111, a preview's), so nothing in use is freed and one no plan uses goes when the
    /// set that held it is swapped out; its dead entry is dropped at the next compile. Edit-time only, never touched by the
    /// render thread; the lock is for the previews, which compile from the main actor, the network and a utility queue.
    private let cache = Mutex<[Key: Entry]>([:])
    /// Says once per output and preset number that a preset was skipped (it does not validate or compile).
    private let logger: Logger?
    private let reported = Mutex<Set<[Int]>>([])

    public init(
        device: MTLDevice, logger: Logger? = nil, media: @escaping @Sendable (MaskImage) -> URL? = { _ in nil },
        read: (@Sendable (URL) -> CGImage?)? = nil
    ) {
        self.device = device
        self.logger = logger
        self.media = media
        self.read = read ?? { StillSource.image($0) }
    }

    /// Cache entries, a dead one until the next compile drops it (tests).
    var entries: Int { cache.withLock { $0.count } }

    /// The texture or slice plan for `key`: the one a live plan already holds, else `make`'s.
    private func cached<T: AnyObject>(_ key: Key, _ make: () throws -> T) rethrows -> T {
        if let hit = cache.withLock({ $0[key]?.object as? T }) { return hit }
        // ponytail: no lock over `make` (it would queue every preview compile behind the slowest): two threads missing one
        // key both build it, both correct, the later stays cached; track builds in flight per key if that waste shows
        let made = try make()
        cache.withLock { $0[key] = Entry(object: made) }
        return made
    }

    /// `drawable` is the size of the display's drawable in pixels; a nil region covers it entirely. `overlay`: the
    /// coordinator's edit overlay, which the plan draws (§9.10 item 4); a preview passes none. `patterns`: the coordinator's
    /// test pattern leases (B102).
    public func compile(
        _ config: OutputConfig, index: Int, drawable: (width: Int, height: Int), overlay: EditOverlay? = nil, patterns: PatternLeases? = nil
    ) throws -> OutputPlan {
        cache.withLock { entries in entries = entries.filter { $0.value.object != nil } }
        let r = config.region ?? PixelRect(x: 0, y: 0, w: drawable.width, h: drawable.height)
        let x = min(max(0, r.x), max(0, drawable.width - 1)), y = min(max(0, r.y), max(0, drawable.height - 1))
        let w = max(1, min(r.w, drawable.width - x)), h = max(1, min(r.h, drawable.height - y))
        let region = MTLRegion(origin: MTLOrigin(x: x, y: y, z: 0), size: MTLSize(width: w, height: h, depth: 1))

        var blendMap: MTLTexture? = nil
        if !config.blend.isIdentity {
            blendMap = try cached(.blend(config.blend, width: w, height: h)) {
                let map = BlendMath.map(config.blend, width: w, height: h).map { Float16($0) }
                return try texture(.rgba16Float, width: w, height: h, bytesPerPixel: 8, label: "blend \(config.id)") { map.withUnsafeBytes { $0.baseAddress! } }
            }
        }
        // the whole output as a slice without a mask: canvas 1, opacity 1
        let patternMesh = try slicePlan(SliceConfig(id: 0), output: config.id, width: w, height: h)
        let edited = try geometry(config.warp, config.slices, output: config.id, width: w, height: h)
        // presets as a hand-edited or foreign file may have them (`ProjectDocument.load` cleans numbers and repeats): numbers
        // 1…255, the first of each number, and only one that validates as an edited mapping would and compiles. One that
        // does not is skipped and said once; it never fails the output
        var presets: [Int: PresetGeometry] = [:], seen = Set<Int>()
        for preset in config.presets where MappingPreset.numbers.contains(preset.number) && seen.insert(preset.number).inserted {
            do {
                let valid = try ProjectDocument.validated(preset)
                presets[preset.number] = try geometry(valid.warp, valid.slices, output: config.id, width: w, height: h)
            } catch {
                if reported.withLock({ $0.insert([config.id, preset.number]).inserted }) {
                    logger?.warning("mapping preset skipped", metadata: ["output": "\(config.id)", "preset": "\(preset.number)", "error": "\(error)"])
                }
            }
        }
        let gain = config.color.gain.count == 3 ? config.color.gain.map(Float.init) : [1, 1, 1]
        return OutputPlan(
            id: config.id, index: index, region: region, intensity: Float(config.intensity), testPattern: TestPattern(rawValue: config.testPattern) ?? .off,
            color: SIMD4(gain[0], gain[1], gain[2], Float(config.color.black)), blendMap: blendMap, warpField: edited.warpField, slices: edited.slices,
            patternMesh: patternMesh, presets: presets, overlay: overlay, patterns: patterns)
    }

    /// A mapping's warp field and slices on a w × h output: the edited one or a preset's, textures through the cache.
    private func geometry(_ warp: WarpSettings, _ configs: [SliceConfig], output id: Int, width w: Int, height h: Int) throws -> PresetGeometry {
        var warpField: MTLTexture? = nil
        if !warp.isIdentity {
            let cols = max(2, w / Self.fieldDivisor), rows = max(2, h / Self.fieldDivisor)
            warpField = try cached(.warp(warp, cols: cols, rows: rows)) {
                let field = WarpMath.field(warp, cols: cols, rows: rows)
                return try texture(.rg32Float, width: cols, height: rows, bytesPerPixel: 8, label: "warp \(id)") { field.withUnsafeBytes { $0.baseAddress! } }
            }
        }
        return PresetGeometry(warpField: warpField, slices: try configs.map { try slicePlan($0, output: id, width: w, height: h) })
    }

    /// A slice's tessellated mesh and mask texture on a w × h output, through the cache: a rebind (every drag step) builds
    /// only the slices that changed, the edited mapping's and every preset's.
    private func slicePlan(_ slice: SliceConfig, output id: Int, width w: Int, height h: Int) throws -> SlicePlan {
        // the image masks' files as they are now: a changed file gives new keys, so the library's change makes its raster again
        let urls = slice.masks.compactMap { $0.image.map { (image: $0, url: media($0)) } }
        let files = urls.map { $0.url.map(Self.stamp) ?? "" }
        return try cached(.slice(slice, files: files, width: w, height: h)) {
            let (vertices, indices) = SliceMesh.build(slice, subdivisions: Self.sliceSubdivisions)
            guard !vertices.isEmpty,
                let vertexBuffer = device.makeBuffer(bytes: vertices, length: vertices.count * MemoryLayout<SliceMesh.Vertex>.stride, options: .storageModeShared),
                let indexBuffer = device.makeBuffer(bytes: indices, length: indices.count * 4, options: .storageModeShared)
            else { throw RenderError.pipeline("slice mesh \(slice.id)") }
            vertexBuffer.label = "slice \(id).\(slice.id)"
            // each image decoded once per file and size, and held by every slice plan made from it: an edit of the slice's
            // other masks finds it in the cache instead of reading the file again
            var images: [MaskImage: ImageRaster] = [:]
            for (image, file) in zip(urls, files) where images[image.image] == nil {
                guard let url = image.url else { continue }
                images[image.image] = cached(.image(file, width: w, height: h)) { ImageRaster(read(url).map { Self.draw($0, width: w, height: h) }) }
            }
            var mask: MTLTexture? = nil
            // keyed by the masks alone: moving the slice keeps its raster
            if slice.masks.contains(where: { $0.problem == nil }) {
                mask = try cached(.masks(slice.masks, files: files, width: w, height: h)) {
                    let raster = Self.maskRaster(slice.masks, width: w, height: h) { images[$0]?.bytes }
                    return try texture(.r8Unorm, width: raster.width, height: raster.height, bytesPerPixel: 1, label: "mask \(id).\(slice.id)") {
                        raster.bytes.withUnsafeBytes { $0.baseAddress! }
                    }
                }
            }
            return SlicePlan(
                id: slice.id, vertices: vertexBuffer, indices: indexBuffer, indexCount: indices.count, mask: mask, opacity: Float(slice.opacity), canvas: slice.canvas,
                images: Array(images.values))
        }
    }

    /// What a library file is now, as `LibraryIndex` keys its cache: path, modification time and size.
    static func stamp(_ url: URL) -> String {
        // not `resourceValues`: a URL caches those
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return "\(url.path)|\((attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(attributes?[.size] as? Int ?? 0)"
    }

    /// A slice's masks as one 8-bit raster (DESIGN.md §9.10 item 5), row-major from the top-left: the union of the add
    /// masks (everything without one) minus the union of the subtract masks, max(adds) × (1 − max(subtracts)), on the
    /// finest grid one of them needs (`MaskMath.step`: an image or an edge under 2 px every pixel of the w × h output, a
    /// feather a coarser one); a mask on a coarser grid than that is resampled into it. `image` gives an image mask's
    /// luminance on the w × h output; without it (a missing or unreadable file) it covers nothing. A mask with a `problem`
    /// is left out.
    static func maskRaster(_ masks: [MaskShape], width: Int, height: Int, image: (MaskImage) -> [UInt8]?) -> (width: Int, height: Int, bytes: [UInt8]) {
        let valid = masks.filter { $0.problem == nil }
        func grid(_ step: Int) -> (width: Int, height: Int) { ((width + step - 1) / step, (height + step - 1) / step) }
        func step(_ mask: MaskShape) -> Int { mask.path == nil ? 1 : MaskMath.step(feather: mask.feather) }
        let (cols, rows) = grid(valid.map(step).min() ?? 1)
        var add: [UInt8]? = nil, subtract: [UInt8]? = nil
        for mask in valid {
            var raster: [UInt8]
            if let path = mask.path {
                // under 2 px the edge is anti-aliased, as before M2.7 (anti-aliasing is about a 1 px ramp)
                let outline = MaskMath.outline(path, width: width, height: height)
                if mask.feather >= 2 {
                    let own = grid(step(mask))
                    raster = MaskMath.feathered(
                        outline, feather: mask.feather, width: own.width, height: own.height, cell: (Double(width) / Double(own.width), Double(height) / Double(own.height)))
                    if own != (cols, rows) { raster = MaskMath.resample(raster, width: own.width, height: own.height, to: cols, rows) }
                } else {
                    raster = fill(outline, width: width, height: height)  // the finest grid is every pixel then
                }
            } else {
                raster = mask.image.flatMap(image) ?? [UInt8](repeating: 0, count: cols * rows)
            }
            // in place: a copy per mask costs more than the raster at 4K
            func merge(into target: inout [UInt8]?) {
                guard target != nil else { return target = raster }
                target!.withUnsafeMutableBufferPointer { t in raster.withUnsafeBufferPointer { r in for i in t.indices { t[i] = max(t[i], r[i]) } } }
            }
            if mask.mode == .add { merge(into: &add) } else { merge(into: &subtract) }
        }
        var visible = add ?? [UInt8](repeating: 255, count: cols * rows)
        if let subtract {
            // v × (255 − s) / 255, rounded: (x + x / 256) / 256 with x = v × (255 − s) + 128 is exact for bytes
            visible.withUnsafeMutableBufferPointer { v in
                subtract.withUnsafeBufferPointer { s in
                    for i in v.indices {
                        let x = UInt32(v[i]) * UInt32(255 - s[i]) + 128
                        v[i] = UInt8((x + x >> 8) >> 8)
                    }
                }
            }
        }
        return (cols, rows, visible)
    }

    /// CoreGraphics' anti-aliased nonzero fill of a closed outline in pixels, 8-bit coverage, row-major from the top-left.
    static func fill(_ outline: [(x: Double, y: Double)], width: Int, height: Int) -> [UInt8] {
        grey(width, height) { context in
            context.setFillColor(gray: 1, alpha: 1)
            // CoreGraphics' origin is bottom-left; flip so row 0 is the top
            context.translateBy(x: 0, y: CGFloat(height))
            context.scaleBy(x: 1, y: -1)
            context.beginPath()
            context.addLines(between: outline.map { CGPoint(x: $0.x, y: $0.y) })
            context.closePath()
            context.fillPath(using: .winding)
        }
    }

    /// An image mask's picture stretched over a w × h output as 8-bit luminance, row-major from the top-left.
    static func draw(_ image: CGImage, width: Int, height: Int) -> [UInt8] {
        grey(width, height) { context in
            context.interpolationQuality = .high
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// What `body` draws into an 8-bit grey context of w × h, black at first: its bytes, row-major from the top-left.
    private static func grey(_ width: Int, _ height: Int, _ body: (CGContext) -> Void) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { raw in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return }
            body(context)
        }
        return bytes
    }

    private func texture(_ format: MTLPixelFormat, width: Int, height: Int, bytesPerPixel: Int, label: String, bytes: () -> UnsafeRawPointer) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw RenderError.pipeline(label) }
        texture.label = label
        texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: bytes(), bytesPerRow: width * bytesPerPixel)
        return texture
    }
}

/// Draws output plans into a drawable-sized target (the output pass of DESIGN.md §9.5).
enum OutputPass {
    /// 256-byte uniform slots at the end of the mapped uniform buffer kept for edit overlays (§9.10 item 4), one per output
    /// that draws one; a ninth overlay on one display is not drawn.
    static let overlaySlots = 8

    /// `outputs` are the Output fixture values by index (1-based → index − 1); `master` the Master intensity.
    static func fixture(for plan: OutputPlan, in outputs: [OutputParameters]) -> OutputParameters {
        let i = plan.index - 1
        return outputs.indices.contains(i) ? outputs[i] : OutputParameters()
    }

    /// Output Control = Freeze: keeps a copy of the canvases its slices and presets use from the moment Freeze engaged, released
    /// when it ends. `canvas` looks a canvas up by id (nil: it does not render); `master` is the Master intensity those
    /// canvases were drawn with. At Master 0 they are black and carry no picture: the plan stays live (black at 0) and
    /// holds the first canvas drawn above 0. The copies come from `pool` (B315): no texture is made here, and a canvas
    /// that gets none (no spare, no hold to share, no pool) is drawn black, never live (`missed`). Call before the output
    /// render encoder is created.
    static func holdFrozen(_ set: OutputSet, canvas: (Int) -> MTLTexture?, outputs: [OutputParameters], master: Float, buffer: MTLCommandBuffer, pool: FreezePool?) {
        adopt(set, canvas: canvas, outputs: outputs)
        var blit: MTLBlitCommandEncoder?
        defer { blit?.endEncoding() }
        for plan in set.plans {
            guard fixture(for: plan, in: outputs).control == .freeze else {
                if !plan.held.isEmpty || plan.missed || plan.pending { release(plan, to: pool) }
                continue
            }
            guard plan.held.isEmpty || plan.missed || plan.pending, master > 0 else { continue }
            (plan.missed, plan.pending) = (false, false)
            for id in plan.canvases where plan.held[id] == nil {
                guard let source = canvas(id) else { continue }  // not rendering: its slices are black anyway
                guard let pool else {
                    plan.missed = true
                    continue
                }
                switch pool.hold(id, width: source.width, height: source.height, master: master, buffer: buffer) {
                case .pending:
                    plan.pending = true  // live this frame, held from the next: as a secondary display engages anyway
                case .none:
                    plan.missed = true
                case .hold(let taken):
                    if taken.copy {
                        if blit == nil { blit = buffer.makeBlitCommandEncoder() }
                        guard let encoder = blit else {
                            pool.release(id, taken.texture)
                            plan.missed = true
                            continue
                        }
                        encoder.copy(from: source, to: taken.texture)
                    }
                    plan.held[id] = taken.texture
                    plan.pooled = true
                    plan.heldMaster = taken.master  // ponytail: one Master per plan; a plan over two canvases held at different moments keeps the last one's
                }
            }
            if plan.missed { pool?.misses.wrappingAdd(1, ordering: .relaxed) }
        }
    }

    /// Freeze ends: the plan's pooled holds go back to the pool (the last holder of a canvas's newest copy makes it the
    /// spare or parks it for the loader). `removeAll(keepingCapacity:)` keeps the storage for the next engage. While the
    /// storage is shared (after an `adopt`, or with an open output preview of this output while it is frozen and held,
    /// which copies `held`) it copies it once: an allocation at Freeze end on the render thread, accepted.
    static func release(_ plan: OutputPlan, to pool: FreezePool?) {
        if plan.pooled, let pool { for (id, texture) in plan.held { pool.release(id, texture) } }
        plan.held.removeAll(keepingCapacity: true)
        (plan.pooled, plan.missed, plan.pending) = (false, false, false)
    }

    /// An edit recompiles the plans while Freeze is engaged (B111): once, on the thread that renders `set`, each frozen
    /// plan takes the hold of the plan with its id in the set it replaced, if those copies cover the canvases its slices
    /// and presets sample at their sizes (a canvas resize blanks the outputs anyway, B59; otherwise it holds afresh); then the
    /// replaced set is released. Not on MainActor: `held` is written by the render thread while the edit runs.
    static func adopt(_ set: OutputSet, canvas: (Int) -> MTLTexture?, outputs: [OutputParameters]) {
        guard !set.adopted else { return }
        set.adopted = true
        guard let previous = set.previous.withLock({ p -> OutputSet? in
            defer { p = nil }
            return p
        }) else { return }
        adopt(previous, canvas: canvas, outputs: outputs)  // a replaced set that never rendered takes its own first
        // the lease pattern and overlay lines read last, so a busy lock on the new plan's first frame does not blink either off
        // during a drag (B309); the next free read replaces them
        for plan in set.plans { if let old = previous.plans.first(where: { $0.id == plan.id }) { (plan.leased, plan.overlayLines) = (old.leased, old.overlayLines) } }
        for plan in set.plans where plan.held.isEmpty && fixture(for: plan, in: outputs).control == .freeze {
            guard let old = previous.plans.first(where: { $0.id == plan.id }),
                plan.canvases.allSatisfy({ id in
                    guard let live = canvas(id) else { return true }  // not rendering: `holdFrozen` holds nothing of it either
                    return old.held[id].map { $0.width == live.width && $0.height == live.height } ?? false
                })
            else { continue }
            (plan.held, plan.heldMaster, plan.pooled, plan.missed, plan.pending) = (old.held, old.heldMaster, old.pooled, false, false)  // the pool's counts move with the holds
        }
    }

    /// A content slice's canvas sample factor (B100). A live canvas already carries the Master (each layer is drawn with
    /// it): 1. A held one (`heldMaster`: the Master it was drawn with) follows the Master since, on the sample, so the
    /// black lift after it stays at the output's level; one held at 0 is black.
    static func contentScale(master: Float, heldMaster: Float?) -> Float {
        guard let heldMaster else { return 1 }
        return heldMaster > 0 ? master / heldMaster : 0
    }

    /// `canvas` looks a canvas up by id; canvas 1 always renders. A slice whose canvas does not render stays black.
    /// `keystones`, `presets` (the mapping preset each output shows, 0 = as edited) and `morphs` (the morph into it, at
    /// `now`, host time) by output index like `outputs`; the previews pass none: they show the mapping as edited (§9.10 item 3).
    static func draw(
        _ set: OutputSet, canvas lookup: (Int) -> MTLTexture?, encoder: MTLRenderCommandEncoder, context: MetalContext, uniforms: MTLBuffer,
        master: Float, masterPattern: TestPattern, outputs: [OutputParameters], keystones: [simd_float3x3], presets: [UInt8], morphs: [PresetMorph],
        now: Double
    ) {
        // bound to texture slots the shader does not sample in this draw (patterns, no blend map, no warp, no mask)
        guard let canvas = lookup(1) else { return }
        // slices and test patterns from the start of `uniforms`, edit overlays from the slots kept for them at its end, so
        // an overlay never costs another output a slice
        let drawsEnd = uniforms.length - 256 * overlaySlots
        var offset = 0, overlayOffset = drawsEnd
        for plan in set.plans {
            let fixture = fixture(for: plan, in: outputs)
            let i = plan.index - 1
            // raw bypasses the keystone with the warp
            let keystone = !fixture.raw && keystones.indices.contains(i) ? keystones[i] : matrix_identity_float3x3
            // the preset's warp and slices; the blend map, colour and the keystone on top are the output's. While a morph
            // runs, the preset it comes from too: one pass mixes both sides' vertices by its progress (§9.10 item 3)
            let shown = presets.indices.contains(i) ? presets[i] : 0
            let geometry = plan.geometry(shown)
            let morph = morphs.indices.contains(i) ? morphs[i].progress(at: now) : 1
            let from = morph < 1 ? morphs[i].from : shown
            let old = plan.geometry(from)
            let warps: UInt32 = (geometry.warpField != nil ? 1 : 0) | (old.warpField != nil ? 16 : 0)
            // the edit overlay's lines belong to the edited mapping: not while a preset shows or a morph from or into one runs,
            // nor in raw (§9.10 item 4)
            let edited = !fixture.raw && plan.presets[Int(shown)] == nil && plan.presets[Int(from)] == nil
            if edited, let read = plan.overlay?.linesIfAvailable(plan.id, at: now) { plan.overlayLines = read }  // busy (B309): the lines read last
            let overlay = edited ? plan.overlayLines : nil
            let region = plan.region
            encoder.setViewport(MTLViewport(originX: Double(region.origin.x), originY: Double(region.origin.y), width: Double(region.size.width), height: Double(region.size.height), znear: 0, zfar: 1))
            encoder.setScissorRect(MTLScissorRect(x: region.origin.x, y: region.origin.y, width: region.size.width, height: region.size.height))
            // the Master's pattern, else the console's (Output ch 4), else the wall wizard's or seam check's lease (B102), else
            // the output's own
            if let read = plan.patterns?.patternIfAvailable(plan.id, at: now) { plan.leased = read }  // busy (B309): the pattern read last
            let leased = plan.leased
            let pattern = masterPattern != .off ? masterPattern : fixture.testPattern != .off ? fixture.testPattern : leased != .off ? leased : plan.testPattern
            let level = fixture.control == .blackout ? 0 : plan.intensity * fixture.intensity
            // the Master once (B100): a pattern takes it here; the canvas already carries it (each layer is drawn with it, as
            // the canvas preview, Syphon and CITP show), so content keeps the output's level and the black lift stays while
            // the Master moves. Master 0 or Blackout is black at once, lift included: a secondary display draws the last
            // completed canvas, a tick behind
            let intensity = level * master
            let content = master <= 0 ? 0 : level
            if pattern != .off {
                // through the warp (and blend map) like the content, so a grid can be aligned on the surface; Freeze holds
                // the canvases, not the pattern: the pattern stays live and the held frame returns when it is switched off
                guard offset + 256 <= drawsEnd else { return }
                let mesh = plan.patternMesh
                var u = MappedUniforms()
                u.size = SIMD2(Float(region.size.width), Float(region.size.height))
                u.intensity = intensity
                u.flags = warps | (fixture.raw ? 4 : 0) | (plan.blendMap == nil ? 8 : 0)
                u.pattern = UInt32(pattern.rawValue)
                u.index = UInt32(plan.index)
                u.color = plan.color
                u.keystone = keystone
                u.morph = morph  // the same mesh on both sides: the pattern follows the morphing warp
                (uniforms.contents() + offset).assumingMemoryBound(to: MappedUniforms.self).pointee = u
                encoder.setRenderPipelineState(context.mappedPipeline)
                encoder.setVertexSamplerState(context.linearSampler, index: 0)
                encoder.setFragmentSamplerState(context.linearSampler, index: 0)
                encoder.setFragmentTexture(canvas, index: 0)
                encoder.setFragmentTexture(canvas, index: 1)
                encoder.setFragmentTexture(plan.blendMap ?? canvas, index: 2)
                encoder.setVertexTexture(geometry.warpField ?? canvas, index: 0)
                encoder.setVertexTexture(old.warpField ?? canvas, index: 1)
                encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 0)
                encoder.setVertexBuffer(mesh.vertices, offset: 0, index: 2)
                encoder.setVertexBuffer(uniforms, offset: offset, index: 1)
                encoder.setFragmentBuffer(uniforms, offset: offset, index: 1)
                encoder.drawIndexedPrimitives(type: .triangle, indexCount: mesh.indexCount, indexType: .uint32, indexBuffer: mesh.indices, indexBufferOffset: 0)
                offset += 256
            } else {
                encoder.setRenderPipelineState(context.mappedPipeline)
                encoder.setVertexSamplerState(context.linearSampler, index: 0)
                encoder.setFragmentSamplerState(context.linearSampler, index: 0)
                encoder.setFragmentTexture(plan.blendMap ?? canvas, index: 2)
                encoder.setVertexTexture(geometry.warpField ?? canvas, index: 0)
                encoder.setVertexTexture(old.warpField ?? canvas, index: 1)
                for slice in geometry.slices {
                    guard offset + 256 <= drawsEnd else { return }
                    let frozen = fixture.control == .freeze ? plan.held[slice.canvas] : nil
                    if frozen == nil, fixture.control == .freeze, plan.missed { continue }  // B315: black, never live while frozen
                    guard let source = frozen ?? lookup(slice.canvas) else { continue }  // removed canvas: black (the coordinator logs it)
                    // the same slice on the side the morph comes from: same id, same canvas. One on one side only, and every
                    // mask, is switched at the start; its counterpart is not drawn
                    let pair = morph < 1 ? old.slices.first(where: { $0.id == slice.id && $0.canvas == slice.canvas }) : nil
                    encoder.setFragmentTexture(source, index: 0)
                    var u = MappedUniforms()
                    u.size = SIMD2(Float(region.size.width), Float(region.size.height))
                    u.intensity = content
                    u.scale = contentScale(master: master, heldMaster: frozen == nil ? nil : plan.heldMaster)
                    u.opacity = pair.map { $0.opacity + (slice.opacity - $0.opacity) * morph } ?? slice.opacity
                    u.color = plan.color
                    u.keystone = keystone
                    u.morph = pair == nil ? 1 : morph
                    u.flags = warps | (slice.mask != nil ? 2 : 0) | (fixture.raw ? 4 : 0) | (plan.blendMap == nil ? 8 : 0)
                    (uniforms.contents() + offset).assumingMemoryBound(to: MappedUniforms.self).pointee = u
                    encoder.setVertexBuffer(slice.vertices, offset: 0, index: 0)
                    encoder.setVertexBuffer(pair?.vertices ?? slice.vertices, offset: 0, index: 2)
                    encoder.setVertexBuffer(uniforms, offset: offset, index: 1)
                    encoder.setFragmentBuffer(uniforms, offset: offset, index: 1)
                    encoder.setFragmentTexture(slice.mask ?? canvas, index: 1)
                    encoder.drawIndexedPrimitives(type: .triangle, indexCount: slice.indexCount, indexType: .uint32, indexBuffer: slice.indices, indexBufferOffset: 0)
                    offset += 256
                }
            }
            if let overlay { drawOverlay(overlay, plan, keystone: keystone, intensity: fixture.control == .blackout ? 0 : master, canvas: canvas, encoder: encoder, context: context, uniforms: uniforms, offset: &overlayOffset) }
        }
    }

    /// The edit overlay over everything of `plan` (§9.10 item 4): one draw of its lines through the edited warp and the
    /// keystone, at `intensity` (the Master, 0 at a blackout: black stays black), opaque, without blend map, colour or lift.
    /// `canvas` fills the warp slot when there is no warp field.
    private static func drawOverlay(
        _ lines: EditOverlay.Lines, _ plan: OutputPlan, keystone: simd_float3x3, intensity: Float, canvas: MTLTexture, encoder: MTLRenderCommandEncoder,
        context: MetalContext, uniforms: MTLBuffer, offset: inout Int
    ) {
        guard offset + 256 <= uniforms.length else { return }
        var u = MappedUniforms()
        u.size = SIMD2(Float(plan.region.size.width), Float(plan.region.size.height))
        u.intensity = intensity
        u.flags = plan.warpField != nil ? 1 : 0
        u.keystone = keystone
        (uniforms.contents() + offset).assumingMemoryBound(to: MappedUniforms.self).pointee = u
        encoder.setRenderPipelineState(context.overlayPipeline)
        encoder.setVertexSamplerState(context.linearSampler, index: 0)
        encoder.setVertexTexture(plan.warpField ?? canvas, index: 0)
        encoder.setVertexBuffer(lines.buffer, offset: 0, index: 0)
        encoder.setVertexBuffer(uniforms, offset: offset, index: 1)
        // instance 0 the black edges of all lines, instance 1 their cores over them
        encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: lines.count * 6, instanceCount: 2)
        offset += 256
    }
}
