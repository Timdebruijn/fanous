// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import CHap
import CoreVideo
import Foundation
import IOSurface
import Logging
import Metal
import VideoToolbox

/// How the layer shader must read a frame's texture(s) (DESIGN.md §4.1, ADR-0005).
public enum SourcePixelKind: UInt32, Sendable {
    case rgba = 0  // stills, BC1/BC3 straight RGBA
    case v216 = 1  // packed 16-bit 4:2:2 (Cb Y0 Cr Y1) as rgba16Unorm at half width, or 8-bit `2vuy` as rgba8Unorm at half width
    case y416 = 2  // packed 16-bit 4:4:4:4 (A Y Cb Cr) as rgba16Unorm
    case hapYCoCg = 3  // HAP Q: scaled YCoCg in a BC3 texture
    case hapAlphaOnly = 4  // BC4 alpha
    case hapYCoCgAlpha = 5  // HAP Q Alpha: BC3 YCoCg + BC4 alpha
    case planarYCbCr = 6  // bi-planar (Y plane r16 or r8, CbCr rg16 or rg8; 4:2:2, 4:4:4 or 4:2:0 (`420v`)), incl. Apple's lossless-compressed variants
    case planarYCbCrA = 7  // as 6 plus an alpha plane (r16)
    case yuy2 = 8  // 8-bit packed 4:2:2 `yuvs` (Y0 Cb Y1 Cr) as rgba8Unorm at half width: `.v216` with the pairs swapped
}

public enum MovieError: Error, CustomStringConvertible {
    case noVideoTrack
    case unsupportedCodec(FourCharCode)
    case decoder(OSStatus)
    case unexpectedPixelFormat(OSType)
    case noSample
    case unknownDuration
    /// B336: a header rate above `MovieSource.maxFrameRate`.
    case frameRate

    public var description: String {
        switch self {
        case .noVideoTrack: "no video track"
        case .unsupportedCodec(let c): "unsupported codec \(fourCCString(c))"
        case .decoder(let s): "VideoToolbox error \(s)"
        case .unexpectedPixelFormat(let f): "unexpected pixel format \(fourCCString(f))"
        case .noSample: "no sample"
        case .unknownDuration: "unknown duration"
        case .frameRate: "frame rate above \(Int(MovieSource.maxFrameRate)) fps"
        }
    }
}

/// One slot of a layer's frame ring. Reused forever: no allocation after warm-up.
public final class DecodedFrame {
    /// Which HAP pool texture this frame decodes into; exchanged with the held frame's at a drain (B386).
    public internal(set) var poolIndex: Int
    public var frameIndex = -1
    public var kind: SourcePixelKind = .rgba
    public var texture0: MTLTexture?
    public var texture1: MTLTexture?
    public var texture2: MTLTexture?
    /// Keeps a VideoToolbox IOSurface alive while the GPU may read it.
    public var pixelBuffer: CVPixelBuffer?
    /// Texture-cache wrappers must outlive the Metal textures they back.
    var metalTextures: (CVMetalTexture?, CVMetalTexture?, CVMetalTexture?) = (nil, nil, nil)
    /// Row 0 is the bottom of the picture (Syphon surfaces); sampled flipped, see `Compositor.uvRect`.
    public var bottomUp = false
    /// The compositor tick that last drew this picture, `Int.min` for none: the playback hands it to the decode thread
    /// only once that tick's command buffer has completed (B405). Goes with the picture in `exchange`.
    var drawnAt = Int.min

    public init(poolIndex: Int) { self.poolIndex = poolIndex }

    func clear() {
        frameIndex = -1
        texture0 = nil
        texture1 = nil
        texture2 = nil
        pixelBuffer = nil
        metalTextures = (nil, nil, nil)
        bottomUp = false
        drawnAt = .min
    }

