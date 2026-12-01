// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

/// The multi-server clock packet "FanousSync v1" (DESIGN.md §23.2, ADR-0021), little-endian.
public struct SyncPacket: Equatable, Sendable {
    /// A master's range (B426): the frames its clock stays within and the play mode that keeps it there. In a block after
    /// the layer records, so a receiver before B426 reads the same records and ignores the block as trailing bytes.
    public struct Range: Equatable, Sendable {
        /// Media frames of the master's file, `inFrame` ≤ `outFrame`: the in and out point as its clock applies them.
        public var inFrame: UInt32
        public var outFrame: UInt32
        /// `PlayMode.rawValue`; a value the receiver does not know keeps the clock within the range like a once mode.
        public var playMode: UInt8

        public init(inFrame: UInt32, outFrame: UInt32, playMode: UInt8) {
            self.inFrame = inFrame
            self.outFrame = outFrame
            self.playMode = playMode
        }
    }

    public struct Layer: Equatable, Sendable {
        public var group: UInt8
        /// Source layer on the master (informational).
        public var layer: UInt8
        /// `MediaKey.packed` (folder << 8 | file).
        public var mediaKey: UInt16
        public var fps: Float
        /// Media frames.
        public var position: Double
        public var direction: Int8
        public var finished: Bool
        /// Media frames per second as the clock really advances; 0 when frozen, finished or paused, and while a once mode
        /// or a bounce shows the end frame it moves towards (B383).
        public var rate: Float
        /// nil from a sender before B426 (its packet has no range block).
        public var range: Range?

        public init(
            group: UInt8, layer: UInt8, mediaKey: UInt16, fps: Float, position: Double, direction: Int8, finished: Bool,
            rate: Float, range: Range? = nil
        ) {
            self.group = group
            self.layer = layer
            self.mediaKey = mediaKey
            self.fps = fps
            self.position = position
            self.direction = direction
            self.finished = finished
            self.rate = rate
            self.range = range
        }
    }

    public static let magic: [UInt8] = Array("FSYN".utf8)
    public static let version: UInt8 = 1
    /// magic, version, machine id, tick, sendTime, count.
    public static let headerSize = 4 + 1 + 16 + 4 + 8 + 1
    /// group, layer, mediaKey, fps, position, direction, finished, rate.
    public static let layerSize = 1 + 1 + 2 + 4 + 8 + 1 + 1 + 4
    /// inFrame, outFrame, playMode: one per layer, in the layers' order, after the last layer record (B426).
    public static let rangeSize = 4 + 4 + 1
    /// The engine's layer cap (DESIGN.md §6.1).
    public static let maxLayers = 32
    public static let maxSize = headerSize + maxLayers * (layerSize + rangeSize)
    /// Bounds no real clock reaches (a day at 1000 fps is 8.64e7 frames). The position's keeps a slave's `(position +
    /// rate × age) × slaveFps / fps` finite for any age and any normal fps > 0, however small (B316: a position near
    /// 1e300 made it infinite, its offset NaN); the rate's and fps's upper bounds are sanity only. No lower bound on fps
    /// beyond a normal number: a two-frame slideshow export can have a nominal rate under 0.01.
    public static let maxFps: Float = 10_000
    public static let maxPosition = 1e9
    public static let maxRate: Float = 1e6

    /// `badValue`: a layer field the slave clock cannot use (fps not a normal number in 0…`maxFps`, a position or rate
    /// beyond its bound or not finite, group outside 1–8, direction outside −1…1). A range whose in frame is after its out
    /// frame or whose out frame is beyond `maxPosition` is no range: that layer follows as before B426.
    public enum ParseError: Error, Equatable { case tooShort, badMagic, badVersion, badLength, badValue }

    /// Install UUID of the sending machine.
    public var machineID: UUID
    public var tick: UInt32
    /// Sender's host time when the packet left, which the positions are for (B425); informational for a receiver.
    public var sendTime: Double
    public var layers: [Layer]

