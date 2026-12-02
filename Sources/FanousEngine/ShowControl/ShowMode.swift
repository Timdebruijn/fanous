// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import IOKit.ps
import IOKit.pwr_mgt
import FanousCore
import Logging
import Synchronization

/// Show mode on disk (`show-state.json`): written on enter (refreshed every 30 s, when the current cue changes, and
/// when the UI, OSC and MIDI values or the playback positions changed, looked at once a second), removed on leave —
/// and every clean stop leaves show mode. A file still there at start means the last run ended uncleanly (crash,
/// kill -9, power loss) or was an Engine › Restart Engine: show mode resumes when the file is young enough (`maxAge`).
public struct ShowModeState: Codable, Equatable, Sendable {
    public var on: Bool
    /// When show mode was entered (seconds since 1970); kept across a resume.
    public var since: Double
    /// When written (seconds since 1970).
    public var written: Double
    /// Written by the stop for Engine › Restart Engine: show mode kept on purpose.
    public var restart: Bool?
    /// The cue list when written (B284): the current cue's id and number (the number finds the nearest earlier cue when
    /// that one is gone) and the values the cues hold, by owning cue id, `"Layer 1/intensity"` → raw (a running fade at
    /// its target). Absent in files of older builds, and ignored by them.
    public var cue: UUID?
    public var cueNumber: Double?
    public var held: [String: [String: UInt16]]?
    /// B334: the values the UI, OSC and MIDI set, by source (`ui`, `osc`, `midi`), `"Layer 1/intensity"` → raw, and the
    /// playback positions, by layer number, `folder`, `file`, `frames` (the file's length) and `frame`. Sampled once a
    /// second; absent in files of older builds, and ignored by them.
    public var values: [String: [String: UInt16]]?
    public var positions: [String: [String: Int]]?

    public init(
        on: Bool = true, since: Double, written: Double, restart: Bool? = nil, cue: UUID? = nil, cueNumber: Double? = nil,
        held: [String: [String: UInt16]]? = nil, values: [String: [String: UInt16]]? = nil, positions: [String: [String: Int]]? = nil
    ) {
        self.on = on
        self.since = since
        self.written = written
        self.restart = restart
        self.cue = cue
        self.cueNumber = cueNumber
        self.held = held
        self.values = values
        self.positions = positions
    }

    private struct AnyKey: CodingKey {
        var stringValue: String
        var intValue: Int? { nil }
        init(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { nil }
    }

    /// A hand edit that does not decode loses only itself, never the resume (B284): a bad `cue` or `cueNumber` is no
    /// current cue, a bad entry in `held`, `values` or `positions` (a raw beyond 0–65535, not a number) is left out and
    /// the rest stays.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        on = try c.decode(Bool.self, forKey: .on)
        since = try c.decode(Double.self, forKey: .since)
        written = try c.decode(Double.self, forKey: .written)
        restart = try c.decodeIfPresent(Bool.self, forKey: .restart)
        cue = try? c.decodeIfPresent(UUID.self, forKey: .cue)
        cueNumber = (try? c.decodeIfPresent(Double.self, forKey: .cueNumber)).flatMap { $0.isFinite ? $0 : nil }
        held = Self.entries(c, .held)
        values = Self.entries(c, .values)
        positions = Self.entries(c, .positions)
    }

    /// Two levels of names, each entry decoded on its own; nil when `key` is absent or not an object.
    private static func entries<T: Decodable, K: CodingKey>(_ c: KeyedDecodingContainer<K>, _ key: K) -> [String: [String: T]]? {
        guard let outer = try? c.nestedContainer(keyedBy: AnyKey.self, forKey: key) else { return nil }
        var out: [String: [String: T]] = [:]
        for name in outer.allKeys {
            guard let inner = try? outer.nestedContainer(keyedBy: AnyKey.self, forKey: name) else { continue }
            for entry in inner.allKeys {
                if let value = try? inner.decode(T.self, forKey: entry) { out[name.stringValue, default: [:]][entry.stringValue] = value }
            }
        }
        return out
    }

    /// `CueEngine.targets` as written.
    static func encode(_ targets: [UUID: [CueValue]]) -> [String: [String: UInt16]] {
        Dictionary(uniqueKeysWithValues: targets.map { id, values in
            (id.uuidString, Dictionary(values.map { ("\($0.fixture)/\($0.parameter.key)", $0.raw) }, uniquingKeysWith: { a, _ in a }))
        })
    }

    /// `held` for `CueEngine.resume`; an entry that does not parse is left out.
    public var targets: [UUID: [CueValue]] {
        var out: [UUID: [CueValue]] = [:]
        for (cue, values) in held ?? [:] {
            guard let id = UUID(uuidString: cue) else { continue }
            out[id] = values.compactMap { path, raw in
                guard case .parameter(let fixture, let parameter) = MIDITarget("fixture:" + path, cue: nil) else { return nil }
                return CueValue(fixture: fixture, parameter: parameter, raw: raw)
            }
        }
        return out
    }

    /// B334: `DMXStore.internalValues()` as written: those of the UI, OSC and MIDI (the cues' are `held`).
    static func encode(values internalValues: [(fixture: FixtureRef, values: [(parameter: ParameterID, raw: UInt16, source: ValueSource)])]) -> [String: [String: UInt16]] {
        var out: [String: [String: UInt16]] = [:]
        for (fixture, values) in internalValues {
            for value in values where value.source != .cue { out[value.source.rawValue, default: [:]]["\(fixture)/\(value.parameter.key)"] = value.raw }
        }
        return out
    }

