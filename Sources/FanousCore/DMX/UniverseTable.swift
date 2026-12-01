// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

/// E1.31 §6.7.2 sequence rule (also applied to Art-Net sequence numbers):
/// a packet is out of sequence when (new − last) as Int8 is in −19…0.
public struct SequenceGate: Sendable, Equatable {
    private var last: UInt8?

    public init() {}

    public mutating func accept(_ sequence: UInt8) -> Bool {
        defer { last = sequence }
        guard let last else { return true }
        let diff = Int8(bitPattern: sequence &- last)
        return !(diff <= 0 && diff > -20)
    }
}

/// One sACN universe: sources keyed by CID, highest priority wins, equal
/// priorities LTP by arrival, 2.5 s timeout (ADR-0009).
public struct SACNUniverseMerger: Sendable {
    public struct Source: Sendable, Equatable {
        public var cid: [UInt8]
        public var name: String
        public var priority: UInt8
        public var lastSeen: TimeInterval
        public var slots: [UInt8]
        var gate = SequenceGate()

        mutating func take(_ packet: SACNData, at time: TimeInterval) -> Bool {
            guard gate.accept(packet.sequence) else { return false }
            name = packet.sourceName
            priority = packet.priority
            lastSeen = time
            UniverseTable.fill(&slots, with: packet.slots)
            return true
        }
    }

    public static let timeout: TimeInterval = 2.5
    /// Sources tracked per universe (B271): enough for any rig's main, backup and a few nodes. A new source with a full
    /// set replaces the lowest-priority source that is not the winner (the oldest on a tie) when its priority is strictly
    /// higher, and is refused otherwise; a place also frees when a source times out.
    public static let maxSources = 16
    public private(set) var sources: [[UInt8]: Source] = [:]
    /// New sources refused, and sources replaced, by `maxSources`; `UniverseTable` collects them.
    var refused = 0
    var replaced = 0

    public init() {}

    /// Returns false when the packet was rejected (preview, non-DMX start code, out of sequence, too many sources).
    public mutating func apply(_ packet: SACNData, at time: TimeInterval) -> Bool {
        guard packet.startCode == 0, !packet.isPreview else { return false }
        if packet.isTerminated {
            sources[packet.cid] = nil
            return true
        }
        if sources.index(forKey: packet.cid) == nil, sources.count >= Self.maxSources {
            // The winner is never replaced, and the merge (highest or htp) is the one without the cap: the replaced
            // source has a lower priority than the newcomer, so it would not be merged or win next to it. A scan of 16,
            // only for a new source with a full set; a flood below every tracked priority is refused.
            let winner = self.winner?.cid
            var weakest: Source?
            for source in sources.values where source.cid != winner {
                if let w = weakest, (w.priority, w.lastSeen) <= (source.priority, source.lastSeen) { continue }
                weakest = source
            }
            guard let weakest, packet.priority > weakest.priority else {
                refused += 1
                return false
            }
            sources[weakest.cid] = nil
            replaced += 1
        }
        // in place: a copy taken out and stored back would copy the dictionary on every packet
        return sources[packet.cid, default: Source(cid: packet.cid, name: packet.sourceName, priority: packet.priority, lastSeen: time, slots: [])]
            .take(packet, at: time)
    }

    public mutating func expire(at time: TimeInterval) {
        // a new dictionary only when a source timed out (B307: one per universe per tick before)
        if sources.values.contains(where: { time - $0.lastSeen > Self.timeout }) {
            sources = sources.filter { time - $0.value.lastSeen <= Self.timeout }
        }
    }

    public var winner: Source? {
        sources.values.max { a, b in a.priority != b.priority ? a.priority < b.priority : a.lastSeen < b.lastSeen }
    }

    public var slots: [UInt8]? { winner?.slots }

    /// The sources at the highest priority, oldest first.
    private var top: [Source] {
        guard let priority = winner?.priority else { return [] }
        return sources.values.filter { $0.priority == priority }.sorted { $0.lastSeen < $1.lastSeen }
    }

    /// `highest`: the winner's slots. `htp`: the sources at the highest priority merged, highest value per slot.
    public func slots(_ mode: UniverseSettings.PriorityMode) -> [UInt8]? {
        let top = mode == .htp ? self.top : []
        guard top.count > 1 else { return slots }
        return top.dropFirst().reduce(top[0].slots) { merged, source in zip(merged, source.slots).map { Swift.max($0, $1) } }
    }

    /// `slots(mode)` maxed into `out` in place, slot by slot (B307: no array per packet): `highest` the winner's, `htp`
    /// every source at the highest priority. Into zeros it gives `slots(mode)`; into Art-Net's slots, their HTP merge.
    func max(into out: inout [UInt8], _ mode: UniverseSettings.PriorityMode) {
        guard let winner else { return }
        out.withUnsafeMutableBufferPointer { out in
            func merge(_ slots: [UInt8]) {
                var i = 0
                while i < Swift.min(out.count, slots.count) {
                    out[i] = Swift.max(out[i], slots[i])
                    i += 1
                }
            }
            if mode == .htp {
                for source in sources.values where source.priority == winner.priority { merge(source.slots) }
            } else {
                merge(winner.slots)
            }
        }
    }

    /// What `sourceName(mode)` is made of, without making it: the winner's priority and its name, or (`htp`) each source
    /// at that priority with its CID, as one sum of hashes (B307: the text is made again only when this changes; the CID
    /// is in it because the text orders the names by CID).
    func nameKey(_ mode: UniverseSettings.PriorityMode) -> (priority: UInt8, names: Int)? {
        guard let winner else { return nil }
        guard mode == .htp else { return (winner.priority, winner.name.hashValue) }
        var names = 0
        for source in sources.values where source.priority == winner.priority {
            var hasher = Hasher()
            hasher.combine(source.cid)
            hasher.combine(source.name)
            names &+= hasher.finalize()
        }
        return (winner.priority, names)
    }

