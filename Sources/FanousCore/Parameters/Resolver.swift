// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

public enum SourcePolicy: String, Codable, Sendable, CaseIterable { case dmx, `internal`, ltp, htp }

public enum ValueSource: String, Codable, Sendable, Equatable { case none, dmx, cue, osc, ui, midi }

public struct ResolvedValue: Equatable, Sendable {
    public var raw: UInt16
    public var source: ValueSource
    public var changedAt: TimeInterval
}

/// Combines DMX and internal sources for one fixture (DESIGN.md §7.2, ADR-0009).
/// Values are raw DMX units; `ChannelMap` converts them to physical units.
public struct FixtureResolver: Sendable {
    public let mode: FixtureMode
    public var policy: SourcePolicy
    public private(set) var hasDMX = false
    /// DMX arrived since the resolver was made or last cleared (DESIGN.md §6.6): only then does the DMX side compete in
    /// `ltp` and `htp`. Unlike `hasDMX` it stays set after a loss, while the held values still apply.
    public private(set) var dmxReceived = false
    /// Hold on loss `internal` (B28): without DMX the fixture resolves as policy `internal`.
    public var internalWithoutDMX = false
    /// How many parameters an internal source holds: "no internal value" without building `internalValues()`.
    public private(set) var internalCount = 0

    private let specs: [ParameterSpec]
    private var dmxRaw: [UInt16]
    private var dmxChangedAt: [TimeInterval]
    private var internalRaw: [UInt16?]
    private var internalSource: [ValueSource]
    private var internalChangedAt: [TimeInterval]
    /// When the cue source last set each parameter, kept when another internal source replaces it (B288).
    private var cueChangedAt: [TimeInterval]

    public init(mode: FixtureMode, policy: SourcePolicy = .dmx) {
        self.mode = mode
        self.policy = policy
        specs = ChannelMap.specs(for: mode)
        dmxRaw = specs.map(\.defaultRaw)
        dmxChangedAt = Array(repeating: 0, count: specs.count)
        internalRaw = Array(repeating: nil, count: specs.count)
        internalSource = Array(repeating: .none, count: specs.count)
        internalChangedAt = Array(repeating: 0, count: specs.count)
        cueChangedAt = Array(repeating: 0, count: specs.count)
    }

    /// New DMX frame (raw values in spec order, from `ChannelMap.rawValues`).
    /// Returns whether anything a reader can see changed: a value, or signal coming back after a loss.
    @discardableResult
    public mutating func updateDMX(_ raw: [UInt16], at time: TimeInterval) -> Bool {
        precondition(raw.count == specs.count)
        var changed = !hasDMX
        hasDMX = true
        dmxReceived = true
        for i in raw.indices where raw[i] != dmxRaw[i] {
            dmxRaw[i] = raw[i]
            dmxChangedAt[i] = time
            changed = true
        }
        return changed
    }

    /// `updateDMX` straight from a universe's slots, the fixture at `address` (B307: no array of raw values per packet);
    /// nil when it does not fit, where `ChannelMap.rawValues` gives nil.
    public mutating func updateDMX(slots: [UInt8], address: Int, at time: TimeInterval) -> Bool? {
        guard ChannelMap.fits(mode, at: address, in: slots.count) else { return nil }
        var changed = !hasDMX
        hasDMX = true
        dmxReceived = true
        for i in specs.indices {
            let raw = ChannelMap.raw(specs[i], slots: slots, address: address)
            if raw != dmxRaw[i] {
                dmxRaw[i] = raw
                dmxChangedAt[i] = time
                changed = true
            }
        }
        return changed
    }

    /// Signal loss: values are held (Catalyst behaviour); only the flag changes.
    public mutating func markDMXLost() { hasDMX = false }

    /// Unpatched, or moved to another universe (DESIGN.md §6.6): the DMX side goes back to the defaults, so the fixture
    /// never holds the console's last look; the internal values stay.
    public mutating func clearDMX() {
        for i in specs.indices { (dmxRaw[i], dmxChangedAt[i]) = (specs[i].defaultRaw, 0) }
        (hasDMX, dmxReceived, internalWithoutDMX) = (false, false, false)
    }

    public mutating func setInternal(_ id: ParameterID, raw: UInt16, source: ValueSource, at time: TimeInterval) {
        let i = ChannelMap.index(of: id)
        if internalRaw[i] == nil { internalCount += 1 }
        internalRaw[i] = specs[i].clamped(raw)
        internalSource[i] = source
        internalChangedAt[i] = time
        if source == .cue { cueChangedAt[i] = time }
    }

    /// One parameter, only when `source` set it.
    public mutating func clearInternal(_ id: ParameterID, source: ValueSource) {
        let i = ChannelMap.index(of: id)
        if internalSource[i] == source { clear(i) }
    }

    public mutating func clearInternal(source: ValueSource) {
        for i in internalRaw.indices where internalSource[i] == source { clear(i) }
    }

    private mutating func clear(_ i: Int) {
        if internalRaw[i] != nil { internalCount -= 1 }
        internalRaw[i] = nil
        internalSource[i] = .none
    }

    public func resolved(_ id: ParameterID) -> ResolvedValue { resolved(index: ChannelMap.index(of: id)) }

    /// The value an internal source (cue, UI, OSC, MIDI) holds for `id`, whatever the policy; nil when none does.
    public func internalValue(_ id: ParameterID) -> UInt16? { internalRaw[ChannelMap.index(of: id)] }

    /// Whether an internal source holds `id`, whatever the policy.
    public func hasInternal(_ id: ParameterID) -> Bool { internalRaw[ChannelMap.index(of: id)] != nil }

    /// When the cue source last set `id` (0: never), also after another internal source replaced it.
    public func cueStamp(_ id: ParameterID) -> TimeInterval { cueChangedAt[ChannelMap.index(of: id)] }

    /// Values internal sources have set, whether or not the policy lets them through (the UI greys them out).
    public func internalValues() -> [(parameter: ParameterID, raw: UInt16, source: ValueSource)] {
        specs.indices.compactMap { i in internalRaw[i].map { (specs[i].id, $0, internalSource[i]) } }
    }

    public func resolvedAll() -> [ResolvedValue] { specs.indices.map(resolved(index:)) }

    public func physical(_ id: ParameterID) -> Double {
        ChannelMap.spec(id).physical(fromRaw: resolved(id).raw)
    }

    private func resolved(index i: Int) -> ResolvedValue {
        let policy = internalWithoutDMX && !hasDMX ? .internal : self.policy
        let dmx = ResolvedValue(raw: dmxRaw[i], source: hasDMX || dmxChangedAt[i] > 0 ? .dmx : .none, changedAt: dmxChangedAt[i])
        guard let internalValue = internalRaw[i] else {
            return policy == .internal ? ResolvedValue(raw: specs[i].defaultRaw, source: .none, changedAt: 0) : dmx
        }
        let internalResolved = ResolvedValue(raw: internalValue, source: internalSource[i], changedAt: internalChangedAt[i])
        switch policy {
        case .dmx: return dmx
        case .internal: return internalResolved
        case .ltp, .htp:
            // no DMX received: a default (Master at full) must not beat a value on a fixture no console reaches
            guard dmxReceived else { return internalResolved }
            if policy == .htp, specs[i].isContinuous { return internalResolved.raw >= dmx.raw ? internalResolved : dmx }
            return internalResolved.changedAt >= dmx.changedAt ? internalResolved : dmx
        }
    }
}
