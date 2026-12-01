// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Synchronization

/// One compositor tick. Written on the render thread, GPU fields patched by a later
/// tick once its command buffer finished (B105); readers copy.
public struct FrameRecord: Sendable {
    public var target: Double = 0  // target presentation time (host seconds)
    public var cpuMicros: UInt32 = 0
    public var gpuMicros: UInt32 = 0
    public var late = false
    public var missed: UInt16 = 0  // display-link ticks skipped before this one
    public var textureMisses: UInt16 = 0  // layers that had no decoded frame ready
    /// Movie pictures queued with a frame other than the one their clock asked for (B371): one per playback per tick,
    /// also on an idle tick and for a layer without a canvas.
    public var staleFrames: UInt16 = 0
    public var dmxToPhotonMicros: UInt32 = 0  // 0 = no new DMX this tick
    public var complete = false
    /// No GPU work was encoded because nothing consumed the canvas; not a drop.
    public var idle = false
}

public struct MetricsSummary: Sendable, CustomStringConvertible {
    public var frames = 0
    public var missed = 0
    public var late = 0
    public var textureMisses = 0
    public var staleFrames = 0
    public var idle = 0
    public var cpuP50 = 0.0, cpuP99 = 0.0, cpuMax = 0.0
    public var gpuP50 = 0.0, gpuP99 = 0.0, gpuMax = 0.0
    public var dmxP50 = 0.0, dmxP99 = 0.0, dmxSamples = 0
    public var seconds = 0.0

    public var description: String {
        String(
            format: "frames %d  missed %d  late %d  textureMisses %d  staleFrames %d | cpu ms p50 %.2f p99 %.2f max %.2f | gpu ms p50 %.2f p99 %.2f max %.2f | dmx→photon ms p50 %.1f p99 %.1f (n=%d) | %.1f s",
            frames, missed, late, textureMisses, staleFrames, cpuP50, cpuP99, cpuMax, gpuP50, gpuP99, gpuMax, dmxP50, dmxP99, dmxSamples, seconds)
    }
}

/// Consecutive ticks that each queued at least one stale picture (B391).
public struct StaleRun: Sendable, Codable, Equatable {
    public var start: Double  // target time of the first tick (host seconds)
    public var ticks: Int
    public var frames: Int  // `FrameRecord.staleFrames` summed over the run

    public init(start: Double, ticks: Int, frames: Int) { (self.start, self.ticks, self.frames) = (start, ticks, frames) }
}

public final class MetricsRing: @unchecked Sendable {
    public let capacity: Int
    /// Four atomic words per record (B331): the render thread stores them and readers load them, so a reader never races
    /// the tick (an `Array` property written on the render thread and read by `recent()` was a data race, ThreadSanitizer
    /// measured) and nothing is copied or allocated on either side. Words 0–2 are stored once per record; word 3 (GPU
    /// time, late, complete) is patched by `complete` in one store, so a reader sees it whole, before or after.
    private let words: UnsafeMutablePointer<Atomic<UInt64>>
    /// Records written so far: stored (releasing) after the record's words, loaded (acquiring) before a reader reads them.
    private let written = Atomic<Int>(0)

    /// Since start, for soak tests (`/metrics`): frames presented, display-link ticks missed, late presents.
    public let totalFrames = Atomic<Int>(0)
    public let totalMissed = Atomic<Int>(0)
    public let totalLate = Atomic<Int>(0)
    /// Since start: `FrameRecord.staleFrames` summed (B371).
    public let totalStaleFrames = Atomic<Int>(0)

    public init(capacity: Int = 16_384) {
        self.capacity = capacity
        words = .allocate(capacity: capacity * 4)
        for i in 0..<capacity * 4 { (words + i).initialize(to: Atomic(0)) }  // all zero: `FrameRecord()`
    }

    deinit {
        words.deinitialize(count: capacity * 4)
        words.deallocate()
    }

    private static func gpuWord(_ gpuMicros: UInt32, late: Bool, complete: Bool) -> UInt64 {
        UInt64(gpuMicros) | (late ? 1 << 32 : 0) | (complete ? 1 << 33 : 0)
    }

    /// Render thread only (one writer): stores the record, returns its slot for later GPU patching.
    public func write(_ record: FrameRecord) -> Int {
        let index = written.load(ordering: .relaxed)
        let slot = index % capacity
        // a reader that loads any word below sees `written` at `index` or later after its acquiring fence, so it knows
        // the record it overwrites (index − capacity) may be torn
        atomicMemoryFence(ordering: .releasing)
        let w = words + slot * 4
        w[0].store(record.target.bitPattern, ordering: .relaxed)
        w[1].store(UInt64(record.cpuMicros) | UInt64(record.dmxToPhotonMicros) << 32, ordering: .relaxed)
        w[2].store(
            UInt64(record.missed) | UInt64(record.textureMisses) << 16 | UInt64(record.staleFrames) << 32 | (record.idle ? 1 << 48 : 0),
            ordering: .relaxed)
        w[3].store(Self.gpuWord(record.gpuMicros, late: record.late, complete: record.complete), ordering: .relaxed)
        written.store(index + 1, ordering: .releasing)
        totalFrames.wrappingAdd(1, ordering: .relaxed)
        if record.missed > 0 { totalMissed.wrappingAdd(Int(record.missed), ordering: .relaxed) }
        if record.staleFrames > 0 { totalStaleFrames.wrappingAdd(Int(record.staleFrames), ordering: .relaxed) }
        return slot
    }