    /// `values` for `DMXStore.restore`; an entry that does not parse is left out, and so are the Control channels of a
    /// layer (Retrigger, Resync audio, Clear error) and of the Timecode fixture (Stop, Run, Locate): their actions run
    /// when a band is entered and would run again at the start.
    public var controllerValues: [ValueSource: [CueValue]] {
        var out: [ValueSource: [CueValue]] = [:]
        for (name, values) in values ?? [:] {
            guard let source = ValueSource(rawValue: name), source == .ui || source == .osc || source == .midi else { continue }
            out[source] = values.compactMap { path, raw in
                guard case .parameter(let fixture, let parameter) = MIDITarget("fixture:" + path, cue: nil), parameter != .layer(.control), parameter != .timecode(.control) else { return nil }
                return CueValue(fixture: fixture, parameter: parameter, raw: raw)
            }
        }
        return out
    }

    /// `positions` for the layers (`RenderLayer.resume`), by 0-based layer index; an entry that does not parse is left out.
    public var resumes: [Int: LayerResume] {
        var out: [Int: LayerResume] = [:]
        for (layer, p) in positions ?? [:] {
            guard let n = Int(layer), n >= 1, let folder = p["folder"], let file = p["file"], let frames = p["frames"], let frame = p["frame"],
                let resume = LayerResume(key: MediaKey(folder: folder, file: file), frames: frames, frame: frame)
            else { continue }
            out[n - 1] = resume
        }
        return out
    }

    /// A file this young still resumes the show (engine crash, restart, or the Mac went down mid-show); an older one is
    /// stale, so a crash nobody restarted does not resume show mode days later (B186).
    public static let maxAge: Double = 2 * 3600

    public enum Decision: Equatable, Sendable { case none, resume(ShowModeState), stale }

    /// The start decision: resume when the file was written less than `maxAge` ago, whether or not the Mac rebooted;
    /// anything else is stale, also a write time in the future (the clock was stepped back past it).
    public static func decide(_ state: ShowModeState?, now: Double) -> Decision {
        guard let state, state.on else { return .none }
        let age = now - state.written
        return age >= 0 && age < maxAge ? .resume(state) : .stale
    }

    /// nil: no file, unreadable (an older format too), or off.
    public static func load(from url: URL) -> ShowModeState? {
        guard let data = try? Data(contentsOf: url), let state = try? JSONDecoder().decode(Self.self, from: data), state.on else { return nil }
        return state
    }

    /// `Engine.start`: the state to resume, or nil. A stale file, and one that was read but does not decode (cut off by a
    /// crash or a power cut in the middle of a write, an old format), is logged and removed; one that cannot be read (a
    /// disk error, its permissions) is logged and left. The engine starts normally in each case.
    static func atStart(from url: URL, now: Double, logger: Logger) -> ShowModeState? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            logger.error("show state not read", metadata: ["error": "\(error)"])
            return nil
        }
        switch decide(try? JSONDecoder().decode(Self.self, from: data), now: now) {
        case .resume(let state): return state
        case .stale: logger.warning("stale show state ignored")
        case .none: logger.warning("unreadable show state ignored")
        }
        try? FileManager.default.removeItem(at: url)
        return nil
    }

    /// The shell writes `restart-pending` right before Engine › Restart Engine; a stop that finds one under a minute old keeps
    /// show mode. Always removed, so a marker from a failed restart cannot turn a later Stop Engine into a restart.
    public static func takeRestartMarker(at url: URL, now: Date = Date()) -> Bool {
        let fm = FileManager.default
        guard let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return false }
        try? fm.removeItem(at: url)
        return now.timeIntervalSince(modified) < 60
    }
}

/// Show mode (DESIGN.md §14): sleep assertions, a latency-critical activity, ingest paused, warning-level logs.
/// Entered and left on the control side; the assertions are plain IOKit handles.
public final class ShowModeController: @unchecked Sendable {
    private struct State {
        var on = false
        var since: Double = 0
        var display = IOPMAssertionID(0)
        var system = IOPMAssertionID(0)
        var activity: NSObjectProtocol?
        /// Set by `stop`: no enter after the engine began stopping.
        var stopping = false
        /// Where the on/off state survives an unclean end; nil: not persisted.
        var file: URL?
        /// The cue list's current cue and held values (B284), also while off, so entering writes them.
        var cue: UUID?
        var cueNumber: Double?
        var held: [String: [String: UInt16]] = [:]
        /// The UI, OSC and MIDI values and the playback positions (B334), as the cue state.
        var values: [String: [String: UInt16]] = [:]
        var positions: [String: [String: Int]] = [:]
    }

    private let logger: Logger
    /// Raised to `warning` while on (B42); nil: no log level change (tests). Set with the assertions, so it follows them
    /// through enter, leave, the stop and a resume after a restart.
    private let logFloor: LogFloor?
    /// The file is written inside this lock, so it never lags `isOn` out of order.
    private let state: Mutex<State>
    /// B188: why the last state write failed; nil once one works (readiness item `home`).
    private let writeFailure = Mutex<String?>(nil)
    var stateWriteFailure: String? { writeFailure.withLock { $0 } }

    /// B188: after a failed write, the file written again as `isOn` says (or removed when off: a removal at leave that
    /// failed is not repeated by anything else). The engine calls it on the readiness queue and at a show-mode entry,
    /// never on the control queue or the main actor. Not once stopping: after a restart's write failed, a removal here
    /// would take the earlier on-state file that can still resume show mode.
    func retryFailedWrite() {
        guard stateWriteFailure != nil else { return }
        state.withLock { s in if !s.stopping { persist(s) } }
    }
    /// Side effects owned by the engine (ingest pause, display modes, thumbnails, preview encoders), run on enter/leave.
    nonisolated(unsafe) public var onChange: (@Sendable (Bool) -> Void)?

    /// Not persisted until `persist(to:)`.
    public init(logger: Logger, logFloor: LogFloor? = nil) {
        self.logger = logger
        self.logFloor = logFloor
        state = Mutex(State())
    }

    public var isOn: Bool { state.withLock { $0.on } }
    var stateFile: URL? { state.withLock { $0.file } }

