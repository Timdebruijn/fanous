// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Synchronization

/// HTTP surface of the ingest queue and remote upload (DESIGN.md §8.3).
///   GET  /api/ingest                 queue as JSON
///   POST /api/ingest                 {"source": path, "folder": N, "file": N?, "name": "...", "codec": "hapq"?, "fps": 25?}
///   POST /api/ingest/<id>/cancel · POST /api/ingest/<id>/remove
///   PUT  /api/upload/<folder>/<name>  body = the file; it lands in _incoming/ and is queued for folder N
/// The engine's router checks the role first: programmer for every change, operator to read the queue (file paths).
public final class IngestAPI: @unchecked Sendable {
    /// The current index: the library root can change while the engine runs (B51).
    private let currentLibrary: @Sendable () -> LibraryIndex
    private var library: LibraryIndex { currentLibrary() }
    private let queue: IngestQueue
    private let encoder: JSONEncoder
    private let logger: Logger

    public init(library: @escaping @Sendable () -> LibraryIndex, queue: IngestQueue, encoder: JSONEncoder, logger: Logger) {
        currentLibrary = library
        self.queue = queue
        self.encoder = encoder
        self.logger = logger
    }

    struct JobRequest: Decodable {
        var source: String
        var folder: Int
        var file: Int?
        var name: String?
        var codec: String?
        var fps: Int32?
        var keepOriginal: Bool?
    }

    /// Where a `PUT /api/upload/...` body goes: an empty file this call created in `_incoming`, so no other upload gets
    /// it (B155); nil refuses the body. Whoever gets the file writes it or removes it.
    public func uploadTarget(for request: HTTPRequest) -> URL? {
        guard request.method == "PUT", let (_, name) = Self.uploadComponents(request.path) else { return nil }
        try? FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
        return try? IngestQueue.claimURL(for: name, in: library.incomingDirectory)
    }

    /// Whether a listed job holds `file` as its source; paths compared with symlinks resolved (/tmp and /private/tmp are one).
    static func held(_ file: URL, by jobs: [IngestJob]) -> Bool {
        let path = file.resolvingSymlinksInPath().path
        return jobs.contains { $0.source.resolvingSymlinksInPath().path == path }
    }