    /// Render thread, a few ticks after `write`: fills in GPU timing.
    public func complete(slot: Int, gpuMicros: UInt32, late: Bool) {
        words[slot * 4 + 3].store(Self.gpuWord(gpuMicros, late: late, complete: true), ordering: .relaxed)
        if late { totalLate.wrappingAdd(1, ordering: .relaxed) }
    }

    /// Records written in the last `seconds` (by target time), oldest first. Without the record the writer may be
    /// overwriting meanwhile (B331): the oldest of a full ring, and every record it lapped during a slow copy.
    public func recent(seconds: Double, now: Double) -> [FrameRecord] {
        let end = written.load(ordering: .acquiring)
        let start = max(0, end - capacity)
        var out: [FrameRecord] = []
        out.reserveCapacity(end - start)
        for i in start..<end {
            let w = words + (i % capacity) * 4
            let (w1, w2, w3) = (w[1].load(ordering: .relaxed), w[2].load(ordering: .relaxed), w[3].load(ordering: .relaxed))
            var r = FrameRecord()
            r.target = Double(bitPattern: w[0].load(ordering: .relaxed))
            r.cpuMicros = UInt32(truncatingIfNeeded: w1)
            r.dmxToPhotonMicros = UInt32(truncatingIfNeeded: w1 >> 32)
            r.missed = UInt16(truncatingIfNeeded: w2)
            r.textureMisses = UInt16(truncatingIfNeeded: w2 >> 16)
            r.staleFrames = UInt16(truncatingIfNeeded: w2 >> 32)
            r.idle = w2 & (1 << 48) != 0
            r.gpuMicros = UInt32(truncatingIfNeeded: w3)
            r.late = w3 & (1 << 32) != 0
            r.complete = w3 & (1 << 33) != 0
            out.append(r)
        }
        atomicMemoryFence(ordering: .acquiring)
        // record k overwrites record k − capacity, and every k whose words the copy may have seen is at most `written` now
        let overwritten = written.load(ordering: .relaxed) - capacity + 1 - start
        if overwritten > 0 { out.removeFirst(min(overwritten, out.count)) }
        out.removeAll { $0.target < now - seconds }
        return out
    }

    public func summary(seconds: Double, now: Double) -> MetricsSummary {
        let frames = recent(seconds: seconds, now: now)
        var s = MetricsSummary()
        s.frames = frames.count
        s.missed = frames.reduce(0) { $0 + Int($1.missed) }
        s.late = frames.filter(\.late).count
        s.idle = frames.filter(\.idle).count
        s.textureMisses = frames.reduce(0) { $0 + Int($1.textureMisses) }
        s.staleFrames = frames.reduce(0) { $0 + Int($1.staleFrames) }
        func percentiles(_ values: [Double]) -> (Double, Double, Double) {
            guard !values.isEmpty else { return (0, 0, 0) }
            let sorted = values.sorted()
            return (sorted[sorted.count / 2], sorted[Int(Double(sorted.count - 1) * 0.99)], sorted.last!)
        }
        (s.cpuP50, s.cpuP99, s.cpuMax) = percentiles(frames.map { Double($0.cpuMicros) / 1000 })
        (s.gpuP50, s.gpuP99, s.gpuMax) = percentiles(frames.filter(\.complete).map { Double($0.gpuMicros) / 1000 })
        let dmx = frames.filter { $0.dmxToPhotonMicros > 0 }.map { Double($0.dmxToPhotonMicros) / 1000 }
        (s.dmxP50, s.dmxP99, _) = percentiles(dmx)
        s.dmxSamples = dmx.count
        if let first = frames.first, let last = frames.last { s.seconds = last.target - first.target }
        return s
    }

    /// The runs of stale ticks in the last `seconds`, oldest first (B391): when stale pictures were drawn and for how
    /// long on end. A run counts ticks on which any layer was stale, so which layer it was comes from the layers' own
    /// counters, not from here. A skipped tick (`missed`) ends a run. Reader side.
    public func staleRuns(seconds: Double, now: Double) -> [StaleRun] {
        var runs: [StaleRun] = []
        var open = false
        for record in recent(seconds: seconds, now: now) {
            guard record.staleFrames > 0 else { open = false; continue }
            if open, record.missed == 0 {
                runs[runs.count - 1].ticks += 1
                runs[runs.count - 1].frames += Int(record.staleFrames)
            } else {
                runs.append(StaleRun(start: record.target, ticks: 1, frames: Int(record.staleFrames)))
                open = true
            }
        }
        return runs
    }
}