    /// "Console A (p100)", or "Console A + Console B (p100)" for an HTP merge, the names in CID order (B307: fixed, not
    /// the order of the last packets, so the text changes only with the sources).
    public func sourceName(_ mode: UniverseSettings.PriorityMode) -> String {
        guard let winner else { return "" }
        let names = mode == .htp ? top.sorted { $0.cid.lexicographicallyPrecedes($1.cid) }.map(\.name) : [winner.name]
        return "\(names.joined(separator: " + ")) (p\(winner.priority))"
    }
}

/// Two Art-Net senders on one port-address (B306): one owns the universe, the other is its standby. Senders are keyed
/// by address and Physical port (Art-Net 4, Data Merging: two inputs of one node are two sources), each with its own
/// sequence gate and frame. The standby's packets are parsed, sequence-checked and count as received (the universe is
/// not lost while it streams), but only the owner's frame applies. Who owns is `owner(of:current:at:takeover:)`, the one
/// place the rule lives: first-come, and the standby takes over once the owner has been silent for `takeover` (the
/// universe's loss timeout, at least `refreshFloor`), then keeps it: the old owner, back, is the standby. A non-owner
/// silent that long leaves, freeing its place. A third sender is ignored and counted. Edges: a console that changes its
/// Physical value is a new sender (with a standby present, a third, ignored until the old key leaves); two senders behind
/// one address and Physical value (a NAT) are one sender. Not the spec's HTP merge: on this fixture it would mix a 16-bit
/// value's coarse byte from one console with the fine byte from the other, take the higher clip number, and let one
/// console's Blackout beat the other's Normal. ArtAddress AcCancelMerge from one of the two senders hands it control at its
/// next packet (`cancelMerge`); the rest of ArtAddress is ignored. A frame is 512 bytes per sender, written in place: no
/// allocation per packet once both senders are known.
public struct ArtNetUniverseState: Sendable, Equatable {
    /// An owner and a standby.
    public static let maxSenders = 2
    /// The shortest silence after which the standby takes over: an Art-Net input that is active but not changing
    /// re-transmits its last frame only "at approximately 4-second intervals" (Art-Net 4, ArtDmx), so an idle main must
    /// not lose the universe to a streaming backup at the default 2.5 s loss timeout.
    public static let refreshFloor: TimeInterval = 4.5
    fileprivate struct Sender: Equatable {
        var host: String
        var physical: UInt8
        var gate = SequenceGate()
        /// The last packet that passed the sequence gate: an owner whose packets are all refused loses the universe.
        var lastSeen: TimeInterval = 0
        var frame = [UInt8](repeating: 0, count: 512)
        /// A merge (B502, ours): this sender was alone and silent past the loss timeout when a newcomer joined; it leaves
        /// after the takeover time from its last packet, not the 10 s hold, unless it sends again.
        var provisional = false

        /// Sequence 0 means "not used" (Art-Net 4): accepted without touching the gate.
        mutating func take(_ packet: ArtDmx, at time: TimeInterval) -> Bool {
            guard packet.sequence == 0 || gate.accept(packet.sequence) else { return false }
            lastSeen = time
            provisional = false
            UniverseTable.fill(&frame, with: packet.data)
            return true
        }

        /// `take` for LTP: every slot that differs from this sender's previous frame is written into `merged` too.
        mutating func take(_ packet: ArtDmx, at time: TimeInterval, ltpInto merged: inout [UInt8]) -> Bool {
            guard packet.sequence == 0 || gate.accept(packet.sequence) else { return false }
            lastSeen = time
            provisional = false
            frame.withUnsafeMutableBufferPointer { frame in
                merged.withUnsafeMutableBufferPointer { out in
                    packet.data.withUnsafeBufferPointer { data in
                        var i = 0
                        while i < 512 {
                            let value = i < data.count ? data[i] : 0
                            if value != frame[i] {
                                frame[i] = value
                                out[i] = value
                            }
                            i += 1
                        }
                    }
                }
            }
            return true
        }

        var name: String { physical == 0 ? host : "\(host) input \(physical)" }
    }
    private var senders: [Sender] = []
    /// Index of the owner in `senders`; nil before the first sender.
    private var ownerIndex: Int?
    /// AcCancelMerge from `host` (B306), pending until the next ArtDmx decides who controls the universe.
    private struct Cancel: Equatable {
        var host: String
        var at: TimeInterval
        var lapse: TimeInterval
    }
    private var cancel: Cancel?
    /// A cancel that sees no ArtDmx of its sender within this long lapses (`UniverseTable.cancelLapse` for tests).
    public static let cancelLapse: TimeInterval = 3
    /// What happened that the operator is told (`UniverseTable.takeNotices`): a second sender joined, a cancel or the
    /// owner's silence moved control (`silence`: how long the old owner was silent). Cleared by the table.
    var notice: UniverseTable.Notice.Kind?
    var silence: TimeInterval = 0
    /// Two senders: an owner and a standby, which Art-Net cannot rank (the live document's `conflict`).
    public var conflict: Bool { mode == .standby && senders.count == 2 }

