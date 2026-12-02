// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import CoreServices
import Foundation
import FanousCore
import Logging
import Synchronization

/// One entry of the library (DESIGN.md §8.1): a numbered file, a sequence
/// directory, or something invalid that the Media screen shows in red.
public struct LibraryItem: Codable, Sendable, Equatable, Identifiable {
    public enum Kind: String, Codable, Sendable { case movie, still, sequence, other }
    public enum Status: String, Codable, Sendable { case playable, needsTranscode, invalid, unreadable, probing }

    public var id: String { path }
    public var folder: Int
    public var file: Int?  // nil = invalid name
    public var name: String
    public var path: String
    public var kind: Kind
    public var status: Status
    public var reason: String?  // why invalid / unreadable
    public var metadata: MediaMetadata?
    public var thumbnail: String?  // file name in the cache's thumbnails directory
    public var modified: Double
    public var size: Int
}

public struct MediaMetadata: Codable, Sendable, Equatable {
    public var width = 0
    public var height = 0
    public var frameRate = 0.0
    public var duration = 0.0
    public var codec = ""  // four-character code or "png" etc.
    public var hasAlpha = false
    public var audioChannels = 0
    public var audioSampleRate = 0.0
    public var frameCount = 0
    /// The track carries a rotation/flip (`preferredTransform`); the decoder ignores it, so ingest must bake it in.
    public var rotated: Bool?
    /// Non-square pixels (B146): `width` is the shown width (`naturalSize` has the ratio in), the file holds `width / pixelAspect` columns. nil = 1.
    public var pixelAspect: Double?
}

extension CGAffineTransform {
    /// Anything but identity and pure translation.
    var rotatesOrFlips: Bool { !(a == 1 && b == 0 && c == 0 && d == 1) }
}

public struct LibraryFolder: Codable, Sendable, Equatable {
    public var number: Int?  // nil = invalid folder name
    public var name: String
    public var path: String
    public var items: [LibraryItem]
}

public struct LibrarySnapshot: Codable, Sendable, Equatable {
    public var root: String
    public var rootExists: Bool
    public var folders: [LibraryFolder]
    public var scannedAt: Double
    public var fileCount: Int
    public var invalidCount: Int

    /// A ProRes movie the engine can play is in the library (B389: the decoder warm-up is for those).
    var holdsProRes: Bool {
        folders.contains { $0.items.contains { $0.status == .playable && MovieSource.proResCodecs.contains(makeFourCC($0.metadata?.codec ?? "")) } }
    }

    public static let empty = LibrarySnapshot(root: "", rootExists: false, folders: [], scannedAt: 0, fileCount: 0, invalidCount: 0)

    /// For clients below operator (B25): no root, and paths relative to it (still unique, so UI keys keep working).
    public func redacted() -> LibrarySnapshot {
        func relative(_ path: String) -> String { path.hasPrefix(root + "/") ? String(path.dropFirst(root.count + 1)) : URL(fileURLWithPath: path).lastPathComponent }
        var copy = self
        copy.root = ""
        for f in copy.folders.indices {
            copy.folders[f].path = relative(copy.folders[f].path)
            for i in copy.folders[f].items.indices { copy.folders[f].items[i].path = relative(copy.folders[f].items[i].path) }
        }
        return copy
    }
}

/// Library index: numbered folders and files under one root, kept current
/// with FSEvents, metadata and thumbnails cached per path + mtime + size.
/// Resolution for the media loader is a dictionary lookup under a mutex.
public final class LibraryIndex: @unchecked Sendable {
    public static let movieExtensions: Set<String> = ["mov", "mp4", "m4v", "avi", "mkv", "mxf"]

    /// Common video containers listed since B161, so none is skipped without a word; the probe then says needs transcode
    /// or unreadable. Fixed, not the system's type list: that one grows with installed apps (VLC adds `.vob`), and a listed
    /// numbered file is a CITP/MSEX element, so every Mac must list the same files. A TypeScript `.ts` shows as unreadable.
    static let lateMovieExtensions: Set<String> = [
        "webm", "mpg", "mpeg", "m2ts", "mts", "ts", "wmv", "flv", "3gp", "3g2", "ogv", "vob", "dv", "qt", "m2v", "f4v", "asf", "divx",
    ]
    /// The containers AVFoundation reads: a "Cannot Open" in one of these is a damaged file, not the container.
    static let avFoundationContainers: Set<String> = ["mov", "mp4", "m4v"]
    /// Why `url` did not open, as a client may see it: "Cannot Open" for a container AVFoundation has no reader for told
    /// nothing (B161); the library and a failed ingest job say the same (B194). `/api/library` and `live.ingest` reach
    /// monitors: no file path (B25). The library caches this text: reword it and bump `reasonsVersion` (B220).
    static func openFailureText(_ error: Error, _ url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        if let error = error as? AVError, error.code == .fileFormatNotRecognized, !ext.isEmpty, !avFoundationContainers.contains(ext) {
            return "AVFoundation cannot open .\(ext) files"
        }
        return error.clientText
    }
    /// The codecs `MovieSource` plays, as the fourCC strings of `Metadata.codec`.
    static let playableCodecs = Set(MovieSource.proResCodecs.union(MovieSource.hapCodecs.keys).map(fourCCString))

