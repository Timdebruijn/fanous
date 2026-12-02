// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import CoreGraphics
import Foundation
import ImageIO
import FanousCore
import Logging
import Metal
import Synchronization
import UniformTypeIdentifiers

/// A live input's newest frame: its plane(s) and how the layer shader reads them (DESIGN.md §8.2.1).
/// Class references and two small values: returning one allocates nothing.
public struct LiveFrame {
    public var texture0: MTLTexture
    /// The second plane (`.planarYCbCr`: CbCr as `rg8Unorm` beside a Y `r8Unorm`), nil for one-texture kinds.
    public var texture1: MTLTexture?
    /// `.rgba` (Syphon, generators, BGRA), `.v216` (8-bit `2vuy` as `rgba8Unorm` at half width), `.yuy2` (`yuvs`, the
    /// same with the pairs swapped) or `.planarYCbCr`.
    public var kind: SourcePixelKind
    /// Row 0 is the bottom of the picture (OpenGL order, as Syphon surfaces are): the compositor samples it upside
    /// down so the layer is upright.
    public var bottomUp: Bool

    public init(texture0: MTLTexture, texture1: MTLTexture? = nil, kind: SourcePixelKind = .rgba, bottomUp: Bool = false) {
        self.texture0 = texture0
        self.texture1 = texture1
        self.kind = kind
        self.bottomUp = bottomUp
    }
}

/// Live inputs (Syphon, generators; cameras and screens next, NDI/DeckLink plugins later) hand the compositor
/// their newest frame; the compositor samples it directly (DESIGN.md §4.1).
public protocol LiveTextureSource: AnyObject, Sendable {
    /// The newest frame, nil before the first one. One read per tick: a source that swaps frames on another thread
    /// returns the planes, kind and orientation of one frame together (under its own lock), never a mix of two.
    var latestFrame: LiveFrame? { get }
    func stop()
}