    /// Two senders merged (`htp`, `ltp`): ArtPollReply's GoodOutput "merging" bit (B502).
    public var merging: Bool { mode != .standby && senders.count == 2 }
    /// The universe's setting at the last packet (B502).
    private var mode = UniverseSettings.ArtnetMerge.standby
    /// The merged frame in `htp` and `ltp`, made at the first packet in one of them and written in place.
    private var merged: [UInt8] = []
    /// After AcCancelMerge in a merge mode (B502, ours): the canceller is the only source and every other address is
    /// discarded while the canceller is live; the discard ends when the canceller has been silent for `mergeHold`, or
    /// when the mode is changed. `discardedName`: the sender the cancel left out, for the source text.
    private struct Who: Equatable {
        var host: String
        var physical: UInt8
    }
    private var canceller: Who?
    private var discardedName = ""
    /// The name of the other sender in the last merge notice (joined, left).
    var noticeOther = ""
    /// A sender that left the merge in the same packet a newcomer joined (one silent past the hold, dropped by a third
    /// address's packet): its leave is reported before the join (B502); empty when none.
    var leftBeforeJoin = ""
    /// A source silent this long leaves a merge, which then exits ("held in the merge buffer for 10 seconds": Art-Net 4,
    /// Document Revision 1.4dp, printed page 66).
    public static let mergeHold: TimeInterval = 10
    /// Packets of a third sender ignored; `UniverseTable` collects them.
    var ignored = 0
    /// Whether the owner has delivered a frame.
    private var owned = false
    /// The owner's frame.
    public var slots: [UInt8]? {
        guard owned else { return nil }
        return mode == .standby ? ownerIndex.map { senders[$0].frame } : merged
    }
    /// When the owner's last frame was applied.
    public private(set) var lastSeen: TimeInterval = 0
    /// The owner, and the standby while there is one: "10.0.0.1 (10.0.0.2 standby)".
    public private(set) var lastSource = ""

    public init() {}

    /// The owner rule (B306), and the only place it lives: the current owner keeps the universe until it has been silent
    /// for `takeover` and another sender has not; then that one owns it. The first sender owns it from the start.
    fileprivate static func owner(of senders: [Sender], current: Int?, at time: TimeInterval, takeover: TimeInterval) -> Int? {
        guard let current else { return senders.isEmpty ? nil : 0 }
        guard time - senders[current].lastSeen > takeover else { return current }
        return senders.indices.first { $0 != current && time - senders[$0].lastSeen <= takeover } ?? current
    }

    /// True for a packet of the owner or the standby (the universe is receiving; only the owner's frame applies), false
    /// for a third sender's (ignored) or one out of sequence. `timeout`: the universe's loss timeout; the standby takes
    /// over after `max(timeout, refreshFloor)` of the owner's silence.
    public mutating func apply(
        _ packet: ArtDmx, from source: String, at time: TimeInterval, timeout: TimeInterval = UniverseSettings.defaultLossTimeout,
        merge: UniverseSettings.ArtnetMerge = .standby, holdsOnLoss: Bool = true
    ) -> Bool {
        setMode(merge)
        if merge != .standby {
            return applyMerging(packet, from: source, at: time, loss: timeout, takeover: max(timeout, Self.refreshFloor), holdsOnLoss: holdsOnLoss)
        }
        let takeover = max(timeout, Self.refreshFloor)
        let owner = ownerIndex
        var changed = dropSilentStandby(at: time, takeover: takeover)  // a newcomer may take its place
        func isSender(_ s: Sender) -> Bool { s.host == source && s.physical == packet.physical }
        var index = senders.firstIndex(where: isSender)
        if index == nil, senders.count < Self.maxSenders {
            senders.append(Sender(host: source, physical: packet.physical))
            index = senders.count - 1
            changed = true
            cancel = nil  // a cancel was asked of the pair before this one
        }
        guard let found = index else {
            ignored += 1
            return false
        }
        let accepted = senders[found].take(packet, at: time)
        if changed, senders.count == 2 { notice = .secondSender }
        if let pending = cancel {
            // ours: only the asking console's own next packet takes control (`cancelMerge` takes a cancel only from one of
            // the two senders)
            if time - pending.at > pending.lapse || senders.count < 2 {
                cancel = nil
            } else if accepted, senders[found].host == pending.host {
                cancel = nil
                if ownerIndex != found {
                    ownerIndex = found
                    notice = .takenByCancel
                }
            }
        }
        let before = ownerIndex
        let silent = ownerIndex.map { time - senders[$0].lastSeen } ?? 0
        ownerIndex = Self.owner(of: senders, current: ownerIndex, at: time, takeover: takeover)
        if before != nil, ownerIndex != before {
            notice = .takenByTimeout
            silence = silent
        }
        if dropSilentStandby(at: time, takeover: takeover) { changed = true }  // the old owner after a takeover
        if changed || ownerIndex != owner { updateSource() }
        guard accepted else { return false }
        if let owner = ownerIndex, isSender(senders[owner]) {
            owned = true
            lastSeen = time
        }
        return true
    }

    private mutating func updateSource() {
        guard let owner = ownerIndex else { return }
        lastSource = senders.count == 2 ? "\(senders[owner].name) (\(senders[1 - owner].name) standby)" : senders[owner].name
    }

    /// The sender that does not own the universe leaves once it has been silent for `takeover`; true when one left. A
    /// pending cancel goes with the pair it was asked of.
    private mutating func dropSilentStandby(at time: TimeInterval, takeover: TimeInterval) -> Bool {
        guard senders.count == 2, let owner = ownerIndex, time - senders[1 - owner].lastSeen > takeover else { return false }
        senders.remove(at: 1 - owner)
        ownerIndex = 0
        cancel = nil
        return true
    }

    /// The table's tick: a standby silent for the takeover time leaves, so a universe whose consoles both stopped no
    /// longer reports two senders (`conflict`, the source text).
    mutating func expire(at time: TimeInterval, timeout: TimeInterval) {
        if mode != .standby {
            // a merge: a source silent for `mergeHold` leaves at the tick too, so a stopped pair stops reading "A + B"
            dropSilentMergeSources(at: time, takeover: max(timeout, Self.refreshFloor))
            return
        }
        if dropSilentStandby(at: time, takeover: max(timeout, Self.refreshFloor)) { updateSource() }
    }