    public let root: URL
    public let cacheDirectory: URL
    private let logger: Logger
    private let state = Mutex(State())
    private let probeWake = DispatchSemaphore(value: 0)
    private let probeExited = DispatchSemaphore(value: 0)
    private let running = Atomic<Bool>(false)
    private var probeThread: Thread?
    /// B389: a scan or a probe that shows a ProRes movie that plays starts the decoder warm-up (once per process). The
    /// engine sets it; a test's index leaves the decoder alone. A `replacement(root:)` takes it over.
    public var warmsDecoders: Bool {
        get { warms.load(ordering: .relaxed) }
        set { warms.store(newValue, ordering: .relaxed) }
    }
    private let warms = Atomic<Bool>(false)  // set on the engine's thread, read on the scan and probe threads
    /// How long `stop()` waits for a probe in flight; shortened by a test only.
    var joinTimeout: DispatchTimeInterval = .seconds(10)
    /// B328: the longest a probed entry waits for the cache write; lengthened by a test only.
    var saveInterval: TimeInterval = 2
    /// B430: a file modified less than this long ago is still being written (a Finder copy, an export): it is probed once
    /// its date is this old (every write moves it), so a copy is read once, whole, not at every scan while it grows.
    /// Shortened by a test only.
    var settleTime: TimeInterval = 2
    /// B430: the uptime clock the settle rule reads, around each file's stat; replaced by a test only.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    /// Cache writes and the bytes they wrote, for the tests (B328).
    let cacheWrites = Atomic<Int>(0), cacheBytes = Atomic<Int>(0)
    /// Show mode (DESIGN.md §14), set by the engine from `showMode.onChange`: cache writes and pruning wait (B328) and
    /// probes make no thumbnail (B325). Turning it off wakes the library thread, which writes what waited, and rescans
    /// when a thumbnail was left out, which probes those files again with theirs.
    public var paused: Bool {
        get { pausedFlag.load(ordering: .sequentiallyConsistent) }
        set {
            pausedFlag.store(newValue, ordering: .sequentiallyConsistent)
            guard !newValue else { return }
            probeWake.signal()
            // a Rescan pressed in show mode reads the unreadable files now (B216)
            if thumbnailsDeferred.exchange(false, ordering: .sequentiallyConsistent) || reprobeUnreadable.load(ordering: .relaxed) { scheduleRescan() }
        }
    }
    private let pausedFlag = Atomic<Bool>(false), thumbnailsDeferred = Atomic<Bool>(false)
    /// The first incomplete scan is logged (B328: nothing is pruned while scans stay incomplete).
    private let warnedIncomplete = Atomic<Bool>(false)
    /// Replaced (B51): set under `writeLock` after its last write, so no write of it lands after the replacement read the
    /// cache (which would bring back what the replacement pruned).
    private let retired = Atomic<Bool>(false)
    /// Runs between taking the entries and writing the file, for the tests (B328: holds a write in flight).
    var beforeWrite: (@Sendable () -> Void)?
    private var stream: FSEventStreamRef?
    /// The path FSEvents watches (`watchPath(root)`, set in `watch()`): events carry real paths under it.
    private var watchedPath = ""
    /// Rescans made, for the tests (B329).
    let rescans = Atomic<Int>(0)
    /// Probes made, for the tests (B430).
    let probes = Atomic<Int>(0)
    private let eventQueue = DispatchQueue(label: "org.fanous.library.fsevents", qos: .utility)
    /// When the pending rescan runs (eventQueue only); nil: none pending.
    private var rescanDue: DispatchTime?
    /// B216: set by an explicit Rescan; the next scan out of show mode probes the files cached as unreadable again (a
    /// permission fixed since, a volume that was slow), not every scan: a folder of files macOS cannot open would be read
    /// at every change. In show mode it waits: a bulk re-read on the volume the show plays from (B325 reads new files only).
    private let reprobeUnreadable = Atomic<Bool>(false)
    /// Probes queued by the last scan and not taken yet, for the tests (B430).
    var pendingProbeCount: Int { state.withLock { $0.pendingProbes.count } }
    public var onChange: (@Sendable () -> Void)?
    /// Makes thumbnails (needs the GPU decoders); installed by the engine. Returns the written file name.
    public var thumbnailer: (@Sendable (URL, MediaMetadata, LibraryItem.Kind) -> String?)?

    struct State {
        var snapshot = LibrarySnapshot.empty
        var byKey: [MediaKey: String] = [:]
        var cache: [String: CacheEntry] = [:]  // key = path|mtime|size
        /// By path, with the cache key the scan listed it under: a probe whose file changed since is skipped (B430).
        var pendingProbes: [(path: String, key: String)] = []
        /// B430: the files the last scan found still being written.
        var waiting: Set<String> = []
        /// B430: per waiting file, the listing it is compared with (system uptime, size, date), replaced only when the file
        /// changed: it settles at a scan that finds it as that listing at least `settleTime` later, never at a scan sooner.
        var settling: [String: (since: TimeInterval, size: Int, modified: Double)] = [:]
        /// B267: the cache key that was in work when the engine stopped before this start, and how often that happened.
        var stoppedIn: (key: String, stops: Int)?
        /// B328: cache changes since the last write, and when that was (system uptime).
        var unsaved = 0
        var savedAt = ProcessInfo.processInfo.systemUptime
        /// B328: the last scan listed every folder it found; a failed listing (a volume grant reset, EIO) prunes nothing.
        var scanComplete = false
        /// B325: what a probe in show mode read, without its thumbnail, by cache key: a scan takes it as a hit, so the file
        /// keeps resolving (also when show mode is left and entered again before the re-probe); out of show mode the scan
        /// also queues it for the probe that makes its thumbnail, which moves it to `cache`. Never written to the cache file.
        var deferred: [String: CacheEntry] = [:]
        /// B348: the cache keys a layer or a mask was decoding when the engine stopped before this start, and how often.
        var decodeStops: [String: Int] = [:]
        /// B440: the same for a layer's decode call that ran long (a marker of the hang kind), counted apart: an open stop
        /// and a hang stop of a file are two different failures, not two of one.
        var hangStops: [String: Int] = [:]
        /// B348: the decode markers this index wrote that are still in work (`stop()` removes them: no blame for our own stop).
        var decodeMarkers: Set<URL> = []
        /// B348: `stop()` has begun; a decode after it writes no marker (the loader runs on until the process exits).
        var stopped = false
        /// B430: a probe landed since `scannedAt` was last stamped; the drain stamps it, so clients refetch the results once.
        var probedSinceStamp = false
    }

    /// B220: the wording of the probe's reason texts. A cached entry that carries a reason is probed again once when the
    /// version it was written with is not this one (a cache from before this field has none); entries without a reason
    /// are not stale and keep their hit and thumbnail. BUMP THIS whenever a reason text changes. The texts are made in
    /// `probe` (still, movie, sequence and unknown-type reasons) and in `openFailureText` (the movie open failure, also
    /// used by the ingest queue), and in `loadCache` (`stoppedTwice`). An entry with `stoppedTwice` is never stale (B267): a
    /// re-probe after an update would cost two more stops of the engine per such file; it goes when the file changes.
    /// Rewording `stoppedTwice` itself makes the old entries stale, with that cost. BUMP IT ALSO when `playableCodecs`
    /// changes: a file cached as needing a transcode keeps that reason until it is probed again (2: `Hap7`, B341).
    static let reasonsVersion = 2
    static let stoppedTwice = "the engine stopped twice while reading it: replace or re-save the file to try again"

    struct CacheEntry: Codable {
        var metadata: MediaMetadata?; var thumbnail: String?; var status: LibraryItem.Status; var reason: String?
        var reasonsVersion: Int?  // nil = no reason, or written before B220
    }

    /// B267: the file in work on the library thread, written before its probe and thumbnail and removed after, so the next
    /// start knows which file was in work when the engine stopped. `stops`: how often that happened before this probe.
    /// `hang` (B440): a layer's decode call that ran long, counted in `hangStops`; nil (every other marker, and the files of
    /// engines before B440) counts in `decodeStops`.
    struct ProbeMarker: Codable { var path: String; var key: String; var stops: Int; var hang: Bool? = nil }

    /// `readsStopMarker`: only the index made at engine start reads a probe marker as a stop of the engine (B267); a
    /// replacement made while the engine runs (B51) would read the live marker of the index it replaces.
    public init(root: URL, cacheDirectory: URL, logger: Logger, readsStopMarker: Bool = true) {
        self.root = root
        self.cacheDirectory = cacheDirectory
        self.logger = logger
        state.withLock { $0.snapshot.root = root.path }
        loadCache(readsStopMarker: readsStopMarker)
    }

    // MARK: Public

    public var snapshot: LibrarySnapshot { state.withLock { $0.snapshot } }

