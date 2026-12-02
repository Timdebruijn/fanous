// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import QuartzCore
import simd
import Synchronization

public struct ResolvedParameterInfo: Encodable, Sendable {
    public var key: String
    public var name: String
    public var raw: UInt16
    public var physical: Double
    public var label: String
    public var unit: String
    public var source: String
}

public struct UniverseInfo: Encodable, Sendable {
    public var id: String
    public var active: Bool
    public var packets: Int
    public var source: String
    public var ageSeconds: Double
    /// Two Art-Net senders: the first in control, the other standby (B306); Art-Net cannot rank them.
    public var conflict: Bool
    /// B347: what the caps did on this universe since the engine started; absent when nothing.
    public var limits: Limits? = nil

    /// Packets of new sACN sources refused (16 per universe), sACN sources replaced by a higher priority, packets of a
    /// third Art-Net sender ignored (a universe takes two): per kind the count since the engine started and the
    /// seconds since the last one; a kind that never happened is absent.
    public struct Limits: Encodable, Sendable, Equatable {
        public var sourcesRefused: Count?, sourcesReplaced: Count?, sendersIgnored: Count?
        public struct Count: Encodable, Sendable, Equatable {
            public var count: Int
            public var ageSeconds: Double
        }
    }
}

/// B347: packets of universes refused past the 256 held since the engine started, and the seconds since the last one.
public struct UniversesRefusedInfo: Encodable, Sendable, Equatable {
    public var packets: Int
    public var ageSeconds: Double
}

public struct InternalValueInfo: Encodable, Sendable {
    public var key: String
    public var raw: UInt16
    public var source: String
}

public struct LiveSnapshot: Encodable, Sendable {
    public var universes: [UniverseInfo]
    public var fixtures: [String: [ResolvedParameterInfo]]
    public var policies: [String: String]
    /// Internal (cue/OSC/UI/MIDI) values per fixture, including those the policy currently ignores.
    public var internalValues: [String: [InternalValueInfo]]
    /// Seconds until the UI values of a fixture are released, for fixtures whose console is being received (B27).
    public var uiExpiresIn: [String: Double]
    /// B347: universes refused past the 256 held since the engine started; absent when none.
    public var universesRefused: UniversesRefusedInfo? = nil
}

// B24: the live document's `dmx` built directly, equal to `JSONValue(encoding:)` of the same value (keys, nil optionals
// absent, every number a `.number`) without that encode-then-decode round trip, which cost the 10 Hz feed about 40 ms per tick
// at 16 layers and more than the 100 ms between ticks at 32 (optimised build). A field added to one of these types must be
// added here too: `DMXQueueTests.theLiveDocumentIsBuiltDirectly` and `DMXStateBoundsTests.theLiveDocumentSaysWhatTheCapsDid`
// compare the two and fail until it is (an optional field once their stores fill it).
extension LiveSnapshot {
    var json: JSONValue {
        var object: [String: JSONValue] = [
            "universes": .array(universes.map(\.json)),
            "fixtures": .object(fixtures.mapValues { .array($0.map(\.json)) }),
            "policies": .object(policies.mapValues { .string($0) }),
            "internalValues": .object(internalValues.mapValues { .array($0.map(\.json)) }),
            "uiExpiresIn": .object(uiExpiresIn.mapValues { .number($0) }),
        ]
        if let refused = universesRefused {
            object["universesRefused"] = ["packets": .number(Double(refused.packets)), "ageSeconds": .number(refused.ageSeconds)]
        }
        return .object(object)
    }
}

extension UniverseInfo {
    var json: JSONValue {
        var object: [String: JSONValue] = [
            "id": .string(id), "active": .bool(active), "packets": .number(Double(packets)), "source": .string(source),
            "ageSeconds": .number(ageSeconds), "conflict": .bool(conflict),
        ]
        if let limits {
            var counts: [String: JSONValue] = [:]
            for (key, count) in [("sourcesRefused", limits.sourcesRefused), ("sourcesReplaced", limits.sourcesReplaced), ("sendersIgnored", limits.sendersIgnored)] {
                if let count { counts[key] = ["count": .number(Double(count.count)), "ageSeconds": .number(count.ageSeconds)] }
            }
            object["limits"] = .object(counts)
        }
        return .object(object)
    }
}

extension ResolvedParameterInfo {
    var json: JSONValue {
        .object([
            "key": .string(key), "name": .string(name), "raw": .number(Double(raw)), "physical": .number(physical), "label": .string(label),
            "unit": .string(unit), "source": .string(source),
        ])
    }
}

extension InternalValueInfo {
    var json: JSONValue { .object(["key": .string(key), "raw": .number(Double(raw)), "source": .string(source)]) }
}