    /// ArtAddress AcCancelMerge from `host` (ours): only where `host` is one of the universe's two senders does its next
    /// ArtDmx take control. A cancel from any other address does nothing here: honoured from a third party, it would
    /// hand control to whichever sender came next, so a host repeating it could swap control many times a second, and a
    /// backup's one cancel would move universes where it is not a sender at all.
    public mutating func cancelMerge(from host: String, at time: TimeInterval, lapse: TimeInterval = Self.cancelLapse) {
        guard senders.count == 2, senders.contains(where: { $0.host == host }) else { return }
        cancel = Cancel(host: host, at: time, lapse: lapse)
    }

    /// Whether `host` is the standby, for the "DMX receiving" line.
    public func isStandby(_ host: String) -> Bool {
        guard senders.count == 2, let owner = ownerIndex else { return false }
        return senders[1 - owner].host == host
    }

    /// `htp` and `ltp` (B502): two senders merged per slot into `merged`, a third ignored and counted. Our rules where the
    /// specification is silent or we depart from its letter (DESIGN §6.5a):
    /// - LTP (the specification names it, it does not define it; our reading): a packet writes into the merge the slots
    ///   that differ from its sender's own previous frame; a joining sender's first frame only sets that baseline and
    ///   writes nothing, so a console that boots with zeros does not black the universe.
    /// - An only source (alone, after the other left, or after a cancel) shows its full frame.
    /// - A source silent for `mergeHold` leaves, at a packet or the tick; both silent: the one seen last stays and the
    ///   last merge result holds.
    /// - AcCancelMerge (from one of the two senders only, `cancelMerge`): the asker's next accepted packet makes it the
    ///   only source; every other address is discarded (counted as received, not applied) while it is live.
    /// `takeover`: the universe's standby takeover time; a LONE sender silent that long is no longer a sender.
    /// `loss`: the universe's loss timeout; `holdsOnLoss`: whether its loss handling keeps the last values on stage.
    private mutating func applyMerging(
        _ packet: ArtDmx, from source: String, at time: TimeInterval, loss: TimeInterval, takeover: TimeInterval, holdsOnLoss: Bool
    ) -> Bool {
        if merged.isEmpty { merged = [UInt8](repeating: 0, count: 512) }
        func isSender(_ s: Sender) -> Bool { s.host == source && s.physical == packet.physical }
        var changed = dropSilentMergeSources(at: time, takeover: takeover)
        if let c = canceller, !(c.host == source && c.physical == packet.physical) {
            return true  // discarded: the universe is receiving, nothing applies (the text names the sender the cancel left out)
        }
        var index = senders.firstIndex(where: isSender)
        if index == nil, senders.count == 1, time - senders[0].lastSeen > takeover {
            // a sender that was alone and has been silent for the takeover time gives way (the 10 s hold is for a source
            // that fails while merging): the newcomer is an only source with its full frame, not a join merged with the
            // old frame (that showed an old look and clip after the universe went lost). A lone sender on its 4 s
            // keep-alive stays a sender (`refreshFloor`).
            senders.removeAll()
            changed = true
        } else if index == nil, senders.count == 1, time - senders[0].lastSeen > loss {
            // ours: the lone sender is past the loss timeout. Where the loss handling replaced its frame (not "hold last
            // values"), it gives way at once: a frame the universe already dropped never comes back. Where the frame is
            // held, the newcomer joins, but the old sender does not earn the 10 s hold from that join: it leaves after the
            // takeover time from its own last packet, unless it sends again first
            if holdsOnLoss {
                senders[0].provisional = true
            } else {
                senders.removeAll()
                changed = true
            }
        }
        var joined = false
        if index == nil, senders.count < Self.maxSenders {
            senders.append(Sender(host: source, physical: packet.physical))
            index = senders.count - 1
            changed = true
            joined = senders.count == 2
        }
        guard var found = index else {
            ignored += 1
            return false
        }
        let ltp = mode == .ltp
        let accepted = ltp && senders.count == 2 && !joined
            ? senders[found].take(packet, at: time, ltpInto: &merged) : senders[found].take(packet, at: time)
        // one source silent past the hold, dropped by a streaming third address's packet that then joins: the leave is kept
        // for the table to report before the join
        if joined, notice == .mergeLeft { leftBeforeJoin = noticeOther }
        if joined {
            notice = .mergeJoined
            noticeOther = senders[found].name
        }
        if let pending = cancel, time - pending.at > pending.lapse || senders.count < 2 {
            cancel = nil
        } else if let pending = cancel, accepted, senders[found].host == pending.host {
            cancel = nil
            let other = 1 - found
            discardedName = senders[other].name
            canceller = Who(host: senders[found].host, physical: senders[found].physical)
            senders.remove(at: other)
            found = 0
            changed = true
            notice = .takenByCancel
        }
        if changed { updateMergeSource() }
        guard accepted else { return false }
        if senders.count == 1 {
            UniverseTable.fill(&merged, with: senders[0].frame)  // the only source: its full frame
        } else if !ltp {
            maxIntoMerged()
        }
        // LTP with two: the changes are in `merged` already; a join only set its baseline
        owned = true
        lastSeen = time
        return true
    }

    private mutating func maxIntoMerged() {
        senders[0].frame.withUnsafeBufferPointer { a in
            senders[1].frame.withUnsafeBufferPointer { b in
                merged.withUnsafeMutableBufferPointer { out in
                    var i = 0
                    while i < 512 {
                        out[i] = Swift.max(a[i], b[i])
                        i += 1
                    }
                }
            }
        }
    }

