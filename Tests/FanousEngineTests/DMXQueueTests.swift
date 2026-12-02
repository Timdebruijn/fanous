// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import QuartzCore
import Synchronization
import Testing

@testable import FanousEngine

/// B285: readers do not borrow the DMX queue (ADR-0002) for work that grows with the patch.
struct DMXQueueTests {
    /// The engine limits: 32 layers, 8 outputs (and their Keystone fixtures), every universe received and every
    /// parameter holding a UI value that wins (latest wins), so the live snapshot formats the most it can.
    static func full(layers: Int = ParameterSnapshotSlot.maxLayers, ui: Bool = true) -> DMXStore {
        let patch = Patch.standard(layers: layers, outputs: ParameterSnapshotSlot.maxOutputs)
        let fixtures = ProjectDocument.fixtures(layerCount: layers, outputs: Array(1...ParameterSnapshotSlot.maxOutputs))
        let store = DMXStore(patch: patch, fixtures: fixtures, logger: testLogger)
        store.setPolicy(.ltp)
        store.queue.sync {
            for universe in 0..<patch.universes.count {
                store.receive(artnet: ArtDmx(portAddress: UInt16(universe), data: (0..<512).map { UInt8($0 & 0xFF) }), from: "desk", at: 1)
            }
            for fixture in fixtures where ui {
                for spec in ChannelMap.specs(for: fixture.mode) { store.applyUI(fixture, spec.id, raw: 1, at: 1) }
            }
        }
        return store
    }

    static func median(_ runs: Int, _ body: () -> Void) -> Double {
        var times: [Double] = []
        for _ in 0..<runs {
            let started = CACurrentMediaTime()
            body()
            times.append(CACurrentMediaTime() - started)
        }
        return times.sorted()[runs / 2]
    }

    /// Prints what the readers cost at the limits (the PR body quotes it; numbers from an optimised build).
    @Test(.offPool) func printDMXQueueCosts() {
        let store = Self.full()
        let snapshot = Self.median(200) { _ = store.snapshot(at: 2) }
        let osc = Self.median(20) {
            store.queue.sync { for _ in 0..<4000 { store.apply(.setParameter(.layer(1), .layer(.intensity), raw: 100)) } }
        } / 4000
        let raw = Self.median(200) { _ = store.resolvedRaw() }
        // the part of a snapshot that holds the queue: up to the hook after the copy
        let copied = Mutex(0.0)
        store.whileFormatting = { copied.withLock { $0 = CACurrentMediaTime() } }
        var held: [Double] = []
        for _ in 0..<200 {
            let started = CACurrentMediaTime()
            _ = store.snapshot(at: 2)
            held.append(copied.withLock { $0 } - started)
        }
        print(
            String(
                format: "DMX queue costs at the limits: snapshot %.1f µs (%.1f µs of it on the queue), OSC setParameter %.2f µs each, resolvedRaw %.1f µs",
                snapshot * 1e6, held.sorted()[100] * 1e6, osc * 1e6, raw * 1e6))
    }

    /// B24: what the DMX part of the live document costs per 10 Hz tick (`Engine.publishLive`, then
    /// `StateStore.updateLive`): the snapshot, its JSON form through `JSONEncoder` (as before B24) and built directly
    /// (`LiveSnapshot.json`, what the tick does), and the diff against the previous document when nothing changed and
    /// when one value did. At 8 and 16 layers and at the limits (numbers from an optimised build). The `JSONEncoder` form
    /// only at 16 layers, console only, over 21 runs: one takes 40 to 110 ms and this suite runs on CI in a debug build.
    @Test(.offPool) func printLiveDocumentCosts() throws {
        for (layers, ui) in [(8, false), (16, false), (16, true), (ParameterSnapshotSlot.maxLayers, true)] {
            let store = Self.full(layers: layers, ui: ui)
            let snapshot = Self.median(200) { _ = store.snapshot(at: 2) }
            let first = store.snapshot(at: 2)
            let encode = layers == 16 && !ui ? String(format: "to JSON %.0f µs, ", Self.median(21) { _ = try? JSONValue(encoding: first) } * 1e6) : ""
            let direct = Self.median(200) { _ = first.json }
            let before = first.json, same = store.snapshot(at: 2).json
            let unchanged = Self.median(200) { _ = JSONPatch.diff(from: before, to: same) }
            store.queue.sync { store.applyUI(.layer(1), .layer(.intensity), raw: 2, at: 2) }
            let after = store.snapshot(at: 2).json
            let patch = JSONPatch.diff(from: before, to: after)
            let changed = Self.median(200) { _ = JSONPatch.diff(from: before, to: after) }
            let bytes = try JSONEncoder().encode(before).count
            print(
                String(
                    format: "live document, DMX part, %d layers\(ui ? ", a UI value on every parameter" : ", console only"): snapshot %.0f µs, \(encode)direct to JSON %.0f µs, diff unchanged %.0f µs, diff one value %.0f µs (%d operations); %d bytes as JSON",
                    layers, snapshot * 1e6, direct * 1e6, unchanged * 1e6, changed * 1e6, patch.operations.count, bytes))
        }
    }

