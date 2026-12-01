// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Testing

@testable import FanousCore

/// B502: the Art-Net merge modes of a universe ("Two Art-Net senders": htp, ltp). Times in seconds.
struct ArtNetMergeTests {
    static func frame(_ values: [UInt8], sequence: UInt8 = 0, physical: UInt8 = 0) -> ArtDmx { ArtDmx(sequence: sequence, physical: physical, portAddress: 0, data: values) }

    static func table(_ mode: UniverseSettings.ArtnetMerge, _ id: UniverseID = UniverseID(.artnet, 0)) -> UniverseTable {
        var table = UniverseTable()
        var settings = UniverseSettings(for: id)
        settings.artnetMerge = mode
        table.configure([id: settings], at: 0)
        return table
    }

    /// HTP: per slot the higher of the two frames, on every packet. A 16-bit value takes its coarse byte from one console
    /// and its fine byte from the other: 0x01FF and 0x0200 give 0x02FF. That is HTP on a 16-bit pair, documented, not a
    /// defect. The source names both; no conflict; the join is a notice.
    @Test func htpTakesTheHigherValuePerSlot() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([0x01, 0xFF, 10, 0]), from: "10.0.0.1", at: 0, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x01, 0xFF, 10, 0])
        _ = state.apply(Self.frame([0x02, 0x00, 5, 7]), from: "10.0.0.2", at: 0.1, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x02, 0xFF, 10, 7] && state.notice == .mergeJoined && state.noticeOther == "10.0.0.2")
        _ = state.apply(Self.frame([0x00, 0x00, 0, 0]), from: "10.0.0.1", at: 0.2, merge: .htp)
        #expect(state.slots?.prefix(4) == [0x02, 0x00, 5, 7])
        #expect(state.lastSource == "10.0.0.1 + 10.0.0.2 (HTP)" && !state.conflict && state.merging)
    }

    /// LTP, our reading: a joining sender's first frame only sets its baseline (a console that boots with zeros does not
    /// black the universe); from then on its changes win per slot.
    @Test func anLTPJoinSetsABaselineOnly() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([200, 0]), from: "10.0.0.1", at: 0, merge: .ltp)
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 0.1, merge: .ltp)
        #expect(state.slots?.prefix(2) == [200, 0], "B joined with zeros: nothing changes")
        _ = state.apply(Self.frame([50, 0]), from: "10.0.0.2", at: 0.2, merge: .ltp)
        #expect(state.slots?.prefix(2) == [50, 0], "B moved slot 1")
    }

    /// LTP is neither HTP nor "the last packet wins": B lowers slot 1 to 50 (HTP keeps 200); A resending 200 takes nothing
    /// back; A moving to 201 does. Per byte: a fine byte moved alone comes from its mover. A shorter frame counts as zeros
    /// beyond its length, changed against the sender's own previous frame.
    @Test func ltpTakesTheLastChangePerSlot() {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([200, 0x01, 0xFF, 30]), from: "10.0.0.1", at: 0, merge: .ltp)
        _ = state.apply(Self.frame([200, 0x01, 0xFF, 30]), from: "10.0.0.2", at: 0.1, merge: .ltp)
        _ = state.apply(Self.frame([50, 0x01, 0xFF, 30]), from: "10.0.0.2", at: 0.2, merge: .ltp)
        #expect(state.slots?[0] == 50, "B lowered slot 1")
        _ = state.apply(Self.frame([200, 0x01, 0xFF, 30]), from: "10.0.0.1", at: 0.3, merge: .ltp)
        #expect(state.slots?[0] == 50, "A resending its unchanged 200 takes nothing back")
        _ = state.apply(Self.frame([201, 0x01, 0xFF, 30]), from: "10.0.0.1", at: 0.4, merge: .ltp)
        #expect(state.slots?[0] == 201, "A moved slot 1")
        _ = state.apply(Self.frame([50, 0x02, 0x00, 30]), from: "10.0.0.2", at: 0.5, merge: .ltp)
        _ = state.apply(Self.frame([201, 0x01, 0x80, 30]), from: "10.0.0.1", at: 0.6, merge: .ltp)
        #expect(state.slots?.prefix(4) == [201, 0x02, 0x80, 30], "16-bit: coarse from B, the fine byte A moved last")
        _ = state.apply(Self.frame([201, 0x01]), from: "10.0.0.1", at: 0.7, merge: .ltp)
        #expect(state.slots?.prefix(4) == [201, 0x02, 0x00, 0], "a shorter frame: zeros beyond it, changed against A's own")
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
    /// other's full frame shows alone (in LTP too: slot 1 that A set to 200 falls to B's 0); a third sender is ignored and
    /// counted. The leave is a notice naming the sender that left.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aSilentSourceLeavesAfterTenSeconds(mode: UniverseSettings.ArtnetMerge) {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.1", at: 0, merge: mode)
        _ = state.apply(Self.frame([0, 60]), from: "10.0.0.2", at: 0.1, merge: mode)
        _ = state.apply(Self.frame([200, 0]), from: "10.0.0.1", at: 0.2, merge: mode)
        #expect(state.slots?[0] == 200)
        let held = state.slots?.prefix(2)
        do { let outcome = !state.apply(Self.frame([255, 255]), from: "10.0.0.3", at: 1, merge: mode); #expect(outcome) }
        #expect(state.ignored == 1 && state.slots?.prefix(2) == held)
        _ = state.apply(Self.frame([0, 60]), from: "10.0.0.2", at: 10.1, merge: mode)
        #expect(state.slots?.prefix(2) == held, "\(mode): 9.9 s of silence: still in the merge")
        _ = state.apply(Self.frame([0, 60]), from: "10.0.0.2", at: 10.3, merge: mode)
        #expect(state.slots?.prefix(2) == [0, 60] && state.lastSource == "10.0.0.2" && !state.merging, "\(mode): left after 10 s")
        #expect(state.notice == .mergeLeft && state.noticeOther == "10.0.0.1")
    }

    /// The table's tick: one source silent past the hold leaves and the frame is refilled from the survivor, so the status
    /// "B" and the frame agree; both crossing the hold at the same tick: the one seen last stays and the last merge
    /// result holds. Both are notices.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func theTickDropsSilentSources(mode: UniverseSettings.ArtnetMerge) {
        var table = Self.table(mode)
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: Self.frame([0, 0]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        _ = table.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0.2)
        _ = table.takeNotices()
        for t in stride(from: 0.5, through: 10.4, by: 0.5) { _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: t) }
        table.expire(at: 10.5)
        #expect(table.status(for: a0, at: 10.5).source == "10.0.0.2" && table.slots(for: a0)?.prefix(2) == [0, 60])
        #expect(table.takeNotices().map(\.kind) == [.mergeLeft])

        var both = Self.table(mode)
        _ = both.apply(artnet: Self.frame([0, 0]), from: "10.0.0.1", at: 0)
        _ = both.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        _ = both.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0.2)
        let last = both.slots(for: a0)?.prefix(2)
        _ = both.takeNotices()
        both.expire(at: 10.5)
        #expect(both.status(for: a0, at: 10.5).source == "10.0.0.1" && both.slots(for: a0)?.prefix(2) == last, "\(mode): the last result holds")
        #expect(both.takeNotices().map(\.kind) == [.mergeStopped])
    }

    /// AcCancelMerge in a merge mode (ours): the asker's next accepted packet makes it the only source with its full frame;
    /// every other address is discarded while it is live (counted as received: the universe is not lost), a third
    /// address too. When the canceller has been silent for 10 s, the discard ends and B, streaming all along, is the only
    /// source. On the first build B was ignored for ever and the universe went lost.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aCancelDiscardsWhileTheCancellerIsLive(mode: UniverseSettings.ArtnetMerge) {
        var table = Self.table(mode)
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: Self.frame([200], sequence: 9), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([50]), from: "10.0.0.2", at: 0.1)
        table.cancelMerge(from: "10.0.0.1", at: 0.2)
        _ = table.apply(artnet: Self.frame([10], sequence: 8), from: "10.0.0.1", at: 0.3)  // out of sequence: not the cancel's packet
        #expect(table.status(for: a0, at: 0.3).source == "10.0.0.1 + 10.0.0.2 (\(mode == .ltp ? "LTP" : "HTP"))")
        _ = table.apply(artnet: Self.frame([10], sequence: 10), from: "10.0.0.1", at: 0.35)
        #expect(table.slots(for: a0)?[0] == 10 && table.status(for: a0, at: 0.35).source == "10.0.0.1 (10.0.0.2 discarded)")
        var t = 0.4
        while t < 100 {
            _ = table.apply(artnet: Self.frame([10], sequence: 10 &+ UInt8(Int(t * 10) % 200)), from: "10.0.0.1", at: t)
            _ = table.apply(artnet: Self.frame([50]), from: "10.0.0.2", at: t + 0.01)
            _ = table.apply(artnet: Self.frame([99]), from: "10.0.0.3", at: t + 0.02)
            t += 0.5
        }
        #expect(table.slots(for: a0)?[0] == 10 && table.status(for: a0, at: 100).source == "10.0.0.1 (10.0.0.2 discarded)", "a third address is discarded too")
        // A dies at about 100; B streams on
        var lost = false
        while t < 115 {
            _ = table.apply(artnet: Self.frame([50]), from: "10.0.0.2", at: t)
            table.expire(at: t + 0.25)
            lost = lost || !table.status(for: a0, at: t + 0.25).active
            t += 0.5
        }
        #expect(!lost, "\(mode): the universe is never lost while B streams")
        #expect(table.slots(for: a0)?[0] == 50 && table.status(for: a0, at: t).source == "10.0.0.2", "\(mode): B is the only source after A's 10 s")
    }

    /// A lone sender silent past the hold gives way to a newcomer: the newcomer's first packet shows its own frame, not a
    /// merge with the old one (the old look and clip number for a packet), and is no join. The same after both stopped.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aNewcomerAfterTheHoldIsAnOnlySource(mode: UniverseSettings.ArtnetMerge) {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode)
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 20, merge: mode)
        #expect(state.slots?.prefix(2) == [0, 0] && state.notice != .mergeJoined && state.lastSource == "10.0.0.2", "\(mode)")

        var table = Self.table(mode)
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: Self.frame([255, 5]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([10, 1]), from: "10.0.0.2", at: 0.1)
        table.expire(at: 10.5)  // both stopped: the one seen last stays
        _ = table.takeNotices()
        _ = table.apply(artnet: Self.frame([0, 0]), from: "10.0.0.3", at: 30)
        #expect(table.slots(for: a0)?.prefix(2) == [0, 0] && !table.takeNotices().contains { $0.kind == .mergeJoined }, "\(mode): after both stopped")
    }

    /// A sender that was ALONE gives way after the takeover time (the loss timeout, at least 4.5 s), not the 10 s hold: B
    /// starting 9 s after A stopped shows exactly its own frame (the universe was lost and black since 2.5 s; with the
    /// hold, A's old look came back for a second). A lone sender on its 4 s keep-alive is never dropped: a newcomer at any
    /// phase between two keep-alives merges with it.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aLoneSenderGivesWayAfterTheTakeoverTime(mode: UniverseSettings.ArtnetMerge) {
        var state = ArtNetUniverseState()
        _ = state.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode)
        _ = state.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 9, merge: mode)
        #expect(state.slots?.prefix(2) == [0, 0] && state.notice != .mergeJoined, "\(mode)")
        for phase in stride(from: 0.5, through: 3.9, by: 0.4) {
            var idle = ArtNetUniverseState()
            for t in stride(from: 0.0, through: 12, by: 4) { _ = idle.apply(Self.frame([255, 5]), from: "10.0.0.1", at: t, merge: mode) }
            _ = idle.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 12 + phase, merge: mode)
            #expect(idle.merging && idle.notice == .mergeJoined, "\(mode): a keep-alive every 4 s, B at +\(phase) s")
            // and it lasts: A's next keep-alive comes before the takeover time, B streams on
            for second in 13...26 {  // A every 4 s (16, 20, 24), B every second
                if second % 4 == 0 { _ = idle.apply(Self.frame([255, 5]), from: "10.0.0.1", at: Double(second), merge: mode) }
                _ = idle.apply(Self.frame([0, 0]), from: "10.0.0.2", at: Double(second) + 0.5, merge: mode)
            }
            #expect(idle.merging, "\(mode): still a merge after A's keep-alives, B at +\(phase) s")
        }
    }

    /// Ours: a newcomer after the lone sender is past the loss timeout (2.5 s) but not the takeover time (4.5 s). With Go to
    /// zero the universe already dropped the old frame: the old sender gives way at once and B shows exactly its own
    /// frame. With Hold last values B joins, and A leaves 4.5 s after its last packet, not after the 10 s hold; if A sends
    /// again first it is a member with the 10 s hold. A sender that was part of a real merge keeps the 10 s hold.
    @Test(arguments: [UniverseSettings.ArtnetMerge.htp, .ltp]) func aNewcomerAfterTheLossTimeout(mode: UniverseSettings.ArtnetMerge) {
        var zero = ArtNetUniverseState()
        _ = zero.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode, holdsOnLoss: false)
        _ = zero.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 3, merge: mode, holdsOnLoss: false)
        #expect(zero.slots?.prefix(2) == [0, 0] && zero.notice != .mergeJoined, "\(mode), go to zero")

        var hold = ArtNetUniverseState()
        _ = hold.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode)
        _ = hold.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 3, merge: mode)
        #expect(hold.merging && hold.notice == .mergeJoined, "\(mode), hold: B joins")
        _ = hold.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 4.4, merge: mode)
        #expect(hold.merging, "\(mode): A silent 4.4 s of 4.5")
        _ = hold.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 4.6, merge: mode)
        #expect(!hold.merging && hold.slots?.prefix(2) == [0, 0] && hold.lastSource == "10.0.0.2", "\(mode): A left at 4.5 s, not 10 s")

        var resumed = ArtNetUniverseState()
        _ = resumed.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode)
        _ = resumed.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 3, merge: mode)
        _ = resumed.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 4, merge: mode)  // A sends again before 4.5 s
        for t in stride(from: 5.0, through: 12, by: 1) { _ = resumed.apply(Self.frame([0, 0]), from: "10.0.0.2", at: t, merge: mode) }
        #expect(resumed.merging, "\(mode): A resumed at 4 s: a member, held 10 s from then (to 14 s)")

        var member = ArtNetUniverseState()
        _ = member.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 0, merge: mode)
        _ = member.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 0.1, merge: mode)
        _ = member.apply(Self.frame([255, 5]), from: "10.0.0.1", at: 1, merge: mode)
        for t in stride(from: 2.0, through: 10.5, by: 0.5) { _ = member.apply(Self.frame([0, 0]), from: "10.0.0.2", at: t, merge: mode) }
        #expect(member.merging, "\(mode): a member silent 9.5 s is still held")
        _ = member.apply(Self.frame([0, 0]), from: "10.0.0.2", at: 11.2, merge: mode)
        #expect(!member.merging, "\(mode): left after the 10 s hold")
    }

    /// One source silent past the hold, dropped by a streaming third address's packet, which then joins: the leave is
    /// reported before the join.
    @Test func aLeaveAndAJoinInOnePacketAreBothReported() {
        var table = Self.table(.htp)
        _ = table.apply(artnet: Self.frame([200]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([50]), from: "10.0.0.2", at: 0.1)
        for t in stride(from: 0.5, through: 9.5, by: 0.5) {
            _ = table.apply(artnet: Self.frame([50]), from: "10.0.0.2", at: t)
            _ = table.apply(artnet: Self.frame([90]), from: "10.0.0.3", at: t + 0.01)  // ignored while two merge
        }
        _ = table.takeNotices()
        _ = table.apply(artnet: Self.frame([90]), from: "10.0.0.3", at: 10.2)
        let notices = table.takeNotices()
        #expect(notices.map(\.kind) == [.mergeLeft, .mergeJoined] && notices.map(\.other) == ["10.0.0.1", "10.0.0.3"])
    }

    /// A cancel from a third address does nothing in a merge mode either.
    @Test func cancelFromAThirdAddressDoesNothing() {
        var table = Self.table(.htp)
        let a0 = UniverseID(.artnet, 0)
        _ = table.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        table.cancelMerge(from: "10.0.0.9", at: 0.2)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.3)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 60] && table.status(for: a0, at: 0.3).source == "10.0.0.1 + 10.0.0.2 (HTP)")
    }

    /// Changing the mode resets nothing: the two live senders carry over, the merged frame starts as what was shown (HTP:
    /// the maximum at once), and back to standby the first of the two is in control.
    @Test func aModeChangeCarriesTheSendersOver() {
        let a0 = UniverseID(.artnet, 0)
        var table = Self.table(.standby)
        _ = table.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 0])
        var s = UniverseSettings(for: a0)
        s.artnetMerge = .ltp
        table.configure([a0: s], at: 0.2)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 0], "standby→ltp: what was shown")
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.3)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 0], "B's frame is its baseline: unchanged, it takes nothing")
        _ = table.apply(artnet: Self.frame([0, 61]), from: "10.0.0.2", at: 0.4)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 61])
        s.artnetMerge = .htp
        table.configure([a0: s], at: 0.5)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 61] && table.status(for: a0, at: 0.5).source == "10.0.0.1 + 10.0.0.2 (HTP)", "ltp→htp: the maximum at once")
        s.artnetMerge = .standby
        table.configure([a0: s], at: 0.6)
        #expect(table.slots(for: a0)?.prefix(2) == [200, 0] && table.status(for: a0, at: 0.6).source == "10.0.0.1 (10.0.0.2 standby)", "htp→standby: the first in control")
    }

    /// The paired case: a universe fed by sACN at a priority above Art-Net's 100 and by two Art-Net senders. Changing the
    /// Art-Net mode leaves the sACN merger alone: sACN stays in control (it used to be flushed, and Art-Net won for about
    /// a second).
    @Test func aModeChangeLeavesSACNAlone() {
        let a0 = UniverseID(.artnet, 0)
        var table = UniverseTable()
        var s = UniverseSettings(for: a0)
        s.protocols = .both
        table.configure([a0: s], at: 0)
        _ = table.apply(artnet: Self.frame([10]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([20]), from: "10.0.0.2", at: 0.05)
        _ = table.apply(sacn: SACNData(cid: [UInt8](repeating: 7, count: 16), sourceName: "Desk", priority: 150, universe: 1, slots: [99]), at: 0.1)
        #expect(table.slots(for: a0)?[0] == 99)
        s.artnetMerge = .htp
        table.configure([a0: s], at: 0.2)
        #expect(table.slots(for: a0)?[0] == 99, "sACN at 150 stays in control")
    }

    /// A pair keyed on sACN: `S 1` merges the Art-Net senders of wire `A 0.0.0`. GoodOutput for port-address 0 comes from
    /// `S 1`, and the bare wire entry merges with it (no conflict, no "standby" text).
    @Test func aPairKeyedOnSACNMergesAndReportsOnTheWirePort() {
        let s1 = UniverseID(.sacn, 1), a0 = UniverseID(.artnet, 0)
        var table = UniverseTable()
        var s = UniverseSettings(for: s1)
        s.protocols = .both
        s.artnetMerge = .ltp
        table.configure([s1: s], at: 0)
        _ = table.apply(artnet: Self.frame([200, 0]), from: "10.0.0.1", at: 0)
        _ = table.apply(artnet: Self.frame([0, 60]), from: "10.0.0.2", at: 0.1)
        #expect(table.status(for: s1, at: 0.1).source == "10.0.0.1 + 10.0.0.2 (LTP)")
        #expect(table.artnetMerge(0) == (true, true))
        #expect(table.status(for: a0, at: 0.1).source == "10.0.0.1 + 10.0.0.2 (LTP)" && !table.status(for: a0, at: 0.1).conflict)
        #expect(!table.takeNotices().contains { $0.kind == .secondSender })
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