    private mutating func updateMergeSource() {
        guard let first = senders.first else {
            lastSource = ""  // the canceller's discard ended with no sender left: nothing names a source
            return
        }
        if senders.count == 2 {
            lastSource = "\(first.name) + \(senders[1].name) (\(mode == .ltp ? "LTP" : "HTP"))"
        } else if canceller != nil, !discardedName.isEmpty {
            lastSource = "\(first.name) (\(discardedName) discarded)"
        } else {
            lastSource = first.name
        }
    }

    /// A merge source silent for `mergeHold` leaves; the other, if live, is the only source and shows its full frame.
    /// Both silent: the one seen last stays and the last merge result holds. The canceller leaving ends a discard.
    /// True when the senders changed.
    @discardableResult
    private mutating func dropSilentMergeSources(at time: TimeInterval, takeover: TimeInterval) -> Bool {
        // a provisional sender (it never sent in this merge) leaves after the takeover time, a member after the 10 s hold
        func gone(_ s: Sender) -> Bool { time - s.lastSeen > (s.provisional ? takeover : Self.mergeHold) }
        guard senders.contains(where: gone) else { return false }
        if senders.count == 2, senders.allSatisfy(gone) {
            let older = senders[0].lastSeen < senders[1].lastSeen ? 0 : 1
            noticeOther = senders[older].name
            senders.remove(at: older)
            notice = .mergeStopped
        } else if senders.count == 2 {
            let leaver = gone(senders[0]) ? 0 : 1
            noticeOther = senders[leaver].name
            senders.remove(at: leaver)
            UniverseTable.fill(&merged, with: senders[0].frame)  // the survivor alone: the visible jump
            notice = .mergeLeft
        } else if let c = canceller, senders[0].host == c.host, senders[0].physical == c.physical {
            senders.removeAll()  // the canceller silent: the discard ends, the next sender is the only source
        } else {
            return false  // one sender, silent: it stays, its frame holds
        }
        if let c = canceller, !senders.contains(where: { $0.host == c.host && $0.physical == c.physical }) {
            canceller = nil
            discardedName = ""
        }
        updateMergeSource()
        return true
    }

    /// The universe's mode changed (B502): nothing is flushed. The senders carry over, each last frame its baseline; the
    /// merged frame starts as what was shown (HTP: the maximum at once); back to `standby`, the first of the two is in
    /// control. A discard ends.
    mutating func setMode(_ new: UniverseSettings.ArtnetMerge) {
        guard new != mode else { return }
        let shown = slots
        let old = mode
        mode = new
        canceller = nil
        discardedName = ""
        cancel = nil
        if new == .standby {
            if !senders.isEmpty { ownerIndex = old == .standby ? ownerIndex : 0 }
            updateSource()
            return
        }
        if merged.isEmpty { merged = [UInt8](repeating: 0, count: 512) }
        if old == .standby, let owner = ownerIndex, owner != 0, senders.count == 2 { senders.swapAt(0, 1) }  // the owner first
        ownerIndex = nil
        if new == .htp, senders.count == 2 {
            maxIntoMerged()
        } else if let shown {
            UniverseTable.fill(&merged, with: shown)
        }
        updateMergeSource()
    }

    /// Whether `source` (an address) is the owner or the standby.
    /// While a canceller holds a merge, every address is "tracked": a discarded sender's packets count as received, and
    /// its "DMX receiving" pair must not be forgotten at each tick and logged again (B502); the pairs go when it ends.
    public func tracks(_ source: String) -> Bool { canceller != nil || senders.contains { $0.host == source } }
}

public struct UniverseStatus: Equatable, Sendable {
    public var universe: UniverseID
    public var active: Bool
    public var lastSeen: TimeInterval
    public var packets: Int
    public var source: String
    /// Two Art-Net senders: one in control, one standby (B306).
    public var conflict = false
    /// What the caps did on this universe since the engine started; nil when nothing (B347).
    public var limits: UniverseLimits?
}

/// What the per-universe caps did on one universe since the engine started, for the live document (B347): per kind a
/// count and when the last one was counted (on the tick; 0 = never).
public struct UniverseLimits: Equatable, Sendable {
    public struct Count: Equatable, Sendable {
        public var count = 0
        public var at: TimeInterval = 0
        mutating func add(_ n: Int, at time: TimeInterval) { (count, at) = (count + n, time) }
    }
    /// Packets of new sACN sources refused (`SACNUniverseMerger.maxSources`), sACN sources replaced by a higher-priority
    /// newcomer, and packets of a third Art-Net sender ignored (`ArtNetUniverseState`: a universe takes two).
    public var sourcesRefused = Count(), sourcesReplaced = Count(), sendersIgnored = Count()
    var isEmpty: Bool { self == UniverseLimits() }
}

