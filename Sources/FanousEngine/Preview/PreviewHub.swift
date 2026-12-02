// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Metal
import Synchronization

/// One preview streamer per (target, size class) that has subscribers ("canvas" = "canvas:1", "canvas:<id>",
/// "output:<id>", "layer:<n>"; DESIGN.md §11.3, B32), created on demand and released with its last subscriber, so one
/// client's target or size never changes what another sees. The canvas 1 streamer at the default class always exists:
/// CITP consoles stream it. H.264 encoders are bounded across targets (`PreviewSize.maxEncoders`, B70), streamers of
/// either codec too (`PreviewSize.maxStreamers`, B301): `choose`.
public final class PreviewHub: @unchecked Sendable {
    /// A streamer's key: its target and its size class (`PreviewSize`).
    public struct Key: Hashable, Sendable {
        public var target: String
        public var width: Int
    }

    /// Replaced by `rebuild` (canvas size or rate changed); taken under `streamers` when both are needed.
    private let canvasBox: Mutex<PreviewStreamer>
    public var canvas: PreviewStreamer { canvasBox.withLock { $0 } }
    /// Makes a streamer of a pixel size at the rendered canvas rate.
    private let make: @Sendable (Int, Int) throws -> PreviewStreamer
    /// A target's picture size in pixels: canvas 1, a canvas that renders, a layer's canvas, an output's region; nil =
    /// no such target (refused).
    private let shape: @Sendable (String) -> (width: Int, height: Int)?
    private let streamers = Mutex<[Key: PreviewStreamer]>([:])
    /// The streamers `tap` walks; replaced (never mutated) when the set changes. Internal: a test holds it (B309).
    let active: Mutex<[PreviewStreamer]>
    /// Compositor thread: `active` as the tick took it, without waiting; on a busy lock the list taken last (B309).
    private var tickActive: [PreviewStreamer] = []
    /// Points a new output or layer streamer at its target; false for an unknown target. Set by the engine (output
    /// compile needs its project).
    nonisolated(unsafe) public var configure: (@Sendable (String, PreviewStreamer) -> Bool)?
    /// Compositor thread: a canvas of the running tick by id (`Compositor.tickCanvas`).
    nonisolated(unsafe) public var canvasTexture: ((Int) -> MTLTexture?)?
    /// The canvas an output (its first slice) or a layer shows, the second fallback at the encoder limit (B70); nil or
    /// unset: canvas 1. Set by the engine; takes only the engine's own locks.
    nonisolated(unsafe) public var canvasOf: (@Sendable (String) -> Int?)?
    /// H.264 subscribers on another streamer than their (target, size) at the encoder limit, or refused to JPEG, oldest
    /// first: `rebalance` moves them when an encoder is released (B70). Guarded by `streamers`.
    private var fallbacks: [(subscriber: PreviewStreamer.Subscriber, key: Key)] = []
    /// Runs a `remove`'s rebalance off the caller's thread; a test runs the work in the order it chooses (B253).
    nonisolated(unsafe) var schedule: @Sendable (@escaping @Sendable () -> Void) -> Void = { DispatchQueue.global(qos: .utility).async(execute: $0) }
    /// Tests: called after each viewer's step of a rebalance walk, outside the lock (B253).
    nonisolated(unsafe) var stepped: (@Sendable (PreviewStreamer.Subscriber) -> Void)?
    /// Live layer thumbnails (B29): one producer for every `thumbs` subscriber and CITP layer stream. Set by the engine
    /// before the first tick.
    nonisolated(unsafe) public var thumbnails: ThumbnailStreamer?
    /// Show mode (DESIGN.md §14, B42): one H.264 encoder per canvas (`capEncoders`). Guarded by `streamers`.
    private var capped = false

    private let logger: Logger

    public init(
        make: @escaping @Sendable (Int, Int) throws -> PreviewStreamer, shape: @escaping @Sendable (String) -> (width: Int, height: Int)?,
        logger: Logger = Logger(label: "org.fanous.preview")
    ) throws {
        let canvas = try Self.canvasStreamer(make, shape)
        canvasBox = Mutex(canvas)
        self.make = make
        self.shape = shape
        self.logger = logger
        active = Mutex([canvas])
    }