/// Owns the universe table and one resolver per fixture that exists, patched or not (DESIGN.md §6.6). Everything
/// runs on `queue` (the DMX queue of ADR-0002); `snapshot()` is the only
/// cross-thread read and copies. A packet costs the queue no allocation once its universes are held and its sources
/// known, HTP merges included; a new source, name or priority makes the universe's source text again, and so do two
/// equal-priority senders in highest mode, which swap the winner every packet (B307).
public final class DMXStore: @unchecked Sendable {
    public let queue = DispatchQueue(label: "org.fanous.dmx", qos: .userInteractive)
    private let logger: Logger
    private var table = UniverseTable()
    private var patch: Patch
    private var resolvers: [FixtureRef: FixtureResolver] = [:]
    /// The project's source policy: on every fixture, and on the fixtures a later `setPatch` adds.
    private var policy = SourcePolicy.dmx
    /// The cue list's last output and when it came: a resolver made later (a layer added, an undo) takes it at once, as
    /// the cue engine pushes values only when one changes. Stamped with that time, never earlier than their stamps in the
    /// resolvers that existed, so a console fed to the new resolver now wins under latest wins.
    private var cue: (outputs: [CueValue], at: TimeInterval) = ([], 0)
    /// A source on a universe, as "DMX receiving" names it: sACN by source name, Art-Net by sender address.
    struct Announced: Hashable {
        var universe: UniverseID
        var source: String
        var sacn: Bool
    }
    /// The pairs "DMX receiving" has logged (B271), once per (universe, source): a new priority of a known source is
    /// not announced again. The tick drops a pair once its source is gone (universe forgotten, sACN source timed out or
    /// replaced, Art-Net sender replaced), so the set is bounded by what the table holds; such a pair may be announced
    /// again, but only out of `lines`.
    private var announced: Set<Announced> = []
    private var lastAnnounced: Announced?
    /// One budget for every "DMX receiving" line: a bucket of `logBudget.burst` (512) that refills one line per
    /// `logBudget.refill` (15) seconds, so a flood of any shape logs at most the bucket once and then 240 lines an hour.
    /// Large enough that a main and a backup console on all 256 universes the table holds unpatched are announced at
    /// once. `logBudget.warnEvery` (60 s) paces the limits warning. A test shrinks all three to simulate a ten-minute
    /// flood in one minute (B353); set it before the first packet.
    var logBudget = (burst: 512, refill: 15.0, warnEvery: 60.0) { didSet { lines = Double(logBudget.burst) } }
    private var lines = 512.0
    private var linesRefilledAt: TimeInterval?
    private var heldBack = false
    /// What the caps refused, replaced or evicted since the last warning, and when it was written: one warning a minute
    /// while anything is, with the counts of that minute, and one line when a minute passed with nothing.
    private var limits = UniverseTable.Refusals()
    private var lastWarned: TimeInterval?
    private var timer: DispatchSourceTimer?
    /// Render-side parameters, one write per resolved DMX packet (ADR-0002 hand-off): the compositor reads them,
    /// every other thread takes the copy (`withLatest`, B71).
    public let snapshots = TripleBuffer({ ParameterSnapshotSlot(maxLayers: ParameterSnapshotSlot.maxLayers) }, copy: { $0.copy(from: $1) })
    /// Counts the publishes (tests read it).
    private(set) var sequence: UInt64 = 0
    /// Per fixture with UI values: seconds they have masked the console since the last UI change, and the tick that was counted to.
    private(set) var uiClock: [FixtureRef: (masked: TimeInterval, tick: TimeInterval)] = [:]
    /// DESIGN.md §7.2: UI values that mask a live console are released after masking it this long since the last UI change.
    static let uiExpiry: TimeInterval = 600
    /// Per output: the Keystone fixture's resolved raw values (empty: the identity, nothing received or set), the matrix
    /// they gave or the last valid one, and whether the latest values were refused (DESIGN.md §9.10 item 2). Recomputed
    /// only when the values change.
    private var keystones = [(raw: [UInt16], matrix: simd_float3x3, invalid: Bool)](
        repeating: ([], matrix_identity_float3x3, false), count: ParameterSnapshotSlot.maxOutputs)
    /// Per output, Compare's lease (`output.show`, DESIGN.md §9.10 items 3 and 4): the preset it shows over ch 6 and
    /// the host time it ends; preset 0 = none. One per output, the latest call wins; the tick lets it expire.
    private var shows = [(preset: UInt8, until: TimeInterval)](repeating: (0, 0), count: ParameterSnapshotSlot.maxOutputs)
    /// A lease runs this long after its last renewal (the UI renews every 2 s); it ends at the first tick after.
    static let showLease: TimeInterval = 5
    /// Per output, the preset it shows and whether Compare asks for it (as last published), and the morph into it
    /// (Output ch 7, DESIGN.md §9.10 item 3): `publish` records one when either changes.
    private var shown = [(preset: UInt8, compare: Bool)](repeating: (0, false), count: ParameterSnapshotSlot.maxOutputs)
    private var morphs = [PresetMorph](repeating: PresetMorph(), count: ParameterSnapshotSlot.maxOutputs)
    /// `live.osc.recent` (B176): the last OSC messages the address map took, as received, stamped with host time, in a
    /// fixed ring written on the queue. Storing a parsed message only retains its storage; the text is made when the live
    /// document asks (`recentOSC`).
    private var oscRing = [(at: TimeInterval, message: OSCMessage)](repeating: (0, OSCMessage("")), count: DMXStore.oscRecentCount)
    private var oscNext = 0
    private var oscCount = 0
    static let oscRecentCount = 50

    /// `fixtures`: the fixtures that exist (`ProjectDocument.fixtures`); nil, the patched ones.
    public init(patch: Patch, fixtures: Set<FixtureRef>? = nil, logger: Logger) {
        self.logger = logger
        self.patch = patch
        table.patched = Set(patch.universes)
        for fixture in fixtures ?? Set(patch.entries.map(\.fixture)) { resolvers[fixture] = FixtureResolver(mode: fixture.mode) }
    }

    /// The IPv4 interfaces a universe's `interface` setting is matched against; injectable for tests.
    nonisolated(unsafe) var interfaceList: @Sendable () -> [NetworkInterface] = { SystemInfo.ipv4Interfaces }

    /// Art-Net port-addresses the patch listens on (ArtPollReply): own universes and the pairs of sACN ones (B28).
    public var universes: [UniverseID] {
        Set(UniverseSettings.wire(patch.universes, over: .artnet, settings: table.settings).values.joined()).sorted().map { UniverseID(.artnet, $0) }
    }

    public func start() {
        timer = DispatchSource.repeating(every: 0.5, on: queue) { [self] in tick(at: Self.now) }
    }

    public func stop() { timer?.cancel() }

    static var now: TimeInterval { CACurrentMediaTime() }

    // MARK: Called on `queue`

    /// The 0.5 s housekeeping tick: signal loss (by each universe's hold-on-loss setting), interfaces, then the UI
    /// expiry clock.
    func tick(at now: TimeInterval) {
        table.expire(at: now)
        for notice in table.takeNotices() {
            // a merge source left: the frame is the survivor's now, not at its next packet (B502)
            if notice.kind == .mergeLeft { resolve(universe: notice.universe, at: now, receivedAt: 0) }
            tell(notice, at: now)
        }
        noteLimits(at: now)
        var expired = false
        for i in shows.indices where shows[i].preset != 0 && now >= shows[i].until { (shows[i], expired) = ((0, 0), true) }
        if applyLoss(at: now, settingsChanged: false) || expired { publish(receivedAt: 0, at: now) }
        if table.settings.values.contains(where: { $0.interface != UniverseSettings.anyInterface }) { refreshInterfaces() }
        expireUI(at: now)
    }

    /// Art-Net's dmxToPhoton starts when the queue runs the packet: Network.framework gives a listener's UDP flows no
    /// receive time (B311).
    func receive(artnet packet: ArtDmx, from source: String, at now: TimeInterval = DMXStore.now) {
        for universe in table.apply(artnet: packet, from: source, at: now) {
            announce(universe, source: source)
            resolve(universe: universe, at: now, receivedAt: now)
        }
        for notice in table.takeNotices() { tell(notice, at: now) }
    }

