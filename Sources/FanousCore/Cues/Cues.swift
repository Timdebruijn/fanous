// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

public struct CueValue: Codable, Equatable, Sendable {
    public var fixture: FixtureRef
    public var parameter: ParameterID
    public var raw: UInt16
    public var fadeTime: Double?

    public init(fixture: FixtureRef, parameter: ParameterID, raw: UInt16, fadeTime: Double? = nil) {
        self.fixture = fixture
        self.parameter = parameter
        self.raw = raw
        self.fadeTime = fadeTime
    }
}

public struct Cue: Codable, Equatable, Sendable, Identifiable {
    public var id: UUID
    public var number: Double
    public var name: String
    public var fadeTime: Double
    public var values: [CueValue]
    public var timecodeTrigger: Timecode?
    public var followTime: Double?

    public init(
        id: UUID = UUID(), number: Double, name: String = "", fadeTime: Double = 0, values: [CueValue] = [],
        timecodeTrigger: Timecode? = nil, followTime: Double? = nil
    ) {
        self.id = id
        self.number = number
        self.name = name
        self.fadeTime = fadeTime
        self.values = values
        self.timecodeTrigger = timecodeTrigger
        self.followTime = followTime
    }
}

public struct CueList: Codable, Equatable, Sendable {
    public private(set) var cues: [Cue]

    public init(cues: [Cue] = []) { self.cues = cues.sorted { $0.number < $1.number } }

    public mutating func insert(_ cue: Cue) {
        cues.removeAll { $0.id == cue.id || $0.number == cue.number }
        cues.append(cue)
        cues.sort { $0.number < $1.number }
    }

    public mutating func remove(id: UUID) { cues.removeAll { $0.id == id } }

    /// The cue with exactly this number (an OSC `f` argument is made exact before: `OSCAddressMap.cueNumber`).
    public func index(ofNumber number: Double) -> Int? { cues.firstIndex { $0.number == number } }

    /// A cue number as the web UI's cue list prints it (`formatNumber`): up to three decimals, no trailing zeros; except
    /// an exact tie in the fourth decimal (2.0625: "2.062" here, "2.063" there) and numbers from 1e21 up (all digits here,
    /// an exponent there). A number below 0.0005 reads "0", so a goto to 0.0004 is refused as "no cue 0".
    public static func text(_ number: Double) -> String {
        guard number.isFinite else { return "—" }
        var text = String(format: "%.3f", number)
        while text.hasSuffix("0") { text.removeLast() }
        if text.hasSuffix(".") { text.removeLast() }
        return text == "-0" ? "0" : text
    }

    /// The cue a resume lands on (B284): that cue if it is still in the list, else the nearest one numbered before it,
    /// as `CueEngine.replace(list:)` falls back for a removed current cue; nil when there is none.
    public func resuming(id: UUID?, number: Double?) -> Cue? {
        if let id, let cue = cues.first(where: { $0.id == id }) { return cue }
        guard let number else { return nil }
        return cues.last { $0.number < number }
    }
}

/// Go/back/goto with per-cue fades, timecode triggers and follows (DESIGN.md §15.2).
/// Pure: feed it the clock, read `tick` output into the resolver as the cue source.
public struct CueEngine: Sendable {
    struct Key: Hashable, Sendable {
        let fixture: FixtureRef
        let parameter: ParameterID
    }

    struct Fade: Sendable {
        var from: Double
        var to: Double
        var start: TimeInterval
        var duration: Double
    }

    public private(set) var list: CueList
    /// The current cue is tracked by id so list edits (insert/remove before it) keep it correct.
    private var currentID: UUID?
    private var held: [Key: UInt16] = [:]
    private var fades: [Key: Fade] = [:]
    private var owner: [Key: UUID] = [:]  // the cue that last set each key
    private var follow: (from: UUID, fireAt: TimeInterval)?  // fires the cue after `from`
    private var lastTimecodeSeconds: Double?
    private var lastTimecodeRate: TimecodeRate?
    /// Keys a fire or a resume set since the last `tick`: changed even when the value is the one already held (B288).
    private var fired: Set<Key> = []
    /// What the last `tick` returned, to tell a fade step that moved a value from one that did not.
    private var last: [Key: UInt16] = [:]
    /// What the last `tick` changed (B288): the values a fire or a resume set and the fade steps that moved a value. Only
    /// these are stamped into the resolvers, so a console, UI, OSC or MIDI value set since keeps its parameter until a cue
    /// that holds that parameter fires again (GO, Back, Go to, a follow or a timecode trigger) or a fade step moves it.
    public private(set) var changed: [CueValue] = []
    /// Counts what changes `targets` or the current cue (a fire, a list edit, a resume), so a reader builds them only then.
    public private(set) var revision = 0

