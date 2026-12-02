// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import AVFoundation
import CoreAudio
import Foundation
import FanousCore
import Logging
import QuartzCore
import simd
import Synchronization

public struct EngineOptions: Sendable {
    public var port: UInt16
    public var webRoot: URL
    /// `--scene` (development, bench): its canvas, layer count, source policy and library win over the project's.
    public var scene: SceneConfig?
    /// false (`--no-network`): no Art-Net, sACN, OSC, CITP or Bonjour, HTTPS on 127.0.0.1 only and a canvas Syphon server
    /// left out of the Mac-wide directory, so a test engine runs next to a real one, the network cannot reach it (B47) and
    /// the real one gives its canvas no Syphon number (B340).
    public var network: Bool

    public init(port: UInt16 = 8443, webRoot: URL, scene: SceneConfig? = nil, network: Bool = true) {
        self.port = port
        self.webRoot = webRoot
        self.scene = scene
        self.network = network
    }
}

/// The engine: DMX and show-control inputs, the project and live state, the renderer, and the UI over HTTPS.
public final class Engine: @unchecked Sendable {
    private let options: EngineOptions
    private let logger: Logger
    private var server: HTTPSServer?
    private let startedAt = Date()
    private var dmx: DMXStore?
    private var artnet: ArtNetReceiver?
    private var sacn: SACNReceiver?
    private var osc: OSCReceiver?
    private var oscFeedback: OSCFeedbackServer?
    /// OSC feedback reads these instead of the project document (control queue) every 50 ms; set on project changes.
    private let oscProjectFacts = Mutex((showLock: false, timecodeEnabled: false))
    /// Frames and missed frames per second from the metric totals, sampled once a second (no percentile sort).
    private let oscFrameRate = Mutex((at: 0.0, frames: 0, missed: 0, fps: Float(0), missedLast: Int32(0)))
    /// Set once in `start`, read from the library's probe thread (`onChange`), HTTP and feed threads that run before
    /// it is set (B326: ThreadSanitizer reported the write against the library thread's read during start).
    private let renderBox = Mutex<RenderService?>(nil)
    private var render: RenderService? { renderBox.withLock { $0 } }
    /// The project's layer count, capped at `ParameterSnapshotSlot.maxLayers`: set at start and on every project change.
    private let projectLayerCount = Atomic<Int>(0)
    /// The render layers the project has (B121): the service holds `ParameterSnapshotSlot.maxLayers` whatever the count,
    /// so a layer added at runtime renders at once; status, CITP and readiness list only these.
    private var projectLayers: ArraySlice<RenderLayer> { render?.layers.prefix(projectLayerCount.load(ordering: .relaxed)) ?? [] }
    /// Multi-server sync (DESIGN.md §23); made with the render service.
    var syncReceiver: SyncReceiver?  // internal: a test sets it (B540)
    private var syncSender: SyncSender?
    /// Replaced when the library root changes (B51); read from the HTTP, CITP, loader and feed threads.
    private let libraryBox = Mutex<LibraryIndex?>(nil)
    private var library: LibraryIndex? { libraryBox.withLock { $0 } }
    private var ingest: IngestQueue?
    private var auth: RoleAuth?
    /// Internal: a test sets it so a show-mode entry decides on that store's queue, as after `start` (B200).
    var store: StateStore?
    private var coordinator: OutputCoordinator?
    private var displayManager: DisplayManager?
    private let displays = Mutex<[DisplayInfo]>([])
    private let outputStatus = Mutex<[OutputStatus]>([])
    /// Main actor only: desired display modes in show mode (DESIGN.md §9.6).
    private var modeSwitcher: DisplayModeSwitcher?
    private var lastModeConflicts: [Int: Int] = [:]
    private var unlockObservers: [NSObjectProtocol] = []
    /// Output id → what the status line and readiness say about its display mode; written on the main actor.
    private let modeChecks = Mutex<[Int: DisplayModeMatching.Check]>([:])
    /// Readiness `mirroring` (B42), set with `modeChecks`.
    private let mirroredOutputs = Mutex<[String]>([])
    /// What the project assigns to canvases, as last seen by Control; applied (main actor) against the canvases that
    /// actually render, so a switch deferred in show mode or a failed one never leaves layers or slices on nothing.
    private struct CanvasUse: Equatable, Sendable {
        var outputs: [OutputConfig] = []
        var clockMaster: Int?
        var layers: [Int] = []
        var canvases: Set<Int> = [1]
    }
    private let canvasUse = Mutex(CanvasUse())
    /// The files of the image masks in use as the last library change saw them (`imageMaskFilesChanged`).
    private let maskFiles = Mutex<[String]>([])
    /// B31: keeps the rendered canvas in step with the project's.
    private var canvasSwitch: CanvasSwitch?
    // Phase 7: show control
    let timecodeClock = TimecodeClock()  // internal for the B289 test
    /// Swapped by `applyTimecodeSettings` on Control while the feed queue reads them for `live.timecode` (B273).
    private var ltc: LTCInput? {
        get { timecodeInputs.withLock { $0.ltc } }
        set { timecodeInputs.withLock { $0.ltc = newValue } }
    }
    private(set) var mtc: MTCInput? {  // internal for the B289 test
        get { timecodeInputs.withLock { $0.mtc } }
        set { timecodeInputs.withLock { $0.mtc = newValue } }
    }
    /// `stopped`: set by `stop()` when it takes the inputs to stop them; no input is adopted after that (B360).
    private let timecodeInputs = Mutex<(ltc: LTCInput?, mtc: MTCInput?, stopped: Bool)>((nil, nil, false))
    private var lastTimecodeSettings = ShowCommands.TimecodeSettings()
    /// Timecode set to LTC (the switch aside), for readiness off the control queue (B137).
    private let ltcInUse = Atomic<Bool>(false)
    private var midi: MIDIInput?
    private var lastMIDISettings = MIDISettings()
    private var cues: CueRunner?
    private var lastCues = CueList()
    /// B284: the newest cue list state the feed queue has not written yet.
    private let unsavedCueState = Mutex<(current: Cue?, targets: [UUID: [CueValue]])?>(nil)
    /// Internal: a test reads and watches it (B200).
    let showMode: ShowModeController
    /// The last run's items, the acknowledgements (B163) and the run numbers (B187).
    let readiness = Mutex(ReadinessLedger())
    /// The readiness runs of the timer, `readiness.run` and the display syncs, one at a time (B187): a probe at its
    /// timeout holds neither the feed queue (live publish, DMX monitor, autosave, `showMode.touch()`) nor the control queue.
    private let readinessQueue = DispatchQueue(label: "org.fanous.readiness", qos: .utility)
    /// The context of the run waiting on `readinessQueue`, nil when none waits (B197).
    private let readinessWaiting = Mutex<ReadinessContext?>(nil)
    /// The checks; a test replaces them with a probe that hangs.
    var readinessCheck: @Sendable (ReadinessContext, Set<String>) -> [ReadinessItem] = Readiness.check
    /// Swapped by Control (show mode on or off) and by the stopping thread (B357).
    private let readinessTimer = Mutex<DispatchSourceTimer?>(nil)
    /// When show mode came back by itself at start (live `show.resumedAt`) and whether that was a kept-for-restart one
    /// rather than an unclean stop (live `show.resumedRestart`, B181); cleared when show mode is left.
    private let showResumed = Mutex<(at: Double, restart: Bool)?>(nil)
    /// The show lock as last written to disk: a change is saved at once, not with the 2 s autosave.
    private let savedShowLock = Mutex<Bool?>(nil)
    /// Main actor: after a resume, or a start that did not read `project.json` (B281), the first display sync runs
    /// readiness at once instead of after 30 s (or, outside show mode, at Run checks).
    private var readinessOnNextSync = false
    private var lastPolicy: SourcePolicy?
    private var lastUniverseSettings: [UniverseID: UniverseSettings] = [:]
    /// The fixtures that exist as the DMX store last got them (DESIGN.md §6.6).
    private var lastFixtures: Set<FixtureRef> = []
    private var lastUniverseIssues: [String] = []
    /// B281: why the project did not come from `project.json` at start (readiness item `project`); nil when it did.
    let projectProblem = Mutex<String?>(nil)
    /// B188: why the last project save failed; nil once one works (readiness item `home`).
    private let projectSaveFailure = Mutex<String?>(nil)
    /// B281: the problem the operator acknowledged as seen, for Take back.
    private let projectSeen = Mutex<String?>(nil)
    /// The project's library root as last seen by `projectChanged` (B51).
    private let libraryRootInProject = Mutex<String?>(nil)
    /// `/syphon`, `/capture` and `/screens` as the engine last applied them (B69, B73): a catalog is written back when it differs.
    private let liveInProject = Mutex<[LiveCatalog.Kind: JSONValue]>([:])
    /// The catalogs of folder 0's numbered live inputs (B61, B73), nil before the render service.
    private var liveCatalogs: [LiveCatalog] { render.map { [$0.syphonCatalog, $0.captureCatalog, $0.screensCatalog] } ?? [] }
    /// Root switches run here one at a time (scan, probe-thread join): never on the feed or control queue. Internal: a
    /// test syncs on it to wait for a switch's end (B258); no engine code outside this file uses it.
    let libraryQueue = DispatchQueue(label: "org.fanous.library.switch", qos: .utility)
    /// Root switches queued or running; show mode is refused meanwhile. Internal: a test reads it (B258).
    let librarySwitches = Atomic<Int>(0)
    /// Root switches started so far: a show-mode entry refuses one that started and ended during its checks (B200).
    private let librarySwitchesStarted = Atomic<Int>(0)
    /// Set by `stop()`: a queued switch does nothing.
    private let stopping = Atomic<Bool>(false)
    private var ingestAPI: IngestAPI?
    private var citp: CITPServer?
    /// Set once in `start`, read from the CITP and feed queues that run before it is set (B326), as `renderBox`.
    private let stateServerBox = Mutex<StateServer?>(nil)
    private var stateServer: StateServer? { stateServerBox.withLock { $0 } }
    private var liveTimer: DispatchSourceTimer?
    /// Feed queue: `publishLive` calls since the start, for the once-a-second sample and the resume wait (B334).
    private var liveTicks = 0
    private var dmxTimer: DispatchSourceTimer?
    private(set) var autosave: DispatchWorkItem?
    /// The file `start` loaded the project from; nil before, so an engine that never started (a test) writes no
    /// project file (B240). A test sets a temporary one. Also nil when an unreadable file could not be kept aside (B281):
    /// nothing may be written over it.
    var projectFile: URL?
    /// B281: the notice of an unreadable project at start, removed when readiness item `project` is acknowledged; nil
    /// before `start`.
    var projectNotice: URL?
    /// The shell's Engine › Restart Engine marker, which `stop` takes; nil before `start`, so a stop of an engine that
    /// never started (a test) removes no marker (B242).
    var restartPendingFile: URL?
    /// B243: the last project document no save has written yet, with its lock state and file. A save takes it out on the
    /// feed queue, so each document is written at most once and never after a newer one. `since`: the uptime of the
    /// first change it holds (B322).
    private let unsavedProject = Mutex<(document: JSONValue, showLock: Bool, file: URL, since: TimeInterval)?>(nil)
    /// B322: the longest a change waits for its save while changes keep coming (each one restarts the 2 s debounce), and
    /// the wait before a failed save is tried again. Shortened by a test only.
    var autosaveLimit: TimeInterval = 10
    /// B322: the uptime clock that limit reads; replaced by a test only.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// B322: a retry of a failed save is queued; feed queue only, so a disk that keeps failing has one retry at a time.
    private var saveRetryQueued = false
    /// B322: when "autosave failed" was last logged and the failed saves since (feed queue only): a disk that keeps
    /// failing logs once a minute, not at every retry.
    private var saveFailureLogged: (at: TimeInterval, since: Int)?
    /// B23: project versions; their file work (start, show mode, 10-minute timer, OSC load) runs on `versionsQueue`.
    var versions: ProjectVersions?
    private var versionTimer: DispatchSourceTimer?
    let versionsQueue = DispatchQueue(label: "org.fanous.versions", qos: .utility)
    /// Versions queue only: the last OSC project load, so a repeat of the same version within the window is ignored.
    private var lastOSCLoad: (id: String, at: TimeInterval)?
    static let oscLoadRepeatWindow: TimeInterval = 2
    /// B193: refused OSC/MIDI commands, throttled, and the last one for `live.osc.refused` (B210); a Mutex because
    /// `runCommand` and the live document read it from different queues. Taken on a refusal, on an accepted command
    /// (to end that command's refusal and throttle window) and once per live publish.
    private let refusals = Mutex(RefusalThrottle())
    let feedQueue = DispatchQueue(label: "org.fanous.feed", qos: .utility)
    /// B198: OSC (from the DMX queue) and MIDI (from the MIDI queue) commands run here one at a time, in the order they
    /// were handed over, so neither queue waits on the control queue or the readiness checks.
    private let commandQueue = DispatchQueue(label: "org.fanous.commands", qos: .userInitiated)
    /// Set first in `stop()`: a command still queued does nothing.
    private let commandsStopped = Atomic<Bool>(false)
    /// A `show.mode true` from OSC or MIDI is queued or running; a repeat meanwhile is dropped (B198).
    private let showEntryPending = Atomic<Bool>(false)
    /// B200: OSC and MIDI `show.mode` commands run here, in their arrival order, so an entry's checks do not hold the
    /// cue commands on `commandQueue`.
    private let showModeQueue = DispatchQueue(label: "org.fanous.commands.show", qos: .userInitiated)
    /// B200: show-mode entries run one at a time, whatever their source: one that waited finds show mode on and runs
    /// no checks (B163).
    private let showEntryQueue = DispatchQueue(label: "org.fanous.show.entry", qos: .userInitiated)
    /// B200: leaves so far; an entry that arrived before a leave does not enter after it.
    private let showLeaves = Atomic<Int>(0)
    public let metrics = MetricsRing()
    /// The watchdog's exit bound in seconds as `Double` bits, 0 = off (B283): set at start from settings.json and by
    /// `watchdog.set`; the watchdog reads it at every look and `live.watchdog` shows it.
    private let watchdogExitAfter = Atomic<UInt64>(0)
    private var watchdogExitSeconds: Double? {
        let bits = watchdogExitAfter.load(ordering: .relaxed)
        return bits == 0 ? nil : Double(bitPattern: bits)
    }

    /// The command registry as `fanousd protocol-dts` sees it: no engine needed.
    public static func commandSpecs() -> [CommandSpec] {
        let logger = Logger(label: "protocol")
        let store = StateStore(project: [:], logger: logger)
        ProjectDocument.registerCommands(on: store, auth: RoleAuth(settingsURL: nil, shellTokenURL: nil, logger: logger))
        ShowCommands.register(on: store, hooks: ShowCommands.Hooks(go: { true }, back: { true }, goto: { _ in true }, showMode: { _ in nil }, acknowledge: { _, _ in }, runReadiness: {}))
        ControlCommands.register(on: store, hooks: ControlCommands.Hooks(set: { _, _, _ in }, release: { _ in }, keep: { _ in }))
        MIDICommands.register(on: store, learn: { _, _ in })
        ProjectVersions(directory: AppPaths.versionsDirectory, logger: logger).registerCommands(on: store)
        return store.commandSpecs
    }

    /// Show mode is persisted, and the restart marker taken, only once `start` has run (B241, B242).
    public init(options: EngineOptions, logger: Logger) {
        self.options = options
        self.logger = logger
        showMode = ShowModeController(logger: logger, logFloor: .shared)
    }

