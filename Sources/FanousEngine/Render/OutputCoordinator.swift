// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import Foundation
import FanousCore
import Logging
import Metal
import QuartzCore
import Synchronization

/// Where an output stands right now, for `live.outputs`.
public struct OutputStatus: Sendable, Equatable {
    public enum State: String, Sendable { case unassigned, bound, lost }
    public var id: Int
    public var state: State
    public var display: String?
    public var width: Int
    public var height: Int
    public var hz: Double
    public var isMaster: Bool
}

/// Pure part of the binding: which outputs land on which connected display (by identity).
public enum OutputBinding {
    public struct Result: Sendable, Equatable {
        public var byDisplay: [CGDirectDisplayID: [Int]]  // output ids per display, in project order
        public var lost: [Int]  // outputs whose display is not connected
        public var unassigned: [Int]
    }

    public static func resolve(outputs: [OutputConfig], displays: [DisplayInfo]) -> Result {
        var byDisplay: [CGDirectDisplayID: [Int]] = [:]
        var lost: [Int] = [], unassigned: [Int] = []
        for output in outputs {
            guard let identity = output.display else {
                unassigned.append(output.id)
                continue
            }
            if let display = displays.first(where: { $0.uuid == identity.uuid }) {
                byDisplay[display.id, default: []].append(output.id)
            } else {
                lost.append(output.id)
            }
        }
        return Result(byDisplay: byDisplay, lost: lost, unassigned: unassigned)
    }

    /// The display that drives the compositor: the clock-master output's, else the first bound one in project order.
    public static func master(outputs: [OutputConfig], binding: Result, clockMaster: Int?) -> CGDirectDisplayID? {
        if let clockMaster, let entry = binding.byDisplay.first(where: { $0.value.contains(clockMaster) }) { return entry.key }
        for output in outputs {
            if let entry = binding.byDisplay.first(where: { $0.value.contains(output.id) }) { return entry.key }
        }
        return nil
    }
}

/// Presents another display from the latest completed canvas (DESIGN.md §4.5), paced like the drawable loop.
final class SecondaryDriver: @unchecked Sendable {
    private var thread: PacedThread?
    /// Swapped on the main actor at every mapping edit while the thread presents (B273): the writer locks, the thread
    /// only tries and on a busy lock presents the set it took last, so it never waits and holds its own reference.
    var set: OutputSet {
        get { setBox.withLock { $0 } }
        set { _ = setBox.withLock { old in defer { old = newValue }; return old } }  // the old set is freed after the unlock, not under it
    }
    private let setBox: Mutex<OutputSet>

    /// `uniforms`: one per frame in flight, which the layer's three drawables bound; each frame takes the next, as a
    /// preset morph changes them every frame while the previous frame may still read its own.
    init(layer: CAMetalLayer, hz: Double, compositor: Compositor, set: OutputSet, uniforms: [MTLBuffer]) {
        setBox = Mutex(set)
        layer.maximumDrawableCount = 3  // see DrawableLoopDriver: two drawables block periodically against the display's clock
        layer.displaySyncEnabled = true
        let scratch = PresentParameters()  // this thread's only
        var next = 0  // this thread's only
        var current = set  // this thread's only: the set it presents, taken from `setBox` when the lock is free
        thread = PacedThread(name: "org.fanous.output.secondary", hz: max(1, hz)) { [self] target in
            guard let drawable = layer.nextDrawable() else { return }
            if let taken = self.setBox.withLockIfAvailable({ $0 }) { current = taken }  // the replaced set is released after the unlock
            compositor.present(current, to: drawable, uniforms: uniforms[next], scratch: scratch, at: target)
            next = (next + 1) % uniforms.count
        }
    }

    /// False when the thread did not finish within the join timeout.
    @discardableResult func stop() -> Bool { thread?.stop() ?? true }
}

