// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Metal
import Testing

@testable import FanousEngine

@Suite(.cleansTempFiles)
struct MovieSourceSmallFrameTests {
    /// B5: a 64×48 ProRes opens and decodes. The hardware decoder refuses that size at session creation (−12910 on an M1 Pro;
    /// 128×96, 160×64, 256×64 and 320×16 too, while 144×96 and 320×48 pass, so there is no size rule), the software decoder
    /// takes it; before the fallback the open threw `MovieError.decoder(-12910)`.
    @Test func tinyProResOpensAndDecodes() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let url = try tempDir("fanous-tiny").appending(path: "tiny.mov")
        try await writePatternMovie(to: url, size: (64, 48), fps: 25, frames: 3, codec: .proRes422)
        let source = try await MovieSource.open(url: url, device: device, poolSize: 2)
        #expect(source.info.width == 64 && source.info.height == 48 && source.info.frameCount == 3)
        let slot = DecodedFrame(poolIndex: 0)
        try source.decode(frame: 0, into: slot)
        #expect(slot.texture0 != nil)  // a decoded plane (v216 on the software decoder here)
    }

    /// B149: a still of a packed 4:2:2 frame (two pixels per texel, as `.v216` or `.yuy2`) is as wide as the picture, not
    /// as its texture: the still took the texture's width, 128 for a 256-pixel frame. No decoder involved.
    @Test(arguments: [SourcePixelKind.v216, .yuy2]) func aPackedStillIsAsWideAsItsPicture(kind: SourcePixelKind) throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let frame = DecodedFrame(poolIndex: 0)
        frame.texture0 = try MovieSource.makeTexture(device, .rgba16Unorm, 128, 64)
        frame.kind = kind
        let still = LayerPlayback(key: MediaKey(folder: 1, file: 1), still: frame)
        #expect(still.width == 256 && still.height == 64, "\(kind): \(still.width)x\(still.height)")
    }

    /// B149: the thumbnail of a packed 4:2:2 frame (v216 from the software decoder, at 256x64) fills its 320x80 canvas.
    /// The still took its width from the texture, which holds two pixels per texel, so the picture was drawn 160 px wide
    /// between black bars (columns 0-79 and 240-319 black).
    @Test func aPackedThumbnailFillsItsWidth() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let directory = try tempDir("fanous-tiny")
        let url = directory.appending(path: "packed.mov")
        try await writePatternMovie(to: url, size: (256, 64), fps: 25, frames: 3, codec: .proRes422)
        let slot = DecodedFrame(poolIndex: 0)
        try await MovieSource.open(url: url, device: device, poolSize: 1).decode(frame: 1, into: slot)
        // the software decoder's packed output at this size (B5, M1 Pro); another chip's hardware decoder may take the size
        guard slot.kind == .v216 else {
            print("aPackedThumbnailFillsItsWidth skipped: 256x64 decoded as \(slot.kind), not v216")
            return
        }
        var metadata = MediaMetadata()
        (metadata.width, metadata.height) = (256, 64)
        let thumbnails = Thumbnailer(context: try MetalContext(), directory: directory.appending(path: "thumbs"), logger: testLogger)
        let name = try #require(thumbnails.make(for: url, metadata: metadata, kind: .movie))
        let pixels = try #require(GoldenTests.readPNG(directory.appending(path: "thumbs").appending(path: name)))
        let width = Thumbnailer.width, row = pixels.count / 4 / width - 3  // below the pattern's frame-number bits: blue 128
        let blue = [0, 40, 279, width - 1].map { pixels[(row * width + $0) * 4 + 2] }
        #expect(blue.allSatisfy { $0 > 60 }, "blue across the width, not black bars: \(blue)")
    }
}