    /// Exchanges pictures with another frame, pool slot included (B386): the held frame takes a drained slot's picture
    /// and the slot takes the held frame's pool texture (the spare at first, later whichever it last kept) and old
    /// references, which the decode thread's `clear` then releases on its own thread. A HAP frame is decoded in place
    /// into its pool texture, so a shared reference would not do.
    func exchange(with other: DecodedFrame) {
        swap(&poolIndex, &other.poolIndex)
        swap(&frameIndex, &other.frameIndex)
        swap(&kind, &other.kind)
        swap(&texture0, &other.texture0)
        swap(&texture1, &other.texture1)
        swap(&texture2, &other.texture2)
        swap(&pixelBuffer, &other.pixelBuffer)
        swap(&metalTextures, &other.metalTextures)
        swap(&bottomUp, &other.bottomUp)
        swap(&drawnAt, &other.drawnAt)
    }
}

public struct MovieInfo: Sendable {
    /// Coded size: the texture's pixels.
    public let width: Int
    public let height: Int
    /// Width of one pixel over its height as shown (the track's `PixelAspectRatio` extension; 1 for square pixels), so an
    /// anamorphic file draws at `width * pixelAspect` (B19).
    public var pixelAspect: Double = 1
    public let frameRate: Double
    public let frameCount: Int
    public let codec: FourCharCode
    public var codecName: String { fourCCString(codec) }
}

/// Random-access demux (AVSampleCursor) + decode (VideoToolbox for ProRes,
/// hap.c for HAP) into Metal textures without copies (ADR-0004, ADR-0005).
/// One instance per layer; used from that layer's decode thread only.
public final class MovieSource: @unchecked Sendable {
    static let proResCodecs: Set<FourCharCode> = Set(["apch", "apcn", "apcs", "apco", "ap4h", "ap4x"].map(makeFourCC))
    static let hapCodecs: [FourCharCode: (format0: MTLPixelFormat, format1: MTLPixelFormat?, kind: SourcePixelKind)] = [
        makeFourCC("Hap1"): (.bc1_rgba, nil, .rgba),
        makeFourCC("Hap5"): (.bc3_rgba, nil, .rgba),
        makeFourCC("HapY"): (.bc3_rgba, nil, .hapYCoCg),
        makeFourCC("HapM"): (.bc3_rgba, .bc4_rUnorm, .hapYCoCgAlpha),
        makeFourCC("HapA"): (.bc4_rUnorm, nil, .hapAlphaOnly),
        // B341: HAP R is `Hap7` (HAP specification, Vidvox hap-in-avfoundation); `HapR`, read before, is kept
        makeFourCC("Hap7"): (.bc7_rgbaUnorm, nil, .rgba),
        makeFourCC("HapR"): (.bc7_rgbaUnorm, nil, .rgba),
    ]

    /// The `PixelAspectRatio` extension's spacings; nil when absent, malformed or outside 0.1–10 (no real format is
    /// wider; a broken tag would otherwise draw a hairline or a huge quad, and is not carried over by a transcode).
    static func pixelAspectSpacing(of description: CMFormatDescription) -> (horizontal: Int, vertical: Int)? {
        guard let ratio = CMFormatDescriptionGetExtension(description, extensionKey: kCMFormatDescriptionExtension_PixelAspectRatio) as? [String: Int],
            let horizontal = ratio[kCMFormatDescriptionKey_PixelAspectRatioHorizontalSpacing as String],
            let vertical = ratio[kCMFormatDescriptionKey_PixelAspectRatioVerticalSpacing as String], horizontal > 0, vertical > 0,
            (0.1...10).contains(Double(horizontal) / Double(vertical))
        else { return nil }
        return (horizontal, vertical)
    }

    /// `pixelAspectSpacing` as horizontal over vertical spacing; 1 without one.
    static func pixelAspect(of description: CMFormatDescription) -> Double {
        pixelAspectSpacing(of: description).map { Double($0.horizontal) / Double($0.vertical) } ?? 1
    }

    public let url: URL
    public let info: MovieInfo
    /// ProRes on the software decoder because the hardware one refused the frame size (B5); logged by Playback.
    public private(set) var softwareDecoder = false
    public private(set) var kind: SourcePixelKind