    /// GoodOutput "merging" and "LTP" for an Art-Net port-address, for ArtPollReply (B502); on the queue.
    func artnetMerge(_ address: Int) -> (merging: Bool, ltp: Bool) { table.artnetMerge(address) }

    /// ArtAddress AcCancelMerge from `source` (B306): on every universe with two senders the next ArtDmx decides.
    func cancelMerge(from source: String, at now: TimeInterval = DMXStore.now) {
        table.cancelMerge(from: source, at: now)
    }

    /// When a universe last logged each kind of Art-Net notice: once a minute per universe and kind at most (logging
    /// takes a lock and writes, on the DMX queue).
    private var noticeLogged: [UniverseTable.Notice.Key: TimeInterval] = [:]

    private func tell(_ notice: UniverseTable.Notice, at now: TimeInterval) {
        let key = UniverseTable.Notice.Key(universe: notice.universe, kind: notice.kind)
        if let last = noticeLogged[key], now - last < 60 { return }
        noticeLogged[key] = now
        switch notice.kind {
        case .secondSender:
            logger.warning(
                "two Art-Net senders on one universe; Art-Net has no priority: the first is in control, the other standby",
                metadata: ["universe": "\(notice.universe)", "senders": "\(notice.source)"])
        case .takenByCancel:
            logger.warning("Art-Net control of a universe taken (AcCancelMerge)", metadata: ["universe": "\(notice.universe)", "senders": "\(notice.source)"])
        case .mergeJoined:
            logger.warning("Art-Net sender joined the merge", metadata: ["universe": "\(notice.universe)", "senders": "\(notice.source)", "joined": "\(notice.other)"])
        case .mergeLeft:
            logger.warning(
                "Art-Net sender left the merge after \(Int(ArtNetUniverseState.mergeHold)) s of silence; the other's levels alone from now",
                metadata: ["universe": "\(notice.universe)", "left": "\(notice.other)", "senders": "\(notice.source)"])
        case .mergeStopped:
            logger.warning(
                "both Art-Net senders of a merge stopped; the last merge result holds",
                metadata: ["universe": "\(notice.universe)", "dropped": "\(notice.other)", "kept": "\(notice.source)"])
        case .takenByTimeout:
            logger.warning(
                "Art-Net control of a universe passed to the standby: the sender in control was silent for \(String(format: "%.1f", notice.silence)) s",
                metadata: ["universe": "\(notice.universe)", "senders": "\(notice.source)"])
        }
    }

    /// The lapse of an Art-Net cancel (tests on the real clock widen it).
    var artnetCancelLapse: TimeInterval {
        get { table.cancelLapse }
        set { table.cancelLapse = newValue }
    }

    /// `receivedAt`: when the packet reached the socket (the kernel's time, B311), where dmxToPhoton starts; `now`, the
    /// time the queue runs it, stamps everything else (loss, latest wins), as before.
    func receive(sacn packet: SACNData, from sender: String = "", at now: TimeInterval = DMXStore.now, receivedAt: TimeInterval? = nil) {
        for universe in table.apply(sacn: packet, from: sender, at: now) {
            announce(universe, source: packet.sourceName, priority: packet.priority)
            resolve(universe: universe, at: now, receivedAt: receivedAt ?? now)
        }
    }

    /// Per-universe settings (B28): routing, loss timeout and priority mode in the table, interface filters, and the
    /// internal fallback of the fixtures on universes that use it.
    func configure(_ settings: [UniverseID: UniverseSettings], at now: TimeInterval) {
        let old = table.settings
        table.configure(settings, at: now)
        // a changed Art-Net merge mode changes what the universe shows at once (B502)
        // only where something is received: a lost universe's held values stamped now would beat newer UI values (LTP)
        for id in Set(old.keys).union(settings.keys)
        where old[id]?.artnetMerge ?? .standby != settings[id]?.artnetMerge ?? .standby && table.status(for: id, at: now).active {
            resolve(universe: id, at: now, receivedAt: 0)
        }
        refreshInterfaces()
        applyLossModes()
        _ = applyLoss(at: now, settingsChanged: true)
        publish(receivedAt: 0, at: now)
    }

    /// Hold on loss for the fixtures of silent universes: on the transition (tick), and at once when the settings
    /// change while a universe that has been received is silent (switching to `zero` while lost). `zero` feeds a frame
    /// of zeros stamped now, so under LTP/HTP it wins over older UI or cue values. Returns whether anything changed.
    private func applyLoss(at now: TimeInterval, settingsChanged: Bool) -> Bool {
        var changed = false
        for entry in patch.entries {
            guard let resolver = resolvers[entry.fixture] else { continue }
            let status = table.status(for: entry.universe, at: now)
            guard !status.active, resolver.hasDMX || (settingsChanged && status.lastSeen > 0) else { continue }
            switch table.settings(for: entry.universe).holdOnLoss {
            case .hold: break
            case .zero:
                // zero for a geometry offset is no offset: a keystone universe that drops alone must not shift a lit picture
                let zeros = entry.fixture.mode == .keystone
                    ? ChannelMap.defaults(for: .keystone)
                    : ChannelMap.rawValues(mode: entry.fixture.mode, slots: [UInt8](repeating: 0, count: 512), address: entry.address)
                if let zeros, resolvers[entry.fixture]?.updateDMX(zeros, at: now) == true { changed = true }
            case .internal: changed = true
            }
            resolvers[entry.fixture]?.markDMXLost()
        }
        return changed
    }

    private func applyLossModes() {
        for entry in patch.entries { resolvers[entry.fixture]?.internalWithoutDMX = table.settings(for: entry.universe).holdOnLoss == .internal }
    }

    /// Interfaces come and go (USB adapters): re-matched on every tick while a universe names one.
    private func refreshInterfaces() {
        let named = table.settings.filter { $0.value.interface != UniverseSettings.anyInterface }
        let list = named.isEmpty ? [] : interfaceList()
        table.setFilters(named.compactMapValues { $0.subnets(in: list) })
    }

