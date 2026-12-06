// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Metal
import Testing

@testable import FanousEngine

/// Folder 0 generators and an output's own test pattern, rendered through the real compositor. `FANOUS_DUMP_PATTERNS=DIR`
/// writes every image as PNG for review.
struct GeneratorTests {
    static let width = 960, height = 540

    /// One tick of a 960×540 canvas with `playback` on layer 1, read back through a plain full-region output.
    static func render(
        _ playback: LayerPlayback?, pattern: Int = 0, fitMode: FitMode = .stretch, context: MetalContext, ticks: Int = 1, compositor existing: Compositor? = nil
    ) throws -> (Compositor, [UInt8]) {
        let compositor: Compositor
        if let existing {
            compositor = existing
        } else {
            let parameters: TripleBuffer<ParameterSnapshotSlot>
            (compositor, parameters) = try makeCompositor(context, size: (width, height))
            compositor.setLayers([.playing(playback)])
            compositor.attachOffscreenOutput((width, height))
            var o = OutputConfig(id: 1)
            o.testPattern = pattern
            compositor.outputSet = OutputSet(plans: [try OutputCompiler(device: context.device).compile(o, index: 1, drawable: (width, height))])
            parameters.write { slot in
                slot.sequence = 1
                slot.layers[0].intensity = 1
                slot.layers[0].folder = UInt8(clamping: playback?.key.folder ?? 0)
                slot.layers[0].file = UInt8(clamping: playback?.key.file ?? 0)
                slot.layers[0].fitMode = fitMode
            }
        }
        var bgra: [UInt8] = []
        for i in 0..<ticks {
            compositor.tick(target: 3600 + Double(i) / 60, drawable: nil)
            bgra = compositor.readbackOutput().bgra
        }
        return (compositor, bgra)
    }

    static func dump(_ bgra: [UInt8], _ name: String) throws {
        guard let dir = ProcessInfo.processInfo.environment["FANOUS_DUMP_PATTERNS"] else { return }
        var rgba = bgra
        for i in stride(from: 0, to: rgba.count, by: 4) { rgba.swapAt(i, i + 2) }
        try writePNG(cgImage(rgba: rgba, width: width, height: height, alpha: .noneSkipLast), to: URL(fileURLWithPath: dir).appending(path: "\(name).png"))
    }

    /// Any colour byte above `threshold` (alpha is skipped: it is always 255).
    static func lit(_ bgra: [UInt8], above threshold: UInt8 = 40) -> Bool {
        stride(from: 0, to: bgra.count, by: 4).contains { bgra[$0] > threshold || bgra[$0 + 1] > threshold || bgra[$0 + 2] > threshold }
    }

    static func pixel(_ bgra: [UInt8], _ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = (y * width + x) * 4
        return (Int(bgra[i + 2]), Int(bgra[i + 1]), Int(bgra[i]))
    }

    @Test func everyGeneratorDrawsAndTheTestCardRedrawsEachFrame() throws {
        let context = try MetalContext()
        for (file, name) in Generators.names.sorted(by: { $0.key < $1.key }) {
            let generator = try #require(GeneratorSource(context: context, file: file, width: Self.width, height: Self.height))
            let (_, image) = try Self.render(LayerPlayback(key: MediaKey(folder: 0, file: file), live: generator), context: context, ticks: 2)
            #expect(Self.lit(image), "\(name) drew nothing")
            try Self.dump(image, "generator-\(file)-\(name.lowercased().replacingOccurrences(of: " ", with: "-"))")
        }
        // solid colour is white × the layer tint
        let solid = try #require(GeneratorSource(context: context, file: 100, width: Self.width, height: Self.height))
        let (_, white) = try Self.render(LayerPlayback(key: MediaKey(folder: 0, file: 100), live: solid), context: context)
        #expect(Self.pixel(white, 480, 270).r > 250 && Self.pixel(white, 480, 270).g > 250)
        // test card: the frame flag (top-left square) flips between consecutive ticks
        let card = try #require(GeneratorSource(context: context, file: 110, width: Self.width, height: Self.height))
        let (compositor, first) = try Self.render(LayerPlayback(key: MediaKey(folder: 0, file: 110), live: card), context: context)
        let (_, second) = try Self.render(nil, context: context, compositor: compositor)
        let flag = (x: Int(Double(Self.height) * 0.09), y: Int(Double(Self.height) * 0.09))
        #expect(Self.pixel(first, flag.x, flag.y).g != Self.pixel(second, flag.x, flag.y).g, "frame flag did not alternate")
    }

    @Test func timeDigitsAreLaidOutAsHoursMinutesSecondsFrames() {
        var u = GeneratorUniforms()
        u.putTime(h: 12, m: 34, s: 56, f: 7, at: 0)
        #expect([u.d0, u.d1, u.d2] == [SIMD4(1, 2, 10, 3), SIMD4(4, 10, 5, 6), SIMD4(10, 0, 7, 11)])
        var clock = GeneratorUniforms()
        clock.putTime(h: 9, m: 5, s: 0, f: -1, at: 0)
        #expect([clock.d0, clock.d1, clock.d2] == [SIMD4(0, 9, 10, 0), SIMD4(5, 10, 0, 0), SIMD4(11, 11, 11, 11)])
    }

