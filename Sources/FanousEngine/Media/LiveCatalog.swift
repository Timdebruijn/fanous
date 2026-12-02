// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import Foundation
import Metal
import Synchronization

/// Numbered live inputs of folder 0 (B61, B73): the Syphon servers of other apps (files 150–169), capture
/// devices (1–20), displays (21–28) and, to come, windows (29–32), numbered as they appear (the lowest free number), so a console
/// or the UI selects one like a generator. A Syphon server gets a number only once it is picked (`syphon.number`, B343): every
/// app on the Mac may announce servers, and twenty numbers fill up with servers nobody plays. One that goes keeps its number (not running); one that comes back with the
/// same identity takes its old number again. The numbering is kept in the project (`/syphon`, B69, or the kind's
/// `rawValue`): the catalog starts from it, so numbers survive an engine restart. `syphon.forget` (`capture.forget`) frees a number;
/// undo, redo and loading a version also drop the not-running numbers the restored project lacks.
/// Safe on any thread, except `start`/`stop` (one control thread).
public final class LiveCatalog: @unchecked Sendable {
    /// The raw value is the project's key: `/syphon` `{"151": {app, server}}`, `/capture` `{"3": {uid, name, model}}`,
    /// `/screens` `{"21": {uuid, name}}`, `/windows` `{"29": {app, title}}`.
    public enum Kind: String, CaseIterable, Sendable {
        case syphon, capture, screens, windows

        public var files: ClosedRange<Int> {
            switch self {
            case .capture: 1...20
            case .screens: 21...28
            case .windows: 29...32
            case .syphon: 150...169
            }
        }
        /// An entry's `source`, `name` and (capture only) `model` as the project names them.
        public var fields: (source: String, name: String, model: String?) {
            switch self {
            case .syphon: ("app", "server", nil)
            case .capture: ("uid", "name", "model")
            case .screens: ("uuid", "name", nil)
            case .windows: ("app", "title", nil)
            }
        }
        /// Whether the name is part of the identity (a Syphon server's name, a window's title) or only what a device or
        /// a display is called (its uid or uuid alone names it, and a rename keeps the number).
        var nameIsIdentity: Bool { self == .syphon || self == .windows }
        /// In messages: "Syphon number 151", "Syphon server App/Server".
        var title: String {
            switch self {
            case .syphon: "Syphon"
            case .capture: "Capture"
            case .screens: "Screen"
            case .windows: "Window"
            }
        }
        var noun: String {
            switch self {
            case .syphon: "Syphon server"
            case .capture: "Capture device"
            case .screens: "Display"
            case .windows: "Window"
            }
        }
    }

    /// Syphon's `SyphonServerAnnounceRequest` (SyphonPrivate.h): every server answers, and every directory retires the
    /// servers that did not answer within 6 s, so a crashed app's server does not stay listed as running.
    static let announceRequest = Notification.Name("info.v002.Syphon.ServerAnnounceRequest")
    static let announceInterval = 5.0

    public struct Entry: Sendable, Equatable {
        public let kind: Kind
        public var file: Int
        /// Syphon's app, a capture device's uid, a display's uuid, a window's app.
        public var source: String
        /// Syphon's server name, a device's or display's name, a window's title.
        public var name: String
        /// The source's id while it runs (Syphon's directory id); nil once it has gone.
        public var runtimeID: String?
        /// From the project and not seen since the engine started (B69).
        public var gone = false
        /// A capture device's `modelID` (empty for the other kinds): with the name, it finds a device whose uid changed
        /// (a UVC device on another USB port) on its old number.
        public var model = ""
        /// A capture device opened by another app (`isInUseByAnotherApplication`); it is running all the same.
        public var inUse = false
        public var running: Bool { runtimeID != nil }
        /// "App/Server" (a window: "App/Title"), or "App" without a name; a device's or display's name.
        public var label: String { name.isEmpty ? source : kind.nameIsIdentity ? "\(source)/\(name)" : name }
        /// The same source by its persistent identity.
        func same(_ other: Entry) -> Bool { source == other.source && (!kind.nameIsIdentity || name == other.name) }
    }