    public func start() throws {
        try AppPaths.ensureDirectories()
        logger.info(
            "fanousd starting",
            metadata: [
                "version": "\(FanousVersion.string)", "chip": "\(SystemInfo.chipName)", "proResEngine": "\(SystemInfo.hasProResEngine)",
                "memoryGB": "\(SystemInfo.physicalMemoryBytes / 1_073_741_824)", "os": "\(SystemInfo.osVersion)",
                "webRoot": "\(options.webRoot.path)",
            ])
        // DESIGN.md §14: show mode left on by an unclean end or kept for Engine › Restart Engine resumes; decided
        // first so ingest never starts in a show.
        let resumeShow = ShowModeState.atStart(from: AppPaths.showStateFile, now: Date().timeIntervalSince1970, logger: logger)
        showMode.persist(to: AppPaths.showStateFile)
        restartPendingFile = AppPaths.restartPendingFile
        let host = SystemInfo.hostName
        var hostnames = ["localhost", host]
        if !host.hasSuffix(".local") { hostnames.append(host + ".local") }
        let identity = try TLSIdentity.loadOrCreate(
            directory: AppPaths.tls, hostnames: hostnames, ipAddresses: ["127.0.0.1", "::1"] + SystemInfo.ipv4Addresses,
            logger: logger)
        tlsFingerprint = identity.fingerprintSHA256
        // The project document comes first: without a scene file (the bundled agent) it is the source of the layer
        // count, canvas, source policy and library root (DESIGN.md §2.4); a scene file (development, bench) wins,
        // and its canvas is mirrored into the project so the UI shows what renders.
        // B281: an unreadable file is kept and the newest version that restores runs; readiness item `project` says so
        let versions = ProjectVersions(directory: AppPaths.versionsDirectory, logger: logger)
        let start = versions.startProject(from: AppPaths.projectFile)
        // hand-written MIDI map entries and cues get an id on load (B346: before the start version is saved from it), so
        // per-entry state, midi.map.remove and cue.set/remove can address them and the cue list parses the same every time
        var loadedProject = start.project.map { project in
            let project = MIDISettings.assigningIDs(project) ?? project
            return ShowCommands.assigningCueIDs(project) ?? project
        }
        projectFile = start.saves ? AppPaths.projectFile : nil
        projectNotice = ProjectVersions.noticeFile(for: AppPaths.projectFile)
        projectProblem.withLock { $0 = start.problem }
        for issue in ProjectDocument.wallEntries(from: loadedProject ?? .null).issues { logger.warning("projector wall skipped", metadata: ["entry": "\(issue)"]) }
        for issue in ProjectDocument.numberKeyIssues(in: loadedProject ?? .null) { logger.warning("project key skipped", metadata: ["entry": "\(issue)"]) }
        let startCanvas = Self.startCanvas(project: loadedProject, scene: options.scene)
        if options.scene != nil, var project = loadedProject {
            try? ProjectDocument.setCanvasFormat(startCanvas, in: &project)
            loadedProject = project
        }
        // every canvas of the project from the first tick (also after a restart in show mode, which defers switches)
        let startLayout = ProjectDocument.layout(from: loadedProject ?? .null, start: startCanvas)
        let canvasSwitch = CanvasSwitch(
            rendered: startLayout, isDeferred: { [weak self] in self?.showMode.isOn ?? false },
            apply: { [weak self] layout in
                guard let coordinator = self?.coordinator else { throw RenderError.pipeline("no compositor") }
                try coordinator.setCanvases(layout)
            },
            revert: { [weak self] rendered, error in self?.canvasSwitchFailed(keeping: rendered, error: error) })
        canvasSwitch.applied = { [weak self] format in self?.canvasSwitched(to: format) }
        self.canvasSwitch = canvasSwitch
        let layerCount = options.scene?.layerCount ?? loadedProject?["layerCount"]?.int ?? ProjectDocument.defaultLayerCount
        projectLayerCount.store(min(max(0, layerCount), ParameterSnapshotSlot.maxLayers), ordering: .relaxed)
        let patch = ProjectDocument.effectivePatch(from: loadedProject ?? .null) ?? Patch.standard(layers: layerCount, outputs: 0)
        let policy = options.scene?.policy ?? loadedProject?["policy"]?.string.flatMap(SourcePolicy.init(rawValue:)) ?? .dmx
        let fixtures = ProjectDocument.fixtures(layerCount: layerCount, outputs: ProjectDocument.outputs(from: loadedProject ?? .null).map(\.id))
        lastFixtures = fixtures
        let restoreStamp = DMXStore.now  // B334: before any console packet can arrive
        let dmx = DMXStore(patch: patch, fixtures: fixtures, logger: logger)
        if policy != .dmx { dmx.setPolicy(policy) }
        let universeSettings = checkedUniverseSettings(from: loadedProject ?? .null)
        lastUniverseSettings = universeSettings
        dmx.setUniverseSettings(universeSettings)
        dmx.start()
        self.dmx = dmx
        if options.network {
            let artnet = ArtNetReceiver(store: dmx, logger: logger, nodeName: Attribution.projectName)
            try artnet.start()
            // a held sACN port never stops the engine: it binds again by itself (B355) and readiness says so meanwhile
            let sacn = SACNReceiver(store: dmx, logger: logger)
            sacn.start(groups: UniverseSettings.wire(patch.universes, over: .sacn, settings: universeSettings))
            // OSC feedback (B36) only with the network: no feedback target is reached under --no-network
            let oscFeedback = OSCFeedbackServer(
                fixed: MachineSettings.load(from: AppPaths.settingsFile).oscFeedback, logger: logger,  // RoleAuth logs the file's problems
                fixtures: { dmx.resolvedRaw() }, engine: { [weak self] in self?.oscFeedbackState() ?? [:] })
            self.oscFeedback = oscFeedback
            let osc = OSCReceiver(store: dmx, logger: logger, feedback: oscFeedback)
            try osc.start()
            self.artnet = artnet
            self.sacn = sacn
            self.osc = osc
        } else {
            logger.warning("network off (--no-network): no Art-Net, sACN, OSC, CITP or Bonjour; HTTPS on 127.0.0.1 only; Syphon canvas not announced")
        }
        let oscFeedback = self.oscFeedback

        // The library is always indexed (DESIGN.md §8); scenes may add explicit entries (Syphon inputs, test files).
        let context = try MetalContext()
        let libraryRoot = (options.scene?.library ?? loadedProject?["library"]?["root"]?.string).map { URL(fileURLWithPath: $0) } ?? AppPaths.defaultLibrary
        let library = LibraryIndex(root: libraryRoot, cacheDirectory: AppPaths.cache, logger: logger)
        let thumbnailer = Thumbnailer(context: context, directory: library.thumbnailDirectory, logger: logger)
        library.thumbnailer = { url, metadata, kind in thumbnailer.make(for: url, metadata: metadata, kind: kind) }
        // a file that becomes playable (a probe after a scan or a root change) reaches layers still showing "missing" or a
        // failed open of it (B299), and a changed image mask file is compiled again
        library.onChange = { [weak self] in
            self?.render?.loader.changed(.missingLibrary)
            self?.imageMaskFilesChanged()
        }
        if resumeShow != nil { library.paused = true }  // DESIGN.md §14, as ingest below (B328, B325)
        library.start()
        // B389: the first scan is done. ProRes in it: the decoder's one block is passed here, about half a second in
        // which nothing plays yet. A library that shows its first ProRes later (files still being probed, an upload,
        // another root) starts the same warm-up from the index, on a thread of its own.
        // The setting first: a probe pass that ends in between then starts it from the index, and one of the two runs.
        // ponytail: the decodes here have no time limit on the start path; a decoder that hangs keeps the engine from
        // listening. A session the hardware refuses throws and is skipped; a watchdog thread if one ever hangs.
        library.warmsDecoders = true
        if library.snapshot.holdsProRes { DecoderWarmUp.runOnce(logger: logger) }
        libraryBox.withLock { $0 = library }

        // Ingest queue (DESIGN.md §8.3): one job at a time at utility priority; yields while the compositor is busy.
        let ingest = IngestQueue(persistenceURL: AppPaths.ingestQueueFile, logger: logger)
        let metrics = self.metrics
        let fps = startCanvas.fps
        ingest.shouldYield = { [weak self] in
            let budget = 0.7 / (self?.canvasSwitch?.rendered.fps ?? fps) * 1e6
            return metrics.recent(seconds: 0.25, now: CACurrentMediaTime()).contains { Double($0.cpuMicros) + Double($0.gpuMicros) > budget }
        }
        if resumeShow != nil { ingest.paused = true }  // DESIGN.md §14: before the first job can start
        ingest.start()
        self.ingest = ingest
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        // the index of the moment (B51); set above and only ever replaced, never cleared. Never the local `library`:
        // a closure holding it would keep the first index alive after a root change. Made before the project store
        // exists: a root change holds its enqueues.
        let ingestAPI = IngestAPI(library: { self.library! }, queue: ingest, encoder: encoder, logger: logger)
        self.ingestAPI = ingestAPI
        ingestAPI.removeUnheldUploads()  // B158: the server below does not listen yet

        var sceneWithOutputs = options.scene ?? Self.defaultScene(canvas: startCanvas, layerCount: layerCount, policy: policy, library: libraryRoot)
        sceneWithOutputs.managedOutputs = true  // the coordinator below owns displays and drivers (DESIGN.md §9.6)
        do {
            let scene = sceneWithOutputs
            let syphonNumbers = ProjectDocument.liveNumbers(.syphon, from: loadedProject ?? .null)
            let captureNumbers = ProjectDocument.liveNumbers(.capture, from: loadedProject ?? .null)
            let screenNumbers = ProjectDocument.liveNumbers(.screens, from: loadedProject ?? .null)
            let service = try MainActor.assumeIsolated {
                try RenderService(
                    scene: scene, context: context, parameters: dmx.snapshots, metrics: metrics, logger: logger, syphonNumbers: syphonNumbers,
                    captureNumbers: captureNumbers, screenNumbers: screenNumbers, announceSyphon: options.network)
            }
            service.loader.resolver = { [weak self] key in self?.library?.resolve(key) }
            service.loader.refusal = { [weak self] key in
                self?.library?.item(key).flatMap { $0.reason == LibraryIndex.stoppedTwice ? "\($0.name): \(LibraryIndex.stoppedTwice)" : nil }
            }
            service.loader.marking = { [weak self] url in self?.library?.beginDecoding(url) }  // B348, B440
            service.loader.fileStamp = { [weak self] key in self?.library?.playableStamp(key) }
            service.loader.warmsDecoders = true
            service.audioKeepRunning = { [weak self] in self?.showMode.isOn ?? false }
            service.captureAllowed = { [weak self] in !(self?.showMode.isOn ?? false) }
            if startLayout.canvases.count > 1 {
                // nothing ticks yet; on failure canvas 1 runs alone and takes the others' layers and slices meanwhile
                do {
                    try service.compositor.reconfigure(startLayout)
                } catch {
                    logger.error("canvases could not be made at start; canvas 1 runs alone", metadata: ["error": "\(error)"])
                    canvasSwitch.startFailed(rendering: .init(fps: startLayout.fps, canvases: [startLayout.canvases[0]]), error: "at start: \(error.clientText)")
                }
            }
            renderBox.withLock { $0 = service }
            // B334: before any layer can load a file, so the first file each layer loads is the one that takes it
            if let resumes = resumeShow?.resumes {
                for layer in service.layers { if let resume = resumes[layer.index] { layer.resume.store(resume.packed, ordering: .releasing) } }
            }
            // a microphone grant (Authorize, or System Settings) opens an LTC input that failed for it again (B137)
            service.captureCatalog.onPermissionsChange = { [weak self] before, now in
                guard before.microphone != .authorized, now.microphone == .authorized else { return }
                self?.reopenFailedLTC()
            }
            startSync(compositor: service.compositor)
        }

        // Phase 5: roles, the project and live documents and the WebSocket state server (DESIGN.md §11).
        let auth = RoleAuth(settingsURL: AppPaths.settingsFile, shellTokenURL: AppPaths.shellTokenFile, logger: logger)
        let project = loadedProject ?? ProjectDocument.initial(patch: patch, layerCount: layerCount, libraryRoot: libraryRoot.path, policy: policy, canvas: startCanvas)
        let store = StateStore(project: project, logger: logger)
        loadWatchdogBound()
        ProjectDocument.registerCommands(
            on: store, auth: auth, showModeOn: { [weak self] in self?.showMode.isOn ?? false },
            checkLibraryRoot: { [weak self] root in if let refusal = self?.libraryRootRefusal(root) { throw refusal } },
            applySync: { [weak self] in try self?.applySync($0) },
            // `audio.set`: the mixer plays to the new device and offset at once; without rendering there is no mixer, and
            // the saved settings apply at the next start
            applyAudio: { [weak self] audio, deviceNamed in
                guard let mixer = self?.render?.mixer else { return }
                mixer.offsetMs = audio.offsetMs  // a change lands every playing layer on the clock
                mixer.use(device: audio.device, rebuild: deviceNamed)
            },
            applyWatchdog: { [weak self] seconds in
                guard let self else { return }
                let was = watchdogExitAfter.exchange(seconds?.bitPattern ?? 0, ordering: .relaxed)
                // show mode accepts only off, and writes nothing under warning (B42): that the watchdog was turned off
                // during a show, and when, must be in the log
                if showMode.isOn, was != 0 { logger.warning("watchdog turned off in show mode") }
            },
            liveRunning: { [weak self] in
                Set((self?.liveCatalogs ?? []).flatMap(\.entries).filter(\.running).map(\.file))  // the ranges do not overlap
            },
            liveNow: { [weak self] kind in (self?.liveCatalogs ?? []).first { $0.kind == kind }.map { ProjectDocument.liveValue($0.entries) } },
            syphonUnnumbered: { [weak self] in self?.render?.syphonCatalog.unnumberedEntries ?? [] },
            authorizeCamera: { [weak self] in
                let loader = self?.render?.loader, catalog = self?.render?.captureCatalog
                CaptureInput.requestAccess { _ in
                    catalog?.refreshPermissions()
                    loader?.changed(.capturePermission)
                }
            },
            authorizeScreen: { [weak self] in
                let catalog = self?.render?.captureCatalog
                // opens System Settings on the first ask; macOS applies the grant only to a new process (Engine › Restart)
                DispatchQueue.global(qos: .utility).async {
                    _ = CGRequestScreenCaptureAccess()
                    catalog?.refreshPermissions()
                }
            },
            authorizeMicrophone: { [weak self] in
                let catalog = self?.render?.captureCatalog
                // the read that follows the answer sees the grant, and the catalog's change hook reopens LTC
                AVCaptureDevice.requestAccess(for: .audio) { _ in catalog?.refreshPermissions() }
            },
            displayModes: { [weak self] in Dictionary((self?.displays.withLock { $0 } ?? []).map { ($0.uuid, $0.mode) }, uniquingKeysWith: { a, _ in a }) },
            showPreset: { dmx.show($0, preset: $1) },
            showOverlay: { [weak self] id, on, selected in
                // on the main actor, in order with an ending by show mode or show lock (`endLeases`) and the rebinds
                let now = DMXStore.now
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.coordinator?.overlay(id, on: on, selected: selected, at: now) } }
            },
            showPatterns: { [weak self] in self?.coordinator?.patterns.lease($0, at: DMXStore.now) })
        liveInProject.withLock { $0 = [.syphon: project["syphon"] ?? [:], .capture: project["capture"] ?? [:], .screens: project["screens"] ?? [:]] }
        libraryRootInProject.withLock { $0 = URL(fileURLWithPath: project["library"]?["root"]?.string ?? libraryRoot.path).path }
        // B23: a version of the project as loaded, then one every 10 minutes when it changed, and one per show-mode enter
        versions.registerCommands(on: store, showModeOn: { [weak self] in self?.showMode.isOn ?? false })
        self.versions = versions
        let startProject = start.fromVersion ? nil : loadedProject  // a version that runs is one already (B281)
        versionsQueue.async {
            if let startProject { versions.saveAutomatic(startProject, reason: .start) } else { _ = versions.list() }
        }
        versionTimer = DispatchSource.repeating(every: ProjectVersions.periodicInterval, on: versionsQueue) {
            versions.saveAutomatic(store.project, reason: .periodic)
        }
        // Phase 7: cues, timecode, show mode (DESIGN.md §14–15)
        let cues = CueRunner(dmx: dmx)
        // B284: the current cue and the held values go into the show-state file, written on the feed queue like `touch()`,
        // not on the cue queue; a burst of GOs writes only the newest
        cues.onStateChange = { [weak self] current, targets in self?.handOverCueState(current, targets) }
        let cueList = ShowCommands.cueList(from: project)
        // B284: a resumed show is back on its cue with the values the cues held, in the same step as the list (so the
        // runner never reports the empty state in between); nothing fades or follows
        let resumeCues = resumeShow.flatMap { $0.cue != nil || $0.held != nil ? $0 : nil }
        cues.replace(list: cueList, resuming: resumeCues.map { ($0.cue, $0.cueNumber, $0.targets) })
        lastCues = cueList
        self.cues = cues
        if let resumeCues {
            // the enter below writes the file: with the state the runner lands on (the same resume on a scratch engine:
            // the fallback cue, gone owners dropped, raws clamped), not the controller's empty one nor the stored one, so
            // this write and the runner's report are the same whichever lands last
            var landed = CueEngine(list: cueList)
            landed.resume(current: resumeCues.cue, number: resumeCues.cueNumber, targets: resumeCues.targets)
            let targets = landed.targets
            showMode.setCue(landed.current?.id, number: landed.current?.number, targets: targets)
            let values = "\(targets.values.reduce(0) { $0 + $1.count })"
            let stored = resumeCues.cueNumber.map { "\($0)" } ?? "?"
            if let cue = landed.current {
                logger.warning(
                    cue.id == resumeCues.cue ? "cue position resumed" : "cue position resumed on an earlier cue: the cue is no longer in the cue list",
                    metadata: ["cue": "\(cue.number)", "name": "\(cue.name)", "stored": "\(stored)", "values": "\(values)"])
            } else {
                logger.warning("cue position not resumed: the cue is no longer in the cue list", metadata: ["stored": "\(stored)", "values": "\(values)"])
            }
        }
        if let resumeShow {
            // B334: the UI, OSC and MIDI values, queued after the resumed cue values; the enter below writes them and the
            // stored positions, until the sample at the enter replaces them
            let values = resumeShow.controllerValues
            cues.flush()
            dmx.restore(values, stamp: restoreStamp)
            showMode.setRestore(values: resumeShow.values ?? [:], positions: resumeShow.positions ?? [:])
            logger.warning(
                "values and playback positions resumed",
                metadata: ["values": "\(values.values.reduce(0) { $0 + $1.count })", "positions": "\(resumeShow.resumes.count)"])
        }
        timecodeClock.onFrame = { [weak self] timecode, _, running in self?.cues?.timecode(timecode, running: running) }
        ControlCommands.register(on: store, hooks: ControlCommands.Hooks(set: { dmx.setUI($0, $1, raw: $2) }, release: { dmx.releaseUI($0) }, keep: { dmx.keepUI($0) }))
        ShowCommands.register(
            on: store,
            hooks: ShowCommands.Hooks(
                go: { Self.fired(cues.go(), oscFeedback) }, back: { Self.fired(cues.back(), oscFeedback) },
                goto: { Self.fired(cues.goto($0), oscFeedback) },
                showMode: { [weak self] on in self?.setShowMode(on) ?? nil },
                acknowledge: { [weak self] id, on in try self?.acknowledgeReadiness(id, on) },
                runReadiness: { [weak self] in self?.runReadiness() }))
        // MIDI control (B36): cue actions run as commands like OSC's; parameter values go straight to the resolvers
        let midi = MIDIInput(dmx: dmx, logger: logger)
        // through the DMX store as OSC's: held, like them, until the engine wires its handler at the end of start (B326)
        midi.onCue = { [dmx] command in dmx.queue.async { dmx.apply(command) } }
        midi.onLearn = { mapping in
            guard let args = try? JSONValue(encoding: mapping) else { return "cannot encode" }
            if case .failure(let error) = store.execute("midi.map.set", args: args, role: .programmer) { return error.message }
            return nil
        }
        MIDICommands.register(on: store, learn: { midi.learn(target: $0, cue: $1) })
        lastMIDISettings = MIDISettings.from(project: project)
        midi.apply(lastMIDISettings)
        midi.start()  // on main, the first CoreMIDI call of the process: hot-plug notifications need its run loop
        logger.info("engine start", metadata: ["step": "state server"])
        self.midi = midi
        showMode.onChange = { [weak self] on in
            guard let self else { return }
            self.ingest?.paused = on  // DESIGN.md §14: ingest paused in show mode
            self.library?.paused = on  // and the library's cache writes (B328, B325)
            if on { self.versionsQueue.async { versions.saveAutomatic(store.project, reason: .showMode) } }  // B23
            if on { self.startReadinessTimer() } else { self.stopReadinessTimer() }
            if on { self.feedQueue.async { [weak self] in self?.sampleRestoreState() } }  // B334: the values of now, not of the last show
            if on { self.endLeases() }  // a lease never outlives show mode or show lock (§9.10 item 4)
            // B42: thumbnails at 1 fps and one preview encoder per canvas; a resume enters before the hub exists, which
            // then takes show mode from `isOn` when it is made
            if let preview = self.stateServer?.preview { Self.showModePreview(preview, on) }
            if !on {
                self.showResumed.withLock { $0 = nil }
                self.canvasSwitch?.run()  // a canvas change deferred during show mode (B31)
            }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.coordinator?.setCursorHidden(on)
                    self?.syncDisplayModes()
                }
            }
        }
        // Back in show mode before the outputs and the display modes come up, so the first sync applies (keeps) the
        // show modes instead of restoring the ledger. Readiness runs at that sync and is published, but never refuses.
        if let resumeShow {
            let since = Date(timeIntervalSince1970: resumeShow.since)
            logger.warning(resumeShow.restart == true ? "show mode kept across a restart" : "show mode resumed after an unclean stop", metadata: ["since": "\(since)"])
            showResumed.withLock { $0 = (Date().timeIntervalSince1970, resumeShow.restart == true) }
            readinessOnNextSync = true
            // the log stays at its level until the end of start, so the "engine start" steps still show where a start
            // after a crash in show mode hangs (B66, B42)
            showMode.enter(since: since, quietLog: false)
        }
        if start.problem != nil { readinessOnNextSync = true }  // B281: the `project` item shows without Run checks
        savedShowLock.withLock { $0 = project["showLock"]?.bool ?? false }
        applyTimecodeSettings(ShowCommands.timecodeSettings(from: project))
        store.onProjectChanged = { [weak self] document in self?.projectChanged(document) }
        // B377: on the feed queue, so it cannot land between two of the timer's publishes in the wrong order; not once
        // `stop` began (a client joining then would build against stopping parts and correct the project after the last flush)
        store.refreshLive = { [weak self] in
            guard let self, !self.commandsStopped.load(ordering: .relaxed) else { return }
            self.feedQueue.sync { self.publishLive(force: true) }
        }
        let caps: JSONValue = [
            "schema": .number(Double(StateServer.schema)), "version": .string(FanousVersion.string), "chip": .string(SystemInfo.chipName),
            "maxLayers": 32, "fps": .number(fps),
        ]
        let stateServer = StateServer(store: store, auth: auth, caps: caps, logger: logger)
        render?.compositor.timecode = timecodeClock
        if let render {
            // a size class wide in the target's shape at 30 fps (DESIGN.md §11.3, B32), on the compositor's own command
            // buffer; made again from the rendered canvas when it changes (B31)
            logger.info("engine start", metadata: ["step": "preview encoders"])  // B66: the last step logged is the last one entered
            // one streamer per (target, size) that has subscribers (canvas, canvas:<id>, output:<id>, layer:<n>); the canvas one also serves CITP
            let preview = try PreviewHub(
                make: { [weak self, parameters = dmx.snapshots, logger, pool = render.compositor.freezePool] width, height in
                    let fps = self?.canvasSwitch?.rendered.fps ?? startCanvas.fps
                    let streamer = try PreviewStreamer(context: context, width: width, height: height, fps: min(30, fps), canvasFPS: fps, parameters: parameters, logger: logger)
                    streamer.freezePool = pool
                    return streamer
                },
                shape: { [weak self] target in self?.previewShape(target) }, logger: logger)
            preview.canvasTexture = { [unowned compositor = render.compositor] id in compositor.tickCanvas(id) }
            // live layer thumbnails (B29): an atlas pass every 250 ms while a `thumbs` subscriber or a CITP layer stream wants them
            // (optional: without it `thumbs` is refused with noPreview and the engine runs on)
            do {
                preview.thumbnails = try ThumbnailStreamer(context: context, compositor: render.compositor)
            } catch {
                logger.error("live layer thumbnails unavailable", metadata: ["error": "\(error)"])
            }
            if showMode.isOn { Self.showModePreview(preview, true) }  // resumed (B284): entered before the hub existed
            render.compositor.previewTap = { canvas, commandBuffer, target, live in
                preview.tap(canvas: canvas, commandBuffer: commandBuffer, target: target, live: live)
            }
            // no GPU work for a canvas nobody sees: no output window (master or secondary), preview, Syphon client or CITP stream
            render.compositor.skipsIdleWork = true
            render.compositor.previewWanted = { preview.wantsFrames }
            stateServer.preview = preview
            logger.info("engine start", metadata: ["step": "output shaders"])
            let compiler = OutputCompiler(device: context.device, media: { [weak self] in self?.maskFile($0) }, read: { [weak self] in self?.maskImage($0) })
            preview.configure = { [weak self, compositor = render.compositor] target, streamer in
                guard let self else { return false }
                // layer:<n> (1-based, within the project's layers): that layer alone, drawn after the canvas pass
                if target.hasPrefix("layer:") {
                    guard let index = PreviewHub.layerIndex(of: target, layerCount: self.store?.project["layerCount"]?.int ?? 0) else { return false }
                    return (try? streamer.showLayer(index, of: compositor)) != nil
                }
                let outputs = self.effectiveCanvasUse().outputs  // as rendered (slices waiting for a canvas show canvas 1)
                guard target.hasPrefix("output:"), let id = Int(target.dropFirst(7)), let output = outputs.first(where: { $0.id == id }) else { return false }
                return self.previewOutput(output, in: outputs, compiler: compiler, preview: streamer)
            }
            // B70: the canvas a layer or an output (its first slice) shows, as rendered
            preview.canvasOf = { [weak self] target in
                guard let use = self?.effectiveCanvasUse() else { return nil }
                if let index = PreviewHub.layerIndex(of: target, layerCount: use.layers.count) { return use.layers[index] }
                guard target.hasPrefix("output:"), let id = Int(target.dropFirst(7)) else { return nil }
                return use.outputs.first { $0.id == id }?.slices.first?.canvas
            }

            // CITP/MSEX (DESIGN.md §16.1): peer location, layer status, library, thumbnails, streaming frames
            if options.network {
                let citp = CITPServer(
                    name: SystemInfo.hostName, uuid: Self.installUUID(),
                    providers: CITPServer.Providers(
                        layers: { [weak self] in self?.citpLayers() ?? [] },
                        library: { [weak self] in self?.library?.snapshot ?? .empty },
                        thumbnail: { name in (try? Data(contentsOf: thumbnailer.directory.appending(path: name))).map(Array.init) },
                        frame: { [weak self] source in self?.citpFrame(source) }, sources: { [weak self] in self?.citpSources() ?? [] },
                        layerCount: { [weak self] in self?.projectLayers.count ?? 0 }), logger: logger)
                do {
                    logger.info("engine start", metadata: ["step": "citp"])
                    try citp.start()
                    preview.canvas.externalJPEGWanted = { citp.wantsFrames.load(ordering: .relaxed) }  // a console streams the canvas
                    preview.thumbnails?.externalWanted = { citp.wantsLayerFrames.load(ordering: .relaxed) }  // or a layer
                    self.citp = citp
                } catch {
                    logger.error("CITP start failed", metadata: ["error": "\(error)"])
                }
            }

        // Displays and output windows (DESIGN.md §9.6); the render service starts after the coordinator exists.
            logger.info("engine start", metadata: ["step": "outputs"])
            let coordinator = MainActor.assumeIsolated { () -> OutputCoordinator in
                let coordinator = OutputCoordinator(
                    compositor: render.compositor, context: context, fps: fps, displays: DisplayManager.current(), logger: logger, media: { [weak self] in self?.maskFile($0) },
                    read: { [weak self] in self?.maskImage($0) })
                displays.withLock { $0 = coordinator.connectedDisplays }
                coordinator.onStatus = { [weak self, weak coordinator] statuses in
                    self?.outputStatus.withLock { $0 = statuses }
                    // every rebind (a display change from the DisplayManager, outputs applied): displays 21–28 follow, less
                    // the ones an output is bound to (B73 step 3)
                    if let coordinator, let catalog = self?.render?.screensCatalog {
                        let bound = Set(coordinator.outputs.compactMap(\.display?.uuid))
                        catalog.update(running: LiveCatalog.screens(coordinator.connectedDisplays, bound: bound))
                    }
                    // after the rebind returned: a mode switch reconfigures the displays and rebinds again
                    DispatchQueue.main.async { MainActor.assumeIsolated { self?.syncDisplayModes() } }
                }
                let switcher = DisplayModeSwitcher(logger: logger, ledgerURL: AppPaths.displayModesFile)
                switcher.onResult = { [weak self] in self?.modeSwitched() }
                modeSwitcher = switcher
                observeUnlock()
                let manager = DisplayManager(logger: logger)
                manager.onChange = { [weak self] list in
                    self?.displays.withLock { $0 = list }
                    coordinator.displaysChanged(list)
                    // an output without a region has its display's size: its preview follows a hot-plug (B32)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            guard let preview = self?.stateServer?.preview, preview.shapeChanged else { return }
                            do { try preview.rebuild() } catch { self?.logger.error("preview rebuild failed", metadata: ["error": "\(error)"]) }
                        }
                    }
                }
                manager.start()
                self.displayManager = manager
                // a scene "display" index on first start becomes a bound output in the project
                if ProjectDocument.outputs(from: project).isEmpty, let index = options.scene?.display {
                    let screens = NSScreen.screens
                    if index < screens.count, let number = (screens[index].deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value,
                        let display = coordinator.connectedDisplays.first(where: { $0.id == number })
                    {
                        _ = store.execute("output.add", args: ["display": ["uuid": .string(display.uuid), "name": .string(display.name)]], role: .programmer)
                    }
                }
                return coordinator
            }
            self.coordinator = coordinator
            let canvases = ProjectDocument.canvases(from: store.project)
            let use = CanvasUse(
                outputs: ProjectDocument.outputs(from: store.project), clockMaster: canvases.first?.clockMaster,
                layers: Self.layerCanvas(project: store.project, layers: projectLayers.count), canvases: Set(canvases.map(\.id)))
            canvasUse.withLock { $0 = use }
            let log = logger
            render.compositor.layerCanvas = effectiveCanvasUse().layers
            Task { @MainActor in
                do { try await render.start() } catch { log.error("render start failed", metadata: ["error": "\(error)"]) }
                self.applyCanvasUse()
            }
        }
        self.auth = auth
        self.store = store
        // OSC: cue, show and timecode commands (DESIGN.md §15.3); the parameter ones stay on the DMX queue. Those that
        // came since the OSC listener started run now, the last of each kind (B326): only from here is the engine whole
        // (project change handler, show mode handler and resume, timecode settings)
        // a held cue command after a held project load runs once the load's revert has (both queues are serial: the load
        // runs on the command queue and queues its revert on the versions queue first)
        dmx.wire(onCommand: { [weak self] in self?.handOver($0, to: store) }, afterLoad: { [weak self] command in
            guard let self else { return }
            commandQueue.async { self.versionsQueue.async { self.handOver(command, to: store) } }
        })
        stateServer.onDMXActive = { [weak self] active in self?.setDMXStream(active: active) }
        stateServerBox.withLock { $0 = stateServer }
        logger.info("engine start", metadata: ["step": "feeds"])
        startFeeds()
        oscFacts(from: store.project)
        oscFeedback?.start()  // the fixed target is notified once everything it reads exists

        let startedAt = self.startedAt
        let routes = RESTRoutes(
            auth: auth, store: store, ingestAPI: ingestAPI, library: { self.library! }, encoder: encoder, dmx: dmx,
            thumbnails: thumbnailer.directory, logFile: AppPaths.logs.appending(path: "fanousd.log"), startedAt: startedAt,
            metricsJSON: {
                // DESIGN.md §13: the current 1-second summary as JSON for external monitoring
                let s = metrics.summary(seconds: 1, now: CACurrentMediaTime())
                var m: [String: JSONValue] = [
                    "frames": .number(Double(s.frames)), "missed": .number(Double(s.missed)), "late": .number(Double(s.late)), "textureMisses": .number(Double(s.textureMisses)),
                    "cpuMsP50": .number(s.cpuP50), "cpuMsP99": .number(s.cpuP99), "cpuMsMax": .number(s.cpuMax), "gpuMsP50": .number(s.gpuP50), "gpuMsP99": .number(s.gpuP99),
                    "gpuMsMax": .number(s.gpuMax), "dmxToPhotonMsP50": .number(s.dmxP50), "dmxToPhotonMsP99": .number(s.dmxP99), "dmxSamples": .number(Double(s.dmxSamples)),
                    "windowSeconds": .number(s.seconds), "clients": .number(Double(store.clientCount)), "lagging": .number(Double(store.laggingClients)),
                    "showMode": .bool(self.showMode.isOn), "uptimeSeconds": .number(Date().timeIntervalSince(startedAt).rounded()),
                    "totalFrames": .number(Double(metrics.totalFrames.load(ordering: .relaxed))), "totalMissed": .number(Double(metrics.totalMissed.load(ordering: .relaxed))),
                    "totalLate": .number(Double(metrics.totalLate.load(ordering: .relaxed))), "pid": .number(Double(getpid())),
                    // movie pictures queued with a frame other than their clock's (B371): the second, since start, and per
                    // project layer since start (index 0 = layer 1)
                    "staleFrames": .number(Double(s.staleFrames)), "totalStaleFrames": .number(Double(metrics.totalStaleFrames.load(ordering: .relaxed))),
                    "layerStaleFrames": .array(self.projectLayers.map { .number(Double($0.staleFrames.load(ordering: .relaxed))) }),
                ]
                // descriptors in use, to see growth in a soak (B268); the limit is in the log at start. Left out when
                // /dev/fd cannot be listed, which is what happens at the limit: never a 0 that reads as "none open"
                if let entries = try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd") { m["openFiles"] = .number(Double(entries.count - 1)) }
                // connections closed at the cap per address since start (B269)
                // (no `citp` key without a CITP server, as with `--no-network`)
                var refused: [String: JSONValue] = ["https": .number(Double(self.server?.refusedConnections ?? 0))]
                if let citp = self.citp { refused["citp"] = .number(Double(citp.status.withLock { $0.refused })) }
                m["refusedConnections"] = .object(refused)
                // ticks that blocked on the GPU with the ring of 8 committed buffers full, since start (B105)
                if let render = self.render {
                    m["completionWaits"] = .number(Double(render.compositor.completionWaits.load(ordering: .relaxed)))
                    // frames a frozen output drew black for lack of a copy to hold, since start (B315)
                    m["freezeMisses"] = .number(Double(render.compositor.freezePool.misses.load(ordering: .relaxed)))
                    m["drawablesMissed"] = .number(Double(render.compositor.missedDrawables.load(ordering: .relaxed)))  // display ticks that ran without a drawable (B275)
                    m["gpuErrors"] = .number(Double(render.compositor.gpuErrors.load(ordering: .relaxed)))  // the compositor's tick buffers that ended in error, booked a few ticks late (B99)
                    // ticks skipped since start (B276): another thread was inside the tick (a driver that did not stop within 1 s), or
                    // the target was a whole interval or more behind the last tick's (such a driver's late tick)
                    m["overlappingTicks"] = .number(Double(render.compositor.overlappingTicks.load(ordering: .relaxed)))
                    m["staleTargets"] = .number(Double(render.compositor.staleTargets.load(ordering: .relaxed)))
                }
                if let audio = self.render?.mixer?.statistics {
                    m["audio"] = ["callbacks": .number(Double(audio.callbacks)), "underruns": .number(Double(audio.underruns)), "corrections": .number(Double(audio.corrections)), "landings": .number(Double(audio.landings)), "maxDriftMs": .number(audio.maxDriftMillis)]
                }
                if let sync = self.syncCounters() { m["sync"] = .object(sync.json) }
                if let preview = stateServer.preview {
                    m["preview"] = [
                        "framesIn": .number(Double(preview.framesIn)), "framesOut": .number(Double(preview.framesOut)), "skipped": .number(Double(preview.skipped)),
                        "jpegOut": .number(Double(preview.jpegOut)), "jpegFailed": .number(Double(preview.jpegFailed)),
                        "jpegDropped": .number(Double(preview.jpegDropped)),
                        "encoders": .number(Double(preview.encoders)), "thumbnailPasses": .number(Double(preview.thumbnails?.passes.load(ordering: .relaxed) ?? 0)),
                        "thumbnailEncodeMs": .number(Double(preview.thumbnails?.encodeMicros.load(ordering: .relaxed) ?? 0) / 1000),
                    ]
                }
                return .json(200, Array(store.encode(.object(m)).utf8))
            },
            metricsText: {
                var text = metrics.summary(seconds: 10, now: CACurrentMediaTime()).description
                if let audio = self.render?.mixer?.statistics {
                    text += String(format: "\naudio: callbacks %llu  underruns %llu  corrections %llu  landings %llu  max drift %.1f ms", audio.callbacks, audio.underruns, audio.corrections, audio.landings, audio.maxDriftMillis)
                }
                if let sync = self.syncCounters() { text += "\n" + sync.text }
                return .text(200, text)
            })
        logger.info("engine start", metadata: ["step": "https"])
        let server = try HTTPSServer(port: options.port, identity: identity, webRoot: options.webRoot, loopbackOnly: !options.network, logger: logger) {
            routes.handle($0)
        }
        // large uploads stream to _incoming/ before the route runs (role and show lock checked before the body is accepted)
        server.upload = ({ routes.uploadTarget($0) }, { request, file in routes.uploaded(request, file: file) })
        server.upgradeRoute = { request in stateServer.upgrade(request) }
        if options.network { server.bonjour(name: SystemInfo.hostName) }
        logger.info("engine start", metadata: ["step": "https listener"])
        server.start()
        self.server = server
        startWatchdog(compositor: render?.compositor, control: store.queue)
        showMode.quietLog()  // a resumed show mode: warnings and errors only from here (B42)
    }

    /// B283: the exit bound from settings.json, stored before any command can run, so a `watchdog.set` is never
    /// overwritten by the file's older value.
    private func loadWatchdogBound() {
        var exitAfter = MachineSettings.load(from: AppPaths.settingsFile).watchdog?.exitAfterSeconds  // RoleAuth logs the file's problems
        if let seconds = exitAfter, !Watchdog.exitBounds.contains(seconds) {
            logger.warning("settings.json: watchdog.exitAfterSeconds outside 5–3600 s ignored; the watchdog only logs", metadata: ["value": "\(seconds)"])
            exitAfter = nil
        }
        watchdogExitAfter.store(exitAfter?.bitPattern ?? 0, ordering: .relaxed)
    }

    /// B283: logs a frame loop or control queue that stopped moving; ends the engine only when settings.json sets
    /// `watchdog.exitAfterSeconds` (`Watchdog.exitBounds`; also `watchdog.set`, read at every look). Armed until `stop()`
    /// begins, which ends its thread.
    private func startWatchdog(compositor: Compositor?, control: DispatchQueue) {
        var loops: [(name: String, beat: () -> UInt64?)] = [("control queue", Watchdog.beat(of: control))]
        // While a driver runs it ticks at least once a second, also with no bound output (headless) and on a display that
        // gives no drawable (B275), so a still tick count is a stuck loop. Not watched before the first tick (the drivers
        // start after `start()` returns) nor while the coordinator stops and starts them; after that the new drawable
        // loop's first tick comes within one period plus `nextDrawable()`'s 1 s, under the 2 s warning.
        if let compositor {
            loops.insert(
                ("frame loop", {
                    let ticks = compositor.ticks.load(ordering: .relaxed)
                    return ticks == 0 || compositor.driversChanging.load(ordering: .relaxed) > 0 ? nil : UInt64(truncatingIfNeeded: ticks)
                }), at: 0)
        }
        Watchdog(
            loops: loops, exitAfter: { [weak self] in self?.watchdogExitSeconds }, armed: { [weak self] in self?.commandsStopped.load(ordering: .relaxed) == false }, logger: logger,
            logFile: AppPaths.logs.appending(path: "fanousd.log")
        ).start()
        logger.info("watchdog", metadata: ["exitAfter": "\(watchdogExitSeconds.map { "\($0) s" } ?? "off")"])
    }

    /// An output's pixels: its region, else its display's size, else 1920×1080 (the UI's `outputSize`).
    private func outputRegion(_ output: OutputConfig) -> PixelRect {
        output.region ?? displays.withLock { list in
            list.first { $0.uuid == output.display?.uuid }.map { PixelRect(x: 0, y: 0, w: $0.pixelWidth, h: $0.pixelHeight) }
        } ?? PixelRect(x: 0, y: 0, w: 1920, h: 1080)
    }

    /// A preview target's picture size (B32): canvas 1, a canvas that renders, a layer's canvas (canvas 1 when that one
    /// does not render), an output's region; nil = no such target.
    private func previewShape(_ target: String) -> (width: Int, height: Int)? {
        guard let layout = canvasSwitch?.rendered else { return nil }
        let first = (layout.first.width, layout.first.height)
        func canvas(_ id: Int) -> (width: Int, height: Int)? { layout.canvases.first { $0.id == id }.map { ($0.width, $0.height) } }
        if target == "canvas" { return first }
        if target.hasPrefix("canvas:") { return Int(target.dropFirst(7)).flatMap(canvas) }
        if target.hasPrefix("layer:") {
            guard let n = Int(target.dropFirst(6)), n >= 1 else { return nil }
            let layers = effectiveCanvasUse().layers
            return canvas(n <= layers.count ? layers[n - 1] : 1) ?? first
        }
        let outputs = effectiveCanvasUse().outputs
        guard target.hasPrefix("output:"), let id = Int(target.dropFirst(7)), let output = outputs.first(where: { $0.id == id }) else { return nil }
        let region = outputRegion(output)
        return (region.w, region.h)
    }

    /// Every image mask of `outputs` (DESIGN.md §9.10 item 5), edited and in stored presets, with where it is.
    static func imageMasks(in outputs: [OutputConfig]) -> [(place: String, image: MaskImage)] {
        outputs.flatMap { o in
            ([("Output \(o.id)", o.slices)] + o.presets.map { ("Output \(o.id) preset \($0.number)", $0.slices) }).flatMap { place, slices in
                slices.flatMap { s in s.masks.compactMap { m in m.image.map { ("\(place) slice \(s.id)", $0) } } }
            }
        }
    }

    /// An image mask's file: the library's still with that number, also while it is probed again after a save; nil when
    /// there is none or it is not a still, and the mask covers nothing.
    private func maskFile(_ image: MaskImage) -> URL? { library?.still(MediaKey(folder: image.folder, file: image.file)) }

    /// An image mask's decode, under the library's marker (B348): a still whose decode stops the engine is skipped from the
    /// start after the second such stop (`maskFile` gets none, the readiness check lists it as unreadable).
    private func maskImage(_ url: URL) -> CGImage? {
        guard let library else { return StillSource.image(url) }
        return library.decoding(url) { StillSource.image(url) }
    }

    /// The library changed (a scan, a probe, a new root): the outputs compile again when a file an image mask uses changed,
    /// appeared or went, once per change, so the cache gives it a new raster.
    private func imageMaskFilesChanged() {
        let files = Self.imageMasks(in: canvasUse.withLock { $0.outputs }).map { maskFile($0.image).map(OutputCompiler.stamp) ?? "" }
        guard maskFiles.withLock({ seen in
            defer { seen = files }
            return seen != files
        }) else { return }
        Task { @MainActor in self.applyCanvasUse() }
    }

    /// Compiles one output for the preview size; overlaps and feathers scale with the preview.
    /// `outputs` is passed in: this runs on the control queue from `projectChanged`, where `store.project` would deadlock.
    private func previewOutput(_ output: OutputConfig, in outputs: [OutputConfig], compiler: OutputCompiler, preview: PreviewStreamer) -> Bool {
        var scaled = output
        let region = outputRegion(output)
        let factor = Double(preview.width) / Double(max(1, region.w))
        scaled.region = nil
        scaled.presets = []  // the preview draws the edited mapping (§9.10 item 3): no preset geometry to compile
        let factorY = Double(preview.height) / Double(max(1, region.h))
        for edge in [\OutputConfig.blend.left, \.blend.right] { scaled[keyPath: edge].overlap *= factor }
        for edge in [\OutputConfig.blend.top, \.blend.bottom] { scaled[keyPath: edge].overlap *= factorY }
        scaled.blend.liftFeather *= factor
        // the y axis has its own scale (B56); left nil when the scales match, so such a preview shares the output's blend texture
        if factorY != factor { scaled.blend.liftFeatherY = output.blend.liftFeather * factorY }
        for i in scaled.slices.indices {
            for m in scaled.slices[i].masks.indices { scaled.slices[i].masks[m].feather *= factor }
        }
        let index = output.id  // fixture number and ID pattern follow the output's id
        do {
            preview.outputSet = OutputSet(
                plans: [try compiler.compile(scaled, index: index, drawable: (preview.width, preview.height), patterns: coordinator?.patterns)],
                previous: preview.outputSet?.holdSource)  // B111
            return true
        } catch {
            logger.error("preview output compile failed", metadata: ["output": "\(output.id)", "error": "\(error)"])
            return false
        }
    }

    /// The receiver binds 127.0.0.1 only and the sender sends to 127.0.0.1 only with `--no-network`, and neither uses
    /// the default port then (B337). A port in use, or the default one with `--no-network`, leaves the receiver unbound
    /// (logged): local groups and sending still work.
    private func startSync(compositor: Compositor) {
        let settings = MachineSettings.load(from: AppPaths.settingsFile).sync ?? SyncSettings()  // RoleAuth logs its problems
        let machine = UUID(uuidString: Self.installUUID()) ?? UUID()
        // the sender first: its port is bound in init, so the receiver knows its own echo from the first packet (B179)
        let sender = SyncSender(machine: machine, settings: settings, network: options.network, logger: logger)
        let receiver = SyncReceiver(machine: machine, ownPort: sender.sourcePort, logger: logger)
        do {
            try startReceiving(receiver, settings)
        } catch {
            logger.error("sync port in use; not receiving sync packets", metadata: ["port": "\(settings.port)", "error": "\(error)"])
        }
        sender.start()
        compositor.sync = (receiver, sender)
        syncReceiver = receiver
        syncSender = sender
    }

    /// `sync.set`: the receiver rebinds, the sender sends its next packet to the new target. Without rendering there
    /// is neither; the saved settings apply at the next start.
    private func applySync(_ settings: SyncSettings) throws {
        guard let receiver = syncReceiver, let sender = syncSender else { return }
        sender.apply(settings)
        receiver.stop()
        do {
            try startReceiving(receiver, settings)
        } catch {
            logger.error("sync port in use; not receiving sync packets", metadata: ["port": "\(settings.port)", "error": "\(error)"])
            throw CommandError("failed", "saved, but sync port \(settings.port) is in use: not receiving sync packets")
        }
    }

    /// Binds the settings' port, except the default one with `--no-network` (B337): that is a warning, not an error.
    private func startReceiving(_ receiver: SyncReceiver, _ settings: SyncSettings) throws {
        guard try receiver.start(port: settings.port, network: options.network) else {
            return logger.warning(
                "sync not receiving: --no-network leaves the default sync port to the installed engine; name another sync.port in settings.json to sync",
                metadata: ["port": "\(settings.port)"])
        }
    }

    /// `live.layers[n].sync`: the layer's role and, for a slave playing a file, its state and master.
    private func syncLive(_ s: LayerSyncStatus) -> JSONValue {
        switch s.role {
        case .off: return ["role": "off"]
        case .master(let group): return ["role": "master", "group": .number(Double(group))]
        case .slave(let group):
            return [
                "role": "slave", "group": .number(Double(group)), "state": s.state.map { .string($0.rawValue) } ?? .null,
                "offsetMs": .number((s.offsetMs * 100).rounded() / 100), "master": s.master.map(syncMaster) ?? .null,
            ]
        }
    }

    /// A master as `live` shows it; the name only for this machine (the packet carries none).
    private func syncMaster(_ entry: SyncTable.Entry) -> JSONValue {
        var m: [String: JSONValue] = ["machine": .string(entry.machine.uuidString), "layer": .number(Double(entry.clock.layer))]
        if entry.machine == syncReceiver?.machine { m["name"] = .string(SystemInfo.hostName) }
        return .object(m)
    }

    /// `live.sync`: settings, counters, the fresh master per group and the groups with a second master.
    private func syncLive() -> JSONValue {
        guard let receiver = syncReceiver, let sender = syncSender else { return .null }
        // element by element: a copy sharing the table's storage would make the compositor's next write reallocate
        var table = SyncTable()
        receiver.table.withLock { table.copy(from: $0) }
        let now = CACurrentMediaTime()
        var masters: [String: JSONValue] = [:]
        for (i, entry) in table.entries.enumerated() {
            if let entry, now - entry.receivedAt <= SlaveClock.freewheelSeconds { masters["\(i + 1)"] = syncMaster(entry) }
        }
        var live: [String: JSONValue] = [
            "machine": .string(receiver.machine.uuidString), "interface": .string(sender.settings.interface),
            "port": .number(Double(sender.settings.port)), "target": .string(sender.settings.target), "masters": .object(masters),
            "conflicts": .array((1...LayerSync.groups).filter { table.conflict(group: $0, now: now) != nil }.map { .number(Double($0)) }),
        ]
        // B540: the rule of the readiness item `syncid`, so System › Sync and the readiness list agree
        if let from = receiver.sameIdSender(at: now) { live["sameIdFrom"] = .string(from) }
        return .object(live.merging(syncCounters()?.json ?? [:]) { a, _ in a })
    }

    /// The sync counters for `/metrics` (JSON and text) and `live.sync`; nil without sync.
    private func syncCounters() -> (json: [String: JSONValue], text: String)? {
        guard let receiver = syncReceiver, let sender = syncSender else { return nil }
        let (i, o, d, e) = (receiver.packetsIn.load(ordering: .relaxed), sender.packetsOut.load(ordering: .relaxed), sender.packetsDropped.load(ordering: .relaxed), receiver.decodeErrors.load(ordering: .relaxed))
        let same = receiver.sameIdPackets.load(ordering: .relaxed)
        return (["packetsIn": .number(Double(i)), "packetsOut": .number(Double(o)), "packetsDropped": .number(Double(d)), "decodeErrors": .number(Double(e)), "sameIdPackets": .number(Double(same))], "sync: packets in \(i)  out \(o)  dropped \(d)  decode errors \(e)  same id \(same)")
    }

    /// B198: the DMX and MIDI queues hand a command over and go on; it runs on `commandQueue` after the ones before it,
    /// a `show.mode` on `showModeQueue` after the `show.mode`s before it (B200).
    /// Measured in a release build: 3 allocations per command on the handing queue, at operator rate; the synchronous
    /// `store.execute` before allocated 4 for a refused command. Parameter values never get here.
    /// A refused `show.mode true` costs a whole readiness run, so a console repeating it would queue faster than it
    /// drains: a repeat while one is queued or running is dropped (that one answers for it). A `false` clears the flag,
    /// so `1, 0, 1` still ends on; the finished entry's clear can be stale and let one more through. Cue, lock and
    /// timecode commands are never dropped.
    func handOver(_ command: OSCCommand, to store: StateStore) {
        var queue = commandQueue
        switch command {
        case .showMode(true):
            guard showEntryPending.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
            queue = showModeQueue
        case .showMode(false):
            showEntryPending.store(false, ordering: .relaxed)
            queue = showModeQueue
        default: break
        }
        queue.async { [weak self] in
            guard let self, !self.commandsStopped.load(ordering: .relaxed) else { return }
            self.runCommand(command, on: store)
            if case .showMode(true) = command { self.showEntryPending.store(false, ordering: .relaxed) }
        }
    }

    // MARK: Show control

    /// Cue, show and timecode commands from OSC (DESIGN.md §15.3) and the MIDI map (B36); parameter values never get
    /// here, they go straight to the resolvers.
    func runCommand(_ command: OSCCommand, on store: StateStore) {
        let name: String
        let result: Result<CommandResult, CommandError>
        switch command {
        // B286: a GO does not wait for the control queue (welcomes, project changes, the live diff); a cue list changed
        // before it reached the cue runner's queue while it committed, so the GO, queued there after it, sees it
        case .cueGo: name = "cue.go"; result = store.executeUnqueued(name, role: .operator)
        case .cueBack: name = "cue.back"; result = store.executeUnqueued(name, role: .operator)
        case .cueGoto(let number): name = "cue.goto"; result = store.executeUnqueued(name, args: ["number": .number(number)], role: .operator)
        case .showLock(let on): name = on ? "show.lock" : "show.unlock"; result = store.execute(name, role: .programmer)
        case .showMode(let on): name = "show.mode"; result = store.execute(name, args: ["on": .bool(on)], role: .operator)
        case .timecodeEnable(let on): name = "timecode.enable"; result = store.execute(name, args: ["on": .bool(on)], role: .operator)
        case .projectLoad(let key):
            // B35: a named version (or a version id); off the DMX and feed queues, the lookup reads the versions directory
            versionsQueue.async { [weak self] in
                guard let self else { return }
                // B324: a refusal goes through the throttle and the OSC panel like any other command's
                guard let id = self.versions?.resolve(key) else {
                    self.report(command, name: "project.load", .failure(CommandError("notFound", "no project version \(key)")))
                    return
                }
                // a console repeating the message (or a bundle sent twice) loads once
                let now = ProcessInfo.processInfo.systemUptime
                if let last = self.lastOSCLoad, last.id == id, now - last.at < Self.oscLoadRepeatWindow { return }
                self.lastOSCLoad = (id, now)
                self.report(command, name: "project.load", store.execute("project.revert", args: ["id": .string(id)], role: .programmer))
            }
            return
        default: return
        }
        report(command, name: name, result)
    }

    /// B193: nothing else says why a listed command did nothing; the throttle keeps a 40 Hz repeat to a line per window.
    private func report(_ command: OSCCommand, name: String, _ result: Result<CommandResult, CommandError>) {
        guard case .failure(let error) = result else {
            refusals.withLock { $0.accepted(name) }  // B210: accepted now, so a next refusal of it is a new one
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        // B210: the panel's copy changes only when a line is logged, so a burst patches the live document once a window
        guard let repeats = refusals.withLock({ throttle -> Int? in
            let repeats = throttle.admit(name, code: error.code, now: now)
            if repeats != nil {
                throttle.last = (name, Self.oscSpelling(command), error.code, error.message, Date().timeIntervalSince1970, now)
            }
            return repeats
        }) else { return }
        var metadata: Logger.Metadata = ["command": "\(Self.oscSpelling(command))", "code": "\(error.code)", "reason": "\(error.message)"]
        if repeats > 0 { metadata["repeats"] = "\(repeats)" }
        logger.warning("OSC/MIDI command refused", metadata: metadata)
    }

    /// `live.osc.refused` (B210): the last refused OSC/MIDI command as its OSC message, with the code, the reason and
    /// the time (Unix seconds) of its last logged refusal. A newer refusal of any command replaces it; null once that
    /// command is accepted from OSC/MIDI, `RefusalThrottle.shown` after that line, or, for `show.mode`, once show mode
    /// is on however it was entered (only `show.mode true` is refused; cleared, so leaving show mode does not bring it back).
    func refusedLive(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> JSONValue {
        let on = showMode.isOn
        guard let r = refusals.withLock({ throttle -> RefusalThrottle.Refusal? in
            if on, throttle.last?.name == "show.mode" { throttle.last = nil }
            return throttle.last
        }), now - r.uptime < RefusalThrottle.shown else { return .null }
        return ["command": .string(r.command), "code": .string(r.code), "reason": .string(r.reason), "at": .number(r.at)]
    }

    /// A cue action the runner queued re-sends the cue state to OSC subscribers, also when it lands on the same cue.
    private static func fired(_ queued: Bool, _ feedback: OSCFeedbackServer?) -> Bool {
        if queued { feedback?.invalidate(prefix: "/fanous/cue") }
        return queued
    }

    /// A show-control command as its OSC message, for the log (MIDI cue actions map to the same commands).
    static func oscSpelling(_ command: OSCCommand) -> String {
        let p = OSCAddressMap.prefix
        switch command {
        case .cueGo: return "\(p)/cue/go"
        case .cueBack: return "\(p)/cue/back"
        case .cueGoto(let n): return "\(p)/cue/goto \(CueList.text(n))"
        case .showLock(let on): return "\(p)/show/lock \(on ? 1 : 0)"
        case .showMode(let on): return "\(p)/show/mode \(on ? 1 : 0)"
        case .timecodeEnable(let on): return "\(p)/timecode/enable \(on ? 1 : 0)"
        case .projectLoad(let key): return "\(p)/project/load \(key)"
        default: return "\(command)"
        }
    }

    /// A stable per-install UUID for CITP (MSEX 1.2 server UUID), kept next to the shell token.
    static func installUUID() -> String {
        let file = AppPaths.applicationSupport.appending(path: "install-uuid")
        if let existing = try? String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), existing.count == 36 { return existing }
        let uuid = UUID().uuidString
        try? Data(uuid.utf8).write(to: file, options: .atomic)
        return uuid
    }

    /// A CITP stream frame: a layer's live thumbnail (B29) or the canvas preview JPEG.
    private func citpFrame(_ source: UInt16) -> ([UInt8], Int, Int)? {
        guard let preview = stateServer?.preview else { return nil }
        if let index = CITPServer.layer(ofSource: source, layerCount: projectLayers.count) { return preview.thumbnails?.jpeg(layer: index) }
        return preview.canvas.latestJPEG.withLock { $0 }
    }

    /// `VSrc`: source 0 is the canvas at its preview size, source n is layer n at its thumbnail size.
    private func citpSources() -> [VideoSource] {
        guard let canvas = stateServer?.preview?.canvas else { return [] }
        return [VideoSource(sourceIdentifier: 0, name: "Canvas", width: UInt16(clamping: canvas.width), height: UInt16(clamping: canvas.height))]
            + projectLayers.map { layer in
                let cell = ThumbnailAtlas.cellSize(canvas: previewShape("layer:\(layer.index + 1)") ?? (16, 9))
                return VideoSource(
                    sourceIdentifier: UInt16(layer.index + 1), name: "Layer \(layer.index + 1)", layerNumber: UInt8(clamping: layer.index), width: UInt16(cell.width),
                    height: UInt16(cell.height))
            }
    }

    private func citpLayers() -> [CITPServer.LayerInfo] {
        guard let dmx else { return [] }
        let layers = projectLayers
        // the CITP queue is not the compositor: the DMX side's copy, never `read()`; reserved first, so the lock
        // covers only the copy (B71)
        var parameters: [LayerParameters] = []
        parameters.reserveCapacity(layers.count)
        dmx.snapshots.withLatest { parameters.append(contentsOf: $0.layers.prefix(layers.count)) }
        return layers.map { layer in
            let s = layer.mediaStatus.withLock { $0 }
            let p = layer.index < parameters.count ? parameters[layer.index] : LayerParameters()
            let fps = max(1.0, s.fps)
            var flags: UInt32 = 0
            if s.kind == "movie" && p.intensity > 0 && p.playMode != .freeze { flags |= LayerStatus.playing }
            if p.playMode.isReverse { flags |= LayerStatus.playbackReverse }
            if p.playMode == .loopForward || p.playMode == .loopReverse { flags |= LayerStatus.playbackLooping }
            if p.playMode == .bounce { flags |= LayerStatus.playbackBouncing }
            if p.playMode == .freeze { flags |= LayerStatus.paused }
            return CITPServer.LayerInfo(
                index: layer.index + 1, folder: s.folder, file: s.file, name: s.name ?? "", positionMs: UInt32(clamping: Int(Double(layer.currentFrame) * 1000 / fps)),
                lengthMs: UInt32(clamping: Int(Double(s.frames) * 1000 / fps)), fps: UInt8(clamping: Int(s.fps.rounded())), flags: flags)
        }
    }

    /// Ends every Compare, edit overlay and test pattern lease at once (show lock, show mode); the overlay's on the main
    /// actor, after any renewal already on its way there.
    private func endLeases() {
        dmx?.show(Array(1...ParameterSnapshotSlot.maxOutputs), preset: 0)
        coordinator?.patterns.endAll()
        DispatchQueue.main.async { [weak self] in MainActor.assumeIsolated { self?.coordinator?.editOverlay.endAll() } }
    }

    private func oscFacts(from project: JSONValue) {
        let facts = (showLock: project["showLock"]?.bool ?? false, timecodeEnabled: ShowCommands.timecodeSettings(from: project).enabled != false)
        oscProjectFacts.withLock { $0 = facts }
    }

    /// The readable OSC addresses besides fixture parameters (B36, docs/user/reference/osc.md), from cached copies
    /// only: no project document, no metric percentiles. Nothing that names a path (library root, files).
    private func oscFeedbackState() -> OSCFeedback.State {
        var state: OSCFeedback.State = [:]
        let p = OSCAddressMap.prefix
        let facts = oscProjectFacts.withLock { $0 }
        let flag = { (on: Bool) in [OSCArgument.int32(on ? 1 : 0)] }
        let cue = cues?.status.withLock { $0 }
        state[p + "/cue/current"] = [.float32(cue?.current.map { Float($0) } ?? -1)]
        state[p + "/cue/current/name"] = [.string(cue?.currentName ?? "")]
        state[p + "/cue/next"] = [.float32(cue?.next.map { Float($0) } ?? -1)]
        state[p + "/cue/next/name"] = [.string(cue?.nextName ?? "")]
        state[p + "/cue/fading"] = flag(cue?.fading ?? false)
        state[p + "/cue/count"] = [.int32(Int32(cue?.count ?? 0))]
        state[p + "/show/mode"] = flag(showMode.isOn)
        state[p + "/show/lock"] = flag(facts.showLock)
        state[p + "/show/ready"] = flag(!readiness.withLock { $0.items.contains { $0.blocks } })
        let tc = timecodeClock.current()
        state[p + "/timecode/enable"] = flag(facts.timecodeEnabled)
        state[p + "/timecode/state"] = [.string(tc.state.rawValue)]
        state[p + "/timecode/value"] = [.string(tc.state == .off ? "--:--:--:--" : tc.timecode.description)]
        for output in outputStatus.withLock({ $0 }) {
            state[p + "/output/\(output.id)/state"] = [.string(output.state.rawValue)]
            state[p + "/output/\(output.id)/bound"] = flag(output.state == .bound)
        }
        let now = CACurrentMediaTime()
        let frames = metrics.totalFrames.load(ordering: .relaxed), missed = metrics.totalMissed.load(ordering: .relaxed)
        let rate = oscFrameRate.withLock { r in
            if now - r.at >= 1 {
                if r.at > 0 {
                    r.fps = Float(Double(frames - r.frames) / (now - r.at))
                    r.missedLast = Int32(clamping: missed - r.missed)
                }
                r = (now, frames, missed, r.fps, r.missedLast)
            }
            return r
        }
        state[p + "/engine/version"] = [.string(FanousVersion.string)]
        state[p + "/engine/fps"] = [.float32(rate.fps)]
        state[p + "/engine/missed"] = [.int32(rate.missedLast)]
        return state
    }

    private func citpLive() -> JSONValue {
        guard let s = citp?.status.withLock({ $0 }) else { return [:] }
        return ["port": .number(Double(s.port)), "clients": .array(s.clients.map { .string($0) }), "streams": .number(Double(s.streams)), "beaconsDropped": .number(Double(s.beaconsDropped)), "multicast": .array([.string(CITPMulticast.address), .string(CITPMulticast.addressSince2014)])]
    }

    func timecodeLive() -> JSONValue {  // internal for the B273 test
        let s = timecodeClock.current()
        let (ltc, mtc) = timecodeInputs.withLock { ($0.ltc, $0.mtc) }
        let mtcStatus = mtc?.status.withLock { $0 }
        return [
            "state": .string(s.state.rawValue), "source": .string(s.source), "value": .string(s.state == .off ? "--:--:--:--" : s.timecode.description),
            "rate": .string(s.rate.label), "frames": .number(Double(s.frameCount)), "seen": .number(Double(timecodeClock.framesSeen.load(ordering: .relaxed))),
            "error": (ltc?.lastError ?? mtcStatus?.error).map { .string($0) } ?? .null,
            "device": .string(ltc?.deviceName ?? mtcStatus?.connected.joined(separator: ", ") ?? ""),
            // the LTC channel's peak over the last tenth of a second (B137); null while LTC is not open
            "level": ltc?.level.map { .number($0) } ?? .null,
        ]
    }

    /// `live.audio.inputs` (B137): every input device with its channel count; `default` on the system default input.
    static func audioInputsLive(_ devices: [LTCInput.Device]) -> JSONValue {
        .array(
            devices.map { d in
                var entry: JSONValue = ["name": .string(d.name), "channels": .number(Double(d.channels))]
                if d.isDefault { try? entry.set(true, at: "/default") }
                return entry
            })
    }

    /// `live.audio.outputs` (B4): every output device with its UID (what `audio.set` takes) and channel count; `default`
    /// on the system default output.
    static func audioOutputsLive(_ devices: [AudioMixer.OutputDevice]) -> JSONValue {
        .array(
            devices.map { d in
                var entry: JSONValue = ["uid": .string(d.uid), "name": .string(d.name), "channels": .number(Double(d.channels))]
                if d.isDefault { try? entry.set(true, at: "/default") }
                return entry
            })
    }

    /// The chosen output device's UID when the device list does not have it; nil for the system default, and while the
    /// list is empty (not read yet, or a HAL error: asked again).
    static func missingDevice(_ uid: String?, in devices: [AudioMixer.OutputDevice]) -> String? {
        guard let uid, !devices.isEmpty, !devices.contains(where: { $0.uid == uid }) else { return nil }
        return uid
    }

    /// `live.audio.output` (B4): the setting and its state, as `live.sync` carries its settings. `state`: `default` (the
    /// system default output), `connected` (the chosen device is in the list) or `missing` (it is not: nothing plays);
    /// `error`: why the output did not open the last time it tried. null without rendering (no mixer).
    private func audioOutputLive(_ devices: [AudioMixer.OutputDevice]) -> JSONValue {
        guard let mixer = render?.mixer else { return .null }
        let uid = mixer.deviceUID
        let state = uid == nil ? "default" : Self.missingDevice(uid, in: devices) == nil ? "connected" : "missing"
        return [
            "device": uid.map { .string($0) } ?? .null, "offsetMs": .number(mixer.offsetMs), "state": .string(state),
            "error": mixer.lastError.map { .string($0) } ?? .null,
        ]
    }

    /// B284, on the cue queue: keeps the newest state and queues one write on the feed queue unless one is pending.
    private func handOverCueState(_ current: Cue?, _ targets: [UUID: [CueValue]]) {
        let queued = unsavedCueState.withLock { pending in
            defer { pending = (current, targets) }
            return pending != nil
        }
        guard !queued else { return }
        feedQueue.async { [self] in
            guard let state = unsavedCueState.withLock({ pending in defer { pending = nil }; return pending }) else { return }
            showMode.setCue(state.current?.id, number: state.current?.number, targets: state.targets)
        }
    }

    private func cueLive() -> JSONValue {
        guard let s = cues?.status.withLock({ $0 }) else { return [:] }
        return [
            "current": s.current.map { .number($0) } ?? .null, "currentName": s.currentName.map { .string($0) } ?? .null,
            "next": s.next.map { .number($0) } ?? .null, "nextName": s.nextName.map { .string($0) } ?? .null, "fading": .bool(s.fading), "count": .number(Double(s.count)),
        ]
    }

    private func midiLive() -> JSONValue {
        guard let s = midi?.status.withLock({ $0 }) else { return [:] }
        return [
            "connected": .array(s.connected.map { .string($0) }), "last": s.last.map { .string($0) } ?? .null, "lastAt": s.lastAt.map { .number($0) } ?? .null,
            "learning": s.learning.map { ["target": .string($0.target), "cue": $0.cue.map { .number($0) } ?? .null] } ?? .null,
            "learned": s.learned.map { .string($0) } ?? .null,
            "error": s.error == nil && s.problems.isEmpty ? .null : .string(([s.error].compactMap { $0 } + s.problems).joined(separator: "; ")),
        ]
    }

    private func showLive() -> JSONValue {
        let r = readiness.withLock { $0 }
        let resumed = showResumed.withLock { $0 }
        return [
            "mode": .bool(showMode.isOn),
            "resumedAt": resumed.map { .number($0.at) } ?? .null,
            "resumedRestart": .bool(resumed?.restart ?? false),
            "checkedAt": .number(r.checkedAt),
            "ready": .bool(!r.items.contains { $0.blocks }),
            "readiness": .array(
                r.items.map {
                    ["id": .string($0.id), "title": .string($0.title), "state": .string($0.state.rawValue), "detail": .string($0.detail), "fix": .string($0.fix), "acknowledged": .bool($0.acknowledged)]
                }),
        ]
    }

    func systemLive(addresses: [String], interfaces: [NetworkInterface]) -> JSONValue {  // internal: a test reads it (B183)
        let power = Readiness.powerState()
        let memory = Readiness.memoryHeadroom()
        let thermal = ProcessInfo.processInfo.thermalState
        return [
            "thermal": .string(thermal == .nominal ? "nominal" : thermal == .fair ? "fair" : thermal == .serious ? "serious" : "critical"),
            "onAC": .bool(power.onAC), "power": .string(power.detail), "memoryFreeFraction": .number((memory * 1000).rounded() / 1000),
            "memoryGB": .number(Double(SystemInfo.physicalMemoryBytes / 1_073_741_824)), "os": .string(SystemInfo.osVersion), "host": .string(SystemInfo.hostName),
            "addresses": .array(addresses.map { .string($0) }),
            "interfaces": .array(interfaces.map { ["name": .string($0.name), "address": .string($0.address), "broadcast": .bool($0.broadcast), "multicast": .bool($0.multicast)] }), "port": .number(Double(options.port)),
            "tlsFingerprint": .string(tlsFingerprint), "bonjour": .string((server?.advertisedServices ?? []).map { "\($0.name ?? "").\($0.type)" }.joined(separator: ", ")),
            "listeners": Self.listenersLive(https: server, artnet: artnet, sacn: sacn, osc: osc, citp: citp),
        ]
    }

    /// `live.system.listeners` (B183): every listener this engine started, in this order (HTTPS alone with
    /// `--no-network`), each with why it does not listen: null while it does, else the text readiness shows after "not
    /// listening: " ("Address already in use, trying again"; OSC "UDP: …; TCP: …").
    static func listenersLive(https: HTTPSServer?, artnet: ArtNetReceiver?, sacn: SACNReceiver?, osc: OSCReceiver?, citp: CITPServer?) -> JSONValue {
        let started: [(name: String, failure: String?)?] = [
            https.map { server in ("HTTPS", server.failure) }, artnet.map { receiver in ("Art-Net", receiver.failure) },
            sacn.map { receiver in ("sACN", receiver.failure) }, osc.map { receiver in ("OSC", receiver.failure) }, citp.map { server in ("CITP", server.failure) },
        ]
        return .array(started.compactMap { $0 }.map { listener in ["name": .string(listener.name), "error": listener.failure.map { .string($0) } ?? .null] })
    }
    private var tlsFingerprint = ""

    /// An LTC input that failed (the permission, no device) opens again, on the queue that applies the settings.
    private func reopenFailedLTC() {
        store?.queue.async { [weak self] in
            guard let self, self.ltc?.lastError != nil else { return }
            self.applyTimecodeSettings(self.lastTimecodeSettings, reopen: true)
        }
    }

    /// The running LTC input lost its device or its rate changed (B280): a new input, on the settings queue, while
    /// `input` is still the one in use and running (a later `timecode.set` or `stop()` may have ended it meanwhile).
    private func reopenLTC(_ input: LTCInput) {
        store?.queue.async { [weak self] in
            guard let self, !commandsStopped.load(ordering: .relaxed), self.ltc === input, !input.isStopped else { return }
            self.applyTimecodeSettings(self.lastTimecodeSettings, reopen: true)
        }
    }

    /// CoreAudio's device list changed (B280; the listener, so with or without a web client): an LTC input that failed
    /// (no device, the permission, the audio engine) opens again (a denied permission answers at once, no prompt), and
    /// one that fell back to the default input because its named device was missing takes it now that it is back. One
    /// attempt per change of the list; the check runs on the settings queue, where the settings are.
    private func reopenLTCIfDeviceReturned(_ devices: [LTCInput.Device]) {
        store?.queue.async { [weak self] in
            guard let self, !commandsStopped.load(ordering: .relaxed), let input = self.ltc, !input.isStopped, !devices.isEmpty else { return }
            let returned = input.lastError != nil || (input.fellBack && self.lastTimecodeSettings.device.map { wanted in devices.contains { $0.name == wanted } } == true)
            if returned { self.applyTimecodeSettings(self.lastTimecodeSettings, reopen: true) }
        }
    }

    /// An offset, a layer offset or the freewheel time applies to the running input and clock; only a change of what
    /// opens the input (source, device, LTC channel, the switch) or a `reopen` restarts it and clears the clock (B289).
    private func applyTimecodeSettings(_ settings: ShowCommands.TimecodeSettings, reopen: Bool = false) {
        let opens = { (s: ShowCommands.TimecodeSettings) in (s.enabled == false ? .off : s.source, s.device, s.source == .ltc ? s.channel : 0) }
        let restart = reopen || opens(settings) != opens(lastTimecodeSettings)
        lastTimecodeSettings = settings
        // the switch does not count: the operator may turn it on in show mode, and LTC then asks for the microphone
        ltcInUse.store(settings.source == .ltc, ordering: .relaxed)
        timecodeClock.freewheelSeconds = max(0.1, settings.freewheel)
        render?.compositor.timecodeOffsets = TimecodeOffsets(project: settings.offset, layers: settings.layerOffsetsByNumber)
        guard restart else { return }
        let ltcFailed = ltc?.lastError != nil  // its "running" ends that warning or error (B42)
        // ponytail: the old input may be released by AVFAudio's own configuration-change handler (it holds `self` while
        // it hands the change over, B280), which the AVAudioEngine header warns against; the window is the few
        // microseconds between that hand-over and the handler's return. Release it late if a hang is ever seen there.
        ltc?.stop()
        mtc?.stop()
        ltc = nil
        mtc = nil
        timecodeClock.stop()
        switch opens(settings).0 {
        case .off: break
        case .ltc:
            let input = LTCInput(clock: timecodeClock, channel: settings.channel, logger: logger) { [weak self] input in self?.reopenLTC(input) }
            guard adopt(ltc: input) else { return }
            Task { _ = await input.start(device: settings.device, afterError: ltcFailed) }
        case .mtc:
            let input = MTCInput(clock: timecodeClock, logger: logger)
            guard adopt(mtc: input) else { return }
            input.start(source: settings.device)
        }
    }

    /// B360: the new input becomes the running one, unless `stop()` has taken the inputs; then it is never started. One
    /// that `stop()` takes between this and its start does not start either (a stopped input does not open).
    private func adopt(ltc: LTCInput? = nil, mtc: MTCInput? = nil) -> Bool {
        timecodeInputs.withLock { inputs in
            guard !inputs.stopped else { return false }
            if let ltc { inputs.ltc = ltc }
            if let mtc { inputs.mtc = mtc }
            return true
        }
    }

    /// B188: the readiness `home` failure text: the last project save's, else the last show-mode state write's.
    private func saveFailure() -> String? {
        projectSaveFailure.withLock { $0 }.map { "project not saved: \($0)" } ?? showMode.stateWriteFailure.map { "show mode state not saved: \($0)" }
    }

    func readinessContext() -> ReadinessContext {  // internal: a test reads it (B188)
        var context = ReadinessContext()
        context.hardwareSupported = SystemInfo.hasProResEngine
        if let dmx {
            let snapshot = dmx.snapshot()
            let patched = Set(dmx.currentPatch.universes.map(\.description))
            context.universesSilent = snapshot.universes.filter { patched.contains($0.id) && !$0.active }.map(\.id)
            context.interfacesMissing = dmx.missingInterfaces()
            // present, but the sACN multicast join fails on it
            let present = dmx.interfaceList()
            // "any …" is always reported: no multicast interface at all, or a join that failed on one of them
            for (interface, numbers) in (sacn?.unjoined() ?? [:]).sorted(by: { $0.key < $1.key })
            where interface.hasPrefix(UniverseSettings.anyInterface) || present.contains(where: { $0.name == interface || $0.address == interface }) {
                context.interfacesMissing.append("\(numbers.map { "sacn:\($0)" }.joined(separator: ", ")): \(interface) (no sACN multicast)")
            }
        }
        context.artnetError = artnet?.failure
        context.oscError = osc?.failure
        context.sacnError = sacn?.failure
        context.projectProblem = projectProblem.withLock { $0 }
        context.saveFailure = saveFailure()
        // a started engine that saves nothing (B281) still checks the folder it would save to; one never started, none
        context.saveFolder = (projectFile ?? (restartPendingFile == nil ? nil : AppPaths.projectFile))?.deletingLastPathComponent().path ?? ""
        let statuses = outputStatus.withLock { $0 }
        context.outputsLost = statuses.filter { $0.state == .lost }.map(\.id)
        context.outputsUnassigned = statuses.filter { $0.state == .unassigned }.map(\.id)
        context.outputsBound = statuses.filter { $0.state == .bound }.count
        context.modeIssues = modeChecks.withLock { $0 }.sorted { $0.key < $1.key }.compactMap { id, check in check.issue.map { "Output \(id): \($0)" } }
        context.outputsMirrored = mirroredOutputs.withLock { $0 }
        context.layerErrors = projectLayers.compactMap { layer in layer.mediaStatus.withLock { $0.error.map { "Layer \(layer.index + 1): \($0)" } } }
        context.libraryRoot = library?.snapshot.root ?? ""
        context.maskImagesMissing = Self.imageMasks(in: canvasUse.withLock { $0.outputs }).compactMap { place, image in
            let key = MediaKey(folder: image.folder, file: image.file)
            guard library?.still(key) == nil else { return nil }  // what `maskFile` reads: none for a still the engine stopped in twice (B267)
            let item = library?.item(key)
            return "\(place): folder \(image.folder) file \(image.file)\(item == nil ? "" : item?.kind != .still ? " (not a still image)" : " (unreadable)")"
        }
        context.shownFolder0 = projectLayers.compactMap { layer in layer.mediaStatus.withLock { $0.folder == 0 ? $0.file : nil } }
        context.sceneCapture = options.scene?.media.contains { $0.capture != nil } ?? false
        context.sceneScreen = options.scene?.media.contains { $0.screen != nil } ?? false
        context.cameraPermission = Self.permissionWord(render?.captureCatalog.permissions.camera ?? .authorized)
        context.screenPermission = render?.captureCatalog.permissions.screen ?? true ? "granted" : "denied"
        context.ltcInUse = ltcInUse.load(ordering: .relaxed)
        context.microphonePermission = Self.permissionWord(render?.captureCatalog.permissions.microphone ?? .authorized)
        // the cached device list (a HAL lookup can take a second, B133); unknown until the first lookup is done
        context.audioDeviceMissing = Self.missingDevice(render?.mixer?.deviceUID, in: hostFacts.withLock { $0.audioOutputs })
        var masters: [Int: Int] = [:]
        for layer in projectLayers {
            let s = layer.syncStatus.withLock { $0 }
            // a master publishes only with a movie of more than one frame playing (as `Compositor.publishMaster`)
            if case .master(let group) = s.role, layer.mediaStatus.withLock({ $0.kind == "movie" && $0.frames > 1 }) {
                masters[group, default: 0] += 1
            }
            guard case .slave(let group) = s.role, let state = s.state else { continue }
            let name = "Layer \(layer.index + 1) (group \(group))"
            switch state {
            case .noMaster: context.syncMasterIssues.append("\(name): no master")
            case .conflict: context.syncMasterIssues.append("\(name): two masters")
            case .lost: context.syncLost.append(name)
            case .locked, .freewheel: break
            }
        }
        // also without a slave here: a second master on this machine, or one another machine outranks
        for (group, count) in masters.sorted(by: { $0.key < $1.key }) where count > 1 {
            context.syncMasterIssues.append("Group \(group): \(count) masters on this machine")
        }
        if let receiver = syncReceiver {
            var table = SyncTable()
            receiver.table.withLock { table.copy(from: $0) }
            let now = CACurrentMediaTime()
            context.syncSameIdFrom = receiver.sameIdSender(at: now)
            // only where this machine's own master is the one ignored; a conflict it wins is the other machine's to report
            for group in 1...LayerSync.groups where table.conflict(group: group, now: now) == receiver.machine {
                let winner = table.entries[group - 1]?.machine.uuidString ?? "another machine"
                context.syncMasterIssues.append("Group \(group): this machine's master is outranked by \(winner)")
            }
        }
        return context
    }

    /// On the readiness queue: the probes shell out (mdutil, tmutil, pmset). Coalesced (B197): while a run waits on the
    /// queue, a new request only replaces the context it will check, so a slow run has at most one run behind it, and
    /// that one checks the context of the last request. A request while a run is running (none waiting) queues one.
    func runReadiness() {
        let context = readinessContext()
        let waiting = readinessWaiting.withLock { waiting in
            defer { waiting = context }
            return waiting != nil
        }
        if waiting { return }
        readinessQueue.async { [self] in
            guard var context = readinessWaiting.withLock({ waiting in defer { waiting = nil }; return waiting }) else { return }
            // B188: a failed show-mode state write is tried again here, off the control queue and the main actor
            showMode.retryFailedWrite()
            context.saveFailure = saveFailure()
            _ = checkReadiness(context)
            publishReadiness()
        }
    }

    /// Runs the checks and stores their items, unless a run that started later stored first: a show-mode entry (on the
    /// caller's thread, on `showEntryQueue`, B200) can overlap a run on the readiness queue (B187). Returns this run's items, flagged by the
    /// acknowledgements as they are when it lands (B163). `entering`: the run of `show.mode true`, show mode still off.
    private func checkReadiness(_ context: ReadinessContext, entering: Bool = false) -> [ReadinessItem] {
        let (run, acknowledged) = readiness.withLock { $0.begin() }
        let checked = readinessCheck(context, acknowledged)
        let inShow = !entering && showMode.isOn
        let (flagged, change) = readiness.withLock { ledger in
            let before = ledger.items
            let flagged = ledger.store(checked, run: run, at: Date().timeIntervalSince1970, showMode: inShow)
            return (flagged, ReadinessChange(from: before, to: ledger.items))
        }
        // show mode read again: a run in flight when show mode was left logs nothing
        if inShow, showMode.isOn, let change {
            let none = { (ids: [String]) in Logger.MetadataValue.string(ids.isEmpty ? "none" : ids.joined(separator: ", ")) }
            let metadata: Logger.Metadata = ["failing": none(change.failing), "acknowledged": none(change.acknowledged), "passing": none(change.passing), "blocking": none(change.blocking)]
            // a warning, as the line below: only show mode logs them, and it writes nothing under warning (B42)
            logger.warning("readiness changed in show mode", metadata: metadata)
        }
        return flagged
    }

    /// `readiness.acknowledge` and `.unacknowledge`: in show mode their own line (B185), with the blocking set after it.
    func acknowledgeReadiness(_ id: String, _ on: Bool) throws {
        // B281: acknowledging the project item means "seen": the notice goes and the item passes from now on, in this
        // run and at later starts; Take back restores both. The file first: one that cannot change refuses the command.
        var seenChanged = false
        if id == "project", let projectNotice {
            let problem = projectProblem.withLock { $0 }, seen = projectSeen.withLock { $0 }
            if let text = on ? problem : (problem == nil ? seen : nil) {
                do { try ProjectVersions.markNoticeSeen(on, file: projectNotice, text: text) } catch {
                    throw CommandError("failed", "the project notice \(projectNotice.lastPathComponent) could not be \(on ? "removed" : "written"): \(error)")
                }
                projectProblem.withLock { $0 = on ? nil : text }
                projectSeen.withLock { $0 = on ? text : nil }
                seenChanged = true
            }
        }
        let blocking = readiness.withLock { ledger in
            ledger.acknowledge(id, on)
            return ledger.items.filter(\.blocks).map(\.id)
        }
        if seenChanged, store != nil { runReadiness() }  // the item turns green (or red again) without Run checks
        if showMode.isOn {
            let metadata: Logger.Metadata = ["item": "\(id)", "blocking": "\(blocking.isEmpty ? "none" : blocking.joined(separator: ", "))"]
            logger.warning(on ? "readiness acknowledged in show mode" : "readiness acknowledgement taken back in show mode", metadata: metadata)
        }
        publishReadiness()
    }

    private func publishReadiness() {
        store?.setLive(showLive(), at: JSONPointer(tokens: ["show"]))
    }

    /// `show.mode`. Leaving runs on the control queue. Entering (B200) is called off it, by the command's `prepare` or on
    /// `showModeQueue`: one entry at a time, the checks with the control queue free, the decision on it; refused with the
    /// blocking item ids. A leave from another client or source that arrives during an entry wins: the entry answers nil
    /// without entering, as if it had entered and been left (a refusal still answers as one). A leave from the same
    /// connection, or an OSC/MIDI 0 behind its 1, comes after the entry (serial queues), as before.
    func setShowMode(_ on: Bool) -> [String]? {
        if !on {
            showLeaves.add(1, ordering: .relaxed)
            if showMode.isOn { readiness.withLock { $0.leaveShow() } }  // B163: an acknowledgement holds for one show
            showMode.leave()
            publishReadiness()
            return nil
        }
        let arrived = showLeaves.load(ordering: .relaxed)
        if let store { dispatchPrecondition(condition: .notOnQueue(store.queue)) }
        return showEntryQueue.sync {
            if showLeaves.load(ordering: .relaxed) != arrived { return nil }  // left while this one waited
            // already on: a console that repeats /fanous/show/mode 1 must not run the entry checks again, which drop an
            // acknowledgement on a pass as if show mode were off
            if showMode.isOn { return nil }
            showMode.retryFailedWrite()  // B188: as a readiness run does, before the context reads the failure
            if librarySwitches.load(ordering: .relaxed) > 0 { return ["libraryRootChanging"] }  // B51: a moment, not a readiness item
            let switches = librarySwitchesStarted.load(ordering: .relaxed)
            // decided on this run's items as the acknowledgements are when it lands (a run on the readiness queue may
            // have stored meanwhile); show mode is still off here (only an entry enters, and this is the only one), so an
            // item that passes now drops its acknowledgement: it needs none to enter
            var context = readinessContext()
            context.takesLateVolumeAnswer = false  // B231: the gate passes on the library volume's answer now, not an earlier one
            let blocking = checkReadiness(context, entering: true).filter(\.blocks).map(\.id)
            // on the control queue, where a library root change starts (B51) and a leave counts; a switch that started
            // during the checks refuses even when it has ended: they ran against the old root
            let decide = { [self] () -> [String]? in
                if librarySwitches.load(ordering: .relaxed) > 0 || librarySwitchesStarted.load(ordering: .relaxed) != switches {
                    return ["libraryRootChanging"]
                }
                if !blocking.isEmpty { return blocking }
                if showLeaves.load(ordering: .relaxed) != arrived || showMode.isOn { return nil }
                showMode.enter()
                return nil
            }
            return store.map { $0.queue.sync(execute: decide) } ?? decide()  // no store: a test's engine that never started
        }
    }

    /// Show mode's preview side (DESIGN.md §14, B42): live thumbnails at 1 fps, preview encoders capped.
    static func showModePreview(_ preview: PreviewHub, _ on: Bool) {
        preview.thumbnails?.showMode.store(on, ordering: .relaxed)
        preview.capEncoders(on)
    }

    /// Show mode on: the bound outputs' desired modes (first output per display wins); off: the previous modes back.
    /// Runs after every rebind, on unlock and wake too, so a replugged display gets its mode again. The switcher works
    /// on its own queue and refreshes the notes when done (`modeSwitched`).
    @MainActor private func syncDisplayModes() {
        guard let coordinator, let modeSwitcher else { return }
        let displays = coordinator.connectedDisplays
        let resolved = DisplayModeMatching.resolve(coordinator.outputs)
        let conflicts = resolved.conflicts.mapValues(\.id)
        if conflicts != lastModeConflicts {
            lastModeConflicts = conflicts
            for (loser, winner) in resolved.conflicts.sorted(by: { $0.key < $1.key }) {
                logger.warning("display mode conflict: the first output with a mode wins", metadata: ["output": "\(loser)", "winner": "\(winner.name)"])
            }
        }
        if showMode.isOn {
            modeSwitcher.apply(displays.compactMap { d in resolved.wanted[d.uuid].map { (display: d, mode: $0) } }, connected: displays)
        } else {
            modeSwitcher.restore(connected: displays)
        }
        refreshModeChecks(displays: displays)
        if readinessOnNextSync {
            readinessOnNextSync = false
            runReadiness()
        }
    }

    /// The status-line notes and readiness issues of every bound output's display mode.
    @MainActor private func refreshModeChecks(displays: [DisplayInfo]) {
        guard let coordinator, let modeSwitcher else { return }
        let outputs = coordinator.outputs, show = showMode.isOn, failures = modeSwitcher.failures
        let resolved = DisplayModeMatching.resolve(outputs)
        let fps = render?.compositor.fps ?? 60
        var checks: [Int: DisplayModeMatching.Check] = [:]
        for output in outputs {
            guard let display = displays.first(where: { $0.uuid == output.display?.uuid }) else { continue }
            checks[output.id] = DisplayModeMatching.check(
                output, resolved: resolved, current: display.mode, available: display.modes, showMode: show, fps: fps, failure: failures[display.uuid])
        }
        modeChecks.withLock { $0 = checks }
        mirroredOutputs.withLock { $0 = Self.mirrored(outputs, displays: displays) }
    }

    /// "Output 2: LG HDR 4K" for every output bound to a display in a mirror set (B42), by output id.
    static func mirrored(_ outputs: [OutputConfig], displays: [DisplayInfo]) -> [String] {
        outputs.sorted { $0.id < $1.id }.compactMap { output in
            displays.first { $0.uuid == output.display?.uuid && $0.mirrored }.map { "Output \(output.id): \($0.name)" }
        }
    }

    /// Switcher queue: an apply or restore finished. Fresh modes from CG (the reconfiguration rebind comes later),
    /// and in show mode the readiness item at once instead of at the next 30 s run.
    private func modeSwitched() {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.refreshModeChecks(displays: DisplayManager.current())
                if self.showMode.isOn { self.runReadiness() }
            }
        }
    }

    /// Locked screen: CG refuses display configuration, so modes wait for the unlock (or wake) and are synced then.
    @MainActor private func observeUnlock() {
        let sync: @Sendable (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.syncDisplayModes() } }
        }
        unlockObservers = [
            DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: nil, using: sync),
            NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: nil, using: sync),
        ]
    }

    func startReadinessTimer() {  // internal for the B357 test
        let timer = DispatchSource.repeating(every: 30, on: feedQueue) { [weak self] in
            self?.runReadiness()
            self?.showMode.touch()  // a long show still resumes after a crash or power loss (ShowModeState.maxAge)
        }
        readinessTimer.withLock { running in
            running?.cancel()
            running = timer
        }
    }

    func stopReadinessTimer() {
        readinessTimer.withLock { running in
            running?.cancel()
            running = nil
        }
    }

    /// After a canvas switch (B31): previews at the new aspect and rate, caps for new clients, display-mode checks.
    /// Layers and slices on a canvas that does not render: a switch deferred in show mode (undo, redo, load) or one that
    /// failed. Layers draw into canvas 1 meanwhile; a slice on a canvas the project has shows canvas 1, a slice on a
    /// canvas the project does not have stays black (the coordinator logs it).
    static func effectiveCanvasUse(layers: [Int], outputs: [OutputConfig], rendering: Set<Int>, project: Set<Int>) -> (layers: [Int], outputs: [OutputConfig]) {
        let mappedLayers = layers.map { rendering.contains($0) ? $0 : 1 }
        var mappedOutputs = outputs
        for o in mappedOutputs.indices { mappedOutputs[o].moveSlicesToCanvas1 { !rendering.contains($0) && project.contains($0) } }
        return (mappedLayers, mappedOutputs)
    }

    private func effectiveCanvasUse() -> (layers: [Int], outputs: [OutputConfig], clockMaster: Int?) {
        let use = canvasUse.withLock { $0 }
        let rendering = Set(canvasSwitch?.rendered.canvases.map(\.id) ?? [1])
        let mapped = Self.effectiveCanvasUse(layers: use.layers, outputs: use.outputs, rendering: rendering, project: use.canvases)
        return (mapped.layers, mapped.outputs, use.clockMaster)
    }

    /// The project's layer and slice assignment against the canvases that render now: after a project change and
    /// after every canvas switch. Output and layer previews follow.
    @MainActor private func applyCanvasUse(rebuildLayerPreviews: Bool = false) {
        let use = effectiveCanvasUse()
        if let render, use.layers != render.compositor.layerCanvas { render.compositor.layerCanvas = use.layers }
        coordinator?.apply(outputs: use.outputs, clockMaster: use.clockMaster)
        guard let preview = stateServer?.preview else { return }
        if rebuildLayerPreviews && preview.targets.contains(where: { $0.hasPrefix("layer:") }) || preview.shapeChanged {
            // layer:<n> previews take the aspect of their layer's canvas, output:<id> previews their output's (B32)
            do { try preview.rebuild() } catch { logger.error("preview rebuild failed", metadata: ["error": "\(error)"]) }
        } else if preview.targets.contains(where: { $0.hasPrefix("output:") }), let configure = preview.configure {
            // output previews follow their output, through `configure`'s one compiler, so its cache keeps what did not change
            preview.refreshOutputs { target, streamer in target.hasPrefix("output:") && configure(target, streamer) }
        }
    }

    @MainActor private func canvasSwitched(to layout: ProjectDocument.CanvasLayout) {
        let sizes = layout.canvases.map { "\($0.id): \($0.width)×\($0.height)" }.joined(separator: ", ")
        logger.info("canvases changed", metadata: ["canvases": "\(sizes)", "fps": "\(layout.fps)"])
        // previews first: `applyCanvasUse` then finds their shapes current and does not rebuild them a second time
        do { try stateServer?.preview?.rebuild() } catch { logger.error("preview rebuild failed", metadata: ["error": "\(error)"]) }
        applyCanvasUse()  // layers and slices waiting for a canvas that now renders
        stateServer?.setCaps(fps: layout.fps)
        syncDisplayModes()
    }

    /// A canvas switch failed: the old canvases still render, so they go back into the project (no history entry).
    @MainActor private func canvasSwitchFailed(keeping rendered: ProjectDocument.CanvasLayout, error: any Error) {
        logger.error("canvas change failed; the previous canvases keep running", metadata: ["error": "\(error)"])
        guard let store else { return }
        var project = store.project
        guard (try? ProjectDocument.setCanvasLayout(rendered, in: &project)) != nil else { return }
        // what was put on a canvas that could not be made goes back to canvas 1, as canvas.remove does
        try? ProjectDocument.moveToCanvas1(keeping: Set(rendered.canvases.map(\.id)), in: &project)
        for key in ["canvases", "layerCanvas", "outputs", "walls"] {
            if let value = project[key], value != store.project[key], let pointer = try? JSONPointer("/" + key) { store.correct(value, at: pointer) }
        }
    }

    /// Canvas id per layer index for the compositor (`/layerCanvas`, canvas 1 when unset).
    static func layerCanvas(project: JSONValue, layers: Int) -> [Int] {
        let assigned = ProjectDocument.layerCanvases(from: project)
        return (0..<layers).map { assigned[$0 + 1] ?? 1 }
    }

    /// Canvas at start (B31): a `--scene` file wins (development, bench), then the project's first canvas, then
    /// 1920×1080 at 60. A hand-edited project canvas that `canvas.set` would refuse falls back to the default.
    static func startCanvas(project: JSONValue?, scene: SceneConfig?) -> ProjectDocument.CanvasFormat {
        if let scene { return (scene.canvasWidth, scene.canvasHeight, scene.fps) }
        guard let canvas = project.map(ProjectDocument.canvases(from:))?.first else { return ProjectDocument.defaultCanvas }
        return (try? ProjectDocument.validated((canvas.width, canvas.height, canvas.fps))) ?? ProjectDocument.defaultCanvas
    }

    /// The scene without a `--scene` file (the bundled agent): the start canvas, layers and policy, media from the library.
    static func defaultScene(canvas: ProjectDocument.CanvasFormat, layerCount: Int, policy: SourcePolicy, library: URL) -> SceneConfig {
        var scene = SceneConfig()
        scene.canvasWidth = canvas.width
        scene.canvasHeight = canvas.height
        scene.fps = canvas.fps
        scene.layerCount = layerCount
        scene.policy = policy
        scene.library = library.path
        return scene
    }

    /// The universe settings the engine runs; entries it skips are logged once, when the set of skipped entries changes
    /// (load, a hand edit), not on every project change.
    private func checkedUniverseSettings(from document: JSONValue) -> [UniverseID: UniverseSettings] {
        let (settings, issues) = ProjectDocument.universeEntries(from: document)
        if issues != lastUniverseIssues {
            lastUniverseIssues = issues
            for issue in issues { logger.warning("universe setting ignored", metadata: ["entry": "\(issue)"]) }
        }
        return settings
    }

    /// The patch and the fixtures that exist (DESIGN.md §6.6) go to the DMX store when either changed: a layer or output
    /// added without an address changes the fixtures, not the patch, and an unparseable patch keeps the running one.
    /// Returns whether they went.
    static func applyPatch(of document: JSONValue, outputs: [OutputConfig], to dmx: DMXStore, lastFixtures: inout Set<FixtureRef>) -> Bool {
        let fixtures = ProjectDocument.fixtures(from: document, outputs: outputs)
        let running = dmx.currentPatch
        let patch = ProjectDocument.effectivePatch(from: document) ?? running
        guard patch != running || fixtures != lastFixtures else { return false }
        lastFixtures = fixtures
        dmx.setPatch(patch, fixtures: fixtures)
        return true
    }

    /// Control queue: re-applies the patch when it changed and schedules the autosave (2 s after the last change, at most
    /// `autosaveLimit` after the first unsaved one).
    /// Internal: a test starts a library root switch with it (B200).
    func projectChanged(_ document: JSONValue) {
        oscFacts(from: document)
        if document["showLock"]?.bool == true { endLeases() }
        // patch and per-universe settings (B28): applied on the DMX queue; sACN groups follow both
        let universeSettings = checkedUniverseSettings(from: document)
        let outputs = ProjectDocument.outputs(from: document)  // once per change: a mapping drag is a change per step
        if let dmx {
            var changed = Self.applyPatch(of: document, outputs: outputs, to: dmx, lastFixtures: &lastFixtures)
            if universeSettings != lastUniverseSettings {
                lastUniverseSettings = universeSettings
                dmx.setUniverseSettings(universeSettings)
                changed = true
            }
            if changed { sacn?.update(groups: UniverseSettings.wire(dmx.currentPatch.universes, over: .sacn, settings: universeSettings)) }
        }
        // the source policy applies to every fixture; the store gives it to the fixtures a later `setPatch` adds
        if let dmx, let raw = document["policy"]?.string, let policy = SourcePolicy(rawValue: raw), policy != lastPolicy {
            lastPolicy = policy
            dmx.setPolicy(policy)
        }
        // library root (project.set, undo, redo): switched at once on the library queue (B51)
        if let raw = document["library"]?["root"]?.string {
            let root = URL(fileURLWithPath: raw).path
            let previous = libraryRootInProject.withLock { old in
                defer { old = root }
                return old
            }
            if root != previous, !stopping.load(ordering: .relaxed) {
                // here on the control queue, like show.mode's decision: from now on show mode and new ingest jobs are refused
                librarySwitches.wrappingAdd(1, ordering: .relaxed)
                librarySwitchesStarted.wrappingAdd(1, ordering: .relaxed)
                ingestAPI?.holdEnqueue("the library root is changing; try again in a moment")
                libraryQueue.async { [self] in
                    switchLibrary(to: root)
                    ingestAPI?.releaseEnqueue()
                    librarySwitches.wrappingSubtract(1, ordering: .relaxed)
                }
            }
        }
        // B346: a loaded or reverted project's cues without ids get them once; the runner gets the list with the ids the
        // correction below writes, so the correction's own change finds the same list and replaces nothing
        let cuesWithIDs = ShowCommands.assigningCueIDs(document)
        let cueList = ShowCommands.cueList(from: cuesWithIDs ?? document)
        if cueList != lastCues {
            lastCues = cueList
            cues?.replace(list: cueList)
        }
        let timecodeSettings = ShowCommands.timecodeSettings(from: document)
        if timecodeSettings != lastTimecodeSettings { applyTimecodeSettings(timecodeSettings) }
        if let fixed = MIDISettings.assigningIDs(document), let map = fixed["midi"]?["map"], let store {
            // a loaded or replaced project with hand-written entries; not from this queue (correct syncs on it).
            // ponytail: replaces the whole map, so a map edit landing in between is lost; ids then come on the next change
            DispatchQueue.global(qos: .utility).async { store.correct(map, at: "/midi/map") }
        }
        if let cues = cuesWithIDs?["cues"], let store {
            // B346: the same for cues; ponytail: replaces the whole list, as above for the map
            DispatchQueue.global(qos: .utility).async { store.correct(cues, at: "/cues") }
        }
        // the Syphon, capture and display numbering (B69, B73): a forget, undo, a loaded project; the live feed writes the catalogs back
        for catalog in liveCatalogs {
            let numbers = document[catalog.kind.rawValue] ?? [:]
            if liveInProject.withLock({ applied in
                defer { applied[catalog.kind] = numbers }
                return applied[catalog.kind] != numbers
            }) {
                catalog.adopt(ProjectDocument.liveNumbers(catalog.kind, from: document))
            }
        }
        let midiSettings = MIDISettings.from(project: document)
        if midiSettings != lastMIDISettings {
            lastMIDISettings = midiSettings
            midi?.apply(midiSettings)
        }
        // canvases, sizes or rate (canvas.add/remove/set, undo/redo, project load): applied unless show mode is on
        if let c = ProjectDocument.canvases(from: document).first, (try? ProjectDocument.validated((c.width, c.height, c.fps))) != nil {
            canvasSwitch?.request(ProjectDocument.layout(from: document))
        }
        // layer → canvas (layer.set) and slices: applied against the canvases that render (main actor)
        let layerCount = min(max(0, document["layerCount"]?.int ?? ProjectDocument.defaultLayerCount), ParameterSnapshotSlot.maxLayers)
        projectLayerCount.store(layerCount, ordering: .relaxed)
        let layers = Self.layerCanvas(project: document, layers: layerCount)
        let clockMaster = ProjectDocument.canvases(from: document).first?.clockMaster
        let projectCanvases = Set(ProjectDocument.canvases(from: document).map(\.id))
        let use = CanvasUse(outputs: outputs, clockMaster: clockMaster, layers: layers, canvases: projectCanvases)
        let previous = canvasUse.withLock { old in
            defer { old = use }
            return old
        }
        if use != previous {
            let layersChanged = layers != previous.layers
            // never from here: rebuilding previews reads the project (this queue); the main actor may
            Task { @MainActor in self.applyCanvasUse(rebuildLayerPreviews: layersChanged) }
        }
        autosave?.cancel()
        guard let projectFile else { return }  // never started: no file to write (B240)
        let showLock = document["showLock"]?.bool ?? false
        let now = uptime()
        let since = unsavedProject.withLock { unsaved in
            let since = unsaved?.since ?? now
            unsaved = (document, showLock, projectFile, since)
            return since
        }
        let work = DispatchWorkItem { [weak self] in self?.saveUnsavedProject() }
        autosave = work
        // 2 s after the last change, but no later than `autosaveLimit` after the first unsaved one, so a stream of changes
        // (a held fader, a mapping drag) is saved too (B322)
        let delay = min(2, since + autosaveLimit - now)
        // a crash must not unlock a locked show: a lock change is written now, on the same serial queue as the
        // debounced saves, so an older document cannot land after it
        if showLock != savedShowLock.withLock({ $0 }) || delay <= 0 {
            feedQueue.async(execute: work)
        } else {
            feedQueue.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Feed queue: writes the project document no save has written yet, if there is one (B243).
    private func saveUnsavedProject() {
        guard let (document, showLock, file, _) = unsavedProject.withLock({ unsaved in
            defer { unsaved = nil }
            return unsaved
        }) else { return }
        do {
            try saveProject(document, to: file)
            savedShowLock.withLock { $0 = showLock }
            if saveFailureLogged != nil {
                saveFailureLogged = nil
                logger.warning("autosave works again")  // ends "autosave failed": show mode writes warnings only (B42)
            }
        } catch {
            let now = uptime()
            if let logged = saveFailureLogged, now - logged.at < 60 {
                saveFailureLogged = (logged.at, logged.since + 1)
            } else {
                // the first failure, then once a minute with the failed saves since the line before
                logger.error("autosave failed", metadata: ["error": "\(error)", "failedSince": "\(saveFailureLogged.map { $0.since + 1 } ?? 1)"])
                saveFailureLogged = (now, 0)
            }
            // B322: kept for a retry unless a newer change came in meanwhile (its own save writes that one); its limit
            // counts from now, so a full disk is tried every `autosaveLimit`, not at every change
            let kept = unsavedProject.withLock { unsaved in
                guard unsaved == nil else { return false }
                unsaved = (document, showLock, file, now)
                return true
            }
            if kept, !saveRetryQueued {
                saveRetryQueued = true
                feedQueue.asyncAfter(deadline: .now() + autosaveLimit) { [weak self] in
                    self?.saveRetryQueued = false
                    self?.saveUnsavedProject()
                }
            }
        }
    }

    /// The project save, its failure kept for readiness item `home` until a save works (B188).
    private func saveProject(_ document: JSONValue, to file: URL) throws {
        do {
            try ProjectDocument.save(document, to: file)
            projectSaveFailure.withLock { $0 = nil }
        } catch {
            projectSaveFailure.withLock { $0 = error.clientText }
            throw error
        }
    }

    /// B243: writes the change the 2 s autosave has not written yet now, after any save in flight; the debounced save
    /// then finds nothing left to write. `stop()` calls it last.
    func flushProjectSave() { feedQueue.sync { saveUnsavedProject() } }

    /// Why the library root cannot change to `root` now (B51). Show lock is the store's (project.set is refused).
    /// Ingest jobs hold absolute paths into the old root, so the change waits until none is queued or running.
    private func libraryRootRefusal(_ root: String) -> CommandError? {
        Self.libraryRootRefusal(root, showMode: showMode.isOn, ingestBusy: ingest?.jobs.contains { !$0.state.isFinished } ?? false)
    }

    static func libraryRootRefusal(_ root: String, showMode: Bool, ingestBusy: Bool) -> CommandError? {
        if showMode { return CommandError("showMode", "the library root cannot change in show mode; leave show mode first") }
        if ingestBusy {
            return CommandError("ingestBusy", "the library root cannot change while ingest jobs are queued or running; let them finish or cancel them")
        }
        return LibraryIndex.rootProblem(root).map { CommandError.invalidArgs($0) }
    }

    /// Library queue, with show mode and ingest enqueues held: a new index on `root` (B51). It is built and scanned
    /// first, the conditions are checked again, then it replaces the old one and every layer opens its folder/file
    /// again from it (a file the new root lacks shows "missing" until a probe makes it playable; outputs keep
    /// running). The old index stops last (FSEvents released, probe thread joined). A change that cannot apply (undo
    /// or redo in show mode or during ingest, a folder that went away) is put back to the root that runs.
    private func switchLibrary(to root: String) {
        guard !stopping.load(ordering: .relaxed), let old = library, old.root.path != root else { return }
        if let refusal = libraryRootRefusal(root) { return libraryRootPutBack(old.root.path, refused: root, refusal) }
        let next = old.replacement(root: URL(fileURLWithPath: root))
        // a job queued just before the hold, a folder gone during the scan, or the engine stopping
        if stopping.load(ordering: .relaxed) || libraryRootRefusal(root) != nil {
            next.stop()
            old.keep()  // `replacement` retired it (B328): it stays the library, so it writes its cache again
            if let refusal = libraryRootRefusal(root) { libraryRootPutBack(old.root.path, refused: root, refusal) }
            return
        }
        libraryBox.withLock { $0 = next }
        render?.loader.changed(.library)
        imageMaskFilesChanged()  // the new root's scan changed the library before it was the engine's
        old.stop()
        logger.info("library root changed", metadata: ["from": "\(old.root.path)", "to": "\(root)"])
    }

    private func libraryRootPutBack(_ running: String, refused root: String, _ refusal: CommandError) {
        logger.warning("library root not changed", metadata: ["root": "\(root)", "reason": "\(refusal.message)"])
        let pointer: JSONPointer = "/library/root"
        libraryRootInProject.withLock { $0 = running }  // the correction below is not a change to apply
        store?.correct(.string(running), at: pointer)
    }

    /// Live document at 10 Hz and the DMX monitor stream at 20 Hz, both off the render and DMX threads.
    private func startFeeds() {
        feedQueue.async { [self] in _ = currentHostFacts() }  // the slow first lookup runs now, not at the first join
        liveTimer = DispatchSource.repeating(every: 0.1, on: feedQueue) { [weak self] in self?.publishLive() }
    }

    /// The DMX monitor stream (20 Hz) only runs while a client has a DMX subscription.
    private func setDMXStream(active: Bool) {
        feedQueue.async { [self] in
            if active, dmxTimer == nil {
                dmxTimer = DispatchSource.repeating(every: 0.05, on: feedQueue) { [weak self] in self?.streamDMX() }
            } else if !active, let timer = dmxTimer {
                timer.cancel()
                dmxTimer = nil
            }
        }
    }

    /// CoreAudio/CoreMIDI/getifaddrs lookups are slow and rarely change: refreshed every 5 s off the feed queue, the
    /// CoreAudio list only after CoreAudio said a device came or went (B133: that lookup took 0.5–2.2 s now and
    /// then). The first CoreAudio/CoreMIDI call of a process can take seconds (a CI virtual machine took over 5 s);
    /// the live document goes out with the last known facts (none at start) and carries the fresh ones on the next
    /// tick.
    private struct HostFacts {
        var at: CFTimeInterval = 0
        var midiSources: [String] = []
        var audioInputs: [LTCInput.Device] = []
        var audioOutputs: [AudioMixer.OutputDevice] = []
        var addresses: [String] = []
        var interfaces: [NetworkInterface] = []
    }
    private let hostFacts = Mutex<HostFacts>(HostFacts())
    private var hostFactsRefreshing = false  // feed queue only
    private var hostFactsLookups = 0  // feed queue only; the first lookup of a process is expected to be slow
    /// True until the next refresh reads the CoreAudio device list: at start, and whenever the listener fires.
    private let audioDevicesChanged = Atomic<Bool>(true)
    /// False when CoreAudio refused the listener: the list is then read every refresh, as before.
    private let audioListening = Atomic<Bool>(false)
    /// With the first lookup, off the feed queue: the HAL's start (seconds on a CI virtual machine) stays off the start
    /// path. ponytail: never removed; a deallocated engine's listener is a no-op (weak self), and the block's identity
    /// across the Swift/ObjC bridge is nothing to hand `AudioObjectRemovePropertyListenerBlock`.
    private func listenForAudioDevices() {
        var statuses: [OSStatus] = []
        // the device list, and the default input (the Inputs screen marks it, B137)
        for var address in [LTCInput.devicesAddress, LTCInput.defaultInputAddress, AudioMixer.defaultOutputAddress] {
            statuses.append(
                AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, nil) { [weak self] _, _ in
                    self?.audioDevicesChanged.store(true, ordering: .relaxed)
                    self?.render?.mixer?.devicesChanged()  // a chosen output that came back while a layer plays (B4)
                    // with LTC in use the list is read off the HAL's thread (B133: it can take a second); B280's reopen follows it
                    guard self?.ltcInUse.load(ordering: .relaxed) == true else { return }
                    DispatchQueue.global(qos: .utility).async { [weak self] in self?.reopenLTCIfDeviceReturned(LTCInput.inputDevices()) }
                })
        }
        audioListening.store(statuses.allSatisfy { $0 == noErr }, ordering: .relaxed)
    }
    private func currentHostFacts() -> HostFacts {
        let facts = hostFacts.withLock { $0 }
        if CACurrentMediaTime() - facts.at >= 5, !hostFactsRefreshing {
            hostFactsRefreshing = true
            hostFactsLookups += 1
            let first = hostFactsLookups == 1
            DispatchQueue.global(qos: .utility).async { [self] in
                var seconds: [String: Double] = [:]
                func timed<T>(_ what: String, _ lookup: () -> T) -> T {
                    let started = CACurrentMediaTime()
                    let value = lookup()
                    seconds[what] = CACurrentMediaTime() - started
                    return value
                }
                if first { listenForAudioDevices() }
                let midi = timed("midi", MTCInput.sources)
                let reread = audioDevicesChanged.exchange(false, ordering: .relaxed) || !audioListening.load(ordering: .relaxed)
                let audio = reread ? timed("audio", LTCInput.inputDevices) : facts.audioInputs
                let outputs = reread ? timed("audioOutputs", AudioMixer.outputDevices) : facts.audioOutputs
                if audio.isEmpty || outputs.isEmpty { audioDevicesChanged.store(true, ordering: .relaxed) }  // an empty answer (a HAL error, or no device yet) is asked again
                let addresses = timed("addresses") { SystemInfo.ipv4Addresses }
                let interfaces = timed("interfaces") { SystemInfo.ipv4Interfaces }
                let metadata: Logger.Metadata = seconds.mapValues { "\(String(format: "%.2f", $0)) s" }
                if first { logger.info("host lookups", metadata: metadata) } else if seconds.values.reduce(0, +) > 0.5 { logger.warning("host lookups slow", metadata: metadata) }
                hostFacts.withLock { $0 = HostFacts(at: CACurrentMediaTime(), midiSources: midi, audioInputs: audio, audioOutputs: outputs, addresses: addresses, interfaces: interfaces) }
                feedQueue.async { self.hostFactsRefreshing = false }
            }
        }
        return facts
    }

    /// `live.metrics`: the 1-second summary, milliseconds to two decimals. `staleFrames` (B384) is the movie pictures
    /// queued with a frame other than their clock's in that second (B371).
    static func liveMetrics(_ summary: MetricsSummary) -> JSONValue {
        func ms(_ v: Double) -> JSONValue { .number((v * 100).rounded() / 100) }
        return [
            "frames": .number(Double(summary.frames)), "missed": .number(Double(summary.missed)), "late": .number(Double(summary.late)),
            "textureMisses": .number(Double(summary.textureMisses)), "staleFrames": .number(Double(summary.staleFrames)), "idle": .number(Double(summary.idle)),
            "cpuP50": ms(summary.cpuP50), "cpuP99": ms(summary.cpuP99), "gpuP50": ms(summary.gpuP50), "gpuP99": ms(summary.gpuP99), "dmxP99": ms(summary.dmxP99),
        ]
    }

    /// B334, on the feed queue once a second while show mode is on and once at its enter, never on the DMX queue or a
    /// render thread: the UI, OSC and MIDI values and each layer's playback position for the show-state file, written only
    /// when they changed. A crash loses at most the last second.
    private func sampleRestoreState() {
        dispatchPrecondition(condition: .onQueue(feedQueue))
        guard let dmx, showMode.isOn else { return }
        showMode.setRestore(values: ShowModeState.encode(values: dmx.internalValues()), positions: Self.positions(of: projectLayers))
    }

    /// B334: a position saved before the restart still waits for its layer's first hand-off; or the movie on air, by the
    /// number and length the loader handed over and the frame the compositor showed last. ponytail: in the few ticks
    /// before a new file's swap that pairs it with the old file's frame; a crash in the second after resumes the new file
    /// there. A key on `shownFrame` if that ever matters.
    static func positions(of layers: some Sequence<RenderLayer>) -> [String: [String: Int]] {
        var positions: [String: [String: Int]] = [:]
        for layer in layers {
            let status = layer.mediaStatus.withLock { $0 }
            let resume = LayerResume(packed: layer.resume.load(ordering: .acquiring))
                ?? (status.kind == "movie" ? LayerResume(key: MediaKey(folder: status.folder, file: status.file), frames: status.frames, frame: layer.currentFrame) : nil)
            positions["\(layer.index + 1)"] = resume?.entry
        }
        return positions
    }

    /// B334: how long a saved position waits for its layer's first hand-off, in `publishLive` ticks (10 Hz): Art-Net's
    /// 4 s resend and the file's open with margin. After it a file cued later starts at its in point, and the position
    /// leaves the file at the next sample.
    static let resumeWaitTicks = 150

    /// Drops every position still waiting (`resumeWaitTicks` after the start).
    static func dropPendingResumes(_ layers: some Sequence<RenderLayer>) {
        for layer in layers { layer.resume.store(0, ordering: .releasing) }
    }

    /// `force`: also while no client is connected (`StateStore.refreshLive`, B377).
    private func publishLive(force: Bool = false) {
        guard let dmx, let store, let auth, let ingest, let library else { return }
        // before the client check: a headless show driven by a console records its Syphon numbers too (B69)
        for catalog in liveCatalogs {
            Self.recordLiveNumbers(catalog, into: store, applied: liveInProject.withLock { $0[catalog.kind] } ?? [:])
        }
        // the timer's ticks only: a welcome's forced publish (B377) is not one
        if !force {
            liveTicks += 1
            if liveTicks == Self.resumeWaitTicks { Self.dropPendingResumes(render?.layers ?? []) }
            if liveTicks % 10 == 0 { sampleRestoreState() }
        }
        // nobody to tell; a client that connects first refreshes it for its welcome (`StateStore.refreshLive`)
        guard force || store.clientCount > 0 else { return }
        let facts = currentHostFacts()
        let summary = metrics.summary(seconds: 1, now: CACurrentMediaTime())
        let snapshot = library.snapshot
        let modeNotes = modeChecks.withLock { $0 }.compactMapValues(\.note)
        // per output: keystone active (not the identity) and invalid (the console's quad was refused), and Raw, from the DMX side's copy
        var keystones: [(active: Bool, invalid: Bool, raw: Bool)] = []
        // and the mapping preset it is asked to show (§9.10 item 3): Compare's or Output ch 6's, 0 = as edited, with the morph into it
        var presets: [(number: Int, compare: Bool, morph: PresetMorph)] = []
        keystones.reserveCapacity(ParameterSnapshotSlot.maxOutputs)
        presets.reserveCapacity(ParameterSnapshotSlot.maxOutputs)
        dmx.snapshots.withLatest { slot in
            // Raw bypasses the keystone (OutputPass.draw), so it is not active there
            for i in slot.keystones.indices {
                let raw = i < slot.outputs.count && slot.outputs[i].raw
                keystones.append((slot.keystones[i] != matrix_identity_float3x3 && !raw, slot.keystoneInvalid[i], raw))
                presets.append((Int(slot.presets[i]), slot.presetCompare[i], slot.morphs[i]))
            }
        }
        let configs = canvasUse.withLock { $0.outputs }
        let now = DMXStore.now
        let overlay = coordinator?.editOverlay, patterns = coordinator?.patterns
        let live: JSONValue = [
            "canvas": canvasSwitch?.live ?? .null,
            "engine": [
                "version": .string(FanousVersion.string), "chip": .string(SystemInfo.chipName),
                "uptimeSeconds": .number(Date().timeIntervalSince(startedAt).rounded()), "rendering": .bool(render != nil),
            ],
            "metrics": Self.liveMetrics(summary),
            "dmx": dmx.snapshot().json,
            "ingest": (try? JSONValue(encoding: ingest.jobs)) ?? [],
            "library": [
                "root": .string(snapshot.root), "rootExists": .bool(snapshot.rootExists), "folders": .number(Double(snapshot.folders.count)),
                "fileCount": .number(Double(snapshot.fileCount)), "invalidCount": .number(Double(snapshot.invalidCount)),
                "scannedAt": .number(snapshot.scannedAt),
            ],
            "layers": .array(
                projectLayers.map { layer in
                    let s = layer.mediaStatus.withLock { $0 }
                    return [
                        "index": .number(Double(layer.index + 1)), "folder": .number(Double(s.folder)), "file": .number(Double(s.file)),
                        "name": s.name.map { .string($0) } ?? .null, "kind": .string(s.kind), "codec": .string(s.codec),
                        "width": .number(Double(s.width)), "height": .number(Double(s.height)), "fps": .number(s.fps),
                        "frames": .number(Double(s.frames)), "frame": .number(Double(layer.currentFrame)), "error": s.error.map { .string($0) } ?? .null,
                        "warning": s.warning.map { .string($0) } ?? .null,
                        "pixelAspect": s.pixelAspect.map { .number($0) } ?? .null,
                        "sync": syncLive(layer.syncStatus.withLock { $0 }),
                        "capture": s.capture.map { c in
                            [
                                "frames": .number(Double(c.frames)), "dropped": .number(Double(c.dropped)), "outOfBuffers": .number(Double(c.outOfBuffers)),
                                "unusable": .number(Double(c.unusable)),
                            ]
                        } ?? .null,
                    ]
                }),
            "clients": ["count": .number(Double(store.clientCount)), "lagging": .number(Double(store.laggingClients))],
            "displays": .array(
                displays.withLock { $0 }.map { d in
                    [
                        "uuid": .string(d.uuid), "name": .string(d.name), "width": .number(Double(d.pixelWidth)), "height": .number(Double(d.pixelHeight)),
                        "hz": .number(d.hz), "main": .bool(d.isMain), "builtin": .bool(d.isBuiltin),
                        "modes": .array(d.modes.prefix(64).map { ["width": .number(Double($0.width)), "height": .number(Double($0.height)), "hz": .number($0.hz)] }),
                    ]
                }),
            "outputs": .array(
                outputStatus.withLock { $0 }.map { s in
                    let preset = Self.presetLive(presets.indices.contains(s.id - 1) ? presets[s.id - 1] : (0, false, PresetMorph()), config: configs.first { $0.id == s.id }, at: now)
                    let raw = keystones.indices.contains(s.id - 1) && keystones[s.id - 1].raw
                    let leased = patterns?.pattern(s.id, at: now) ?? .off
                    return .object([
                        "id": .number(Double(s.id)), "state": .string(s.state.rawValue), "display": s.display.map { .string($0) } ?? .null,
                        "width": .number(Double(s.width)), "height": .number(Double(s.height)), "hz": .number(s.hz), "master": .bool(s.isMaster),
                        "modeNote": modeNotes[s.id].map { .string($0) } ?? .null,
                        "keystone": .bool(keystones.indices.contains(s.id - 1) && keystones[s.id - 1].active),
                        "keystoneInvalid": .bool(keystones.indices.contains(s.id - 1) && keystones[s.id - 1].invalid),
                        "overlay": Self.overlayLive(asked: overlay?.asked(s.id, at: now) ?? false, raw: raw, preset: preset),
                        "pattern": leased == .off ? .null : .number(Double(leased.rawValue)),  // `output.pattern`'s lease (B102)
                    ].merging(preset) { a, _ in a })
                }),
            "security": ["webUIOpen": .bool(auth.isOpen(.programmer))],
            "timecode": timecodeLive(),
            "cue": cueLive(),
            "show": showLive(),
            "system": systemLive(addresses: facts.addresses, interfaces: facts.interfaces),
            "osc": ["port": 8000, "recent": .array(dmx.recentOSC().map { ["at": .number($0.at), "command": .string($0.text)] }), "refused": refusedLive(), "midiSources": .array(facts.midiSources.map { .string($0) })],
            "audio": ["inputs": Self.audioInputsLive(facts.audioInputs), "outputs": Self.audioOutputsLive(facts.audioOutputs), "output": audioOutputLive(facts.audioOutputs)],
            "midi": midiLive(),
            "citp": citpLive(),
            "versions": versions?.live ?? .null,
            "sync": syncLive(),
            "watchdog": ["exitAfterSeconds": watchdogExitSeconds.map { .number($0) } ?? .null],
            "syphon": syphonLive(),
            "capture": captureLive(),
        ]
        store.updateLive(live)
    }

    /// `live.outputs` preset fields (§9.10 item 3): the preset shown (null: the edited mapping), where it is asked from
    /// (console or compare), a number the output does not have, or has broken (it keeps the edited mapping), and the morph
    /// into it while it runs at `now` (Output ch 7): `{ from, to, fade }` as drawn, so 0 = the edited mapping on either
    /// side for such a number too, and null when both sides draw the same. No progress: the live document is diffed every
    /// 100 ms, so it changes when a morph starts and ends.
    static func presetLive(_ asked: (number: Int, compare: Bool, morph: PresetMorph), config: OutputConfig?, at now: Double) -> [String: JSONValue] {
        func drawn(_ number: Int) -> Int {
            number > 0 && config?.preset(number).map { (try? ProjectDocument.validated($0)) != nil } == true ? number : 0
        }
        let (from, to) = (drawn(Int(asked.morph.from)), drawn(asked.number))
        let morph: JSONValue = asked.morph.running(at: now) && from != to
            ? ["from": .number(Double(from)), "to": .number(Double(to)), "fade": .number(asked.morph.fade)] : .null
        guard asked.number > 0 else { return ["preset": .null, "presetSource": .null, "presetMissing": .null, "morph": morph] }
        let number = JSONValue.number(Double(asked.number))
        let has = to != 0
        return [
            "preset": has ? number : .null, "presetSource": .string(asked.compare ? "compare" : "console"), "presetMissing": has ? .null : number,
            "morph": morph,
        ]
    }

    /// `live.outputs[].overlay` (§9.10 item 4): null while no edit overlay lease runs, else "shown", or why the output does
    /// not draw it: "preset" (a preset, or a morph, shows: the lines belong to the edited mapping) or "raw". From `presetLive`'s
    /// fields, so it says "shown" for a number the output lacks, which draws the edited mapping, as `OutputPass.draw` does.
    static func overlayLive(asked: Bool, raw: Bool, preset: [String: JSONValue]) -> JSONValue {
        guard asked else { return .null }
        if (preset["preset"] ?? .null) != .null || (preset["morph"] ?? .null) != .null { return "preset" }
        return raw ? "raw" : "shown"
    }

    /// The catalog's numbering written into the project when it differs from `applied` (`/syphon` or the kind's key as
    /// last applied: a new number, a rename): through `correct`, so no role, no history and also under show lock (B69).
    static func recordLiveNumbers(_ catalog: LiveCatalog, into store: StateStore, applied: JSONValue) {
        guard ProjectDocument.liveValue(catalog.entries) != applied else { return }
        // made on the store's queue: never a list from before a syphon.forget that landed meanwhile
        store.correct(at: JSONPointer(tokens: [catalog.kind.rawValue])) { ProjectDocument.liveValue(catalog.entries) }
    }

    /// `live.syphon` (B61, B69).
    private func syphonLive() -> JSONValue {
        guard let catalog = render?.syphonCatalog else { return ["servers": []] }
        let servers = catalog.entries
        return [
            "servers": .array(
                servers.map { s in
                    var entry: JSONValue = ["file": .number(Double(s.file)), "app": .string(s.source), "server": .string(s.name), "running": .bool(s.running)]
                    if s.gone { try? entry.set(true, at: "/gone") }
                    return entry
                }),
            "unnumbered": .array(catalog.unnumbered.map { .string($0) }),
        ]
    }

    /// The camera permission as `live.capture` and readiness name it; restricted reads as denied.
    static func permissionWord(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: "granted"
        case .notDetermined: "notDetermined"
        default: "denied"
        }
    }

    /// `live.capture` from the catalog and its cached permissions (a TCC read costs tens of ms: never on the feed).
    private func captureLive() -> JSONValue {
        guard let render else { return Self.captureLive([], camera: .notDetermined, screen: false, microphone: .notDetermined) }
        let permissions = render.captureCatalog.permissions
        return Self.captureLive(
            render.captureCatalog.entries, screens: render.screensCatalog.entries, camera: permissions.camera, screen: permissions.screen,
            microphone: permissions.microphone)
    }

    /// `live.capture` (B73): the numbered capture devices and displays, and the permissions (screen: granted | denied;
    /// microphone for LTC, B137).
    static func captureLive(
        _ devices: [LiveCatalog.Entry], screens: [LiveCatalog.Entry] = [], camera: AVAuthorizationStatus, screen: Bool, microphone: AVAuthorizationStatus
    ) -> JSONValue {
        func entry(_ d: LiveCatalog.Entry) -> JSONValue {
            var entry: JSONValue = ["file": .number(Double(d.file)), "name": .string(d.name), "running": .bool(d.running)]
            if d.gone { try? entry.set(true, at: "/gone") }
            if d.inUse { try? entry.set(true, at: "/inUse") }
            return entry
        }
        return [
            "devices": .array(devices.map(entry)),
            "screens": .array(screens.map(entry)),
            "permissions": ["camera": .string(permissionWord(camera)), "screen": .string(screen ? "granted" : "denied"), "microphone": .string(permissionWord(microphone))],
        ]
    }

    private func streamDMX() {
        guard let dmx, let stateServer else { return }
        let subscriptions = stateServer.dmxSubscriptions()
        let frames = Self.dmxFrames(subscriptions.map(\.universe), slots: dmx.slots(for:))
        for (connection, stream, universe) in subscriptions {
            if let frame = frames[universe] { _ = connection.send(stream: stream, kind: .dmx, payload: frame) }
        }
    }

    /// One lookup per universe named, a miss included (B285): subscriptions to a universe never seen cost one sync onto
    /// the DMX queue per tick, not one each.
    static func dmxFrames(_ universes: [String], slots: (UniverseID) -> [UInt8]?) -> [String: [UInt8]] {
        var frames: [String: [UInt8]] = [:]
        for universe in Set(universes) { frames[universe] = UniverseID(parsing: universe).flatMap(slots) }
        return frames
    }

    public func stop() {
        // B198: a command still queued does not run against what is torn down below. One already running is not
        // waited for (a show-mode entry's checks can hang, B197); it meets the same stopped parts it did on the DMX queue.
        commandsStopped.store(true, ordering: .relaxed)
        liveTimer?.cancel()
        feedQueue.sync {
            dmxTimer?.cancel()
            dmxTimer = nil
        }
        // B243: the first of two flushes, before the steps below that can wait long (a display mode switch in flight, a
        // root switch scanning a slow volume, an ingest job stuck in a read, a library probe), so a stop that launchd
        // kills at its exit timeout still wrote what was changed before it began. The last flush, at the end, writes
        // what changed in between; it finds nothing otherwise.
        flushProjectSave()
        stopReadinessTimer()
        versionTimer?.cancel()
        citp?.stop()
        // Engine › Restart Engine keeps show mode (and the switched display modes) for the next start; every other
        // stop leaves it. Either way no enter after this point.
        // B284: a GO still queued, and its hand-over to the feed queue, land before the state is kept, not after
        cues?.stop()
        feedQueue.sync {}
        let keepShow = showMode.stop(keepingState: restartPendingFile.map { ShowModeState.takeRestartMarker(at: $0) } ?? false)
        // B360: under the lock `adopt` takes, so an `applyTimecodeSettings` running on Control meanwhile (not waited for)
        // either hands its input over here or starts none
        let (ltc, mtc) = timecodeInputs.withLock { inputs in
            inputs.stopped = true
            return (inputs.ltc, inputs.mtc)
        }
        ltc?.stop()
        mtc?.stop()
        midi?.stop()
        if let coordinator, let displayManager {
            MainActor.assumeIsolated {
                displayManager.stop()
                // leaving above only queued it; supersedes a pending apply and waits for the one in flight. A restart
                // in show mode keeps the modes and the ledger: the next start resumes and finds them switched.
                if !keepShow { modeSwitcher?.restore(connected: coordinator.connectedDisplays) }
                modeSwitcher?.flush()
                for observer in unlockObservers {
                    DistributedNotificationCenter.default().removeObserver(observer)
                    NSWorkspace.shared.notificationCenter.removeObserver(observer)
                }
                coordinator.stop()
            }
        }
        server?.stop()
        // a queued root switch does nothing from here; one in progress finishes (or drops its new index) first
        stopping.store(true, ordering: .relaxed)
        libraryQueue.sync {}
        ingest?.stop()
        library?.stop()
        artnet?.stop()
        sacn?.stop()
        syncSender?.stop()
        syncReceiver?.stop()
        osc?.stop()
        oscFeedback?.stop()
        dmx?.stop()
        // B243: the last flush. B244: the store is closed first, so nothing commits after it: a command on a WebSocket or
        // REST connection still open (`server.stop()` cancels the listener only), an OSC/MIDI command already running
        // (B198), an OSC project load on the versions queue and the MIDI map id correction are refused from here. A change
        // being committed finishes first, so its document is the one written.
        store?.close()
        flushProjectSave()
        logger.info("fanousd stopped")
    }
}

