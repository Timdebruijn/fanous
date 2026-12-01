// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Testing

@testable import FanousCore

/// B502: the Art-Net merge modes of a universe ("Two Art-Net senders": htp, ltp). Times in seconds.
struct ArtNetMergeTests {
    static func frame(_ values: [UInt8], sequence: UInt8 = 0, physical: UInt8 = 0) -> ArtDmx { ArtDmx(sequence: sequence, physical: physical, portAddress: 0, data: values) }

    /// HTP: per slot the higher of the two frames, on every packet. A 16-bit value takes its coarse byte from one console
    /// and its fine byte from the other: 0x01FF and 0x0200 give 0x02FF. That is HTP on a 16-bit pair, documented, not a
    /// defect. The source names both; no conflict, no notice.
    @Test func htpTakesTheHigherValuePerSlot() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([0x01, 0xFF, 10, 0]), from: "10.0.0.1", at: 0, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x01, 0xFF, 10, 0])
        _ = state.apply(Self.frame([0x02, 0x00, 5, 7]), from: "10.0.0.2", at: 0.1, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x02, 0xFF, 10, 7])
        _ = state.apply(Self.frame([0x00, 0x00, 0, 0]), from: "10.0.0.1", at: 0.2, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x02, 0x00, 5, 7])
        #expect(state.lastSource == "10.0.0.1 + 10.0.0.2 (HTP)" && !state.conflict && state.merging && state.notice == nil)
    }

    /// LTP: a slot takes the value of the sender that last changed it against its own previous frame; repeating an
    /// unchanged value takes nothing back. A joining sender's first frame changes every slot it differs on from what is
    /// shown (our choice: the specification does not say). Per byte: a fine byte moved alone comes from its mover.
    @Test func ltpTakesTheLastChangePerSlot() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([10, 20, 30, 0x01, 0xFF]), from: "10.0.0.1", at: 0, merge: .ltp)
        _ = state.apply(Self.frame([10, 99, 30, 0x01, 0xFF]), from: "10.0.0.2", at: 0.1, merge: .ltp)
        #expect(state.slots?.prefix(5) == [10, 99, 30, 0x01, 0xFF], "the joining frame differs on slot 2 only")
        _ = state.apply(Self.frame([11, 20, 30, 0x01, 0xFF]), from: "10.0.0.1", at: 0.2, merge: .ltp)
        #expect(state.slots?.prefix(5) == [11, 99, 30, 0x01, 0xFF], "A changed slot 1 only: slot 2 stays B's")
        _ = state.apply(Self.frame([10, 99, 30, 0x01, 0xFF]), from: "10.0.0.2", at: 0.3, merge: .ltp)
        #expect(state.slots?.prefix(5) == [11, 99, 30, 0x01, 0xFF], "B repeating its frame takes nothing back")
        _ = state.apply(Self.frame([10, 99, 30, 0x02, 0x00]), from: "10.0.0.2", at: 0.4, merge: .ltp)
        _ = state.apply(Self.frame([11, 20, 30, 0x01, 0x80]), from: "10.0.0.1", at: 0.5, merge: .ltp)
        #expect(state.slots?.prefix(5) == [11, 99, 30, 0x02, 0x80], "16-bit: coarse from B, the fine byte A moved last")
        _ = state.apply(Self.frame([11, 20]), from: "10.0.0.1", at: 0.6, merge: .ltp)
        #expect(state.slots?.prefix(5) == [11, 99, 0, 0x00, 0x00], "a shorter frame: zeros beyond it, changed against A's own")
        #expect(state.lastSource == "10.0.0.1 + 10.0.0.2 (LTP)" && !state.conflict)
    }

    /// LTP is not "the last packet wins": A moved slot 1 to 200 and keeps resending it; B moves slot 2 only, and its
    /// packets carry 0 for slot 1, which B never changed: slot 1 stays A's 200.
    @Test func ltpIsNotLastPacketWins() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.1", at: 0, merge: .ltp)
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 0.1, merge: .ltp)
        _ = state.apply(Self.frame([200, 0]), from: "10.0.0.1", at: 0.2, merge: .ltp)
        for (n, t) in stride(from: 0.3, through: 2, by: 0.1).enumerated() {
            _ = state.apply(Self.frame([0, UInt8(n + 1)]), from: "10.0.0.2", at: t, merge: .ltp)
            _ = state.apply(Self.frame([200, 0]), from: "10.0.0.1", at: t + 0.05, merge: .ltp)
            #expect(state.slots?[0] == 200 && state.slots?[1] == UInt8(n + 1), "round \(n)")
        }
    }

    /// Both modes: a source silent for 10 s (`mergeHold`, Art-Net 4 page 66) is held in the merge, then leaves and the
    /// other's frame shows alone; a third sender is ignored and counted; the first sender alone shows its own frame.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aSilentSourceLeavesAfterTenSeconds(mode: UniverseSettings.ArtnetMerge) {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([200, 0]), from: "10.0.0.1", at: 0, merge: mode)
        _ = state.apply(Self.frame([50, 60]), from: "10.0.0.2", at: 0.1, merge: mode)
        let held = state.slots?.prefix(2)
        do { let outcome = !state.apply(Self.frame([255, 255]), from: "10.0.0.3", at: 1, merge: mode); #expect(outcome) }
        #expect(state.ignored == 1 && state.slots?.prefix(2) == held)
        _ = state.apply(Self.frame([50, 60]), from: "10.0.0.2", at: 9.9, merge: mode)
        #expect(state.slots?.prefix(2) == held, "\(mode): 9.8 s of silence: still in the merge")
        _ = state.apply(Self.frame([50, 60]), from: "10.0.0.2", at: 10.2, merge: mode)
        #expect(state.slots?.prefix(2) == [50, 60] && state.lastSource == "10.0.0.2" && !state.merging, "\(mode): left after 10 s")
    }

    /// AcCancelMerge in a merge mode: the next ArtDmx's sender is the only source; the other is discarded while it keeps
    /// sending and is a new second source once it has been silent for 10 s.
    @Test func cancelMergeEndsTheMerge() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([200]), from: "10.0.0.1", at: 0, merge: .htp)
        _ = state.apply(Self.frame([50]), from: "10.0.0.2", at: 0.1, merge: .htp)
        state.cancelMerge(from: "10.0.0.2", at: 0.2)
        _ = state.apply(Self.frame([50]), from: "10.0.0.2", at: 0.3, merge: .htp)
        #expect(state.slots?[0] == 50 && state.lastSource == "10.0.0.2 (10.0.0.1 discarded)" && state.notice == .takenByCancel)
        for t in stride(from: 0.4, through: 5, by: 0.5) {
            do { let outcome = !state.apply(Self.frame([200]), from: "10.0.0.1", at: t, merge: .htp); #expect(outcome, "discarded while it sends") }
            _ = state.apply(Self.frame([50]), from: "10.0.0.2", at: t + 0.1, merge: .htp)
        }
        #expect(state.slots?[0] == 50 && state.ignored == 0)
        _ = state.apply(Self.frame([50]), from: "10.0.0.2", at: 15.5, merge: .htp)
        _ = state.apply(Self.frame([200]), from: "10.0.0.1", at: 15.6, merge: .htp)
        #expect(state.slots?[0] == 200 && state.lastSource == "10.0.0.2 + 10.0.0.1 (HTP)", "silent 10 s: a new second source")
    }

    /// In a merge mode too, AcCancelMerge counts only from one of the two senders: from a third address nothing changes.
    /// A merge whose two consoles both stopped stops reading "A + B" at the table's tick after 10 s.
    @Test func cancelFromAThirdAddressAndAStoppedMerge() {
        var table = UniverseTable()
        let a0 = UniverseID(.artnet, 0)
        var settings = UniverseSettings(for: a0)
        settings.artnetMerge = .htp
        table.configure([a0: settings], at: 0)
        _ = table.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        table.cancelMerge(from: "10.0.0.9", at: 0.2)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.3)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 60] && table.status(for: a0, at: 0.3).source == "10.0.0.1 + 10.0.0.2 (HTP)")
        table.expire(at: 9.9)
        #expect(table.status(for: a0, at: 9.9).source == "10.0.0.1 + 10.0.0.2 (HTP)")
        table.expire(at: 10.2)
        #expect(table.status(for: a0, at: 10.2).source == "10.0.0.2" && table.artnetMerge(0).merging == false)
    }

    /// ArtPollReply reports a merging port in GoodOutput bit 3 and an LTP port in bit 1 (Art-Net 4 page 29).
    @Test func pollReplyReportsMergingAndLTP() {
        let replies = ArtPollReply.replies(
            universes: [UniverseID(.artnet, 0), UniverseID(.artnet, 1), UniverseID(.artnet, 2)], ipAddress: [10, 0, 0, 1], shortName: "F", longName: "F",
            nodeReport: "", merge: { [0: (true, false), 1: (true, true), 2: (false, true)][$0] ?? (false, false) })
        let bytes = replies[0].encoded()
        // GoodOutputA follows the header (8), OpCode (2), IP (4), port (2), version (2), NetSwitch, SubSwitch, OEM (2),
        // Ubea, Status1, ESTA (2), names (18 + 64 + 64), NumPorts (2), PortTypes (4), GoodInput (4)
        let goodOutput = 8 + 2 + 4 + 2 + 2 + 2 + 2 + 1 + 1 + 2 + 18 + 64 + 64 + 2 + 4 + 4
        #expect(Array(bytes[goodOutput..<goodOutput + 3]) == [0x88, 0x8A, 0x82])
    }
}
