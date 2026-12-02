// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// B28: `universe.set` in the project, and the receivers applying hold on loss, protocol and interface live. Packets go
/// to loopback on random high ports, never 6454/5568.
struct UniverseSettingsEngineTests {
    static let a0 = UniverseID(.artnet, 0)

    static func set(_ store: StateStore, _ path: String, _ value: JSONValue, id: String = "artnet:0.0.0", role: Role = .programmer) -> Result<CommandResult, CommandError> {
        store.execute("universe.set", args: ["id": .string(id), "path": .string(path), "value": value], role: role)
    }

    // MARK: project model and command

    @Test func defaultsChangeNothingAndResettingRemovesTheEntry() throws {
        let (store, _) = testStore(layers: 1)
        #expect(store.project["universes"] == nil)
        #expect(ProjectDocument.universeSettings(from: store.project).isEmpty)
        #expect(try Self.set(store, "/holdOnLoss", "hold").get().rev == 0)  // the default: nothing to store

        _ = try Self.set(store, "/holdOnLoss", "zero").get()
        let entry = try #require(store.project["universes"]?.array?.first)
        #expect(entry == ["id": "artnet:0.0.0", "protocol": "artnet", "interface": "any", "holdOnLoss": "zero", "lossTimeout": 2.5, "sacnPriorityMode": "highest", "pair": "sacn:1"])
        #expect(ProjectDocument.universeSettings(from: store.project)[Self.a0]?.holdOnLoss == .zero)

        _ = try Self.set(store, "/lossTimeout", 5).get()
        _ = try Self.set(store, "/protocol", "both", id: "sacn:3").get()
        #expect(store.project["universes"]?.array?.compactMap { $0["id"]?.string } == ["artnet:0.0.0", "sacn:3"])
        _ = try Self.set(store, "/holdOnLoss", "hold").get()
        _ = try Self.set(store, "/lossTimeout", 2.5).get()
        #expect(store.project["universes"]?.array?.compactMap { $0["id"]?.string } == ["sacn:3"])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.universeSettings(from: store.project)[Self.a0]?.lossTimeout == 5)
    }

    /// B502: "Two Art-Net senders" is absent from an entry until it is not `standby`; set and reset round trip, a wrong
    /// value is refused, and an entry without the key reads as `standby`.
    @Test func artnetMergeRoundTrips() throws {
        let (store, _) = testStore(layers: 1)
        #expect(try Self.set(store, "/artnetMerge", "standby").get().rev == 0)
        _ = try Self.set(store, "/artnetMerge", "ltp").get()
        #expect(store.project["universes"]?.array?.first?["artnetMerge"] == "ltp")
        #expect(ProjectDocument.universeSettings(from: store.project)[Self.a0]?.artnetMerge == .ltp)
        #expect(throws: (any Error).self) { try Self.set(store, "/artnetMerge", "max").get() }
        _ = try Self.set(store, "/artnetMerge", "standby").get()
        #expect(store.project["universes"] == nil || store.project["universes"]?.array?.isEmpty == true)
        let old: JSONValue = ["universes": [["id": "artnet:0.0.0", "protocol": "artnet", "holdOnLoss": "zero"]]]
        #expect(ProjectDocument.universeSettings(from: old)[Self.a0]?.artnetMerge == .standby)
    }

    @Test func validationAndRefusals() throws {
        let (store, _) = testStore(layers: 1)
        let bad: [(String, String, JSONValue)] = [
            ("artnet:0.0.0", "/protocol", "dmx"), ("artnet:0.0.0", "/holdOnLoss", "release"), ("artnet:0.0.0", "/sacnPriorityMode", "lowest"),
            ("artnet:0.0.0", "/interface", "eth 0"), ("artnet:0.0.0", "/interface", 3), ("artnet:0.0.0", "/lossTimeout", 0.1), ("artnet:0.0.0", "/lossTimeout", 0.5),
            ("artnet:0.0.0", "/lossTimeout", 61), ("artnet:0.0.0", "/lossTimeout", "2"), ("artnet:0.0.0", "/pair", "artnet:0.0.1"),
            ("artnet:0.0.0", "/pair", "sacn:0"), ("sacn:1", "/pair", "sacn:2"), ("artnet:0.0.0", "/name", "x"), ("artnet:0.0.0", "/id", "sacn:1"),
            ("artnet:0.0.0", "", "x"), ("sacn:64000", "/protocol", "sacn"), ("dmx:1", "/protocol", "sacn"),
        ]
        for (id, path, value) in bad {
            #expect(Self.set(store, path, value, id: id).failureCode == "invalidArgs", "\(id) \(path) \(value)")
        }
        #expect(store.project["universes"] == nil)
        // an interface that is not on this Mac is accepted (projects travel); readiness warns
        _ = try Self.set(store, "/interface", "en42").get()
        _ = try Self.set(store, "/interface", "10.1.2.3").get()
        _ = try Self.set(store, "/pair", "sacn:7").get()
        _ = try Self.set(store, "/pair", .null).get()
        #expect(ProjectDocument.universeSettings(from: store.project)[Self.a0]?.pair == UniverseID(.sacn, 1))
        #expect(Self.set(store, "/holdOnLoss", "zero", role: .operator).failureCode == "forbidden")
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(Self.set(store, "/holdOnLoss", "zero") == .failure(.showLocked))
    }