    /// Path for a DMX folder/file pair; nil = not present or not playable (DESIGN.md §7.4).
    public func resolve(_ key: MediaKey) -> URL? { state.withLock { $0.byKey[key] }.map { URL(fileURLWithPath: $0) } }

    /// The valid item numbered `key` in the last scan, whatever its probe says.
    public func item(_ key: MediaKey) -> LibraryItem? {
        snapshot.folders.first { $0.number == key.folder }?.items.first { $0.file == key.file && $0.status != .invalid }
    }

    /// B299: the cache key (path, mtime, size) of the file numbered `key` while it is playable; nil while it is not (being
    /// probed, unreadable, gone). A layer's failed open is opened again when it changes: a file replaced while its open ran
    /// is listed as probing first, and its stamp then must not equal the one it has once it plays.
    public func playableStamp(_ key: MediaKey) -> String? { item(key).flatMap { $0.status == .playable ? Self.cacheKey($0) : nil } }

    /// The still numbered `key` for an image mask (DESIGN.md §9.10 item 5), also while it is probed again after a save,
    /// when `resolve` has none (the mask reads the file itself, and its stamp sees the change); nil when there is none or
    /// it is not a still, or the engine stopped twice while reading it (B267: a mask is decoded at every start).
    public func still(_ key: MediaKey) -> URL? {
        item(key).flatMap { $0.kind == .still && $0.reason != Self.stoppedTwice ? URL(fileURLWithPath: $0.path) : nil }
    }

    public func start() {
        running.store(true, ordering: .relaxed)
        rescan()  // before the thread: its first pass must see the queue, or it takes it as drained and drops a kept marker (B267)
        let thread = Thread { [self] in probeLoop() }
        thread.name = "org.fanous.library"
        thread.qualityOfService = .utility
        thread.start()
        probeThread = thread
        watch()
    }

    /// Stops the watcher and joins the probe thread (a probe in flight finishes first), so nothing runs afterwards.
    public func stop() {
        state.withLock { $0.stopped = true }  // first: a decode that starts from here writes no marker (B348)
        guard running.exchange(false, ordering: .relaxed) else { return }
        probeWake.signal()
        // B267: a probe still running after the wait is cut off by a stop of our own (exit follows), not a crash: no blame
        if probeExited.wait(timeout: .now() + joinTimeout) == .timedOut { try? FileManager.default.removeItem(at: markerFile) }
        for marker in state.withLock({ $0.decodeMarkers }) { try? FileManager.default.removeItem(at: marker) }  // B348, as above
        // B328: what waited for the write, also in show mode (the engine stops); a replaced index wrote in `replacement`
        if state.withLock({ $0.unsaved > 0 }) { saveCache() }
        probeThread = nil  // its block holds the index: a replaced index (B51) must be freed
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    /// B348: `body` decodes the library file at `url` outside the library thread (an image mask), under a marker
    /// (`beginDecoding`) removed when it returns or throws.
    public func decoding<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let marker = beginDecoding(url)
        defer { marker?.end() }
        return try body()
    }

    /// B348, B440: a decode of the library file at `url` outside the library thread (a layer's open and its first frames, a
    /// decode call that runs long, an image mask) begins: a marker is written now and removed by `end()`, so the next start
    /// knows the file was in work when the engine stopped: like a probe (B267), the second such stop lists it as unreadable
    /// until it changes, and a layer or a mask no longer gets it. Nil for a file that is not in the library (a scene's own
    /// path) and after `stop()`. `hang` (B440): a layer's decode call that runs long, with its own count (`hangStops`).
    public func beginDecoding(_ url: URL, hang: Bool = false) -> DecodeMarker? {
        guard let item = state.withLock({ s in s.snapshot.folders.lazy.flatMap(\.items).first { $0.path == url.path } }) else { return nil }
        let key = Self.cacheKey(item)
        let file = decodingDirectory.appending(path: "\(UUID().uuidString).json")
        // the first-stop count holds until a decode of the file comes through (`end`), as the probe's is used once (B267):
        // decodes at the same time (two layers, a mask and a layer) all carry it, a later one starts from 0 again
        let stops = state.withLock { s -> Int? in
            guard !s.stopped else { return nil }
            s.decodeMarkers.insert(file)
            return (hang ? s.hangStops[key] : s.decodeStops[key]) ?? 0
        }
        guard let stops else { return nil }  // after stop(): a stop of our own follows, no blame
        try? FileManager.default.createDirectory(at: decodingDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(ProbeMarker(path: item.path, key: key, stops: stops, hang: hang ? true : nil)).write(to: file)
        if state.withLock({ $0.stopped }) { try? FileManager.default.removeItem(at: file) }  // stop()'s sweep ran before the write
        return DecodeMarker(index: self, url: url, file: file, key: key, hang: hang)
    }

    /// A decode in work under a marker file (`beginDecoding`).
    public final class DecodeMarker: Sendable {
        let index: LibraryIndex
        /// The library file decoded.
        public let url: URL
        let file: URL
        let key: String
        let hang: Bool
        private let ended = Atomic<Bool>(false)

        init(index: LibraryIndex, url: URL, file: URL, key: String, hang: Bool) {
            (self.index, self.url, self.file, self.key, self.hang) = (index, url, file, key, hang)
        }

        /// Removes the marker; only the first call counts. `clean`: the decode came through (or threw), so the engine did not
        /// stop in it and its kind's stop count is used up; false (B440: a layer's decoder stopped or capped before its first
        /// frames) leaves it for the file's next decode. A long call that returned is never clean: it proves no decode.
        public func end(clean: Bool = true) {
            guard !ended.exchange(true, ordering: .relaxed) else { return }
            try? FileManager.default.removeItem(at: file)
            index.state.withLock { s in
                s.decodeMarkers.remove(file)
                if clean, !hang { s.decodeStops[key] = nil }
            }
        }

        /// A marker of the hang kind on the same file, from the same index (B440: a decode call of the layer that runs long
        /// after the open's marker went), with the file's hang count at that moment.
        public func again() -> DecodeMarker? { index.beginDecoding(url, hang: true) }

        /// B440: a playback of the file decoded its first frames and stopped with no long call: the hang count is used up.
        public func playedWithoutLongCall() { index.state.withLock { _ = $0.hangStops.removeValue(forKey: key) } }
    }

    /// After a scan or a probe pass, on the thread that made it.
    private func changed() {
        if warmsDecoders, !DecoderWarmUp.hasStarted, snapshot.holdsProRes { DecoderWarmUp.startOnce(logger: logger) }
        onChange?()
    }

    /// B51: an index on another root with this one's cache, thumbnailer and change hook, started (scanned). This one
    /// keeps running until the caller has swapped them and calls `stop()` (FSEvents released, probe thread joined).
    /// The cache is keyed by absolute path and shared, so switching back to a root probed before needs no new probes.
    public func replacement(root: URL) -> LibraryIndex {
        // B328: this index's last write before the replacement reads the cache; none after, which would bring back entries
        // the replacement pruned (their thumbnails deleted). What this index probes from now on is probed again when needed.
        Self.writeLock.withLock { _ in
            if state.withLock({ $0.unsaved > 0 }) { saveCacheLocked() }
            retired.store(true, ordering: .relaxed)
        }
        let next = LibraryIndex(root: root, cacheDirectory: cacheDirectory, logger: logger, readsStopMarker: false)
        next.thumbnailer = thumbnailer
        next.onChange = onChange
        next.warmsDecoders = warmsDecoders
        next.paused = paused
        next.start()
        return next
    }

    /// The replacement was refused after `replacement(root:)` (B51): this index stays the engine's and writes again.
    public func keep() {
        retired.store(false, ordering: .relaxed)
        probeWake.signal()  // its drain writes what it probed while retired
    }

    /// Why `path` cannot be the library root (B51); nil when it is an existing, readable folder.
    public static func rootProblem(_ path: String) -> String? {
        var isDirectory: ObjCBool = false
        guard path.hasPrefix("/") else { return "the library root must be an absolute path" }
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return "\(path) does not exist" }
        guard isDirectory.boolValue else { return "\(path) is not a folder" }
        guard (try? FileManager.default.contentsOfDirectory(atPath: path)) != nil else { return "\(path) cannot be read" }
        return nil
    }

