// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Synchronization
import Testing

@testable import FanousEngine

/// The seconds-to-microseconds conversion of the frame metrics (B263): a command buffer that never started reports GPU
/// start 0, so end − start is the host uptime; past 4295 s the plain `UInt32` conversion trapped the render thread.
struct MetricsMicrosTests {
    @Test func clampsEveryDifferenceIntoUInt32() {
        #expect(Compositor.micros(5000 - 0) == 4_000_000_000)  // GPU start 0, end 5000 s of uptime
        #expect(Compositor.micros(.infinity) == 4_000_000_000)
        #expect(Compositor.micros(-0.002) == 0)
        #expect(Compositor.micros(-.infinity) == 0)
        #expect(Compositor.micros(.nan) == 0)  // not the ceiling: one NaN would hold the maximum at 4000 s for the whole window
        #expect(Compositor.micros(0.0042) == 4200)
    }
}

/// B331: the render thread writes the frame ring while the ingest queue, the live document and `/metrics` read it.
struct MetricsRingTests {
    final class Reader: @unchecked Sendable {
        let stop = Atomic<Bool>(false)
        let reads = Atomic<Int>(0)
        let done = DispatchSemaphore(value: 0)
    }

    /// Every field of record `i` derives from `i`, so a record put together from two writes shows.
    static func record(_ i: Int) -> FrameRecord {
        var record = FrameRecord()
        record.target = Double(i)
        record.cpuMicros = UInt32(i)
        record.dmxToPhotonMicros = UInt32(i)
        record.missed = UInt16(truncatingIfNeeded: i)
        record.textureMisses = UInt16(truncatingIfNeeded: i)
        record.staleFrames = UInt16(truncatingIfNeeded: i)
        record.idle = i % 2 == 1
        return record
    }

    /// A reader beside a writer that laps a small ring many times over: each copy is in write order, oldest first, and
    /// each record in it is one whole write (patched or not). Under `--sanitize=thread` it also shows the race.
    @Test func aReaderBesideTheWriterGetsWholeRecordsInOrder() {
        let ring = MetricsRing(capacity: 64)
        let reader = Reader()
        let bad = Mutex<[String]>([])
        Thread.detachNewThread {
            while !reader.stop.load(ordering: .relaxed) {
                let copy = ring.recent(seconds: 1e9, now: 1e9)
                var previous = -1.0
                for r in copy {
                    let i = Int(r.target)
                    let whole = r.cpuMicros == UInt32(i) && r.dmxToPhotonMicros == UInt32(i) && r.missed == UInt16(truncatingIfNeeded: i)
                        && r.textureMisses == UInt16(truncatingIfNeeded: i) && r.staleFrames == UInt16(truncatingIfNeeded: i) && r.idle == (i % 2 == 1)
                        && (!r.complete || (r.gpuMicros == UInt32(i) && r.late == (i % 3 == 0)))
                    if !whole || r.target <= previous {
                        bad.withLock { if $0.count < 5 { $0.append("\(r) after \(previous)") } }
                    }
                    previous = r.target
                }
                reader.reads.wrappingAdd(1, ordering: .relaxed)
            }
            reader.done.signal()
        }
        var i = 1
        while i < 2_000_000 || reader.reads.load(ordering: .relaxed) < 1000 {
            let slot = ring.write(Self.record(i))
            if i > 2 { ring.complete(slot: (slot + 62) % 64, gpuMicros: UInt32(i - 2), late: (i - 2) % 3 == 0) }  // two ticks later
            i += 1
        }
        reader.stop.store(true, ordering: .relaxed)
        reader.done.wait()
        #expect(bad.withLock { $0 }.isEmpty, "\(bad.withLock { $0 })")
    }

    /// A reader copying the ring all the time: the writing thread allocates nothing (no copy of the ring).
    @Test(.mallocCounter)
    func mallocCounterWritesBesideAReaderAllocateNothing() throws {
        try requireMallocCounter()
        let ring = MetricsRing()
        let reader = Reader()
        Thread.detachNewThread {
            while !reader.stop.load(ordering: .relaxed) {
                _ = ring.recent(seconds: 1e9, now: 1e9)
                reader.reads.wrappingAdd(1, ordering: .relaxed)
            }
            reader.done.signal()
        }
        defer {
            reader.stop.store(true, ordering: .relaxed)
            reader.done.wait()
        }
        while reader.reads.load(ordering: .relaxed) == 0 {}
        var record = FrameRecord()
        let before = reader.reads.load(ordering: .relaxed)
        let mallocs = MallocCounter.count {
            var i = 0
            while i < 200_000 {
                record.target = Double(i)
                let slot = ring.write(record)
                ring.complete(slot: slot, gpuMicros: 1, late: false)
                i += 1
            }
        }
        let reads = reader.reads.load(ordering: .relaxed) - before
        print("B331: 200000 writes beside \(reads) reads: \(mallocs) allocations on the writing thread")
        #expect(reads > 0)
        #expect(mallocs == 0, "\(mallocs) allocations on the writing thread")
    }
}