/// Stills: decoded once by ImageIO into a resident straight-alpha RGBA texture.
public enum StillSource {
    public static let extensions: Set<String> = ["png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "gif", "bmp", "webp", "exr"]

    /// The file's first image as ImageIO decodes it; nil when it does not (a layer's still, an image mask).
    static func image(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    public static func load(url: URL, device: MTLDevice) throws -> DecodedFrame {
        guard let image = image(url) else { throw MovieError.noSample }
        let width = image.width, height = image.height
        guard width > 0, height > 0, let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { throw MovieError.noSample }
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        // ponytail: 8-bit sRGB only; 16-bit stills (rgba16Unorm) when a show needs them.
        let drawn = pixels.withUnsafeMutableBytes { raw -> Bool in
            guard let context = CGContext(
                data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { throw MovieError.noSample }
        // the layer shader expects straight alpha (it premultiplies by alpha × intensity itself)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let a = Int(pixels[i + 3])
            if a > 0 && a < 255 {
                pixels[i] = UInt8(min(255, Int(pixels[i]) * 255 / a))
                pixels[i + 1] = UInt8(min(255, Int(pixels[i + 1]) * 255 / a))
                pixels[i + 2] = UInt8(min(255, Int(pixels[i + 2]) * 255 / a))
            }
        }
        let texture = try MovieSource.makeTexture(device, .rgba8Unorm, width, height)
        texture.label = url.lastPathComponent
        pixels.withUnsafeBytes { texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: width * 4) }
        let frame = DecodedFrame(poolIndex: 0)
        frame.frameIndex = 0
        frame.kind = .rgba
        frame.texture0 = texture
        return frame
    }
}

/// An invisible layer (intensity × master × weight = 0) keeps its ring and last frame but stops asking the decoder
/// for more after `holdAfter` seconds; the first visible tick resumes the requests. The play clock is not involved.
struct InvisibilityHold {
    static let holdAfter = 2.0
    private var since: Double?

    /// False while the layer has been invisible for `holdAfter` seconds or more.
    mutating func allowsRequests(visible: Bool, at time: Double) -> Bool {
        if visible {
            since = nil
            return true
        }
        guard let since else {
            since = time
            return true
        }
        return time - since < Self.holdAfter
    }
}

/// One piece of media playing on a layer slot: a movie (decoder + ring), a
/// still, or a live input. Touched by the compositor thread only, except
/// `stop()` (media loader, after the compositor has let go of it).
public final class LayerPlayback: @unchecked Sendable {
    public let key: MediaKey
    public let width: Int
    public let height: Int
    /// Shown width of one pixel over its height (anamorphic movies, `MovieInfo.pixelAspect`); 1 for stills and live inputs.
    public let pixelAspect: Double
    public let frameRate: Double
    public let frameCount: Int
    public let decoder: LayerDecoder?
    public let ring: FrameRing?
    public let still: DecodedFrame?
    public let live: (any LiveTextureSource)?
    /// The media as upright RGBA at its own size with four mip levels, written by the compositor's convert pass on a
    /// tick where the layer blurs or edges and read by those taps (DESIGN.md §4.3, B2). Made the first time the layer
    /// asks for one (the loader allocates on its thread, the compositor adopts it on a later tick; until then, and for
    /// a live input, the draw samples the source per tap as before). Compositor thread owns both `var`s.
    public private(set) var scratch: MTLTexture?
    /// One single-level view per level of `scratch`, made with it: the compositor's downsample kernel reads level
    /// n − 1 and writes level n through these (B2). Empty when any view could not be made: the taps then read level 0.
    public private(set) var scratchLevels: [MTLTexture] = []
    /// Compositor thread: a scratch texture was asked of the loader (once per playback; a refusal leaves the source path).
    var scratchRequested = false

    /// The compositor takes the loader's texture (B2): two stores, no allocation.
    public func adopt(_ set: ScratchSet?) {
        scratch = set?.texture
        scratchLevels = set?.levels ?? []
    }

    /// The scratch texture for a media of this size (B2): canvas format, four mip levels (the blur reads up to 1/8),
    /// private storage, with every level as a single-level view. Nil when Metal refuses the texture or any view (the
    /// layer then draws without one).
    public static func makeScratchSet(device: MTLDevice, width: Int, height: Int) -> ScratchSet? {
        guard width > 0, height > 0 else { return nil }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalContext.canvasFormat, width: width, height: height, mipmapped: true)
        descriptor.mipmapLevelCount = min(4, descriptor.mipmapLevelCount)
        descriptor.usage = [.renderTarget, .shaderRead, .shaderWrite]  // the downsample kernel writes the mip levels
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(descriptor: descriptor) else { return nil }
        texture.label = "scratch"
        let levels = (0..<texture.mipmapLevelCount).compactMap {
            texture.makeTextureView(pixelFormat: texture.pixelFormat, textureType: .type2D, levels: $0..<($0 + 1), slices: 0..<1)
        }
        return levels.count == texture.mipmapLevelCount ? ScratchSet(texture: texture, levels: levels) : nil
    }
    private let liveFrame = DecodedFrame(poolIndex: 0)
    var clock = LayerClock()
    /// The clock followed a sync master last tick (DESIGN.md §23.3).
    var following = false
    /// Scrub, timecode, freeze and a slave whose master sends rate 0: the direction the position moves, the decoder's and
    /// the selection's (B373); see `followMotion`. Otherwise the play direction.
    private(set) var motion = 1
    /// The furthest position reached in `motion`'s direction since it last turned.
    private var motionTurn = 0.0
    /// The clock played at its own rate last tick (or this is the first tick): the next move is where play left the clock
    /// (a cut to the In point on a switch to Scrub), not motion.
    private var fromPlay = true
    /// A seek just took its own sign (Scrub, Freeze): the first move after it sets the direction outright, so a jump back
    /// followed by a slow scrub forward does not wait for the turn.
    private var signFromNextMove = false
    /// How far the position must come back from the furthest point it reached before `motion` turns (B373 review): ±1 frame
    /// of noise on a slow move (a fader's jitter, a chase stepping back over a frame boundary) keeps the decoder going its
    /// way, a scrub back one frame a tick turns it on its third tick. Measured on the stale-frame rig: at 2 frames that noise
    /// still turned it again and again (20 stale ticks where main has 1).
    static let motionTurnFrames = 2.5

    /// The clock plays in `direction` (its own rate): `motion` starts from there when the position is moved from outside.
    func moves(_ direction: Int) {
        motion = direction
        motionTurn = clock.position
        fromPlay = true
        signFromNextMove = false
    }

    /// `motion` after the clock moved from `before` to its position this tick; it turns once the position is `turn` frames
    /// back from the furthest point it reached. No motion: a retrigger, the first tick after the clock played at its own
    /// rate, and a seek (a move further than `reach`): the next moves are measured from where they landed. A seek takes its
    /// own sign when `seekTakesSign` (Scrub, Freeze: a flick forward after a scrub back goes forward), and so does the first
    /// move after it; else the direction stays (Timecode, whose wraps within in and out are seeks).
    func followMotion(from before: Double, reach: Double, turn: Double = motionTurnFrames, seekTakesSign: Bool, retriggered: Bool) -> Int {
        let position = clock.position, moved = position - before
        defer { fromPlay = false }
        if fromPlay || retriggered {
            motionTurn = position
        } else if !(abs(moved) <= reach) {
            if seekTakesSign, moved != 0 {
                motion = moved < 0 ? -1 : 1
                signFromNextMove = true
            }
            motionTurn = position
        } else if signFromNextMove, moved != 0 {
            motion = moved < 0 ? -1 : 1
            motionTurn = position
            signFromNextMove = false
        } else if (position - motionTurn) * Double(motion) >= 0 {
            motionTurn = position
        } else if abs(position - motionTurn) >= turn {
            motion = -motion
            motionTurn = position
        }
        return motion
    }
    var hold = InvisibilityHold()
    var currentShown = -1
    var previousShown = -1
    var holdFrame: DecodedFrame?
    /// `holdFrame`'s media frame (B371), equal to `holdFrame?.frameIndex` since B386 (nothing relabels a held frame).
    /// −1 = none.
    var holdFrameIndex = -1
    /// The frame held after a drain (B386): it exchanges pictures with the drained slot, pool texture included (the
    /// movie's pool has one texture more than the ring for it), so the decode thread refills the slot while the GPU
    /// still reads the held picture. Outside a drain the pop loop keeps the shown slot (`currentShown`), so there
    /// `holdFrame` is the slot itself. After a seek lands, `held` keeps the old picture (one ProRes frame, about 8 MB
    /// at 1080p 4:2:2) until the next drain or the playback's end.
    let held: DecodedFrame
    /// The mixer channel this playback's decoder fills (movies with an audio track only).
    public var audioChannel: LayerAudioChannel? { decoder?.audioChannel }

    public init(key: MediaKey, movie: MovieSource, decoder: LayerDecoder, ring: FrameRing) {
        self.key = key
        self.decoder = decoder
        self.ring = ring
        held = DecodedFrame(poolIndex: ring.capacity)  // the spare pool texture (B386)
        still = nil
        live = nil
        width = movie.info.width
        height = movie.info.height
        pixelAspect = movie.info.pixelAspect
        frameRate = movie.info.frameRate
        frameCount = movie.info.frameCount
    }

    /// `pixelAspect`: the movie's, when the still is one decoded movie frame (the thumbnailer); 1 for a real still.
    public init(key: MediaKey, still: DecodedFrame, pixelAspect: Double = 1) {
        self.key = key
        held = DecodedFrame(poolIndex: 0)  // no ring: never held
        self.still = still
        decoder = nil
        ring = nil
        live = nil
        // a packed 4:2:2 frame (a movie thumbnail from the software ProRes decoder, B149) holds two pixels per texel, as
        // the compositor counts for a live frame
        width = (still.texture0?.width ?? 1) * (still.kind == .v216 || still.kind == .yuy2 ? 2 : 1)
        height = still.texture0?.height ?? 1
        self.pixelAspect = pixelAspect
        frameRate = 1
        frameCount = 1
    }

    public init(key: MediaKey, live: any LiveTextureSource) {
        self.key = key
        held = DecodedFrame(poolIndex: 0)  // no ring: never held
        self.live = live
        decoder = nil
        ring = nil
        still = nil
        width = 0  // taken from the texture each tick
        height = 0
        pixelAspect = 1
        frameRate = 1
        frameCount = 1
    }

    /// True once something can be drawn: a still, a live texture, or a decoded ring frame (the first one is the frame the
    /// compositor asked for at the hand-off, B294).
    var hasFrame: Bool {
        if still != nil { return true }
        if let live { return live.latestFrame != nil }
        return !(ring?.isEmpty ?? true)
    }

    /// The frame to draw for media frame `index` (compositor thread). `tick`: the compositor tick that draws it;
    /// `finished`: every tick before this one has completed on the GPU (B405). The defaults (a caller that draws nothing
    /// concurrently) free pictures as soon as the selection lets go of them.
    func frame(at index: Int, direction: Int, tick: Int = 0, finished: Int = .max) -> DecodedFrame? {
        if let still { return still }
        if let live {
            let latest = live.latestFrame  // once: the fields below are one frame's
            liveFrame.texture0 = latest?.texture0
            liveFrame.texture1 = latest?.texture1
            liveFrame.kind = latest?.kind ?? .rgba
            liveFrame.bottomUp = latest?.bottomUp ?? false
            return latest == nil ? nil : liveFrame
        }
        return select(index: index, direction: direction, tick: tick, finished: finished)
    }

    /// Picks the ring frame for `index`, releasing frames that are no longer needed: a picture goes back to the decode
    /// thread only once the command buffer of the last tick that drew it has completed (B405), and the pop loop keeps last
    /// tick's shown frame and the one shown before it.
    private func select(index: Int, direction: Int, tick: Int, finished: Int) -> DecodedFrame? {
        guard let ring else { return nil }
        var freed = false
        defer { if freed { decoder?.nudge() } }  // a slot is free again: the decode thread may be asleep on a full ring
        let n = frameCount
        func behind(_ f: Int) -> Int { direction > 0 ? (index - f + n) % n : (f - index + n) % n }
        while ring.count > 1, let head = ring.peek(0), let next = ring.peek(1) {
            if head.frameIndex == previousShown || head.frameIndex == currentShown || head.drawnAt >= finished { break }
            // the next frame is as close or closer, or the head is behind the clock: after a bounce's turn the old leg's last
            // frames sit in front of the new leg's (B293). A frame ahead reads as `count - k` behind, so the second test is
            // sure only for clips longer than `2 * capacity + 2` frames; a shorter clip may pop a head that was ahead, which
            // costs a decode, not a stale tick
            let b = behind(head.frameIndex)
            if behind(next.frameIndex) <= b || (b > 0 && b <= ring.capacity + 1) {
                ring.pop()
                freed = true
            } else {
                break
            }
        }
        guard ring.count > 0 else {
            holdFrame?.drawnAt = tick
            return holdFrame
        }
        var best: DecodedFrame?  // the whole ring: with frames decoded ahead the clock's frame can be anywhere in it (B372)
        for i in 0..<ring.count {
            guard let f = ring.peek(i) else { break }
            if best == nil || behind(f.frameIndex) < behind(best!.frameIndex) { best = f }
        }
        // a drain: everything buffered is on the wrong side of a seek, or the ring is full without the clock's frame (B293: a
        // turn or a mode switch the decoder did not make, a short range the ring holds twice over, so that every head is a
        // shown index the pop loop keeps); the thread has no slot and cannot improve it, so hold the picture (B386's own
        // frame) and let the thread restart at the request now instead of `capacity + 2` frames later
        guard let best, behind(best.frameIndex) < ring.capacity + 2, behind(best.frameIndex) == 0 || ring.count < ring.capacity else {
            if holdFrame == nil, let best { (holdFrame, holdFrameIndex) = (best, best.frameIndex) }  // never shown (held invisible): better a stale picture than none until the seek lands
            // B405: the drain hands the ring's pictures but the held one, and `held`'s old one, to the decode thread; while a
            // command buffer may still read one of them the layer holds and the ring stays as it is, until the GPU is done
            if drainable(keeping: holdFrame, ring: ring, finished: finished) {
                if let holdFrame, holdFrame !== held { held.exchange(with: holdFrame); self.holdFrame = held }  // the slot is freed below (B386)
                freed = true
                ring.drain()
            }
            holdFrame?.drawnAt = tick
            return holdFrame
        }
        if best.frameIndex != currentShown {
            previousShown = currentShown
            currentShown = best.frameIndex
        }
        holdFrame = best
        holdFrameIndex = best.frameIndex
        best.drawnAt = tick
        return best
    }

    /// No command buffer may still read a picture that a drain keeping `kept` would hand to the decode thread (B405): the
    /// ring's other frames, and `held`'s old picture when `kept` is a slot that exchanges with it.
    private func drainable(keeping kept: DecodedFrame?, ring: FrameRing, finished: Int) -> Bool {
        if kept !== held, held.drawnAt >= finished { return false }
        for i in 0..<ring.count {
            if let f = ring.peek(i), f !== kept, f.drawnAt >= finished { return false }
        }
        return true
    }

    /// Lets go of the audio channel (compositor at retire, loader at stop): no producer, and silence from the host time
    /// `stamp` (the compositor's target, B472; 0, the loader's: at once). Only the first call touches the channel: by
    /// the loader's stop of a retired playback the channel may be the next file's (B399).
    func releaseAudio(atHostNanos stamp: UInt64 = 0) {
        guard let decoder, decoder.audioEnabled.exchange(false, ordering: .acquiring), let channel = decoder.audioChannel else { return }  // pairs with the swap's release
        channel.end(atHostNanos: stamp)
    }

    /// Idempotent for a movie or still (the audio release exchanges a flag, the decoder's stop stores one): a playback the
    /// compositor hands back after its retire (B402) is in the loader's list twice.
    public func stop() {
        releaseAudio()
        decoder?.stop()
        live?.stop()
    }
}

/// Hand-off box between the media loader and the compositor.
struct PendingPlayback {
    var set = false
    var playback: LayerPlayback?
}

/// A scratch texture with its level views (B2), made by the loader and handed to the compositor through a lock.
public struct ScratchSet: @unchecked Sendable {
    public let texture: MTLTexture
    public let levels: [MTLTexture]
}

/// One layer slot: the playing media, the outgoing one during a dissolve, and
/// the lock-free hand-off with the media loader (compositor thread owns the
/// `var`s).
/// What the UI shows per layer (`live.layers`): written by the loader when media opens or fails.
public struct LayerMediaStatus: Sendable, Equatable {
    public var folder = 0
    public var file = 0
    public var name: String? = nil
    /// movie, still, live, none, missing
    public var kind = "none"
    public var codec = ""
    public var width = 0
    public var height = 0
    public var fps = 0.0
    public var frames = 0
    /// Non-square pixels (B147): `width` is the shown width; nil = 1, like the library's metadata (B146).
    public var pixelAspect: Double? = nil
    /// The error the UI shows: why the layer's newest selection did not come before the picture's own error. Writing it
    /// sets the picture's own error (an open, a decode, a live input), which never removes the not-come text (B380).
    public var error: String? {
        get { notCome ?? pictureError }
        set { pictureError = newValue }
    }
    var pictureError: String? = nil
    /// B277: why the layer's newest selection did not come ("M/N <file> …"), shown over the picture's own error. The
    /// loader writes it; a hand-over (a whole new status) ends it.
    var notCome: String? = nil
    /// The layer plays, with less than the file holds (B471: a movie whose audio track the reader refuses plays without
    /// sound); not a failure, so neither the error nor the readiness item "No decoder errors".
    public var warning: String? = nil
    /// A capture layer's counters (frames, dropped, outOfBuffers, unusable), nil for other media.
    public var capture: CaptureInput.Counters? = nil
    public init() {}
}

public final class RenderLayer: @unchecked Sendable {
    public let index: Int  // 0-based layer slot
    public let mediaStatus = Mutex<LayerMediaStatus>(LayerMediaStatus())
    /// The Sync channel's role and a slave's state (DESIGN.md §23.4); the compositor writes it when it changes.
    let syncStatus = Mutex(LayerSyncStatus())
    /// Compositor thread: what it last wrote into `syncStatus`.
    var syncStatusWritten = LayerSyncStatus()
    var current: LayerPlayback?
    var outgoing: LayerPlayback?
    /// Loaded but not yet shown: becomes `current` once its first frame is decoded (DESIGN.md §4.2).
    var staged: LayerPlayback?
    var dissolveStart = 0.0
    var dissolveDuration = 0.0
    /// Compositor thread: the Control value of the last tick (its actions run on the tick a band is entered).
    var controlLatched = LayerControl.idle
    /// Set by the compositor on Control "Clear error" (B363); the loader takes it.
    let clearErrorRequested = Atomic<Bool>(false)
    /// Packed MediaKey the compositor wants; the loader compares it with what it loaded last.
    let wanted = Atomic<UInt32>(0)
    /// Set by the loader; the compositor takes it with `withLockIfAvailable` (never blocks).
    let pending = Mutex(PendingPlayback())
    /// Playbacks the compositor has let go of; the loader stops and releases them.
    let retired = Mutex<[LayerPlayback]>([])
    /// The playback the compositor wants a scratch texture for (B2); the loader takes it and answers in `pendingScratch`.
    let scratchRequest = Mutex<LayerPlayback?>(nil)
    /// The scratch texture the loader made for a playback; the compositor takes it with `withLockIfAvailable` (never
    /// blocks) and adopts it always; a playback no longer on air goes back to the loader with it (B402). A nil answer:
    /// Metal refused, the source path stays.
    let pendingScratch = Mutex<(playback: LayerPlayback, answer: ScratchSet?)?>(nil)
    var retireLater: [LayerPlayback] = []
    /// Since start: ticks on which this layer's movie was queued with a frame other than its clock's, one per playback
    /// (a dissolve's two pictures count apart) (B371). Written by the compositor, read by `/metrics`.
    public let staleFrames = Atomic<Int>(0)