    /// B24: the tick builds the live document's `dmx` directly (`LiveSnapshot.json`), and the wire must stay what
    /// `JSONEncoder` made of the same snapshot: equal as a document, every key, absent optional and number. At the limits
    /// with UI values (internal values and UI expiry filled), and console only; the caps' keys (limits, conflict,
    /// universesRefused) are compared in `DMXStateBoundsTests.theLiveDocumentSaysWhatTheCapsDid`. A field added to
    /// `LiveSnapshot` or a type it holds and not to its `json` fails here (an optional one once one of these stores fills it).
    @Test func theLiveDocumentIsBuiltDirectly() throws {
        let filled = Self.full().snapshot(at: 2)
        #expect(!filled.internalValues.isEmpty && !filled.uiExpiresIn.isEmpty)
        for snapshot in [filled, Self.full(layers: 16, ui: false).snapshot(at: 2)] {
            #expect(snapshot.json == (try JSONValue(encoding: snapshot)))
        }
    }

    /// The snapshot is formatted after the copy, with the DMX queue free: a block queued on it runs meanwhile. On main
    /// the whole snapshot ran inside `queue.sync` (1.0 ms at the limits, measured).
    @Test(.offPool) func theSnapshotFormatsOffTheQueue() {
        let store = Self.full()
        let free = Mutex<[Bool]>([])
        store.whileFormatting = { [queue = store.queue] in
            let ran = DispatchSemaphore(value: 0)
            queue.async { ran.signal() }
            let ok = ran.wait(timeout: .now() + 5) == .success
            free.withLock { $0.append(ok) }
        }
        let snapshot = store.snapshot(at: 2)
        #expect(free.withLock { $0 } == [true])
        // the copy formats as before: every fixture, its policy, its UI values and the countdown (the desk is on)
        #expect(snapshot.fixtures.count == 32 + 1 + 1 + 8 + 8)  // layers, master, timecode (B289), outputs, keystones
        #expect(snapshot.fixtures["Layer 1"]?.first { $0.key == "intensity" }?.source == "ui")
        #expect(snapshot.internalValues["Output 8"]?.isEmpty == false)
        #expect(snapshot.policies["Master"] == "ltp")
        #expect(snapshot.uiExpiresIn["Layer 1"] == 599)
        #expect(snapshot.universes.count == 5 && snapshot.universes.allSatisfy { $0.active && $0.packets == 1 })
    }

    /// The same OSC value again publishes nothing (a 64 KiB bundle of one message is about 4000, each a whole publish
    /// on main: 0.12 ms at the limits); a new value publishes once, and so does the media pair.
    @Test func anUnchangedOSCValuePublishesNothing() {
        let store = DMXStore(patch: .standard(layers: 2, outputs: 1), logger: testLogger)
        store.setPolicy(.internal)
        store.queue.sync {
            let start = store.sequence
            store.apply(.setParameter(.layer(1), .layer(.intensity), raw: 100))
            #expect(store.sequence == start + 1, "the first value publishes")
            for _ in 0..<4000 { store.apply(.setParameter(.layer(1), .layer(.intensity), raw: 100)) }
            #expect(store.sequence == start + 1, "the same value 4000 times publishes nothing")
            store.apply(.setParameter(.layer(1), .layer(.intensity), raw: 101))
            #expect(store.sequence == start + 2)
            store.apply(.setMedia(layer: 1, folder: 3, file: 4))
            store.apply(.setMedia(layer: 1, folder: 3, file: 4))
            #expect(store.sequence == start + 3)
            store.apply(.setParameter(.layer(9), .layer(.intensity), raw: 1))
            #expect(store.sequence == start + 3, "a fixture that does not exist publishes nothing")
        }
        #expect(store.snapshot(at: 0).fixtures["Layer 1"]?.first { $0.key == "intensity" }?.raw == 101)
    }

