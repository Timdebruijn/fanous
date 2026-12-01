// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Metal
import Testing

@testable import FanousEngine

/// HAP frames are decoded straight from the sample's block buffer; the staging-copy fallback must give the same texture.
@Suite(.cleansTempFiles) struct HAPDecodeTests {
    @Test func decodingInPlaceMatchesTheStagingCopy() async throws {
        let directory = try tempDir("fanous-ingest-tests")
        let url = directory.appending(path: "clip.mov")
        try await writePatternMovie(to: url, size: (320, 176), fps: 10, frames: 4, codec: .hap(.hap))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let source = try await MovieSource.open(url: url, device: device, poolSize: 2)
        let direct = DecodedFrame(poolIndex: 0), staged = DecodedFrame(poolIndex: 1)
        try source.decode(frame: 2, into: direct)
        #expect(source.hapInPlaceFrames == 1, "the contiguous block buffer was decoded without a copy")
        source.forceHAPStaging = true
        try source.decode(frame: 2, into: staged)
        #expect(source.hapInPlaceFrames == 1, "the staged decode took the copy")
        let a = try #require(direct.texture0), b = try #require(staged.texture0)
        #expect(source.info.codecName == "Hap1")
        #expect(a.bytes() == b.bytes(), "same decoded texture either way")
        #expect(try patternBarX(direct, size: (320, 176)) == 16, "and it is frame 2: its bar at x = 16")
    }

    /// B310: allocations on the decode thread per decoded frame, ProRes 422 HQ and HAP at 640x360, in steady state (frames
    /// decoded in order into two alternating slots, as a layer's ring does). Measured on an M1 Pro, macOS 27.2, release:
    /// ProRes 52.3 (56.3 before B310), HAP 15.0 (17.0). What is left is inside Apple's and hap.c's calls:
    /// `AVSampleBufferGenerator.makeSampleBuffer` 10–11, `VTDecompressionSessionDecodeFrame` 29, the two
    /// `CVMetalTextureCacheCreateTextureFromImage` wrappers 12, `HapDecode` 5 (hap.c's chunk table and our chunk
    /// callback's `concurrentPerform`, `MovieSource.decodeCallback`). Those move with the OS, so the counts are printed (`scripts/check-mallocs.sh`, name prefix),
    /// not asserted; the frames are checked.
    @Test(.mallocCounter)
    func mallocCounterDecodePerFrame() async throws {
        try requireMallocCounter()
        let device = try #require(MTLCreateSystemDefaultDevice())
        for codec in [MovieWriter.Codec.proRes422HQ, .hap(.hap)] {
            let url = try tempDir("fanous-decode-allocations").appending(path: "clip.mov")
            try await writePatternMovie(to: url, size: (640, 360), fps: 30, frames: 60, codec: codec)
            let source = try await MovieSource.open(url: url, device: device, poolSize: 2)
            let slots = [DecodedFrame(poolIndex: 0), DecodedFrame(poolIndex: 1)]
            for i in 0..<20 { try source.decode(frame: i, into: slots[i % 2]) }
            var failure: (any Error)?
            let allocations = MallocCounter.count {
                var i = 20
                while i < 60 {
                    do { try source.decode(frame: i, into: slots[i % 2]) } catch { failure = error }
                    i += 1
                }
            }
            #expect(failure == nil)
            // the request made once per cursor follows the cursor: forward and back, then after a step past the end, which
            // clamps and rebuilds the cursor (and so the request) from the start
            for index in [21, 22, 59, 5, 0, 37] {
                try source.decode(frame: index, into: slots[0])
                #expect(try patternBarX(slots[0], size: (640, 360)) == index * 8, "\(codec.name) frame \(index)")
            }
            try? source.decode(frame: 60, into: slots[0])
            for index in [5, 37] {
                try source.decode(frame: index, into: slots[0])
                #expect(try patternBarX(slots[0], size: (640, 360)) == index * 8, "\(codec.name) frame \(index) after the rebuild")
            }
            print("decode \(codec.name): \(Double(allocations) / 40) allocations per frame on the decode thread")
        }
    }
}