    public init(index: Int) {
        self.index = index
        retireLater.reserveCapacity(8)  // a tick can retire four (a hand-back, a replaced staged, a cut, a dissolve's end) plus leftovers of a missed flush
    }

    /// Frame index of the playing media for the UI's position display and CITP, as the compositor's last tick left it:
    /// those threads never touch `current`, which the tick swaps (B356). The clock's frame (B372): a looping clock stays
    /// inside its shown frame's window, so the in and out points are not needed for it.
    public var currentFrame: Int { shownFrame.load(ordering: .relaxed) }
    /// Compositor thread: writes `currentFrame` every tick.
    let shownFrame = Atomic<Int>(0)
    /// B334: where this layer's movie was when the engine stopped in show mode (`LayerResume.packed`, 0 = none). Set at a
    /// start that resumes show mode, taken by the compositor's hand-off at the first file the layer loads (it plays on
    /// from there when it is that file, not on a timecode or sync clock), read by the feed while still pending.
    let resume = Atomic<UInt64>(0)
}

/// B334: a playback position kept across a restart: the file by its number and length, and the frame shown. One word,
/// so the compositor takes it without a lock: the key's 16 bits, the length and the frame in 24 bits each.
public struct LayerResume: Equatable, Sendable {
    public var key: MediaKey
    public var frames: Int
    public var frame: Int

    /// nil for no file, a length beyond 24 bits (77 hours at 60 fps) or a frame outside the file.
    public init?(key: MediaKey, frames: Int, frame: Int) {
        guard !key.isNone, (1...255).contains(key.folder), (1...255).contains(key.file), frames > 1, frames < 1 << 24, (0..<frames).contains(frame) else { return nil }
        (self.key, self.frames, self.frame) = (key, frames, frame)
    }

    init?(packed: UInt64) {
        self.init(key: MediaKey(packed: UInt32(packed >> 48)), frames: Int(packed >> 24 & 0xFF_FFFF), frame: Int(packed & 0xFF_FFFF))
    }

    var packed: UInt64 { UInt64(key.packed) << 48 | UInt64(frames) << 24 | UInt64(frame) }
    var entry: [String: Int] { ["folder": key.folder, "file": key.file, "frames": frames, "frame": frame] }
}

/// Media as a scene addresses it: (folder, file) → a file or a live input.
/// Phase 4 replaces the explicit list with the library index (DESIGN.md §8).
public struct MediaEntry: Codable, Sendable, Equatable {
    public var folder: Int
    public var file: Int
    public var path: String?
    /// Capture device by `AVCaptureDevice.uniqueID` (folder 0, DESIGN.md §8.2.1).
    public var capture: String?
    /// Display by its CoreGraphics UUID (folder 0, DESIGN.md §8.2.1).
    public var screen: String?

    public init(folder: Int, file: Int, path: String? = nil, capture: String? = nil, screen: String? = nil) {
        self.folder = folder
        self.file = file
        self.path = path
        self.capture = capture
        self.screen = screen
    }

    public var key: MediaKey { MediaKey(folder: folder, file: file) }
}

/// Control-side thread that opens media the compositor asks for and releases
/// what it has dropped (DESIGN.md §4.2: file changes never touch the
/// compositor thread). One per render service. Movie and still files are
/// opened on threads of their own, a few at a time, so a slow volume holds up
/// only its own layer (B277).
public final class MediaLoader: @unchecked Sendable {
    public let wake = DispatchSemaphore(value: 0)
    private let layers: [RenderLayer]
    private let media: [MediaKey: MediaEntry]
    private let device: MTLDevice
    private let ringCapacity: Int
    private let logger: Logger
    private let running = Atomic<Bool>(true)
    private var loaded: [UInt32]
    private var thread: Thread?
    /// Creates a Syphon live input by the directory's id (a numbered server of folder 0, B61, where two servers can
    /// share a name); nil until the Syphon wiring is installed.
    public var liveFactory: (@Sendable (_ uuid: String) -> (any LiveTextureSource)?)?
    /// Folder 0 files 150–169 (B61); nil = no numbered Syphon servers (tests, bench). Set before `start`.
    public var syphonCatalog: LiveCatalog?
    /// Folder 0 files 1–20 (B73); nil = no numbered capture devices. Set before `start`.
    public var captureCatalog: LiveCatalog?
    /// Folder 0 files 21–28 (B73 step 3); nil = no numbered displays. Set before `start`.
    public var screensCatalog: LiveCatalog?
    /// The compositor's Freeze copies (B315): a spare taken by a freeze is made again here, off the render threads.
    public var freezePool: FreezePool?
    /// Folder 0 generators (file 100+); nil in tests without a Metal context.
    public var generatorFactory: (@Sendable (Int) -> (any LiveTextureSource)?)?
    /// Opens a capture device by uid (a numbered device or a scene entry's `capture:`); throws the layer's status text
    /// (permission, no device). Called once per device while a layer shows it: the layers share the input.
    public var captureFactory: (@Sendable (_ uid: String) throws -> CaptureInput)?
    /// Opens a display by uuid (a numbered display or a scene entry's `screen:`), as `captureFactory` (a `ScreenInput`).
    public var screenFactory: (@Sendable (_ uuid: String) throws -> CaptureInput)?
    /// Two mixer channels per layer slot (the playing media and the one dissolving out); nil = no audio.
    public var mixer: AudioMixer?
    /// Library lookup for keys the scene's explicit list does not cover (DESIGN.md §7.4).
    public var resolver: (@Sendable (MediaKey) -> URL?)?
    /// B348, B440: the library's marker for a file a layer opens (nil: not a library file, no library). The loader holds a
    /// movie's until its decoder's first frames decoded, so a file whose open or first frames stop the engine is listed as
    /// unreadable after the second such stop.
    public var marking: (@Sendable (URL) -> LibraryIndex.DecodeMarker?)?
    /// Why a library number `resolver` has no file for is refused, when the engine says more than "no file" (B348: a file
    /// the engine stopped in twice while decoding it).
    public var refusal: (@Sendable (MediaKey) -> String?)?
    /// The library's stamp of the playable file a number resolves to (its cache key: path, mtime, size), nil when it lists
    /// none or it is not playable: a failed open is opened again when it changes (B299).
    public var fileStamp: (@Sendable (MediaKey) -> String?)?

