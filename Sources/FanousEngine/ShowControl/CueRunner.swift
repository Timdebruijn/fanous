// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import QuartzCore
import Synchronization

/// Runs the project's cue list (DESIGN.md §15.2): go/back/goto from commands, OSC and the Space key,
/// timecode triggers from the clock, fades ticked at 50 Hz while anything is fading or a follow is pending.
/// Cue values reach the resolvers as the cue source, stamped only when a fire or a fade step changes them (B288).
public final class CueRunner: @unchecked Sendable {
    public struct Status: Sendable, Equatable {
        public var current: Double?
        public var currentName: String?
        public var next: Double?
        public var nextName: String?
        public var fading: Bool
        public var count: Int
    }

    private let queue = DispatchQueue(label: "org.fanous.cues", qos: .userInitiated)
    private let engine = Mutex(CueEngine(list: CueList()))
    private let dmx: DMXStore
    private var timer: DispatchSourceTimer?
    public let status = Mutex(Status(current: nil, currentName: nil, next: nil, nextName: nil, fading: false, count: 0))
    /// B284: called on the cue queue when the current cue or the held values change (a fire, a list edit, a resume), not
    /// per tick, with the current cue and `CueEngine.targets`; set before the first command. It must not block: the
    /// engine hands them to the show-state file off this queue.
    public var onStateChange: (@Sendable (Cue?, [UUID: [CueValue]]) -> Void)?
    private var lastRevision = 0  // cue queue only
    private var sent: [CueValue] = []  // cue queue only: what the resolvers were last given
    private var stopped = false  // cue queue only: set by `stop`, after which nothing changes
    /// B324: blocks handed to the cue queue that have not run yet. While none waits, `engine` is what a GO finds.
    let waiting = Atomic<Int>(0)

    public init(dmx: DMXStore) {
        self.dmx = dmx
    }

    /// `resuming` (B284, at start when show mode resumes): the stored state, applied in the same step as the list, so
    /// only the resumed state is ever reported. See `CueEngine.resume(current:number:targets:)`.
    public func replace(list: CueList, resuming state: (current: UUID?, number: Double?, targets: [UUID: [CueValue]])? = nil) {
        enqueue { [self] in
            guard !stopped else { return }
            engine.withLock { e in
                e.replace(list: list)
                if let state { e.resume(current: state.current, number: state.number, targets: state.targets) }
            }
            tick()  // pushes the released (or resumed) values to the resolvers
        }
    }

    /// Returns once what was queued before has run, so what that sent the DMX queue is queued there first (B334: the
    /// resumed cue values before the restored UI, OSC and MIDI values).
    public func flush() { queue.sync {} }

    /// GO, BACK and GOTO return false, and queue nothing, when they would fire nothing (B324): past the last cue, before
    /// the first, a number not in the list. That is known only while nothing waits on the cue queue (a list edit, another
    /// GO, a timecode frame): then they are queued and answer true, as before. The follow timer's ticks are not counted:
    /// a follow only moves forward, so a refused GO is never wrong; a BACK at the first cue in the instant its follow is
    /// due is refused, where the old code fired the first cue again (the follow ran first, then the BACK).
    @discardableResult public func go() -> Bool {
        guard fires({ ($0.currentIndex ?? -1) + 1 < $0.list.cues.count }) else { return false }
        enqueue { [self] in act { $0.go(at: CACurrentMediaTime(), shown: shown) } }
        return true
    }
    @discardableResult public func back() -> Bool {
        guard fires({ ($0.currentIndex ?? 0) > 0 }) else { return false }
        enqueue { [self] in act { $0.back(at: CACurrentMediaTime(), shown: shown) } }
        return true
    }
    @discardableResult public func goto(_ number: Double) -> Bool {
        guard fires({ $0.list.index(ofNumber: number) != nil }) else { return false }
        enqueue { [self] in act { $0.goto(number: number, at: CACurrentMediaTime(), shown: shown) } }
        return true
    }

    private func fires(_ test: (CueEngine) -> Bool) -> Bool {
        waiting.load(ordering: .sequentiallyConsistent) > 0 || engine.withLock { test($0) }
    }

    private func enqueue(_ body: @escaping @Sendable () -> Void) {
        waiting.add(1, ordering: .sequentiallyConsistent)
        queue.async { [self] in
            body()
            waiting.subtract(1, ordering: .sequentiallyConsistent)
        }
    }

    /// From the timecode clock (any thread): fires cues whose trigger was crossed.
    public func timecode(_ timecode: Timecode, running: Bool = true) {
        enqueue { [self] in act { $0.timecode(timecode, at: CACurrentMediaTime(), running: running, shown: shown) } }
    }

    /// B446: where a fire's fades start (`DMXStore.fadeStarts`): one short sync on the DMX queue per fire (which runs after
    /// the cue values this queue sent before), never per fade step.
    private func shown(_ values: [CueValue]) -> [UInt16?] { dmx.fadeStarts(values.map { ($0.fixture, $0.parameter) }) }

    private func act(_ body: (inout CueEngine) -> Void) {
        guard !stopped else { return }
        engine.withLock { body(&$0) }
        tick()
        // B308: a timecode frame that fires nothing makes no timer (it made one per frame, which ticked once and went)
        if engine.withLock({ $0.isFading || $0.hasPendingFollow }) { ensureTimer() }
    }

    private func ensureTimer() {
        guard timer == nil else { return }
        timer = DispatchSource.repeating(every: 0.02, on: queue) { [self] in
            tick()
            if !engine.withLock({ $0.isFading || $0.hasPendingFollow }) {
                timer?.cancel()
                timer = nil
            }
        }
    }

    private func tick() {
        let (outputs, changed) = engine.withLock { e in (e.tick(at: CACurrentMediaTime(), shown: shown), e.changed) }
        // B288: a tick that changes nothing (a timecode frame, a GO's held values) restamps nothing
        if !changed.isEmpty || outputs != sent {
            dmx.setCue(outputs, changed: changed)
            sent = outputs
        }
        publish()
    }

    private func publish() {
        let last = lastRevision
        let (s, changed) = engine.withLock { e -> (Status, (revision: Int, current: Cue?, targets: [UUID: [CueValue]])?) in
            let status = Status(
                current: e.current?.number, currentName: e.current?.name, next: e.next?.number, nextName: e.next?.name, fading: e.isFading,
                count: e.list.cues.count)
            return (status, e.revision == last ? nil : (e.revision, e.current, e.targets))
        }
        status.withLock { $0 = s }
        if let changed {
            lastRevision = changed.revision
            onStateChange?(changed.current, changed.targets)
        }
    }

    /// After this no command, list edit or follow changes anything, so the state a stop keeps is the last one.
    public func stop() {
        queue.sync {
            stopped = true
            timer?.cancel()
            timer = nil
        }
    }
}