    @Test func invalidAndDuplicateEntriesAreReportedAndEditedAsTheEngineRunsThem() throws {
        let entries: JSONValue = [
            ["id": "artnet:0.0.0", "holdOnLoss": "nope"], ["id": "sacn:2", "lossTimeout": 10], ["holdOnLoss": "zero"],
            ["id": "sacn:2", "lossTimeout": 20], ["id": "SACN:2", "holdOnLoss": "zero"],
        ]
        let project: JSONValue = ["universes": entries]
        let (settings, issues) = ProjectDocument.universeEntries(from: project)
        #expect(settings.keys.sorted() == [UniverseID(.sacn, 2)])
        #expect(settings[UniverseID(.sacn, 2)]?.lossTimeout == 10 && settings[UniverseID(.sacn, 2)]?.holdOnLoss == .hold)  // the first entry
        #expect(issues == [
            "artnet:0.0.0: holdOnLoss must be hold, zero or internal; runs the defaults",
            "universes[2]: id must be artnet:net.subnet.universe or sacn:n; entry ignored",
            "sacn:2: duplicate entry ignored; the first one applies", "sacn:2: duplicate entry ignored; the first one applies",
        ])

        // universe.set starts from what the engine runs and leaves one entry per universe
        var document = testStore(layers: 1).store.project
        try document.set(entries, at: "/universes")
        let (store, _) = testStore(project: document)
        _ = try Self.set(store, "/protocol", "both", id: "sacn:2").get()
        _ = try Self.set(store, "/sacnPriorityMode", "htp").get()
        let list = try #require(store.project["universes"]?.array)
        #expect(list.filter { $0["id"]?.string?.lowercased() == "sacn:2" }.count == 1)
        #expect(ProjectDocument.universeSettings(from: store.project)[UniverseID(.sacn, 2)] == {
            var s = UniverseSettings(for: UniverseID(.sacn, 2))
            s.lossTimeout = 10
            s.protocols = .both
            return s
        }())
        let a0 = try #require(list.first { $0["id"]?.string == "artnet:0.0.0" })
        #expect(a0["holdOnLoss"]?.string == "hold" && a0["sacnPriorityMode"]?.string == "htp")  // the invalid field is gone
        let left = ProjectDocument.universeEntries(from: store.project).issues
        #expect(left.count == 1 && left.first?.hasSuffix("id must be artnet:net.subnet.universe or sacn:n; entry ignored") == true)  // not ours to delete
    }

    // MARK: receivers

    /// The Art-Net listener on `port` is ready some time after `start()`, later on a loaded Mac (B67): an answered
    /// ArtPoll says it is, without touching the DMX state the test looks at next.
    static func listening(_ port: UInt16) async -> Bool {
        await waitUntil { sendUDP([ArtPoll().encoded()], to: port, reply: 0.1).replied }
    }

    static func intensity(_ store: DMXStore, at now: Double = DMXStore.now) -> ResolvedParameterInfo? {
        store.snapshot(at: now).fixtures["Layer 1"]?.first { $0.key == "intensity" }
    }

    /// One ArtDmx frame for port address 0 with every channel at `level`.
    static func artnet(_ level: UInt8, sequence: UInt8 = 0) -> [UInt8] { ArtDmx(sequence: sequence, portAddress: 0, data: [UInt8](repeating: level, count: 512)).encoded() }

    /// A real sACNView data packet for universe 1 (`Tests/Fixtures/captures`) with every slot at `level`.
    static func sacn(_ level: UInt8, sequence: UInt8) throws -> [UInt8] {
        let capture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/captures/sacn/sacnview-universe1-000.bin")
        var bytes = Array(try Data(contentsOf: capture))
        bytes[111] = sequence
        bytes.replaceSubrange(126..., with: repeatElement(level, count: 512))
        return bytes
    }

    func receiving(_ loss: UniverseSettings.Loss) async throws -> (DMXStore, ArtNetReceiver, UInt16) {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        var settings = UniverseSettings(for: Self.a0)
        settings.holdOnLoss = loss
        store.setUniverseSettings([Self.a0: settings])
        let receiver = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try receiver.start()
        let port = try await listeningPort { receiver.boundPort }
        #expect(await Self.listening(port))
        sendUDP(Self.artnet(255), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 65535 }, "port \(port)")
        return (store, receiver, port)
    }

    /// The tick a full loss timeout after the last packet.
    func lose(_ store: DMXStore) -> Double {
        let later = DMXStore.now + 10
        store.queue.sync { store.tick(at: later) }
        return later
    }

    @Test func holdKeepsTheLastValues() async throws {
        let (store, receiver, _) = try await receiving(.hold)
        defer { receiver.stop() }
        let later = lose(store)
        #expect(Self.intensity(store, at: later)?.raw == 65535 && Self.intensity(store, at: later)?.source == "dmx")
        #expect(store.snapshot(at: later).universes.first { $0.id == "artnet:0.0.0" }?.active == false)
    }

    @Test func zeroDropsToZeroAndPacketsBringItBack() async throws {
        let (store, receiver, port) = try await receiving(.zero)
        defer { receiver.stop() }
        let later = lose(store)
        #expect(Self.intensity(store, at: later)?.raw == 0)
        sendUDP(Self.artnet(128), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 0x8080 }, "port \(port)")
    }

    @Test func internalFallsBackToTheUIAndCues() async throws {
        let (store, receiver, port) = try await receiving(.internal)
        defer { receiver.stop() }
        store.setUI(.layer(1), .layer(.intensity), raw: 1000)
        #expect(Self.intensity(store)?.source == "dmx")  // policy dmx while the console is received
        let later = lose(store)
        #expect(Self.intensity(store, at: later)?.raw == 1000 && Self.intensity(store, at: later)?.source == "ui")
        sendUDP(Self.artnet(255), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 65535 }, "port \(port)")
    }

    /// Switching to `zero` (or `internal`) while the universe is already lost applies at once, not at the next loss.
    @Test func switchingWhileLostAppliesAtOnce() async throws {
        let (store, receiver, _) = try await receiving(.hold)
        defer { receiver.stop() }
        store.setUI(.layer(1), .layer(.intensity), raw: 1000)
        let later = lose(store)
        #expect(Self.intensity(store, at: later)?.raw == 65535)
        var settings = UniverseSettings(for: Self.a0)
        settings.holdOnLoss = .internal
        store.queue.sync { store.configure([Self.a0: settings], at: later + 1) }
        #expect(Self.intensity(store, at: later + 1)?.source == "ui")
        settings.holdOnLoss = .zero
        store.queue.sync { store.configure([Self.a0: settings], at: later + 2) }
        #expect(Self.intensity(store, at: later + 2)?.raw == 0)
        store.setPolicy(.ltp, for: .layer(1))  // the zeros are stamped now: they win over the older UI value
        #expect(Self.intensity(store, at: later + 2)?.raw == 0 && Self.intensity(store, at: later + 2)?.source == "dmx")
    }

    /// Memberships on a named interface (lo0) are joined, re-joined after the kernel drops them (adapter replugged) at
    /// the next path update or re-assert, and dropped when no universe wants them; an absent interface is reported.
    /// Asked of the kernel (multicast delivery itself needs the Local Network permission, which a test run lacks).
    @Test func sacnMembershipsFollowSettingsAndSurviveReplug() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let sacn = SACNReceiver(store: store, logger: testLogger, port: 0)
        sacn.start(groups: ["lo0": [7], "en42": [8]])
        defer { sacn.stop() }
        sacn.pathUpdated()
        #expect(sacn.unjoined() == ["en42": [8]])
        #expect(sacn.isMember(7, on: "127.0.0.1"))
        #expect(sacn.dropMembershipsBehindItsBack(), "the kernel still holds a membership after the drop")
        sacn.pathUpdated()
        #expect(sacn.isMember(7, on: "127.0.0.1"))
        sacn.update(groups: ["127.0.0.1": [7, 9]])  // by address; universe 7 stays joined throughout
        sacn.pathUpdated()
        #expect(sacn.isMember(7, on: "127.0.0.1") && sacn.isMember(9, on: "127.0.0.1") && sacn.unjoined().isEmpty)
        sacn.update(groups: [:])
        sacn.pathUpdated()
        #expect(!sacn.isMember(7, on: "127.0.0.1") && !sacn.isMember(9, on: "127.0.0.1"))
    }

    /// "any" joins on every up, multicast, non-loopback interface, reports a failed join per interface, and is not
    /// a warning for the universe-1 placeholder joined when no universe asks for sACN.
    @Test func sacnAnyJoinsEveryMulticastInterface() throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let real = SystemInfo.ipv4Interfaces.filter(\.multicast)
        store.interfaceList = { real + [NetworkInterface(name: "en99", address: "10.99.0.1", netmask: "255.255.0.0", multicast: true)] }
        let sacn = SACNReceiver(store: store, logger: testLogger, port: 0)
        sacn.start(groups: ["any": [3]])
        defer { sacn.stop() }
        sacn.pathUpdated()
        for interface in real { #expect(sacn.isMember(3, on: interface.address), "\(interface.name)") }
        #expect(sacn.unjoined() == ["any via en99": [3]])  // EADDRNOTAVAIL: not an address of this Mac
        sacn.update(groups: [:])
        sacn.pathUpdated()
        #expect(sacn.unjoined().isEmpty)
        for interface in real { #expect(sacn.isMember(1, on: interface.address) && !sacn.isMember(3, on: interface.address)) }
        store.interfaceList = { [] }  // offline
        sacn.update(groups: ["any": [3]])
        sacn.pathUpdated()
        #expect(sacn.unjoined() == ["any": [3]])
    }

    /// B306 over the wire: two Art-Net senders on A 0.0.0 from one address, two Physical ports (as two inputs of a node;
    /// loopback has one address), alternating whole frames. Input 1 (first) sends intensity 0x01FF, input 0 0x0200: the
    /// layer used to follow the last packet, an HTP merge gave 0x02FF; it holds the owner's 0x01FF, also after the
    /// standby sent last, and the universe names both.
    @Test func twoArtNetSendersOverTheWireShowTheOwner() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try artnet.start()
        defer { artnet.stop() }
        let port = try await listeningPort { artnet.boundPort }
        #expect(await Self.listening(port))
        let frames = (1...20).flatMap { n in
            [ArtDmx(sequence: UInt8(n), physical: 1, portAddress: 0, data: [0x01, 0xFF, 3, 7]).encoded(),
             ArtDmx(sequence: UInt8(n), physical: 0, portAddress: 0, data: [0x02, 0x00, 9, 2]).encoded()]
        }
        sendUDP(frames, to: port)
        #expect(await waitUntil { store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.packets == 40 })
        #expect(Self.intensity(store)?.raw == 0x01FF)
        #expect(store.snapshot().fixtures["Layer 1"]?.first { $0.key == "file" }?.raw == 7)
        #expect(store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.source == "127.0.0.1 input 1 (127.0.0.1 standby)")
    }

    /// B306: the standby console sends Master Control at Blackout (128) while the owner sends Normal (0): the Master
    /// stays Normal. Under HTP the higher value, Blackout, won; under last-wins it flickered.
    @Test func aStandbyBlackoutDoesNotApply() {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let master = UniverseID(.artnet, 1)
        func control() -> UInt16? { store.snapshot(at: 1).fixtures["Master"]?.first { $0.key == "control" }?.raw }
        store.queue.sync {
            for n in 1...10 {
                store.receive(artnet: ArtDmx(sequence: UInt8(n), portAddress: UInt16(master.number), data: [0xFF, 0xFF, 0]), from: "10.0.0.1", at: Double(n) / 10)
                store.receive(artnet: ArtDmx(sequence: UInt8(n), portAddress: UInt16(master.number), data: [0xFF, 0xFF, 128]), from: "10.0.0.2", at: Double(n) / 10 + 0.05)
            }
        }
        #expect(control() == 0)
    }

    /// B306 with Signal lost after 5 s and Go to zero: the owner stops, the standby streams. The universe is never lost
    /// (the standby's packets keep it alive), so the layer never drops to zero (the loss path writes zeros and marks the
    /// DMX lost together): the owner's level at 3 s, the standby's once the owner has been silent past 5 s.
    @Test func aStreamingStandbyKeepsTheUniverseAliveUntilItTakesOver() {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        var settings = UniverseSettings(for: Self.a0)
        settings.lossTimeout = 5
        settings.holdOnLoss = .zero
        store.setUniverseSettings([Self.a0: settings])
        var levels: [(Double, UInt16?)] = []
        store.queue.sync { store.receive(artnet: Self.frame(0x40), from: "10.0.0.1", at: 0) }
        for step in 1..<60 {
            let t = Double(step) / 10
            store.queue.sync {
                store.receive(artnet: Self.frame(0x80), from: "10.0.0.2", at: t)
                if step % 5 == 0 { store.tick(at: t) }  // the 0.5 s tick: loss and hold on loss
            }
            levels.append((t, Self.intensity(store, at: t)?.raw))
        }
        #expect(levels.allSatisfy { $0.1 == 0x4040 || $0.1 == 0x8080 }, "\(levels.filter { $0.1 != 0x4040 && $0.1 != 0x8080 }.prefix(3))")
        #expect(levels.first { abs($0.0 - 3) < 0.05 }?.1 == 0x4040)
        #expect(levels.last?.1 == 0x8080 && levels.filter { $0.0 < 4.95 }.allSatisfy { $0.1 == 0x4040 })
    }

    /// B306 at the default Signal lost after (2.5 s) with Go to zero: the owner silent 3 s while the standby streams is
    /// past the loss timeout but not the takeover time (4.5 s): the owner's frame, never zero; the standby's after it.
    /// The takeover is logged once (and only once a minute per universe).
    @Test func aStreamingStandbyAtTheDefaultLossTimeout() {
        let lines = HTTPSServerLogTests.Lines()
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) })
        var settings = UniverseSettings(for: Self.a0)
        settings.holdOnLoss = .zero
        store.setUniverseSettings([Self.a0: settings])
        store.queue.sync { store.receive(artnet: Self.frame(0x40), from: "10.0.0.1", at: 0) }
        var levels: [(Double, UInt16?)] = []
        for step in 1..<60 {
            let t = Double(step) / 10
            store.queue.sync {
                store.receive(artnet: Self.frame(0x80), from: "10.0.0.2", at: t)
                if step % 5 == 0 { store.tick(at: t) }
            }
            levels.append((t, Self.intensity(store, at: t)?.raw))
        }
        #expect(levels.allSatisfy { $0.1 == 0x4040 || $0.1 == 0x8080 })
        #expect(levels.first { abs($0.0 - 3) < 0.05 }?.1 == 0x4040)
        #expect(levels.last?.1 == 0x8080)
        #expect(lines.all.withLock { $0.filter { $0.hasPrefix("Art-Net control of a universe passed to the standby") }.count } == 1)
        #expect(lines.levels.withLock { $0.first { $0.key.hasPrefix("Art-Net control of a universe passed to the standby") }?.value } == .warning)
        #expect(lines.all.withLock { $0.contains { $0.contains("artnet:0.0.0 from 10.0.0.2 (standby)") } })
    }

    /// B502 at the store: a merge source that leaves at the tick changes the layer at that tick, with no packet after it
    /// (the survivor may only resend every 4 s), and the leave is logged; a mode change shows at once.
    @Test func aMergeLeaveAndAModeChangeReachTheLayerAtOnce() {
        let lines = HTTPSServerLogTests.Lines()
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) })
        var settings = UniverseSettings(for: Self.a0)
        settings.artnetMerge = .htp
        store.setUniverseSettings([Self.a0: settings])
        store.queue.sync {
            store.receive(artnet: Self.frame(0x80), from: "10.0.0.1", at: 0)
            store.receive(artnet: Self.frame(0x40), from: "10.0.0.2", at: 0.1)
            store.receive(artnet: Self.frame(0x40), from: "10.0.0.2", at: 9.9)
        }
        #expect(Self.intensity(store, at: 9.9)?.raw == 0x8080)
        store.queue.sync { store.tick(at: 10.5) }
        #expect(Self.intensity(store, at: 10.5)?.raw == 0x4040, "A left at the tick: B's level at once")
        #expect(lines.all.withLock { $0.contains { $0.hasPrefix("Art-Net sender left the merge") } })

        // time driven explicitly: the settings apply to a universe that is receiving
        let modes = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        modes.queue.sync {
            modes.receive(artnet: Self.frame(0x40), from: "10.0.0.1", at: 0)
            modes.receive(artnet: Self.frame(0x80), from: "10.0.0.2", at: 0.1)
        }
        #expect(Self.intensity(modes, at: 0.1)?.raw == 0x4040)
        modes.queue.sync { modes.configure([Self.a0: settings], at: 0.2) }
        #expect(Self.intensity(modes, at: 0.2)?.raw == 0x8080, "standby→htp: the maximum at once")
    }

    /// B502: changing the mode of a universe that is lost does not restamp its held values: under latest change wins a
    /// newer UI value keeps the layer.
    @Test func aModeChangeOnALostUniverseKeepsNewerUIValues() {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        store.setPolicy(.ltp, for: .layer(1))
        store.queue.sync {
            store.receive(artnet: Self.frame(0x40), from: "10.0.0.1", at: 0)
            store.receive(artnet: Self.frame(0x80), from: "10.0.0.2", at: 0.1)
            store.tick(at: 3)  // lost, held
        }
        store.setUI(.layer(1), .layer(.intensity), raw: 1000)
        var settings = UniverseSettings(for: Self.a0)
        settings.artnetMerge = .htp
        store.setUniverseSettings([Self.a0: settings])
        #expect(Self.intensity(store, at: 3.5)?.raw == 1000 && Self.intensity(store, at: 3.5)?.source == "ui")
    }

    /// B502: during a cancel's discard, a discarded sender is announced once ("DMX receiving"), not again at every tick.
    @Test func aDiscardedSenderIsAnnouncedOnce() {
        let lines = HTTPSServerLogTests.Lines()
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) })
        var settings = UniverseSettings(for: Self.a0)
        settings.artnetMerge = .htp
        store.setUniverseSettings([Self.a0: settings])
        store.queue.sync {
            store.receive(artnet: Self.frame(0x80), from: "10.0.0.1", at: 0)
            store.receive(artnet: Self.frame(0x40), from: "10.0.0.2", at: 0.05)
            store.cancelMerge(from: "10.0.0.1", at: 0.1)
            store.receive(artnet: Self.frame(0x80), from: "10.0.0.1", at: 0.15)
            var t = 0.2
            while t < 8 {
                store.receive(artnet: Self.frame(0x80), from: "10.0.0.1", at: t)
                store.receive(artnet: Self.frame(0x40), from: "10.0.0.2", at: t + 0.01)
                store.tick(at: t + 0.25)
                t += 0.5
            }
        }
        #expect(lines.all.withLock { $0.filter { $0.hasPrefix("DMX receiving") && $0.contains("from 10.0.0.2") }.count } <= 1)
    }

    static func frame(_ level: UInt8) -> ArtDmx { ArtDmx(portAddress: 0, data: [UInt8](repeating: level, count: 512)) }

    /// B306 over the wire: ArtAddress is answered with an ArtPollReply; AcLedNormal changes nothing; AcCancelMerge from
    /// the senders' address (loopback: both senders share it, told apart by Physical) lets the standby's next packet
    /// take control while the owner keeps sending. The live document flags the universe and the log warns once.
    @Test func artAddressCancelMergeOverTheWire() async throws {
        let lines = HTTPSServerLogTests.Lines()
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) })
        store.queue.sync { store.artnetCancelLapse = 60 }  // the real clock: a loaded Mac must not decide the 3 s lapse
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try artnet.start()
        defer { artnet.stop() }
        let port = try await listeningPort { artnet.boundPort }
        #expect(await Self.listening(port))
        let owner = ArtDmx(physical: 1, portAddress: 0, data: [0x10, 0x10]).encoded(), standby = ArtDmx(physical: 0, portAddress: 0, data: [0x20, 0x20]).encoded()
        sendUDP([owner, standby, owner, standby], to: port)
        #expect(await waitUntil { store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.packets == 4 })
        #expect(Self.intensity(store)?.raw == 0x1010 && store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.conflict == true)
        #expect(sendUDP([ArtAddress(command: 0x02).encoded()], to: port, reply: 1).replied, "ArtAddress is answered")
        sendUDP([standby, owner], to: port)
        #expect(await waitUntil { store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.packets == 6 })
        #expect(Self.intensity(store)?.raw == 0x1010, "AcLedNormal changes nothing")
        #expect(sendUDP([ArtAddress(command: ArtAddress.cancelMerge).encoded()], to: port, reply: 1).replied)
        sendUDP([standby, owner, owner], to: port)
        #expect(await waitUntil { store.snapshot().universes.first { $0.id == "artnet:0.0.0" }?.packets == 9 })
        #expect(Self.intensity(store)?.raw == 0x2020, "the cancel's next packet took control; the old owner's are standby")
        #expect(lines.all.withLock { $0.filter { $0.hasPrefix("two Art-Net senders on one universe") }.count } == 1)
        #expect(lines.all.withLock { $0.contains { $0.hasPrefix("Art-Net control of a universe taken (AcCancelMerge)") } })
        #expect(lines.levels.withLock { $0["Art-Net control of a universe taken (AcCancelMerge)"] } == .warning)
    }

    /// A port someone holds without SO_REUSEPORT (nc -u -l 5568) at start fails the bind: the receiver keeps why,
    /// readiness warns, and once the holder closes it binds again by itself and receives (B355; it used to stay
    /// without sACN until the engine was restarted).
    @Test func sacnPortHeldAtStartIsBoundOnceFree() async throws {
        let (holder, port) = try holdUDP()
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        var settings = UniverseSettings(for: Self.a0)
        settings.protocols = .sacn
        store.setUniverseSettings([Self.a0: settings])
        let lines = HTTPSServerLogTests.Lines()
        let sacn = SACNReceiver(store: store, logger: Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }, port: port)
        sacn.backoff = (0.05, 0.2)
        defer { sacn.stop() }
        #expect(sacn.start(groups: ["lo0": [64]]) == nil)
        let failure = try #require(sacn.failure)
        #expect(failure == "Address already in use, trying again")

        var context = ReadinessContext()
        context.sacnError = failure
        let item = try #require(Readiness.check(context, acknowledged: []).first { $0.id == "sacnport" })
        #expect(item.state == .warn && !item.blocks && item.detail == "not listening: \(failure)")
        try await Task.sleep(for: .milliseconds(500))  // several attempts while it is held
        #expect(sacn.failure == failure)
        #expect(lines.all.withLock { $0.filter { $0.hasPrefix("sACN port not bound: Address already in use; trying again") }.count } == 1, "one line for several attempts")

        close(holder)
        #expect(await waitUntil { sacn.failure == nil })
        #expect(sacn.isMember(64, on: "127.0.0.1"), "the groups are joined after the late bind")
        #expect(await waitUntil(every: .milliseconds(50)) {
            sendUDP(try! Self.sacn(64, sequence: 1), to: port)
            return Self.intensity(store)?.raw == 0x4040
        })
    }

    /// The same for Art-Net (B167): the listener fails after `start()`, the receiver keeps why, readiness warns.
    @Test func artNetListenerFailureIsKeptAndReadinessWarns() async throws {
        let (holder, port) = try holdUDP()
        defer { close(holder) }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: port)
        try artnet.start()
        defer { artnet.stop() }
        #expect(await waitUntil { artnet.failure != nil })
        let failure = try #require(artnet.failure)
        #expect(failure.contains("Address already in use"))

        var context = ReadinessContext()
        #expect(Readiness.check(context, acknowledged: []).first { $0.id == "artnetport" }.map { $0.state == .ok && $0.detail == "listening" } == true)
        context.artnetError = failure
        let item = try #require(Readiness.check(context, acknowledged: []).first { $0.id == "artnetport" })
        #expect(item.title == "Art-Net port 6454 available" && item.state == .warn && !item.blocks && item.detail == "not listening: \(failure)")
    }

    /// A listener that gets its port keeps no failure: the item stays green while the engine itself holds 6454.
    @Test func artNetListenerOnAFreePortKeepsNoFailure() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try artnet.start()
        defer { artnet.stop() }
        _ = try await listeningPort { artnet.boundPort }
        #expect(artnet.failure == nil)
    }

    /// B311: `receivedAt`, where dmxToPhoton starts, is the time an sACN packet reached the socket
    /// (SO_TIMESTAMP_MONOTONIC), so a busy DMX queue shows in the metric. A changed frame sent while the queue is held for
    /// 100 ms is published with a `receivedAt` within 80 ms of the send (0.3–1.3 ms measured; the slack is for a
    /// descheduled sender on a loaded Mac); before, it was the time the queue ran the packet, about 100 ms after it.
    @Test func sacnReceivedAtIsTheSocketsTime() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        var settings = UniverseSettings(for: Self.a0)
        settings.protocols = .sacn
        store.setUniverseSettings([Self.a0: settings])
        let sacn = SACNReceiver(store: store, logger: testLogger, port: 0)
        let port = try #require(sacn.start(groups: UniverseSettings.wire([Self.a0], over: .sacn, settings: [Self.a0: settings])))
        defer { sacn.stop() }
        sendUDP(try Self.sacn(64, sequence: 1), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 0x4040 }, "port \(port)")
        store.queue.async { usleep(100_000) }
        let sent = DMXStore.now
        sendUDP(try Self.sacn(128, sequence: 2), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 0x8080 })
        let delay = store.snapshots.withLatest { $0.receivedAt } - sent
        #expect(delay >= -0.001 && delay < 0.08, "received \(delay * 1000) ms after the send")
    }

    @Test func protocolSwitchesLiveToSACNOnThePair() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try artnet.start()
        let sacn = SACNReceiver(store: store, logger: testLogger, port: 0)
        let sacnPort = try #require(sacn.start(groups: ["any": [1]]))
        defer {
            artnet.stop()
            sacn.stop()
        }
        let artPort = try await listeningPort { artnet.boundPort }
        #expect(await Self.listening(artPort))  // the sACN socket is bound in start()
        sendUDP(try Self.sacn(64, sequence: 1), to: sacnPort)
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.intensity(store)?.raw != 0x4040)  // A 0.0.0 does not listen to sACN yet

        var settings = UniverseSettings(for: Self.a0)
        settings.protocols = .sacn
        store.setUniverseSettings([Self.a0: settings])
        sacn.update(groups: UniverseSettings.wire([Self.a0], over: .sacn, settings: [Self.a0: settings]))
        sendUDP(try Self.sacn(64, sequence: 2), to: sacnPort)
        #expect(await waitUntil { Self.intensity(store)?.raw == 0x4040 }, "port \(sacnPort)")
        sendUDP(Self.artnet(255), to: artPort)  // Art-Net no longer reaches A 0.0.0
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.intensity(store)?.raw == 0x4040)
        #expect(store.queue.sync { store.universes } == [UniverseID(.artnet, 1)])  // ArtPollReply: Master and Output only
    }

    @Test func interfaceFiltersSendersAndReportsMissingOnes() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        store.interfaceList = {
            [NetworkInterface(name: "lo0", address: "127.0.0.1", netmask: "255.0.0.0"), NetworkInterface(name: "en9", address: "10.9.0.1", netmask: "255.255.0.0")]
        }
        let receiver = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try receiver.start()
        defer { receiver.stop() }
        let port = try await listeningPort { receiver.boundPort }
        #expect(await Self.listening(port))

        var settings = UniverseSettings(for: Self.a0)
        settings.interface = "en9"
        store.setUniverseSettings([Self.a0: settings])
        sendUDP(Self.artnet(255), to: port)
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.intensity(store)?.raw != 65535)  // loopback is not en9
        #expect(store.missingInterfaces().isEmpty)

        settings.interface = "127.0.0.1"  // by address: lo0
        store.setUniverseSettings([Self.a0: settings])
        sendUDP(Self.artnet(255), to: port)
        #expect(await waitUntil { Self.intensity(store)?.raw == 65535 }, "port \(port)")

        settings.interface = "en5"
        store.setUniverseSettings([Self.a0: settings])
        #expect(store.missingInterfaces() == ["artnet:0.0.0: en5"])
    }

    // MARK: ArtPollReply address (B166)

    static let show = NetworkInterface(name: "en7", address: "10.10.0.5", netmask: "255.255.0.0", mac: [0x02, 0x11, 0x22, 0x33, 0x44, 0x55])
    static let wifi = NetworkInterface(name: "en0", address: "192.168.1.20", netmask: "255.255.255.0", mac: [0x02, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE])
    static let lo = NetworkInterface(name: "lo0", address: "127.0.0.1", netmask: "255.0.0.0", loopback: true)

    /// The interface whose subnet holds the poller answers, whatever the getifaddrs order; a poller on neither subnet
    /// gets the first non-loopback interface, as before; no interface at all gives 127.0.0.1 and a zero MAC.
    @Test func theReplyNamesThePollersInterface() {
        let table = [Self.lo, Self.wifi, Self.show]
        #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: table) == ([10, 10, 0, 5], Self.show.mac!))
        #expect(ArtNetReceiver.replyAddress(for: "::ffff:10.10.3.4", in: table) == ([10, 10, 0, 5], Self.show.mac!))
        #expect(ArtNetReceiver.replyAddress(for: "192.168.1.7", in: table) == ([192, 168, 1, 20], Self.wifi.mac!))
        #expect(ArtNetReceiver.replyAddress(for: "172.16.0.9", in: table) == ([192, 168, 1, 20], Self.wifi.mac!), "neither: the first, as before")
        #expect(ArtNetReceiver.replyAddress(for: "127.0.0.1", in: table) == ([192, 168, 1, 20], Self.wifi.mac!), "loopback never answers")
        var noMAC = Self.show
        noMAC.mac = nil
        #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: [noMAC]) == ([10, 10, 0, 5], [0, 0, 0, 0, 0, 0]))
        #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: [Self.lo]) == ([127, 0, 0, 1], [0, 0, 0, 0, 0, 0]))
    }

    /// Overlapping subnets: the longest mask answers in either getifaddrs order (a VPN on 10.0.0.0/8 next to the show
    /// adapter on 10.10.0.0/16); a poller only the wider one holds gets that one; equal masks: the first.
    @Test func theLongestMatchingMaskAnswers() {
        let vpn = NetworkInterface(name: "utun4", address: "10.1.2.3", netmask: "255.0.0.0", mac: nil)
        for table in [[vpn, Self.show], [Self.show, vpn]] {
            #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: table) == ([10, 10, 0, 5], Self.show.mac!))
            #expect(ArtNetReceiver.replyAddress(for: "10.99.0.1", in: table) == ([10, 1, 2, 3], [0, 0, 0, 0, 0, 0]))
        }
        var twin = Self.show
        twin.address = "10.10.0.6"
        #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: [Self.show, twin]).ip == [10, 10, 0, 5])
        #expect(ArtNetReceiver.replyAddress(for: "10.10.3.4", in: [twin, Self.show]).ip == [10, 10, 0, 6])
    }

    /// Over the wire with a real console's ArtPoll (QLC+, `Tests/Fixtures/captures/artnet/qlcplus-poll-000.bin`) from
    /// 127.0.0.1 and an injected table: with an interface whose subnet holds 127.0.0.1 (not flagged loopback) the reply
    /// names it and its MAC; without one, the first interface. The bytes differ from the reply before B166 (the first
    /// address, a zero MAC) in IP (10–13), MAC (201–206) and BindIp (207–210) only.
    @Test func aRealPollIsAnsweredWithTheInterfaceOnItsSubnet() async throws {
        let poll = try Data(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/captures/artnet/qlcplus-poll-000.bin"))
        guard case .poll = try ArtNet.parse(Array(poll)) else { Issue.record("the fixture is not an ArtPoll"); return }
        let local = NetworkInterface(name: "en9", address: "127.0.0.9", netmask: "255.0.0.0", mac: [0x02, 0x01, 0x02, 0x03, 0x04, 0x05])
        let table = Mutex([Self.wifi, local])
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        store.interfaceList = { table.withLock { $0 } }
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try artnet.start()
        defer { artnet.stop() }
        let port = try await listeningPort { artnet.boundPort }
        func reply() async -> [UInt8]? {
            var answer: [UInt8]?
            _ = await waitUntil {
                let fd = socket(AF_INET, SOCK_DGRAM, 0)
                defer { close(fd) }
                _ = withSockaddr(port: port, host: "127.0.0.1") { sendto(fd, Array(poll), poll.count, 0, $0, $1) }
                setReceiveTimeout(fd, 0.1)
                var buffer = [UInt8](repeating: 0, count: 1500)
                let count = recv(fd, &buffer, buffer.count, 0)
                if count > 0 { answer = Array(buffer[0..<count]) }
                return answer != nil
            }
            return answer
        }
        let before = ArtPollReply.replies(
            universes: store.universes, ipAddress: [192, 168, 1, 20], shortName: "test", longName: "\(Attribution.projectName) Media Server",
            nodeReport: "#0001 [0000] \(Attribution.projectName) \(FanousVersion.string)")[0].encoded()

        let matched = try #require(await reply())
        #expect(matched.count == 239)
        #expect(Array(matched[10..<14]) == [127, 0, 0, 9] && Array(matched[207..<211]) == [127, 0, 0, 9], "IP and BindIp")
        #expect(Array(matched[201..<207]) == local.mac!)
        let changed = matched.indices.filter { matched[$0] != before[$0] }
        #expect(changed.allSatisfy { (10..<14).contains($0) || (201..<211).contains($0) }, "only the address and MAC fields: \(changed)")

        table.withLock { $0 = [Self.wifi] }
        let fallback = try #require(await reply())
        #expect(Array(fallback[10..<14]) == [192, 168, 1, 20] && Array(fallback[201..<207]) == Self.wifi.mac!)
        #expect(fallback.indices.filter { fallback[$0] != before[$0] }.allSatisfy { (201..<207).contains($0) }, "only the MAC differs from before")
    }
}