    /// A movie's or a still's file as an open thread hands it to the loader thread (B277): no decoder made yet.
    enum OpenedFile: @unchecked Sendable {
        case still(DecodedFrame)
        /// `audio`: nil when the layer has no mixer channels; a failure plays the picture without sound (B471).
        /// `marker`: the library's marker of the open (B348), held until the decoder's first frames decoded (B440).
        case movie(MovieSource, audio: Result<AudioTrackReader, Error>?, marker: LibraryIndex.DecodeMarker? = nil)

        var marker: LibraryIndex.DecodeMarker? { if case .movie(_, _, let marker) = self { marker } else { nil } }
    }
    /// Opens a library or scene file on an open thread of its own (B277), the audio track too when `audio`; tests stand
    /// in one that blocks.
    var openFile: @Sendable (_ url: URL, _ audio: Bool) throws -> OpenedFile
    /// B277: a layer stops waiting for an open that has not answered within this. It says "not answering" and takes the
    /// next selection; the open's thread runs on (one blocked in `open(2)` on a gone volume cannot be stopped) and its
    /// media still plays when it answers and nothing newer was selected on the layer.
    var openDeadline: Duration = .seconds(2)
    /// B389: the first ProRes movie opened starts the decoder warm-up when it has not run. The engine sets it; a
    /// test's loader leaves the decoder alone.
    public var warmsDecoders = false
    /// B277: file opens that normally run at once within their deadline (measured: 4 at a time opens 8 ProRes files about
    /// twice as fast as one at a time, 8 at a time no faster; a layer that leaves its open for a clear, a live input or the
    /// clip it plays (B514) frees its slot while that thread may still run; one taken back fills a slot again, so `opening`
    /// can briefly hold more than this, with no extra thread), and open threads alive at most, given-up ones included:
    /// never more, and with that many on volumes that do not answer, further file opens wait until one does.
    var maxOpens = 4
    var maxOpenThreads = 8
    /// B365: open threads alive on one named root at most (`volume(of:)`: an external volume, a share, a cloud folder),
    /// given-up ones included, so the threads stuck on one that went away leave the rest of `maxOpenThreads` to the
    /// others: an operator who steps through clips on it does not stop every layer's file opens, a healthy local disk's
    /// included. The boot disk is held by `maxOpenThreads` alone, as before. 4: half the total, and `maxOpens`, so one
    /// healthy root keeps the concurrency measured for B277 (reasoning, not a measurement of its own).
    var maxOpenThreadsPerVolume = 4
    /// B440: the open's marker stays until the decoder has decoded this many frames: its first ring fill, the frames a
    /// selection decodes back to back (a frozen or paused clip decodes exactly these and then sleeps); the ring's capacity.
    var markedFrames: Int
    /// B440: and at most this long (a decoder never asked for a frame, a clip stuck before it fills its ring), so a crash
    /// elsewhere later in the run blames no playing file.
    var markedFor: Duration = .seconds(5)
    /// B440: a decode call running longer than this marks its file until it returns, so a hang that ends in a Force Quit, a
    /// kill or a power cut counts. A normal quit sweeps the marker: a hung decode thread does not hold up the engine's stop.
    var hangAfter: Duration = .seconds(1)
    /// Loader thread (B440): the movies whose file the library marks, until their decoder has stopped and left its last call.
    /// `tried`: a marker was asked for the long call in work (none comes after the library's stop or a root switch: asked once);
    /// `long`: the playback had a long call.
    private var watches: [(decoder: LayerDecoder, marker: LibraryIndex.DecodeMarker, since: ContinuousClock.Instant, held: Bool, tried: Bool, long: Bool, hang: LibraryIndex.DecodeMarker?)] = []
    /// An open in flight: `stamp` is `fileStamp` when it started (B299).
    typealias Open = (id: Int, key: MediaKey, url: URL, deadline: ContinuousClock.Instant, stamp: String?)
    /// Loader thread: the open each layer waits for; nil when none, given up, or left for another selection (`left`).
    private var opening: [Open?]
    /// Loader thread (B514): the opens a layer no longer waits for (given up, or left for another selection) whose answer
    /// has not been taken. A file selection on the same layer takes such an open of its file back instead of starting a
    /// second thread on it: a selection rolled back and forth between the clip a layer plays and a file on a slow volume
    /// would otherwise start a thread at every return and take all `maxOpenThreads` in a few rolls.
    private var left: [(layer: Int, open: Open)] = []
    /// Loader thread (B514): the given-up opens in `left` a layer took back because no fresh open could start; a fresh
    /// one starts for it once one can.
    private var tookBack = Set<Int>()
    /// Loader thread: the id of each layer's newest open (file or not). An answer is played only when its id is the
    /// newest and the layer still wants its key, so neither an older open nor one the layer has moved away from (a
    /// selection still waiting for a slot) replaces the last selection.
    private var newest: [Int]
    private var lastID = 0
    /// Loader thread: open threads started whose answer has not been taken. Tests only read it, between `pass()` calls.
    private(set) var openThreads = 0
    /// Loader thread (B365): `openThreads` by `volume(of:)` (named roots only); a root with none has no entry.
    private var volumeThreads: [String: Int] = [:]
    /// Loader thread (B42): the opens `giveUpLateOpens` logged "media open not answering" for, until their answer is
    /// taken: its line ends that one at warning. An open the layer left for another selection logged nothing.
    private var notAnswering = Set<Int>()
    /// Loader thread: the packed key of the playback last handed to each layer (what it shows), which the live-input
    /// checks follow while a file selection is still opening, was given up or failed late; `.max` (never a packed key)
    /// after a root switch for a library clip until the next hand-over, so it is not kept as it is. `loaded` is the
    /// packed key of the selection last taken (what the layer asked for; `.max`: open it again) and `newest` the id of
    /// that selection's open (or of a selection that needs none): they differ from `shown` while a file has not come.
    private var shown: [UInt32]
    /// Loader thread (B366): a layer's file selection waiting for a free open: since when, whether it wrote "is waiting"
    /// yet, and the not-come text that this overwrote (a selection given up before, which the layer may go back to).
    private struct Waiting {
        var since: ContinuousClock.Instant
        var written = false
        var before: String?
    }
    private var waiting: [Waiting?]
    /// Loader thread: the last hand-over of the layer was no playback (B363: Clear error opens such a selection again).
    private var blank: [Bool]
    /// Loader thread: the last hand-over of the layer was a failed open of a library file, with `fileStamp` when that open
    /// started ("" when it had none); a library change that gives the file another stamp opens it again (B299).
    private var failedStamp: [String?]
    typealias Answer = (layer: Int, id: Int, key: MediaKey, url: URL, result: Result<OpenedFile, Error>)
    /// What the open threads hand back. They hold this box, not the loader, so a thread stuck on a gone volume keeps no
    /// stopped loader alive; after the stop it hands nothing back.
    private final class Answers: Sendable {
        let list = Mutex<[Answer]>([])
        let stopped = Atomic<Bool>(false)
    }
    private let answers = Answers()

    public init(layers: [RenderLayer], media: [MediaEntry], device: MTLDevice, ringCapacity: Int, logger: Logger) {
        self.layers = layers
        // an entry without a source (an old scene file's `syphon` entry, whose key is no longer decoded) would hide a
        // numbered live input on its number and fail to open: skipped
        let sourced = media.filter { entry in
            guard entry.path == nil, entry.capture == nil, entry.screen == nil else { return true }
            logger.warning("scene media \(entry.key) has no source, skipped")
            return false
        }
        self.media = Dictionary(sourced.map { ($0.key, $0) }, uniquingKeysWith: { _, last in last })
        self.device = device
        self.ringCapacity = ringCapacity
        markedFrames = ringCapacity
        self.logger = logger
        loaded = Array(repeating: 0, count: layers.count)
        syphonOpen = Array(repeating: nil, count: layers.count)
        captureOpen = Array(repeating: nil, count: layers.count)
        opening = Array(repeating: nil, count: layers.count)
        newest = Array(repeating: 0, count: layers.count)
        shown = Array(repeating: 0, count: layers.count)
        waiting = Array(repeating: nil, count: layers.count)
        blank = Array(repeating: true, count: layers.count)
        failedStamp = Array(repeating: nil, count: layers.count)
        openFile = { url, audio in
            if StillSource.extensions.contains(url.pathExtension.lowercased()) { return .still(try StillSource.load(url: url, device: device)) }
            let source = try blockingAwait(priority: .userInitiated) { try await MovieSource.open(url: url, device: device, poolSize: ringCapacity + 1) }  // one spare for the held frame (B386)
            return .movie(source, audio: audio ? Result { try blockingAwait(priority: .userInitiated) { try await AudioTrackReader.open(url: url) } } : nil)
        }
    }

    public func start() {
        let thread = Thread { [self] in loop() }
        thread.name = "org.fanous.media"
        thread.qualityOfService = .userInitiated
        thread.start()
        self.thread = thread
    }