public enum WebRoot {
    /// --web-root flag > $FANOUS_WEB_ROOT > <bundle>/Contents/Resources/web > web/dist near a dev build.
    public static func locate() -> URL {
        let fm = FileManager.default
        if let env = ProcessInfo.processInfo.environment["FANOUS_WEB_ROOT"] { return URL(fileURLWithPath: env) }
        if let resources = Bundle.main.resourceURL?.appending(path: "web"), fm.fileExists(atPath: resources.path) {
            return resources
        }
        var directory = Bundle.main.executableURL?.deletingLastPathComponent() ?? URL(fileURLWithPath: fm.currentDirectoryPath)
        // walking up also finds the main app's Contents/Resources/web from the engine helper (Contents/Helpers/…)
        for _ in 0..<6 {
            for candidate in [directory.appending(path: "web/dist"), directory.appending(path: "Resources/web")]
            where fm.fileExists(atPath: candidate.appending(path: "index.html").path) {
                return candidate
            }
            directory = directory.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: "web/dist")
    }
}

/// B193: refused OSC/MIDI commands, one log line per (command, error code) per window. The first refusal logs at once;
/// repeats of the same pair within `window` of that line are counted, and the count goes out with the pair's next line
/// (no timer: a burst that stops is reported with that pair's next refusal, unless the command is accepted first: B210). One entry per pair seen (seven command
/// names, a handful of codes), so it allocates only on a pair's first refusal. Not thread-safe by itself: the engine
/// keeps it in a Mutex.
struct RefusalThrottle {
    static let window: TimeInterval = 3
    /// B210: how long the OSC panel shows a refusal after its last logged line; a console still repeating it renews it
    /// every `window`.
    static let shown: TimeInterval = 60
    private var entries: [(command: String, code: String, at: TimeInterval, repeats: Int)] = []
    /// B210: the last logged refusal, for `live.osc.refused`; `name` is the command's name, `command` its OSC spelling,
    /// `at` Unix seconds and `uptime` the host uptime of that line.
    typealias Refusal = (name: String, command: String, code: String, reason: String, at: Double, uptime: TimeInterval)
    var last: Refusal?

    /// B210: `command` was accepted: its refusal is over, and its next one logs and shows at once instead of being
    /// counted into a window that no longer means anything (repeats counted before the accept are dropped).
    mutating func accepted(_ command: String) {
        entries.removeAll { $0.command == command }
        if last?.name == command { last = nil }
    }

    /// nil: counted, not logged. Otherwise log now, with the repeats counted since the pair's previous line.
    mutating func admit(_ command: String, code: String, now: TimeInterval) -> Int? {
        guard let i = entries.firstIndex(where: { $0.command == command && $0.code == code }) else {
            entries.append((command, code, now, 0))
            return 0
        }
        if now - entries[i].at < Self.window {
            entries[i].repeats += 1
            return nil
        }
        let repeats = entries[i].repeats
        entries[i].at = now
        entries[i].repeats = 0
        return repeats
    }
}