    /// Full rescan of the root (fast: directory listings only; probes run on the library thread afterwards).
    public func rescan() {
        let fm = FileManager.default
        var folders: [LibraryFolder] = []
        var byKey: [MediaKey: String] = [:]
        var fileCount = 0, invalidCount = 0
        var probes: [(path: String, key: String)] = []
        let rootExists = fm.fileExists(atPath: root.path)
        var complete = true  // B328: every listing and stat below answered
        func list(_ url: URL) -> [String] {
            do { return try fm.contentsOfDirectory(atPath: url.path).filter { !$0.hasPrefix(".") && !$0.hasPrefix("_") } } catch {
                complete = false
                return []
            }
        }
        // plain code-point order decides who wins a duplicate number ("012_Show" before "12_Dup"): deterministic on every machine
        let folderNames = list(root).sorted()
        var seenFolders: Set<Int> = []
        let inShow = paused
        let now = Date().timeIntervalSince1970
        var waiting: Set<String> = []  // B430: written to now, not probed yet
        var settling: [String: (since: TimeInterval, size: Int, modified: Double)] = [:]
        let reprobe = !inShow && reprobeUnreadable.exchange(false, ordering: .relaxed)
        let prefix = root.path + "/"
        let (cache, deferred, last, lastSettling, forgotten) = state.withLock { s in
            // B216: the unreadable entries of this root leave the cache, so this scan and every later one probes them until
            // a probe writes the new entry (a later scan does not take the old entry and drop them from the queue). Not
            // those the engine stopped on twice (B267); a stop during a re-probe is counted by the probe marker as ever.
            var forgotten = 0
            if reprobe {
                s.cache = s.cache.filter { key, entry in
                    let keep = !key.hasPrefix(prefix) || entry.status != .unreadable || entry.reason == Self.stoppedTwice
                    if !keep { forgotten += 1 }
                    return keep
                }
            }
            return (s.cache, s.deferred, s.snapshot, s.settling, forgotten)
        }
        if reprobe { logger.info("library rescan reads the unreadable files again", metadata: ["files": "\(forgotten)"]) }
        // B430: size and date of each file in the last scan; one that differs is being written, whatever its date says (a
        // server clock that is off, a date set only at close, a 2 s date resolution). A file the last scan did not list is
        // judged by its date alone: on such a volume a partial new file is probed at its first scan, and waits from the
        // next scan that sees it grow

        let lastSeen = Dictionary(last.folders.lazy.flatMap(\.items).map { ($0.path, ($0.size, $0.modified)) }, uniquingKeysWith: { first, _ in first })
        for folderName in folderNames {
            let folderURL = root.appending(path: folderName)
            guard let isDirectory = (try? folderURL.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory else {
                complete = false
                continue
            }
            guard isDirectory else { continue }
            var number = Self.prefixNumber(folderName)
            var folderReason: String?
            if let n = number, !seenFolders.insert(n).inserted {
                folderReason = "duplicate folder number \(n)"
                number = nil
            } else if number == nil {
                folderReason = "no 1–255 prefix"
            }
            var items: [LibraryItem] = []
            var seenFiles: Set<Int> = []
            // a late movie (B161, a regular file) claims its number after everything else: one that shares a number with an
            // entry listed before B161 is the duplicate, so a show's folder/file numbers stay what they were
            let entries = list(folderURL)
                .compactMap { name -> (name: String, values: URLResourceValues, late: Bool, seen: ClosedRange<TimeInterval>)? in
                    let url = folderURL.appending(path: name)
                    // B430: the uptime just before and just after the stat: a settle age is judged from before (never more
                    // than it was), a new listing is dated after (never earlier); on a slow volume a scan reaches a file
                    // seconds after it started
                    let before = uptime()
                    guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .fileSizeKey]) else {
                        complete = false
                        return nil
                    }
                    return (name, values, values.isDirectory != true && Self.lateMovieExtensions.contains(url.pathExtension.lowercased()), before...max(before, uptime()))
                }
                .sorted { ($0.late ? 1 : 0, $0.name) < ($1.late ? 1 : 0, $1.name) }
            for (name, values, late, seen) in entries {
                let url = folderURL.appending(path: name)
                let isDirectory = values.isDirectory == true
                let ext = url.pathExtension.lowercased()
                let kind: LibraryItem.Kind =
                    isDirectory ? .sequence : StillSource.extensions.contains(ext) ? .still
                    : Self.movieExtensions.contains(ext) || late ? .movie : .other
                if kind == .other && !isDirectory { continue }  // sidecars, text files: not media
                let modified = values.contentModificationDate?.timeIntervalSince1970 ?? 0
                let size = values.fileSize ?? 0
                var item = LibraryItem(
                    folder: number ?? 0, file: Self.prefixNumber(name), name: name, path: url.path, kind: kind, status: .probing, reason: nil,
                    metadata: nil, thumbnail: nil, modified: modified, size: size)
                fileCount += 1
                if let reason = folderReason {
                    item.status = .invalid
                    item.reason = "folder: \(reason)"
                } else if item.file == nil {
                    item.status = .invalid
                    item.reason = "no 1–255 prefix"
                } else if !seenFiles.insert(item.file!).inserted {
                    item.status = .invalid
                    item.reason = "duplicate file number \(item.file!)"
                    item.file = nil
                }
                if item.status == .invalid {
                    invalidCount += 1
                } else if let cached = cache[Self.cacheKey(item)] ?? deferred[Self.cacheKey(item)], cached.reason == nil || cached.reasonsVersion == Self.reasonsVersion || cached.reason == Self.stoppedTwice {
                    item.metadata = cached.metadata
                    item.thumbnail = cached.thumbnail
                    item.status = cached.status
                    item.reason = cached.reason
                    if !inShow, cache[Self.cacheKey(item)] == nil { probes.append((url.path, Self.cacheKey(item))) }  // playable while its thumbnail waits
                } else if let wait = settleWait(
                    size: size, modified: modified, now: now, seen: seen, compared: lastSettling[url.path], last: lastSeen[url.path])
                {
                    // "probing" until a scan finds it settled (scheduled below)
                    waiting.insert(url.path)
                    settling[url.path] = wait
                } else {
                    probes.append((url.path, Self.cacheKey(item)))
                }
                if item.status == .playable, let n = number, let f = item.file { byKey[MediaKey(folder: n, file: f)] = url.path }
                items.append(item)
            }
            items.sort { ($0.file ?? 999, $0.name) < ($1.file ?? 999, $1.name) }
            folders.append(LibraryFolder(number: number, name: folderName, path: folderURL.path, items: items))
        }
        folders.sort { ($0.number ?? 999, $0.name) < ($1.number ?? 999, $1.name) }
        var snapshot = LibrarySnapshot(root: root.path, rootExists: rootExists, folders: folders, scannedAt: Date().timeIntervalSince1970, fileCount: fileCount, invalidCount: invalidCount)
        rescans.wrappingAdd(1, ordering: .relaxed)
        // B329: a scan that finds what the last one left keeps its `scannedAt`; every client refetches `/api/library` on a new one
        let same = state.withLock { s in
            var unchanged = snapshot
            unchanged.scannedAt = s.snapshot.scannedAt
            // a file that starts or stops being written is a change (the scan that finds it settled queues its probe)
            let same = s.snapshot.scannedAt != 0 && s.waiting == waiting && Self.growthHidden(unchanged, waiting) == Self.growthHidden(s.snapshot, waiting)
            if same { snapshot = unchanged }
            s.snapshot = snapshot
            s.waiting = waiting
            s.settling = settling
            s.byKey = byKey
            s.pendingProbes = probes
            s.scanComplete = complete
            return same
        }
        if !complete, rootExists, !warnedIncomplete.exchange(true, ordering: .relaxed) {
            logger.warning("a library folder or file could not be read: the cache is not pruned until a scan reads them all", metadata: ["root": "\(root.path)"])
        }
        if !waiting.isEmpty, running.load(ordering: .relaxed) { scheduleRescan(after: settleTime) }  // B430: probed once settled
        if !same {
            logger.info("library scanned", metadata: ["root": "\(root.path)", "folders": "\(folders.count)", "files": "\(fileCount)", "invalid": "\(invalidCount)", "toProbe": "\(probes.count)"])
            changed()
        }
        probeWake.signal()  // also with nothing to probe: the drain prunes what this scan no longer lists (B328)
    }

    /// B430: the listing a file still being written is compared with from now on, nil when it has settled. It waits while
    /// its date is less than `settleTime` old (or up to that much ahead: a write since `now` was taken; one further ahead,
    /// another machine's clock, is not waited for), while its size or date differs from the listing it was compared with
    /// (or, waiting for the first time, from the last scan's), and until that listing is `settleTime` old on the uptime
    /// clock, stat to stat: a scan brought forward (an event, a Rescan) right after another settles nothing. `seen`: the
    /// uptime around this stat; a new listing is dated at its end, the age judged at its start. A file the last scan did
    /// not list, with an old date, settles at once.
    private func settleWait(
        size: Int, modified: Double, now: Double, seen: ClosedRange<TimeInterval>, compared: (since: TimeInterval, size: Int, modified: Double)?,
        last: (Int, Double)?
    ) -> (since: TimeInterval, size: Int, modified: Double)? {
        let fresh = (-settleTime..<settleTime).contains(now - modified)
        if let compared, compared.size == size, compared.modified == modified {
            return fresh || seen.lowerBound - compared.since < settleTime ? compared : nil
        }
        return fresh || compared != nil || last.map({ $0 != (size, modified) }) == true ? (seen.upperBound, size, modified) : nil
    }

    /// B430: `snapshot` with the size and date of the files in `waiting` that it lists as probing left out, so a file that
    /// grows while it is written is no change (no new `scannedAt`, every client would refetch `/api/library` at each scan);
    /// its appearing and the scan that finds it settled are (`rescan` compares the waiting sets too).
    static func growthHidden(_ snapshot: LibrarySnapshot, _ waiting: Set<String>) -> LibrarySnapshot {
        guard !waiting.isEmpty else { return snapshot }
        var copy = snapshot
        for f in copy.folders.indices {
            for i in copy.folders[f].items.indices where copy.folders[f].items[i].status == .probing && waiting.contains(copy.folders[f].items[i].path) {
                (copy.folders[f].items[i].size, copy.folders[f].items[i].modified) = (0, 0)
            }
        }
        return copy
    }

    /// Leading 1–3 digits (1–255) followed by a non-digit or the end: "012_Show" → 12.
    public static func prefixNumber(_ name: String) -> Int? {
        let digits = name.prefix { $0.isASCII && $0.isNumber }
        guard !digits.isEmpty, digits.count <= 3, let n = Int(digits), (1...255).contains(n) else { return nil }
        return n
    }

    // MARK: Probing (library thread)

    /// The trailing version re-probes every file once when the metadata gains a field (v2: `pixelAspect`, B146). Bumping it
    /// also re-probes the files marked `stoppedTwice` (B267): each can stop the engine twice more before it is marked again.
    static func cacheKey(_ item: LibraryItem) -> String { "\(item.path)|\(Int(item.modified))|\(item.size)|v2" }

    private func probeLoop() {
        while running.load(ordering: .relaxed) {
            guard let next = state.withLock({ $0.pendingProbes.isEmpty ? nil : $0.pendingProbes.removeFirst() }) else {
                // B267: nothing in work, so a marker kept from the last stop (its file changed or went) blames no one
                try? FileManager.default.removeItem(at: markerFile)
                prune()
                // B430: the probes' results reach the clients that refetch on `scannedAt` (Layers, Outputs: a file that became
                // playable), once per batch; a file probed seconds after its scan (it was still being written) too
                state.withLock { s in
                    guard s.probedSinceStamp else { return }
                    s.probedSinceStamp = false
                    s.snapshot.scannedAt = Date().timeIntervalSince1970
                }
                saveCacheIfDue(drained: true)
                probeWake.wait()
                continue
            }
            autoreleasepool { probe(URL(fileURLWithPath: next.path), listedAs: next.key) }
        }
        probeExited.signal()
    }

    /// `listedAs`: the cache key the scan queued it under; a file a later scan found changed (being written again) is not
    /// read here: that scan decides (B430).
    func probe(_ url: URL, listedAs listed: String) {
        guard let item = state.withLock({ s in s.snapshot.folders.lazy.flatMap(\.items).first { $0.path == url.path } }) else { return }
        let key = Self.cacheKey(item)
        guard key == listed else { return }
        probes.wrappingAdd(1, ordering: .relaxed)
        let stops = state.withLock { s -> Int in
            guard let stoppedIn = s.stoppedIn, stoppedIn.key == key else { return 0 }
            s.stoppedIn = nil  // read once: a second probe of the file (a rescan meanwhile) starts from 0 again
            return stoppedIn.stops
        }
        // ponytail: one small file written and removed per probe; not atomic, a torn
        // marker reads as none (the file is then not blamed). One marker per cache directory: while the root is replaced
        // (B51) two indexes probe on two threads, the marker names whichever file was written last and either removes it, so a
        // stop in that window can count against the other index's file (once: the second count needs another stop in it).
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(ProbeMarker(path: item.path, key: key, stops: stops)).write(to: markerFile)
        defer { try? FileManager.default.removeItem(at: markerFile) }
        var entry = CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: nil)
        // B220: every reason text below (and `openFailureText`) is cached; bump `reasonsVersion` when one is reworded
        switch item.kind {
        case .still:
            if let metadata = Self.probeStill(url) {
                entry.metadata = metadata
                entry.status = .playable
            } else {
                entry.reason = "cannot read image"
            }
        case .movie:
            do {
                let metadata = try Self.probeMovie(url)
                entry.metadata = metadata
                entry.status = url.pathExtension.lowercased() == "mov" && Self.playableCodecs.contains(metadata.codec) && metadata.rotated != true ? .playable : .needsTranscode
                if entry.status == .needsTranscode {
                    // B195: say which it is, the rotation, the codec or the container
                    entry.reason = metadata.rotated == true ? "rotated or flipped (phone footage): transcode to make it upright"
                        : !Self.playableCodecs.contains(metadata.codec) ? "\(metadata.codec) is not ProRes or HAP"
                        : "\(metadata.codec) in .\(url.pathExtension.lowercased()): plays only in .mov, "
                            + (MovieSource.proResCodecs.contains(makeFourCC(metadata.codec)) ? "transcode re-encodes it" : "remux it to a .mov on another machine")
                }
            } catch {
                entry.reason = Self.openFailureText(error, url)
            }
        case .sequence:
            let frames = (try? SequenceIngest.frames(in: url)) ?? []
            if frames.count >= 2, let first = Self.probeStill(frames[0]) {
                var metadata = first
                metadata.frameCount = frames.count
                entry.metadata = metadata
                entry.status = .needsTranscode
                entry.reason = "image sequence: ingest to a movie"
            } else {
                entry.reason = "not an image sequence"
            }
        case .other:
            entry.reason = "unknown type"
        }
        if entry.reason != nil { entry.reasonsVersion = Self.reasonsVersion }
        // B325: in show mode a file is read, so it plays, but gets no thumbnail (a compositor and a decode on the shared GPU
        // queue). Not cached without it: the rescan when show mode ends probes it again, with its thumbnail.
        var cached = true
        if entry.status == .playable || entry.status == .needsTranscode, let metadata = entry.metadata, let thumbnailer {
            if paused {
                cached = false
                thumbnailsDeferred.store(true, ordering: .sequentiallyConsistent)
            } else {
                entry.thumbnail = thumbnailer(item.kind == .sequence ? ((try? SequenceIngest.frames(in: url))?[0] ?? url) : url, metadata, item.kind)
            }
        }
        apply(entry, to: item, cached: cached)
        if !cached, !paused, running.load(ordering: .relaxed) { scheduleRescan() }  // show mode ended during this probe
    }

    private func apply(_ entry: CacheEntry, to item: LibraryItem, cached: Bool) {
        state.withLock { s in
            if cached {
                s.cache[Self.cacheKey(item)] = entry
                s.deferred[Self.cacheKey(item)] = nil
                s.unsaved += 1
            } else {
                s.deferred[Self.cacheKey(item)] = entry
            }
            s.probedSinceStamp = true
            for f in s.snapshot.folders.indices {
                // not onto a newer state of the file (B430: a scan found it changed while it was read)
                for i in s.snapshot.folders[f].items.indices where s.snapshot.folders[f].items[i].path == item.path && Self.cacheKey(s.snapshot.folders[f].items[i]) == Self.cacheKey(item) {
                    var updated = s.snapshot.folders[f].items[i]
                    updated.metadata = entry.metadata
                    updated.thumbnail = entry.thumbnail
                    updated.status = entry.status
                    updated.reason = entry.reason
                    s.snapshot.folders[f].items[i] = updated
                    if entry.status == .playable, let n = s.snapshot.folders[f].number, let file = updated.file {
                        s.byKey[MediaKey(folder: n, file: file)] = updated.path
                    }
                }
            }
        }
        // a probe that outlived stop() (the join timed out): the cache file and the hook belong to the next index (B51)
        guard running.load(ordering: .relaxed) else { return }
        if cached { saveCacheIfDue(drained: false) }
        changed()
    }

    static func probeStill(_ url: URL) -> MediaMetadata? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        var metadata = MediaMetadata()
        metadata.width = width
        metadata.height = height
        metadata.codec = url.pathExtension.lowercased()
        metadata.hasAlpha = properties[kCGImagePropertyHasAlpha] as? Bool ?? false
        metadata.frameCount = 1
        return metadata
    }

    /// AVAsset probe; the library thread is not a cooperative thread, so blocking on the async loads is fine.
    static func probeMovie(_ url: URL) throws -> MediaMetadata {
        try blockingAwait {
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            var metadata = MediaMetadata()
            metadata.duration = duration
            if let video = try await asset.loadTracks(withMediaType: .video).first {
                let (descriptions, frameRate, size, transform) = try await video.load(.formatDescriptions, .nominalFrameRate, .naturalSize, .preferredTransform)
                let upright = CGRect(origin: .zero, size: size).applying(transform).size  // rotated phone footage: report the displayed size
                metadata.rotated = transform.rotatesOrFlips
                metadata.width = Int(upright.width.rounded())
                metadata.height = Int(upright.height.rounded())
                metadata.frameRate = Double(frameRate)
                // B264: a header timescale of 0 reads as a NaN duration, which `Int(_:)` trapped on at every start; an edit list
                // can make the count huge, which traps playback's frame arithmetic. The same bound as `MovieSource`.
                guard let frameCount = Int(exactly: (duration * Double(frameRate)).rounded()), (0...Int(Int32.max)).contains(frameCount)
                else { throw MovieError.unknownDuration }
                guard MovieSource.playable(frameRate: Double(frameRate)) else { throw MovieError.frameRate }  // B336, as `MovieSource`
                metadata.frameCount = frameCount
                if let description = descriptions.first {
                    let codec = CMFormatDescriptionGetMediaSubType(description)
                    metadata.codec = fourCCString(codec)
                    metadata.hasAlpha = ["ap4h", "ap4x", "Hap5", "HapM", "HapA"].contains(metadata.codec)
                    let ratio = MovieSource.pixelAspect(of: description)
                    if abs(ratio - 1) > 0.005 { metadata.pixelAspect = ratio }  // 1001:1000-style tags are square pixels
                }
            } else {
                throw MovieError.noVideoTrack
            }
            if let audio = try await asset.loadTracks(withMediaType: .audio).first,
                let description = try await audio.load(.formatDescriptions).first,
                let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
            {
                metadata.audioChannels = Int(basic.mChannelsPerFrame)
                metadata.audioSampleRate = basic.mSampleRate
            }
            return metadata
        }
    }

    // MARK: Cache

    private var cacheFile: URL { cacheDirectory.appending(path: "library-index.json") }
    /// Where the engine's `Thumbnailer` writes; the prune removes a pruned entry's thumbnail from here (B328).
    public var thumbnailDirectory: URL { cacheDirectory.appending(path: "thumbnails") }
    var markerFile: URL { cacheDirectory.appending(path: "library-probing.json") }
    /// B348: one marker per decode in work outside the library thread (several layers open at once).
    var decodingDirectory: URL { cacheDirectory.appending(path: "library-decoding") }

    private func loadCache(readsStopMarker: Bool) {
        if let data = try? Data(contentsOf: cacheFile), var cache = try? JSONDecoder().decode([String: CacheEntry].self, from: data) {
            // B336: an entry listed before the frame-rate bound is probed again (and is then unreadable with its reason)
            cache = cache.filter { MovieSource.playable(frameRate: $0.value.metadata?.frameRate ?? 0) }
            state.withLock { $0.cache = cache }
        }
        // B267: a marker means the engine stopped while that file was read (a crash, a kill, a power cut). The second time it
        // is unreadable until it changes (a new size or date is a new cache key); the first time it is read once more. A
        // marker under another root is from a run on another root.
        guard readsStopMarker else { return }
        readDecodeMarkers()
        guard let data = try? Data(contentsOf: markerFile), let marker = try? JSONDecoder().decode(ProbeMarker.self, from: data),
            marker.path.hasPrefix(root.path + "/")
        else { return }
        if marker.stops + 1 >= 2 {
            logger.warning("the engine stopped twice while reading this library file: listed as unreadable until it changes", metadata: ["file": "\(marker.path)"])
            state.withLock {
                $0.cache[marker.key] = CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: Self.stoppedTwice, reasonsVersion: Self.reasonsVersion)
            }
            saveCache()  // before the marker goes: a stop in between keeps the count
            try? FileManager.default.removeItem(at: markerFile)
        } else {
            // the marker stays until the next probe (of any file) overwrites it or the queue drains, and a stop before that leaves
            // the count at one; after that the count is in memory only, so a stop before this file's re-probe loses it (the
            // safe side: three stops instead of two)
            logger.warning("the engine stopped while reading this library file: it is read once more", metadata: ["file": "\(marker.path)"])
            state.withLock { $0.stoppedIn = (marker.key, marker.stops + 1) }
        }
    }

    /// B348: the decode markers a stop of the engine left (a layer's open, an image mask), counted like the probe's (B267).
    /// ponytail: a first stop is counted in memory and its marker removed here, so a stop before the file's next decode
    /// loses the count (the safe side: three stops instead of two); a second decode marker file would keep it.
    private func readDecodeMarkers() {
        let files = (try? FileManager.default.contentsOfDirectory(at: decodingDirectory, includingPropertiesForKeys: nil)) ?? []
        guard !files.isEmpty else { return }
        var twice = false
        for file in files {
            guard let data = try? Data(contentsOf: file), let marker = try? JSONDecoder().decode(ProbeMarker.self, from: data),
                marker.path.hasPrefix(root.path + "/")
            else { continue }
            let kind = marker.hang == true ? "long decode call" : "decode"
            if marker.stops + 1 >= 2 {
                logger.warning("the engine stopped twice while a layer or a mask decoded this library file: listed as unreadable until it changes", metadata: ["file": "\(marker.path)", "in": "\(kind)"])
                state.withLock {
                    $0.cache[marker.key] = CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: Self.stoppedTwice, reasonsVersion: Self.reasonsVersion)
                }
                twice = true
            } else {
                logger.warning("the engine stopped while a layer or a mask decoded this library file: it is decoded once more", metadata: ["file": "\(marker.path)", "in": "\(kind)"])
                state.withLock { s in
                    if marker.hang == true { s.hangStops[marker.key] = marker.stops + 1 } else { s.decodeStops[marker.key] = marker.stops + 1 }
                }
            }
        }
        if twice { saveCache() }  // before the markers go: a stop in between keeps the count
        for file in files { try? FileManager.default.removeItem(at: file) }
    }

    /// Always whole and atomic (a stop mid-write leaves the last complete file). Every 200 probes, 2 s after the last write,
    /// when the queue drains, and at stop: the file holds every entry, so a write per probe was quadratic (B328). A stop
    /// before the write loses at most that many probes, which the next start probes again.
    private func saveCache() { Self.writeLock.withLock { _ in saveCacheLocked() } }

    /// One cache write at a time in the process (B51: two indexes share the file), so `replacement` sees a write in flight
    /// finished: one that took the entries before it and renamed the file after the replacement read it would undo it.
    private static let writeLock = Mutex(())

    private func saveCacheLocked() {
        guard !retired.load(ordering: .relaxed) else { return }
        let cache = state.withLock { s in
            s.unsaved = 0
            s.savedAt = ProcessInfo.processInfo.systemUptime
            return s.cache
        }
        beforeWrite?()
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(cache), (try? data.write(to: cacheFile, options: .atomic)) != nil {
            cacheWrites.wrappingAdd(1, ordering: .relaxed)
            cacheBytes.wrappingAdd(data.count, ordering: .relaxed)
        }
    }

    private func saveCacheIfDue(drained: Bool) {
        guard !paused else { return }
        let due = state.withLock { s in
            s.unsaved > 0 && (drained || s.unsaved >= 200 || ProcessInfo.processInfo.systemUptime - s.savedAt >= saveInterval)
        }
        if due { saveCache() }
    }

    /// B328: at a drain, the entries under this root that no item of the last scan has the key of (the file went, or
    /// changed and has a new key), and their thumbnails unless another entry names the same one (a v1 entry shares the
    /// file name with its v2 successor). Entries under other roots stay: a switch back needs no probes (B51); so do those
    /// of a root inside this one (`/Show/Act2` under `/Show`): only `folder/file` keys are this root's. Nothing while the
    /// root is missing or lists no folder (an unplugged disk, a stale mountpoint), after a scan whose listing failed, in
    /// show mode, or once replaced.
    private func prune() {
        guard !paused, !retired.load(ordering: .relaxed) else { return }
        let thumbnails = state.withLock { s -> Set<String> in
            guard s.snapshot.rootExists, s.scanComplete, !s.snapshot.folders.isEmpty else { return [] }  // an empty mountpoint
            let listed = Set(s.snapshot.folders.lazy.flatMap(\.items).map(Self.cacheKey))
            let prefix = root.path + "/"
            let gone = s.cache.keys.filter {
                $0.hasPrefix(prefix) && !listed.contains($0) && $0.dropFirst(prefix.count).prefix { $0 != "|" }.count(where: { $0 == "/" }) == 1
            }
            guard !gone.isEmpty else { return [] }
            let names = Set(gone.compactMap { s.cache.removeValue(forKey: $0)?.thumbnail })
            s.unsaved += 1
            return names.subtracting(s.cache.values.compactMap(\.thumbnail))
        }
        for name in thumbnails { try? FileManager.default.removeItem(at: thumbnailDirectory.appending(path: name)) }
    }

    // MARK: FSEvents

    private func watch() {
        // the stream retains the index until it is released in stop(), so a late callback never sees a freed object
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
            retain: { info in
                guard let info else { return nil }
                _ = Unmanaged<LibraryIndex>.fromOpaque(info).retain()
                return info
            },
            release: { info in
                guard let info else { return }
                Unmanaged<LibraryIndex>.fromOpaque(info).release()
            }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info else { return }
            let index = Unmanaged<LibraryIndex>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []  // CFStrings: kFSEventStreamCreateFlagUseCFTypes
            if paths.isEmpty || paths.contains(where: { !LibraryIndex.ignoredEvent($0, watched: index.watchedPath) }) { index.scheduleRescan() }
        }
        watchedPath = Self.watchPath(root)
        guard let stream = FSEventStreamCreate(
            nil, callback, &context, [watchedPath] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
            FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagFileEvents))
        else {
            logger.warning("FSEvents unavailable for \(root.path); the library only rescans on request")
            return
        }
        FSEventStreamSetDispatchQueue(stream, eventQueue)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    /// The path to give FSEvents for `url`. Events carry real paths, and a watched path's symlinks are resolved only when it
    /// exists, so a root missing at start behind a symlink (`/tmp`, a `~/Movies` linked to another disk) never saw an event
    /// once it was made (B140): resolve the part that exists with `realpath` and append the rest.
    static func watchPath(_ url: URL) -> String {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while !FileManager.default.fileExists(atPath: existing.path), existing.path != "/" {
            rest.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        guard let real = realpath(existing.path, nil) else { return url.path }
        defer { free(real) }
        return rest.reduce(URL(fileURLWithPath: String(cString: real))) { $0.appending(path: $1) }.path  // no "//" under "/"
    }

    /// B329: an event on a path the scan never lists, a name under the root starting with `.` or `_` (`_incoming` uploads,
    /// `_originals`, `.ingest-…` temp files, `.DS_Store`), starts no rescan. The ingest's final move lands on a listed name.
    static func ignoredEvent(_ path: String, watched: String) -> Bool {
        let prefix = watched.hasSuffix("/") ? watched : watched + "/"
        guard path.hasPrefix(prefix) else { return false }
        return path.dropFirst(prefix.count).split(separator: "/").contains { $0.hasPrefix(".") || $0.hasPrefix("_") }
    }

    /// Debounced: one rescan 500 ms after the first event or `POST /api/library/rescan` of a burst (DESIGN.md §8.1);
    /// `after` a file settles (B430). One pending at a time, the earliest asked for: an event brings a pending settle
    /// rescan forward, a scan that still finds a file waiting schedules the next. `reprobingUnreadable`: the Rescan
    /// button (B216).
    func scheduleRescan(after delay: TimeInterval = 0.5, reprobingUnreadable: Bool = false) {
        if reprobingUnreadable { reprobeUnreadable.store(true, ordering: .relaxed) }
        eventQueue.async { [self] in
            let due = DispatchTime.now() + delay
            if let pending = rescanDue, pending <= due { return }
            rescanDue = due
            eventQueue.asyncAfter(deadline: due) { [self] in
                guard rescanDue == due else { return }  // brought forward: that one ran or runs
                rescanDue = nil
                if running.load(ordering: .relaxed) { rescan() }  // never after stop(): the root may have been replaced
            }
        }
    }
}