    public var currentIndex: Int? { currentID.flatMap { id in list.cues.firstIndex { $0.id == id } } }

    public init(list: CueList) { self.list = list }

    /// Where a fire's fades start, in the order of its values (nil: unknown): what the parameter shows of the cue list's
    /// part, which a fader or a console may have taken since, not the list's own last value (B446). Read once per fire that
    /// fades, never per fade step.
    public typealias Shown = ([CueValue]) -> [UInt16?]

    public mutating func replace(list: CueList) {
        let old = self.list.cues
        self.list = list
        let alive = Set(list.cues.map(\.id))
        // a removed current cue falls back to the nearest earlier surviving one
        if let id = currentID, !alive.contains(id), let at = old.firstIndex(where: { $0.id == id }) {
            currentID = old[..<at].last { alive.contains($0.id) }?.id
        }
        if let f = follow, !alive.contains(f.from) { follow = nil }
        revision &+= 1
        // release what removed cues were asserting
        for (key, id) in owner where !alive.contains(id) {
            held[key] = nil
            fades[key] = nil
            owner[key] = nil
        }
    }

    public var current: Cue? { currentIndex.map { list.cues[$0] } }
    public var next: Cue? {
        let index = (currentIndex ?? -1) + 1
        return index < list.cues.count ? list.cues[index] : nil
    }

    public mutating func go(at time: TimeInterval, shown: Shown = { _ in [] }) {
        let index = (currentIndex ?? -1) + 1
        guard index < list.cues.count else { return }
        fire(index: index, at: time, shown: shown)
    }

    public mutating func back(at time: TimeInterval, shown: Shown = { _ in [] }) {
        guard let index = currentIndex, index > 0 else { return }
        fire(index: index - 1, at: time, shown: shown)
    }

    public mutating func goto(number: Double, at time: TimeInterval, shown: Shown = { _ in [] }) {
        guard let index = list.index(ofNumber: number) else { return }
        fire(index: index, at: time, shown: shown)
    }

    /// What the list asserts, by owning cue, a running fade at its target: what a resume after a crash or a restart
    /// puts back (B284). Built when `revision` changes, not per tick.
    public var targets: [UUID: [CueValue]] {
        var out: [UUID: [CueValue]] = [:]
        for (key, id) in owner {
            guard let raw = fades[key].map({ UInt16($0.to.rounded()) }) ?? held[key] else { continue }
            out[id, default: []].append(CueValue(fixture: key.fixture, parameter: key.parameter, raw: raw))
        }
        return out
    }

    /// Show mode resumed (B284): `targets` back as the held values with their owners, at once (no fade); an entry whose
    /// cue left the list is dropped, as `replace(list:)` releases it. `current` stays current if it is still in the
    /// list, else the nearest earlier cue by `number` (`CueList.resuming`). Nothing of before survives: no fade, no
    /// follow, and timecode is unarmed until its next frame, so a trigger already passed does not fire again.
    public mutating func resume(current: UUID?, number: Double?, targets: [UUID: [CueValue]]) {
        held = [:]
        fades = [:]
        owner = [:]
        follow = nil
        lastTimecodeSeconds = nil
        let alive = Set(list.cues.map(\.id))
        for (id, values) in targets where alive.contains(id) {
            for value in values {
                let key = Key(fixture: value.fixture, parameter: value.parameter)
                held[key] = ChannelMap.spec(value.parameter).clamped(value.raw)
                owner[key] = id
                fired.insert(key)
            }
        }
        currentID = list.resuming(id: current, number: number)?.id
        revision &+= 1
    }