    private static func canvasStreamer(_ make: (Int, Int) throws -> PreviewStreamer, _ shape: (String) -> (width: Int, height: Int)?) throws -> PreviewStreamer {
        let size = PreviewSize.size(class: PreviewSize.defaultClass, shape: shape("canvas") ?? (16, 9))
        return try make(size.width, size.height)
    }

    /// Subscribes `connection`'s stream to `target` at the size class for `width` (nil: the default), creating that
    /// streamer when this is its first subscriber; at the encoder limit `choose` picks another. `announce` runs before
    /// the first frame can be sent (the `sub` reply carries the stream's size, whether it is JPEG and whether it is its
    /// canvas's stream instead of the target's, B96).
    public func attach(
        target requested: String, width: Int? = nil, connection: StateServer.Connection, stream: UInt32, jpeg: Bool,
        announce: (PreviewStreamer, _ jpeg: Bool, _ fallback: Bool) -> Void
    ) throws(Refusal) {
        let key = Key(target: requested == "canvas:1" ? "canvas" : requested, width: PreviewSize.sizeClass(wanted: width))
        // before `choose`, whose fallbacks would serve an unknown target its "canvas"; `shape` takes no lock of ours
        guard shape(key.target) != nil else { throw .badTarget }
        // compiling an output reads the project (the store's queue): never under our lock, the store calls
        // `refreshOutputs` from there. So the streamer is made outside it, and made again when the target changed shape
        // meanwhile (a rebuild keeps a streamer it did not see) or the size to fall back to lost its last subscriber
        for _ in 0..<8 {  // ponytail: bounded; a target that changes shape 8 times during one subscription is refused
            var fresh: PreviewStreamer?
            guard let first = streamers.withLock({ choose(key, jpeg: jpeg, in: $0) }) else { throw .tooManyStreams }
            if first.streamer == nil {
                guard let created = try? create(key) else { throw .badTarget }
                fresh = created
            }
            let attached: Bool? = streamers.withLock { all in
                // another client got there first, or the limit was reached meanwhile: ours is dropped
                guard let choice = choose(key, jpeg: jpeg, in: all) else { return false }
                guard let streamer = choice.streamer ?? install(fresh, as: key, in: &all) else { return nil }
                let subscriber = PreviewStreamer.Subscriber(connection: connection, stream: stream, jpeg: jpeg)
                if choice.fallback { fallbacks.append((subscriber, key)) }
                announce(streamer, choice.jpeg, choice.canvas)
                streamer.subscribe(PreviewStreamer.Subscriber(connection: connection, stream: stream, jpeg: choice.jpeg, fallback: choice.canvas))
                return true
            }
            if let attached {
                guard attached else { throw .tooManyStreams }
                return
            }
        }
        throw .badTarget
    }

    /// Why `attach` refused a subscription; `StateServer` replies with an `error` of that code.
    public enum Refusal: Error { case badTarget, tooManyStreams }

    /// Where a subscriber of `key` goes (B70, B301). H.264 within `PreviewSize.maxEncoders` (the canvas one counted) and
    /// `PreviewSize.maxStreamers`: its own. At a limit, a streamer that encodes already: its target's nearest size, else
    /// its canvas's nearest size; else refused to JPEG (the browser falls back to JPEG when no `stream` description
    /// comes). JPEG, and H.264 refused to it: its own streamer below `maxStreamers`, else the nearest size of its target
    /// or its canvas, of either codec; nil: none (refused, `tooManyStreams`). `streamer` nil: make it. `canvas`: the
    /// streamer shows the target's canvas, not the target (an output's region or one layer, B96), whatever its shape.
    private func choose(_ key: Key, jpeg: Bool, in all: [Key: PreviewStreamer]) -> (streamer: PreviewStreamer?, jpeg: Bool, fallback: Bool, canvas: Bool)? {
        let own = key == Key(target: "canvas", width: PreviewSize.defaultClass) ? canvas : all[key]
        let room = own != nil || 1 + all.count < PreviewSize.maxStreamers  // the canvas streamer counted
        if !jpeg {
            // the canvas streamer is always counted: its own viewers are never on a fallback; in show mode a new encoder
            // only for a viewer with no encoding stream of its target or its canvas to share
            let free = room && encoderCount(all) < PreviewSize.maxEncoders && !(capped && sharable(key, in: all))
            if own === canvas || own.map(Self.encodes) == true || free { return (own, false, false, false) }
            if let near = nearest(key, encoding: true, in: all) { return (near.streamer, false, true, near.canvas) }
        }
        // ponytail: a JPEG viewer on another size stays there when a streamer is released; H.264 ones move (`rebalance`)
        if room { return (own, true, !jpeg, false) }
        return nearest(key, encoding: false, in: all).map { ($0.streamer, true, !jpeg, $0.canvas) }
    }

