// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import Foundation
import Logging
import Synchronization

/// One unit of ingest work (DESIGN.md §8.3). The caller decides the final path (library numbering); the queue only
/// writes there, atomically, and handles the original.
public struct IngestJob: Codable, Sendable, Identifiable {
    public enum Kind: Codable, Sendable, Equatable {
        /// A movie AVFoundation can read → `.mov` in `codec` (promoted for alpha sources, see `Transcoder.effectiveCodec`).
        case transcode(codec: MovieWriter.Codec)
        /// `source` is a directory of numbered images → a movie at `fps`.
        case sequence(fps: Int32, codec: MovieWriter.Codec)
        /// A still image: copied as it is.
        case still
    }

    public enum State: Codable, Sendable, Equatable {
        case queued
        case running(progress: Double)
        case done
        case failed(String)
        case cancelled

        public var isFinished: Bool {
            switch self {
            case .queued, .running: false
            case .done, .failed, .cancelled: true
            }
        }
    }

    public var id: UUID
    public var source: URL
    public var destination: URL
    public var kind: Kind
    /// When set, the source is moved here after success (a name collision gets a numeric suffix); nil leaves it in place.
    public var originalsDirectory: URL?
    /// With no `originalsDirectory`: delete the source after success. `originalsDirectory` wins when both are set.
    public var deleteSource: Bool
    public var state: State
    public var createdAt: Date
    public var finishedAt: Date?

    /// The result replaces the source (B169): written beside it, then the source makes way as configured.
    var inPlace: Bool { source.standardizedFileURL == destination.standardizedFileURL }
    /// In place with an originals directory: where the source goes, saved just before it moves there. `deleteSource`
    /// replaces the source in one rename, which leaves no state to recover from.
    var originalMovedTo: URL?
    /// B267: how often the engine stopped (crashed, was killed, lost power) while this job ran; nil = never. Absent from the
    /// JSON while nil.
    public var interruptedRuns: Int?
    /// B267: saved right after the result took its name (the rename to the destination, or in place the replace), before
    /// the original is moved or deleted; cleared when `done` is saved. A restart takes only such a job as done.
    var outputWritten: Bool?
    /// B267: shown under a finished job in the queue; a done job that has one stays listed until it is removed.
    public var note: String?
    /// B215: the source is a copy an upload claimed in `_incoming` for this job (`PUT /api/upload`): its creation date
    /// (seconds since 1970, exact in the JSON) and file number, so **Remove** takes that file and no later one of the same
    /// name. Nil for every other source, and absent from the JSON while nil.
    public var uploadCopyCreated: Double?
    public var uploadCopyFileNumber: Int?

    public init(
        source: URL, destination: URL, kind: Kind, originalsDirectory: URL? = nil, deleteSource: Bool = false
    ) {
        id = UUID()
        self.source = source
        self.destination = destination
        self.kind = kind
        self.originalsDirectory = originalsDirectory
        self.deleteSource = deleteSource
        state = .queued
        createdAt = Date()
        finishedAt = nil
    }
}

/// Runs ingest jobs one at a time on a single `.utility` thread, persists the queue as JSON, and reloads it at init
/// (jobs that were running when the process died start over from `queued`, once: the second time they fail, B267).
/// Output is written to a hidden temp file in the destination directory and renamed on success, so the library index
/// never sees a partial movie.
/// The running worker keeps the queue alive: call `stop()` when done.
public final class IngestQueue: @unchecked Sendable {
    private struct State {
        var jobs: [IngestJob] = []
        var paused = false
        var stopping = false
        var thread: Thread?
        var current: (id: UUID, gate: IngestGate)?
        var onChange: (@Sendable () -> Void)?
        var shouldYield: (@Sendable () -> Bool)?
    }

