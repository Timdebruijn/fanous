// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

/// Art-Net 4 (protocol version 14). Receiver side plus the builders tests and
/// discovery need. Art-Net™ Designed by and Copyright Artistic Licence Engineering Ltd.
public enum ArtNet {
    public static let port: UInt16 = 6454
    public static let header: [UInt8] = Array("Art-Net\0".utf8)
    public static let protocolVersion: UInt16 = 14

    public enum OpCode: UInt16, Sendable {
        case poll = 0x2000
        case pollReply = 0x2100
        case dmx = 0x5000
        case address = 0x6000
        case timeCode = 0x9700
    }

    public enum Packet: Equatable, Sendable {
        case poll(ArtPoll)
        case dmx(ArtDmx)
        case address(ArtAddress)
        case timeCode(ArtTimeCode)
    }

    public enum ParseError: Error, Equatable { case tooShort, badHeader, badVersion, badLength, badField }

    /// nil for every OpCode but ArtPoll, ArtDmx, ArtAddress and ArtTimeCode: the engine acts on nothing else.
    public static func parse(_ bytes: [UInt8]) throws -> Packet? {
        guard bytes.count >= 10 else { throw ParseError.tooShort }
        guard bytes[0..<8].elementsEqual(header) else { throw ParseError.badHeader }
        let opCode = UInt16(bytes[8]) | UInt16(bytes[9]) << 8
        switch OpCode(rawValue: opCode) {
        case .dmx:
            guard bytes.count >= 18 else { throw ParseError.tooShort }
            try checkVersion(bytes)
            let length = Int(bytes[16]) << 8 | Int(bytes[17])
            guard length >= 2, length <= 512, bytes.count >= 18 + length else { throw ParseError.badLength }
            let portAddress = UInt16(bytes[15] & 0x7F) << 8 | UInt16(bytes[14])
            return .dmx(ArtDmx(sequence: bytes[12], physical: bytes[13], portAddress: portAddress, data: Array(bytes[18..<18 + length])))
        case .address:
            guard bytes.count >= ArtAddress.size else { throw ParseError.tooShort }
            try checkVersion(bytes)
            return .address(ArtAddress(command: bytes[ArtAddress.commandOffset]))
        case .poll:
            guard bytes.count >= 14 else { throw ParseError.tooShort }
            try checkVersion(bytes)
            return .poll(ArtPoll(flags: bytes[12], diagPriority: bytes[13]))
        case .timeCode:
            guard bytes.count >= ArtTimeCode.size else { throw ParseError.tooShort }
            try checkVersion(bytes)
            guard let rate = ArtTimeCode.rate(ofType: bytes[18]) else { throw ParseError.badField }
            let timecode = Timecode(hours: Int(bytes[17]), minutes: Int(bytes[16]), seconds: Int(bytes[15]), frames: Int(bytes[14]), rate: rate)
            guard timecode.isValid else { throw ParseError.badField }
            return .timeCode(ArtTimeCode(streamID: bytes[13], timecode: timecode))
        default:
            return nil
        }
    }

    static func checkVersion(_ bytes: [UInt8]) throws {
        let version = UInt16(bytes[10]) << 8 | UInt16(bytes[11])
        guard version >= protocolVersion else { throw ParseError.badVersion }
    }

    static func opCodeBytes(_ op: OpCode) -> [UInt8] { [UInt8(op.rawValue & 0xFF), UInt8(op.rawValue >> 8)] }
}

/// ArtAddress (OpAddress 0x6000; Art-Net 4, Protocol Release V1.4, Document Revision 1.4dp, printed pages 38–41): a
/// controller's remote programming of a node. Fanous is not programmed over Art-Net: only the Command field is read, and
/// of its commands only AcCancelMerge acts (B306); names, port-address switches, the sACN priority and every other
/// command are ignored. Layout: header, OpCode, protocol version, NetSwitch, BindIndex, Port Name [18], Long Name [64],
/// SwIn [4], SwOut [4], SubSwitch, AcnPriority, Command: the Command byte is at offset 106 of 107.
public struct ArtAddress: Equatable, Sendable {
    public static let size = 107
    public static let commandOffset = 106
    /// AcCancelMerge: the next ArtDmx ends a merge (here: decides who controls a universe with two senders).
    public static let cancelMerge: UInt8 = 0x01
    public var command: UInt8

    public init(command: UInt8) { self.command = command }

    /// A packet with every programming field at "no change" (zero, AcnPriority 255) and `command` (tests).
    public func encoded() -> [UInt8] {
        var bytes = ArtNet.header + ArtNet.opCodeBytes(.address) + [0, UInt8(ArtNet.protocolVersion)]
        bytes += [UInt8](repeating: 0, count: Self.size - bytes.count)
        bytes[Self.commandOffset - 1] = 255
        bytes[Self.commandOffset] = command
        return bytes
    }
}