    /// Fires every cue whose trigger lies in (previous, current]. A jump backwards re-arms. A time that does not run (an
    /// MTC locate, B292) fires nothing, like a jump: the cues it passes are skipped.
    public mutating func timecode(_ timecode: Timecode, at time: TimeInterval, running: Bool = true, shown: Shown = { _ in [] }) {
        let seconds = timecode.secondsValue
        // an LTC park: the last running frame R went in as R + 1 (B290), the still frame as R; the last time stays, so the
        // cue at R + 1 is not armed again to fire a second time on play
        let park = !running && lastTimecodeSeconds.map { seconds < $0 && $0 - seconds <= 2.01 / timecode.rate.exactFrameRate } == true
        // B332: a source that changes its rate keeps its time, but the same moment can read up to a frame earlier at the
        // new rate (10:21 at 25 is 10.840 s, 10:25 at 30 is 10.833 s). On the first frame at another rate a step back of at
        // most two frames of the slower rate (as the park rule: a frame of quantisation and one of delivery) keeps the last
        // time, so a cue in that gap does not fire again; a longer step back is a real jump and re-arms as at one rate.
        let held = lastTimecodeRate.flatMap { rate in
            lastTimecodeSeconds.map { last in
                rate != timecode.rate && seconds < last && last - seconds <= 2.01 / min(rate.exactFrameRate, timecode.rate.exactFrameRate)
            }
        } == true
        lastTimecodeRate = timecode.rate
        defer { if !park && !held { lastTimecodeSeconds = seconds } }
        // compare in seconds: the trigger may be written at another rate than the incoming clock
        guard running, let last = lastTimecodeSeconds, seconds > last, seconds - last < 5 else { return }
        let eps = 1e-6
        for (index, cue) in list.cues.enumerated() {
            guard let trigger = cue.timecodeTrigger else { continue }
            let at = trigger.secondsValue
            if at > last + eps && at <= seconds + eps { fire(index: index, at: time, shown: shown) }
        }
    }

    private mutating func fire(index: Int, at time: TimeInterval, shown: Shown) {
        let cue = list.cues[index]
        currentID = cue.id
        // no read for a cue that only snaps or switches choices (file, modes)
        let fading = cue.values.contains { ($0.fadeTime ?? cue.fadeTime) > 0 && ChannelMap.spec($0.parameter).isContinuous }
        let showing = fading ? shown(cue.values) : []
        for (i, value) in cue.values.enumerated() {
            let key = Key(fixture: value.fixture, parameter: value.parameter)
            let spec = ChannelMap.spec(value.parameter)
            let duration = value.fadeTime ?? cue.fadeTime
            owner[key] = cue.id
            // a key an earlier fire of this step set (a Follow of 0, two timecode triggers in one frame) starts from that
            // fire's value: what was read shows the state before the step
            let pending = !fired.insert(key).inserted
            let from = Double((pending || i >= showing.count ? nil : showing[i]) ?? currentRaw(key, at: time) ?? spec.defaultRaw)
            if spec.isContinuous && duration > 0 {
                fades[key] = Fade(from: from, to: Double(spec.clamped(value.raw)), start: time, duration: duration)
            } else {
                fades[key] = nil
                held[key] = spec.clamped(value.raw)
            }
        }
        follow = cue.followTime.map { (cue.id, time + $0) }
        revision &+= 1
    }

    private func currentRaw(_ key: Key, at time: TimeInterval) -> UInt16? {
        if let fade = fades[key] { return UInt16(fade.value(at: time).rounded()) }
        return held[key]
    }

    /// Advances fades and follows; returns every value the cue list currently asserts. `shown` is asked only when a follow
    /// fires.
    public mutating func tick(at time: TimeInterval, shown: Shown = { _ in [] }) -> [CueValue] {
        if let follow, time >= follow.fireAt {
            self.follow = nil
            if let at = list.cues.firstIndex(where: { $0.id == follow.from }), at + 1 < list.cues.count { fire(index: at + 1, at: time, shown: shown) }
        }
        for (key, fade) in fades where time >= fade.start + fade.duration {
            held[key] = UInt16(fade.to.rounded())
            fades[key] = nil
        }
        var now = held
        for (key, fade) in fades { now[key] = UInt16(fade.value(at: time).rounded()) }
        func values(_ d: [Key: UInt16]) -> [CueValue] {
            d.map { CueValue(fixture: $0.key.fixture, parameter: $0.key.parameter, raw: $0.value) }
                .sorted { "\($0.fixture) \($0.parameter)" < "\($1.fixture) \($1.parameter)" }
        }
        changed = values(now.filter { fired.contains($0.key) || last[$0.key] != $0.value })
        (fired, last) = ([], now)
        return values(now)
    }

    public var isFading: Bool { !fades.isEmpty }
    public var hasPendingFollow: Bool { follow != nil }
}

extension CueEngine.Fade {
    func value(at time: TimeInterval) -> Double {
        guard duration > 0 else { return to }
        let progress = min(1, max(0, (time - start) / duration))
        return from + (to - from) * progress
    }
}
