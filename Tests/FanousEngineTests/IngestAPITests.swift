// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Network
import Testing

@testable import FanousEngine

/// `PUT /api/upload/<folder>/<name>`: the name in the URL decides where the body is written, so it must never leave
/// `_incoming`.
@Suite(.cleansTempFiles) struct IngestAPITests {
    static func name(_ last: String, folder: String = "1") -> String? {
        IngestAPI.uploadComponents("/api/upload/\(folder)/\(last)")?.1
    }

    @Test func uploadNamesAreOneVisiblePathComponent() {
        #expect(IngestAPI.uploadComponents("/api/upload/7/clip.mov")?.0 == 7)
        #expect(Self.name("clip.mov") == "clip.mov")
        #expect(Self.name("my%20clip.mov") == "my clip.mov")
        // directories in the name, also percent-encoded ones, are dropped: what is left is the last component
        #expect(Self.name("..%2F..%2Fx.mov") == "x.mov")
        #expect(Self.name("../x.mov") == "x.mov")
        #expect(Self.name("abc/x") == "x")
        #expect(Self.name("%2Fetc%2Fpasswd") == "passwd")
        // refused: hidden, empty, a folder that is not a number or not 1–255, a NUL
        for refused in [".hidden", "", "bad%zz", "a%00.mov"] {
            #expect(Self.name(refused) == nil, "\(refused)")
        }
        for folder in ["abc", "0", "256", "-1"] {
            #expect(Self.name("x.mov", folder: folder) == nil, "folder \(folder)")
        }
        #expect(Self.name("x.mov", folder: "255") == "x.mov")
    }

    /// `.` and `..` are refused on the raw component: `URL(fileURLWithPath:)` would resolve them against the working
    /// directory, and the name would become that directory's or its parent's name (B154).
    @Test func dotNamesAreRefused() {
        for name in [".", "..", "%2E", "%2E%2E", "x%2F.."] {
            #expect(Self.name(name) == nil, "\(name)")
        }
    }