/// The test patterns of `output.pattern` (B102), by output id: a lease like the edit overlay's, for the projector-wall
/// wizard and seam check, never saved or undone. One per output and the latest call wins, so of two clients on the same
/// outputs the one that ends clears it until the other's next renewal. Written on Control; the render threads and
/// `live.outputs` read it.
public final class PatternLeases: Sendable {
    /// A lease runs this long after its last renewal (the UI renews every 2 s); the render threads stop drawing it then.
    static let lease: Double = 5
    let entries = Mutex<[Int: (pattern: TestPattern, until: Double)]>([:])  // internal: a test holds it (B309)

    /// `output.pattern`: each output's lease starts or renews until `now` + 5 s with its pattern; off ends it.
    func lease(_ patterns: [(id: Int, pattern: TestPattern)], at now: Double) {
        entries.withLock { e in
            for p in patterns { e[p.id] = p.pattern == .off ? nil : (p.pattern, now + Self.lease) }
        }
    }

    /// Show mode and show lock end every lease at once.
    func endAll() { entries.withLock { $0.removeAll() } }

    /// Output `id`'s pattern at `now` (host time) while its lease runs, else off (`live.outputs`).
    func pattern(_ id: Int, at now: Double) -> TestPattern {
        entries.withLock { $0[id].flatMap { now < $0.until ? $0.pattern : nil } ?? .off }
    }

    /// `pattern` for the render threads, which never wait (B309): nil while Control holds the lock. Allocates nothing.
    func patternIfAvailable(_ id: Int, at now: Double) -> TestPattern? {
        entries.withLockIfAvailable { $0[id].flatMap { now < $0.until ? $0.pattern : nil } ?? .off }
    }
}

/// Binds project outputs to displays, owns their windows and drivers, elects the clock master and survives
/// hot-plug (DESIGN.md §9.6). Everything on the main actor; the compositor only ever sees swapped `OutputSet`s.
@MainActor
public final class OutputCoordinator {
    private struct Bound {
        var window: OutputWindow
        var display: DisplayInfo
        var set: OutputSet
        var secondary: SecondaryDriver?
    }

    private let compositor: Compositor
    private let context: MetalContext
    private let compiler: OutputCompiler
    private var fps: Double
    private let logger: Logger
    public private(set) var outputs: [OutputConfig] = []
    private var clockMaster: Int?
    private var displays: [DisplayInfo]
    private var bound: [CGDirectDisplayID: Bound] = [:]
    private var cursorHidden = false
    private var masterDriver: DrawableLoopDriver?
    /// A master display has paced the compositor since start: going headless after that is an event (B42).
    private var hadMaster = false
    /// Displays whose "display has no screen" has no "output window" after it yet (by UUID).
    private var noScreen = Set<String>()
    private var headless: HeadlessDriver?
    private var masterDisplay: CGDirectDisplayID?
    private var lastOrphans: [String] = []
    /// Called after every rebind with the new statuses (feeds `live.outputs`).
    public var onStatus: (@MainActor ([OutputStatus]) -> Void)?
    /// The edit overlay of every output (DESIGN.md §9.10 item 4), handed to every plan compiled here; `live.outputs` reads it.
    public nonisolated let editOverlay: EditOverlay
    /// The test pattern leases of `output.pattern` (B102), handed to every plan compiled here and to the output preview's.
    public nonisolated let patterns = PatternLeases()
    /// A window device that is never shown (B124). ScreenCaptureKit lists only the processes that own a window-server
    /// window, so a display capture started before the first output was bound found nothing to exclude (`excludedApps=0`)
    /// and an output window opened later on that display was not excluded from its picture. Measured: a `defer: false` window that
    /// is never ordered in is in `CGWindowListCopyWindowInfo(.optionAll)` for its process (a `defer: true` one is not).
    private let presence: NSWindow

