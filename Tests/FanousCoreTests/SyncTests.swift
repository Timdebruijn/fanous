// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Testing

@testable import FanousCore

@Suite struct SyncChannelTests {
    @Test func everyRawValueMapsToItsRoleAndGroup() {
        let spec = ChannelMap.spec(.layer(.sync))
        #expect(spec.name == "Sync" && spec.channel == 51 && spec.bits == 8 && spec.defaultRaw == 0)  // the wire row, apart from the docs
        for raw in 0...255 {
            let expected: LayerSync =
                switch raw {
                case 10...89: .master(group: (raw - 10) / 10 + 1)
                case 90...169: .slave(group: (raw - 90) / 10 + 1)
                default: .off
                }
            #expect(LayerSync(bandValue: Int(spec.physical(fromRaw: UInt16(raw)))) == expected, "raw \(raw)")
        }
        #expect(spec.label(forRaw: 10) == "Master 1" && spec.label(forRaw: 89) == "Master 8")
        #expect(spec.label(forRaw: 90) == "Slave 1" && spec.label(forRaw: 169) == "Slave 8")
        #expect(spec.label(forRaw: 200) == "Off")
    }
}

@Suite struct SyncPacketTests {
    static let machine = UUID(uuidString: "0F1E2D3C-4B5A-6978-8796-A5B4C3D2E1F0")!

    /// With a range (a master since B426), unless `ranged` is false (a master before it).
    static func layer(_ i: Int, ranged: Bool = true) -> SyncPacket.Layer {
        SyncPacket.Layer(
            group: UInt8(i % 8 + 1), layer: UInt8(i), mediaKey: UInt16(i) << 8 | 0xFE, fps: 25 + Float(i) / 3,
            position: 1234.5678 + Double(i), direction: i % 2 == 0 ? 1 : -1, finished: i % 3 == 0,
            rate: -24.97 * Float(i),
            range: ranged ? SyncPacket.Range(inFrame: UInt32(1000 + i), outFrame: UInt32(0x0102_0304 + i), playMode: UInt8(i % 10)) : nil)
    }

    @Test(arguments: [0, 1, 32]) func roundTrips(count: Int) throws {
        let packet = SyncPacket(
            machineID: Self.machine, tick: 0xDEAD_BEEF, sendTime: 98765.4321, layers: (0..<count).map { Self.layer($0) })
        var buffer: [UInt8] = []
        buffer.reserveCapacity(SyncPacket.maxSize)
        packet.encode(into: &buffer)
        #expect(buffer.count == SyncPacket.headerSize + count * (SyncPacket.layerSize + SyncPacket.rangeSize))
        #expect(try SyncPacket.decode(buffer) == packet)
        packet.encode(into: &buffer)  // reuse replaces, never appends
        #expect(buffer.count == SyncPacket.headerSize + count * (SyncPacket.layerSize + SyncPacket.rangeSize))
    }

    /// B426: the range block follows the layer records, so the bytes before it are a packet before B426, which a receiver
    /// before B426 reads as it always did (it ignores trailing bytes, `acceptsAndIgnoresATrailer`). Without the block (a
    /// sender before B426) the layers have no range, and a cut block is no block. A layer without a range leaves the
    /// block out for all.
    @Test(arguments: [1, 2, 32]) func theRangeBlockFollowsThePacketBeforeB426(count: Int) throws {
        let ranged = SyncPacket(machineID: Self.machine, tick: 5, sendTime: 6, layers: (0..<count).map { Self.layer($0) })
        let old = SyncPacket(machineID: Self.machine, tick: 5, sendTime: 6, layers: (0..<count).map { Self.layer($0, ranged: false) })
        var new: [UInt8] = [], before: [UInt8] = []
        ranged.encode(into: &new)
        old.encode(into: &before)
        #expect(before.count == SyncPacket.headerSize + count * SyncPacket.layerSize)
        #expect(Array(new.prefix(before.count)) == before)
        #expect(try SyncPacket.decode(before) == old)
        #expect(try SyncPacket.decode(Array(new.dropLast())) == old, "a cut block is ignored")
        var mixed = ranged
        mixed.layers[count - 1].range = nil
        var bytes: [UInt8] = []
        mixed.encode(into: &bytes)
        #expect(bytes == before)
    }

    @Test func secondEncodeDoesNotAllocate() {
        let packet = SyncPacket(machineID: Self.machine, tick: 7, sendTime: 1, layers: (0..<32).map { Self.layer($0) })
        var buffer: [UInt8] = []
        buffer.reserveCapacity(SyncPacket.maxSize)
        packet.encode(into: &buffer)
        let capacity = buffer.capacity
        let base = buffer.withUnsafeBufferPointer { $0.baseAddress }
        packet.encode(into: &buffer)
        #expect(buffer.count == SyncPacket.maxSize)
        #expect(buffer.capacity == capacity)
        #expect(buffer.withUnsafeBufferPointer { $0.baseAddress } == base)
    }