    /// B307: allocations on the DMX queue per received packet, the parser and the store apart: Art-Net and sACN on a
    /// universe with 8 layers, the same frame again (a steady show), a frame that changes every packet (a fader moving:
    /// every packet publishes), and two universes interleaved; 200 packets after 20 of warm-up. And the 0.5 s tick with
    /// 32 universes held. Before, in release: 43 (Art-Net) and 45 (sACN) per packet, parser and store together, and 385
    /// per tick. Left: the packet's own arrays (Art-Net data; sACN CID and slots). Runs in scripts/check-mallocs.sh
    /// (name prefix); asserted in release.
    @Test(.mallocCounter)
    func mallocCounterDMXReceivePerPacket() throws {
        try requireMallocCounter()
        let capture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/captures/sacn/sacnview-universe1-000.bin")
        let sacnTemplate = Array(try Data(contentsOf: capture))
        func artnet(_ level: UInt8, _ universe: UInt16) -> [UInt8] { ArtDmx(portAddress: universe, data: [UInt8](repeating: level, count: 512)).encoded() }
        func sacn(_ level: UInt8, _ universe: UInt16, _ sequence: UInt8, source: UInt8 = 0, name: String? = nil) -> [UInt8] {
            var bytes = sacnTemplate
            if let name { bytes.replaceSubrange(44..<108, with: Array(name.utf8) + [UInt8](repeating: 0, count: 64 - name.utf8.count)) }
            bytes[22] ^= source  // another CID: another source
            bytes[111] = sequence
            (bytes[113], bytes[114]) = (UInt8(universe >> 8), UInt8(universe & 0xFF))
            bytes.replaceSubrange(126..., with: repeatElement(level, count: 512))
            return bytes
        }
        /// (parse, store) allocations per packet.
        func perPacket(
            _ transport: UniverseID.Transport, htp: Bool = false, hosts: [String] = ["10.0.0.5"], merge: UniverseSettings.ArtnetMerge = .standby,
            _ packets: (Int) -> [UInt8]
        ) -> (parse: Double, store: Double) {
            let store = DMXStore(patch: .standard(layers: 16, outputs: 1, transport: transport), logger: testLogger)
            if merge != .standby {
                var settings = UniverseSettings(for: UniverseID(.artnet, 0))
                settings.artnetMerge = merge
                store.setUniverseSettings([UniverseID(.artnet, 0): settings])
            }
            if htp {
                var settings = UniverseSettings(for: UniverseID(.sacn, 1))
                settings.priorityMode = .htp
                store.setUniverseSettings([UniverseID(.sacn, 1): settings])
            }
            let frames = (0..<220).map(packets)
            var artnet: [ArtDmx] = []
            var sacn: [SACNData] = []
            artnet.reserveCapacity(220)
            sacn.reserveCapacity(220)
            func parse(_ range: Range<Int>) {
                var i = range.lowerBound
                while i < range.upperBound {
                    if transport == .artnet {
                        if case .dmx(let dmx)? = try? ArtNet.parse(frames[i]) { artnet.append(dmx) }
                    } else if case .data(let data)? = try? SACN.parse(frames[i]) {
                        sacn.append(data)
                    }
                    i += 1
                }
            }
            func feed(_ range: Range<Int>) {
                var i = range.lowerBound
                while i < range.upperBound {
                    if transport == .artnet { store.receive(artnet: artnet[i], from: hosts[i % hosts.count], at: 1 + Double(i) / 44) }
                    else { store.receive(sacn: sacn[i], from: "10.0.0.5", at: 1 + Double(i) / 44) }
                    i += 1
                }
            }
            parse(0..<20)
            let parsing = Double(MallocCounter.count { parse(20..<220) }) / 200
            return store.queue.sync {
                feed(0..<20)
                return (parsing, Double(MallocCounter.count { feed(20..<220) }) / 200)
            }
        }
        let results: [(String, (parse: Double, store: Double))] = [
            ("Art-Net steady", perPacket(.artnet) { _ in artnet(100, 0) }),
            ("Art-Net changing", perPacket(.artnet) { artnet($0 % 2 == 0 ? 100 : 200, 0) }),
            ("Art-Net two universes", perPacket(.artnet) { artnet(100, UInt16($0 % 2)) }),
            // B306: an owner and a standby that disagree, alternating: the table path (gates, frames, source text, notices)
            ("Art-Net owner + standby", perPacket(.artnet, hosts: ["10.0.0.5", "10.0.0.6"]) { artnet($0 % 2 == 0 ? 100 : 200, 0) }),
            ("Art-Net owner, standby and a flooding third", perPacket(.artnet, hosts: ["10.0.0.5", "10.0.0.6", "10.0.0.7", "10.0.0.7"]) { artnet(UInt8(100 + $0 % 4), 0) }),
            // B502: the same two senders merged
            ("Art-Net HTP merge", perPacket(.artnet, hosts: ["10.0.0.5", "10.0.0.6"], merge: .htp) { artnet($0 % 4 < 2 ? 100 : 200, 0) }),
            ("Art-Net LTP merge", perPacket(.artnet, hosts: ["10.0.0.5", "10.0.0.6"], merge: .ltp) { artnet($0 % 4 < 2 ? 100 : 200, 0) }),
            ("sACN steady", perPacket(.sacn) { sacn(100, 1, UInt8($0 & 0xFF)) }),
            ("sACN changing", perPacket(.sacn) { sacn($0 % 2 == 0 ? 100 : 200, 1, UInt8($0 & 0xFF)) }),
            ("sACN two universes", perPacket(.sacn) { sacn(100, UInt16($0 % 2 + 1), UInt8(($0 / 2) & 0xFF)) }),
            ("sACN, a non-ASCII source name", perPacket(.sacn) { sacn(100, 1, UInt8($0 & 0xFF), name: "Desk \u{2013} Main") }),
            ("sACN HTP, two sources", perPacket(.sacn, htp: true) { sacn($0 % 4 < 2 ? 100 : 200, 1, UInt8(($0 / 2) & 0xFF), source: UInt8($0 % 2)) }),
        ]
        for (name, count) in results {
            print("DMX receive, \(name): \(count.store) allocations per packet in the store, \(count.parse) in the parser")
            if MaskTests.release {
                #expect(count.store == 0, "\(name): \(count.store) in the store")
                #expect(count.parse <= (name.hasPrefix("sACN") ? 2 : 1), "\(name): \(count.parse) in the parser")
            }
        }

        // the 0.5 s housekeeping tick (`UniverseTable.expire` and the rest of `DMXStore.tick`) with 32 universes held,
        // one of them patched and fed by two sACN sources merged HTP (A 0.0.0 listening to sACN 1), and A 0.0.1 with an
        // owner, a standby and a third sender whose ignored packets each tick adds to the universe's limits (B347)
        let store = DMXStore(patch: .standard(layers: 16, outputs: 1), logger: testLogger)
        var merged = UniverseSettings(for: UniverseID(.artnet, 0))
        merged.protocols = .sacn
        merged.priorityMode = .htp
        store.setUniverseSettings([UniverseID(.artnet, 0): merged])
        let perTick = store.queue.sync {
            for source in [UInt8(0), 1] {
                if case .data(let data)? = try? SACN.parse(sacn(100 + source, 1, 1, source: source)) { store.receive(sacn: data, from: "10.0.0.6", at: 1) }
            }
            var u: UInt16 = 0
            while u < 32 {
                if case .dmx(let dmx)? = try? ArtNet.parse(artnet(100, u)) { store.receive(artnet: dmx, from: "10.0.0.5", at: 1) }
                u += 1
            }
            guard case .dmx(let other)? = try? ArtNet.parse(artnet(50, 1)) else { return Double.nan }
            store.receive(artnet: other, from: "10.0.0.8", at: 1)  // the standby
            store.tick(at: 1.5)
            store.receive(artnet: other, from: "10.0.0.9", at: 1.9)  // a third: ignored
            store.tick(at: 2)
            return Double(MallocCounter.count {
                var tick = 0
                while tick < 20 {
                    store.receive(artnet: other, from: "10.0.0.9", at: 2.1 + Double(tick) / 100)
                    store.tick(at: 2.1 + Double(tick) / 100)
                    tick += 1
                }
            }) / 20
        }
        print("DMX tick, 32 universes held, one patched with two sACN sources merged HTP, one with an ignored third Art-Net sender: \(perTick) allocations per tick")
        #expect(store.snapshot(at: 2.4).universes.first { $0.id == "artnet:0.0.0" }?.source == "sACNView + sACNView (p100)")
        #expect(store.snapshot(at: 2.4).universes.first { $0.id == "artnet:0.0.1" }?.limits?.sendersIgnored?.count == 21)
        if MaskTests.release { #expect(perTick == 0, "\(perTick) per tick") }
    }
}