    /// `media`: an image mask's file in the library, `read` its decode (`OutputCompiler`).
    public init(
        compositor: Compositor, context: MetalContext, fps: Double, displays: [DisplayInfo], logger: Logger, media: @escaping @Sendable (MaskImage) -> URL? = { _ in nil },
        read: (@Sendable (URL) -> CGImage?)? = nil
    ) {
        self.compositor = compositor
        self.context = context
        self.compiler = OutputCompiler(device: context.device, logger: logger, media: media, read: read)
        self.editOverlay = EditOverlay(device: context.device)
        self.fps = fps
        self.displays = displays
        self.logger = logger
        presence = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
    }

    public var connectedDisplays: [DisplayInfo] { displays }

    /// New project outputs (any edit): recompiles what changed, re-elects the master when needed.
    public func apply(outputs: [OutputConfig], clockMaster: Int?) {
        self.outputs = outputs
        self.clockMaster = clockMaster
        rebind()
    }

    /// `output.overlay` (DESIGN.md §9.10 item 4): starts, renews or ends output `id`'s overlay lease at `now` (host time),
    /// with this call's selection; its lines come from the mapping as last applied.
    public func overlay(_ id: Int, on: Bool, selected: OverlaySelection?, at now: Double) {
        editOverlay.lease(id, on: on, selected: selected, config: outputs.first { $0.id == id }, at: now)
    }

    /// Hot-plug or mode change.
    /// Show mode (DESIGN.md §14): no cursor over any bound output; shown again on leaving.
    public func setCursorHidden(_ hidden: Bool) {
        cursorHidden = hidden
        for displayID in bound.keys {
            if hidden { CGDisplayHideCursor(displayID) } else { CGDisplayShowCursor(displayID) }
        }
    }

    /// Canvases added, removed or resized, or a new rate (B31): every driver stops (outputs hold their last frame), the
    /// compositor makes new canvas textures, then the drivers start again at the new rate. Windows and bindings stay;
    /// slices are stored as fractions of the canvas, so mappings stay valid. On failure the old canvases run on and the
    /// error is thrown. A driver that does not stop within its join timeout aborts the change: the textures are not
    /// swapped under a tick.
    public func setCanvases(_ layout: ProjectDocument.CanvasLayout) throws {
        try reconfigure { try compositor.reconfigure(layout) }
        self.fps = layout.fps
    }

    private func reconfigure(_ change: () throws -> Void) throws {
        compositor.driversChanging.wrappingAdd(1, ordering: .relaxed)
        defer { compositor.driversChanging.wrappingSubtract(1, ordering: .relaxed) }  // after the deferred rebind below
        var stale: Set<CGDirectDisplayID> = []  // displays whose driver did not stop (B118)
        let master = masterDisplay
        if !stopMaster(), let master { stale.insert(master) }
        var stopped = stopTicking(headless?.stop(timeout:)) && stale.isEmpty
        headless = nil
        for id in bound.keys {
            if bound[id]?.secondary?.stop() == false { stale.insert(id); stopped = false }
            bound[id]?.secondary = nil
        }
        defer { rebind(stale: stale) }
        // a driver left from an earlier failed join may still tick: the canvas textures are not replaced under it
        guard stopped, forgetDrawnSet() else { throw RenderError.pipeline("a render thread did not stop within 1 s; canvas unchanged") }
        try change()
    }

    public func displaysChanged(_ displays: [DisplayInfo]) {
        self.displays = displays
        rebind()
    }

    /// Joins every driver it owns (≤ 1 s each), so nothing ticks the compositor after this returns unless it logs (B113).
    public func stop() {
        var joined = stopTicking(masterDriver?.stop(timeout:))
        masterDriver = nil
        joined = stopTicking(headless?.stop(timeout:)) && joined
        headless = nil
        for (_, b) in bound {
            joined = (b.secondary?.stop() ?? true) && joined
            b.window.close()
        }
        bound.removeAll()
        compositor.secondaryOutputs.store(false, ordering: .relaxed)
        compositor.outputSet = nil
        if !(joined && forgetDrawnSet()) { logger.warning("a render thread did not stop within 1 s; a tick may still be in flight") }
    }