    private struct State {
        var entries: [Entry] = []
        /// The sources' list as last applied, so a number freed by `adopt` goes to a source waiting for one.
        var running: [Entry] = []
    }
    public let kind: Kind
    private let state = Mutex(State())
    /// This engine's own canvas server, never offered as an input.
    private let excluded: String?
    // start/stop only: they hold the directory observation and the announce timer alive
    private var watcher: SyphonInput?
    private var timer: DispatchSourceTimer?
    private var observers: [any NSObjectProtocol] = []
    /// Runs after every change of numbers, names or running state (any thread); set before `start`.
    public var onChange: (@Sendable () -> Void)?

    /// `numbers`: the project's numbering (B69), taken as gone until they are seen.
    public init(_ kind: Kind, excluding runtimeID: String? = nil, numbers: [Entry] = []) {
        self.kind = kind
        excluded = runtimeID
        _ = adopt(numbers)
    }

    public var entries: [Entry] { state.withLock { $0.entries } }
    /// Running sources without a number, by label: a Syphon server nobody picked yet (B343), or a source past the range,
    /// which gets a number when a forget frees one.
    public var unnumbered: [String] { unnumberedEntries.map(\.label) }
    public var unnumberedEntries: [Entry] {
        state.withLock { s in
            s.running.filter { info in info.runtimeID?.isEmpty == false && !s.entries.contains { $0.runtimeID == info.runtimeID } }
        }
    }
    public func entry(file: Int) -> Entry? { state.withLock { $0.entries.first { $0.file == file } } }

    /// Syphon: follows the directory from now on, and asks every server to announce itself every 5 s while one is
    /// listed as running, so one whose app crashed (no retire notification) is retired within about 11 s.
    public func start(device: MTLDevice) {
        precondition(kind == .syphon, "only Syphon's directory is followed")
        watcher = SyphonInput(device: device) { [weak self] in self?.update() }
        timer = DispatchSource.repeating(every: Self.announceInterval, on: .global(qos: .utility)) { [weak self] in
            guard self?.entries.contains(where: { $0.running }) == true else { return }
            DistributedNotificationCenter.default().postNotificationName(Self.announceRequest, object: nil, userInfo: nil, deliverImmediately: true)
        }
        update()
    }