    public func stop() {
        running.store(false, ordering: .relaxed)
        wake.signal()
    }

    /// What changed since the loader thread last looked (`changed(_:)`).
    public struct Changes: OptionSet, Sendable {
        public let rawValue: UInt8
        public init(rawValue: UInt8) { self.rawValue = rawValue }
        /// B61: a numbered Syphon server started, went or came back. A layer on one that went says "not running" and
        /// keeps its last picture; one whose server (re)appears connects without being selected again.
        public static let syphonServers = Changes(rawValue: 1 << 0)
        /// The camera permission was answered (or authorized from the Inputs screen): layers on a capture entry that
        /// could not open try again.
        public static let capturePermission = Changes(rawValue: 1 << 1)
        /// B73: a numbered capture device came, went, came back or is in use by another app. As for Syphon, a layer on
        /// one that went says "not running" and keeps its last picture; one that (re)appears opens without being
        /// selected again.
        public static let captureDevices = Changes(rawValue: 1 << 2)
        /// B73 step 3: a numbered display came, went (or was bound as an output) or came back; as `captureDevices`.
        public static let screens = Changes(rawValue: 1 << 3)
        /// B51: the library root changed; every layer on library media opens its folder/file again through `resolver`
        /// (a file the new root lacks shows "missing"). Generators, scene entries and "none" are left alone.
        public static let library = Changes(rawValue: 1 << 4)
        /// The library changed (a scan, a probe that made a file playable): layers showing "missing" whose folder/file
        /// now resolves open it, and so do layers whose open of it failed once the file has another stamp (B299). Cheap
        /// when nothing is missing or failed; signalled on every library change.
        public static let missingLibrary = Changes(rawValue: 1 << 5)
    }
    private let pendingChanges = Atomic<UInt8>(0)

    public func changed(_ c: Changes) {
        pendingChanges.bitwiseOr(c.rawValue, ordering: .relaxed)
        wake.signal()
    }

    /// Loader thread: the capture or screen input each layer shows (by uid or uuid), polled for its status ("no signal").
    private var captureOpen: [(uid: String, input: CaptureInput)?]
    /// Loader thread: the open input of each device by uid (`.capture`) and of each display by uuid (`.screens`), so a
    /// second layer on it shares the session.
    private var captureShared: [LiveCatalog.Kind: [String: WeakCapture]] = [:]
    private struct WeakCapture { weak var input: CaptureInput? }
    /// Loader thread: the directory id of the numbered Syphon server each layer is connected to.
    private var syphonOpen: [String?]

    /// "Camera: <name>", "Display: <name>".
    private static func liveName(_ kind: LiveCatalog.Kind, _ name: String) -> String { "\(kind == .screens ? "Display" : "Camera"): \(name)" }

    /// Loader thread: the layers on a numbered capture device or display after its catalog changed.
    /// - one whose source went reads "not running" and keeps its input (the last frame); a display's stream is halted
    ///   (it may be bound as an output now, which would show only the engine's excluded windows);
    /// - one is opened again when its source is running but not open, or open under another uid (an unplug and a replug
    ///   on another port in one update), or its session failed or stopped;
    /// - one whose open source still runs on another number (a renumber, B137) is opened again too: the number shows
    ///   what is on it now, never the input that left it.
    private func liveSourcesChanged(_ kind: LiveCatalog.Kind) {
        let catalog = kind == .screens ? screensCatalog : captureCatalog
        let runningElsewhere = Set((catalog?.entries ?? []).filter(\.running).map(\.source))
        for i in shown.indices where shownKey(i).map({ isNumbered($0, kind) }) == true {
            let source = catalog?.entry(file: MediaKey(packed: shown[i]).file)
            let open = captureOpen[i]
            if let source, source.running, let open, open.uid == source.source, open.input.alive {
                layers[i].mediaStatus.withLock { $0.name = Self.liveName(kind, source.name) }  // a rename; in use by another app too
                continue
            }
            // gone, back under another uid, or a failed session: never shared again
            if let open, captureShared[kind]?[open.uid]?.input === open.input { captureShared[kind]?[open.uid] = nil }
            if source?.running == true || open.map({ runningElsewhere.contains($0.uid) }) == true {
                // came back, no longer in use elsewhere, or moved to another number: opened again
                reopenShown(i)
            } else {
                if kind == .screens { open?.input.halt("not running") }
                captureOpen[i] = nil  // the input stays on the layer: the last frame
                layers[i].mediaStatus.withLock { $0.error = "not running" }
            }
        }
    }

    /// Loader thread: the key the layer shows; nil while it carries the root switch's marker (`.max` unpacks to 255/255, a
    /// number a scene entry can have).
    private func shownKey(_ layer: Int) -> MediaKey? { shown[layer] == .max ? nil : MediaKey(packed: shown[layer]) }

    /// Folder 0 files of `kind` (Syphon: 150–169) that no scene entry claims (scene entries win on the same number).
    private func isNumbered(_ key: MediaKey, _ kind: LiveCatalog.Kind) -> Bool {
        key.folder == 0 && kind.files.contains(key.file) && media[key] == nil
    }

    private func loop() {
        while running.load(ordering: .relaxed) {
            _ = wake.wait(timeout: .now() + .milliseconds(100))
            pass()
        }
        answers.list.withLock { list in
            answers.stopped.store(true, ordering: .relaxed)  // under the lock: no thread appends after this
            for answer in list { (try? answer.result.get())?.marker?.end(clean: false) }
            list.removeAll()
        }
        for watch in watches {  // a stop of our own: no blame (B440)
            watch.marker.end(clean: false)
            watch.hang?.end(clean: false)
        }
        watches.removeAll()
        for layer in layers {
            layer.pending.withLock { box in
                box.playback?.stop()
                box.playback = nil
                box.set = false
            }
        }
    }

    /// Tests only: runs in `pass()` right after the answers are taken, where a selection can change before the layers
    /// read it (the console moves on while the loader works).
    var afterAnswers: (() -> Void)?
    /// Tests only: answers handed back and not yet taken by `pass()`.
    var answersQueued: Int { answers.list.withLock { $0.count } }