    /// `stale`: displays whose driver did not stop (B118), on top of those found here.
    private func rebind(stale: Set<CGDirectDisplayID> = []) {
        compositor.driversChanging.wrappingAdd(1, ordering: .relaxed)
        defer { compositor.driversChanging.wrappingSubtract(1, ordering: .relaxed) }
        var stale = stale
        // a slice on a canvas that does not render draws black (OutputPass); said once per change
        let canvasIDs = Set(compositor.canvasIDs)
        let orphans = outputs.flatMap { o in o.slices.filter { !canvasIDs.contains($0.canvas) }.map { "output \(o.id) slice \($0.id) → canvas \($0.canvas)" } }
        if orphans != lastOrphans {
            lastOrphans = orphans
            if !orphans.isEmpty { logger.warning("slices on a canvas that does not render stay black", metadata: ["slices": "\(orphans.joined(separator: ", "))"]) }
        }
        let binding = OutputBinding.resolve(outputs: outputs, displays: displays)
        let newMaster = OutputBinding.master(outputs: outputs, binding: binding, clockMaster: clockMaster)
        // B118: a display whose driver did not stop within 1 s (a tick still in flight may write the old set's holds)

        // tear down displays that lost every output or went away
        for (id, b) in bound where binding.byDisplay[id] == nil || !displays.contains(where: { $0.id == id }) {
            logger.info("output display released", metadata: ["display": "\(b.display.name)"])
            if id == masterDisplay, !stopMaster() { stale.insert(id) }
            b.secondary?.stop()
            b.window.close()
            bound.removeValue(forKey: id)
        }
        // the master changes: stop its driver before another display's driver may take the compositor
        if masterDisplay != newMaster {
            let old = masterDisplay
            if !stopMaster(), let old { stale.insert(old) }
        }

        var statuses: [OutputStatus] = []
        var started = false  // a driver that ticks the compositor starts in this rebind
        for (displayID, ids) in binding.byDisplay {
            guard let display = displays.first(where: { $0.id == displayID }) else { continue }
            let screen = NSScreen.screens.first(where: { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID })
            let kept = bound[displayID].map { Self.windowChange(old: $0.display, new: display, frame: $0.window.window.frame, screen: screen?.frame) }
            let window: OutputWindow
            if let existing = bound[displayID], let kept, kept != .reopen {
                window = existing.window
                if case .move(let frame) = kept {
                    // the main display went (lid closed, unplugged) and the global coordinates moved with it
                    window.window.setFrame(frame, display: false)
                    logger.info("output window moved", metadata: ["display": "\(display.name)", "frame": "\(frame)"])
                }
            } else {
                // The window is replaced: drop everything tied to the old one (secondary driver, and the
                // master driver, which renders to the old window's layer) so new ones are created below.
                if displayID == masterDisplay, !stopMaster() { stale.insert(displayID) }
                bound[displayID]?.secondary?.stop()
                bound[displayID]?.window.close()
                bound.removeValue(forKey: displayID)
                guard let screen else {
                    logger.warning("display has no screen", metadata: ["display": "\(display.name)"])
                    noScreen.insert(display.uuid)
                    // listed but not drawable yet (a hot-plug window): its outputs show as lost until a rebind finds the screen
                    for id in ids { statuses.append(OutputStatus(id: id, state: .lost, display: display.name, width: 0, height: 0, hz: 0, isMaster: false)) }
                    continue
                }
                window = OutputWindow(screen: screen, device: context.device)
                if cursorHidden { CGDisplayHideCursor(displayID) }
                // a warning when it ends "display has no screen" (B42)
                logger.log(level: noScreen.remove(display.uuid) != nil ? .warning : .info, "output window", metadata: ["display": "\(display.name)", "size": "\(window.metalLayer.drawableSize)"])
            }
            let size = window.metalLayer.drawableSize
            var plans: [OutputPlan] = []
            for id in ids {
                guard let config = outputs.first(where: { $0.id == id }) else { continue }
                do {
                    plans.append(try compiler.compile(config, index: id, drawable: (Int(size.width), Int(size.height)), overlay: editOverlay, patterns: patterns))
                    statuses.append(OutputStatus(id: id, state: .bound, display: display.name, width: Int(size.width), height: Int(size.height), hz: display.hz, isMaster: displayID == newMaster))
                } catch {
                    logger.error("output compile failed", metadata: ["output": "\(id)", "error": "\(error)"])
                }
            }
            if displayID == newMaster, bound[displayID]?.secondary?.stop() == false { stale.insert(displayID) }
            // a frozen output keeps its hold (B111), unless the thread that rendered the old set may still be writing it
            // (B118): the new thread would read `held` under that write, so the output holds afresh instead
            if stale.contains(displayID) { logger.warning("a render thread did not stop within 1 s while outputs were rebound: a frozen output on it holds afresh", metadata: ["display": "\(display.name)"]) }
            let set = OutputSet(plans: plans, previous: stale.contains(displayID) ? nil : bound[displayID]?.set.holdSource)
            if displayID == newMaster {
                // before the set is published: a headless tick hands `compositor.outputSet` to the preview tap. A failed join
                // (a tick over 1 s, B128) is logged and not acted on: it was not logged before, and no other join on this
                // hardware was ever seen to fail (5.5 days of fanousd.log); CI's e2e binds no display, so no master takes over there
                stopHeadless(display: display.name)
                compositor.outputSet = set
                if masterDriver == nil {
                    masterDriver = DrawableLoopDriver(layer: window.metalLayer, fps: fps, compositor: compositor)
                    hadMaster = true
                    masterDisplay = displayID
                    started = true
                    logger.info("clock master", metadata: ["display": "\(display.name)"])
                }
                bound[displayID] = Bound(window: window, display: display, set: set, secondary: nil)
            } else if let existing = bound[displayID], let secondary = existing.secondary {
                secondary.set = set
                bound[displayID] = Bound(window: window, display: display, set: set, secondary: secondary)
            } else {
                let uniforms = (0..<3).compactMap { _ in context.device.makeBuffer(length: Compositor.mappedUniformsLength, options: .storageModeShared) }
                guard uniforms.count == 3 else { continue }
                let secondary = SecondaryDriver(layer: window.metalLayer, hz: display.hz, compositor: compositor, set: set, uniforms: uniforms)
                bound[displayID] = Bound(window: window, display: display, set: set, secondary: secondary)
            }
        }
        compositor.secondaryOutputs.store(bound.values.contains { $0.secondary != nil }, ordering: .relaxed)
        // nothing ticks the compositor: no bound output, or a master display without a screen yet (a hot-plug window: it
        // gets no window and no driver until a later rebind finds its screen; that rebind's master takes over from here)
        if masterDriver == nil, headless == nil {
            compositor.outputSet = nil
            headless = HeadlessDriver(fps: fps, compositor: compositor)
            started = true
            // a warning when an output was lost or bound before, or a hot-plugged master has no screen yet: it is the story
            // behind "no drawable" and show mode logs warnings only (B42); info at a start without bound outputs
            let event = hadMaster || !binding.lost.isEmpty || newMaster != nil
            logger.log(level: event ? .warning : .info, newMaster == nil ? "no bound output: headless compositor" : "the master display has no screen yet: headless compositor")
        }
        // B276: the compositor lets one thread tick at a time, so the new driver's ticks are skipped while a stray is in one
        strays.removeAll { $0() }
        if started, !strays.isEmpty {
            logger.warning("a render thread that did not stop may still tick: the new one skips its ticks while it does", metadata: ["strays": "\(strays.count)"])
        }
        for id in binding.lost {
            let config = outputs.first { $0.id == id }
            statuses.append(OutputStatus(id: id, state: .lost, display: config?.display?.name, width: 0, height: 0, hz: 0, isMaster: false))
        }
        for id in binding.unassigned { statuses.append(OutputStatus(id: id, state: .unassigned, display: nil, width: 0, height: 0, hz: 0, isMaster: false)) }
        // a running edit overlay follows the edit (§9.10 item 4), after the plans it is drawn over are swapped in, so the
        // lines never lead the picture during a drag
        editOverlay.rebuild(outputs, at: CACurrentMediaTime())
        onStatus?(statuses.sorted { $0.id < $1.id })
    }