    /// The streamer nearest in size to `key` of its target, else of its canvas, only one that encodes when `encoding`;
    /// `canvas`: it is the canvas's.
    private func nearest(_ key: Key, encoding: Bool, in all: [Key: PreviewStreamer]) -> (streamer: PreviewStreamer, canvas: Bool)? {
        for target in [key.target, canvasTarget(of: key.target)] {
            var sizes = [Int: PreviewStreamer]()
            for (k, s) in all where k.target == target && (!encoding || Self.encodes(s)) { sizes[k.width] = s }
            if target == "canvas" { sizes[PreviewSize.defaultClass] = canvas }
            if let nearest = PreviewSize.nearest(key.width, in: sizes.keys), let streamer = sizes[nearest] { return (streamer, target != key.target) }
        }
        return nil
    }

    /// The canvas target `target` shows: itself for a canvas, else `canvasOf`'s ("canvas" for canvas 1).
    private func canvasTarget(of target: String) -> String {
        if target.hasPrefix("canvas") { return target }
        let id = canvasOf?(target) ?? 1
        return id == 1 ? "canvas" : "canvas:\(id)"
    }

    /// `nearest` has an encoding stream for `key`: one of its target or of its canvas (canvas 1's own streamer too).
    private func sharable(_ key: Key, in all: [Key: PreviewStreamer]) -> Bool {
        let group = canvasTarget(of: key.target)
        if group == "canvas", Self.encodes(canvas) { return true }
        return all.contains { k, streamer in (k.target == key.target || k.target == group) && Self.encodes(streamer) }
    }

    /// Show mode on (B42): one H.264 encoder per canvas, the rest of their viewers on the fallback `choose` would give
    /// them at the limit, each told in its new stream's `stream` description (B96), and listed in `fallbacks` so that
    /// leaving show mode gives them their own again (`rebalance`). Each canvas keeps one encoding stream: its own
    /// stream (canvas 1: also its always-counted streamer) when one encodes, which every viewer of the canvas can share,
    /// else one of its outputs or layers; of those the one with the most H.264 viewers, on a tie the largest. A viewer
    /// with no encoding stream of its target or its canvas to go to keeps its encoder: never JPEG on an H.264 stream
    /// (the browser drops those frames, B86), never black. ponytail: one encoder per canvas is not a number DESIGN §14
    /// gives; the owner may change it.
    public func capEncoders(_ on: Bool) {
        let waiting = streamers.withLock { all -> Bool in
            capped = on
            guard on else { return !fallbacks.isEmpty }
            var encoding = all.filter { Self.encodes($0.value) }.map { (key: $0.key, streamer: $0.value) }
            if Self.encodes(canvas) { encoding.append((Key(target: "canvas", width: PreviewSize.defaultClass), canvas)) }
            // the target last, so equal ranks fall the same way every run
            func rank(_ e: (key: Key, streamer: PreviewStreamer)) -> (Int, Int, Int, String) {
                (e.key.target == canvasTarget(of: e.key.target) ? 1 : 0, e.streamer.subscriberList.count { !$0.jpeg }, e.key.width, e.key.target)
            }
            var kept: [String: (key: Key, streamer: PreviewStreamer)] = [:]
            for e in encoding {
                let group = canvasTarget(of: e.key.target)
                if let k = kept[group], rank(k) >= rank(e) { continue }
                kept[group] = e
            }
            for (key, streamer) in encoding {
                guard let to = kept[canvasTarget(of: key.target)], to.streamer !== streamer else { continue }
                for sub in streamer.subscriberList where !sub.jpeg {
                    // the viewer's own (target, size): its key, or the one it waits for when already on a fallback
                    let index = fallbacks.firstIndex { $0.subscriber.connection === sub.connection && $0.subscriber.stream == sub.stream }
                    let own = index.map { fallbacks[$0].key } ?? key
                    guard to.key.target == own.target || to.key.target == canvasTarget(of: own.target) else { continue }
                    streamer.remove(connection: sub.connection, stream: sub.stream)
                    var moved = sub
                    moved.fallback = to.key.target != own.target
                    to.streamer.subscribe(moved)
                    if index == nil { fallbacks.append((sub, own)) }
                }
            }
            release(&all)
            return false
        }
        if waiting { schedule { [weak self] in self?.rebalance() } }
    }