    /// Cue, show and timecode commands from OSC go to the engine (Phase 7). The engine sets it with `wire`; a test may
    /// set it directly before the first datagram.
    nonisolated(unsafe) public var onCommand: (@Sendable (OSCCommand) -> Void)?
    /// B326: commands that came before `wire` (the OSC listener and MIDI are up about a second before the engine can run
    /// them), with their message and time, run in order by `wire`, held as an operator meant them: GO and BACK as their
    /// net count (GO +1, BACK −1, at most one press either way, none for a net 0: two GOs pressed because nothing
    /// happened would skip a cue); otherwise the last of each kind (go-to, show lock, show mode, timecode enable,
    /// project load). A go-to drops the GO/BACK count held before it (presses after it count from there and run after
    /// it); a project load drops the cue commands held before it. At most six entries. DMX queue only.
    private var early: [(command: OSCCommand, message: OSCMessage?, at: TimeInterval)] = []
    private var presses = 0
    private var heldLogged = false

    private static func kind(_ command: OSCCommand) -> Int {
        switch command {
        case .cueGo, .cueBack: 0
        case .cueGoto: 1
        case .showLock: 2
        case .showMode: 3
        case .timecodeEnable: 4
        case .projectLoad: 5
        case .setParameter, .setMedia, .retrigger: 6  // never held: they go to the resolvers
        }
    }

    private func hold(_ command: OSCCommand, _ message: OSCMessage?, at now: TimeInterval) {
        if !heldLogged {
            heldLogged = true
            logger.info("OSC/MIDI command held until the engine is ready", metadata: ["command": "\(command)"])
        }
        let kind = Self.kind(command)
        // a load drops every held cue command, a go-to the held GO/BACK count: presses after it count from there
        early.removeAll { Self.kind($0.command) == kind || (kind == 5 && Self.kind($0.command) <= 1) || (kind == 1 && Self.kind($0.command) == 0) }
        switch command {
        case .cueGo, .cueBack:
            presses += command == .cueGo ? 1 : -1
            guard presses != 0 else { return }
            let net: OSCCommand = presses > 0 ? .cueGo : .cueBack
            early.append((net, message.map { _ in OSCMessage(net == .cueGo ? "/fanous/cue/go" : "/fanous/cue/back") }, now))
        case .projectLoad, .cueGoto:
            presses = 0
            early.append((command, message, now))
        default:
            early.append((command, message, now))
        }
    }

    /// Hands cue, show and timecode commands to `handler` from now on, first those that came before it (any thread; it
    /// is set on the DMX queue, which reads it). A held cue command that came after a held project load goes to
    /// `afterLoad` instead, which runs it after the load (the engine queues it behind the revert).
    public func wire(
        onCommand handler: @escaping @Sendable (OSCCommand) -> Void, afterLoad: (@Sendable (OSCCommand) -> Void)? = nil
    ) {
        queue.async { [self] in
            onCommand = handler
            var loaded = false
            for (command, message, at) in early {
                if let message { log(message, at: at, sweeps: false) }
                if loaded, Self.kind(command) <= 1 { (afterLoad ?? handler)(command) } else { handler(command) }
                if case .projectLoad = command { loaded = true }
            }
            early = []
            presses = 0
        }
    }

    /// `message`: the OSC message the command came from, logged for `live.osc.recent` when the command reaches a
    /// fixture or is handed to the engine (which may still refuse it, as before B176).
    func apply(_ command: OSCCommand, from message: OSCMessage? = nil) {
        let now = Self.now
        let accepted: Bool
        switch command {
        case .setParameter(let fixture, let parameter, let raw):
            accepted = resolvers[fixture] != nil
            if setOSC(fixture, parameter, raw: raw, at: now) { publish(receivedAt: 0) }
        case .setMedia(let layer, let folder, let file):
            accepted = resolvers[.layer(layer)] != nil
            let folder = setOSC(.layer(layer), .layer(.folder), raw: UInt16(clamping: folder), at: now)
            if setOSC(.layer(layer), .layer(.file), raw: UInt16(clamping: file), at: now) || folder { publish(receivedAt: 0) }
        case .retrigger(let layer):
            accepted = resolvers[.layer(layer)] != nil
            // Control 8–15 = Retrigger; the compositor latches the edge, so the value returns to idle right after
            resolvers[.layer(layer)]?.setInternal(.layer(.control), raw: 8, source: .osc, at: now)
            publish(receivedAt: 0)
            queue.asyncAfter(deadline: .now() + 0.1) { [self] in
                resolvers[.layer(layer)]?.setInternal(.layer(.control), raw: 0, source: .osc, at: Self.now)
                publish(receivedAt: 0)
            }
        default:
            if onCommand != nil, let message { log(message, at: now, sweeps: false) }
            if let onCommand {
                onCommand(command)
            } else {
                hold(command, message, at: now)
            }
            return
        }
        // a parameter is a fader: a sweep on one address holds one row; media select and retrigger are single presses
        if accepted, let message {
            if case .setParameter = command { log(message, at: now, sweeps: true) } else { log(message, at: now, sweeps: false) }
        }
    }

    /// Sets an OSC value and says whether the resolved value changed: only then does the caller publish (B285). The
    /// same value again (a 64 KiB bundle holds about 4000) cost a whole publish each; the live document reads the
    /// resolvers, not the publish.
    private func setOSC(_ fixture: FixtureRef, _ parameter: ParameterID, raw: UInt16, at now: TimeInterval) -> Bool {
        let before = resolvers[fixture]?.resolved(parameter).raw
        resolvers[fixture]?.setInternal(parameter, raw: raw, source: .osc, at: now)
        return resolvers[fixture]?.resolved(parameter).raw != before
    }

    /// `sweeps`: a message on the same address as the newest row replaces it (its last value and time).
    private func log(_ message: OSCMessage, at now: TimeInterval, sweeps: Bool) {
        let newest = (oscNext + Self.oscRecentCount - 1) % Self.oscRecentCount
        if sweeps, oscCount > 0, oscRing[newest].message.address == message.address {
            oscRing[newest] = (now, message)
            return
        }
        oscRing[oscNext] = (now, message)
        oscNext = (oscNext + 1) % Self.oscRecentCount
        oscCount = min(oscCount + 1, Self.oscRecentCount)
    }

    /// Hand-operated sources, which can be left holding a value: the UI and a MIDI controller (B27, B36).
    static func isController(_ source: ValueSource) -> Bool { source == .ui || source == .midi }

    /// UI (and MIDI) values mask the console when the fixture's universe has traffic and at least one parameter resolves
    /// to them: never under policy `dmx` (not shown), under `htp` only where that value is the higher one, under `ltp`
    /// until the desk moves that parameter again.
    private static func masksConsole(_ resolver: FixtureResolver) -> Bool {
        resolver.hasDMX && resolver.resolvedAll().contains { isController($0.source) }
    }