    /// Loader thread: one look at what changed, the answers, the given-up opens and every layer's selection; tests call it
    /// without `start()`.
    func pass() {
        let changes = Changes(rawValue: pendingChanges.exchange(0, ordering: .relaxed))
        let all = changes.contains(.library)
        if changes.contains(.missingLibrary) || all {
            for i in loaded.indices {
                // B514: the clip the layer plays is of the old root; selecting it again (while a newer selection has not
                // come, or that selection is no library number) opens it from the new root, not kept as it is
                let showing = MediaKey(packed: shown[i])
                if all, !showing.isNone, showing.folder != 0, media[showing] == nil { shown[i] = .max }  // never a packed key
                let key = MediaKey(packed: loaded[i])
                guard !key.isNone, key.folder != 0, media[key] == nil else { continue }
                if all {
                    // what the layer shows decides, as for a dropped answer: a shown library clip (`.max` above) or nothing
                    // is opened again below, a scene entry or a live input the layer shows is kept when selected again
                    // the not-come text is about a selection left here: taken again below if the layer still wants it
                    if loaded[i] != shown[i] { layers[i].mediaStatus.withLock { $0.notCome = nil } }
                    loaded[i] = blank[i] ? .max : shown[i]
                    continue
                }
                // a missing number, or a failed open whose file the library now stamps otherwise (B299: replaced, re-saved,
                // done copying; a file that fails as it is is not opened again on every change), is retried only where it
                // is what the layer shows, with no open in flight (B277: not a file that has not come, not twice), and only
                // when the number resolves (not a file listed as unreadable, B348's stopped twice among them)
                guard loaded[i] == shown[i], opening[i] == nil, resolver?(key) != nil else { continue }
                if failedStamp[i].map({ $0 != fileStamp?(key) ?? "" }) ?? layers[i].mediaStatus.withLock({ $0.kind == "missing" }) {
                    failedStamp[i] = nil  // once per change: a retry that fails takes the stamp of then
                    loaded[i] = .max
                }
            }
        }
        if changes.contains(.syphonServers) {
            for i in shown.indices where shownKey(i).map({ isNumbered($0, .syphon) }) == true {
                let server = syphonCatalog?.entry(file: MediaKey(packed: shown[i]).file)
                if server?.runtimeID == syphonOpen[i] {
                    // same connection (or still gone): only a rename (SyphonServerUpdate) can have changed
                    if let server { layers[i].mediaStatus.withLock { $0.name = "Syphon: \(server.label)" } }
                } else if server?.runtimeID == nil, !(syphonOpen[i].map { id in syphonCatalog?.entries.contains { $0.runtimeID == id } == true } ?? false) {
                    syphonOpen[i] = nil
                    layers[i].mediaStatus.withLock { $0.error = "not running" }
                } else {
                    // back, or its server moved to another number (a renumber, B137): the number shows what is on it now
                    reopenShown(i)
                }
            }
        }
        if changes.contains(.captureDevices) { liveSourcesChanged(.capture) }
        if changes.contains(.screens) { liveSourcesChanged(.screens) }
        if changes.contains(.capturePermission) {
            // the camera the layer shows, also while its file selection has not come or waits (B366)
            for i in shown.indices where captureOpen[i] == nil {
                guard let key = shownKey(i) else { continue }
                if media[key]?.capture != nil || isNumbered(key, .capture) { reopenShown(i) }
            }
        }
        for (i, open) in captureOpen.enumerated() {
            guard let input = open?.input else { continue }
            let (error, fps): (String?, Double) =
                switch input.status {
                case .starting: (nil, 0)
                case .running(let fps): (nil, (fps * 100).rounded() / 100)
                case .noSignal: ("no signal", 0)  // the last frame stays on the layer
                case .stopped: ("not running", 0)
                case .failed(let reason): (reason, 0)
                }
            let format = input.format, counters = input.counters
            layers[i].mediaStatus.withLock { status in
                if status.pictureError != error { status.pictureError = error }
                if status.fps != fps { status.fps = fps }
                if status.codec != format.subtype { status.codec = format.subtype }
                (status.width, status.height) = (format.width, format.height)  // a card follows its input
                status.capture = counters
            }
        }
        takeAnswers()
        afterAnswers?()
        giveUpLateOpens()
        watchDecodes()
        freezePool?.refill()
        for (i, layer) in layers.enumerated() {
            let retired = layer.retired.withLock { list -> [LayerPlayback] in
                let copy = list
                list.removeAll(keepingCapacity: true)
                return copy
            }
            for playback in retired { playback.stop() }
            let asking = layer.scratchRequest.withLock { $0.take() }
            if let asking {
                let answer = LayerPlayback.makeScratchSet(device: device, width: asking.width, height: asking.height)
                layer.pendingScratch.withLock { $0 = (asking, answer) }
            }
            if layer.clearErrorRequested.exchange(false, ordering: .relaxed) {
                // B363: Clear error empties the status's error. A selection is opened again only where the layer shows
                // nothing for it (B299: a failed open is otherwise retried only when the selection or the file changes; a
                // missing number; a live source absent at its open): a live input that went away keeps its last frame, a
                // playing movie with decode errors (B342) is not cut to its start, and a selection that has not come
                // (B277) starts no second open on the same volume.
                let failed = layer.mediaStatus.withLock { status in
                    defer { (status.error, status.notCome) = (nil, nil) }
                    return status.error != nil
                }
                waiting[i]?.before = nil  // a cleared text does not come back with its selection
                if failed, opening[i] == nil, loaded[i] == shown[i], blank[i] { loaded[i] = .max }  // never a packed key: opened again below
            }
            let want = layer.wanted.load(ordering: .relaxed)
            // B514 residual: a given-up open taken back while no fresh open could start gives way to a fresh one once
            // one can (its thread may never return); as on main, where the selection waited for that free open
            if want == loaded[i], opening[i] == nil, tookBack.contains(newest[i]),
                let url = left.last(where: { $0.open.id == newest[i] })?.open.url, canStartOpen(url)
            {
                tookBack.remove(newest[i])
                loaded[i] = .max  // never a packed key: opened afresh below
            }
            guard want != loaded[i] else {
                // back to what it has while a selection waited for a free open (B366): its "is waiting" goes; a
                // selection given up before (loaded, not shown) says again that it has not come
                if let wait = waiting[i] {
                    waiting[i] = nil
                    if wait.written { layer.mediaStatus.withLock { $0.notCome = loaded[i] == shown[i] ? nil : wait.before } }
                }
                continue
            }
            // B514: back to what the layer plays while a newer selection has not come is a selection too, taken at once:
            // the layer stops waiting for the newer one, whose late answer is no longer the newest and is dropped, and
            // the playing clip goes on (it is not opened again, nor "is waiting" for a free open). `.max` asks for an
            // open again (a library change, a live input back) and a layer with no playback has nothing to keep.
            if want == shown[i], loaded[i] != .max, !blank[i] {
                loaded[i] = want
                leave(i)
                waiting[i] = nil
                lastID += 1
                newest[i] = lastID
                layer.mediaStatus.withLock { if $0.notCome != nil { $0.notCome = nil } }
                continue
            }
            var file: URL?
            let playback = autoreleasepool { open(MediaKey(packed: want), layer: i, file: &file) }
            if let file {
                // B514 review: an open of this file the layer left and that has not answered is taken back, also past the
                // open limits (no thread starts). One in time is always taken back and waited for again until its own
                // deadline, so rolling between this file and the clip the layer plays keeps one thread on it. A given-up
                // one only while no fresh open can start: it says again that it is not answering and plays when it
                // answers; otherwise a fresh open starts, as it would without the old one (a volume that came back opens
                // the file; a new thread on a stuck file still needs a give-up first). An answer of an open left in time
                // that comes in the pass that selects its file again is taken first and dropped, and a fresh open starts.
                if opening[i] == nil, let k = left.lastIndex(where: { $0.layer == i && $0.open.url == file && $0.open.key.packed == want }),
                    !notAnswering.contains(left[k].open.id) || !canStartOpen(file)
                {
                    let open = left[k].open
                    (loaded[i], newest[i], waiting[i]) = (want, open.id, nil)
                    if notAnswering.contains(open.id) {
                        tookBack.insert(open.id)
                        notCome(i, open.key, "\(open.url.lastPathComponent) is not answering: the volume is slow or gone")
                    } else {
                        left.remove(at: k)
                        opening[i] = open
                        layer.mediaStatus.withLock { if $0.notCome != nil { $0.notCome = nil } }
                    }
                    continue
                }
                // B277: the layer's open in flight answers or is given up first, and with all open slots taken the
                // layer keeps its picture and asks again on the next pass; one that has waited a whole deadline says so
                // (B366: all open threads stuck on volumes that do not answer)
                guard opening[i] == nil, canStartOpen(file) else {
                    var wait = waiting[i] ?? Waiting(since: .now)
                    if wait.since.duration(to: .now) >= openDeadline {
                        if !wait.written { (wait.written, wait.before) = (true, layer.mediaStatus.withLock { $0.notCome }) }
                        notCome(i, MediaKey(packed: want), "\(file.lastPathComponent) is waiting: earlier files are not answering")
                    }
                    waiting[i] = wait
                    continue
                }
                // its open starts: "is waiting", or why an earlier selection did not come, no longer holds
                layer.mediaStatus.withLock { if $0.notCome != nil { $0.notCome = nil } }
                waiting[i] = nil
                loaded[i] = want
                startOpen(MediaKey(packed: want), url: file, layer: i)
            } else {
                // not a file: at once, also with an open in flight (its answer is no longer the newest, and it is
                // not given up over this selection's status)
                loaded[i] = want
                leave(i)
                waiting[i] = nil
                lastID += 1
                newest[i] = lastID
                hand(playback, of: want, to: i)
            }
        }
    }

    /// Loader thread: hands `playback` (nil: no media) of selection `key` to the compositor through the layer's lock; the
    /// live-input checks follow `key` from now on.
    private func hand(_ playback: LayerPlayback?, of key: UInt32, to layer: Int) {
        shown[layer] = key
        blank[layer] = playback == nil
        failedStamp[layer] = nil
        layers[layer].pending.withLock { box in
            box.playback?.stop()  // replaced before the compositor took it
            box.set = true
            box.playback = playback
        }
    }

    /// Loader thread: a fresh open of `file` could start now: an in-deadline slot and a thread are free, and its named
    /// root (B365) has a thread to spare.
    private func canStartOpen(_ file: URL) -> Bool {
        opening.count(where: { $0 != nil }) < maxOpens && openThreads < maxOpenThreads
            && Self.volume(of: file).map({ volumeThreads[$0, default: 0] < maxOpenThreadsPerVolume }) ?? true
    }

    /// Loader thread (B514): the layer stops waiting for its open in flight, which `left` keeps until it answers.
    private func leave(_ layer: Int) {
        guard let open = opening[layer] else { return }
        opening[layer] = nil
        left.append((layer, open))
    }

    /// B365: the named root a file is on for the open budget, by its path alone (a `stat` or a volume lookup on a share
    /// that went away blocks the loader thread like the open does): `/volumes/<name>` (external disks, shares mounted
    /// by the Finder), `/users/<user>/library/cloudstorage/<name>` (File Provider folders: OneDrive, Dropbox, Google
    /// Drive) or `/net/<host>` (autofs), lowercased (these names are on the case-insensitive boot disk); nil for
    /// everything else, the boot disk.
    /// ponytail: two named roots that both stop answering still take all 8 threads, as one did before; a mount
    /// elsewhere (a mount point in a home folder), iCloud Drive and Desktop & Documents placeholders, or a library root
    /// that is a symlink to another disk count as the boot disk (no cap of their own); `/Volumes/Macintosh HD` is the
    /// boot disk but counts as a named root; a live but slow named root that is the show's primary storage (an external
    /// SSD) has at most 4 open threads alive where it had 8 (opens within their deadline were 4 at a time already); `.`
    /// and `..` are not folded (`/Volumes/A/../B` counts as A). Resolve the root once at the library's scan (it already
    /// calls `realpath` there) if that bites.
    static func volume(of url: URL) -> String? {
        let parts = url.path.lowercased().split(separator: "/")
        let named =
            switch parts.first {
            case "volumes", "net": 2
            case "users" where parts.count > 3 && parts[2] == "library" && parts[3] == "cloudstorage": 5
            default: 0
            }
        guard named > 0, parts.count >= named else { return nil }
        return "/" + parts.prefix(named).joined(separator: "/")
    }

