// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Testing

@testable import FanousCore

@Suite struct SACNTests {
    static let cidA: [UInt8] = (1...16).map { UInt8($0) }
    static let cidB: [UInt8] = (17...32).map { UInt8($0) }

    @Test func dataPacketRoundTrip() throws {
        let slots = (0..<512).map { UInt8($0 & 0xFF) }
        let packet = SACNData(cid: Self.cidA, sourceName: "Console A", priority: 120, sequence: 9, universe: 300, slots: slots)
        let bytes = packet.encoded()
        #expect(bytes.count == 638)
        #expect(Array(bytes[0..<4]) == [0, 0x10, 0, 0])
        #expect(Int(bytes[16] & 0x0F) << 8 | Int(bytes[17]) == bytes.count - 16)  // root PDU length
        #expect(Int(bytes[38] & 0x0F) << 8 | Int(bytes[39]) == bytes.count - 38)  // framing PDU length
        #expect(Int(bytes[115] & 0x0F) << 8 | Int(bytes[116]) == bytes.count - 115)  // DMP PDU length
        #expect(bytes[108] == 120 && bytes[111] == 9)
        #expect(bytes[113] == 1 && bytes[114] == 44)  // universe 300
        #expect(try SACN.parse(bytes) == .data(packet))
        let small = SACNData(cid: Self.cidA, sourceName: "x", universe: 1, slots: [255])
        #expect(try SACN.parse(small.encoded()) == .data(small))
    }

    @Test func syncAndDiscoveryAreNotData() {
        // E1.31 synchronization and universe discovery packets: extended root vector 0x08, framing vector 0x01 / 0x02.
        let sync = SACN.flagsLength(11) + [0, 0, 0, 1, 3] + UInt16(7999).bigEndianBytes + [0, 0]
        let list = [UInt16(1), 2, 63999].flatMap(\.bigEndianBytes)
        let discovery = SACN.flagsLength(8 + list.count) + [0, 0, 0, 1, 0, 0] + list
        let framing = SACN.flagsLength(74 + discovery.count) + [0, 0, 0, 2] + [UInt8].fixed("Console B", 64) + [0, 0, 0, 0]
        for body in [sync, framing + discovery] {
            let bytes = SACN.root(cid: Self.cidA, vector: 0x0000_0008, bodyLength: body.count) + body
            #expect(throws: SACN.ParseError.badVector) { try SACN.parse(bytes) }
        }
    }

    @Test func rejectsBadPackets() {
        let good = SACNData(cid: Self.cidA, sourceName: "x", universe: 1, slots: [0]).encoded()
        #expect(throws: SACN.ParseError.tooShort) { try SACN.parse(Array(good.prefix(40))) }
        var preamble = good
        preamble[1] = 0x11
        #expect(throws: SACN.ParseError.badPreamble) { try SACN.parse(preamble) }
        var identifier = good
        identifier[4] = UInt8(ascii: "B")
        #expect(throws: SACN.ParseError.badIdentifier) { try SACN.parse(identifier) }
        var vector = good
        vector[21] = 0x09
        #expect(throws: SACN.ParseError.badVector) { try SACN.parse(vector) }
        var address = good
        address[118] = 0xA2
        #expect(throws: SACN.ParseError.badAddressType) { try SACN.parse(address) }
        var count = good
        count[124] = 200  // claims 200 property values, only 2 present
        #expect(throws: SACN.ParseError.badLength) { try SACN.parse(count) }
    }

    @Test func multicastAddresses() {
        #expect(SACN.multicastAddress(universe: 1) == "239.255.0.1")
        #expect(SACN.multicastAddress(universe: 300) == "239.255.1.44")
        #expect(SACN.multicastAddress(universe: 63999) == "239.255.249.255")
    }