    /// B313: an output window is kept through a display change unless what it is sized and timed by changed: the id,
    /// the pixel size, the scale or the refresh rate. A new name, main or built-in flag or mode list does not reopen it.
    nonisolated static func keepsWindow(_ old: DisplayInfo, _ new: DisplayInfo) -> Bool {
        old.id == new.id && old.mode == new.mode && old.scale == new.scale
    }

    enum WindowChange: Equatable { case keep, move(CGRect), reopen }

    /// What a bound window at `frame` does at a rebind: kept as it is, kept and moved onto its screen's frame (global
    /// coordinates are based on the main display, so they move when it goes), or reopened: the display changed as
    /// `keepsWindow` sees it, or it has no screen (the rebuild path then reports its outputs lost).
    nonisolated static func windowChange(old: DisplayInfo, new: DisplayInfo, frame: CGRect, screen: CGRect?) -> WindowChange {
        guard keepsWindow(old, new), let screen else { return .reopen }
        return frame == screen ? .keep : .move(screen)
    }

    /// false = the master's thread did not stop within 1 s, so a tick may still be in flight (B118).
    @discardableResult private func stopMaster() -> Bool {
        let joined = stopTicking(masterDriver?.stop(timeout:))
        masterDriver = nil
        masterDisplay = nil
        compositor.outputSet = nil
        if joined, headless == nil { forgetDrawnSet() }  // a running headless driver still ticks: its stop forgets
        return joined
    }