// MARK: - Ingest targets

extension LibraryIndex {
    /// Uploads land here before ingest (DESIGN.md §8.1); never indexed.
    public var incomingDirectory: URL { root.appending(path: "_incoming") }

    /// One lock around list-and-create (B141): each HTTP client has its own queue, so two folder creates for one number,
    /// or an upload making the folder between an endpoint's check and its create, would make two folders. Static: an
    /// upload keeps its index when the root changes (`IngestAPI.enqueueNow`).
    private static let folderLock = Mutex(())

    /// The folder with this number, or a new `NNN_<name>` folder when `createAs` is given; nil when there is none and no
    /// name, or the create fails (B142: a read-only root). Reads the disk, not the snapshot: a folder an upload just
    /// created is there before the debounced rescan. Sorted like `rescan()`, so a duplicate number gives the folder the
    /// index keeps (hidden and `_` names have no prefix number).
    public func folderURL(number: Int, createAs name: String? = nil) -> URL? {
        Self.folderLock.withLock { _ in existingFolder(number) ?? name.flatMap { makeFolder(number, $0) } }
    }

    public enum FolderCreate: Equatable, Sendable {
        case created(URL), exists(URL), failed
    }

    /// Creates `NNN_<name>`, under the one lock, so `.exists` also covers a folder an upload or another client made a
    /// moment ago (B141), and `.failed` a root that cannot be written (B142).
    public func createFolder(number: Int, name: String) -> FolderCreate {
        Self.folderLock.withLock { _ in
            if let url = existingFolder(number) { return .exists(url) }
            return makeFolder(number, name).map { .created($0) } ?? .failed
        }
    }