    /// UI values expire only after masking a live console for 10 minutes since the last UI change. Time without console
    /// traffic (or with the console winning) pauses the clock, so testing before the desk is on site keeps the values
    /// until Release. ponytail: a tick interval counts whole when the fixture masks at its end (≤ 0.5 s error, and up
    /// to the 2.5 s loss timeout after a dropout).
    func expireUI(at now: TimeInterval) {
        var changed = false
        for (fixture, clock) in uiClock {
            // released, or every UI/MIDI value overwritten (OSC, cue): nothing left to expire
            guard let resolver = resolvers[fixture], resolver.internalValues().contains(where: { Self.isController($0.source) }) else {
                uiClock[fixture] = nil
                continue
            }
            let masked = clock.masked + (Self.masksConsole(resolver) ? now - clock.tick : 0)
            if masked >= Self.uiExpiry {
                resolvers[fixture]?.clearInternal(source: .ui)
                resolvers[fixture]?.clearInternal(source: .midi)
                restoreCue(fixture)
                uiClock[fixture] = nil
                changed = true
                logger.warning("UI and MIDI values released: they masked the console for 10 minutes", metadata: ["fixture": "\(fixture)"])
            } else {
                uiClock[fixture] = (masked, now)
            }
        }
        if changed { publish(receivedAt: 0, at: now) }
    }

    func applyUI(_ fixture: FixtureRef, _ parameter: ParameterID, raw: UInt16, at now: TimeInterval, source: ValueSource = .ui) {
        guard resolvers[fixture] != nil else { return }
        resolvers[fixture]?.setInternal(parameter, raw: raw, source: source, at: now)
        uiClock[fixture] = (0, now)
        publish(receivedAt: 0, at: now)
    }

    func keepUI(_ fixture: FixtureRef, at now: TimeInterval) {
        if uiClock[fixture] != nil { uiClock[fixture] = (0, now) }
    }

    /// B334, at a start that resumes show mode: the UI, OSC and MIDI values of the last run, each in the one internal slot
    /// as when it was set, stamped `stamp`: taken before the receivers started, so under ltp every console value of this
    /// run is later and wins, as a console change after a UI change does, whether its first packet lands before or after
    /// this. The 10-minute expiry of UI and MIDI values counts from `now`. Run after the resumed cue values (the cue
    /// runner's `flush`), so a value that had replaced a cue value replaces it again, which a Release gives back.
    func restore(_ values: [ValueSource: [CueValue]], stamp: TimeInterval, at now: TimeInterval) {
        for (source, values) in values {
            for value in values where resolvers[value.fixture] != nil {
                resolvers[value.fixture]?.setInternal(value.parameter, raw: value.raw, source: source, at: stamp)
                if Self.isController(source) { uiClock[value.fixture] = (0, now) }
            }
        }
        publish(receivedAt: 0, at: now)
    }

    /// Logs a universe/source pair once (see `announced`) while `lines` has a line left; the text is only built then.
    private func announce(_ universe: UniverseID, source: String, priority: UInt8? = nil) {
        let pair = Announced(universe: universe, source: source, sacn: priority != nil)
        if pair == lastAnnounced { return }
        if !announced.contains(pair) {
            guard lines >= 1 else {
                if !heldBack { logger.info("Further DMX receiving lines held back (log budget spent; refills one line per \(Int(logBudget.refill)) s)") }
                heldBack = true
                return
            }
            lines -= 1
            announced.insert(pair)
            let what = priority.map { "\(universe) from \(source) (priority \($0))" }
                ?? (table.isStandby(universe, source) ? "\(universe) from \(source) (standby)" : "\(universe) from \(source)")
            logger.info("DMX receiving", metadata: ["universe": "\(what)"])
        }
        lastAnnounced = pair
    }

    /// On the tick: refills the line budget, forgets the announced pairs whose source is gone, and warns about the caps
    /// (B271) once a minute while they refuse, replace or evict anything.
    private func noteLimits(at now: TimeInterval) {
        lines = min(Double(logBudget.burst), lines + (now - (linesRefilledAt ?? now)) / logBudget.refill)
        linesRefilledAt = now
        if lines >= Double(logBudget.burst) { heldBack = false }  // the held-back line again only after a full refill
        if announced.contains(where: { !table.has($0.universe, source: $0.source, sacn: $0.sacn) }) {
            announced = announced.filter { table.has($0.universe, source: $0.source, sacn: $0.sacn) }
            lastAnnounced = nil
        }
        limits.add(table.takeRefused())
        guard lastWarned.map({ now - $0 >= logBudget.warnEvery }) ?? !limits.isEmpty else { return }
        if limits.isEmpty {
            logger.warning("DMX limits: nothing refused for a minute")  // ends the warnings below (B42)
            lastWarned = nil
            return
        }
        logger.warning(
            "DMX limits reached in the last minute: \(limits.universes) packets of universes past \(UniverseTable.maxEntries) held refused; \(limits.sources) packets of new sACN sources refused, \(limits.replaced) sACN sources replaced by a higher priority (\(SACNUniverseMerger.maxSources) per universe); \(limits.senders) packets of a third Art-Net sender ignored (two senders per universe: in control and standby, or merged)")
        limits = UniverseTable.Refusals()
        lastWarned = now
    }

    private func resolve(universe: UniverseID, at time: TimeInterval, receivedAt: TimeInterval) {
        guard let slots = table.slots(for: universe) else { return }
        var changed = false
        for entry in patch.entries where entry.universe == universe {
            // by index: `resolvers[fixture]?.updateDMX` allocated on every call (B307)
            if let i = resolvers.index(forKey: entry.fixture), resolvers.values[i].updateDMX(slots: slots, address: entry.address, at: time) == true {
                changed = true
            }
        }
        // an identical refresh (most packets in a steady show) rebuilds nothing; the render side keeps the last snapshot
        if changed { publish(receivedAt: receivedAt, at: time) }
    }