    /// A master takes over from the headless driver, if one runs: it stops, and once it joined the compositor's last set
    /// goes with it. With no headless driver nothing is stopped or forgotten (the master's own driver may be ticking).
    func stopHeadless(display: String) {
        guard let driver = headless else { return }
        headless = nil
        if stopTicking(driver.stop(timeout:)) {
            forgetDrawnSet()
        } else {
            logger.warning("the headless render thread did not stop within 1 s while a master took over; its last tick may read the new set", metadata: ["display": "\(display)"])
        }
    }

    /// Calls of `forgetDrawnSet` that forgot (tests).
    private(set) var drawnSetForgets = 0
    /// Drivers that ticked the compositor and did not join within their stop's 1 s (B118): each entry asks, without
    /// waiting, whether its thread has exited. While any is still running, the compositor's last set is not forgotten.
    private var strays: [() -> Bool] = []

    /// Stops a driver that ticks the compositor (`stop(timeout:)`, ≤ 1 s); one that does not join is kept as a stray. True
    /// when it joined (or there was none).
    func stopTicking(_ stop: ((Double) -> Bool)?) -> Bool {
        guard let stop else { return true }
        if stop(1) { return true }
        strays.append { stop(0) }
        return false
    }

    /// The compositor forgets the set it drew last (B309), so the next driver's first tick cannot draw it on a busy lock.
    /// Only after every join succeeded: the forget writes what the tick reads without a lock. Otherwise it logs, leaves
    /// the set and returns false (a trap mid-show would be worse than the stale set it guards against). Asking the strays
    /// does not wait.
    @discardableResult private func forgetDrawnSet() -> Bool {
        strays.removeAll { $0() }
        guard masterDriver == nil, headless == nil, strays.isEmpty else {
            logger.error("the compositor's last output set is kept: a render thread may still tick", metadata: ["strays": "\(strays.count)"])
            return false
        }
        drawnSetForgets += 1
        compositor.forgetTickOutputSet()
        return true
    }
}