    private func existingFolder(_ number: Int) -> URL? {
        for folder in ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted() where Self.prefixNumber(folder) == number {
            let url = root.appending(path: folder)
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true { return url }
        }
        return nil
    }

    /// Also makes the root (`withIntermediateDirectories`).
    private func makeFolder(_ number: Int, _ name: String) -> URL? {
        guard (1...255).contains(number) else { return nil }
        let url = root.appending(path: String(format: "%03d_%@", number, Self.safeName(name)))
        do { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) } catch { return nil }
        return url
    }

    /// Smallest file number (1–255) that no entry of `folder` on disk and no name in `pending` uses; nil when the folder is
    /// full. Reads the disk, not the snapshot: a file an ingest job just wrote is there before the debounced rescan.
    public static func nextFileNumber(in folder: URL, pending: [String] = []) -> Int? {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []) + pending
        let used = Set(names.compactMap(prefixNumber))
        return (1...255).first { !used.contains($0) }
    }

    /// `NNN_<base>.<ext>` with the base cleaned of path separators and leading digits (so the number stays unambiguous).
    public static func destinationName(number: Int, originalName: String, pathExtension: String) -> String {
        var base = URL(fileURLWithPath: originalName).deletingPathExtension().lastPathComponent
        base = String(base.drop { $0.isNumber }).trimmingCharacters(in: CharacterSet(charactersIn: " _-"))
        if base.isEmpty { base = "media" }
        return String(format: "%03d_%@.%@", number, safeName(base), pathExtension)
    }

    static func safeName(_ name: String) -> String {
        String(name.map { $0 == "/" || $0 == ":" || $0 == "\0" ? "_" : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