    /// ponytail: iterates the resolver dictionary on every publish (a DMX packet or OSC value that changed a value, every
    /// other internal set or command even if unchanged); an array indexed by fixture if that shows in a profile.
    /// `now` starts a preset morph.
    func publish(receivedAt: TimeInterval, at now: TimeInterval = DMXStore.now) {
        sequence += 1
        let sequence = self.sequence
        snapshots.write { slot in
            slot.sequence = sequence
            slot.receivedAt = receivedAt
            // a fixture without a resolver (Remove last layer, Remove output, beyond the layer count) is not held at its
            // last values: no source reaches it, so nothing could change them
            if let master = resolvers[.master] { ParameterSnapshotSlot.from(master, into: slot) } else { slot.resetMaster() }
            for i in slot.layers.indices where resolvers.index(forKey: .layer(i + 1)) == nil { slot.layers[i] = LayerParameters() }
            for i in slot.outputs.indices where resolvers.index(forKey: .output(i + 1)) == nil { slot.outputs[i] = OutputParameters() }
            for (fixture, resolver) in resolvers {
                if case .layer(let n) = fixture, n >= 1, n <= slot.layers.count { slot.layers[n - 1] = LayerParameters.from(resolver) }
                if case .output(let n) = fixture, n >= 1, n <= slot.outputs.count { slot.outputs[n - 1] = OutputParameters.from(resolver) }
            }
            for i in keystones.indices {
                // every output has a Keystone resolver; one with neither DMX nor an internal value is the identity, and
                // skipping it keeps a typical project's publish free of the two arrays per output
                var raw: [UInt16] = []
                if let keystone = resolvers[.keystone(i + 1)], keystone.dmxReceived || keystone.internalCount > 0 {
                    raw = keystone.resolvedAll().map(\.raw)
                }
                if raw != keystones[i].raw {
                    keystones[i].raw = raw
                    // a refused quad keeps the last valid matrix and says so
                    if let m = raw.isEmpty ? [1, 0, 0, 0, 1, 0, 0, 0, 1] : WarpMath.keystone(raw: raw) {
                        keystones[i].matrix = simd_float3x3(rowMajor: m)
                        keystones[i].invalid = false
                    } else {
                        keystones[i].invalid = true
                    }
                }
                (slot.keystones[i], slot.keystoneInvalid[i]) = (keystones[i].matrix, keystones[i].invalid)
                // Compare wins over ch 6 while its lease runs
                let output = resolvers[.output(i + 1)]
                let console = output.map { UInt8(clamping: Int($0.physical(.output(.preset)))) } ?? 0
                let next: (preset: UInt8, compare: Bool) = shows[i].preset != 0 ? (shows[i].preset, true) : (console, false)
                if next != shown[i] {
                    // a console change morphs over ch 7 as it is now, from the target of a running morph (which ends at
                    // once); Compare starting, ending or changing its preset cuts
                    let fade = next.compare || shown[i].compare ? 0 : output.map { $0.physical(.output(.fade)) } ?? 0
                    (morphs[i], shown[i]) = (PresetMorph(from: shown[i].preset, start: now, fade: fade), next)
                }
                (slot.presets[i], slot.presetCompare[i], slot.morphs[i]) = (next.preset, next.compare, morphs[i])
            }
        }
    }

    /// `output.show`: outputs (ids 1–8) show `preset` until `now` + `showLease`; preset 0 ends their lease.
    /// A renewal only moves the end: nothing to publish.
    func show(_ ids: [Int], preset: Int, at now: TimeInterval) {
        var changed = false
        for id in ids where id >= 1 && id <= shows.count {
            let next: (preset: UInt8, until: TimeInterval) = preset > 0 ? (UInt8(clamping: preset), now + Self.showLease) : (0, 0)
            if next.preset != shows[id - 1].preset { changed = true }
            shows[id - 1] = next
        }
        if changed { publish(receivedAt: 0, at: now) }
    }

    // MARK: Cross-thread

    /// Cue list output (DESIGN.md §15.2): every value the cue engine asserts, as the cue source. Only `changed` (what a
    /// fire or a fade step set) is stamped (B288): a console, UI, OSC or MIDI value set after a cue value keeps its
    /// parameter under ltp, htp and internal until the cue engine changes that value again.
    public func setCue(_ outputs: [CueValue], changed: [CueValue]) {
        queue.async { [self] in
            let now = Self.now
            // values the list no longer asserts (removed cue) are released; a fade step keeps the same (sorted) keys
            let sameKeys = outputs.count == cue.outputs.count
                && zip(outputs, cue.outputs).allSatisfy { $0.fixture == $1.fixture && $0.parameter == $1.parameter }
            if !sameKeys {
                var asserted: [FixtureRef: Set<ParameterID>] = [:]
                for output in outputs { asserted[output.fixture, default: []].insert(output.parameter) }
                for old in cue.outputs where asserted[old.fixture]?.contains(old.parameter) != true {
                    resolvers[old.fixture]?.clearInternal(old.parameter, source: .cue)
                }
            }
            cue = (outputs, now)
            for output in changed { resolvers[output.fixture]?.setInternal(output.parameter, raw: output.raw, source: .cue, at: now) }
            publish(receivedAt: 0)
        }
    }

    /// A released UI or MIDI value gives the parameter back to the cue value it replaced in the one internal slot (B288),
    /// with the cue value's own stamp: under ltp a console that moved after the cue wins and one that moved before does
    /// not, as before the touch; under internal or without a console the cue's value. Back as the cue source, a later
    /// removal of the cue releases it.
    private func restoreCue(_ fixture: FixtureRef) {
        guard let resolver = resolvers[fixture] else { return }
        for output in cue.outputs where output.fixture == fixture && !resolver.hasInternal(output.parameter) {
            resolvers[fixture]?.setInternal(output.parameter, raw: output.raw, source: .cue, at: resolver.cueStamp(output.parameter))
        }
    }

    /// A value from the UI (`fixture.set`): the `ui` internal source.
    public func setUI(_ fixture: FixtureRef, _ parameter: ParameterID, raw: UInt16) {
        queue.async { [self] in applyUI(fixture, parameter, raw: raw, at: Self.now) }
    }

    /// A value from the MIDI map (B36): the `midi` internal source, a controller like the UI (same expiry, Keep, Release).
    public func setMIDI(_ fixture: FixtureRef, _ parameter: ParameterID, raw: UInt16) {
        queue.async { [self] in applyUI(fixture, parameter, raw: raw, at: Self.now, source: .midi) }
    }

    /// B334, the show-state sample (once a second in show mode): the values internal sources hold, copied only from
    /// fixtures that have one (`internalCount`); the caller drops the cue's and formats them off the DMX queue.
    public func internalValues() -> [(fixture: FixtureRef, values: [(parameter: ParameterID, raw: UInt16, source: ValueSource)])] {
        queue.sync {
            var out: [(fixture: FixtureRef, values: [(parameter: ParameterID, raw: UInt16, source: ValueSource)])] = []
            for (fixture, resolver) in resolvers where resolver.internalCount > 0 { out.append((fixture, resolver.internalValues())) }
            return out
        }
    }