/// All received universes, both transports, routed by the per-universe settings (B28): a wire packet feeds its own
/// universe (unless that one listens only to the other transport) and every universe that has it as its `pair`.
/// Used on the DMX queue; copies are cheap enough for the UI's 20 Hz snapshots.
/// At most `maxEntries` universes hold state (B271): one the patch or the settings use always gets in; any other (heard,
/// nothing patched: the Patch screen's warning, the DMX monitor) only while fewer are held, and such a universe is
/// forgotten once it has been silent for its loss timeout while the table is full.
public struct UniverseTable: Sendable {
    public static let maxEntries = 256
    private struct Entry: Sendable {
        var artnet = ArtNetUniverseState()
        var sacn = SACNUniverseMerger()
        var packets = 0
        var lastSeen: TimeInterval = 0
        var slots: [UInt8]?
        var source = ""
        /// What `source` was made from (B307: the text is made again only when one of these changes, not per packet).
        var sourceKey: SourceKey?
        var limits = UniverseLimits()
    }
    private enum From: Equatable { case none, artnet, sacn, merged }
    private struct SourceKey: Equatable {
        var from: From
        var artnet: String
        var sacn: (priority: UInt8, names: Int)?
        var mode: UniverseSettings.PriorityMode
        static func == (a: SourceKey, b: SourceKey) -> Bool {
            a.from == b.from && a.artnet == b.artnet && a.mode == b.mode && a.sacn?.priority == b.sacn?.priority && a.sacn?.names == b.sacn?.names
        }
    }
    /// The universes the last `feed` fed, kept so a packet does not allocate a new array (B307).
    private var fed: [UniverseID] = []
    /// `expire`'s list of the universes held, kept between ticks (B307).
    private var ids: [UniverseID] = []
    /// Changed through `values[index]` on the DMX path: an optional-chained change (`entries[id]?.packets += 1`) costs
    /// allocations each time, an index or `default:` none (measured, B307).
    private var entries: [UniverseID: Entry] = [:]
    public private(set) var settings: [UniverseID: UniverseSettings] = [:]
    /// Wire universe → the universes with settings it feeds.
    private var routes: [UniverseID: [UniverseID]] = [:]
    /// Senders a universe accepts (its `interface`); no entry = every sender.
    private var filters: [UniverseID: [IPv4Subnet]] = [:]
    /// The universes the patch uses: always held, never forgotten.
    public var patched: Set<UniverseID> = []
    /// What the caps did since the last `takeRefused()`.
    public struct Refusals: Equatable, Sendable {
        /// Packets of universes refused by `maxEntries`, of new sACN sources refused by `SACNUniverseMerger.maxSources`,
        /// sACN sources replaced by a higher-priority newcomer, and packets of a third Art-Net sender ignored (an owner
        /// and a standby, `ArtNetUniverseState.maxSenders`).
        public var universes = 0, sources = 0, replaced = 0, senders = 0
        public init() {}
        public var isEmpty: Bool { self == Refusals() }
        public mutating func add(_ other: Refusals) {
            (universes, sources, replaced, senders) = (universes + other.universes, sources + other.sources, replaced + other.replaced, senders + other.senders)
        }
    }
    private var refused = Refusals()
    /// Packets of universes refused by `maxEntries` since the engine started, and when the last one was (B347).
    public private(set) var universesRefused = (packets: 0, at: TimeInterval(0))

    public init() {}

    private func isKept(_ id: UniverseID) -> Bool { patched.contains(id) || settings[id] != nil || routes[id] != nil }

    /// What the caps refused or replaced since the last call (sources: up to the last `expire`).
    public mutating func takeRefused() -> Refusals {
        defer { refused = Refusals() }
        return refused
    }

    /// Whether the universe is held and `source` still feeds it: an sACN source by name, an Art-Net sender by address.
    public func has(_ id: UniverseID, source: String, sacn: Bool) -> Bool {
        guard let entry = entries[id] else { return false }
        return sacn ? entry.sacn.sources.values.contains { $0.name == source } : entry.artnet.tracks(source)
    }

    public func settings(for id: UniverseID) -> UniverseSettings { settings[id] ?? UniverseSettings(for: id) }

    public mutating func configure(_ settings: [UniverseID: UniverseSettings], at time: TimeInterval) {
        // a universe fed from other wire universes starts clean (sequence numbers differ per wire universe)
        for id in entries.keys {
            let (old, new) = (self.settings(for: id), settings[id] ?? UniverseSettings(for: id))
            if old.protocols != new.protocols || old.pair != new.pair {
                entries[id]?.artnet = ArtNetUniverseState()
                entries[id]?.sacn = SACNUniverseMerger()
            } else if old.artnetMerge != new.artnetMerge {
                // B502: the Art-Net senders carry over into the new mode; sACN is untouched
                entries[id]?.artnet.setMode(new.artnetMerge)
            }
        }
        self.settings = settings
        routes = [:]
        for (id, s) in settings {
            for transport in [UniverseID.Transport.artnet, .sacn] where s.listens(to: transport) {
                routes[s.wire(of: id, over: transport), default: []].append(id)
            }
        }
        for id in entries.keys { refresh(id, at: time) }
    }

    /// Per universe with an interface: the subnets of that interface (empty when it is not present).
    public mutating func setFilters(_ filters: [UniverseID: [IPv4Subnet]]) { self.filters = filters }

    private func accepts(_ id: UniverseID, from sender: String) -> Bool {
        guard let subnets = filters[id] else { return true }
        return subnets.contains { $0.contains(sender) }
    }

    /// The universes the packet fed (empty: wrong interface, out of sequence, or nobody listens).
    public mutating func apply(artnet packet: ArtDmx, from source: String, at time: TimeInterval) -> [UniverseID] {
        let fed = feed(packet.universeID, from: source, at: time) { $0.artnet.apply(packet, from: source, at: time, timeout: $1.lossTimeout, merge: $1.artnetMerge, holdsOnLoss: $1.holdOnLoss == .hold) }
        // a second sender joined, a cancel moved control: by index, see `entries` (B307); appends only on such an event
        for id in fed {
            guard let i = entries.index(forKey: id), let kind = entries.values[i].artnet.notice else { continue }
            entries.values[i].artnet.notice = nil
            if !entries.values[i].artnet.leftBeforeJoin.isEmpty {
                notices.append(Notice(universe: id, kind: .mergeLeft, source: entries.values[i].artnet.lastSource, other: entries.values[i].artnet.leftBeforeJoin))
                entries.values[i].artnet.leftBeforeJoin = ""
            }
            notices.append(
                Notice(
                    universe: id, kind: kind, source: entries.values[i].artnet.lastSource, silence: entries.values[i].artnet.silence,
                    other: entries.values[i].artnet.noticeOther))
        }
        return fed
    }