    /// B112: a generator's draw allocates only the Metal encoder's own on the compositor thread, in an optimised build:
    /// 2 as the first encoder of a command buffer, 3 after another one (DESIGN §4.6). Its render pass descriptor (4) and
    /// encoder label (1) are made once per generator: 7 and 8 when they were made per draw. Filling in the time digits
    /// allocates nothing (the clock's array of parts did, B112). The test card (110) and the clock (112) are measured.
    /// A ratchet: fewer (or a hook that sees nothing) fails too, so the numbers here are updated with the change.
    @Test(.mallocCounter)
    func mallocCounterGeneratorEncodeReusesItsRenderPass() throws {
        try requireMallocCounter()
        let context = try MetalContext()
        for file in [110, 112] {
            let generator = try #require(GeneratorSource(context: context, file: file, width: 64, height: 64))
            let other = try #require(GeneratorSource(context: context, file: 100, width: 64, height: 64))
            var uniforms = GeneratorUniforms()
            var digits = 0, first = 0, further = 0
            for _ in 0..<20 {  // warm-up: Metal's caches
                digits = MallocCounter.count {
                    uniforms.putTime(h: 12, m: 34, s: 56, f: 7, at: 0)
                    uniforms.putTime(h: 12, m: 34, s: 56, f: -1, at: 0)
                }
                let commandBuffer = try #require(context.queue.makeCommandBuffer())
                first = MallocCounter.count { generator.encode(into: commandBuffer, uniforms: uniforms) }
                commandBuffer.commit()
                let second = try #require(context.queue.makeCommandBuffer())
                other.encode(into: second, uniforms: uniforms)
                further = MallocCounter.count { generator.encode(into: second, uniforms: uniforms) }
                second.commit()
                second.waitUntilCompleted()
            }
            #if !DEBUG
                #expect(digits == 0, "time digits: \(digits) allocations on the calling thread")
                #expect(first == 2, "generator \(file), first encoder: \(first) allocations on the calling thread")
                #expect(further == 3, "generator \(file), further encoder: \(further) allocations on the calling thread")
            #endif
            print("generator \(file) draw: \(first) allocations as the first encoder, \(further) as a further one")
        }
    }

    /// An output's own test pattern (the plan's, not the Master's) is drawn: output ID, a large "1" through the centre of
    /// output 1, on its colour. GoldenTests draws every pattern through the plain output pass (the Master's pattern and a
    /// plan's own resolve to one `pattern` in `OutputRenderer`).
    @Test func outputIDPatternRenders() throws {
        let context = try MetalContext()
        let (_, id) = try Self.render(nil, pattern: TestPattern.outputID.rawValue, context: context)
        #expect(Self.pixel(id, 480, 270).r > 240 && Self.pixel(id, 480, 270).g > 240, "\(Self.pixel(id, 480, 270))")
        #expect(Self.pixel(id, 300, 270).r < 200, "background is the output colour, not white")
    }
}

/// B332: the generators' clock, arithmetic only (on the `--hosted` list, unlike the GPU suite above).
struct GeneratorClockTests {
    /// 60 fps steps stay even after hours: every step between 16.6 and 16.8 ms, also across the wrap (9.2 h + 59 s steps
    /// over a multiple of 60 s). Wrapped at a day it stepped by 3.9 ms grains after 9.1 h (15.6 or 19.5 ms), and the test
    /// card's motion bar juddered.
    @Test func generatorClockStepsEvenlyAfterHours() {
        for start: Double in [0, 9.2 * 3600, 9.2 * 3600 + 59, 20 * 3600] {
            for i in 0..<120 {
                let (a, b) = (start + Double(i) / 60, start + Double(i + 1) / 60)
                var step = Double(Compositor.generatorTime(b)) - Double(Compositor.generatorTime(a))
                if step < 0 { step += Compositor.generatorTimeWrap }  // across the wrap
                #expect(abs(step - 1.0 / 60) < 0.0001, "at \(a) s: a step of \(step * 1000) ms")
            }
        }
    }

    /// Every use of `g.time` in the generator shader is one whose period divides the wrap: the colour sweep (`* 0.05`,
    /// 20 s) and the test card's bar (`fract`, 1 s). A new use fails here until its period is checked against the wrap.
    @Test func theWrapIsAWholeNumberOfEveryShaderPeriod() {
        let uses = ShaderSource.metal.components(separatedBy: "\n").filter { $0.contains("g.time") }
        let periods: [(expression: String, seconds: Double)] = [("g.time * 0.05", 20), ("fract(g.time)", 1)]
        #expect(uses.count == periods.count, "\(uses)")
        for line in uses { #expect(periods.contains { line.contains($0.expression) }, "unchecked use of g.time: \(line)") }
        for period in periods {
            let cycles = Compositor.generatorTimeWrap / period.seconds
            #expect(cycles == cycles.rounded(), "\(period.expression): \(cycles) cycles per wrap")
        }
    }
}