    /// Capture: follows `AVCaptureDevice.DiscoverySession` on the main run loop, on the connected and disconnected
    /// notifications and every 2 s for `isInUseByAnotherApplication` (no notification tells when another app opens a
    /// device). Lists devices only: no permission is asked.
    public func startCapture() {
        precondition(kind == .capture, "only the capture catalog follows the capture devices")
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external, .continuityCamera, .builtInWideAngleCamera], mediaType: .video, position: .unspecified)
        nonisolated(unsafe) let session = discovery  // read on the main queue only
        let refresh: @Sendable () -> Void = { [weak self] in self?.update(running: Self.captureDevices(session.devices)) }
        observers = [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification].map {
            NotificationCenter.default.addObserver(forName: $0, object: nil, queue: .main) { _ in refresh() }
        }
        // ponytail: in use polled every 2 s; KVO on each device's isInUseByAnotherApplication if that is too slow
        timer = DispatchSource.repeating(every: 2, on: .main) { [weak self] in
            refresh()
            self?.refreshPermissions()
        }
        DispatchQueue.main.async(execute: refresh)
        readPermissions()  // once here, so the feed and readiness never start from a guess
    }

    /// Capture: the camera permission, the screen-recording grant and the microphone permission (LTC, B137) as last read
    /// (the 2 s poll, after an answer). The reads are TCC round trips of tens of milliseconds, so the 10 Hz feed and
    /// readiness read this instead.
    public var permissions: (camera: AVAuthorizationStatus, screen: Bool, microphone: AVAuthorizationStatus) { permissionState.withLock { $0 } }
    private let permissionState = Mutex<(camera: AVAuthorizationStatus, screen: Bool, microphone: AVAuthorizationStatus)>((.notDetermined, false, .notDetermined))

    /// Runs when a permission read differs from the one before (any thread): a grant in System Settings reaches the
    /// engine this way, not only one through `capture.authorize` (B137).
    public var onPermissionsChange: (@Sendable (_ before: (camera: AVAuthorizationStatus, screen: Bool, microphone: AVAuthorizationStatus), _ now: (camera: AVAuthorizationStatus, screen: Bool, microphone: AVAuthorizationStatus)) -> Void)?

    /// Reads the permissions again off the calling thread (after a `capture.authorize` ask, and every 2 s).
    public func refreshPermissions() {
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.readPermissions() }
    }

    private func readPermissions() {
        let read = (
            camera: AVCaptureDevice.authorizationStatus(for: .video), screen: CGPreflightScreenCaptureAccess(),
            microphone: AVCaptureDevice.authorizationStatus(for: .audio)
        )
        let before = permissionState.withLock { state in
            defer { state = read }
            return state
        }
        if before != read { onPermissionsChange?(before, read) }
    }

    static func captureDevices(_ devices: [AVCaptureDevice]) -> [Entry] {
        devices.map {
            Entry(
                kind: .capture, file: 0, source: $0.uniqueID, name: $0.localizedName, runtimeID: $0.uniqueID, model: $0.modelID,
                inUse: $0.isInUseByAnotherApplication)
        }
    }

    /// Screens: the displays `DisplayManager` lists (the engine applies them with `update` on every display change and
    /// rebind), less those an output is bound to (they would show only the engine's excluded windows): such a display
    /// keeps its number as not running, so the number stays stable while it serves as an output.
    public static func screens(_ displays: [DisplayInfo], bound: Set<String>) -> [Entry] {
        displays.filter { !bound.contains($0.uuid) }.map { Entry(kind: .screens, file: 0, source: $0.uuid, name: $0.name, runtimeID: $0.uuid) }
    }

    public func stop() {
        timer?.cancel()
        timer = nil
        watcher = nil
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
    }

    /// Applies `running` (in the order they appeared, `file` unused, another kind's ignored), or Syphon's current
    /// directory when nil. The directory is read under the lock, so two notifications racing on different threads never
    /// apply an older list last (the directory does not call out while it holds its own lock, so this cannot deadlock).
    public func update(running: [Entry]? = nil) {
        let changed = state.withLock { s in
            s.running = (running ?? (kind == .syphon ? Self.syphonDirectory : s.running)).filter { $0.kind == kind && $0.runtimeID != excluded }
            return Self.assign(&s.entries, running: s.running)
        }
        if changed { onChange?() }
    }

    static var syphonDirectory: [Entry] {
        SyphonInput.directoryServers.map(syphonEntry)
    }

    static func syphonEntry(_ info: SyphonInput.ServerInfo) -> Entry {
        Entry(kind: .syphon, file: 0, source: info.appName, name: info.serverName, runtimeID: info.uuid)
    }

    /// Applies the project's numbering (start, a forget, undo, a loaded project); true when anything changed.
    @discardableResult public func adopt(_ numbers: [Entry]) -> Bool {
        let changed = state.withLock { s in
            let adopted = Self.adopt(&s.entries, numbers: numbers.filter { $0.kind == kind })
            return Self.assign(&s.entries, running: s.running) || adopted
        }
        if changed { onChange?() }
        return changed
    }

    /// An entry not running that `numbers` lists is kept or added (gone until it is seen); one it does not list is
    /// forgotten. Running entries move only when `numbers` names each of them exactly once, on numbers of their own (a
    /// renumber, its undo or redo, B137): they then take those numbers. Otherwise (a source missing, or named twice: an
    /// older loaded version, two canvases with one name) a running entry keeps its number: a project entry on its
    /// number is dropped, and so is a new entry with a running source's identity on another number, or that source
    /// would move to the lower of the two at the next restart. The engine then writes the catalog back into the project.
    static func adopt(_ entries: inout [Entry], numbers: [Entry]) -> Bool {
        let before = entries
        var running = entries.filter(\.running)
        let inRange = numbers.filter { $0.kind.files.contains($0.file) }
        // twins (two running sources with one identity, or one named twice) cannot be told apart: they stay where they
        // are; the others move when each is named once, on free numbers of their own
        let twin = running.map { entry in running.filter { $0.same(entry) }.count > 1 || inRange.filter { $0.same(entry) }.count > 1 }
        let fixed = Set(running.indices.filter { twin[$0] }.map { running[$0].file })
        let movers = running.indices.filter { !twin[$0] }
        let named = movers.map { i in inRange.first { $0.same(running[i]) } }
        let targets = named.compactMap { $0?.file }
        if !movers.isEmpty, targets.count == movers.count, Set(targets).count == targets.count, fixed.isDisjoint(with: targets) {
            for (k, i) in movers.enumerated() { running[i].file = targets[k] }
        }
        var next = running
        for entry in numbers where entry.kind.files.contains(entry.file) && !next.contains(where: { $0.file == entry.file }) {
            if let kept = entries.first(where: { $0.file == entry.file && !$0.running && $0.same(entry) }) {
                next.append(kept)  // also a gone twin of a running server (two engines' canvases share a name)
            } else if !running.contains(where: { $0.same(entry) }) {
                // a renumber moves one that is not running: it keeps its gone state (unplugged this session, or never seen)
                let gone = entries.first { !$0.running && $0.same(entry) }?.gone ?? true
                next.append(Entry(kind: entry.kind, file: entry.file, source: entry.source, name: entry.name, gone: gone, model: entry.model))
            }
        }
        entries = next.sorted { $0.file < $1.file }
        return entries != before
    }

    /// `numbers` with `server` on the lowest free number of its kind, as a pick gives it (`syphon.number`, B343); nil when
    /// every number is taken.
    public static func picking(_ server: Entry, in numbers: [Entry]) -> [Entry]? {
        guard let file = server.kind.files.first(where: { file in !numbers.contains { $0.file == file } }) else { return nil }
        return numbers + [Entry(kind: server.kind, file: file, source: server.source, name: server.name)]
    }

    /// The numbering rules; true when anything changed. Sources back by identity first, then (capture) a device whose
    /// model and name match exactly one entry not running takes that number and the entry its new uid, then the others
    /// get the lowest free number in the order they appeared, except Syphon servers (B343).
    static func assign(_ entries: inout [Entry], running: [Entry]) -> Bool {
        let before = entries
        let alive = Set(running.compactMap(\.runtimeID))
        for i in entries.indices where entries[i].runtimeID.map({ !alive.contains($0) }) ?? false {
            entries[i].runtimeID = nil
            entries[i].inUse = false
        }
        var waiting: [Entry] = []
        for info in running {
            guard let id = info.runtimeID, !id.isEmpty else { continue }
            if let i = entries.firstIndex(where: { $0.runtimeID == id }) {
                entries[i].source = info.source  // a rename (SyphonServerUpdate) keeps the number
                entries[i].name = info.name
                entries[i].inUse = info.inUse
            } else if let i = entries.firstIndex(where: { $0.runtimeID == nil && $0.same(info) }) {
                entries[i].runtimeID = id
                entries[i].name = info.name  // a device renamed while gone (Syphon's name is its identity: unchanged)
                entries[i].gone = false
                entries[i].inUse = info.inUse
                if !info.model.isEmpty { entries[i].model = info.model }
            } else {
                waiting.append(info)
            }
        }
        for info in waiting {
            // exactly one candidate on both sides: one entry not running, one newcomer with this model and name
            let twins = info.model.isEmpty ? [] : entries.indices.filter { entries[$0].runtimeID == nil && entries[$0].model == info.model && entries[$0].name == info.name }
            let newcomers = waiting.filter { $0.model == info.model && $0.name == info.name }.count
            if twins.count == 1 && newcomers == 1 {
                let i = twins[0]
                entries[i].source = info.source  // the device's new uid (another USB port)
                entries[i].runtimeID = info.runtimeID
                entries[i].gone = false
                entries[i].inUse = info.inUse
            } else if info.kind != .syphon, let file = info.kind.files.first(where: { file in !entries.contains { $0.file == file } }) {
                var entry = info
                entry.file = file
                entries.append(entry)
                entries.sort { $0.file < $1.file }
            }
            // past the range a new source gets none (`unnumbered`) until a forget frees one; a Syphon server none until it
            // is picked (B343: the project then names it, and it is back by identity above)
        }
        return entries != before
    }
}