    /// What the operator is told about Art-Net senders (B306), for the store to log.
    public struct Notice: Equatable, Sendable {
        public enum Kind: Sendable { case secondSender, takenByCancel, takenByTimeout, mergeJoined, mergeLeft, mergeStopped }
        public var universe: UniverseID
        public var kind: Kind
        /// The universe's source text after it: "10.0.0.1 (10.0.0.2 standby)".
        public var source: String
        /// `takenByTimeout`: how long the old owner was silent.
        public var silence: TimeInterval = 0
        /// `mergeJoined`, `mergeLeft`, `mergeStopped`: the sender that joined or left.
        public var other = ""
        /// What the store rate-limits a notice's log line by.
        public struct Key: Hashable, Sendable {
            public var universe: UniverseID
            public var kind: Kind
            public init(universe: UniverseID, kind: Kind) {
                self.universe = universe
                self.kind = kind
            }
        }
    }
    private var notices: [Notice] = []

    /// The notices since the last call; empty (no allocation) when nothing happened.
    public mutating func takeNotices() -> [Notice] {
        guard !notices.isEmpty else { return [] }
        defer { notices = [] }
        return notices
    }

    /// ArtPollReply's GoodOutput bits for the Art-Net port-address `address` (B502).
    /// The wire port-address's own universe and every universe routed from it (a pair keyed on sACN merges in `S n`'s
    /// entry): merging if any of them merges two senders now, LTP if any is set to `ltp`.
    public func artnetMerge(_ address: Int) -> (merging: Bool, ltp: Bool) {
        let wire = UniverseID(.artnet, address)
        var merging = entries[wire]?.artnet.merging ?? false
        var ltp = settings(for: wire).artnetMerge == .ltp
        for id in routes[wire] ?? [] {
            merging = merging || entries[id]?.artnet.merging == true
            ltp = ltp || settings(for: id).artnetMerge == .ltp
        }
        return (merging, ltp)
    }

    /// How long a cancel waits for its sender's next packet; tests on the real clock widen it.
    public var cancelLapse = ArtNetUniverseState.cancelLapse

    /// Whether `host` is an Art-Net universe's standby.
    public func isStandby(_ id: UniverseID, _ host: String) -> Bool { entries[id]?.artnet.isStandby(host) ?? false }

    /// ArtAddress AcCancelMerge from `host`: every universe where it is one of the two Art-Net senders takes its next
    /// ArtDmx as a claim of control. (The interface filter is passed by definition: the host is a sender there.)
    public mutating func cancelMerge(from host: String, at time: TimeInterval) {
        ids.removeAll(keepingCapacity: true)
        ids.append(contentsOf: entries.keys)
        for id in ids {
            guard let i = entries.index(forKey: id) else { continue }
            entries.values[i].artnet.cancelMerge(from: host, at: time, lapse: cancelLapse)
        }
    }

    public mutating func apply(sacn packet: SACNData, from sender: String = "", at time: TimeInterval) -> [UniverseID] {
        feed(packet.universeID, from: sender, at: time) { entry, _ in entry.sacn.apply(packet, at: time) }
    }

    /// Feeds the wire universe itself (unless it has settings) and every universe routed from it. `accept` gets the
    /// universe's settings (the Art-Net takeover time, B306; the merge mode, B502).
    private mutating func feed(
        _ wire: UniverseID, from sender: String, at time: TimeInterval, _ accept: (inout Entry, UniverseSettings) -> Bool
    ) -> [UniverseID] {
        fed.removeAll(keepingCapacity: true)
        // a bare wire universe routed to one that merges its Art-Net senders merges them too (B502), so it does not read
        // "A (B standby)" or raise a conflict while its target reads "A + B (HTP)"
        if settings[wire] == nil { feedOne(wire, from: sender, at: time, accept, merge: routes[wire].flatMap(mergeOf)) }
        if let routed = routes[wire] { for id in routed { feedOne(id, from: sender, at: time, accept) } }
        for id in fed { count(id, at: time) }
        return fed
    }

    /// The first Art-Net merge mode among `targets` that is not `standby`.
    private func mergeOf(_ targets: [UniverseID]) -> UniverseSettings.ArtnetMerge? {
        for id in targets where settings(for: id).artnetMerge != .standby { return settings(for: id).artnetMerge }
        return nil
    }

    private mutating func feedOne(
        _ id: UniverseID, from sender: String, at time: TimeInterval, _ accept: (inout Entry, UniverseSettings) -> Bool,
        merge: UniverseSettings.ArtnetMerge? = nil
    ) {
        guard accepts(id, from: sender) else { return }
        guard entries.index(forKey: id) != nil || entries.count < Self.maxEntries || isKept(id) else {
            refused.universes += 1
            universesRefused = (universesRefused.packets + 1, time)
            return
        }
        var s = settings(for: id)
        if let merge { s.artnetMerge = merge }
        if accept(&entries[id, default: Entry()], s) { fed.append(id) }
    }

    static func fill(_ slots: inout [UInt8]?, with data: [UInt8]) {
        if slots == nil { slots = [] }
        fill(&slots!, with: data)
    }

    /// `data` into `slots`, zero-padded to 512, in place once `slots` holds 512 (B307: two arrays per packet before).
    static func fill(_ slots: inout [UInt8], with data: [UInt8]) {
        if slots.count != 512 { slots = [UInt8](repeating: 0, count: 512) }
        slots.withUnsafeMutableBufferPointer { out in
            let n = min(data.count, 512)
            var i = 0
            while i < n {
                out[i] = data[i]
                i += 1
            }
            while i < 512 {
                out[i] = 0
                i += 1
            }
        }
    }