public struct ArtPoll: Equatable, Sendable {
    public var flags: UInt8
    public var diagPriority: UInt8

    public init(flags: UInt8 = 0, diagPriority: UInt8 = 0) {
        self.flags = flags
        self.diagPriority = diagPriority
    }

    public func encoded() -> [UInt8] {
        ArtNet.header + ArtNet.opCodeBytes(.poll) + [0, UInt8(ArtNet.protocolVersion), flags, diagPriority]
    }
}

public struct ArtDmx: Equatable, Sendable {
    public var sequence: UInt8
    public var physical: UInt8
    /// 15-bit port-address: Net (7 bits) << 8 | Sub-Net (4 bits) << 4 | Universe (4 bits).
    public var portAddress: UInt16
    public var data: [UInt8]

    public init(sequence: UInt8 = 0, physical: UInt8 = 0, portAddress: UInt16, data: [UInt8]) {
        self.sequence = sequence
        self.physical = physical
        self.portAddress = portAddress & 0x7FFF
        self.data = Array(data.prefix(512))
    }

    public var universeID: UniverseID { UniverseID(.artnet, Int(portAddress)) }

    public func encoded() -> [UInt8] {
        var payload = data
        if payload.count < 2 { payload += [UInt8](repeating: 0, count: 2 - payload.count) }
        if payload.count % 2 == 1 { payload.append(0) }
        let length = payload.count
        return ArtNet.header + ArtNet.opCodeBytes(.dmx)
            + [0, UInt8(ArtNet.protocolVersion), sequence, physical, UInt8(portAddress & 0xFF), UInt8(portAddress >> 8)]
            + [UInt8(length >> 8), UInt8(length & 0xFF)] + payload
    }
}

/// ArtTimeCode (Art-Net 4, OpTimeCode 0x9700): one timecode frame, 19 bytes, as a console or a media server
/// broadcasts it once per frame (`docs/timecode-out.md` §4). `streamID` tells streams apart; 0 is the master.
public struct ArtTimeCode: Equatable, Sendable {
    public static let size = 19
    public var streamID: UInt8
    public var timecode: Timecode

    public init(streamID: UInt8 = 0, timecode: Timecode) {
        self.streamID = streamID
        self.timecode = timecode
    }

    /// The packet's Type byte: 0 Film (24), 1 EBU (25), 2 DF (29.97), 3 SMPTE (30). The packet has no non-drop 29.97
    /// type, so 29.97 NDF goes out as 3 and a receiver reads it at 30 fps timing, as MA3 and Pixera show an NDF source.
    public static func type(of rate: TimecodeRate) -> UInt8 {
        switch rate {
        case .fps24: 0
        case .fps25: 1
        case .fps2997df: 2
        case .fps2997ndf, .fps30: 3
        }
    }

    /// The rate a Type byte names; nil for the values the specification does not define.
    public static func rate(ofType type: UInt8) -> TimecodeRate? {
        switch type {
        case 0: .fps24
        case 1: .fps25
        case 2: .fps2997df
        case 3: .fps30
        default: nil
        }
    }

    public func encoded() -> [UInt8] {
        ArtNet.header + ArtNet.opCodeBytes(.timeCode)
            + [0, UInt8(ArtNet.protocolVersion), 0, streamID, UInt8(timecode.frames), UInt8(timecode.seconds), UInt8(timecode.minutes), UInt8(timecode.hours), Self.type(of: timecode.rate)]
    }
}

/// ArtPollReply as a media server ("StMedia") with up to four output ports per
/// reply; more universes use BindIndex 1…n (ADR: one reply per Net/Sub-Net group).
public struct ArtPollReply: Equatable, Sendable {
    public struct Port: Equatable, Sendable {
        public var universe: UInt8  // low nibble of the port-address
        public var receiving: Bool
        /// GoodOutput bit 3, "output is merging Art-Net data", and bit 1, "merge mode is LTP" (Art-Net 4, Document
        /// Revision 1.4dp, printed page 29; B502): set as the universe's Art-Net merge setting and senders are.
        public var merging: Bool
        public var ltp: Bool
        public init(universe: UInt8, receiving: Bool, merging: Bool = false, ltp: Bool = false) {
            self.universe = universe & 0xF
            self.receiving = receiving
            self.merging = merging
            self.ltp = ltp
        }
    }

