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
            slots = packet.slots + [UInt8](repeating: 0, count: 512 - packet.slots.count)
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
        sources = sources.filter { time - $0.value.lastSeen <= Self.timeout }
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
        return top.dropFirst().reduce(top[0].slots) { merged, source in zip(merged, source.slots).map { max($0, $1) } }
    }

    /// "Console A (p100)", or "Console A + Console B (p100)" for an HTP merge.
    public func sourceName(_ mode: UniverseSettings.PriorityMode) -> String {
        guard let winner else { return "" }
        let names = mode == .htp ? top.map(\.name) : [winner.name]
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
/// console's Blackout beat the other's Normal. ArtAddress (merge modes, AcCancelMerge) is not parsed. A frame is 512
/// bytes per sender, written in place: no allocation per packet once both senders are known.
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

        /// Sequence 0 means "not used" (Art-Net 4): accepted without touching the gate.
        mutating func take(_ packet: ArtDmx, at time: TimeInterval) -> Bool {
            guard packet.sequence == 0 || gate.accept(packet.sequence) else { return false }
            lastSeen = time
            frame.withUnsafeMutableBufferPointer { frame in
                packet.data.withUnsafeBufferPointer { data in
                    let n = min(data.count, 512)
                    if n > 0 { frame.baseAddress!.update(from: data.baseAddress!, count: n) }
                    if n < 512 { (frame.baseAddress! + n).update(repeating: 0, count: 512 - n) }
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
    }
    private var cancel: Cancel?
    /// A cancel that sees no ArtDmx of the two senders within this long lapses.
    public static let cancelLapse: TimeInterval = 3
    /// What happened that the operator is told (`UniverseTable.takeNotices`): a second sender joined, a cancel moved
    /// control. Cleared by the table after each packet.
    var notice: UniverseTable.Notice.Kind?
    /// Two senders: an owner and a standby, which Art-Net cannot rank (the live document's `conflict`).
    public var conflict: Bool { senders.count == 2 }
    /// Packets of a third sender ignored; `UniverseTable` collects them.
    var ignored = 0
    /// Whether the owner has delivered a frame.
    private var owned = false
    /// The owner's frame.
    public var slots: [UInt8]? { owned ? ownerIndex.map { senders[$0].frame } : nil }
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
    public mutating func apply(_ packet: ArtDmx, from source: String, at time: TimeInterval, timeout: TimeInterval = UniverseSettings.defaultLossTimeout) -> Bool {
        let takeover = max(timeout, Self.refreshFloor)
        let owner = ownerIndex
        var changed = dropSilentStandby(at: time, takeover: takeover)  // a newcomer may take its place
        func isSender(_ s: Sender) -> Bool { s.host == source && s.physical == packet.physical }
        var index = senders.firstIndex(where: isSender)
        if index == nil, senders.count < Self.maxSenders {
            senders.append(Sender(host: source, physical: packet.physical))
            index = senders.count - 1
            changed = true
        }
        guard let found = index else {
            ignored += 1
            return false
        }
        let accepted = senders[found].take(packet, at: time)
        if changed, senders.count == 2 { notice = .secondSender }
        if let pending = cancel {
            // our reading of AcCancelMerge: the asking console's next packet takes control; one from an address that is
            // neither sender lets the next packet of either take it (the specification's "next ArtDmx")
            if time - pending.at > Self.cancelLapse || senders.count < 2 {
                cancel = nil
            } else if accepted, senders[found].host == pending.host || !senders.contains(where: { $0.host == pending.host }) {
                cancel = nil
                if ownerIndex != found {
                    ownerIndex = found
                    notice = .takenByCancel
                }
            }
        }
        ownerIndex = Self.owner(of: senders, current: ownerIndex, at: time, takeover: takeover)
        if dropSilentStandby(at: time, takeover: takeover) { changed = true }  // the old owner after a takeover
        if changed || ownerIndex != owner, let owner = ownerIndex {
            lastSource = senders.count == 2 ? "\(senders[owner].name) (\(senders[1 - owner].name) standby)" : senders[owner].name
        }
        guard accepted else { return false }
        if let owner = ownerIndex, isSender(senders[owner]) {
            owned = true
            lastSeen = time
        }
        return true
    }

    /// The sender that does not own the universe leaves once it has been silent for `takeover`; true when one left.
    private mutating func dropSilentStandby(at time: TimeInterval, takeover: TimeInterval) -> Bool {
        guard senders.count == 2, let owner = ownerIndex, time - senders[1 - owner].lastSeen > takeover else { return false }
        senders.remove(at: 1 - owner)
        ownerIndex = 0
        return true
    }

    /// ArtAddress AcCancelMerge from `host`: with two senders, the next ArtDmx decides who controls the universe.
    public mutating func cancelMerge(from host: String, at time: TimeInterval) {
        guard senders.count == 2 else { return }
        cancel = Cancel(host: host, at: time)
    }

    /// Whether `source` (an address) is the owner or the standby.
    public func tracks(_ source: String) -> Bool { senders.contains { $0.host == source } }
}

public struct UniverseStatus: Equatable, Sendable {
    public var universe: UniverseID
    public var active: Bool
    public var lastSeen: TimeInterval
    public var packets: Int
    public var source: String
    /// Two Art-Net senders: one in control, one standby (B306).
    public var conflict = false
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
        /// The universe shows the Art-Net owner's frame, read from `artnet` (not copied into `slots`: a second reference
        /// would make the next in-place write copy the frame).
        var artnetSlots = false
        var source = ""
    }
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

    private func targets(of wire: UniverseID) -> [UniverseID] {
        let routed = routes[wire] ?? []
        return settings[wire] == nil ? [wire] + routed : routed
    }

    private func accepts(_ id: UniverseID, from sender: String) -> Bool {
        guard let subnets = filters[id] else { return true }
        return subnets.contains { $0.contains(sender) }
    }

    /// The universes the packet fed (empty: wrong interface, out of sequence, or nobody listens).
    public mutating func apply(artnet packet: ArtDmx, from source: String, at time: TimeInterval) -> [UniverseID] {
        let fed = feed(packet.universeID, from: source, at: time) { $0.artnet.apply(packet, from: source, at: time, timeout: $1) }
        for id in targets(of: packet.universeID) {
            guard let kind = entries[id]?.artnet.notice else { continue }
            entries[id]?.artnet.notice = nil
            notices.append(Notice(universe: id, kind: kind, source: entries[id]?.artnet.lastSource ?? ""))
        }
        return fed
    }

    /// What the operator is told about Art-Net senders (B306), for the store to log.
    public struct Notice: Equatable, Sendable {
        public enum Kind: Sendable { case secondSender, takenByCancel }
        public var universe: UniverseID
        public var kind: Kind
        /// The universe's source text after it: "10.0.0.1 (10.0.0.2 standby)".
        public var source: String
    }
    private var notices: [Notice] = []

    /// The notices since the last call; empty (no allocation) when nothing happened.
    public mutating func takeNotices() -> [Notice] {
        guard !notices.isEmpty else { return [] }
        defer { notices = [] }
        return notices
    }

    /// ArtAddress AcCancelMerge from `host`: every universe with two Art-Net senders lets its next ArtDmx decide.
    public mutating func cancelMerge(from host: String, at time: TimeInterval) {
        for id in entries.keys { entries[id]?.artnet.cancelMerge(from: host, at: time) }
    }

    public mutating func apply(sacn packet: SACNData, from sender: String = "", at time: TimeInterval) -> [UniverseID] {
        feed(packet.universeID, from: sender, at: time) { entry, _ in entry.sacn.apply(packet, at: time) }
    }

    /// `accept` gets the universe's loss timeout.
    private mutating func feed(
        _ wire: UniverseID, from sender: String, at time: TimeInterval, _ accept: (inout Entry, TimeInterval) -> Bool
    ) -> [UniverseID] {
        var fed: [UniverseID] = []
        for id in targets(of: wire) where accepts(id, from: sender) {
            guard entries.index(forKey: id) != nil || entries.count < Self.maxEntries || isKept(id) else {
                refused.universes += 1
                continue
            }
            let timeout = settings(for: id).lossTimeout
            if accept(&entries[id, default: Entry()], timeout) { fed.append(id) }
        }
        for id in fed { count(id, at: time) }
        return fed
    }

    private mutating func count(_ id: UniverseID, at time: TimeInterval) {
        entries[id]?.packets += 1
        entries[id]?.lastSeen = time
        refresh(id, at: time)
    }

    /// Recomputes a universe's slots and source from what its transports hold. Both transports: the higher priority
    /// wins (Art-Net counts as 100 while it is not silent), equal priorities by the priority mode.
    private mutating func refresh(_ id: UniverseID, at time: TimeInterval) {
        guard var entry = entries[id] else { return }
        let s = settings(for: id)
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
        if merge, let a = entry.artnet.slots, let b = entry.sacn.slots(s.priorityMode) {
            entry.slots = zip(a, b).map { max($0, $1) }
            entry.source = "\(entry.artnet.lastSource) + \(entry.sacn.sourceName(s.priorityMode))"
        } else if useSACN {
            entry.slots = entry.sacn.slots(s.priorityMode)
            entry.source = entry.sacn.sourceName(s.priorityMode)
        } else if artnet {
            entry.slots = nil
            entry.source = entry.artnet.lastSource
        } else {
            entry.slots = nil
            entry.source = ""
        }
        entry.artnetSlots = artnet && !merge && !useSACN
        entries[id] = entry
    }

    /// sACN sources silent for 2.5 s are dropped (the E1.31 source timeout, so a backup console takes over on time);
    /// a universe's `lossTimeout` decides only when the universe counts as lost.
    /// A full table also forgets the universes nobody uses that have been silent for their loss timeout (B271).
    public mutating func expire(at time: TimeInterval) {
        let full = entries.count >= Self.maxEntries
        for id in entries.keys {
            refused.sources += entries[id]?.sacn.refused ?? 0
            refused.replaced += entries[id]?.sacn.replaced ?? 0
            refused.senders += entries[id]?.artnet.ignored ?? 0
            entries[id]?.sacn.refused = 0
            entries[id]?.sacn.replaced = 0
            entries[id]?.artnet.ignored = 0
            if full, !isKept(id), let seen = entries[id]?.lastSeen, time - seen > settings(for: id).lossTimeout {
                entries[id] = nil
                continue
            }
            entries[id]?.sacn.expire(at: time)
            refresh(id, at: time)
        }
    }

    public func slots(for id: UniverseID) -> [UInt8]? {
        guard let entry = entries[id] else { return nil }
        return entry.artnetSlots ? entry.artnet.slots : entry.slots
    }

    public func status(for id: UniverseID, at time: TimeInterval) -> UniverseStatus {
        let entry = entries[id]
        let seen = entry?.lastSeen ?? 0
        return UniverseStatus(
            universe: id, active: seen > 0 && time - seen <= settings(for: id).lossTimeout, lastSeen: seen, packets: entry?.packets ?? 0,
            source: entry?.source ?? "", conflict: entry?.artnet.conflict ?? false)
    }

    public var knownUniverses: [UniverseID] { entries.filter { $0.value.packets > 0 }.keys.sorted() }
}