    private mutating func count(_ id: UniverseID, at time: TimeInterval) {
        guard let i = entries.index(forKey: id) else { return }
        entries.values[i].packets += 1
        entries.values[i].lastSeen = time
        refresh(id, at: time)
    }

    /// Recomputes a universe's slots and source from what its transports hold. Both transports: the higher priority
    /// wins (Art-Net counts as 100 while it is not silent), equal priorities by the priority mode.
    private mutating func refresh(_ id: UniverseID, at time: TimeInterval) {
        guard let index = entries.index(forKey: id) else { return }
        let s = settings(for: id)
        // in place: an entry taken out and stored back would copy its slots on the next write
        Self.refresh(&entries.values[index], s, at: time)
    }

    private static func refresh(_ entry: inout Entry, _ s: UniverseSettings, at time: TimeInterval) {
        let artnet = s.listens(to: .artnet) && entry.artnet.slots != nil
        let winner = s.listens(to: .sacn) ? entry.sacn.winner : nil
        var useSACN = winner != nil
        var merge = false
        if artnet, let winner, time - entry.artnet.lastSeen <= SACNUniverseMerger.timeout {
            if winner.priority == UniverseSettings.artnetPriority {
                merge = s.priorityMode == .htp
                useSACN = winner.lastSeen >= entry.artnet.lastSeen
            } else {
                useSACN = winner.priority > UniverseSettings.artnetPriority
            }
        }
        // the merges are made in place, slot by slot, so a packet allocates nothing in HTP either (B307)
        let from: From
        if merge, let a = entry.artnet.slots {
            fill(&entry.slots, with: a)
            entry.sacn.max(into: &entry.slots!, s.priorityMode)
            from = .merged
        } else if useSACN {
            fill(&entry.slots, with: [])
            entry.sacn.max(into: &entry.slots!, s.priorityMode)
            from = .sacn
        } else if artnet, let slots = entry.artnet.slots {
            fill(&entry.slots, with: slots)
            from = .artnet
        } else {
            entry.slots = nil
            from = .none
        }
        // "Console A (p100)", the Art-Net sender, or both joined by " + " when merged: made only when its parts change
        let key = SourceKey(
            from: from, artnet: from == .artnet || from == .merged ? entry.artnet.lastSource : "",
            sacn: from == .sacn || from == .merged ? entry.sacn.nameKey(s.priorityMode) : nil, mode: s.priorityMode)
        guard key != entry.sourceKey else { return }
        entry.sourceKey = key
        switch from {
        case .none: entry.source = ""
        case .artnet: entry.source = entry.artnet.lastSource
        case .sacn: entry.source = entry.sacn.sourceName(s.priorityMode)
        case .merged: entry.source = "\(entry.artnet.lastSource) + \(entry.sacn.sourceName(s.priorityMode))"
        }
    }

    /// sACN sources silent for 2.5 s are dropped (the E1.31 source timeout, so a backup console takes over on time);
    /// a universe's `lossTimeout` decides only when the universe counts as lost.
    /// A full table also forgets the universes nobody uses that have been silent for their loss timeout (B271).
    public mutating func expire(at time: TimeInterval) {
        let full = entries.count >= Self.maxEntries
        // over a copy of the ids, kept between ticks: a loop over `entries.keys` holds the storage, so the first change
        // below copied the whole table every tick; and by index, see `entries` (B307)
        ids.removeAll(keepingCapacity: true)
        ids.append(contentsOf: entries.keys)
        for id in ids {
            guard let i = entries.index(forKey: id) else { continue }
            let (sources, replaced, ignored) = (entries.values[i].sacn.refused, entries.values[i].sacn.replaced, entries.values[i].artnet.ignored)
            refused.sources += sources
            refused.replaced += replaced
            refused.senders += ignored
            // B347: per universe and kind, for the live document
            if sources > 0 { entries.values[i].limits.sourcesRefused.add(sources, at: time) }
            if replaced > 0 { entries.values[i].limits.sourcesReplaced.add(replaced, at: time) }
            if ignored > 0 { entries.values[i].limits.sendersIgnored.add(ignored, at: time) }
            entries.values[i].sacn.refused = 0
            entries.values[i].sacn.replaced = 0
            entries.values[i].artnet.ignored = 0
            if full, !isKept(id), time - entries.values[i].lastSeen > settings(for: id).lossTimeout {
                entries.remove(at: i)
                continue
            }
            entries.values[i].sacn.expire(at: time)
            entries.values[i].artnet.expire(at: time, timeout: settings(for: id).lossTimeout)
            if let kind = entries.values[i].artnet.notice {  // a merge source left at the tick (B502)
                entries.values[i].artnet.notice = nil
                notices.append(
                    Notice(universe: id, kind: kind, source: entries.values[i].artnet.lastSource, other: entries.values[i].artnet.noticeOther))
            }
            refresh(id, at: time)
        }
    }

    public func slots(for id: UniverseID) -> [UInt8]? { entries[id]?.slots }

    public func status(for id: UniverseID, at time: TimeInterval) -> UniverseStatus {
        let entry = entries[id]
        let seen = entry?.lastSeen ?? 0
        return UniverseStatus(
            universe: id, active: seen > 0 && time - seen <= settings(for: id).lossTimeout, lastSeen: seen, packets: entry?.packets ?? 0,
            source: entry?.source ?? "", conflict: entry?.artnet.conflict ?? false, limits: entry.flatMap { $0.limits.isEmpty ? nil : $0.limits })
    }

    public var knownUniverses: [UniverseID] { entries.filter { $0.value.packets > 0 }.keys.sorted() }
}