    /// Streamers with an H.264 subscriber, each with its VideoToolbox session (B66), and the canvas one, always counted.
    private func encoderCount(_ all: [Key: PreviewStreamer]) -> Int { 1 + all.values.count { Self.encodes($0) } }
    private static func encodes(_ streamer: PreviewStreamer) -> Bool { streamer.subscriberList.contains { !$0.jpeg } }

    /// Publishes `fresh` as `key`'s streamer when its target still has the shape it was made for; nil otherwise.
    private func install(_ fresh: PreviewStreamer?, as key: Key, in all: inout [Key: PreviewStreamer]) -> PreviewStreamer? {
        // `shape` takes only the engine's own locks, never ours
        guard let fresh, let shape = shape(key.target) else { return nil }
        let size = PreviewSize.size(class: key.width, shape: shape)
        guard size.width == fresh.width, size.height == fresh.height else { return nil }
        all[key] = fresh
        publishActive(all)
        return fresh
    }

    /// An encoder was released (B70): subscribers on a fallback get their own (target, size) while the limit allows,
    /// oldest first. Its streamer is made outside the lock, like `attach`'s; they leave the fallback in the same step
    /// and get the new `stream` description with its first frame, a key frame (as after a rebuild). Off the caller's
    /// thread: `create` can read the project. `orphans` (B88) lost their fallback stream in a rebuild and are on no
    /// streamer: they take their own stream or another fallback; one that `choose` refuses to JPEG is told its target is
    /// gone, as before B88 (the browser drops JPEG frames on a stream that was H.264, B86).
    /// Oldest first holds at the move (B253): under the lock, a viewer does not move while an older one in `fallbacks`
    /// could, since room can appear in the middle of a walk (a release, another walk, this walk's own `release`). The walk
    /// repeats after a move or such a wait, so the older one gets that room; an older one whose streamer could not be made
    /// in this rebalance (its target went, or does not configure) holds no one back. A later pass places no orphans.
    private func rebalance(placing orphans: [PreviewStreamer.Subscriber] = []) {
        var orphans = orphans
        var stuck: [PreviewStreamer.Subscriber] = []
        // ponytail: 16 passes at most; a pass repeats only after a move, or a wait that takes a release in the middle of
        // the pass before, so a viewer left waiting past them gets the next release's rebalance
        for _ in 0..<16 {
            guard walk(placing: orphans, stuck: &stuck) else { return }
            orphans = []
        }
        let waiting = streamers.withLock { _ in fallbacks.count }
        logger.warning("preview rebalance stopped after 16 passes; viewers stay on a fallback until the next release", metadata: ["waiting": "\(waiting)"])
    }