    /// `Engine.start`: the state is persisted to `url` from here on, so an engine that never started writes and
    /// removes no state file (B241).
    public func persist(to url: URL) { state.withLock { $0.file = url } }

    /// `since`: the original entry time when show mode resumes after an unclean stop or a restart. `quietLog` false:
    /// the log level waits for `quietLog()` (a resume at start, whose start steps must still be logged, B66).
    public func enter(since: Date = Date(), quietLog: Bool = true) {
        let changed = state.withLock { s -> Bool in
            guard !s.on, !s.stopping else { return false }
            let display = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Fanous show mode" as CFString, &s.display)
            if display != kIOReturnSuccess { logger.warning("display sleep assertion not created", metadata: ["result": "\(display)"]) }
            let system = IOPMAssertionCreateWithName(kIOPMAssertPreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Fanous show mode" as CFString, &s.system)
            if system != kIOReturnSuccess { logger.warning("system sleep assertion not created", metadata: ["result": "\(system)"]) }
            s.activity = ProcessInfo.processInfo.beginActivity(options: [.latencyCritical, .userInitiated, .idleDisplaySleepDisabled], reason: "Fanous show mode")
            if quietLog { logFloor?.quiet.store(true, ordering: .relaxed) }
            s.on = true
            s.since = since.timeIntervalSince1970
            persist(s)
            return true
        }
        guard changed else { return }
        logger.warning("show mode entered")
        onChange?(true)
    }

    public func leave() {
        let changed = state.withLock { s -> Bool in
            guard s.on else { return false }
            release(&s)
            persist(s)
            return true
        }
        guard changed else { return }
        logger.warning("show mode left")
        onChange?(false)
    }

    /// The end of `Engine.start` after a resume: warnings and errors only from here, if show mode is still on.
    public func quietLog() {
        state.withLock { s in if s.on { logFloor?.quiet.store(true, ordering: .relaxed) } }
    }

    /// The cue list's current cue or held values changed (B284): written at once while on. The engine calls it on the
    /// feed queue (and once at a resume, before entering), never on the cue queue (a timing path).
    public func setCue(_ id: UUID?, number: Double?, targets: [UUID: [CueValue]]) {
        let held = ShowModeState.encode(targets)
        state.withLock { s in
            guard s.cue != id || s.cueNumber != number || s.held != held else { return }
            s.cue = id
            s.cueNumber = number
            s.held = held
            if s.on { persist(s) }
        }
    }

    /// B334: the UI, OSC and MIDI values and the playback positions, as `setCue`: written at once while on when they
    /// changed. The engine calls it on the feed queue once a second (and once at a resume, before entering).
    public func setRestore(values: [String: [String: UInt16]], positions: [String: [String: Int]]) {
        state.withLock { s in
            guard s.values != values || s.positions != positions else { return }
            s.values = values
            s.positions = positions
            if s.on { persist(s) }
        }
    }

    /// Refreshes the write time while on (readiness timer), so a show longer than `maxAge` still resumes after
    /// a crash or a power loss.
    public func touch() {
        state.withLock { s in if s.on { persist(s) } }
    }

    /// `Engine.stop`: no enter after this. A clean stop leaves show mode (file removed, `onChange`); a restart
    /// (`keepingState`) only releases the assertions and keeps the file, marked as a restart, for the next start.
    /// True when show mode was kept.
    @discardableResult
    public func stop(keepingState keep: Bool) -> Bool {
        let wasOn = state.withLock { s -> Bool in
            s.stopping = true
            guard s.on else { return false }
            release(&s)
            persist(s, restart: keep)
            return true
        }
        guard wasOn else { return false }
        if keep {
            logger.warning("show mode kept for the restart")
            return true
        }
        logger.warning("show mode left")
        onChange?(false)
        return false
    }

    /// `since` stays: a restart writes it into the kept file.
    private func release(_ s: inout State) {
        if s.display != 0 { IOPMAssertionRelease(s.display) }
        if s.system != 0 { IOPMAssertionRelease(s.system) }
        if let activity = s.activity { ProcessInfo.processInfo.endActivity(activity) }
        logFloor?.quiet.store(false, ordering: .relaxed)
        s.on = false
        s.display = 0
        s.system = 0
        s.activity = nil
    }

    /// Under the state lock: on → the file, off → no file (unless kept for a restart).
    private func persist(_ s: State, restart: Bool = false) {
        guard let stateURL = s.file else { return }
        do {
            if s.on || restart {
                let value = ShowModeState(since: s.since, written: Date().timeIntervalSince1970, restart: restart ? true : nil, cue: s.cue, cueNumber: s.cueNumber, held: s.held.isEmpty ? nil : s.held,
                    values: s.values.isEmpty ? nil : s.values, positions: s.positions.isEmpty ? nil : s.positions)
                try JSONEncoder().encode(value).write(to: stateURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: stateURL.path) {
                try FileManager.default.removeItem(at: stateURL)
            }
            let recovered = writeFailure.withLock { failure in
                defer { failure = nil }
                return failure != nil
            }
            if recovered { logger.warning("show mode state saved again") }
        } catch {
            // logged when writing turns from working to failing, not at every retry (B188, B334)
            let first = writeFailure.withLock { failure in
                defer { failure = error.clientText }
                return failure == nil
            }
            if first { logger.error("show mode state not saved", metadata: ["error": "\(error)"]) }
        }
    }
}

/// One readiness item (DESIGN.md §14).
public struct ReadinessItem: Sendable, Equatable, Identifiable {
    /// `warn` never blocks: something to look at, not to acknowledge.
    public enum State: String, Sendable { case ok, warn, fail, manual, hard }
    public var id: String
    public var title: String
    public var state: State
    public var detail: String
    public var fix: String
    public var acknowledged = false

    public var blocks: Bool { (state == .fail && !acknowledged) || state == .hard }
}

/// The last readiness run and the operator's acknowledgements, kept in memory only (B163): an acknowledgement holds
/// for this failure in this show. It ends when taken back, when show mode is left, and outside show mode when its item
/// passes a run; in show mode a pass keeps it, since items such as the camera pass only while no cue uses what they check.
struct ReadinessLedger {
    private(set) var items: [ReadinessItem] = []
    private(set) var acknowledged: Set<String> = []
    private(set) var checkedAt: Double = 0

    /// Run numbers (B187): runs overlap (the readiness queue and a show-mode entry on the caller's thread, on the
    /// engine's show-entry queue with the control queue free, B200), so a run that started later may land first; an
    /// older one then stores nothing.
    private var started = 0
    private var stored = 0

    /// A run starts: its number and the acknowledgements it reads.
    mutating func begin() -> (run: Int, acknowledged: Set<String>) {
        started += 1
        return (started, acknowledged)
    }

    /// A run lands. Returns its items flagged by the acknowledgements as they are now, not as they were when the run
    /// started, and stores them unless a run that started later stored first (then nothing changes). Outside show mode
    /// a pass (ok or warn; manual is unreadable, not a pass) drops an acknowledgement, but only one the run read when
    /// it started (`checked` carries it as `acknowledged`): one made while the run was in flight stays.
    @discardableResult
    mutating func store(_ checked: [ReadinessItem], run: Int, at time: Double, showMode: Bool) -> [ReadinessItem] {
        let newest = run > stored
        if newest, !showMode {
            for item in checked where item.acknowledged && (item.state == .ok || item.state == .warn) { acknowledged.remove(item.id) }
        }
        var flagged = checked
        for i in flagged.indices { flagged[i].acknowledged = acknowledged.contains(flagged[i].id) }
        guard newest else { return flagged }
        items = flagged
        checkedAt = time
        stored = run
        return flagged
    }

    /// The stored items too, so the UI sees it now and not at the next 30 s run.
    mutating func acknowledge(_ id: String, _ on: Bool) {
        if on { acknowledged.insert(id) } else { acknowledged.remove(id) }
        reflag()
    }

    mutating func leaveShow() {
        acknowledged = []
        reflag()
    }

    private mutating func reflag() {
        for i in items.indices { items[i].acknowledged = acknowledged.contains(items[i].id) }
    }

}

/// B185: what a stored run changed, for the show-mode log line. Failing is fail or hard, acknowledged or not, so an
/// acknowledged item that fails again mid-show is reported too; `blocking` is the set after the run.
struct ReadinessChange: Equatable {
    var failing: [String] = []
    /// The items of `failing` that are acknowledged, so they do not block.
    var acknowledged: [String] = []
    var passing: [String] = []
    var blocking: [String] = []

    /// Compares the stored items before and after a store, nil when nothing changed. A run the ledger discards leaves
    /// the stored items as they were, so it reports nothing.
    init?(from old: [ReadinessItem], to new: [ReadinessItem]) {
        func fails(_ item: ReadinessItem) -> Bool { item.state == .fail || item.state == .hard }
        let failedBefore = Set(old.filter(fails).map(\.id))
        let blockedBefore = Set(old.filter(\.blocks).map(\.id))
        let started = new.filter { fails($0) && !failedBefore.contains($0.id) }
        failing = started.map(\.id)
        acknowledged = started.filter(\.acknowledged).map(\.id)
        passing = new.filter { !fails($0) && failedBefore.contains($0.id) }.map(\.id)
        blocking = new.filter(\.blocks).map(\.id)
        if failing.isEmpty, passing.isEmpty, Set(blocking) == blockedBefore { return nil }
    }
}

/// What the checks look at; filled by the engine so the checks stay testable.
public struct ReadinessContext: Sendable {
    public var universesSilent: [String] = []
    /// "artnet:0.0.1: en5" per patched universe whose interface this Mac does not have or offers no sACN multicast on (B28).
    public var interfacesMissing: [String] = []
    /// Why the Art-Net listener is down (UDP 6454 held exclusively, B167; failed and trying again, or waiting for a
    /// network, B272); nil when Art-Net listens.
    public var artnetError: String?
    /// The same for the OSC listeners, UDP and TCP 8000 (B272).
    public var oscError: String?
    /// Why the sACN port is not bound (UDP 5568 held exclusively; bound again by itself, B355); nil when sACN listens.
    public var sacnError: String?
    /// B281: the project did not come from `project.json` at start, and what runs instead.
    public var projectProblem: String?
    /// B188: why the last project save or show-mode state write failed (nil: the last of each worked), and the folder they
    /// go to ("": the home folder, an engine that never started); `readHome` reads it (a test replaces it).
    public var saveFolder = ""
    public var saveFailure: String?
    var readHome: @Sendable (_ folder: String, _ takesLate: Bool) -> Readiness.Home? = Readiness.readHome
    public var outputsLost: [Int] = []
    public var outputsUnassigned: [Int] = []
    public var outputsBound = 0
    /// "Output 2: …" for every bound output whose desired display mode cannot be or was not applied.
    public var modeIssues: [String] = []
    /// "Output 2: LG HDR 4K" for every bound output whose display is in a mirror set (B42).
    public var outputsMirrored: [String] = []
    public var layerErrors: [String] = []
    /// "Output 2 slice 1: folder 3 file 5" per image mask whose file the library does not have (§9.10 item 5).
    public var maskImagesMissing: [String] = []
    public var libraryRoot: String = ""
    /// "Layer 2 (group 1): no master" / "…: two masters" for slaves playing a file.
    public var syncMasterIssues: [String] = []
    /// "Layer 2 (group 1)" for slaves playing a file whose master is lost.
    public var syncLost: [String] = []
    /// "10.0.0.12:52311": a sender of sync packets with this machine's id in the last minute (B540: a copied
    /// `install-uuid`; `SyncReceiver.sameIdSender`); nil when none.
    public var syncSameIdFrom: String?
    public var hardwareSupported = true
    /// Folder 0 files the layers show now; a permission counts only for inputs in use (B122): capture devices 1–20,
    /// displays 21–28, or a scene entry's `capture:` / `screen:`.
    public var shownFolder0: [Int] = []
    public var sceneCapture = false
    public var sceneScreen = false
    /// The camera permission ("granted", "denied", "notDetermined") and the screen-recording grant ("granted", "denied").
    public var cameraPermission = "granted"
    public var screenPermission = "granted"
    /// Timecode set to LTC (whatever the operator's switch: it may be turned on in show mode), and the microphone
    /// permission LTC needs (B137, as the camera's).
    public var ltcInUse = false
    public var microphonePermission = "granted"
    /// The UID of the output device settings.json chooses when it is not connected: nothing plays (B4).
    public var audioDeviceMissing: String?
    /// B231: the clock a late volume answer is dated and aged by; it runs while the Mac sleeps, so an answer from before
    /// a night's sleep is old at wake (uptime stops in sleep). A test replaces it.
    var volumeClock: @Sendable () -> Double = Readiness.awakeSeconds
    /// The library volume's read and how long a check waits for it (B197); a test replaces them with a read that hangs.
    var readVolume: @Sendable (String) -> Readiness.LibraryVolume = Readiness.libraryVolume
    var volumeTimeout = Readiness.toolTimeout
    /// B231: a check whose own read is late takes the last answer of an earlier read; false for the show-mode entry,
    /// which must not pass on an answer from before it.
    var takesLateVolumeAnswer = true
    public init() {}
}

public enum Readiness {
    /// All items; the slow probes (power, disk, volume, Spotlight, Time Machine, updates, display sleep) run here too,
    /// each external tool and the library volume's read for at most `toolTimeout`. The engine runs it on its readiness
    /// queue, and on the caller's thread (on its show-entry queue, the control queue free; B200) only to enter show
    /// mode, which needs the answer (B187).
    public static func check(_ context: ReadinessContext, acknowledged: Set<String>) -> [ReadinessItem] {
        var items: [ReadinessItem] = []
        /// `failing`: the state when not ok (`warn` never blocks, `hard` cannot be acknowledged).
        func add(_ id: String, _ title: String, _ ok: Bool?, _ detail: String, _ fix: String, failing: ReadinessItem.State = .fail) {
            let state: ReadinessItem.State = ok == nil ? .manual : (ok! ? .ok : failing)
            items.append(ReadinessItem(id: id, title: title, state: state, detail: detail, fix: fix, acknowledged: acknowledged.contains(id)))
        }
        add(
            "project", "Project file read at start", context.projectProblem == nil, context.projectProblem ?? "read",
            "Do what the last sentence above says, then acknowledge: that marks it seen, and the item passes from then on, also at later starts")
        let power = powerState()
        add("power", "On AC power", power.onAC, power.detail, "Connect the power adapter")
        let thermal = ProcessInfo.processInfo.thermalState
        add("thermal", "Thermal state nominal", thermal == .nominal || thermal == .fair, thermal == .nominal ? "nominal" : "\(thermal)", "Let the machine cool down, improve airflow")
        // nil: the volume has not answered in time (a stalled network mount, B197); disk and library fail, Spotlight is manual
        let volume = readVolume(
            context.libraryRoot, timeout: context.volumeTimeout, takesLate: context.takesLateVolumeAnswer, clock: context.volumeClock, read: context.readVolume)
        // a late answer (B231) says how old it is and how long its read took
        let late = volume?.answered.map { String(format: ", answered %.0f s ago in %.1f s", context.volumeClock() - $0.at, $0.took) } ?? ""
        add(
            "disk", "Free disk > 10 %", volume.map { $0.disk.fraction > 0.10 } ?? false,
            volume.map { String(format: "%.0f %% free (%.1f GB)", $0.disk.fraction * 100, $0.disk.freeGB) + late } ?? notAnswering,
            volume == nil ? "Reconnect the library volume, or copy the library to the internal disk" : "Free space on the library volume")
        // nil: the home volume has not answered in time (a home on a network mount that stopped answering)
        let home = context.readHome(context.saveFolder.isEmpty ? NSHomeDirectory() : context.saveFolder, context.takesLateVolumeAnswer)
        let homeFree = home?.freeGB
        add(
            "home", "Project folder writable",
            context.saveFailure != nil || home?.writable != true ? false : homeFree.map { $0 >= homeFloorGB },
            context.saveFailure ?? (home == nil ? "home volume not answering" : home?.writable != true ? "folder not writable"
                : homeFree.map { String(format: $0 >= homeFloorGB ? "writable, %.1f GB free" : "%.1f GB free", $0) } ?? "free space unknown"),
            "Free space on the volume of your home folder, or make ~/Library/Application Support/Fanous writable; the item passes after the next save that works")
        let memory = memoryHeadroom()
        add("memory", "Memory headroom", memory > 0.15, String(format: "%.0f %% free", memory * 100), "Quit other applications")
        add("dmx", "All patched universes receiving", context.universesSilent.isEmpty, context.universesSilent.isEmpty ? "all receiving" : "silent: \(context.universesSilent.joined(separator: ", "))", "Check the console's output and the network")
        add(
            "interfaces", "Universe interfaces usable", context.interfacesMissing.isEmpty,
            context.interfacesMissing.isEmpty ? "present, or any interface" : "not usable: \(context.interfacesMissing.joined(separator: "; "))",
            "Connect the network adapter, or pick another interface for the universe (Patch › Interface)", failing: .warn)
        add(
            "artnetport", "Art-Net port 6454 available", context.artnetError == nil, context.artnetError.map { "not listening: \($0)" } ?? "listening",
            "Quit a program that holds UDP 6454 (sudo lsof -nP -iUDP:6454), or check the network: the engine listens again by itself within 5 s", failing: .warn)
        add(
            "sacnport", "sACN port 5568 available", context.sacnError == nil, context.sacnError.map { "not listening: \($0)" } ?? "listening",
            "Quit a program that holds UDP 5568 (sudo lsof -nP -iUDP:5568): the engine listens again by itself within 5 s", failing: .warn)
        add(
            "oscport", "OSC port 8000 available", context.oscError == nil, context.oscError.map { "not listening: \($0)" } ?? "listening",
            "Quit a program that holds port 8000 (sudo lsof -nP -i:8000), or check the network: the engine listens again by itself within 5 s", failing: .warn)
        let outputsOK = context.outputsLost.isEmpty && context.outputsUnassigned.isEmpty && context.outputsBound > 0
        add(
            "outputs", "All outputs bound to their displays", outputsOK,
            context.outputsBound == 0 ? "no output bound" : (context.outputsLost.isEmpty && context.outputsUnassigned.isEmpty ? "\(context.outputsBound) bound" : "lost: \(context.outputsLost), unassigned: \(context.outputsUnassigned)"),
            "Connect the displays, assign every output")
        add(
            "modes", "Outputs in their desired display mode", context.modeIssues.isEmpty,
            context.modeIssues.isEmpty ? "applied in show mode, or none set" : context.modeIssues.joined(separator: "; "),
            "Pick an available mode for the output (Outputs › Mode), or set it in System Settings › Displays", failing: .warn)
        add(
            "mirroring", "Output displays not mirrored", context.outputsMirrored.isEmpty,
            context.outputsMirrored.isEmpty ? "not mirrored, or none bound" : "mirrored: \(context.outputsMirrored.joined(separator: "; "))",
            "System Settings › Displays: set the display's Use as to Extended display", failing: .warn)
        add(
            "syncmaster", "Sync groups have one master", context.syncMasterIssues.isEmpty,
            context.syncMasterIssues.isEmpty ? "every slave in use has one master, or none in use" : context.syncMasterIssues.joined(separator: "; "),
            "Set exactly one layer per group to master (Sync channel); a slave without a master plays on its own", failing: .warn)
        add(
            "syncpackets", "Sync packets arriving", context.syncLost.isEmpty,
            context.syncLost.isEmpty ? "arriving, or no slave in use" : "lost (freewheeling): \(context.syncLost.joined(separator: "; "))",
            "Check the master machine and the network; sync uses UDP port 8002 by default (System › Sync)", failing: .warn)
        add(
            "syncid", "Sync machine id not shared", context.syncSameIdFrom == nil,
            context.syncSameIdFrom.map { "packets with this Mac's id from \($0) (a copied install-uuid), ignored" } ?? "no other sender in the last minute",
            "On the other Mac: stop the engine, delete ~/Library/Application Support/Fanous/install-uuid and start the engine; it makes a new id (also its CITP server id)",
            failing: .warn)
        // a permission prompt must never come up during a show (B73): it blocks until acknowledged, only for inputs in use
        // (B122). A display in use warns even when granted: macOS asks a screen-capturing app again about monthly
        // (DESIGN.md §20 R18).
        let cameraInUse = context.sceneCapture || context.shownFolder0.contains { LiveCatalog.Kind.capture.files.contains($0) }
        let screenInUse = context.sceneScreen || context.shownFolder0.contains { LiveCatalog.Kind.screens.files.contains($0) }
        add(
            "camera", "Camera permission granted", !cameraInUse || context.cameraPermission == "granted",
            cameraInUse ? "camera: \(context.cameraPermission)" : "no capture device in use", "System Settings › Privacy & Security › Camera, then Engine › Restart")
        let screenGranted = context.screenPermission == "granted"
        items.append(
            ReadinessItem(
                id: "screen", title: "Screen recording granted", state: !screenInUse ? .ok : screenGranted ? .warn : .fail,
                detail: screenInUse ? "screen: \(context.screenPermission)" : "no display in use",
                fix: screenInUse && screenGranted
                    ? "macOS asks about monthly to keep recording the screen, on the main display; prefer a capture card for a show-critical feed"
                    : "System Settings › Privacy & Security › Screen & System Audio Recording, then Engine › Restart",
                acknowledged: acknowledged.contains("screen")))
        add(
            "microphone", "Microphone permission granted", !context.ltcInUse || context.microphonePermission == "granted",
            context.ltcInUse ? "microphone: \(context.microphonePermission)" : "timecode not on LTC", "Inputs › Authorize microphone, or System Settings › Privacy & Security › Microphone")
        add(
            "audiodevice", "Audio device connected", context.audioDeviceMissing == nil,
            context.audioDeviceMissing.map { "not connected, so no sound plays: \($0)" } ?? "connected, or the system default",
            "Connect it, or choose another device (Outputs › Audio)")
        add("decoders", "No decoder errors", context.layerErrors.isEmpty, context.layerErrors.isEmpty ? "none" : context.layerErrors.joined(separator: "; "), "Fix or replace the failing media")
        // a missing image mask covers nothing: an add mask's slice may go black, a subtract mask cuts no hole
        add(
            "maskimages", "Image masks found", context.maskImagesMissing.isEmpty,
            context.maskImagesMissing.isEmpty ? "found, or none in use" : "missing, covering nothing: \(context.maskImagesMissing.joined(separator: "; "))",
            "Put the greyscale file in the library under that folder and file number, or change the mask (Outputs › Warp & Slices › Mask)", failing: .warn)
        let local = volume?.local ?? false
        add("library", "Library on a local volume", local, volume == nil ? notAnswering : (local ? "local" : "network or removable volume") + late, "Copy the library to the internal disk")
        // Spotlight Privacy exclusions are root-only (`mdutil -P`, .Spotlight-V100), so the item reads the volume switch only (B182)
        let spotlight = volume.flatMap { spotlightIndexing(volume: $0.volume) }
        add(
            "spotlight", "Spotlight indexing off for the library volume", spotlight.map { !$0 },
            volume == nil ? notAnswering : (spotlight == nil ? "unknown" : (spotlight! ? "indexing enabled" : "off")), "sudo mdutil -i off <volume>")
        let updates = automaticUpdatesEnabled()
        add("updates", "Automatic macOS updates off", updates.map { !$0 }, updates == nil ? "unknown" : (updates! ? "automatic install enabled" : "off"), "System Settings › General › Software Update › Automatic updates")
        let backup = timeMachineRunning()
        add("timemachine", "Time Machine not backing up", backup.map { !$0 }, backup == nil ? "unknown" : (backup! ? "backup running" : "idle"), "Stop the backup or disable Time Machine for the show")
        add("focus", "Focus / Do Not Disturb on", nil, "cannot be read; check the menu bar", "Turn on a Focus so notifications stay off the outputs")
        items.append(displaySleep(minutes: displaySleepMinutes(), acknowledged: acknowledged))
        add("hardware", "Supported hardware", context.hardwareSupported, context.hardwareSupported ? "Apple Silicon with ProRes engine" : "no hardware ProRes decoder", "Use an Apple Silicon Mac with a ProRes engine (M1 Pro or newer)", failing: .hard)
        return items
    }

    /// A display sleep timeout only warns (B180): show mode holds a PreventUserIdleDisplaySleep assertion and an
    /// `.idleDisplaySleepDisabled` activity, so the display stays awake whatever the setting; Never and an unreadable
    /// value pass.
    static func displaySleep(minutes: Int?, acknowledged: Set<String>) -> ReadinessItem {
        ReadinessItem(
            id: "displaysleep", title: "Display sleep disabled", state: (minutes ?? 0) == 0 ? .ok : .warn,
            detail: minutes.map { $0 == 0 ? "never" : "\($0) min; show mode keeps the display awake" } ?? "unknown",
            fix: "Show mode keeps the display awake; for outside show mode too: System Settings › Lock Screen › Turn display off: never",
            acknowledged: acknowledged.contains("displaysleep"))
    }

    // MARK: probes

    static func powerState() -> (onAC: Bool, detail: String) {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(), let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else {
            return (true, "no battery")  // desktops report no sources
        }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any] else { continue }
            let state = description[kIOPSPowerSourceStateKey] as? String ?? ""
            let percent = description[kIOPSCurrentCapacityKey] as? Int ?? 0
            let onAC = state == kIOPSACPowerValue
            return (onAC, onAC ? "AC power (battery \(percent) %)" : "on battery, \(percent) %")
        }
        return (true, "no battery")
    }