    @Test func sequenceGate() {
        var gate = SequenceGate()
        do { let outcome = gate.accept(10); #expect(outcome) }
        do { let outcome = !gate.accept(5); #expect(outcome) }  // diff −5
        do { let outcome = gate.accept(100); #expect(outcome) }  // after 5: diff 95
        do { let outcome = gate.accept(101); #expect(outcome) }
        do { let outcome = !gate.accept(101); #expect(outcome) }  // diff 0
        do { let outcome = !gate.accept(85); #expect(outcome) }  // diff −16
        do { let outcome = gate.accept(60); #expect(outcome) }  // after 85: diff −25 → treated as a restart
    }

    @Test func priorityWinsThenLatestArrival() {
        var merger = SACNUniverseMerger()
        let a = SACNData(cid: Self.cidA, sourceName: "A", priority: 100, sequence: 1, universe: 1, slots: [10])
        let b = SACNData(cid: Self.cidB, sourceName: "B", priority: 150, sequence: 1, universe: 1, slots: [20])
        do { let outcome = merger.apply(a, at: 1.0); #expect(outcome) }
        do { let outcome = merger.apply(b, at: 1.1); #expect(outcome) }
        #expect(merger.slots?[0] == 20)
        var terminated = b
        terminated.sequence = 2
        terminated.options = 0x40
        do { let outcome = merger.apply(terminated, at: 1.2); #expect(outcome) }
        #expect(merger.slots?[0] == 10)
        var c = a
        c.cid = Self.cidB
        c.sourceName = "C"
        c.slots = [30]
        do { let outcome = merger.apply(c, at: 1.3); #expect(outcome) }  // equal priority, later → wins
        #expect(merger.slots?[0] == 30)
        var a2 = a
        a2.sequence = 2
        a2.slots = [11]
        do { let outcome = merger.apply(a2, at: 1.4); #expect(outcome) }
        #expect(merger.slots?[0] == 11)
        #expect(merger.slots?.count == 512)
    }

    @Test func rejectsOutOfSequencePreviewAndNonDMX() {
        var merger = SACNUniverseMerger()
        let a = SACNData(cid: Self.cidA, sourceName: "A", sequence: 10, universe: 1, slots: [1])
        do { let outcome = merger.apply(a, at: 0); #expect(outcome) }
        var stale = a
        stale.sequence = 8
        stale.slots = [2]
        do { let outcome = !merger.apply(stale, at: 0.1); #expect(outcome) }
        #expect(merger.slots?[0] == 1)
        var preview = a
        preview.sequence = 11
        preview.options = 0x80
        do { let outcome = !merger.apply(preview, at: 0.2); #expect(outcome) }
        var rdm = a
        rdm.sequence = 12
        rdm.startCode = 0xCC
        do { let outcome = !merger.apply(rdm, at: 0.3); #expect(outcome) }
    }

    @Test func sourcesExpire() {
        var merger = SACNUniverseMerger()
        _ = merger.apply(SACNData(cid: Self.cidA, sourceName: "A", universe: 1, slots: [1]), at: 0)
        merger.expire(at: 2.0)
        #expect(merger.slots != nil)
        merger.expire(at: 2.6)
        #expect(merger.slots == nil)
    }

    @Test func universeTableTracksBothTransports() {
        var table = UniverseTable()
        let artnet = ArtDmx(sequence: 1, portAddress: 0, data: [1, 2])
        do { let outcome = table.apply(artnet: artnet, from: "10.0.0.5", at: 0) == [UniverseID(.artnet, 0)]; #expect(outcome) }
        do { let outcome = table.apply(artnet: artnet, from: "10.0.0.5", at: 0.1).isEmpty; #expect(outcome) }  // repeated sequence 1
        do { let outcome = table.apply(artnet: ArtDmx(sequence: 0, portAddress: 0, data: [3, 0]), from: "10.0.0.6", at: 0.2).count == 1; #expect(outcome) }
        // 10.0.0.5 owns the universe: its [1, 2], not the standby's [3, 0] (last packet) nor their HTP mix [3, 2]
        #expect(table.slots(for: UniverseID(.artnet, 0))?.prefix(2) == [1, 2])
        #expect(table.slots(for: UniverseID(.artnet, 0))?.count == 512)
        let sacn = SACNData(cid: Self.cidA, sourceName: "A", universe: 5, slots: [9])
        do { let outcome = table.apply(sacn: sacn, at: 0.3) == [UniverseID(.sacn, 5)]; #expect(outcome) }
        #expect(table.knownUniverses == [UniverseID(.artnet, 0), UniverseID(.sacn, 5)])
        let status = table.status(for: UniverseID(.artnet, 0), at: 1.0)
        #expect(status.active && status.packets == 2 && status.source == "10.0.0.5 (10.0.0.6 standby)")
        #expect(!table.status(for: UniverseID(.artnet, 0), at: 4.0).active)
        #expect(table.status(for: UniverseID(.sacn, 5), at: 1.0).source == "A (p100)")
        table.expire(at: 10)
        #expect(table.slots(for: UniverseID(.sacn, 5)) == nil)
    }

    // MARK: B271, bounded DMX state

    static func cid(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: 12) + withUnsafeBytes(of: UInt32(n).bigEndian, Array.init) }

    /// E1.31 universes run 1–63999; 0 and 64000–65535 are reserved and refused at parse.
    @Test func outOfRangeUniverseIsRefusedAtParse() throws {
        for universe in [UInt16(0), 64000, 65535] {
            let bytes = SACNData(cid: Self.cidA, sourceName: "x", universe: universe, slots: [1]).encoded()
            #expect(throws: SACN.ParseError.self, "universe \(universe)") { try SACN.parse(bytes) }
        }
        for universe in [UInt16(1), 63999] {
            let packet = SACNData(cid: Self.cidA, sourceName: "x", universe: universe, slots: [1])
            #expect(try SACN.parse(packet.encoded()) == .data(packet))
        }
    }

    /// A burst naming every universe leaves at most 256 universes held; one the settings use always gets in, and once the
    /// burst has been silent for its loss timeout a newly heard universe takes a freed place.
    @Test func aBurstOfUniversesLeavesABoundedTable() {
        var table = UniverseTable()
        let kept = UniverseID(.sacn, 63999)
        var settings = UniverseSettings(for: kept)
        settings.lossTimeout = 10
        table.configure([kept: settings], at: 0)
        for universe in 1...63998 { _ = table.apply(sacn: SACNData(cid: Self.cidA, sourceName: "burst", universe: UInt16(universe), slots: [1]), at: 0) }
        for port in 0...32767 { _ = table.apply(artnet: ArtDmx(portAddress: UInt16(port), data: [1]), from: "10.0.0.9", at: 0) }
        #expect(table.knownUniverses.count <= 256, "\(table.knownUniverses.count) universes held")
        #expect(table.apply(sacn: SACNData(cid: Self.cidB, sourceName: "desk", universe: 63999, slots: [7]), at: 1) == [kept])
        #expect(table.apply(sacn: SACNData(cid: Self.cidB, sourceName: "desk", universe: 7000, slots: [7]), at: 1).isEmpty, "the table is full")
        table.expire(at: 3)  // the burst has been silent for 3 s, more than its 2.5 s loss timeout
        #expect(table.apply(sacn: SACNData(cid: Self.cidB, sourceName: "desk", universe: 7000, slots: [7]), at: 3) == [UniverseID(.sacn, 7000)])
        #expect(table.status(for: kept, at: 3).active, "the universe with settings is not forgotten")
        #expect(table.knownUniverses.count <= 256)
    }

    /// Rotating CIDs on one universe: at most 16 sources are tracked, a new one beyond that at no higher priority than
    /// the lowest tracked is refused (the winner never goes), and a source silent for the 2.5 s timeout frees its place.
    @Test func rotatingSourcesLeaveABoundedSetAndTheWinner() {
        var merger = SACNUniverseMerger()
        _ = merger.apply(SACNData(cid: Self.cidA, sourceName: "desk", priority: 120, universe: 1, slots: [50]), at: 0)
        for n in 1...1000 { _ = merger.apply(SACNData(cid: Self.cid(n), sourceName: "rogue \(n)", priority: 100, universe: 1, slots: [9]), at: 1) }
        #expect(merger.sources.count <= 16, "\(merger.sources.count) sources")
        #expect(merger.sources[Self.cidA] != nil && merger.winner?.cid == Self.cidA)
        // when the 15 rogues that got in fall silent, the desk is alone again
        _ = merger.apply(SACNData(cid: Self.cidA, sourceName: "desk", priority: 120, sequence: 1, universe: 1, slots: [51]), at: 3)
        merger.expire(at: 3.6)
        #expect(merger.winner?.cid == Self.cidA && merger.slots?[0] == 51)
        #expect(merger.sources.count == 1)
        do { let outcome = merger.apply(SACNData(cid: Self.cidB, sourceName: "backup", priority: 100, universe: 1, slots: [3]), at: 3.7); #expect(outcome) }
        #expect(merger.sources.count == 2 && merger.winner?.cid == Self.cidA)
    }

    /// A full set: a newcomer at a priority strictly above the lowest non-winner replaces it (the oldest on a tie) and,
    /// above the winner, wins; at or below it, it is refused. The winner is never replaced, and the set stays at 16.
    @Test func aFullSourceSetTakesAHigherPriorityAndKeepsTheWinner() {
        var merger = SACNUniverseMerger()
        _ = merger.apply(SACNData(cid: Self.cidA, sourceName: "desk", priority: 150, universe: 1, slots: [50]), at: 0)
        for n in 1...15 { _ = merger.apply(SACNData(cid: Self.cid(n), sourceName: "node \(n)", priority: 100, universe: 1, slots: [9]), at: Double(n) / 100) }
        #expect(merger.sources.count == 16)
        do { let outcome = !merger.apply(SACNData(cid: Self.cid(99), sourceName: "equal", priority: 100, universe: 1, slots: [1]), at: 0.5); #expect(outcome) }
        do { let outcome = merger.apply(SACNData(cid: Self.cidB, sourceName: "late", priority: 199, universe: 1, slots: [1]), at: 0.6); #expect(outcome) }
        #expect(merger.sources.count == 16 && merger.sources[Self.cid(1)] == nil, "the oldest of the lowest went")
        #expect(merger.winner?.cid == Self.cidB && merger.slots?[0] == 1)
        // every newcomer at 150 replaces a node at 100, never the desk at 150 nor the winner at 199
        for n in 100...130 { _ = merger.apply(SACNData(cid: Self.cid(n), sourceName: "x", priority: 150, universe: 1, slots: [2]), at: 0.7) }
        #expect(merger.sources.count == 16 && merger.sources[Self.cidB] != nil && merger.sources[Self.cidA] != nil)
        #expect(merger.sources.values.allSatisfy { $0.priority >= 150 })
        #expect(merger.slots(.htp)?[0] == 1 && merger.sourceName(.htp) == "late (p199)")
    }

    /// The one case where the cap changes the merge, in both modes: with 16 sources at the top priority a 17th at that
    /// priority is refused (not strictly higher). Without the cap it would join the HTP merge, and win `highest` by
    /// arriving last.
    @Test func sixteenSourcesAtTheTopRefuseASeventeenthInBothModes() {
        var merger = SACNUniverseMerger()
        for n in 1...16 { _ = merger.apply(SACNData(cid: Self.cid(n), sourceName: "n\(n)", priority: 100, universe: 1, slots: [UInt8(n)]), at: Double(n)) }
        #expect(merger.slots(.htp)?[0] == 16 && merger.slots(.highest)?[0] == 16)
        do { let outcome = !merger.apply(SACNData(cid: Self.cid(17), sourceName: "n17", priority: 100, universe: 1, slots: [200]), at: 17); #expect(outcome) }
        #expect(merger.slots(.htp)?[0] == 16 && merger.slots(.highest)?[0] == 16)
        #expect(merger.winner?.cid == Self.cid(16))
    }

    /// B306: two consoles on one Art-Net universe that disagree, sending alternately. Each packet used to replace the
    /// whole frame, so the universe flipped between the two looks on every packet; an HTP merge would mix them: a 16-bit
    /// value 0x01FF from one and 0x0200 from the other gave 0x02FF, the higher clip number won. The first sender owns the
    /// universe and every packet shows its frame exactly; the second is its standby, named in the source.
    @Test func twoArtNetSendersThatDisagreeShowTheOwnersFrame() {
        var state = ArtNetUniverseState()
        let owner: [UInt8] = [0x01, 0xFF, 3, 7], standby: [UInt8] = [0x02, 0x00, 9, 2]
        for n in 1...20 {
            do { let outcome = state.apply(ArtDmx(sequence: UInt8(n), portAddress: 0, data: owner), from: "10.0.0.1", at: Double(n) / 10); #expect(outcome) }
            #expect(Array(state.slots!.prefix(4)) == owner)
            do { let outcome = state.apply(ArtDmx(sequence: UInt8(n), portAddress: 0, data: standby), from: "10.0.0.2", at: Double(n) / 10 + 0.05); #expect(outcome, "the standby is tracked") }
            #expect(Array(state.slots!.prefix(4)) == owner, "packet \(n) of the standby")
        }
        #expect(state.slots?.count == 512 && state.slots?[4] == 0)
        #expect(state.lastSource == "10.0.0.1 (10.0.0.2 standby)" && state.tracks("10.0.0.2"))
        // the same address with another Physical port is a second sender too (two inputs of one node)
        var inputs = ArtNetUniverseState()
        _ = inputs.apply(ArtDmx(physical: 0, portAddress: 0, data: [9, 0]), from: "10.0.0.1", at: 0)
        _ = inputs.apply(ArtDmx(physical: 1, portAddress: 0, data: [0, 9]), from: "10.0.0.1", at: 0.1)
        #expect(inputs.slots?.prefix(2) == [9, 0] && inputs.lastSource == "10.0.0.1 (10.0.0.1 input 1 standby)")
    }

    /// The owner stops: the standby takes over after `max(loss timeout, 4.5 s)` (an idle Art-Net console repeats its
    /// frame only about every 4 s, so 2.5 s is not enough), and the old owner, back, is the standby (no hand-back). A
    /// third sender is ignored and counted while both live; a silent standby frees its place; an owner whose packets
    /// are all out of sequence counts as silent.
    @Test func theStandbyTakesOverAfterTheRefreshFloorAndKeepsIt() {
        var state = ArtNetUniverseState()
        _ = state.apply(ArtDmx(sequence: 5, portAddress: 0, data: [100]), from: "10.0.0.1", at: 0, timeout: 2.5)
        _ = state.apply(ArtDmx(sequence: 5, portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.1, timeout: 2.5)
        do { let outcome = !state.apply(ArtDmx(portAddress: 0, data: [200]), from: "10.0.0.3", at: 1, timeout: 2.5); #expect(outcome) }
        #expect(state.slots?[0] == 100 && state.ignored == 1 && !state.tracks("10.0.0.3"))
        _ = state.apply(ArtDmx(sequence: 6, portAddress: 0, data: [50]), from: "10.0.0.2", at: 2.6, timeout: 2.5)
        #expect(state.slots?[0] == 100 && state.lastSource == "10.0.0.1 (10.0.0.2 standby)", "the owner silent 2.6 s: past 2.5, still its frame")
        _ = state.apply(ArtDmx(sequence: 7, portAddress: 0, data: [50]), from: "10.0.0.2", at: 4.4, timeout: 2.5)
        #expect(state.slots?[0] == 100, "silent 4.4 s of 4.5: still its frame")
        _ = state.apply(ArtDmx(sequence: 8, portAddress: 0, data: [60]), from: "10.0.0.2", at: 4.6, timeout: 2.5)
        #expect(state.slots?[0] == 60 && state.lastSource == "10.0.0.2", "silent 4.6 s: the standby owns it")
        _ = state.apply(ArtDmx(sequence: 6, portAddress: 0, data: [100]), from: "10.0.0.1", at: 5, timeout: 2.5)
        #expect(state.slots?[0] == 60 && state.lastSource == "10.0.0.2 (10.0.0.1 standby)", "back, the first is the standby")
        // a standby silent past the takeover time frees its place for another sender
        _ = state.apply(ArtDmx(sequence: 9, portAddress: 0, data: [60]), from: "10.0.0.2", at: 9.6, timeout: 2.5)
        do { let outcome = state.apply(ArtDmx(portAddress: 0, data: [1]), from: "10.0.0.3", at: 9.7, timeout: 2.5); #expect(outcome) }
        #expect(state.slots?[0] == 60 && state.lastSource == "10.0.0.2 (10.0.0.3 standby)" && state.ignored == 1)
        // the owner's packets all refused by its sequence gate (a stale sender): the standby takes over all the same
        for t in stride(from: 10.0, through: 15.0, by: 0.5) {
            _ = state.apply(ArtDmx(sequence: 9, portAddress: 0, data: [60]), from: "10.0.0.2", at: t, timeout: 2.5)
            _ = state.apply(ArtDmx(portAddress: 0, data: [2]), from: "10.0.0.3", at: t + 0.1, timeout: 2.5)
        }
        #expect(state.slots?[0] == 2 && state.lastSource == "10.0.0.3 (10.0.0.2 standby)")
    }

    /// B306: AcCancelMerge. From the standby: its next packet takes control while the owner still sends; the old owner is
    /// the standby, and gets control back only by its own cancel (or the timeout). From an address that is neither sender:
    /// the next packet of either takes control (the specification's "next ArtDmx"). With one sender: nothing. Unused
    /// for `cancelLapse` (3 s): it lapses.
    @Test func cancelMergeHandsControlToTheNextPacket() {
        func two() -> ArtNetUniverseState {
            var state = ArtNetUniverseState()
            _ = state.apply(ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0)
            _ = state.apply(ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.1)
            return state
        }
        var state = two()
        state.cancelMerge(from: "10.0.0.2", at: 0.2)
        _ = state.apply(ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0.3)
        #expect(state.slots?[0] == 100, "the owner's packet does not decide a cancel the standby asked for")
        _ = state.apply(ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.4)
        #expect(state.slots?[0] == 50 && state.lastSource == "10.0.0.2 (10.0.0.1 standby)" && state.notice == .takenByCancel)
        _ = state.apply(ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0.5)
        #expect(state.slots?[0] == 50, "the old owner is the standby now")
        state.cancelMerge(from: "10.0.0.1", at: 0.6)
        _ = state.apply(ArtDmx(portAddress: 0, data: [101]), from: "10.0.0.1", at: 0.7)
        #expect(state.slots?[0] == 101, "and takes control back by its own cancel")

        var third = two()
        third.cancelMerge(from: "10.0.0.9", at: 0.2)
        _ = third.apply(ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.3)
        #expect(third.slots?[0] == 100, "a cancel from neither sender: nothing")

        var one = ArtNetUniverseState()
        _ = one.apply(ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0)
        one.cancelMerge(from: "10.0.0.2", at: 0.1)
        _ = one.apply(ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.2)
        #expect(one.slots?[0] == 100, "one sender at the cancel: nothing pending, the newcomer is the standby")

        var lapsed = two()
        lapsed.cancelMerge(from: "10.0.0.2", at: 0.2)
        _ = lapsed.apply(ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 3.0)
        _ = lapsed.apply(ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 3.3)
        #expect(lapsed.slots?[0] == 100, "3.1 s after the cancel it has lapsed")
    }

    /// A host that is neither sender repeating AcCancelMerge every 100 ms, while both senders stream at 44 Hz: control
    /// never moves (honoured, it handed control to whichever sender came next: about five swaps a second).
    @Test func cancelsFromAThirdHostDoNotFlapControl() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        var looks: Set<UInt8> = []
        var cancels = 0
        for step in 0..<132 {  // 3 s at 44 Hz; a cancel every fourth step (about 100 ms), between the two packets or after
            let t = Double(step) / 44
            _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: t)
            if step % 8 == 0 { table.cancelMerge(from: "10.0.0.9", at: t + 0.005); cancels += 1 }
            _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: t + 0.011)
            if step % 8 == 4 { table.cancelMerge(from: "10.0.0.9", at: t + 0.015); cancels += 1 }
            looks.insert(table.slots(for: a0)?[0] ?? 0)
        }
        #expect(cancels == 33)
        #expect(looks == [100])
        #expect(!table.takeNotices().contains { $0.kind == .takenByCancel })
    }

    /// One AcCancelMerge from a backup that is the standby on universe 1 and sends nothing on universe 11: it takes
    /// universe 1 at its next packet; universe 11, where D is the standby, stays A's however D's packets fall.
    @Test func aBackupsCancelTakesOnlyItsOwnUniverses() {
        var table = UniverseTable()
        let u1 = UniverseID(.artnet, 1), u11 = UniverseID(.artnet, 11)
        _ = table.apply(artnet: ArtDmx(portAddress: 1, data: [100]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 1, data: [50]), from: "10.0.0.2", at: 0.01)
        _ = table.apply(artnet: ArtDmx(portAddress: 11, data: [100]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 11, data: [70]), from: "10.0.0.4", at: 0.01)
        table.cancelMerge(from: "10.0.0.2", at: 0.1)
        for step in 1...20 {
            let t = 0.1 + Double(step) * 0.0227
            _ = table.apply(artnet: ArtDmx(portAddress: 11, data: [70]), from: "10.0.0.4", at: t)  // D first, every time
            _ = table.apply(artnet: ArtDmx(portAddress: 11, data: [100]), from: "10.0.0.1", at: t + 0.001)
            _ = table.apply(artnet: ArtDmx(portAddress: 1, data: [50]), from: "10.0.0.2", at: t + 0.002)
            _ = table.apply(artnet: ArtDmx(portAddress: 1, data: [100]), from: "10.0.0.1", at: t + 0.003)
        }
        #expect(table.slots(for: u1)?[0] == 50 && table.slots(for: u11)?[0] == 100)
    }

    /// Both consoles stop: at the tick past the takeover time the standby leaves, so the universe no longer reports two
    /// senders. The owner's silence handing control over is a notice with how long it was.
    @Test func aStoppedPairClearsTheConflictAndATimeoutTakeoverIsANotice() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.1)
        _ = table.takeNotices()
        table.expire(at: 4)
        #expect(table.status(for: a0, at: 4).conflict)
        table.expire(at: 5)
        #expect(!table.status(for: a0, at: 5).conflict && table.status(for: a0, at: 5).source == "10.0.0.1")

        // the second sender back while the owner has been silent 6 s: it joins and takes over at once
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 6)
        let notices = table.takeNotices()
        #expect(notices.map(\.kind) == [.takenByTimeout] && notices.first?.source == "10.0.0.2" && abs((notices.first?.silence ?? 0) - 6) < 1e-9)
        #expect(table.slots(for: a0)?[0] == 50)
    }

    /// The second sender's arrival is a notice once; the universe reports the conflict while both are there.
    @Test func aSecondSenderIsANoticeAndAConflict() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0)
        #expect(table.takeNotices().isEmpty && !table.status(for: a0, at: 0).conflict)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.1)
        #expect(table.takeNotices() == [UniverseTable.Notice(universe: a0, kind: .secondSender, source: "10.0.0.1 (10.0.0.2 standby)")])
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.2)
        #expect(table.takeNotices().isEmpty && table.status(for: a0, at: 0.2).conflict)
        table.cancelMerge(from: "10.0.0.2", at: 0.3)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [50]), from: "10.0.0.2", at: 0.4)
        #expect(table.takeNotices().map(\.kind) == [.takenByCancel] && table.slots(for: a0)?[0] == 50)
    }

    /// The table hands each universe's own loss timeout to the takeover: at 8 s the standby waits 8 s, not the 4.5 s floor
    /// (a default parameter of 2.5 s would hide a call that passes none).
    @Test func theTakeoverUsesTheUniversesOwnLossTimeout() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        var settings = UniverseSettings(for: a0)
        settings.lossTimeout = 8
        table.configure([a0: settings], at: 0)
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [100]), from: "10.0.0.1", at: 0)
        for t in stride(from: 0.5, through: 7.5, by: 0.5) { _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [60]), from: "10.0.0.2", at: t) }
        #expect(table.slots(for: a0)?[0] == 100, "the owner silent 7.5 s of 8")
        _ = table.apply(artnet: ArtDmx(portAddress: 0, data: [60]), from: "10.0.0.2", at: 8.5)
        #expect(table.slots(for: a0)?[0] == 60)
    }

    /// A wire universe that feeds a configured one (its pair) is held while the table is full.
    @Test func aRoutedWireUniverseIsKeptWhileTheTableIsFull() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        var settings = UniverseSettings(for: a0)
        settings.protocols = .sacn
        settings.pair = UniverseID(.sacn, 7000)
        table.configure([a0: settings], at: 0)
        for universe in 1...6000 { _ = table.apply(sacn: SACNData(cid: Self.cidA, sourceName: "burst", universe: UInt16(universe), slots: [1]), at: 0) }
        #expect(table.knownUniverses.count == 256)
        #expect(table.apply(sacn: SACNData(cid: Self.cidB, sourceName: "desk", universe: 7000, slots: [7]), at: 0.1).sorted() == [a0, UniverseID(.sacn, 7000)])
    }
}

// The engine only parses sACN; the tests build the packets.
extension SACN {
    static func flagsLength(_ length: Int) -> [UInt8] { [0x70 | UInt8(length >> 8 & 0x0F), UInt8(length & 0xFF)] }
    static func root(cid: [UInt8], vector: UInt32, bodyLength: Int) -> [UInt8] {
        [0, 0x10, 0, 0] + acnIdentifier + flagsLength(22 + bodyLength) + vector.bigEndianBytes + cid
    }
}

extension SACNData {
    func encoded() -> [UInt8] {
        let dmp = SACN.flagsLength(10 + 1 + slots.count) + [0x02, 0xA1, 0, 0, 0, 1] + UInt16(1 + slots.count).bigEndianBytes + [startCode] + slots
        let framing = SACN.flagsLength(77 + dmp.count) + SACN.framingVectorData.bigEndianBytes + [UInt8].fixed(sourceName, 64)
            + [priority] + syncAddress.bigEndianBytes + [sequence, options] + universe.bigEndianBytes
        return SACN.root(cid: cid, vector: SACN.rootVectorData, bodyLength: framing.count + dmp.count) + framing + dmp
    }
}