    /// A claim that fails for an I/O reason is a 500, not the 400 usage text (review of PR #291).
    @Test func aClaimThatFailsIsAServerError() throws {
        let (api, library) = try Self.api()
        try FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: library.incomingDirectory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: library.incomingDirectory.path) }
        #expect(api.handle(try Self.put("/api/upload/1/clip.mov", body: [1, 2, 3]), uploadedFile: nil).status == 500)
    }

    static func api() throws -> (IngestAPI, LibraryIndex) {
        let root = try tempDir("ingest-api")
        let library = LibraryIndex(root: root, cacheDirectory: root.appending(path: "cache"), logger: testLogger)
        let queue = IngestQueue(persistenceURL: root.appending(path: "queue.json"), logger: testLogger)
        return (IngestAPI(library: { library }, queue: queue, encoder: JSONEncoder(), logger: testLogger), library)
    }

    static func put(_ path: String, body: [UInt8] = []) throws -> HTTPRequest {
        var request = try #require(try HTTPRequest.parse(Array("PUT \(path) HTTP/1.1\r\nHost: x\r\n\r\n".utf8))).request
        request.body = body
        return request
    }

    @Test func uploadTargetStaysInIncoming() throws {
        let (api, library) = try Self.api()
        for (name, file) in [
            ("..%2F..%2Fx.mov", "x.mov"), ("%2Fetc%2Fpasswd", "passwd"), ("a%2F..%2F..%2Fb.mov", "b.mov"),
        ] {
            let target = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/\(name)")))
            #expect(
                target.deletingLastPathComponent().standardizedFileURL == library.incomingDirectory.standardizedFileURL)
            #expect(target.lastPathComponent == file)
        }
        #expect(api.uploadTarget(for: try Self.put("/api/upload/1/.hidden")) == nil)
    }

    /// A refused upload writes nothing: a folder out of range is refused before the body is written, and an upload that
    /// `enqueue` refuses after it was written (a hold) is removed again.
    @Test func refusedUploadsLeaveNothingBehind() throws {
        let (api, library) = try Self.api()
        let incoming = { (try? FileManager.default.contentsOfDirectory(atPath: library.incomingDirectory.path)) ?? [] }
        for folder in ["0", "256"] {
            #expect(api.uploadTarget(for: try Self.put("/api/upload/\(folder)/clip.mov")) == nil)
            #expect(api.handle(try Self.put("/api/upload/\(folder)/clip.mov", body: [1, 2, 3]), uploadedFile: nil).status == 400)
        }
        #expect(api.handle(try Self.put("/api/upload/1/..", body: [1, 2, 3]), uploadedFile: nil).status == 400)
        #expect(incoming().isEmpty)
        api.holdEnqueue("root change")
        #expect(api.handle(try Self.put("/api/upload/1/clip.mov", body: [1, 2, 3]), uploadedFile: nil).status == 409)
        // the streamed path: the server wrote the body to the sink's file before the route ran; a refusal removes it too
        let streamed = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/streamed.mov")))
        try Data([4, 5, 6]).write(to: streamed)
        #expect(api.handle(try Self.put("/api/upload/1/streamed.mov"), uploadedFile: streamed).status == 409)
        #expect(!FileManager.default.fileExists(atPath: streamed.path))
        api.releaseEnqueue()
        #expect(incoming().isEmpty)
    }

    /// B158: at start, an upload the process exited during (its partial file, claimed and half written, with no job) is
    /// taken away; an upload whose job is queued keeps its copy, and a hidden name (`.DS_Store`) is left alone. Before,
    /// the partial file stayed in `_incoming` for ever (measured on a test instance: 2 MiB of a 4 MiB upload, then
    /// SIGTERM, still there after the next start). The remover is the test's: the real one moves files to the Trash.
    @Test func uploadsNoJobHoldsAreRemovedAtStart() throws {
        let (api, library) = try Self.api()
        api.discard = { try FileManager.default.removeItem(at: $0) }
        #expect(api.handle(try Self.put("/api/upload/1/queued.mov", body: [1, 2, 3]), uploadedFile: nil).status == 202)
        let partial = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/partial.mov")))
        try Data(count: 1000).write(to: partial)
        let hidden = library.incomingDirectory.appending(path: ".DS_Store")
        try Data([1]).write(to: hidden)
        api.removeUnheldUploads()
        #expect(!FileManager.default.fileExists(atPath: partial.path), "the partial upload stayed")
        #expect(FileManager.default.fileExists(atPath: library.incomingDirectory.appending(path: "queued.mov").path), "the queued job lost its copy")
        #expect(FileManager.default.fileExists(atPath: hidden.path), "a hidden file was taken")
    }

    /// B158: a queue file that cannot be decoded, or cannot be read (mode 000, in the test's own folder), leaves the queue empty
    /// but not clean: the jobs it held are unknown, so nothing in `_incoming` is taken, at that start and at the next
    /// (the file went aside as `.corrupt-<time>`; before, the next start found no queue file and took every lost job's
    /// copy). With an older set-aside queue already there, the new bad file goes aside too, under its own name: both are
    /// kept, a job queued meanwhile is saved and back at the next start, and the cleanup stays off. A file the remover
    /// refuses (a volume without a Trash) stays too.
    @Test func noCleanupWithoutACleanQueueOrATrash() throws {
        for broken in ["corrupt", "unreadable", "unreadable, set aside before"] {
            let root = try tempDir("ingest-unclean")
            let queueFile = root.appending(path: "queue.json")
            try Data(broken == "corrupt" ? "not json".utf8 : "[]".utf8).write(to: queueFile)
            if broken != "corrupt" { try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: queueFile.path) }
            defer {  // readable again, wherever it went, so the temp folder can be cleaned
                for file in [queueFile] + IngestQueue.setAsideFiles(next: queueFile) {
                    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
                }
            }
            if broken == "unreadable, set aside before" { try Data("older".utf8).write(to: queueFile.appendingPathExtension("corrupt")) }
            let library = LibraryIndex(root: root, cacheDirectory: root.appending(path: "cache"), logger: testLogger)
            try FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
            let upload = library.incomingDirectory.appending(path: "upload.mov")
            try Data([1, 2, 3]).write(to: upload)
            var restored = 0
            for start in 1...2 {
                let queue = IngestQueue(persistenceURL: queueFile, logger: testLogger)
                restored = queue.jobs.count
                #expect(!queue.loadedCleanly, "\(broken), start \(start)")
                let api = IngestAPI(library: { library }, queue: queue, encoder: JSONEncoder(), logger: testLogger)
                api.discard = { try FileManager.default.removeItem(at: $0) }
                api.removeUnheldUploads()
                #expect(FileManager.default.fileExists(atPath: upload.path), "\(broken), start \(start): a file a lost job may have held was taken")
                if start == 1 { queue.enqueue(IngestJob(source: root.appending(path: "other.mov"), destination: root.appending(path: "001_other.mov"), kind: .still)) }
            }
            #expect(restored == 1, "\(broken): the job queued at the first start was not saved")
            #expect(IngestQueue.setAsideFiles(next: queueFile).count == (broken == "unreadable, set aside before" ? 2 : 1), "\(broken): \(IngestQueue.setAsideFiles(next: queueFile))")
        }
        let (api, library) = try Self.api()
        #expect(try #require(api.uploadTarget(for: try Self.put("/api/upload/1/left.mov"))).lastPathComponent == "left.mov")
        api.discard = { _ in throw CocoaError(.featureUnsupported) }
        api.removeUnheldUploads()
        #expect(FileManager.default.fileExists(atPath: library.incomingDirectory.appending(path: "left.mov").path), "a file the Trash refused was lost")
    }

    /// A queue and an API on a fresh library, the queue running (`start`) or not. The API removes files instead of
    /// moving them to the Trash, so no test touches the real one.
    static func runningAPI(_ prefix: String, start: Bool = true) throws -> (IngestAPI, IngestQueue, LibraryIndex) {
        let root = try tempDir(prefix)
        let library = LibraryIndex(root: root, cacheDirectory: root.appending(path: "cache"), logger: testLogger)
        let queue = IngestQueue(persistenceURL: root.appending(path: "queue.json"), logger: testLogger)
        if start { queue.start() }
        return (removingAPI(library, queue), queue, library)
    }

    static func removingAPI(_ library: LibraryIndex, _ queue: IngestQueue) -> IngestAPI {
        let api = IngestAPI(library: { library }, queue: queue, encoder: JSONEncoder(), logger: testLogger)
        api.discard = { try FileManager.default.removeItem(at: $0) }
        return api
    }

    static func remove(_ job: IngestJob, _ api: IngestAPI) throws -> Int {
        api.handle(try post("/api/ingest/\(job.id.uuidString)/remove"), uploadedFile: nil).status
    }

    static func allFailed(_ queue: IngestQueue, count: Int) async -> Bool {
        await waitUntil(.seconds(60)) { queue.jobs.count == count && queue.jobs.allSatisfy { if case .failed = $0.state { true } else { false } } }
    }

    /// B215: **Remove** on a failed upload job deletes the upload's own copy in `_incoming` (before, it stayed there,
    /// listed nowhere), also when the job was read back from the queue file (a restart in between). A failed job whose
    /// source the user named (`POST /api/ingest` without keeping the original) keeps its source on Remove, also when
    /// that source lies in `_incoming`: the original survives every failure.
    @Test func removingAFailedUploadJobDeletesItsCopyOnly() async throws {
        let (api, queue, library) = try Self.runningAPI("ingest-remove")
        let named = library.incomingDirectory.appending(path: "mine.webm")
        try FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
        try Data(count: 4096).write(to: named)
        var job = try Self.post("/api/ingest")
        job.body = Array(#"{"source": "\#(named.path)", "folder": 2, "keepOriginal": false}"#.utf8)
        #expect(api.handle(job, uploadedFile: nil).status == 202)
        #expect(api.handle(try Self.put("/api/upload/1/junk.webm", body: Array(repeating: 7, count: 4096)), uploadedFile: nil).status == 202)
        let copy = library.incomingDirectory.appending(path: "junk.webm")
        #expect(await Self.allFailed(queue, count: 2), "\(queue.jobs.map(\.state))")
        queue.stop()
        // a restart: the record comes back from the queue file
        let reloaded = IngestQueue(persistenceURL: library.root.appending(path: "queue.json"), logger: testLogger)
        let again = Self.removingAPI(library, reloaded)
        for failed in reloaded.jobs { #expect(try Self.remove(failed, again) == 200) }
        #expect(reloaded.jobs.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: copy.path), "the failed upload's copy stayed in _incoming")
        #expect(FileManager.default.fileExists(atPath: named.path), "Remove deleted a source the user named")
    }

    /// B215: upload A is done (its copy gone), upload B of the same name claims that name again and is still streaming
    /// (no job yet); **Remove** on A's job, offered while it is listed, leaves B's file alone.
    @Test func removingADoneUploadJobLeavesALaterUploadOfTheSameName() async throws {
        let (api, queue, library) = try Self.runningAPI("ingest-reuse")
        defer { queue.stop() }
        #expect(api.handle(try Self.put("/api/upload/1/x.png", body: [1, 2, 3]), uploadedFile: nil).status == 202)
        #expect(await waitUntil(.seconds(60)) { queue.jobs.first?.state == .done }, "\(queue.jobs.map(\.state))")
        let streaming = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/x.png")))
        #expect(streaming == library.incomingDirectory.appending(path: "x.png"), "the name was not handed out again")
        try Data(count: 1000).write(to: streaming)
        #expect(try Self.remove(try #require(queue.jobs.first), api) == 200)
        #expect(FileManager.default.fileExists(atPath: streaming.path), "Remove on the done job deleted a later upload")
    }

    /// B215 second review: the creation date alone is no identity (HFS+ keeps whole seconds: a tiny still done and
    /// uploaded again under its name within that second has the same date). A copy whose date matches but whose file
    /// number does not is kept; one that matches in both goes. Cancelled jobs stand in for finished upload jobs here.
    @Test func removeTakesOnlyTheFileWithTheRecordedIdentity() throws {
        let (api, queue, library) = try Self.runningAPI("ingest-identity", start: false)
        try FileManager.default.createDirectory(at: library.incomingDirectory, withIntermediateDirectories: true)
        for (name, numberMatches) in [("other.png", false), ("same.png", true)] {
            let file = library.incomingDirectory.appending(path: name)
            try Data([1, 2, 3]).write(to: file)
            let identity = try #require(IngestAPI.identity(file))
            var job = IngestJob(source: file, destination: library.root.appending(path: "001_\(name)"), kind: .still, deleteSource: true)
            job.uploadCopyCreated = identity.created
            job.uploadCopyFileNumber = numberMatches ? identity.number : identity.number + 1
            let queued = queue.enqueue(job)
            queue.cancel(id: queued.id)
            #expect(try Self.remove(queued, api) == 200)
            #expect(FileManager.default.fileExists(atPath: file.path) != numberMatches, "\(name): file number matches \(numberMatches)")
        }
    }

    static func post(_ path: String) throws -> HTTPRequest {
        try #require(try HTTPRequest.parse(Array("POST \(path) HTTP/1.1\r\nHost: x\r\n\r\n".utf8))).request
    }

    /// Two parallel uploads with the same name: each gets its own file the moment it asks, so B's refusal (a hold → 409)
    /// removes only B's file, never the one A claimed and is still writing (B155).
    @Test func parallelUploadsWithOneNameGetTheirOwnFiles() throws {
        let (api, _) = try Self.api()
        let a = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/clip.mov")))
        let b = try #require(api.uploadTarget(for: try Self.put("/api/upload/1/clip.mov")))
        #expect(a != b)
        #expect(FileManager.default.fileExists(atPath: a.path) && FileManager.default.fileExists(atPath: b.path))
        api.holdEnqueue("root change")
        #expect(api.handle(try Self.put("/api/upload/1/clip.mov"), uploadedFile: b).status == 409)
        #expect(api.handle(try Self.put("/api/upload/1/clip.mov", body: [1, 2, 3]), uploadedFile: nil).status == 409)
        #expect(FileManager.default.fileExists(atPath: a.path))
        api.releaseEnqueue()
    }

    /// A client that disconnects mid-stream leaves no partial file in `_incoming`, and the same upload sent in full still
    /// lands (B156). Raw TLS for the first: URLSession cannot stop halfway through a body.
    @Test func abandonedStreamedUploadLeavesNoFile() async throws {
        let (api, library) = try Self.api()
        let incoming = { (try? FileManager.default.contentsOfDirectory(atPath: library.incomingDirectory.path)) ?? [] }
        let server = try HTTPSServer(
            port: 0, identity: try StateServerTests.makeIdentity(), webRoot: URL(fileURLWithPath: "/nonexistent"), logger: testLogger
        ) { _ in nil }
        server.upload = ({ api.uploadTarget(for: $0) }, { api.handle($0, uploadedFile: $1) })
        server.start()
        defer { server.stop() }
        #expect(await waitUntil { server.boundPort != nil })
        let port = try #require(server.boundPort)
        let size = HTTPSServer.maxInlineBody + 1000

        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(tls.securityProtocolOptions, { _, _, complete in complete(true) }, .global())
        let connection = NWConnection(
            host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: NWParameters(tls: tls, tcp: .init()))
        connection.start(queue: .global())
        let head = "PUT /api/upload/1/partial.mov HTTP/1.1\r\nHost: x\r\nContent-Length: \(size)\r\n\r\n"
        connection.send(content: Data(head.utf8) + Data(count: 1000), completion: .idempotent)
        let partial = { (try? FileManager.default.attributesOfItem(atPath: library.incomingDirectory.appending(path: "partial.mov").path))?[.size] as? Int ?? 0 }
        #expect(await waitUntil { partial() == 1000 })  // the server is streaming into its file
        connection.cancel()
        #expect(await waitUntil { incoming().isEmpty }, "\(incoming())")

        var request = URLRequest(url: URL(string: "https://127.0.0.1:\(port)/api/upload/1/partial.mov")!)
        request.httpMethod = "PUT"
        let session = URLSession(configuration: .ephemeral, delegate: StateServerTests.TrustAll(), delegateQueue: nil)
        let (_, response) = try await session.upload(for: request, from: Data(count: size))
        #expect((response as? HTTPURLResponse)?.statusCode == 202)
        #expect(incoming() == ["partial.mov"])
    }
}