    private let device: MTLDevice
    /// The track's format description, for a session made again (B278).
    private let description: CMFormatDescription
    /// ProRes sessions made again after one went invalid (B278); decode thread, tests.
    private(set) var sessionRebuilds = 0
    /// When a session was last made again: at most one per `rebuildEvery`, so sessions that keep going invalid are not
    /// remade per try.
    private var lastRebuild: ContinuousClock.Instant?
    var rebuildEvery = 1.0
    /// Why the last attempt to make a session again failed; what frames throw until one is made (B278).
    private var rebuildError: (any Error)?
    private var rebuildLines = LineBudget()
    /// Where a session made again is logged; the layer's decoder sets it.
    var logger: Logger?
    private let asset: AVAsset
    private let track: AVAssetTrack
    private let generator: AVSampleBufferGenerator
    private var cursor: AVSampleCursor { didSet { request = Self.request(at: cursor) } }
    private var cursorIndex = 0
    /// B310: one request per cursor, made again only with a new cursor: it reads the cursor's position when the
    /// generator runs it, so a step of the cursor moves it (a request per frame was 2 allocations).
    private var request: AVSampleBufferRequest
    /// Where the session's output callback puts a frame (B310: a box and a block per frame before); decode thread only.
    private let output = Output()

    private var session: VTDecompressionSession?
    private var surfaceTextures: [IOSurfaceID: (MTLTexture, MTLTexture?)] = [:]
    /// B297: at most twice the frames a layer holds at once (`poolSize`). The decoder's pool kept `poolSize` surfaces
    /// across pauses (measured up to 15 s), so the cache stays at `poolSize`; the bound is for a pool that turns its
    /// surfaces over, whose old ids would otherwise each keep a surface alive. Emptied when full, as a capture's views.
    private let surfaceTextureLimit: Int
    var surfaceTextureCount: Int { surfaceTextures.count }  // tests
    private var textureCache: CVMetalTextureCache?

    private var hapStaging: [UInt8] = []
    private var hapOutput: [UInt8] = []
    private var hapTextures0: [MTLTexture] = []
    private var hapTextures1: [MTLTexture] = []

    /// B336: a header can claim an absurd but finite rate (2^31 − 1 ticks per second at one tick per frame: 2.1e9 fps over
    /// 0.4 s is 8.6e8 frames, inside the Int32 bound), which playback then walks past the last real sample, one cursor per
    /// decode, and ingest tries to write. No playable export runs faster (a high-speed camera's footage is exported at a
    /// playback rate).
    static let maxFrameRate = 1000.0
    /// `maxFrameRate` with room for a rate taken from a frame count over a duration that comes out a hair above 1000.
    static func playable(frameRate: Double) -> Bool { frameRate <= maxFrameRate + 1e-3 }

    public static func open(url: URL, device: MTLDevice, poolSize: Int) async throws -> MovieSource {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else { throw MovieError.noVideoTrack }
        let (descriptions, frameRate, timeRange) = try await track.load(.formatDescriptions, .nominalFrameRate, .timeRange)
        guard let description = descriptions.first else { throw MovieError.noVideoTrack }
        return try MovieSource(url: url, device: device, poolSize: poolSize, asset: asset, track: track, description: description, frameRate: Double(frameRate), duration: timeRange.duration.seconds)
    }

    init(url: URL, device: MTLDevice, poolSize: Int, asset: AVAsset, track: AVAssetTrack, description: CMFormatDescription, frameRate: Double, duration: Double) throws {
        self.url = url
        self.device = device
        self.description = description
        self.asset = asset
        self.track = track
        surfaceTextureLimit = 2 * max(1, poolSize)
        let codec = CMFormatDescriptionGetMediaSubType(description)
        let dimensions = CMVideoFormatDescriptionGetDimensions(description)
        // B264: a header timescale of 0 reads as a NaN duration, which `Int(_:)` trapped on; a count beyond Int32 (an edit
        // list of 2^32 s) traps the modular frame arithmetic of playback (LayerDecoder, Playback, Compositor, LayerClock)
        guard let frameCount = Int(exactly: (duration * frameRate).rounded()), (0...Int(Int32.max)).contains(frameCount)
        else { throw MovieError.unknownDuration }
        guard Self.playable(frameRate: frameRate) else { throw MovieError.frameRate }  // B336
        info = MovieInfo(
            width: Int(dimensions.width), height: Int(dimensions.height), pixelAspect: Self.pixelAspect(of: description), frameRate: frameRate,
            frameCount: max(1, frameCount), codec: codec)
        guard let cursor = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw MovieError.noSample }
        self.cursor = cursor
        request = Self.request(at: cursor)
        generator = AVSampleBufferGenerator(asset: asset, timebase: nil)