    public init(machineID: UUID, tick: UInt32, sendTime: Double, layers: [Layer]) {
        self.machineID = machineID
        self.tick = tick
        self.sendTime = sendTime
        self.layers = layers
    }

    /// Writes the packet into `buffer`, replacing its contents; no allocation once its capacity is `maxSize`.
    public func encode(into buffer: inout [UInt8]) {
        precondition(layers.count <= Self.maxLayers)
        buffer.removeAll(keepingCapacity: true)
        buffer.append(contentsOf: Self.magic)
        buffer.append(Self.version)
        withUnsafeBytes(of: machineID.uuid) { buffer.append(contentsOf: $0) }
        buffer.put(tick)
        buffer.put(sendTime.bitPattern)
        buffer.append(UInt8(layers.count))
        for layer in layers {
            buffer.append(layer.group)
            buffer.append(layer.layer)
            buffer.put(layer.mediaKey)
            buffer.put(layer.fps.bitPattern)
            buffer.put(layer.position.bitPattern)
            buffer.append(UInt8(bitPattern: layer.direction))
            buffer.append(layer.finished ? 1 : 0)
            buffer.put(layer.rate.bitPattern)
        }
        // the range block only when every layer has one: a receiver reads it by the layer count
        guard layers.allSatisfy({ $0.range != nil }) else { return }
        for layer in layers {
            guard let range = layer.range else { continue }
            buffer.put(range.inFrame)
            buffer.put(range.outFrame)
            buffer.append(range.playMode)
        }
    }

    public static func decode(_ bytes: [UInt8]) throws -> SyncPacket {
        guard bytes.count >= headerSize else { throw ParseError.tooShort }
        guard Array(bytes[0..<4]) == magic else { throw ParseError.badMagic }
        guard bytes[4] == version else { throw ParseError.badVersion }
        let count = Int(bytes[headerSize - 1])
        // Trailing bytes are ignored (as in `ArtNet.parse`), which is how the range block reaches a receiver before B426;
        // incompatible changes bump `version`.
        guard count <= maxLayers, bytes.count >= headerSize + count * layerSize else { throw ParseError.badLength }
        let ranged = bytes.count >= headerSize + count * (layerSize + rangeSize)
        var layers: [Layer] = []
        layers.reserveCapacity(count)
        for i in 0..<count {
            let o = headerSize + i * layerSize
            var l = Layer(
                group: bytes[o], layer: bytes[o + 1], mediaKey: bytes.littleEndian(at: o + 2),
                fps: Float(bitPattern: bytes.littleEndian(at: o + 4)),
                position: Double(bitPattern: bytes.littleEndian(at: o + 8)), direction: Int8(bitPattern: bytes[o + 16]),
                finished: bytes[o + 17] != 0, rate: Float(bitPattern: bytes.littleEndian(at: o + 18)))
            guard l.fps.isNormal, l.fps > 0, l.fps <= maxFps, abs(l.position) <= maxPosition, abs(l.rate) <= maxRate,  // NaN fails each
                (1...LayerSync.groups).contains(Int(l.group)), (-1...1).contains(l.direction)
            else { throw ParseError.badValue }
            if ranged {
                let r = headerSize + count * layerSize + i * rangeSize
                let range = Range(inFrame: bytes.littleEndian(at: r), outFrame: bytes.littleEndian(at: r + 4), playMode: bytes[r + 8])
                // not the packet's fault: a later sender may mark "no range for this layer" this way
                if range.inFrame <= range.outFrame, Double(range.outFrame) <= maxPosition { l.range = range }
            }
            layers.append(l)
        }
        return SyncPacket(
            machineID: UUID(uuid: bytes.load(at: 5, as: uuid_t.self)), tick: bytes.littleEndian(at: 21),
            sendTime: Double(bitPattern: bytes.littleEndian(at: 25)),
            layers: layers)
    }
}