    /// See `restore(_:stamp:at:)`.
    public func restore(_ values: [ValueSource: [CueValue]], stamp: TimeInterval) {
        queue.async { [self] in restore(values, stamp: stamp, at: Self.now) }
    }

    /// Drops MIDI values whose mapping went away or whose source disconnected.
    public func releaseMIDI(_ targets: [(FixtureRef, ParameterID)]) {
        guard !targets.isEmpty else { return }
        queue.async { [self] in
            for (fixture, parameter) in targets {
                resolvers[fixture]?.clearInternal(parameter, source: .midi)
                restoreCue(fixture)
            }
            publish(receivedAt: 0)
        }
    }

    /// The value a parameter shows now (MIDI pickup); nil when the fixture does not exist.
    public func resolvedRaw(_ fixture: FixtureRef, _ parameter: ParameterID) -> UInt16? {
        queue.sync { resolvers[fixture]?.resolved(parameter).raw }
    }

    /// Where a cue's fades start (B446), in one sync: under ltp what the parameter shows (a console that moved it since
    /// included), under the other policies the internal slot's value (the cue's own, or the UI, OSC or MIDI value that
    /// replaced it): a console above the cue under htp is no level of the cue list's, and a fade from it would hold that
    /// level after the console is pulled down. nil (the cue list's own value then): no such fixture, or nothing holds the
    /// parameter (under ltp neither an internal source nor a console). A new resolver gets the cue values first
    /// (`applyPatch`), so the slot holds the cue's value unless a UI, OSC or MIDI value replaced it.
    public func fadeStarts(_ keys: [(FixtureRef, ParameterID)]) -> [UInt16?] {
        queue.sync {
            keys.map { fixture, parameter in
                resolvers[fixture].flatMap { resolver in
                    guard resolver.policy == .ltp else { return resolver.internalValue(parameter) }
                    let resolved = resolver.resolved(parameter)
                    return resolved.source == .none ? nil : resolved.raw
                }
            }
        }
    }

    /// Compare (`output.show`): `preset` on outputs `ids` for 5 s from now, or 0 to end it.
    public func show(_ ids: [Int], preset: Int) {
        queue.async { [self] in show(ids, preset: preset, at: Self.now) }
    }

    /// `fixture.keep`: restart the expiry clock of a fixture's UI values.
    public func keepUI(_ fixture: FixtureRef) {
        queue.async { [self] in keepUI(fixture, at: Self.now) }
    }

    /// `fixture.release`: drop UI and MIDI values of one fixture (nil = all).
    public func releaseUI(_ fixture: FixtureRef?) {
        queue.async { [self] in
            for key in resolvers.keys where fixture == nil || key == fixture {
                resolvers[key]?.clearInternal(source: .ui)
                resolvers[key]?.clearInternal(source: .midi)
                restoreCue(key)
                uiClock[key] = nil
            }
            publish(receivedAt: 0)
        }
    }

    /// Replaces the patch and the fixtures that exist (`patch.set`, `layers.setCount`, `output.add`, undo, project load;
    /// `fixtures` nil: the patched ones).
    public func setPatch(_ patch: Patch, fixtures: Set<FixtureRef>? = nil) {
        let fixtures = fixtures ?? Set(patch.entries.map(\.fixture))
        queue.async { [self] in applyPatch(patch, fixtures: fixtures, at: Self.now) }
    }

    /// Resolvers of fixtures that stay keep their state, but one that lost its patch entry or moved to another universe
    /// drops the console's values; a new one takes the policy and the cue's values. A new or changed entry on a universe
    /// that is being received takes that universe's values now, not at its next packet (a console that sends only
    /// changes may wait a second).
    func applyPatch(_ patch: Patch, fixtures: Set<FixtureRef>, at now: TimeInterval) {
        let previous = self.patch
        self.patch = patch
        table.patched = Set(patch.universes)
        var kept: [FixtureRef: FixtureResolver] = [:]
        for fixture in fixtures {
            let was = previous.entry(for: fixture), entry = patch.entry(for: fixture), isNew = resolvers[fixture] == nil
            var resolver = resolvers[fixture] ?? FixtureResolver(mode: fixture.mode, policy: policy)
            if isNew {
                for output in cue.outputs where output.fixture == fixture {
                    resolver.setInternal(output.parameter, raw: output.raw, source: .cue, at: cue.at)
                }
            } else if let was, was.universe != entry?.universe {
                resolver.clearDMX()
            }
            if let entry, entry != was || isNew, table.status(for: entry.universe, at: now).active,
                let slots = table.slots(for: entry.universe), let raw = ChannelMap.rawValues(mode: fixture.mode, slots: slots, address: entry.address)
            {
                resolver.updateDMX(raw, at: now)
            }
            kept[fixture] = resolver
        }
        resolvers = kept
        applyLossModes()
        publish(receivedAt: 0, at: now)
    }

    public var currentPatch: Patch { queue.sync { patch } }

    /// `universe.set`, undo, project load (B28).
    public func setUniverseSettings(_ settings: [UniverseID: UniverseSettings]) {
        queue.async { [self] in configure(settings, at: Self.now) }
    }

    /// Patched universes set to an interface this Mac does not have, as "A 0.0.1: en5" (readiness).
    public func missingInterfaces() -> [String] {
        let list = interfaceList()  // getifaddrs: before the sync, not on the DMX queue (B285)
        return queue.sync {
            patch.universes.compactMap { id in
                let s = table.settings(for: id)
                return s.subnets(in: list)?.isEmpty == true ? "\(id): \(s.interface)" : nil
            }
        }
    }

    /// Resolved raw values of every fixture, in channel-map order (OSC feedback, B36). Only copies on the DMX
    /// queue; the addresses are built by the caller on its own queue.
    public func resolvedRaw() -> [FixtureRef: [UInt16]] {
        queue.sync { resolvers.mapValues { $0.resolvedAll().map(\.raw) } }
    }

    /// The merged 512 slots of a universe for the DMX monitor stream; nil until a packet arrived.
    public func slots(for universe: UniverseID) -> [UInt8]? { queue.sync { table.slots(for: universe) } }