        if let hap = Self.hapCodecs[codec] {
            kind = hap.kind
            let maxBytes = DXTCompressor.compressedSize(width: info.width, height: info.height, format: .bc3)
            hapOutput = [UInt8](repeating: 0, count: maxBytes)
            hapTextures0 = try (0..<poolSize).map { _ in try Self.makeTexture(device, hap.format0, info.width, info.height) }
            if let format1 = hap.format1 {
                hapTextures1 = try (0..<poolSize).map { _ in try Self.makeTexture(device, format1, info.width, info.height) }
            }
        } else if Self.proResCodecs.contains(codec) {
            kind = .planarYCbCr  // refined after the first decoded frame
            surfaceTextures.reserveCapacity(surfaceTextureLimit)
            (session, softwareDecoder) = try Self.makeSession(description, codec: codec)
            CVMetalTextureCacheCreate(nil, nil, device, nil, &textureCache)
        } else {
            throw MovieError.unsupportedCodec(codec)
        }
    }

    deinit {
        if let session { VTDecompressionSessionInvalidate(session) }
    }

    /// A ProRes decompression session for `description` (at open, and again when one went invalid, B278): the hardware
    /// decoder, or the software one when the hardware one refuses the frame size (B5); true = software. `callback`: the
    /// session gets `Output.callback` (B310), and frames must be decoded with a refcon; false for a caller that decodes
    /// with an output handler (`DecoderWarmUp`), which VideoToolbox refuses on a session with a callback record (-12902).
    static func makeSession(_ description: CMFormatDescription, codec: FourCharCode, callback: Bool = true) throws -> (VTDecompressionSession, Bool) {
        var session: VTDecompressionSession?
        var software = false
        let specification: [CFString: Any] = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true]
        var attributes: [CFString: Any] = [
            kCVPixelBufferMetalCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        // 4444 (XQ): the decoder's default (&sv4, bi-planar 4:4:4) drops alpha; ask for 4:4:4:4.
        if codec == makeFourCC("ap4h") || codec == makeFourCC("ap4x") {
            attributes[kCVPixelBufferPixelFormatTypeKey] = kCVPixelFormatType_4444AYpCbCr16
        }
        var record = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: Output.callback, decompressionOutputRefCon: nil)
        func create(_ specification: CFDictionary?) -> OSStatus {
            callback
                ? VTDecompressionSessionCreate(
                    allocator: nil, formatDescription: description, decoderSpecification: specification,
                    imageBufferAttributes: attributes as CFDictionary, outputCallback: &record, decompressionSessionOut: &session)
                : VTDecompressionSessionCreate(
                    allocator: nil, formatDescription: description, decoderSpecification: specification,
                    imageBufferAttributes: attributes as CFDictionary, outputCallback: nil, decompressionSessionOut: &session)
        }
        var status = create(specification as CFDictionary)
        // B5: the hardware decoder refuses some small frames at creation (−12910: 64×48, 128×96, 160×64, 256×64, 320×16;
        // 144×96, 320×48 and 1280×64 are fine, so no size rule to reject on); the software decoder takes them all, as
        // v216/y416, which decodeProRes reads. Only on that refusal: "busy now" (−12913) or no decoder (−12906) stay
        // errors, so a big file never lands on the CPU for its whole playback.
        if status == kVTVideoDecoderUnsupportedDataFormatErr {
            status = create(nil)
            software = status == noErr
        }
        guard status == noErr, let session else { throw MovieError.decoder(status) }
        return (session, software)
    }

    static func makeTexture(_ device: MTLDevice, _ format: MTLPixelFormat, _ width: Int, _ height: Int) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: width, height: height, mipmapped: false)
        descriptor.usage = .shaderRead
        descriptor.storageMode = .shared
        guard let texture = device.makeTexture(descriptor: descriptor) else { throw MovieError.decoder(-1) }
        return texture
    }

    /// Decodes frame `index` (0-based) into `slot`. Synchronous; call from the layer's decode thread.
    public func decode(frame index: Int, into slot: DecodedFrame) throws {
        let sample = try sampleBuffer(at: index)
        slot.clear()
        slot.frameIndex = index
        if session != nil {
            try decodeProRes(sample, into: slot)
        } else {
            try decodeHAP(sample, into: slot)
        }
        slot.kind = kind
    }

    private func sampleBuffer(at index: Int) throws -> CMSampleBuffer {
        let delta = index - cursorIndex
        if delta != 0 {
            let stepped = cursor.stepInDecodeOrder(byCount: Int64(delta))
            cursorIndex += Int(stepped)
            if stepped != Int64(delta) {  // clamped at an end: rebuild from the start
                guard let fresh = track.makeSampleCursorAtFirstSampleInDecodeOrder() else { throw MovieError.noSample }
                cursor = fresh
                cursorIndex = Int(cursor.stepInDecodeOrder(byCount: Int64(index)))
            }
        }
        return try generator.makeSampleBuffer(for: request)
    }

    private static func request(at cursor: AVSampleCursor) -> AVSampleBufferRequest {
        let request = AVSampleBufferRequest(start: cursor)
        request.direction = .forward
        request.maxSampleCount = 1
        return request
    }

    // MARK: ProRes

    /// A synchronous decode's frame: the session's output callback fills the one passed as the frame's refcon before
    /// `VTDecompressionSessionDecodeFrame` returns.
    private final class Output {
        var buffer: CVPixelBuffer?
        var status: OSStatus = noErr
        static let callback: VTDecompressionOutputCallback = { _, frame, status, _, buffer, _, _ in
            guard let frame else { return }
            let output = Unmanaged<Output>.fromOpaque(frame).takeUnretainedValue()
            output.status = status
            output.buffer = buffer
        }
    }

    private func decodeProRes(_ sample: CMSampleBuffer, into slot: DecodedFrame) throws {
        guard let session else { throw MovieError.decoder(-1) }
        let output = output
        defer { output.buffer = nil }  // the slot holds the frame; the box does not keep it past this decode
        func decode(_ session: VTDecompressionSession) -> OSStatus {
            (output.buffer, output.status) = (nil, noErr)
            var info = VTDecodeInfoFlags()
            let status = VTDecompressionSessionDecodeFrame(
                session, sampleBuffer: sample, flags: [], frameRefcon: Unmanaged.passUnretained(output).toOpaque(), infoFlagsOut: &info)
            // the one shared box is filled before a synchronous decode returns; a decoder that went asynchronous anyway is
            // waited for, so the box holds this frame and not a later one
            if status == noErr, info.contains(.asynchronous) { VTDecompressionSessionWaitForAsynchronousFrames(session) }
            return status != noErr ? status : output.status
        }
        var status = decode(session)
        // B278: a session that went invalid (sleep and wake, a GPU reset) is made again, as at open, at most once per
        // `rebuildEvery`, and the frame tried again. When it cannot be made the old one stays and the creation error
        // (-12913 busy, -12906 no decoder) is what frames throw until a session is made, so the layer's status and the
        // decode log say why and do not flip between it and -12903.
        if status == kVTInvalidSessionErr {
            guard lastRebuild.map({ $0.duration(to: .now) >= .seconds(rebuildEvery) }) ?? true else {
                throw rebuildError ?? MovieError.decoder(status)
            }
            lastRebuild = .now
            let fresh: (VTDecompressionSession, Bool)
            do { fresh = try Self.makeSession(description, codec: info.codec) } catch {
                rebuildError = error
                throw error
            }
            rebuildError = nil
            VTDecompressionSessionInvalidate(session)
            self.session = fresh.0
            softwareDecoder = fresh.1
            surfaceTextures.removeAll()  // the old session's surfaces: their ids may come back for new ones
            sessionRebuilds += 1
            if let held = rebuildLines.take(every: 10) {
                logger?.warning("decoder session made again", metadata: ["file": "\(url.lastPathComponent)", "after": "\(status)", "linesHeldBack": "\(held)"])
                if fresh.1 { logger?.warning("software ProRes decoder: the hardware one refused this frame size (B5)", metadata: ["file": "\(url.lastPathComponent)", "size": "\(info.width)x\(info.height)"]) }
            }
            status = decode(fresh.0)
        }
        guard status == noErr, let buffer = output.buffer else { throw MovieError.decoder(status) }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        let surface = CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
        slot.pixelBuffer = buffer
        let planes = CVPixelBufferGetPlaneCount(buffer)
        switch (format, planes) {
        case (kCVPixelFormatType_422YpCbCr16, _), (kCVPixelFormatType_4444AYpCbCr16, _):
            kind = format == kCVPixelFormatType_422YpCbCr16 ? .v216 : .y416
            guard let surface else { throw MovieError.unexpectedPixelFormat(format) }
            let id = IOSurfaceGetID(surface)
            if let cached = surfaceTextures[id] {
                slot.texture0 = cached.0
            } else {
                let width = kind == .v216 ? info.width / 2 : info.width
                let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Unorm, width: width, height: info.height, mipmapped: false)
                descriptor.usage = .shaderRead
                descriptor.storageMode = .shared
                guard let texture = device.makeTexture(descriptor: descriptor, iosurface: surface, plane: 0) else {
                    throw MovieError.unexpectedPixelFormat(format)
                }
                if surfaceTextures.count >= surfaceTextureLimit { surfaceTextures.removeAll(keepingCapacity: true) }  // B297
                surfaceTextures[id] = (texture, nil)
                slot.texture0 = texture
            }
        case (_, 2), (_, 3):
            // Bi-planar YCbCr (sv22/sv44 and their lossless-compressed '&' variants): the texture cache
            // wraps each plane without a copy; chroma subsampling is irrelevant with normalized sampling.
            kind = planes == 3 ? .planarYCbCrA : .planarYCbCr
            guard let textureCache else { throw MovieError.unexpectedPixelFormat(format) }
            let sixteenBit = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) >= CVPixelBufferGetWidthOfPlane(buffer, 0) * 2
            var y: CVMetalTexture?, cbcr: CVMetalTexture?, alpha: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, sixteenBit ? .r16Unorm : .r8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 0), CVPixelBufferGetHeightOfPlane(buffer, 0), 0, &y)
            CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, sixteenBit ? .rg16Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 1), CVPixelBufferGetHeightOfPlane(buffer, 1), 1, &cbcr)
            if planes == 3 {
                CVMetalTextureCacheCreateTextureFromImage(nil, textureCache, buffer, nil, sixteenBit ? .r16Unorm : .r8Unorm, CVPixelBufferGetWidthOfPlane(buffer, 2), CVPixelBufferGetHeightOfPlane(buffer, 2), 2, &alpha)
            }
            guard let y, let cbcr, let t0 = CVMetalTextureGetTexture(y), let t1 = CVMetalTextureGetTexture(cbcr) else {
                throw MovieError.unexpectedPixelFormat(format)
            }
            slot.texture0 = t0
            slot.texture1 = t1
            slot.texture2 = alpha.flatMap(CVMetalTextureGetTexture)
            slot.metalTextures = (y, cbcr, alpha)
        default:
            throw MovieError.unexpectedPixelFormat(format)
        }
    }

    // MARK: HAP

    private static let decodeCallback: HapDecodeCallback = { function, context, count, _ in
        guard let function else { return }
        if count <= 1 {
            for i in 0..<count { function(context, i) }
        } else {
            nonisolated(unsafe) let context = context  // hap.c's chunk table, which outlives the concurrent pass
            DispatchQueue.concurrentPerform(iterations: Int(count)) { function(context, UInt32($0)) }
        }
    }

    /// Tests: always go through the staging copy (the contiguous block buffer path must give the same texture).
    var forceHAPStaging = false
    /// Frames decoded straight from the block buffer, without the staging copy (tests).
    private(set) var hapInPlaceFrames = 0

    private func decodeHAP(_ sample: CMSampleBuffer, into slot: DecodedFrame) throws {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { throw MovieError.noSample }
        let length = CMBlockBufferGetDataLength(block)
        // a contiguous block buffer (the normal case for a .mov sample) is decoded in place; otherwise copy it out
        var contiguousLength = 0
        var pointer: UnsafeMutablePointer<CChar>?
        let direct = CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: &contiguousLength, totalLengthOut: nil, dataPointerOut: &pointer)
        if !forceHAPStaging, direct == noErr, contiguousLength == length, let pointer {
            try decodeHAP(UnsafeRawPointer(pointer), length: length, into: slot)
            hapInPlaceFrames += 1
            return
        }
        if hapStaging.count < length { hapStaging = [UInt8](repeating: 0, count: length) }
        let copyStatus = hapStaging.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: $0.baseAddress!) }
        guard copyStatus == noErr else { throw MovieError.decoder(copyStatus) }
        try hapStaging.withUnsafeBytes { try decodeHAP($0.baseAddress!, length: length, into: slot) }
    }

    private func decodeHAP(_ input: UnsafeRawPointer, length: Int, into slot: DecodedFrame) throws {
        var textureCount: UInt32 = 0
        let countResult = HapGetFrameTextureCount(input, UInt(length), &textureCount)
        guard countResult == HapResult_No_Error.rawValue else { throw HAPError.decode(countResult) }
        for index in 0..<Int(textureCount) {
            var used: UInt = 0
            var format: UInt32 = 0
            let result: UInt32 = hapOutput.withUnsafeMutableBytes { output in
                HapDecode(input, UInt(length), UInt32(index), Self.decodeCallback, nil, output.baseAddress!, UInt(output.count), &used, &format)
            }
            guard result == HapResult_No_Error.rawValue else { throw HAPError.decode(result) }
            let pool = index == 0 ? hapTextures0 : hapTextures1
            guard slot.poolIndex < pool.count else { throw HAPError.unsupportedTexture(format) }
            let texture = pool[slot.poolIndex]
            // the texture the track promised: another block size would make Metal read a different number of bytes
            let blockBytes: Int
            switch (format, texture.pixelFormat) {
            case (UInt32(HapTextureFormat_RGB_DXT1.rawValue), .bc1_rgba), (UInt32(HapTextureFormat_A_RGTC1.rawValue), .bc4_rUnorm): blockBytes = 8
            case (UInt32(HapTextureFormat_RGBA_DXT5.rawValue), .bc3_rgba), (UInt32(HapTextureFormat_YCoCg_DXT5.rawValue), .bc3_rgba),
                (UInt32(HapTextureFormat_RGBA_BPTC_UNORM.rawValue), .bc7_rgbaUnorm):
                blockBytes = 16
            default: throw HAPError.unsupportedTexture(format)
            }
            // B295: a w x h texture is ceil(w/4) x ceil(h/4) blocks, and Metal reads all of them; a frame that decoded fewer
            // (encoded smaller than its track says) is refused rather than read past what HapDecode wrote. B362: so is one
            // that decoded more (encoded larger), which in the 8-byte formats fits `hapOutput` and would draw sheared
            let bytesPerRow = (info.width + 3) / 4 * blockBytes
            let needed = bytesPerRow * ((info.height + 3) / 4)
            guard Int(used) == needed else { throw HAPError.textureSize(Int(used), needed) }
            hapOutput.withUnsafeBytes {
                texture.replace(
                    region: MTLRegionMake2D(0, 0, info.width, info.height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: bytesPerRow)
            }
            if index == 0 { slot.texture0 = texture } else { slot.texture1 = texture }
        }
    }
}