    public var ipAddress: [UInt8]
    public var net: UInt8
    public var subnet: UInt8
    public var shortName: String
    public var longName: String
    public var nodeReport: String
    public var ports: [Port]
    public var mac: [UInt8]
    public var bindIndex: UInt8

    public static let styleMediaServer: UInt8 = 0x03

    public init(
        ipAddress: [UInt8], net: UInt8, subnet: UInt8, shortName: String, longName: String, nodeReport: String,
        ports: [Port], mac: [UInt8] = [0, 0, 0, 0, 0, 0], bindIndex: UInt8 = 1
    ) {
        precondition(ipAddress.count == 4 && mac.count == 6 && ports.count <= 4)
        self.ipAddress = ipAddress
        self.net = net & 0x7F
        self.subnet = subnet & 0xF
        self.shortName = shortName
        self.longName = longName
        self.nodeReport = nodeReport
        self.ports = ports
        self.mac = mac
        self.bindIndex = bindIndex
    }

    /// One reply per group of four ports sharing Net and Sub-Net.
    public static func replies(
        universes: [UniverseID], ipAddress: [UInt8], shortName: String, longName: String, nodeReport: String,
        merge: (Int) -> (merging: Bool, ltp: Bool) = { _ in (false, false) }
    ) -> [ArtPollReply] {
        let addresses = universes.filter { $0.transport == .artnet }.map(\.number).sorted()
        var groups: [(net: UInt8, subnet: UInt8, universes: [UInt8])] = []
        for address in addresses {
            let net = UInt8(address >> 8), subnet = UInt8(address >> 4 & 0xF), universe = UInt8(address & 0xF)
            if let last = groups.indices.last, groups[last].net == net, groups[last].subnet == subnet,
                groups[last].universes.count < 4
            {
                groups[last].universes.append(universe)
            } else {
                groups.append((net, subnet, [universe]))
            }
        }
        if groups.isEmpty { groups = [(0, 0, [])] }
        return groups.enumerated().map { index, group in
            ArtPollReply(
                ipAddress: ipAddress, net: group.net, subnet: group.subnet, shortName: shortName, longName: longName,
                nodeReport: nodeReport,
                ports: group.universes.map { universe in
                    let state = merge(Int(group.net) << 8 | Int(group.subnet) << 4 | Int(universe))
                    return Port(universe: universe, receiving: true, merging: state.merging, ltp: state.ltp)
                },
                bindIndex: UInt8(index + 1))
        }
    }

    public func encoded() -> [UInt8] {
        var out = ArtNet.header + ArtNet.opCodeBytes(.pollReply)
        out += ipAddress
        out += [0x36, 0x19]  // port 0x1936 little-endian
        out += [0, 1]  // firmware version 1
        out += [net, subnet]
        out += [0xFF, 0xFF]  // OEM: unknown until a code is registered with Artistic Licence (DESIGN.md OPEN-25)
        out += [0]  // UbeaVersion
        out += [0xD0]  // Status1: indicators normal, port-address set by network
        out += [0xF0, 0x7F]  // ESTA manufacturer 0x7FF0 (prototype), little-endian
        out += [UInt8].fixed(shortName, 18)
        out += [UInt8].fixed(longName, 64)
        out += [UInt8].fixed(nodeReport, 64)
        out += [0, UInt8(ports.count)]  // NumPorts
        var portTypes = [UInt8](repeating: 0, count: 4), goodInput = [UInt8](repeating: 0, count: 4)
        var goodOutput = [UInt8](repeating: 0, count: 4), swIn = [UInt8](repeating: 0, count: 4)
        var swOut = [UInt8](repeating: 0, count: 4)
        for (i, port) in ports.enumerated() {
            portTypes[i] = 0x80  // can output DMX512 from Art-Net (i.e. we consume ArtDmx)
            goodOutput[i] = (port.receiving ? 0x80 : 0) | (port.merging ? 0x08 : 0) | (port.ltp ? 0x02 : 0)
            swOut[i] = port.universe
        }
        out += portTypes + goodInput + goodOutput + swIn + swOut
        out += [0, 0, 0]  // AcnPriority, SwMacro, SwRemote
        out += [0, 0, 0]  // Spare
        out += [Self.styleMediaServer]
        out += mac
        out += ipAddress  // BindIp
        out += [bindIndex]
        out += [0x08]  // Status2: 15-bit port-address supported
        out += [0, 0, 0, 0]  // GoodOutputB
        out += [0]  // Status3
        out += [0, 0, 0, 0, 0, 0]  // DefaultRespUID
        out += [0, 0, 0, 0, 0]  // User, RefreshRate, BackgroundQueuePolicy
        out += [UInt8](repeating: 0, count: 10)  // Filler
        assert(out.count == 239)
        return out
    }
}