    private let url: URL
    private let logger: Logger
    private let state = Mutex(State())
    private let wake = DispatchSemaphore(value: 0)
    private let exited = DispatchSemaphore(value: 0)
    /// B158: the job list is the one saved: the file was read and decoded, or there was none, and no earlier queue was set
    /// aside as `<file>.corrupt…`. False after a read error or an undecodable file (the queue then starts empty), and at
    /// every start after that until someone moves every `.corrupt…` file away, so nothing may conclude from the list that
    /// a file is no job's.
    public let loadedCleanly: Bool
    /// A queue file that could not be read or decoded and could not be renamed aside: never saved over (B158).
    private let savesBlocked: Bool

    /// The queue files set aside next to `file` (`<name>.corrupt`, `<name>.corrupt-<time>`, …).
    static func setAsideFiles(next file: URL) -> [URL] {
        let prefix = file.lastPathComponent + ".corrupt"
        let siblings = (try? FileManager.default.contentsOfDirectory(at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil)) ?? []
        return siblings.filter { $0.lastPathComponent.hasPrefix(prefix) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Loads the queue persisted at `persistenceURL` (if any); every later change is saved there.
    public init(persistenceURL: URL, logger: Logger = Logger(label: "fanous.ingest")) {
        url = persistenceURL
        self.logger = logger
        var jobs: [IngestJob] = []
        let files = FileManager.default
        var clean = Self.setAsideFiles(next: persistenceURL).isEmpty
        var blocked = false
        // the jobs of a file that cannot be read or decoded are unknown: it goes aside under a name of its own (kept, and
        // the next starts stay unclean while any is there), and only where that rename fails is it never saved over
        let setAside = { (problem: String, error: Error) in
            clean = false
            logger.error("ingest queue file \(problem), starting empty", metadata: ["file": "\(persistenceURL.path)", "error": "\(error)"])
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .gmt, formatOptions: [.withYear, .withMonth, .withDay, .withTime, .withTimeZone])
            var aside = persistenceURL.appendingPathExtension("corrupt-\(stamp)")
            var counter = 1
            while files.fileExists(atPath: aside.path) {
                counter += 1
                aside = persistenceURL.appendingPathExtension("corrupt-\(stamp)-\(counter)")
            }
            do {
                try files.moveItem(at: persistenceURL, to: aside)
            } catch let moveError {
                blocked = true
                logger.error("ingest queue file cannot be set aside: the queue is not saved until its file can be read or set aside", metadata: ["file": "\(persistenceURL.path)", "error": "\(moveError)"])
            }
        }
        do {
            let data = try Data(contentsOf: persistenceURL)
            do { jobs = try Self.decoder.decode([IngestJob].self, from: data) } catch let decodeError { setAside("unreadable", decodeError) }
        } catch CocoaError.fileReadNoSuchFile {
            // no queue saved yet: clean and empty, unless a set-aside one is still there
        } catch let readError {
            setAside("cannot be read", readError)
        }
        for aside in Self.setAsideFiles(next: persistenceURL) {
            logger.warning("an ingest queue was set aside: its jobs are not restored; move it away to let the engine clean up _incoming again", metadata: ["file": "\(aside.path)"])
        }
        loadedCleanly = clean
        savesBlocked = blocked
        var changed = false
        for index in jobs.indices {
            if case .running = jobs[index].state {
                let files = FileManager.default, job = jobs[index], temporary = Self.temporaryURL(for: job)
                // A crash between the two renames of `replaceInPlace` (B169): the original moved, so the temporary is
                // finished and takes the source's name. A source gone any other way (removed by hand) is no such case.
                if job.inPlace, !files.fileExists(atPath: job.source.path), let original = job.originalMovedTo, files.fileExists(atPath: original.path),
                    (try? files.moveItem(at: temporary, to: job.destination)) != nil
                {
                    jobs[index].state = .done
                    jobs[index].finishedAt = Date()
                    changed = true
                    continue
                }
                // B267: a stop after the result took its name, before `done` was saved. Recorded, not inferred from the
                // files: a destination can exist without this job having written it (a stop before the record was saved
                // runs the job again, which fails on the existing destination). Nothing is moved or deleted here, unwatched:
                // done while the output is there, the original left where it is if it was still to be put away; failed
                // when the output has gone since.
                if job.outputWritten == true {
                    jobs[index].outputWritten = nil
                    jobs[index].finishedAt = Date()
                    changed = true
                    if files.fileExists(atPath: job.destination.path) {
                        jobs[index].state = .done
                        if !job.inPlace, job.originalsDirectory != nil || job.deleteSource, files.fileExists(atPath: job.source.path) {
                            jobs[index].note = Self.originalLeft
                            logger.warning("the engine stopped before this ingest job put its original away: done, the original is left in place", metadata: ["source": "\(job.source.path)"])
                        }
                    } else {
                        jobs[index].state = .failed(Self.outputMissing)
                        logger.warning("the engine stopped before this ingest job was done and its output is missing: failed, the source is left in place", metadata: ["source": "\(job.source.path)"])
                    }
                    continue
                }
                try? files.removeItem(at: temporary)  // the half-written output of the crashed run
                // B267: a job the engine stopped in twice (in show mode a paused job counts too) is not started a third time.
                // Failing it moves and deletes nothing (an in-place job may have replaced its source already). Saved now, so a
                // stop before the job is claimed again is not counted.
                let runs = (job.interruptedRuns ?? 0) + 1
                jobs[index].interruptedRuns = runs
                changed = true
                if runs >= 2 {
                    jobs[index].state = .failed("the engine stopped twice during this job")
                    jobs[index].finishedAt = Date()
                    logger.warning("the engine stopped twice during this ingest job: failed; no file is moved or deleted for it", metadata: ["source": "\(job.source.path)"])
                } else {
                    jobs[index].state = .queued
                    logger.warning("the engine stopped during this ingest job: it starts over", metadata: ["source": "\(job.source.path)"])
                }
            }
        }
        if changed { save(jobs) }
        state.withLock { $0.jobs = jobs }
    }

    // MARK: API

    /// Done and cancelled jobs leave the list this long after they finished (a failed one stays with its error, and a done
    /// one with a `note` with its note, until it is removed): the Media screen showed a cancelled job for days otherwise.
    /// Filtered on read, dropped from the file at the next change.
    static let forgetAfter: TimeInterval = 60
    /// B267: the texts of a job the engine stopped in after its output took its name.
    static let originalLeft = "the original was left in place: the engine stopped before it was put away"
    static let outputMissing = "the engine stopped before this job was done, and its output is missing"
    static func expired(_ job: IngestJob) -> Bool {
        guard let finishedAt = job.finishedAt, job.state == .done || job.state == .cancelled, job.note == nil else { return false }
        return Date().timeIntervalSince(finishedAt) > forgetAfter
    }

    /// A snapshot, oldest first, without the done and cancelled jobs older than `forgetAfter`.
    public var jobs: [IngestJob] { state.withLock { $0.jobs }.filter { !Self.expired($0) } }

    /// Called after every state change (also progress, at most every 1 %), on whichever thread caused it.
    public var onChange: (@Sendable () -> Void)? {
        get { state.withLock { $0.onChange } }
        set { state.withLock { $0.onChange = newValue } }
    }

    /// Asked between frames of a running job; true makes it wait 20 ms before the next frame (compositor load, DESIGN.md §8.3).
    public var shouldYield: (@Sendable () -> Bool)? {
        get { state.withLock { $0.shouldYield } }
        set { state.withLock { $0.shouldYield = newValue } }
    }

    /// Show lock: no job starts while true, and a running job holds after its current frame. Not persisted.
    public var paused: Bool {
        get { state.withLock { $0.paused } }
        set {
            state.withLock { $0.paused = newValue }
            wake.signal()
        }
    }

    /// Adds `job` as queued (whatever state it came with) and returns the stored copy.
    @discardableResult
    public func enqueue(_ job: IngestJob) -> IngestJob {
        var job = job
        job.state = .queued
        job.finishedAt = nil
        mutate { $0.jobs.append(job) }
        wake.signal()
        return job
    }

    /// A queued job is cancelled at once; a running one at its next frame (its partial output is removed). Finished jobs stay as they are.
    public func cancel(id: UUID) {
        mutate { state in
            guard let index = state.jobs.firstIndex(where: { $0.id == id }) else { return }
            if state.current?.id == id {
                state.current?.gate.cancel()
            } else if state.jobs[index].state == .queued {
                state.jobs[index].state = .cancelled
                state.jobs[index].finishedAt = Date()
            }
        }
    }

    /// Drops a finished job from the list (queued and running jobs have to be cancelled first).
    public func remove(id: UUID) {
        mutate { state in
            state.jobs.removeAll { $0.id == id && $0.state.isFinished }
        }
    }

    /// Starts the worker thread (once).
    public func start() {
        state.withLock { state in
            guard state.thread == nil else { return }
            let thread = Thread { [self] in workerLoop() }
            thread.name = "fanous.ingest"
            thread.qualityOfService = .utility
            state.thread = thread
            state.stopping = false
            thread.start()
        }
        wake.signal()
    }

    /// Stops after cancelling the running job, which goes back to `queued` (it starts over at the next `start()` or launch).
    /// Returns when the worker has exited.
    public func stop() {
        let running = state.withLock { state -> Bool in
            guard state.thread != nil else { return false }
            state.stopping = true
            state.current?.gate.cancel()
            return true
        }
        guard running else { return }
        wake.signal()
        exited.wait()
        state.withLock { $0.thread = nil }
    }

    // MARK: Worker

    private func workerLoop() {
        while true {
            wake.wait()
            while let job = claimNext() { run(job) }
            if state.withLock({ $0.stopping }) { break }
        }
        exited.signal()
    }

    /// The first queued job, marked running; nil while paused or stopping or when nothing is queued.
    private func claimNext() -> IngestJob? {
        mutate { state in
            guard !state.paused, !state.stopping, let index = state.jobs.firstIndex(where: { $0.state == .queued }) else { return nil }
            state.jobs[index].state = .running(progress: 0)
            state.current = (
                state.jobs[index].id,
                IngestGate(shouldYield: { [weak self] in self?.shouldYield?() ?? false }, isPaused: { [weak self] in self?.paused ?? false })
            )
            return state.jobs[index]
        }
    }

    private func run(_ job: IngestJob) {
        let gate = state.withLock { $0.current!.gate }
        var outcome: IngestJob.State
        let temporary = Self.temporaryURL(for: job)
        do {
            try execute(job, temporary: temporary, gate: gate)
            outcome = .done
            mutate { state in  // saved before the original is touched (B267)
                if let index = state.jobs.firstIndex(where: { $0.id == job.id }) { state.jobs[index].outputWritten = true }
            }
            if !job.inPlace { finishOriginal(of: job) }
        } catch TranscodeError.cancelled {
            try? FileManager.default.removeItem(at: temporary)
            outcome = .cancelled
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            let message = LibraryIndex.openFailureText(error, job.source)  // the library's words for a container AVFoundation cannot open (B194)
            outcome = .failed(message)
            logger.warning("ingest job failed", metadata: ["source": "\(job.source.path)", "error": "\(message)"])
        }
        mutate { state in
            state.current = nil
            guard let index = state.jobs.firstIndex(where: { $0.id == job.id }) else { return }
            if state.stopping, outcome == .cancelled {
                state.jobs[index].state = .queued  // interrupted by stop(), not by the user
            } else {
                state.jobs[index].state = outcome
                state.jobs[index].finishedAt = Date()
            }
            state.jobs[index].outputWritten = nil
        }
    }

    /// Produces `job.destination` through `temporary` (same directory, so the final rename is atomic). In place (B169: the
    /// Media tile's **Transcode** sends the file's own number and name) the source makes way just before that rename.
    private func execute(_ job: IngestJob, temporary: URL, gate: IngestGate) throws {
        let files = FileManager.default
        guard files.fileExists(atPath: job.source.path) else {
            // in place, say where the original is when it already went to the originals folder
            let original = job.inPlace ? job.originalMovedTo ?? job.originalsDirectory?.appending(path: job.source.lastPathComponent) : nil
            throw IngestError.missingSource(job.source, original: original.flatMap { files.fileExists(atPath: $0.path) ? $0 : nil })
        }
        // in place without an originals directory or deleteSource would destroy the source
        guard !job.inPlace || job.originalsDirectory != nil || job.deleteSource else { throw IngestError.sameFile }
        guard job.inPlace || !files.fileExists(atPath: job.destination.path) else { throw IngestError.destinationExists(job.destination) }
        try files.createDirectory(at: job.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? files.removeItem(at: temporary)

        var lastReport = -1.0
        let report: (Int, Int) -> Void = { [self] done, total in
            let fraction = total > 0 ? min(1, Double(done) / Double(total)) : 0
            guard fraction - lastReport >= 0.01 || done == total else { return }
            lastReport = fraction
            mutate(persist: false) { state in
                if let index = state.jobs.firstIndex(where: { $0.id == job.id }) { state.jobs[index].state = .running(progress: fraction) }
            }
        }

        switch job.kind {
        case .transcode(let codec):
            // in place, a source that already is the result: a crash after the rename, before `done` was saved (B169)
            guard try Transcoder.run(source: job.source, destination: temporary, codec: codec, gate: gate, unlessDone: job.inPlace, progress: report)
            else { return }
        case .sequence(let fps, let codec):
            let frames = try SequenceIngest.frames(in: job.source)
            // The progress callback runs between frames: that is where cancel, yield and pause are honoured.
            try SequenceIngest.convert(frames: frames, to: temporary, fps: fps, codec: codec) { done, total in
                try gate.checkpoint()
                report(done, total)
            }
        case .still:
            try files.copyItem(at: job.source, to: temporary)
        }
        try gate.throwIfCancelled()
        if job.inPlace { try replaceInPlace(job, with: temporary) } else { try files.moveItem(at: temporary, to: job.destination) }
    }

    /// The source moves to the originals directory, then `temporary` takes its name (the original moves back if that
    /// fails); with `deleteSource` instead, `temporary` replaces it in one rename. Unlike `finishOriginal`, a failure fails
    /// the job: the source is still where it was.
    private func replaceInPlace(_ job: IngestJob, with temporary: URL) throws {
        let files = FileManager.default
        guard let directory = job.originalsDirectory else {
            guard rename(temporary.path, job.destination.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let original = Self.uniqueURL(for: job.source.lastPathComponent, in: directory)
        // saved before the move, or no move: the restart takes the temporary as finished only once this file exists (`init`)
        let saved = state.withLock { state -> Bool in
            guard let index = state.jobs.firstIndex(where: { $0.id == job.id }) else { return false }
            state.jobs[index].originalMovedTo = original
            if save(state.jobs) { return true }
            state.jobs[index].originalMovedTo = nil
            return false
        }
        guard saved else { throw IngestError.queueNotSaved }
        try files.moveItem(at: job.source, to: original)
        do {
            try files.moveItem(at: temporary, to: job.destination)
        } catch {
            do { try files.moveItem(at: original, to: job.source) } catch let back {
                logger.warning("in-place ingest left the original in the originals folder", metadata: ["original": "\(original.path)", "error": "\(back)"])
            }
            throw error
        }
    }

    /// Moves the source to the originals directory or deletes it, as configured. The output exists by now, so a failure
    /// here is logged and does not fail the job (a retry would only trip over the existing destination).
    private func finishOriginal(of job: IngestJob) {
        let files = FileManager.default
        do {
            if let directory = job.originalsDirectory {
                try files.createDirectory(at: directory, withIntermediateDirectories: true)
                try files.moveItem(at: job.source, to: Self.uniqueURL(for: job.source.lastPathComponent, in: directory))
            } else if job.deleteSource {
                try files.removeItem(at: job.source)
            }
        } catch {
            logger.warning("ingest could not dispose of the original", metadata: ["source": "\(job.source.path)", "error": "\(error)"])
        }
    }

    // MARK: State and persistence

    /// Changes the state under the lock, saves the queue (unless `persist` is false) and then calls `onChange` outside the lock.
    @discardableResult
    private func mutate<T: Sendable>(persist: Bool = true, _ body: (inout State) -> T) -> T {
        let (result, callback) = state.withLock { state -> (T, (@Sendable () -> Void)?) in
            let result = body(&state)
            state.jobs.removeAll { Self.expired($0) }
            // ponytail: saved under the lock, so a concurrent `jobs` read waits for a small atomic write; per-change
            // file writes are fine for hundreds of jobs, debounce or an append-only log beyond that.
            if persist { save(state.jobs) }
            return (result, state.onChange)
        }
        callback?()
        return result
    }

    /// False (logged) when the file could not be written.
    @discardableResult
    private func save(_ jobs: [IngestJob]) -> Bool {
        guard !savesBlocked else {
            logger.error("ingest queue not saved: its file could not be read or set aside", metadata: ["file": "\(url.path)"])
            return false
        }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Self.encoder.encode(jobs).write(to: url, options: .atomic)
            return true
        } catch {
            logger.error("ingest queue not saved", metadata: ["file": "\(url.path)", "error": "\(error)"])
            return false
        }
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Hidden, next to the destination; derived from the job id so a restart can clean up after a crash.
    static func temporaryURL(for job: IngestJob) -> URL {
        let name = ".ingest-\(job.id.uuidString)"
        let ext = job.destination.pathExtension
        return job.destination.deletingLastPathComponent().appending(path: ext.isEmpty ? name : "\(name).\(ext)")
    }

    /// `name`, or `name-2.ext`, `name-3.ext`, … when `directory` already has it. Only a lookup: the caller's move refuses an
    /// existing destination, so a race between two callers fails instead of overwriting. Writers use `claimURL`.
    static func uniqueURL(for name: String, in directory: URL) -> URL {
        var suffix = 1
        while FileManager.default.fileExists(atPath: candidate(name, suffix, in: directory).path) { suffix += 1 }
        return candidate(name, suffix, in: directory)
    }

    /// Like `uniqueURL`, but creates the empty file (`O_EXCL`), so two parallel callers never get the same file (B155).
    /// The caller writes into it or removes it.
    static func claimURL(for name: String, in directory: URL) throws -> URL {
        var suffix = 1
        while true {
            let url = candidate(name, suffix, in: directory)
            let fd = open(url.path, O_CREAT | O_EXCL | O_WRONLY, 0o644)
            if fd >= 0 {
                close(fd)
                return url
            }
            guard errno == EEXIST else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            suffix += 1
        }
    }

    /// `name` for suffix 1, `name-<suffix>.ext` after that.
    private static func candidate(_ name: String, _ suffix: Int, in directory: URL) -> URL {
        guard suffix > 1 else { return directory.appending(path: name) }
        let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        return directory.appending(path: ext.isEmpty ? "\(base)-\(suffix)" : "\(base)-\(suffix).\(ext)")
    }

    enum IngestError: Error, CustomStringConvertible {
        case missingSource(URL, original: URL? = nil)
        case destinationExists(URL)
        case sameFile
        case queueNotSaved

        var description: String {
            switch self {
            case .missingSource(let url, nil): "source not found: \(url.lastPathComponent)"
            case .missingSource(let url, let original?):
                "source not found: \(url.lastPathComponent); the original is in \(original.deletingLastPathComponent().lastPathComponent)/\(original.lastPathComponent)"
            case .destinationExists(let url): "destination already exists: \(url.lastPathComponent)"
            case .sameFile: "source and destination are the same file"
            case .queueNotSaved: "the ingest queue could not be saved; the source was left in place"
            }
        }
    }
}