    /// The path, or the home folder when it is empty or missing.
    static func existingPath(_ path: String) -> URL {
        let url = URL(fileURLWithPath: path.isEmpty ? NSHomeDirectory() : path)
        return FileManager.default.fileExists(atPath: url.path) ? url : URL(fileURLWithPath: NSHomeDirectory())
    }

    /// nil: the volume did not say (B188: the `home` item reads that as unknown).
    static func freeDisk(at path: String) -> (fraction: Double, freeGB: Double)? {
        guard let values = try? existingPath(path).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]),
            let free = values.volumeAvailableCapacityForImportantUsage, let total = values.volumeTotalCapacity, total > 0
        else { return nil }
        return (Double(free) / Double(total), Double(free) / 1e9)
    }

    /// The free fraction of physical memory (free, inactive and purgeable pages).
    static func memoryHeadroom() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
        }
        guard result == KERN_SUCCESS else { return 1 }
        let pageSize = Double(sysconf(_SC_PAGESIZE))
        let free = (Double(stats.free_count) + Double(stats.inactive_count) + Double(stats.purgeable_count)) * pageSize
        let total = Double(ProcessInfo.processInfo.physicalMemory)
        return free / total
    }

    static func volumeIsLocal(_ path: String) -> Bool {
        guard let values = try? existingPath(path).resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsRemovableKey]) else { return true }
        return (values.volumeIsLocal ?? true) && !(values.volumeIsRemovable ?? false)
    }

    /// What the disk, library and Spotlight items read from the library's volume.
    struct LibraryVolume: Sendable {
        /// B188: set by the home read only: the folder passes an access check.
        var writable: Bool? = nil
        var disk: (fraction: Double, freeGB: Double)
        var local: Bool
        /// The volume's mount point, for `mdutil`.
        var volume: String
        /// B231: set on an earlier read's answer that a check took because its own read was late: when that read returned
        /// (`ReadinessContext.volumeClock`) and how long it took.
        var answered: (at: Double, took: Double)? = nil
    }

    static let notAnswering = "library volume not answering"

    /// B188: the project folder's free space (GB; nil: the volume did not say) and whether it passes an access check.
    struct Home: Sendable {
        var freeGB: Double?
        var writable: Bool
    }

    /// B188: both read on the volume read's thread under its timeout (`access` and `statfs` block on a hung network
    /// mount alike), keyed `home:` apart from the library volume's read of the same path; nil when not read in time.
    static func readHome(_ folder: String, takesLate: Bool) -> Home? {
        readVolume("home:" + folder, timeout: toolTimeout, takesLate: takesLate) { _ in
            LibraryVolume(writable: FileManager.default.isWritableFile(atPath: folder), disk: freeDisk(at: folder) ?? (0, -1), local: true, volume: folder)
        }.map { Home(freeGB: $0.disk.freeGB < 0 ? nil : $0.disk.freeGB, writable: $0.writable == true) }  // -1 GB: not read
    }
    /// B188: below this the project folder's volume fails readiness: the project, its versions, the cache and the log
    /// are written there.
    static let homeFloorGB = 1.0

    /// Every filesystem call the checks make on the library path; on a network mount that stopped answering each one
    /// can block in the kernel for minutes.
    static func libraryVolume(_ path: String) -> LibraryVolume {
        let url = URL(fileURLWithPath: path.isEmpty ? NSHomeDirectory() : path)
        let volume = (try? url.resourceValues(forKeys: [.volumeURLKey]))?.volume ?? URL(fileURLWithPath: "/")
        return LibraryVolume(disk: freeDisk(at: path) ?? (1, 0), local: volumeIsLocal(path), volume: volume.path)  // unread passes, as before
    }

    /// A volume read in flight, which a later check of the same path joins instead of starting another.
    final class VolumeRead: Sendable {
        let done = DispatchGroup()
        let result = Mutex<LibraryVolume?>(nil)
    }

    static let volumeReads = Mutex<[String: VolumeRead]>([:])
    /// Seconds on a clock that runs while the Mac sleeps (`CLOCK_MONOTONIC_RAW`; `CLOCK_UPTIME_RAW` and `systemUptime`
    /// stop in sleep, clock_gettime(3)).
    static func awakeSeconds() -> Double { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9 }

    /// B231: per path, the answer of the last read that returned, with `answered` set; one older than `lateAnswerLife`
    /// (two 30 s show-mode checks) is not taken.
    static let lastAnswers = Mutex<[String: LibraryVolume]>([:])
    static let lateAnswerLife: Double = 60

    /// `read(path)` on a helper thread; nil when it has not returned within `timeout` (B197). A hung filesystem call
    /// cannot be killed, so its thread stays until the kernel gives up; every later check of the same path joins that
    /// read and waits at most `timeout` again rather than starting another. So at most one thread per library path is
    /// ever stuck, however long show mode runs the checks every 30 s. A read that returns after its check gave up is not
    /// lost (B231): a check not answered in time takes the last answer of the path if it is under `lateAnswerLife` old and
    /// `takesLate`, with `answered` set, so a volume slower than the deadline at every read (an SMB mount whose statfs
    /// takes 4 s) fails the first check only, and one that then hangs reads "not answering" once its last answer is a
    /// minute old.
    static func readVolume(
        _ path: String, timeout: Double, takesLate: Bool = true, clock: @escaping @Sendable () -> Double = awakeSeconds,
        read: @escaping @Sendable (String) -> LibraryVolume
    ) -> LibraryVolume? {
        let (pending, start) = volumeReads.withLock { reads in
            if let pending = reads[path] { return (pending, false) }
            let pending = VolumeRead()
            pending.done.enter()
            reads[path] = pending
            return (pending, true)
        }
        if start {
            // its own thread, not the global queue: with the pool's threads blocked elsewhere a queued read never starts
            Thread.detachNewThread {
                let began = clock()
                var volume = read(path)
                pending.result.withLock { $0 = volume }
                let now = clock()
                volume.answered = (now, now - began)
                lastAnswers.withLock { $0[path] = volume }
                volumeReads.withLock { $0[path] = nil }
                pending.done.leave()
            }
        }
        if pending.done.wait(timeout: .now() + timeout) == .success { return pending.result.withLock { $0 } }
        guard takesLate, let last = lastAnswers.withLock({ $0[path] }), let answered = last.answered,
            clock() - answered.at < lateAnswerLife
        else { return nil }
        return last
    }

    /// How long a probe tool may take (B187). Measured on an M1 Pro, 2026-11-16, 20 runs each at load average 6–11:
    /// `mdutil -s` 8–16 ms, `tmutil status` 5–10 ms, `pmset -g` 8–16 ms.
    static let toolTimeout: Double = 3

    /// The tool's output (stdout and stderr); nil when it cannot be started or has not exited within `timeout`, and
    /// then it is killed (an unreachable Time Machine target must not hold the caller, B187). The output goes to an
    /// unlinked temporary file, not a pipe: a child the tool leaves behind keeps a pipe's write end open, and reading
    /// to its end would block until that child exits.
    static func run(_ tool: String, _ arguments: [String], timeout: Double = toolTimeout) -> String? {
        let url = FileManager.default.temporaryDirectory.appending(path: "fanous-probe-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: nil), let output = try? FileHandle(forUpdating: url) else { return nil }
        try? FileManager.default.removeItem(at: url)
        defer { try? output.close() }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = output
        process.standardError = output
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do { try process.run() } catch { return nil }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            kill(process.processIdentifier, SIGKILL)  // Process reaps it when it exits; SIGTERM could be ignored
            return nil
        }
        try? output.seek(toOffset: 0)
        return String(data: (try? output.readToEnd()) ?? Data(), encoding: .utf8)
    }

    /// `mdutil -s` for the library's volume; nil when it cannot be read.
    static func spotlightIndexing(volume: String) -> Bool? {
        guard let output = run("/usr/bin/mdutil", ["-s", volume]) else { return nil }
        if output.contains("Indexing enabled") { return true }
        if output.contains("Indexing disabled") || output.contains("No index") { return false }
        return nil
    }

    /// `/Library/Preferences/com.apple.SoftwareUpdate` › AutomaticallyInstallMacOSUpdates; nil when the key is absent.
    static func automaticUpdatesEnabled() -> Bool? {
        CFPreferencesCopyValue(
            "AutomaticallyInstallMacOSUpdates" as CFString, "com.apple.SoftwareUpdate" as CFString, kCFPreferencesAnyUser, kCFPreferencesAnyHost) as? Bool
    }

    static func timeMachineRunning() -> Bool? {
        guard let output = run("/usr/bin/tmutil", ["status"]) else { return nil }
        if output.contains("Running = 1") { return true }
        if output.contains("Running = 0") { return false }
        return nil
    }

    /// `pmset -g` → "displaysleep N" (minutes, 0 = never) for the current power source.
    static func displaySleepMinutes() -> Int? {
        guard let output = run("/usr/bin/pmset", ["-g"]) else { return nil }
        for line in output.split(separator: "\n") {
            let parts = line.split(separator: " ", omittingEmptySubsequences: true)
            if parts.count >= 2, parts[0] == "displaysleep", let minutes = Int(parts[1]) { return minutes }
        }
        return nil
    }
}