    /// How the engine takes a file in `_incoming` away: to the Trash (the volume's own), so a file that was not the engine's
    /// can be put back. A test replaces it, so it never touches the real Trash.
    var discard: @Sendable (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    /// B158: moves to the Trash every regular file in `_incoming` (the engine's own folder) that no listed ingest job
    /// holds as its source: in practice an upload the process exited during (a stop, a crash, a power cut; the
    /// connection's own cleanup never ran), one that finished just before its job was queued, or a cancelled job's copy
    /// after the job left the list. Call before the server listens, so no upload is being written. Does nothing when the
    /// queue did not load cleanly (its list is not the saved one, or a set-aside queue is still there), and skips hidden
    /// names (`.DS_Store`). A file the Trash refuses (a volume without one) stays, with a warning.
    public func removeUnheldUploads() {
        let directory = library.incomingDirectory
        guard queue.loadedCleanly else {
            return logger.warning("_incoming not cleaned up: the ingest queue did not load cleanly", metadata: ["directory": "\(directory.path)"])
        }
        let jobs = queue.jobs
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        for file in files where !file.lastPathComponent.hasPrefix(".") && !Self.held(file, by: jobs) {
            guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { continue }  // a folder there is not an upload
            do {
                try discard(file)
                logger.notice("moved a file in _incoming that no ingest job held to the Trash", metadata: ["file": "\(file.lastPathComponent)"])
            } catch {
                logger.warning("kept a file in _incoming that no ingest job held: it cannot go to the Trash; delete it by hand if it is not needed", metadata: ["file": "\(file.lastPathComponent)", "error": "\(error)"])
            }
        }
    }

    public func handle(_ request: HTTPRequest, uploadedFile: URL?) -> HTTPResponse {
        let path = request.path
        if path.hasPrefix("/api/upload/") {
            guard request.method == "PUT", let (folder, name) = Self.uploadComponents(path)
            else { return .text(400, "PUT /api/upload/<folder 1–255>/<name>") }
            let file: URL
            if let uploadedFile {
                file = uploadedFile
            } else {
                // claimed here, not through uploadTarget: a claim that fails (a full or read-only disk) is a 500, not the usage text
                try? FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
                do { file = try IngestQueue.claimURL(for: name, in: library.incomingDirectory) } catch { return .text(500, "cannot store upload: \(error)") }
                do { try Data(request.body).write(to: file) } catch {
                    try? FileManager.default.removeItem(at: file)
                    return .text(500, "cannot store upload: \(error)")
                }
            }
            let response = enqueue(source: file, folder: folder, file: nil, name: name, codec: nil, fps: nil, keepOriginal: false, uploadCopy: Self.identity(file))
            if response.status != 202 { try? FileManager.default.removeItem(at: file) }  // a refused upload (hold, folder full) leaves nothing
            return response
        }
        switch (request.method, path) {
        case ("GET", "/api/ingest"):
            return .json(200, Array((try? encoder.encode(queue.jobs)) ?? Data()))
        case ("POST", "/api/ingest"):
            guard let job = try? JSONDecoder().decode(JobRequest.self, from: Data(request.body)) else { return .text(400, "bad job JSON") }
            return enqueue(
                source: URL(fileURLWithPath: job.source), folder: job.folder, file: job.file, name: job.name, codec: job.codec, fps: job.fps,
                keepOriginal: job.keepOriginal ?? true)
        case ("POST", let p) where p.hasSuffix("/cancel"):
            guard let id = UUID(uuidString: String(p.dropFirst("/api/ingest/".count).dropLast("/cancel".count))) else { return .text(404, "no such job") }
            queue.cancel(id: id)
            return .text(200, "cancelled")
        case ("POST", let p) where p.hasSuffix("/remove"):
            guard let id = UUID(uuidString: String(p.dropFirst("/api/ingest/".count).dropLast("/remove".count))) else { return .text(404, "no such job") }
            let job = queue.jobs.first { $0.id == id }
            queue.remove(id: id)
            if let job { removeUploadCopy(of: job) }
            return .text(200, "removed")
        default:
            return .text(404, "not found")
        }
    }

    /// A file's identity: its creation date in seconds since 1970 and its file number, read afresh (a URL caches its
    /// resource values). Nil when either is unknown, or the date is before 2001 (a volume that keeps none reads 0).
    static func identity(_ file: URL) -> (created: Double, number: Int)? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
            let created = (attributes[.creationDate] as? Date)?.timeIntervalSince1970, created >= Date.timeIntervalBetween1970AndReferenceDate,
            let number = (attributes[.systemFileNumber] as? NSNumber)?.intValue
        else { return nil }
        return (created, number)
    }

    /// B215: a removed upload job takes its copy in `_incoming` with it, to the Trash (a failed or cancelled one kept the
    /// copy, and so did a done one the engine stopped in before it was deleted). Only the copy this job's upload claimed:
    /// the job recorded that file's creation date and file number, and a later upload of the same name (a new file,
    /// without a job while its body streams) or a file put there by hand differs in at least one, also on a volume that
    /// keeps creation dates in whole seconds. Nothing recorded or readable, or a listed job holding the file: it stays.
    /// Under the enqueue lock, so no job takes the file between the check and the move.
    private func removeUploadCopy(of job: IngestJob) {
        guard let created = job.uploadCopyCreated, let number = job.uploadCopyFileNumber else { return }
        hold.withLock { _ in
            let file = job.source
            guard let now = Self.identity(file), now.created == created, now.number == number, !Self.held(file, by: queue.jobs) else { return }
            do {
                try discard(file)
                logger.info("moved the upload's copy to the Trash with its ingest job", metadata: ["file": "\(file.lastPathComponent)"])
            } catch {
                logger.warning("kept the upload's copy: it cannot go to the Trash; delete it by hand if it is not needed", metadata: ["file": "\(file.lastPathComponent)", "error": "\(error)"])
            }
        }
    }

    /// Builds the destination (`NNN_name.ext` in the numbered folder) and queues the job.
    /// Why new jobs are refused (a library root change in progress, B51), with how many holds are active.
    private let hold = Mutex<(count: Int, reason: String)>((0, ""))

