// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import QuartzCore
import Testing

@testable import FanousEngine

/// The packet slot the compositor fills and the thread that sends it (DESIGN.md §23.2).
@Suite(.serialized)
struct SyncSenderTests {
    static let machine = UUID(uuidString: "20000000-0000-0000-0000-000000000000")!
    static let clocks: [SyncPacket.Layer] = {
        var clocks: [SyncPacket.Layer] = []
        for i in 0..<SyncPacket.maxLayers {
            let group = UInt8(i % 8 + 1)
            let layer = UInt8(i + 1)
            let position = Double(i)
            clocks.append(
                SyncPacket.Layer(
                    group: group, layer: layer, mediaKey: 0x0101, fps: 50, position: position, direction: 1,
                    finished: false,
                    rate: 50, range: SyncPacket.Range(inFrame: 0, outFrame: 99, playMode: 0)))
        }
        return clocks
    }()

    static func sender(port: UInt16) -> SyncSender {
        var settings = SyncSettings()
        settings.target = "127.0.0.1:\(port)"
        return SyncSender(machine: machine, settings: settings, network: false, logger: testLogger)
    }

    /// The compositor's write: 32 masters into each of the three slots, then never a new buffer (DESIGN.md §4.6).
    @Test func thirtyTwoMastersFillTheSlotWithoutAllocating() {
        let sender = Self.sender(port: 9)
        var buffers: Set<UnsafeRawPointer?> = []
        var encoded: [UInt8] = []
        encoded.reserveCapacity(SyncPacket.maxSize)
        let encodedBase = encoded.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
        for round in 0..<100 {
            sender.slots.write { slot in
                slot.packet.tick = UInt32(round)
                slot.packet.layers.removeAll(keepingCapacity: true)
                slot.packet.layers.append(contentsOf: Self.clocks)
            }
            let slot = sender.slots.read()
            #expect(slot.packet.tick == UInt32(round))
            slot.packet.encode(into: &encoded)
            let base = slot.packet.layers.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) }
            if round < 3 {
                buffers.insert(base)
            } else {
                #expect(buffers.contains(base), "round \(round): the slot's layers moved")
            }
        }
        #expect(buffers.count == 3, "one buffer per slot")
        #expect(encoded.count == SyncPacket.maxSize)
        #expect(
            encoded.withUnsafeBufferPointer { UnsafeRawPointer($0.baseAddress) } == encodedBase,
            "the send buffer was not reallocated")
    }

    @Test(.offPool) func theThreadSendsWhatTheSlotHolds() throws {
        let catcher = try UDPCatcher(timeout: 2)
        let sender = Self.sender(port: catcher.port)
        sender.start()
        defer { sender.stop() }
        // B425: the slot holds the tick's positions and time; the packet carries them moved on to when it left, so a
        // slave aging it from its arrival is not behind by the time the master took to send it. A tick 50 ms ago at
        // 50 frames a second: at least 2.5 frames on. On main the positions left as the tick had them.
        let tickTime = CACurrentMediaTime() - 0.05
        sender.slots.write { slot in
            slot.packet.tick = 77
            slot.packet.sendTime = tickTime
            slot.packet.layers.append(contentsOf: Self.clocks.prefix(3))
        }
        sender.wake.signal()
        let packet = try SyncPacket.decode(try #require(catcher.receive()))
        let late = packet.sendTime - tickTime
        #expect(late >= 0.05 && late < 1, "\(late)")
        #expect(packet.machineID == Self.machine && packet.tick == 77 && packet.layers.count == 3)
        for (sent, clock) in zip(packet.layers, Self.clocks) {
            var moved = clock
            moved.position = sent.position
            #expect(sent == moved, "only the position moves")
            #expect(abs(sent.position - (clock.position + 50 * late)) < 1e-6, "\(sent.position) for \(clock.position) after \(late) s")
        }
        // the same tick again is not sent again
        sender.wake.signal()
        let again = catcher.receive().flatMap { try? SyncPacket.decode($0) }
        #expect(again?.layers.isEmpty ?? true, "only a keepalive may follow, never the same tick twice")
        // a slot whose time is not its tick's (0 here) goes out with the tick's positions, not moved on by rate × uptime
        sender.slots.write { slot in  // another slot: the three are not copies of each other
            slot.packet.tick = 78
            slot.packet.sendTime = 0
            slot.packet.layers = Array(Self.clocks.prefix(3))
        }
        sender.wake.signal()
        var stray: SyncPacket?
        for _ in 0..<3 where stray == nil {  // a keepalive may come first
            if let p = catcher.receive().flatMap({ try? SyncPacket.decode($0) }), !p.layers.isEmpty { stray = p }
        }
        #expect(stray?.tick == 78 && stray?.layers == Array(Self.clocks.prefix(3)))
        #expect(sender.packetsOut.load(ordering: .relaxed) >= 1)
    }

    @Test(.offPool) func withoutMastersOnlyAKeepaliveOnceASecond() throws {
        let catcher = try UDPCatcher(timeout: 0.5)
        let sender = Self.sender(port: catcher.port)
        sender.start()
        defer { sender.stop() }
        let start = Date()
        var packets: [SyncPacket] = []
        while Date().timeIntervalSince(start) < 2.3 {
            sender.wake.signal()  // as a compositor tick would, with nothing new in the slot
            if let bytes = catcher.receive() { packets.append(try SyncPacket.decode(bytes)) }
        }
        #expect((2...3).contains(packets.count), "one per second, got \(packets.count)")
        #expect(packets.allSatisfy { $0.layers.isEmpty && $0.machineID == Self.machine })
    }

    @Test(.offPool) func noNetworkSendsOnlyToLoopback() throws {
        var settings = SyncSettings()
        #expect(settings.port == 8002 && settings.target == "broadcast" && settings.interface == "any")
        let catcher = try UDPCatcher(timeout: 1.5)
        settings.port = catcher.port  // broadcast would go to this port on the LAN
        let sender = SyncSender(
            machine: Self.machine, settings: settings, network: false, logger: testLogger)
        sender.start()
        defer { sender.stop() }
        #expect(catcher.receive() == nil)
        #expect(sender.packetsOut.load(ordering: .relaxed) == 0, "a broadcast target is ignored with the network off")
    }

    /// B337: with `--no-network` the default port is neither bound nor sent to (the installed engine owns it), a port
    /// named in settings.json is, and with the network on nothing changes. Nothing is bound here: the old code's only
    /// reproduction binds 127.0.0.1:8002.
    @Test func noNetworkLeavesTheDefaultPortAlone() throws {
        func port(_ json: String) throws -> UInt16 {
            try #require(try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8)).sync?.port)
        }
        #expect(SyncSettings().port == SyncSettings.defaultPort && SyncSettings.defaultPort == 8002)
        #expect(!SyncSettings.usable(SyncSettings.defaultPort, network: false), "a test instance without settings")
        #expect(!SyncSettings.usable(try port(#"{"sync": {"target": "127.0.0.1"}}"#), network: false))
        #expect(SyncSettings.usable(try port(#"{"sync": {"port": 48802, "target": "127.0.0.1:48812"}}"#), network: false))
        #expect(SyncSettings.usable(SyncSettings.defaultPort, network: true), "the installed engine binds and sends as before")
    }

    /// B337, the sender's call site: with `--no-network` a target that lands on port 8002 resolves to nowhere, by the
    /// default port or by the target's own `:8002`; another port resolves. Resolved only: no socket, nothing sent.
    @Test func noNetworkResolvesNothingOnTheDefaultPort() {
        func resolved(target: String, port: UInt16 = SyncSettings.defaultPort) -> UInt16? {
            var settings = SyncSettings()
            settings.target = target
            settings.port = port
            let sender = SyncSender(machine: Self.machine, settings: settings, network: false, logger: testLogger)
            return sender.resolve().map { UInt16(bigEndian: $0.sin_port) }
        }
        #expect(resolved(target: "127.0.0.1") == nil, "the default port")
        #expect(resolved(target: "127.0.0.1:8002", port: 48802) == nil, "the target's own :8002")
        #expect(resolved(target: "127.0.0.1:48812") == 48812)
        #expect(resolved(target: "127.0.0.1", port: 48802) == 48802)
    }

    @Test func settingsReadFieldByField() throws {
        let settings = try JSONDecoder().decode(
            MachineSettings.self, from: Data(#"{"sync": {"port": 48802, "target": "127.0.0.1:48812"}}"#.utf8))
        #expect(settings.sync?.port == 48802)
        #expect(settings.sync?.target == "127.0.0.1:48812")
        #expect(settings.sync?.interface == "any", "a missing field keeps its default")
        let written = try JSONEncoder().encode(settings)
        #expect(
            try JSONDecoder().decode(MachineSettings.self, from: written).sync == settings.sync,
            "kept when the passwords are saved")
        // a bad field keeps its default, the others are still read, and the problem is reported
        let bad = try JSONDecoder().decode(
            MachineSettings.self,
            from: Data(#"{"sync": {"port": "x", "interface": "en0", "target": "127.0.0.1:48812"}}"#.utf8))
        #expect(bad.sync?.port == 8002 && bad.sync?.interface == "en0" && bad.sync?.target == "127.0.0.1:48812")
        #expect(bad.problems.contains { $0.hasPrefix("sync.port") })
        let zero = try JSONDecoder().decode(MachineSettings.self, from: Data(#"{"sync": {"port": 0}}"#.utf8))
        #expect(zero.sync?.port == 8002, "port 0 would bind an ephemeral port")
    }

    /// A target that is not an address with an optional port sends nothing and does not crash the engine.
    @Test func badTargetsSendNothing() async throws {
        let targets = ["", ":", "127.0.0.1:", "127.0.0.1:abc", "127.0.0.1:0", "127.0.0.1:1:2", "not-an-address"]
        let senders = targets.map { (target: String) -> SyncSender in
            var settings = SyncSettings()
            settings.target = target
            return SyncSender(
                machine: Self.machine, settings: settings, network: false, logger: testLogger)
        }
        for sender in senders {
            sender.start()
            sender.start()  // a second start does nothing
        }
        defer { for sender in senders { sender.stop() } }
        try await Task.sleep(for: .milliseconds(1300))  // the first keepalive resolves the target
        #expect(senders.allSatisfy { $0.packetsOut.load(ordering: .relaxed) == 0 })
    }
}
