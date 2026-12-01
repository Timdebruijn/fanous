// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import CoreVideo
import Foundation
import IOSurface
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

    /// B297: the texture cache for packed decoder output (v216, y416) is bounded. The decoder's pool kept `poolSize`
    /// surfaces in use (9 at a ring of 8, across pauses up to 15 s), so the cache stayed there; here the frames are kept
    /// past their slot, which makes the pool hand out a new surface per frame, and the cache grew by one per frame (27 for
    /// 27 frames at a pool of 3).
    @Test func thePackedSurfaceCacheIsBounded() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let url = try tempDir("fanous-tiny").appending(path: "surfaces.mov")
        try await writePatternMovie(to: url, size: (256, 64), fps: 25, frames: 30, codec: .proRes4444)
        let source = try await MovieSource.open(url: url, device: device, poolSize: 3)
        let slot = DecodedFrame(poolIndex: 0)
        var kept: [CVPixelBuffer] = []
        for frame in 0..<27 {
            try source.decode(frame: frame, into: slot)
            try #require(slot.kind == .y416 || slot.kind == .v216, "packed output: \(slot.kind)")
            kept.append(try #require(slot.pixelBuffer))
        }
        #expect(Set(kept.map { IOSurfaceGetID(CVPixelBufferGetIOSurface($0)!.takeUnretainedValue()) }).count == 27, "a surface per frame")
        #expect(source.surfaceTextureCount <= 6, "at most twice the pool: \(source.surfaceTextureCount)")
    }
}