    /// One pass over the viewers waiting now; true when it moved one or held one back for an older one.
    private func walk(placing orphans: [PreviewStreamer.Subscriber], stuck: inout [PreviewStreamer.Subscriber]) -> Bool {
        func same(_ a: PreviewStreamer.Subscriber, _ b: PreviewStreamer.Subscriber) -> Bool { a.connection === b.connection && a.stream == b.stream }
        var again = false
        for wanted in streamers.withLock({ _ in fallbacks }) {
            let sub = wanted.subscriber
            let orphan = orphans.contains { $0.connection === sub.connection && $0.stream == sub.stream }
            for attempt in 0..<(orphan ? 2 : 1) {
                // nil: nothing to share at the streamer limit (B301), as refused to JPEG
                let first = streamers.withLock { choose(wanted.key, jpeg: false, in: $0) }
                guard orphan || first?.fallback == false else { break }
                let fresh = first.map { $0.streamer == nil && !$0.jpeg } == true ? try? create(wanted.key) : nil
                let retry: Bool = streamers.withLock { all in
                    guard let index = fallbacks.firstIndex(where: { $0.subscriber.connection === sub.connection && $0.subscriber.stream == sub.stream }) else { return false }
                    let choice = choose(wanted.key, jpeg: false, in: all)
                    // the limit was reached again: tried again after the next release
                    guard orphan || choice?.fallback == false else { return false }
                    // an orphan is on no streamer and is never held back; anyone else waits for an older viewer with room
                    let older = fallbacks[..<index].contains { o in !stuck.contains { same($0, o.subscriber) } && choose(o.key, jpeg: false, in: all)?.fallback == false }
                    if !orphan, older {
                        again = true
                        return false
                    }
                    if let choice, !choice.jpeg, let streamer = choice.streamer ?? install(fresh, as: wanted.key, in: &all) {
                        if !choice.fallback { fallbacks.remove(at: index) }
                        canvas.remove(connection: sub.connection, stream: sub.stream)
                        for other in all.values { other.remove(connection: sub.connection, stream: sub.stream) }
                        var moved = sub
                        moved.fallback = choice.canvas  // told in the new streamer's `stream` description (B96)
                        streamer.subscribe(moved)
                        release(&all)  // the streamer it left may go: the room that frees is for the next pass
                        again = true
                        return false
                    }
                    // a fallback viewer whose target went or changed shape meanwhile waits for the next release. An
                    // orphan whose streamer was not installed (its target changed shape, or a concurrent release changed
                    // the choice) tries once more while its target exists; ponytail: a second race ends that preview
                    guard orphan else {
                        stuck.append(sub)
                        return false
                    }
                    if choice?.jpeg == false, attempt == 0, shape(wanted.key.target) != nil { return true }
                    fallbacks.remove(at: index)
                    if choice == nil {
                        // B301: its target exists, but no streamer is left to show it or its canvas
                        let text = "at most \(PreviewSize.maxStreamers) preview streams, none of them of \(wanted.key.target) or its canvas"
                        _ = sub.connection.send(text: #"{"t":"error","code":"tooManyStreams","message":"\#(text)","id":\#(sub.stream)}"#, droppable: false)
                    } else {
                        Self.tellGone(sub, target: wanted.key.target)
                    }
                    return false
                }
                if !retry { break }
            }
            stepped?(sub)
        }
        return again
    }

    /// Tells a viewer its preview target is gone, instead of leaving it on a frozen picture.
    private static func tellGone(_ s: PreviewStreamer.Subscriber, target: String) {
        _ = s.connection.send(text: #"{"t":"error","code":"badTarget","message":"preview target \#(target) no longer exists","id":\#(s.stream)}"#, droppable: false)
    }

    /// Drops `stream` of `connection`, or every stream of it when `stream` is nil (the connection closed).
    public func remove(connection: StateServer.Connection, stream: UInt32? = nil) {
        let freed = streamers.withLock { all in
            let (before, count) = (encoderCount(all), all.count)
            canvas.remove(connection: connection, stream: stream)
            thumbnails?.remove(connection: connection, stream: stream)
            for streamer in all.values { streamer.remove(connection: connection, stream: stream) }
            fallbacks.removeAll { $0.subscriber.connection === connection && (stream == nil || $0.subscriber.stream == stream) }
            release(&all)
            // a released JPEG streamer frees room under `maxStreamers` (B301), an encoder under `maxEncoders`
            return (encoderCount(all) < before || all.count < count) && !fallbacks.isEmpty
        }
        if freed { schedule { [weak self] in self?.rebalance() } }
    }

    /// The canvas changed size or rate (B31), or a target its shape: every streamer is made again (new size, new frame
    /// interval) and its subscribers move over; they get a new `stream` description with the first frame. Output
    /// streamers are configured outside the lock (that reads the project); one that no longer configures keeps its old
    /// streamer. A viewer on a removed canvas's stream as a fallback is chosen again for its own target (B88); then
    /// `rebalance` gives the encoders the rebuild freed to waiting viewers.
    public func rebuild() throws {
        let fresh = try Self.canvasStreamer(make, shape)
        var remade: [Key: PreviewStreamer] = [:]
        let keys = Set(streamers.withLock { $0.keys })
        for key in keys {
            if let streamer = try create(key) { remade[key] = streamer }
        }
        var orphans: [PreviewStreamer.Subscriber] = []
        var retired: [PreviewStreamer] = []
        streamers.withLock { all in
            let old = canvas
            retired.append(old)
            fresh.externalJPEGWanted = old.externalJPEGWanted
            for subscriber in old.subscriberList { fresh.subscribe(subscriber) }
            canvasBox.withLock { $0 = fresh }
            for (key, previous) in all {
                guard let replacement = remade[key] else {
                    // a removed canvas: its viewers are told instead of left on a frozen picture. A key subscribed
                    // while we built (not in `keys`) was made after the switch began and stays (B62); in the rare
                    // case it was made just before the switch for a canvas that went, its viewer drops it when
                    // `live.canvas` no longer lists that canvas
                    if key.target.hasPrefix("canvas:"), keys.contains(key) {
                        all.removeValue(forKey: key)
                        retired.append(previous)
                        for s in previous.subscriberList {
                            let index = fallbacks.firstIndex { $0.subscriber.connection === s.connection && $0.subscriber.stream == s.stream }
                            // another target's viewer on this canvas as a fallback, its own target still there (B88)
                            if let index, fallbacks[index].key.target != key.target, shape(fallbacks[index].key.target) != nil {
                                orphans.append(s)
                                continue
                            }
                            let own = index.map { fallbacks.remove(at: $0).key.target }
                            Self.tellGone(s, target: own ?? key.target)
                        }
                    }
                    continue
                }
                for subscriber in previous.subscriberList { replacement.subscribe(subscriber) }
                all[key] = replacement
                retired.append(previous)
            }
            publishActive(all)
        }
        // B309 review: the compositor's list may hold a replaced streamer until its next free try; retired, its encoder
        // goes on its own queue, so its release on the compositor thread tears down no VideoToolbox session
        for streamer in retired { streamer.retire() }
        rebalance(placing: orphans)
    }

    /// True when a streamer's target changed shape (an output's region, a layer's canvas): `rebuild` makes it again.
    /// The canvas streamers follow the canvas switch, which rebuilds anyway.
    public var shapeChanged: Bool {
        streamers.withLock { $0 }.contains { key, streamer in
            guard !key.target.hasPrefix("canvas"), let shape = shape(key.target) else { return false }
            let size = PreviewSize.size(class: key.width, shape: shape)
            return size.width != streamer.width || size.height != streamer.height
        }
    }

    /// A streamer other than the canvas one, at its class in its target's shape; "canvas:<id>" taps that canvas, an
    /// output or layer goes through `configure`.
    private func create(_ key: Key) throws -> PreviewStreamer? {
        guard let shape = shape(key.target) else { return nil }
        let size = PreviewSize.size(class: key.width, shape: shape)
        let streamer = try make(size.width, size.height)
        if key.target == "canvas" { return streamer }
        if key.target.hasPrefix("canvas:") {
            guard let id = Int(key.target.dropFirst(7)) else { return nil }
            streamer.canvasID = id
            return streamer
        }
        return configure?(key.target, streamer) == true ? streamer : nil
    }

    /// Output streamers without subscribers go; the canvas one stays.
    private func release(_ all: inout [Key: PreviewStreamer]) {
        let before = all.count
        for streamer in all.values where !streamer.hasSubscribers { streamer.retire() }
        all = all.filter { $0.value.hasSubscribers }
        if all.count != before { publishActive(all) }
    }

    private func publishActive(_ all: [Key: PreviewStreamer]) {
        let list = [canvas] + all.values
        active.withLock { $0 = list }
    }

    /// "layer:<n>" with 1 ≤ n ≤ `layerCount` → the 0-based layer index; anything else nil.
    public static func layerIndex(of target: String, layerCount: Int) -> Int? {
        guard target.hasPrefix("layer:"), let n = Int(target.dropFirst(6)), n >= 1, n <= layerCount else { return nil }
        return n - 1
    }

    /// Targets with a streamer right now, each once (tests, diagnostics).
    public var targets: [String] { Array(streamers.withLock { Set($0.keys.map(\.target)) }.subtracting(["canvas"])) + ["canvas"] }
    /// H.264 encoders right now, the canvas one always counted; at most `PreviewSize.maxEncoders` (tests, `/metrics`).
    public var encoders: Int { streamers.withLock { encoderCount($0) } }
    /// Subscribers on a fallback or refused to JPEG (tests).
    var fallbackCount: Int { streamers.withLock { _ in fallbacks.count } }
    /// Streamers right now by target and size class (tests).
    var keys: Set<Key> { streamers.withLock { Set($0.keys) } }

    /// Points every output streamer at its (possibly changed) output again; `reconfigure` returns false to keep the old one.
    public func refreshOutputs(_ reconfigure: (String, PreviewStreamer) -> Bool) {
        let current = streamers.withLock { $0 }
        for (key, streamer) in current { _ = reconfigure(key.target, streamer) }
    }

    // MARK: Compositor thread

    /// Anyone who needs canvas frames this tick: a subscriber of any target or a CITP console, or thumbnails on their
    /// pass ticks (4 a second).
    public var wantsFrames: Bool { activeThisTick().contains { $0.wantsFrames } || thumbnails?.wantsPass == true }

    private func activeThisTick() -> [PreviewStreamer] {
        if let taken = active.withLockIfAvailable({ $0 }) { tickActive = taken }  // the replaced list is released after the unlock
        return tickActive
    }

    /// `Compositor.previewTap`; `live` is the output set the tick draws, as it read it (B107, B110).
    public func tap(canvas texture: MTLTexture, commandBuffer: MTLCommandBuffer, target: Double, live: OutputSet? = nil) {
        for streamer in activeThisTick() {
            guard let canvas = streamer.canvasID == 1 ? texture : canvasTexture?(streamer.canvasID) else { continue }
            streamer.tap(canvas: canvas, commandBuffer: commandBuffer, target: target, canvases: canvasTexture, live: live)
        }
        thumbnails?.tap(commandBuffer: commandBuffer)
    }

    // MARK: Counters

    public var framesIn: Int { active.withLock { $0 }.reduce(0) { $0 + $1.framesIn.load(ordering: .relaxed) } }
    public var framesOut: Int { active.withLock { $0 }.reduce(0) { $0 + $1.framesOut.load(ordering: .relaxed) } }
    public var skipped: Int { active.withLock { $0 }.reduce(0) { $0 + $1.skipped.load(ordering: .relaxed) } }
    /// Tests: the streamers' frames not yet encoded (B302).
    var framesInFlight: Int { active.withLock { $0 }.reduce(0) { $0 + $1.framesInFlight } }
    public var jpegOut: Int { active.withLock { $0 }.reduce(0) { $0 + $1.jpegOut.load(ordering: .relaxed) } }
    public var jpegFailed: Int { active.withLock { $0 }.reduce(0) { $0 + $1.jpegFailed.load(ordering: .relaxed) } }
    public var jpegDropped: Int { active.withLock { $0 }.reduce(0) { $0 + $1.jpegDropped.load(ordering: .relaxed) } }
}