    /// Refuses new jobs until `releaseEnqueue()`; returns once no enqueue is in progress, so the queue's job list is
    /// final apart from jobs finishing. Holds nest.
    public func holdEnqueue(_ reason: String) { hold.withLock { $0 = ($0.count + 1, reason) } }
    public func releaseEnqueue() { hold.withLock { $0.count = max(0, $0.count - 1) } }

    func enqueue(source: URL, folder: Int, file: Int?, name: String?, codec: String?, fps: Int32?, keepOriginal: Bool, uploadCopy: (created: Double, number: Int)? = nil) -> HTTPResponse {
        // under the hold lock: a root change that takes the hold never sees a job appear after its check
        hold.withLock { hold in
            if hold.count > 0 { return .text(409, hold.reason) }
            return enqueueNow(source: source, folder: folder, file: file, name: name, codec: codec, fps: fps, keepOriginal: keepOriginal, uploadCopy: uploadCopy)
        }
    }

    private func enqueueNow(source: URL, folder: Int, file: Int?, name: String?, codec: String?, fps: Int32?, keepOriginal: Bool, uploadCopy: (created: Double, number: Int)?) -> HTTPResponse {
        let library = self.library  // one index for the whole job, also if the root changes meanwhile
        guard (1...255).contains(folder) else { return .text(400, "folder must be 1–255") }
        guard (1...240).contains(fps ?? 25) else { return .text(400, "fps must be 1–240") }  // 0 reached MovieWriter and trapped the engine
        guard FileManager.default.fileExists(atPath: source.path) else { return .text(404, "source not found") }
        guard let folderURL = library.folderURL(number: folder, createAs: name.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } ?? "Folder")
        else { return .text(400, "cannot create folder \(folder)") }
        // Jobs before the disk: a job writes its file before it is marked done, so every job that is writing or wrote a file
        // shows in one of them. Needs the hold lock around all of enqueueNow: two enqueues must not both read before either appends.
        let pending = queue.jobs.filter { !$0.state.isFinished && $0.destination.deletingLastPathComponent().path == folderURL.path }
        guard let number = file ?? LibraryIndex.nextFileNumber(in: folderURL, pending: pending.map(\.destination.lastPathComponent)), (1...255).contains(number)
        else { return .text(409, "folder \(folder) is full") }
        let originalName = name ?? source.lastPathComponent
        let ext = source.pathExtension.lowercased()
        let isDirectory = (try? source.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true
        let kind: IngestJob.Kind
        let destinationExtension: String
        if isDirectory {
            kind = .sequence(fps: fps ?? 25, codec: MovieWriter.Codec.named(codec) ?? .proRes4444)
            destinationExtension = "mov"
        } else if StillSource.extensions.contains(ext) {
            kind = .still
            destinationExtension = ext
        } else {
            kind = .transcode(codec: MovieWriter.Codec.named(codec) ?? .proRes422HQ)
            destinationExtension = "mov"
        }
        let destination = folderURL.appending(path: LibraryIndex.destinationName(number: number, originalName: originalName, pathExtension: destinationExtension))
        let originals = keepOriginal ? folderURL.appending(path: "_originals") : nil
        var job = IngestJob(source: source, destination: destination, kind: kind, originalsDirectory: originals, deleteSource: !keepOriginal)
        job.uploadCopyCreated = uploadCopy?.created
        job.uploadCopyFileNumber = uploadCopy?.number
        job = queue.enqueue(job)
        logger.info("ingest queued", metadata: ["source": "\(source.lastPathComponent)", "destination": "\(destination.lastPathComponent)", "id": "\(job.id)"])
        return .json(202, Array((try? encoder.encode(job)) ?? Data()))
    }

    /// `/api/upload/<folder>/<name>` → (folder, percent-decoded file name without path components). Everything ingest
    /// refuses an upload for before its body is written is checked here (B154); the role is checked by the route.
    static func uploadComponents(_ path: String) -> (Int, String)? {
        let parts = path.dropFirst("/api/upload/".count).split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2, let folder = Int(parts[0]), (1...255).contains(folder), let decoded = parts[1].removingPercentEncoding
        else { return nil }
        // the raw last component: `URL(fileURLWithPath:)` would resolve `.` and `..` against the working directory
        let name = decoded.split(separator: "/").last.map(String.init) ?? ""
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("\0") else { return nil }  // hidden names, `.` and `..`, a NUL
        return (folder, name)
    }
}