    @Test func layoutIsLittleEndian() {
        #expect(SyncPacket.headerSize == 34 && SyncPacket.layerSize == 22)
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 0x0102_0304, sendTime: 0, layers: [Self.layer(1)]).encode(
            into: &buffer)
        #expect(Array(buffer[0..<5]) == Array("FSYN".utf8) + [1])
        #expect(Array(buffer[5..<7]) == [0x0F, 0x1E])
        #expect(Array(buffer[21..<25]) == [4, 3, 2, 1])
        var timed: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 0, sendTime: Double(bitPattern: 0x0102_0304_0506_0708), layers: [])
            .encode(into: &timed)
        #expect(Array(timed[25..<33]) == [8, 7, 6, 5, 4, 3, 2, 1])
        #expect(buffer[33] == 1)
        #expect(Array(buffer[34..<38]) == [2, 1, 0xFE, 1])  // group, layer, mediaKey 0x01FE
        // B426: after the last layer record, in frame 1001, out frame 0x01020305, play mode 1
        #expect(buffer.count == 56 + 9 && Array(buffer[56...]) == [0xE9, 0x03, 0, 0, 0x05, 0x03, 0x02, 0x01, 1])
    }

    @Test func rejectsGarbage() {
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: [Self.layer(0), Self.layer(1)]).encode(
            into: &buffer)
        #expect(throws: SyncPacket.ParseError.tooShort) { try SyncPacket.decode([]) }
        #expect(throws: SyncPacket.ParseError.tooShort) {
            try SyncPacket.decode(Array(buffer.prefix(SyncPacket.headerSize - 1)))
        }
        #expect(throws: SyncPacket.ParseError.badLength) {
            try SyncPacket.decode(Array(buffer.prefix(SyncPacket.headerSize + 2 * SyncPacket.layerSize - 1)))
        }
        var bad = buffer
        bad[0] = UInt8(ascii: "X")
        #expect(throws: SyncPacket.ParseError.badMagic) { try SyncPacket.decode(bad) }
        bad = buffer
        bad[4] = 2
        #expect(throws: SyncPacket.ParseError.badVersion) { try SyncPacket.decode(bad) }
        bad = buffer
        bad[SyncPacket.headerSize - 1] = 3  // count larger than the payload
        #expect(throws: SyncPacket.ParseError.badLength) { try SyncPacket.decode(bad) }
        bad[SyncPacket.headerSize - 1] = 255
        #expect(throws: SyncPacket.ParseError.badLength) { try SyncPacket.decode(bad) }
        for length in 0..<buffer.count { _ = try? SyncPacket.decode(Array(buffer.prefix(length))) }
    }

    @Test func acceptsAndIgnoresATrailer() throws {
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: [Self.layer(3)]).encode(into: &buffer)
        #expect(try SyncPacket.decode(buffer + [0xAA]) == SyncPacket.decode(buffer))
    }

    @Test func rejectsMoreThanMaxLayers() {
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: (0..<32).map { Self.layer($0) }).encode(
            into: &buffer)
        buffer[SyncPacket.headerSize - 1] = UInt8(SyncPacket.maxLayers + 1)
        buffer += buffer[SyncPacket.headerSize..<SyncPacket.headerSize + SyncPacket.layerSize]  // payload fits 33
        #expect(throws: SyncPacket.ParseError.badLength) { try SyncPacket.decode(buffer) }
    }

    static let badLayers: [(String, @Sendable (inout SyncPacket.Layer) -> Void)] = [
        ("fps NaN", { $0.fps = .nan }), ("fps infinite", { $0.fps = .infinity }), ("fps 0", { $0.fps = 0 }),
        ("fps negative", { $0.fps = -25 }), ("position NaN", { $0.position = .nan }),
        ("position infinite", { $0.position = -.infinity }), ("rate NaN", { $0.rate = .nan }),
        ("rate infinite", { $0.rate = .infinity }), ("group 0", { $0.group = 0 }), ("group 9", { $0.group = 9 }),
        ("direction 2", { $0.direction = 2 }), ("direction -2", { $0.direction = -2 }),
        // B316: finite, but the slave's arithmetic overflows to infinity and its offset to NaN
        ("position 1e300", { $0.position = 1e300 }), ("position -1e10", { $0.position = -1e10 }),
        ("rate 1e30", { $0.rate = 1e30 }), ("fps subnormal", { $0.fps = .leastNonzeroMagnitude }), ("fps 1e30", { $0.fps = 1e30 }),
    ]

    /// B426: a range the slave cannot fold into is no range: the layer decodes without one (it follows as before B426)
    /// and the packet's other layers keep theirs.
    @Test(arguments: [(11 as UInt32, 10 as UInt32), (0, 1_000_000_001)]) func anUnusableRangeIsNoRange(inFrame: UInt32, outFrame: UInt32) throws {
        var layer = Self.layer(2)
        layer.range = SyncPacket.Range(inFrame: inFrame, outFrame: outFrame, playMode: 0)
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: [Self.layer(1), layer]).encode(into: &buffer)
        let layers = try SyncPacket.decode(buffer).layers
        #expect(layers[0] == Self.layer(1))
        layer.range = nil
        #expect(layers[1] == layer)
    }

    /// The bounds' edges still decode: they are far beyond any real clock, not a limit on one. The smallest normal fps
    /// too: a two-frame slideshow over 400 s has 0.005 fps, and its master must not become a decode error on every slave.
    @Test func acceptsTheBoundsEdges() throws {
        var layer = Self.layer(2)
        layer.fps = .leastNormalMagnitude
        layer.position = -SyncPacket.maxPosition
        layer.rate = SyncPacket.maxRate
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: [layer]).encode(into: &buffer)
        #expect(try SyncPacket.decode(buffer).layers == [layer])
    }

    @Test(arguments: badLayers.map(\.0)) func rejectsUnusableValues(_ name: String) {
        var layer = Self.layer(2)
        Self.badLayers.first { $0.0 == name }!.1(&layer)
        var buffer: [UInt8] = []
        SyncPacket(machineID: Self.machine, tick: 1, sendTime: 2, layers: [Self.layer(1), layer]).encode(into: &buffer)
        #expect(throws: SyncPacket.ParseError.badValue) { try SyncPacket.decode(buffer) }
    }
}