    /// Loader thread (B277): opens `url` for `layer` on a thread of its own; `takeAnswers` finishes it.
    private func startOpen(_ key: MediaKey, url: URL, layer: Int) {
        lastID += 1
        let id = lastID
        newest[layer] = id
        opening[layer] = (id, key, url, .now + openDeadline, fileStamp?(key))
        openThreads += 1
        if let volume = Self.volume(of: url) { volumeThreads[volume, default: 0] += 1 }
        let audio = mixer.map { layer * 2 + 1 < $0.channels.count } ?? false
        let openFile = openFile, answers = answers, wake = wake, marking = marking
        let thread = Thread {
            let signpost = Signposts.id(Thread.current)
            Signposts.begin("open", id: signpost)
            let marker = marking?(url)
            var result = Result { try autoreleasepool { try openFile(url, audio) } }
            if case .success(.movie(let source, let reader, nil)) = result, let marker {
                result = .success(.movie(source, audio: reader, marker: marker))  // ended by the loader (B440)
            } else {
                marker?.end()  // failed, or a still: decoded in the open
            }
            Signposts.end("open", id: signpost)
            let taken = answers.list.withLock { list in
                guard !answers.stopped.load(ordering: .relaxed) else { return false }
                list.append((layer, id, key, url, result))
                return true
            }
            if !taken { (try? result.get())?.marker?.end(clean: false) }  // the loader stopped: no decoder comes (B440)
            wake.signal()
        }
        thread.name = "org.fanous.media.open"
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    /// Loader thread (B277): the opens that answered. One that is its layer's newest and whose key the layer still wants
    /// is finished and handed over, even one that was given up; any other (the layer moved on, or its newer selection
    /// waits for a slot) is dropped before a decoder is made for it. A given-up open that fails writes the layer's status
    /// and logs but hands nothing: the layer keeps its picture, as it did at the give-up (a decision; a failure within
    /// the deadline still cuts to black, B299).
    private func takeAnswers() {
        let taken = answers.list.withLock { list -> [Answer] in
            guard !list.isEmpty else { return [] }  // no allocation on a pass without answers
            defer { list.removeAll(keepingCapacity: true) }
            return list
        }
        for answer in taken {
            let i = answer.layer
            openThreads -= 1
            if let volume = Self.volume(of: answer.url) {
                volumeThreads[volume] = volumeThreads[volume].flatMap { $0 > 1 ? $0 - 1 : nil }
            }
            let givenUp = opening[i]?.id != answer.id  // given up, or left for another selection
            let logged = notAnswering.remove(answer.id) != nil  // "not answering" was logged for it
            let stamp = givenUp ? nil : opening[i]?.stamp
            if !givenUp { opening[i] = nil }
            left.removeAll { $0.open.id == answer.id }
            tookBack.remove(answer.id)
            guard answer.id == newest[i], layers[i].wanted.load(ordering: .relaxed) == answer.key.packed else {
                // the layer wants something else, read again by the layers' loop below (it can move back to this key
                // meanwhile). B514: `loaded` becomes what the layer shows, so a selection of that keeps it playing and any
                // other (this key too) is opened; a layer with no playback opens whatever it wants. `.max` (a library
                // change, a live input back) stays: an open again is asked for
                if answer.id == newest[i] {
                    if loaded[i] != .max { loaded[i] = blank[i] ? .max : shown[i] }
                    layers[i].mediaStatus.withLock { $0.notCome = nil }  // about a selection the layer has left
                }
                // a warning when it ends "media open not answering" (B42); info after a selection that left it in flight
                logger.log(level: logged ? .warning : .info, "media open answered after a newer selection, dropped", metadata: ["layer": "\(i + 1)", "media": "\(answer.key)"])
                (try? answer.result.get())?.marker?.end(clean: false)  // no decoder comes for it: its frames are not through (B440)
                continue
            }
            if givenUp, case .failure(let error) = answer.result {  // the picture and its status stay, with the error
                logger.error("media open failed", metadata: ["layer": "\(i + 1)", "media": "\(answer.key)", "error": "\(error)"])
                notCome(i, answer.key, "\(answer.url.lastPathComponent): \(error.clientText)")
                continue
            }
            if givenUp {  // ends "media open not answering" (B42)
                logger.log(level: logged ? .warning : .info, "media open answered after it was given up; the file plays", metadata: ["layer": "\(i + 1)", "media": "\(answer.key)"])
            }
            let playback = autoreleasepool { finish(answer.key, layer: i, url: answer.url, answer.result) }
            (syphonOpen[i], captureOpen[i]) = (nil, nil)
            hand(playback, of: answer.key.packed, to: i)
            // B299: the stamp of when the open started: a file replaced (and probed) while it ran has another one now, and the
            // library change that said so was passed over while the open was in flight, so the next pass compares again
            if playback == nil, answer.key.folder != 0, media[answer.key] == nil {
                failedStamp[i] = stamp ?? ""
                changed(.missingLibrary)
            }
        }
    }

    /// Loader thread (B277): a layer whose open has not answered within `openDeadline` stops waiting for it. It keeps
    /// its picture and that picture's status (a failed open cuts to black; this is not worse), adds why the selection did
    /// not come, and takes the next selection.
    private func giveUpLateOpens() {
        let now = ContinuousClock.now
        for i in opening.indices {
            guard let open = opening[i], now >= open.deadline else { continue }
            leave(i)
            notAnswering.insert(open.id)
            logger.warning("media open not answering: the layer keeps its picture; the file plays if it answers before another is selected", metadata: [
                "layer": "\(i + 1)", "media": "\(open.key)", "file": "\(open.url.lastPathComponent)", "after": "\(openDeadline)",
            ])
            notCome(i, open.key, "\(open.url.lastPathComponent) is not answering: the volume is slow or gone")
        }
    }

    /// Loader thread (B440): the open's marker of each movie goes once its decoder has decoded `markedFrames` frames (the
    /// file came through: its stop count is used up), was stopped (retired, replaced) or `markedFor` passed (the count stays
    /// for the file's next decode); then a decode call running past `hangAfter` marks the file again until it returns, with
    /// the file's hang count (a kind of its own: an open stop and a hang stop are not two of one failure). A watch ends when
    /// its decoder is stopped and out of its last call; a playback that decoded its first frames and had no long call uses
    /// up the hang count then. Nothing here touches the decode thread beyond reading its two atomics.
    private func watchDecodes() {
        guard !watches.isEmpty else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let hangNanos = UInt64(hangAfter / .nanoseconds(1))
        for i in watches.indices.reversed() {
            let decoder = watches[i].decoder
            if watches[i].held {
                let through = decoder.decoded.load(ordering: .relaxed) >= markedFrames
                if through || !decoder.isRunning || watches[i].since.duration(to: .now) >= markedFor {
                    watches[i].marker.end(clean: through)
                    watches[i].held = false
                }
            }
            let started = decoder.decodeStarted.load(ordering: .relaxed)
            let overrun = started != 0 && now > started && now - started >= hangNanos
            if overrun { watches[i].long = true }
            if overrun, !watches[i].held, !watches[i].tried {
                watches[i].tried = true
                watches[i].hang = watches[i].marker.again()
                logger.warning("decode call not returning: its file is marked until it does", metadata: [
                    "file": "\(watches[i].marker.url.lastPathComponent)", "after": "\(hangAfter)", "marked": "\(watches[i].hang != nil)",
                ])
            } else if !overrun, watches[i].tried {
                logger.warning("decode call returned", metadata: ["file": "\(watches[i].marker.url.lastPathComponent)"])  // ends "not returning" (B42)
                watches[i].hang?.end(clean: false)  // the call returned: a hang is no proof the file decodes
                (watches[i].hang, watches[i].tried) = (nil, false)
            }
            if !decoder.isRunning, started == 0 {
                if !watches[i].long, decoder.decoded.load(ordering: .relaxed) >= markedFrames { watches[i].marker.playedWithoutLongCall() }
                watches.remove(at: i)
            }
        }
    }

    /// Loader thread (B277): the layer's status keeps describing its picture and gains why `key` did not come.
    /// `web/src/lib/layers.ts` (`selectionError`) reads this text's `M/N ` prefix and its two forms.
    private func notCome(_ layer: Int, _ key: MediaKey, _ text: String) {
        let text = "\(key) \(text)"
        layers[layer].mediaStatus.withLock { if $0.notCome != text { $0.notCome = text } }
    }

    /// Loader thread (B366): the live input the layer shows came back or moved to another number. It is opened again,
    /// also while the layer's newest selection is a file that has not come or waits for a free open: that file is left
    /// alone (it still plays when it answers) and the status keeps saying it did not come.
    private func reopenShown(_ layer: Int) {
        // what the layer wants decides, not `loaded`: a file waiting for a free open has not set `loaded` yet
        guard layers[layer].wanted.load(ordering: .relaxed) != shown[layer] else {
            loaded[layer] = .max  // never a packed key: opened again in the loop
            return
        }
        var file: URL?
        let playback = open(MediaKey(packed: shown[layer]), layer: layer, file: &file, keepNotCome: true)  // a live input, never a file
        hand(playback, of: shown[layer], to: layer)
    }

    /// Loader thread: the playback of `key` on `layer`, or nil (status says why). A movie or a still file is not opened
    /// here: `file` is set to it and the caller opens it on a thread of its own (B277), which a slow volume can hold up.
    /// `keepNotCome`: the new status keeps the not-come text, written under the same lock (`reopenShown`).
    private func open(_ key: MediaKey, layer: Int, file: inout URL?, keepNotCome: Bool = false) -> LayerPlayback? {
        var status = LayerMediaStatus()
        status.folder = key.folder
        status.file = key.file
        // a file leaves the books on what the layer shows until its playback is handed over (takeAnswers)
        let books = (syphonOpen[layer], captureOpen[layer])
        defer { if file == nil { layers[layer].mediaStatus.withLock { if keepNotCome { status.notCome = $0.notCome }; $0 = status } } else { (syphonOpen[layer], captureOpen[layer]) = books } }
        syphonOpen[layer] = nil
        captureOpen[layer] = nil
        guard !key.isNone else { return nil }
        Signposts.begin("open")
        defer { Signposts.end("open") }
        if isNumbered(key, .syphon), let server = syphonCatalog?.entry(file: key.file) {
            status.kind = "live"
            status.codec = "syphon"
            status.name = "Syphon: \(server.label)"
            guard let uuid = server.runtimeID else {
                status.error = "not running"  // black until it starts; then the catalog change opens it
                return nil
            }
            guard let live = liveFactory?(uuid) else {
                logger.warning("Syphon server could not connect", metadata: ["layer": "\(layer + 1)", "syphon": "\(server.label)"])
                status.error = "could not connect"
                return nil
            }
            syphonOpen[layer] = uuid
            logger.info("layer \(layer + 1) media \(key)", metadata: ["syphon": "\(server.label)"])
            return LayerPlayback(key: key, live: live)
        }
        if Generators.isGenerator(key), let generator = generatorFactory?(key.file) {
            status.kind = "live"
            status.name = "Generator: \(Generators.names[key.file] ?? "\(key.file)")"
            if let texture = generator.latestFrame?.texture0 {
                status.width = texture.width
                status.height = texture.height
            }
            status.codec = "generator"
            return LayerPlayback(key: key, live: generator)
        }
        var numbered: MediaEntry?
        if isNumbered(key, .capture), let device = captureCatalog?.entry(file: key.file) {
            status.kind = "live"
            status.name = "Camera: \(device.name)"
            guard device.running else {
                status.error = "not running"  // black until it connects; then the catalog change opens it
                return nil
            }
            // a session of ours is shared first: in use may be another app that opened the device after us
            guard !device.inUse || captureShared[.capture]?[device.source]?.input?.alive == true else {
                status.error = "in use by another app"  // opened again when the other app lets go
                return nil
            }
            numbered = MediaEntry(folder: 0, file: key.file, capture: device.source)
        }
        if isNumbered(key, .screens), let display = screensCatalog?.entry(file: key.file) {
            status.kind = "live"
            status.name = Self.liveName(.screens, display.name)
            guard display.running else {
                status.error = "not running"  // black until it connects (or its output lets go); then the catalog change opens it
                return nil
            }
            numbered = MediaEntry(folder: 0, file: key.file, screen: display.source)
        }
        guard let entry = numbered ?? media[key] ?? resolver?(key).map({ MediaEntry(folder: key.folder, file: key.file, path: $0.path) }) else {
            logger.warning("media not found", metadata: ["layer": "\(layer + 1)", "media": "\(key)"])
            status.kind = "missing"
            status.error = key.folder != 0 ? refusal?(key) ?? "no file \(key.file) in folder \(key.folder)"
                : LiveCatalog.Kind.syphon.files.contains(key.file) ? "no Syphon server numbered \(key.file) (folder 0, 150–169)"
                : LiveCatalog.Kind.capture.files.contains(key.file) ? "no capture device numbered \(key.file) (folder 0, 1–20)"
                : LiveCatalog.Kind.screens.files.contains(key.file) ? "no display numbered \(key.file) (folder 0, 21–28)"
                : "no built-in content \(key.file) in folder 0 (100–107, 110–113, Syphon 150–169)"
            return nil
        }
        do {
            if let uid = entry.capture ?? entry.screen {
                let kind: LiveCatalog.Kind = entry.capture != nil ? .capture : .screens
                status.kind = "live"
                if status.name == nil { status.name = Self.liveName(kind, uid) }
                let input: CaptureInput
                if let shared = captureShared[kind]?[uid]?.input, shared.share() {
                    input = shared  // a second layer on the device or display: one session
                } else {
                    guard let factory = kind == .capture ? captureFactory : screenFactory else { throw RenderError.pipeline("no capture input for \(uid)") }
                    input = try factory(uid)
                    captureShared[kind, default: [:]][uid] = WeakCapture(input: input)
                }
                if numbered == nil { status.name = Self.liveName(kind, input.name) }  // format, size and counters: polled once it runs
                status.capture = CaptureInput.Counters()
                captureOpen[layer] = (uid, input)
                logger.info("layer \(layer + 1) media \(key)", metadata: ["capture": "\(input.name)"])
                return LayerPlayback(key: key, live: input)
            }
            guard let path = entry.path else { throw RenderError.pipeline("media \(key) has no path") }
            file = URL(fileURLWithPath: path)
            return nil
        } catch {
            logger.error("media open failed", metadata: ["layer": "\(layer + 1)", "media": "\(key)", "error": "\(error)"])
            status.error = error.clientText  // no file path for the monitor role (B25)
            return nil
        }
    }

    /// The decoder's `failing` for `key` on `layer` (B342): a file whose frames fail shows it like a failed open; a
    /// dissolve's outgoing movie leaves the new one's alone, and a selection that has not come keeps its text (B380).
    static func decodeFailing(_ layer: RenderLayer, _ key: MediaKey) -> @Sendable (String?) -> Void {
        { error in layer.mediaStatus.withLock { if $0.folder == key.folder, $0.file == key.file, $0.pictureError != error { $0.pictureError = error } } }
    }

    /// Loader thread: the playback of a file an open thread opened (or failed to) for `layer`; writes the layer's status.
    private func finish(_ key: MediaKey, layer: Int, url: URL, _ opened: Result<OpenedFile, Error>) -> LayerPlayback? {
        var status = LayerMediaStatus()
        status.folder = key.folder
        status.file = key.file
        status.name = url.lastPathComponent
        defer { layers[layer].mediaStatus.withLock { $0 = status } }
        do {
            let (source, reader): (MovieSource, AudioTrackReader?)
            switch try opened.get() {
            case .still(let still):
                let playback = LayerPlayback(key: key, still: still)
                status.kind = "still"
                status.codec = url.pathExtension.lowercased()
                status.width = playback.width
                status.height = playback.height
                return playback
            case .movie(let movie, let audio, _):
                (source, reader) = (movie, try? audio?.get())
                if case .failure(let error) = audio {  // B471: the picture plays; the layer and the log say why it is silent
                    logger.warning("audio track not played", metadata: ["layer": "\(layer + 1)", "media": "\(key)", "error": "\(error)"])
                    status.warning = "plays without sound: \(error.clientText)"
                }
            }
            // B389: a ProRes movie the library had not shown yet (a scene's file, one still being probed)
            if warmsDecoders, MovieSource.proResCodecs.contains(source.info.codec) { DecoderWarmUp.startOnce(logger: logger) }
            let ring = FrameRing(capacity: ringCapacity)
            let decoder = LayerDecoder(source: source, ring: ring, logger: logger)
            if let mixer, let reader, reader.hasAudio, layer * 2 + 1 < mixer.channels.count {
                decoder.audioReader = reader
                decoder.audioChannels = Array(mixer.channels[layer * 2 ..< layer * 2 + 2])  // the compositor picks one at the swap (B399)
                mixer.ensureRunning()
            }
            decoder.failing = Self.decodeFailing(layers[layer], key)
            decoder.start(name: "org.fanous.decode.\(layer + 1)")  // decodes from the compositor's first request (B294)
            if let marker = try? opened.get().marker { watches.append((decoder, marker, .now, true, false, false, nil)) }
            logger.info("layer \(layer + 1) media \(key)", metadata: ["file": "\(url.lastPathComponent)", "codec": "\(source.info.codecName)", "size": "\(source.info.width)x\(source.info.height)@\(source.info.frameRate)"])
            if source.softwareDecoder { logger.warning("software ProRes decoder: the hardware one refused this frame size (B5)", metadata: ["layer": "\(layer + 1)", "file": "\(url.lastPathComponent)", "size": "\(source.info.width)x\(source.info.height)"]) }
            status.kind = "movie"
            status.codec = source.info.codecName
            status.width = Int((Double(source.info.width) * source.info.pixelAspect).rounded())  // shown size, like the library's naturalSize
            status.height = source.info.height
            if abs(source.info.pixelAspect - 1) > 0.005 { status.pixelAspect = source.info.pixelAspect }  // same rule as the library (B146)
            status.fps = source.info.frameRate
            status.frames = source.info.frameCount
            return LayerPlayback(key: key, movie: source, decoder: decoder, ring: ring)
        } catch {
            logger.error("media open failed", metadata: ["layer": "\(layer + 1)", "media": "\(key)", "error": "\(error)"])
            status.error = error.clientText  // no file path for the monitor role (B25)
            return nil
        }
    }
}