    public func setPolicy(_ policy: SourcePolicy, for fixture: FixtureRef) {
        queue.async { [self] in resolvers[fixture]?.policy = policy }
    }

    /// The project's source policy for every fixture, also those a later `setPatch` adds.
    public func setPolicy(_ policy: SourcePolicy) {
        queue.async { [self] in
            self.policy = policy
            for key in resolvers.keys { resolvers[key]?.policy = policy }
            publish(receivedAt: 0)  // the output follows at once, not at the next DMX change
        }
    }

    /// The live document's snapshot (the feed, 10 Hz while a client is connected); kept for `recentSnapshot`.
    public func snapshot() -> LiveSnapshot {
        let now = Self.now
        let snapshot = snapshot(at: now)
        lastSnapshot.withLock { $0 = (now, snapshot) }
        return snapshot
    }

    /// `GET /api/live` (B285): it needs no role, so a request loop must not cost a snapshot each. The feed's last one
    /// while it is at most `maxAge` old, else a new one.
    public func recentSnapshot(maxAge: TimeInterval = 0.2) -> LiveSnapshot {
        if let last = lastSnapshot.withLock({ $0 }), Self.now - last.at <= maxAge { return last.snapshot }
        return snapshot()
    }

    /// Taken by readers only, never on the DMX queue.
    private let lastSnapshot = Mutex<(at: TimeInterval, snapshot: LiveSnapshot)?>(nil)

    /// `live.osc.recent`, oldest first: the time (Unix seconds) and the message in its OSC spelling, address then arguments.
    public func recentOSC() -> [(at: Double, text: String)] {
        let n = Self.oscRecentCount
        // copied out element by element, so the ring is never shared and the next write stays in place
        let entries = queue.sync { (0..<oscCount).map { oscRing[(oscNext - oscCount + $0 + n) % n] } }
        let unix = Date().timeIntervalSince1970 - Self.now  // host time to Unix seconds
        return entries.map { ($0.at + unix, Self.text($0.message)) }
    }

    /// The row text, bounded: OSC arrives unauthenticated and the address map reads at most two arguments, so a 64 KiB
    /// datagram must not become a 64 KiB row (sent to every client). At most 8 arguments, then "… (+n)"; the address
    /// and each string cut to 64 characters with "…".
    static func text(_ message: OSCMessage) -> String {
        // prefix first: counting a 64 KiB string on every live publish would cost what the cap is there to save
        func cut(_ s: String) -> String { s.prefix(65).count > 64 ? s.prefix(64) + "…" : s }
        var parts = [cut(message.address)]
        for argument in message.arguments.prefix(8) {
            switch argument {
            case .int32(let v): parts.append("\(v)")
            case .int64(let v): parts.append("\(v)")
            case .float32(let v): parts.append("\(v)")
            case .double(let v): parts.append("\(v)")
            case .string(let s): parts.append("\"\(cut(s))\"")
            case .blob(let b): parts.append("blob(\(b.count))")
            case .timetag(let t): parts.append("\(t)")
            case .bool, .null, .impulse: parts.append(String(argument.typeTag))
            }
        }
        if message.arguments.count > 8 { parts.append("… (+\(message.arguments.count - 8))") }
        return parts.joined(separator: " ")
    }

    /// Only copies on the DMX queue (B285: formatting every parameter there held it about 1 ms at the limits); the
    /// specs, labels and strings are made on the caller's thread.
    func snapshot(at now: TimeInterval) -> LiveSnapshot {
        let (statuses, copies, universesRefused) = queue.sync {
            (
                Set(table.knownUniverses + patch.universes).sorted().map { table.status(for: $0, at: now) },
                resolvers.map { fixture, resolver in
                    (
                        fixture: fixture, policy: resolver.policy, resolved: resolver.resolvedAll(), internals: resolver.internalValues(),
                        // UI values mask the console (`masksConsole`) only with DMX coming in
                        uiLeft: resolver.hasDMX ? uiClock[fixture].map { max(0, Self.uiExpiry - $0.masked - (now - $0.tick)) } : nil
                    )
                },
                table.universesRefused
            )
        }
        let age = { (at: TimeInterval) in ((now - at) * 1000).rounded() / 1000 }
        whileFormatting?()
        let universes = statuses.map { status in
            UniverseInfo(
                id: status.universe.description, active: status.active, packets: status.packets, source: status.source,
                ageSeconds: status.lastSeen > 0 ? age(status.lastSeen) : -1, conflict: status.conflict,
                limits: status.limits.map { l in
                    let count = { (c: UniverseLimits.Count) in c.count > 0 ? UniverseInfo.Limits.Count(count: c.count, ageSeconds: age(c.at)) : nil }
                    return UniverseInfo.Limits(sourcesRefused: count(l.sourcesRefused), sourcesReplaced: count(l.sourcesReplaced), sendersIgnored: count(l.sendersIgnored))
                })
        }
        var fixtures: [String: [ResolvedParameterInfo]] = [:]
        var policies: [String: String] = [:]
        var internalValues: [String: [InternalValueInfo]] = [:]
        var uiExpiresIn: [String: Double] = [:]
        for copy in copies {
            let name = copy.fixture.description
            if !copy.internals.isEmpty {
                internalValues[name] = copy.internals.map { InternalValueInfo(key: $0.parameter.key, raw: $0.raw, source: $0.source.rawValue) }
            }
            fixtures[name] = zip(ChannelMap.specs(for: copy.fixture.mode), copy.resolved).map { spec, value in
                ResolvedParameterInfo(
                    key: spec.id.key, name: spec.name, raw: value.raw, physical: spec.physical(fromRaw: value.raw),
                    label: spec.label(forRaw: value.raw), unit: spec.unit, source: value.source.rawValue)
            }
            policies[name] = copy.policy.rawValue
            if let left = copy.uiLeft, copy.resolved.contains(where: { Self.isController($0.source) }) { uiExpiresIn[name] = left.rounded(.up) }
        }
        return LiveSnapshot(
            universes: universes, fixtures: fixtures, policies: policies, internalValues: internalValues, uiExpiresIn: uiExpiresIn,
            universesRefused: universesRefused.packets > 0 ? UniversesRefusedInfo(packets: universesRefused.packets, ageSeconds: age(universesRefused.at)) : nil)
    }

    /// Test hook: called once per snapshot, after the copy and before the formatting.
    nonisolated(unsafe) var whileFormatting: (@Sendable () -> Void)?
}
