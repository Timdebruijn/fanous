// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Metal
import Logging
import Synchronization
import Testing

@testable import FanousEngine

@Suite(.cleansTempFiles)
struct LibraryIndexTests {
    /// B470: a thumbnail is written to a temporary file and renamed into place, so its name never holds a part-written
    /// JPEG (a write stopped by a full disk left the bytes written so far there, which `make` then served). Shown by the
    /// file's identity: a hard link to the earlier file keeps the earlier bytes; a write in place changed them.
    @Test func aThumbnailIsWrittenByRename() throws {
        let directory = try tempDir("fanous-thumbnail-write")
        let url = directory.appending(path: "t.jpg"), link = directory.appending(path: "link.jpg")
        func image(_ grey: UInt8) throws -> CGImage {
            try #require(Thumbnailer.image(rgba: [UInt8](repeating: grey, count: 16 * 16 * 4), width: 16, height: 16))
        }
        #expect(Thumbnailer.writeJPEG(try image(0), to: url))
        let first = try Data(contentsOf: url)
        try FileManager.default.linkItem(at: url, to: link)
        #expect(Thumbnailer.writeJPEG(try image(255), to: url))
        #expect(try Data(contentsOf: url) != first, "the new picture is at the name")
        #expect(try Data(contentsOf: link) == first, "the earlier file was replaced, not rewritten in place")
    }

    static func touch(_ url: URL, bytes: Int = 16) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0, count: bytes).write(to: url)
    }

    @Test func prefixes() {
        #expect(LibraryIndex.prefixNumber("012_Show") == 12)
        #expect(LibraryIndex.prefixNumber("1 intro.mov") == 1)
        #expect(LibraryIndex.prefixNumber("255.png") == 255)
        #expect(LibraryIndex.prefixNumber("256_too_big") == nil)
        #expect(LibraryIndex.prefixNumber("0000_leading") == nil)
        #expect(LibraryIndex.prefixNumber("intro.mov") == nil)
        #expect(LibraryIndex.prefixNumber("0_zero") == nil)
        #expect(LibraryIndex.prefixNumber("1234_four_digits") == nil)
    }

    /// B389: the decoder warm-up starts for a library with a ProRes movie the engine plays, and for no other.
    @Test func aLibraryHoldsProResOnlyWithAPlayableProResMovie() {
        func snapshot(_ codec: String, _ status: LibraryItem.Status) -> LibrarySnapshot {
            let item = LibraryItem(
                folder: 1, file: 1, name: "clip", path: "/lib/001_A/001_clip.mov", kind: .movie, status: status, reason: nil,
                metadata: MediaMetadata(width: 1920, height: 1080, frameRate: 25, duration: 10, codec: codec, hasAlpha: false, audioChannels: 0, audioSampleRate: 0, frameCount: 250),
                thumbnail: nil, modified: 0, size: 1)
            return LibrarySnapshot(root: "/lib", rootExists: true, folders: [LibraryFolder(number: 1, name: "A", path: "/lib/001_A", items: [item])], scannedAt: 0, fileCount: 1, invalidCount: 0)
        }
        #expect(snapshot("apch", .playable).holdsProRes)
        #expect(snapshot("ap4h", .playable).holdsProRes)
        #expect(!snapshot("Hap1", .playable).holdsProRes)
        #expect(!snapshot("apch", .needsTranscode).holdsProRes)  // ProRes in another container does not play
        #expect(!snapshot("apch", .probing).holdsProRes)
        #expect(!LibrarySnapshot.empty.holdsProRes)
    }

    /// B389: the index that replaces the engine's on another root starts the warm-up like it (the engine's own hook
    /// read the old index after a root change); a test's index does not. Empty roots: nothing to warm for.
    @Test func aReplacementIndexWarmsDecodersLikeTheOneItReplaces() throws {
        let cache = try tempDir("fanous-warm-cache")
        let index = LibraryIndex(root: try tempDir("fanous-warm-a"), cacheDirectory: cache, logger: testLogger)
        #expect(!index.warmsDecoders)
        let plain = index.replacement(root: try tempDir("fanous-warm-b"))
        defer { plain.stop() }
        #expect(!plain.warmsDecoders)
        index.warmsDecoders = true
        let next = index.replacement(root: try tempDir("fanous-warm-c"))
        defer { next.stop() }
        #expect(next.warmsDecoders)
    }

    /// Numbering, invalid names, duplicates, ignored folders; files are empty so every probe ends "unreadable".
    @Test func scanClassifiesNamesAndDuplicates() throws {
        let root = try tempDir("fanous-library")
        try Self.touch(root.appending(path: "001_Opening/001_intro.mov"))
        try Self.touch(root.appending(path: "001_Opening/002_title.png"))
        try Self.touch(root.appending(path: "001_Opening/002_dup.png"))
        try Self.touch(root.appending(path: "001_Opening/noprefix.mov"))
        try Self.touch(root.appending(path: "001_Opening/_originals/002_title.psd"))
        try Self.touch(root.appending(path: "001_Opening/notes.txt"))
        try Self.touch(root.appending(path: "012_Show/004_loop.mov"))
        try Self.touch(root.appending(path: "12_Dup/001_x.mov"))
        try Self.touch(root.appending(path: "Unnumbered/001_y.mov"))
        try Self.touch(root.appending(path: "_incoming/upload.mp4"))
        try FileManager.default.createDirectory(at: root.appending(path: "012_Show/005_sequence"), withIntermediateDirectories: true)
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        index.rescan()
        let snapshot = index.snapshot
        #expect(snapshot.rootExists)
        #expect(snapshot.folders.map(\.name) == ["001_Opening", "012_Show", "12_Dup", "Unnumbered"])
        #expect(snapshot.folders.map(\.number) == [1, 12, nil, nil])
        let opening = snapshot.folders[0]
        #expect(opening.items.map(\.name) == ["001_intro.mov", "002_dup.png", "002_title.png", "noprefix.mov"])  // notes.txt and _originals ignored
        #expect(opening.items[0].file == 1 && opening.items[0].kind == .movie && opening.items[0].status == .probing)
        #expect(opening.items[1].file == 2 && opening.items[1].kind == .still)
        #expect(opening.items[2].status == .invalid && opening.items[2].reason?.contains("duplicate") == true && opening.items[2].file == nil)
        #expect(opening.items[3].status == .invalid && opening.items[3].reason?.contains("prefix") == true)
        let show = snapshot.folders[1]
        #expect(show.items.map(\.kind) == [.movie, .sequence])
        #expect(snapshot.folders[2].items.allSatisfy { $0.status == .invalid })
        #expect(snapshot.folders[3].items.allSatisfy { $0.status == .invalid })
        #expect(snapshot.invalidCount == 4)
        #expect(snapshot.fileCount == 8)
        // nothing resolves before probing proves playability
        #expect(index.resolve(MediaKey(folder: 1, file: 1)) == nil)
    }

    /// 10 000 files scan in well under a second and the probe queue stays bounded by the file count.
    @Test(.offPool) func tenThousandFiles() throws {
        let root = try tempDir("fanous-library")
        for folder in 1...40 {
            let dir = root.appending(path: String(format: "%03d_Folder", folder))
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in 1...250 {
                FileManager.default.createFile(atPath: dir.appending(path: String(format: "%03d_clip.mov", file)).path, contents: nil)
            }
        }
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        let start = Date()
        index.rescan()
        let elapsed = Date().timeIntervalSince(start)
        let snapshot = index.snapshot
        #expect(snapshot.fileCount == 10_000)
        #expect(snapshot.invalidCount == 0)
        #expect(snapshot.folders.count == 40)
        #expect(elapsed < 5, Comment(rawValue: "scan took \(elapsed) s"))
    }

    /// A root missing at start behind a symlink is watched once it is made (B140): FSEvents never matched it before.
    @Test func aMissingRootBehindASymlinkIsWatchedOnceMade() async throws {
        let base = try tempDir("fanous-library-link")
        try FileManager.default.createDirectory(at: base.appending(path: "real"), withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: base.appending(path: "link"), withDestinationURL: base.appending(path: "real"))
        let root = base.appending(path: "link/Fanous Library")
        let index = LibraryIndex(root: root, cacheDirectory: base.appending(path: "cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(!index.snapshot.rootExists)
        try Self.touch(root.appending(path: "001_Show/001_a.mov"))
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.number == 1 })
        // a missing top-level folder: "//x" would get no events
        let topLevel = "/fanous-no-such-\(UUID().uuidString)/Fanous Library"
        #expect(LibraryIndex.watchPath(URL(fileURLWithPath: topLevel)) == topLevel)
    }

    /// B329: writes the scan never lists (an upload into `_incoming`, an ingest temp file, `_originals`) start no rescan;
    /// a new numbered file does, and only that rescan gives clients a new `scannedAt`.
    @Test func writesUnderHiddenOrUnderscoreNamesStartNoRescan() async throws {
        let root = try tempDir("fanous-library")
        try Self.touch(root.appending(path: "001_Show/001_a.mov"))
        // written long ago: a file written just now is scanned again until it settles (B430), which this test would count
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: root.appending(path: "001_Show/001_a.mov").path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        // FSEvents can still deliver this test's own setup (the root, the folder, 001_a.mov) after start: their event ids
        // come after the stream's "since now" (measured: three events about 0.5 s after start, one rescan of the same
        // files). The baseline is taken once no rescan came for 1.5 s (FSEvents latency 0.5 s plus the 0.5 s throttle).
        var scans = index.rescans.load(ordering: .relaxed)
        var quietSince = ContinuousClock.now
        let settle = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now - quietSince < .milliseconds(1500), ContinuousClock.now < settle {
            try await Task.sleep(for: .milliseconds(50))
            let now = index.rescans.load(ordering: .relaxed)
            if now != scans { (scans, quietSince) = (now, .now) }
        }
        let stamp = index.snapshot.scannedAt
        // a 2 s burst, one write every 50 ms, as an upload or an ingest writes
        for n in 0..<40 {
            try Self.touch(root.appending(path: "_incoming/upload.mov"), bytes: 1024 * (n + 1))
            try Self.touch(root.appending(path: "001_Show/.ingest-\(n % 4).mov"), bytes: 1024 * (n + 1))
            try Self.touch(root.appending(path: "001_Show/_originals/\(n % 4).mov"))
            try await Task.sleep(for: .milliseconds(50))
        }
        try await Task.sleep(for: .milliseconds(1000))  // FSEvents latency 0.5 s plus the 0.5 s debounce
        #expect(index.rescans.load(ordering: .relaxed) == scans, "rescans during the burst")
        #expect(index.snapshot.scannedAt == stamp)
        try Self.touch(root.appending(path: "001_Show/002_b.mov"))
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.fileCount == 2 })
        #expect(index.snapshot.scannedAt > stamp)
        // the ingest's last step: its hidden temp file renamed to the numbered name
        try Self.touch(root.appending(path: "001_Show/.ingest-x.mov"))
        try FileManager.default.moveItem(at: root.appending(path: "001_Show/.ingest-x.mov"), to: root.appending(path: "001_Show/003_c.mov"))
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.fileCount == 3 }, "the rename onto a listed name rescans")
        #expect(LibraryIndex.ignoredEvent("/r/_incoming", watched: "/r") && LibraryIndex.ignoredEvent("/r/001_A/.x", watched: "/r/"))
        #expect(!LibraryIndex.ignoredEvent("/r", watched: "/r") && !LibraryIndex.ignoredEvent("/r/001_A/002_b.mov", watched: "/r"))
        #expect(!LibraryIndex.ignoredEvent("/elsewhere/_x", watched: "/r"), "a path outside the root rescans")
    }

    /// B329: a rescan that finds the files the last one left keeps `scannedAt` and calls no change hook. B430: a file that
    /// changes starts waiting (a change: its tile reads "probing…"), stays waiting while it changes again (no change), and
    /// is a change once more when it is no longer being written. No step depends on how long the test takes: the file
    /// starts with an old date (with the date of its making it counted as being written for 2 s, and the checks held only
    /// while the test got that far within them: seen failing on a loaded Mac), "still being written" is judged against the
    /// last scan, and the settle time since a listing runs on the index's injected uptime clock, which the test advances.
    @Test func aRescanOfTheSameFilesKeepsScannedAt() async throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.mov")
        try Self.touch(file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -120)], ofItemAtPath: file.path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        let clock = TestClock()
        index.uptime = { clock.read() }
        final class Changes: Sendable { let count = Atomic<Int>(0) }
        let changes = Changes()
        index.onChange = { changes.count.wrappingAdd(1, ordering: .relaxed) }
        index.rescan()
        let stamp = index.snapshot.scannedAt
        #expect(stamp > 0 && changes.count.load(ordering: .relaxed) == 1)
        try await Task.sleep(for: Self.pause)
        index.rescan()
        #expect(index.snapshot.scannedAt == stamp && changes.count.load(ordering: .relaxed) == 1)
        try Self.touch(file, bytes: 32)
        try await Task.sleep(for: Self.pause)
        index.rescan()
        let waiting = index.snapshot.scannedAt
        #expect(waiting > stamp && changes.count.load(ordering: .relaxed) == 2, "a file that changed since the last scan starts waiting: a change")
        try Self.touch(file, bytes: 64)
        try await Task.sleep(for: Self.pause)
        index.rescan()
        #expect(index.snapshot.scannedAt == waiting && changes.count.load(ordering: .relaxed) == 2, "a file still being written changed")  // B430
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.path)
        try await Task.sleep(for: Self.pause)
        index.rescan()
        #expect(index.snapshot.scannedAt == waiting, "a new date since the last scan: still being written")
        try await Task.sleep(for: Self.pause)
        clock.set(10)  // past the settle time since that scan
        index.rescan()
        #expect(index.snapshot.scannedAt > waiting && changes.count.load(ordering: .relaxed) == 3, "settled: a change")
    }
    /// Between the steps of `aRescanOfTheSameFilesKeepsScannedAt`; 2.5 s here (past the 2 s date window) must not change
    /// its result.
    static let pause: Duration = .milliseconds(20)

    /// B430: a file whose date lies in the past but whose size grew since the last scan (a server clock that is off, a date
    /// set only at close, a 2 s date resolution) is still being written: not queued for a probe until a scan finds it as the
    /// one before. No probe thread: the queue is read right after each scan.
    @Test func aFileThatGrewSinceTheLastScanWaitsWhateverItsDate() throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.mov")
        let date = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 60).rounded())
        try Self.touch(file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        let clock = TestClock()
        index.uptime = { clock.read() }
        index.rescan()
        #expect(index.pendingProbeCount == 1, "a new file with an old date is queued at once")
        try Self.touch(file, bytes: 32)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        index.rescan()
        #expect(index.pendingProbeCount == 0, "queued although it grew since the last scan")
        #expect(index.snapshot.folders.first?.items.first?.status == .probing)
        clock.set(3)  // past the settle time since that scan
        index.rescan()
        #expect(index.pendingProbeCount == 1, "not queued once settled")
    }

    /// B430: a change moves the listing a waiting file is compared with: on the injected clock, listed at 0, grown at 1.5,
    /// a scan at 2.1 still waits (0.6 s since the change), one at 3.6 settles.
    @Test func aChangeMovesTheListingItIsComparedWith() throws {
        let (index, file, date) = try Self.listedFile()
        let clock = TestClock()
        index.uptime = { clock.read() }
        index.rescan()
        try Self.grow(file, to: 32, keeping: date)
        index.rescan()
        #expect(index.pendingProbeCount == 0, "queued although it grew")
        clock.set(1.5)
        try Self.grow(file, to: 64, keeping: date)
        index.rescan()
        clock.set(2.1)
        index.rescan()
        #expect(index.pendingProbeCount == 0, "settled 0.6 s after it changed: the listing did not move")
        clock.set(3.6)
        index.rescan()
        #expect(index.pendingProbeCount == 1, "not queued 2.1 s after it changed")
    }

    /// B430: a listing is dated when its file is stat'd, not when the scan started: on a slow volume scan A reaches the
    /// file 1.5 s after it started and finds it changed; scan B, brought forward to 2.0, reaches it at 2.1 and must not
    /// settle it, seen unchanged 0.6 s apart (the clock: one read before and one after each file's stat).
    @Test func aListingIsDatedWhenItsFileIsStatted() throws {
        let (index, file, date) = try Self.listedFile()
        let clock = TestClock()
        index.uptime = { clock.read() }
        index.rescan()
        try Self.grow(file, to: 32, keeping: date)
        clock.set(0, 1.5)
        index.rescan()
        clock.set(2.0, 2.1)
        index.rescan()
        #expect(index.pendingProbeCount == 0, "settled, seen unchanged 0.6 s apart")
        clock.set(3.6)
        index.rescan()
        #expect(index.pendingProbeCount == 1)
    }

    /// An index (not started) on one movie file with a date a minute old.
    static func listedFile() throws -> (LibraryIndex, URL, Date) {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.mov")
        let date = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 60).rounded())
        try touch(file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        return (LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger), file, date)
    }

    static func grow(_ file: URL, to bytes: Int, keeping date: Date) throws {
        try touch(file, bytes: bytes)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
    }

    /// B430: an uptime clock a test sets: `set(a, b, …)` answers a, then b, … one per read and then the last for good.
    final class TestClock: Sendable {
        private let values = Mutex<[Double]>([0])
        func set(_ first: Double, _ rest: Double...) { values.withLock { $0 = [first] + rest } }
        func read() -> Double { values.withLock { $0.count > 1 ? $0.removeFirst() : $0[0] } }
    }

    /// B430: a waiting file settles only at a scan `settleTime` after the listing it is compared with: two scans back to back
    /// (a settle rescan and an event's, a Rescan) both see the same size and date between two writes of a copy, which
    /// settled it in the middle of the copy. A change moves the listing it is compared with. No probe thread, no clock: the
    /// queue is read right after each scan.
    @Test func aWaitingFileDoesNotSettleAtAScanTooSoon() throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.mov")
        let date = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 60).rounded())
        try Self.touch(file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.settleTime = 30  // never reached here
        index.rescan()
        try Self.touch(file, bytes: 32)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
        index.rescan()
        #expect(index.pendingProbeCount == 0, "queued although it grew")
        index.rescan()
        #expect(index.pendingProbeCount == 0, "settled at a scan right after the one that saw it grow")
        index.rescan()
        #expect(index.pendingProbeCount == 0)
        #expect(index.snapshot.folders.first?.items.first?.status == .probing)
    }

    /// B430: a queued probe whose file a later scan listed under another key (being written again) reads nothing.
    @Test func aProbeOfAFileThatChangedSinceItWasQueuedIsSkipped() throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.png")
        try Self.png(file)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.rescan()
        index.probe(file, listedAs: "\(file.path)|0|0|v2")
        #expect(index.probes.load(ordering: .relaxed) == 0)
        #expect(index.snapshot.folders.first?.items.first?.status == .probing, "a result landed")
    }

    /// B430: a pending settle rescan (2 s) is brought forward by a request for a sooner one (an FSEvents burst, Rescan).
    @Test func aSoonerRescanBringsAPendingOneForward() async throws {
        let root = try tempDir("fanous-library")
        try FileManager.default.createDirectory(at: root.appending(path: "001_Show"), withIntermediateDirectories: true)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        let scans = index.rescans.load(ordering: .relaxed)
        index.scheduleRescan(after: 30)
        index.scheduleRescan(after: 0.1)
        #expect(await waitUntil(.seconds(5), every: .milliseconds(20)) { index.rescans.load(ordering: .relaxed) > scans }, "the sooner request waited for the later one")
    }

    /// B430: a file copied into a numbered folder (one append every 100 ms, as a copy grows it; on one open file, or opened
    /// for each append, which gives FSEvents an event and a rescan each time) is not probed while
    /// it grows, and its growth bumps no `scannedAt` (every client refetches `/api/library` on one); it shows "probing"
    /// meanwhile and is probed once, after it stopped growing, with a new `scannedAt` for its result; nothing is written to
    /// the cache while it grows. In show mode too.
    /// The settle time is shortened to 1 s and the copy to 1.5 s; the measurements in PR #543 used 2 s and 20 s.
    @Test(arguments: [(false, false), (false, true), (true, true)])
    func aGrowingFileIsProbedOnceItStopsGrowing(inShow: Bool, reopen: Bool) async throws {
        let root = try tempDir("fanous-library")
        try Self.png(root.appending(path: "001_Show/001_a.png"))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: root.appending(path: "001_Show/001_a.png").path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        final class Changes: Sendable { let count = Atomic<Int>(0) }
        let changes = Changes()
        index.onChange = { changes.count.wrappingAdd(1, ordering: .relaxed) }
        index.thumbnailer = { _, _, _ in "t.jpg" }
        index.paused = inShow
        index.settleTime = 1  // above the 100 ms between appends with margin for a loaded Mac
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { index.resolve(MediaKey(folder: 1, file: 1)) != nil }, "an old file is probed at once")
        // its cache write comes at the drain, after it resolves: on the hosted VM it came after the baseline below once and
        // counted as a write during the copy (0 probes of the copy, run 46727491887)
        if !inShow { #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 }, "the setup file's cache write never came") }
        let (scans, probes, changed) = (index.rescans.load(ordering: .relaxed), index.probes.load(ordering: .relaxed), changes.count.load(ordering: .relaxed))
        let writes = index.cacheWrites.load(ordering: .relaxed)
        let copy = root.appending(path: "001_Show/002_copy.mov")
        FileManager.default.createFile(atPath: copy.path, contents: nil)
        var handle = try FileHandle(forWritingTo: copy)
        let seconds = 1.5
        let chunk = Data(repeating: 7, count: 64 * 1024)
        var copying: [LibraryItem.Status] = []
        var (longest, last) = (Duration.zero, ContinuousClock.now)
        for step in 0..<Int(seconds * 10) {
            if reopen { try handle.close(); handle = try FileHandle(forWritingTo: copy); try handle.seekToEnd() }
            try handle.write(contentsOf: chunk)
            try await Task.sleep(for: .milliseconds(step == Self.stallAt ? 2600 : 100))
            (longest, last) = (max(longest, ContinuousClock.now - last), ContinuousClock.now)
            if let item = index.snapshot.folders.first?.items.first(where: { $0.file == 2 }) { copying.append(item.status) }
        }
        try handle.close()
        let during = (index.rescans.load(ordering: .relaxed) - scans, index.probes.load(ordering: .relaxed) - probes, changes.count.load(ordering: .relaxed) - changed)
        // A copy with a gap of half the settle time or more between two appends is the stalled copy of B518 (the file is
        // read in the gap), not this test's steadily growing one: on a loaded Mac the 100 ms sleeps ran past 1 s (seen in a
        // parallel suite run; a 2.6 s stall at one step gives the same failures). What happened during it is not judged then.
        let steady = longest < .milliseconds(500)
        if steady { #expect(index.cacheWrites.load(ordering: .relaxed) == writes, "the cache was written while the file grew") }
        let stamp = index.snapshot.scannedAt
        #expect(await waitUntil(.seconds(10), every: .milliseconds(50)) { index.snapshot.folders.first?.items.first { $0.file == 2 }?.status == .unreadable }, "not probed after the copy")
        #expect(await waitUntil(every: .milliseconds(20)) { index.snapshot.scannedAt > stamp }, "the probe's result was not announced")
        let after = (index.rescans.load(ordering: .relaxed) - scans, index.probes.load(ordering: .relaxed) - probes, changes.count.load(ordering: .relaxed) - changed)
        print("B430 measure: \(inShow ? "show mode, " : "")\(seconds) s copy\(reopen ? ", reopened per append" : ""): during: \(during.0) rescans, \(during.1) probes, \(during.2) change hooks; until probed: \(after.0) rescans, \(after.1) probes, \(after.2) change hooks; statuses seen \(Set(copying.map(\.rawValue)).sorted())")
        guard steady else { return print("B430 measure: not judged, the copy stalled for \(longest)") }
        #expect(during.1 == 0, "probed while it grew")
        #expect(after.1 == 1, "probed more than once")
        #expect(Set(copying).isSubset(of: [.probing]), "shown as something else than probing while it grew")
        #expect(during.2 <= 1, "the growth stamped scannedAt")  // the file appearing is one
    }

    /// The step of `aGrowingFileIsProbedOnceItStopsGrowing`'s copy that stalls for 2.6 s; nil: none. Set to 5, the test must
    /// still pass, without judging what happened during the copy.
    static let stallAt: Int? = nil

    /// B299: the stamp a layer's failed open is compared with is that of a playable file only. A file replaced while a layer
    /// opened it is listed as probing under its new key before the probe makes it playable under the same key: a stamp
    /// taken while it was probing must differ from the playable one, or the failed open is never retried.
    @Test func aFileStampsOnlyWhilePlayable() async throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_a.png")
        try Self.png(file)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: file.path)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.rescan()  // not started: listed, not probed
        let key = MediaKey(folder: 1, file: 1)
        #expect(index.item(key)?.status == .probing)
        let whileProbing = index.playableStamp(key)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { index.resolve(key) != nil })
        #expect(index.playableStamp(key) != nil)
        #expect(whileProbing != index.playableStamp(key), "a stamp taken while probing equals the playable one")
    }

    /// A 2×2 PNG: enough for the still probe to call it playable.
    static func png(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try writePNG(cgImage(rgba: [UInt8](repeating: 0, count: 16), width: 2, height: 2), to: url)
    }

    @Test func rootProblems() throws {
        let root = try tempDir("fanous-library")
        try Self.touch(root.appending(path: "file.txt"))
        #expect(LibraryIndex.rootProblem(root.path) == nil)
        #expect(LibraryIndex.rootProblem("Movies/Fanous Library")?.contains("absolute") == true)
        #expect(LibraryIndex.rootProblem(root.appending(path: "missing").path)?.contains("does not exist") == true)
        #expect(LibraryIndex.rootProblem(root.appending(path: "file.txt").path)?.contains("not a folder") == true)
    }

    @Test func ingestTargets() throws {
        let root = try tempDir("fanous-library")
        try Self.touch(root.appending(path: "003_Show/001_a.mov"))
        try Self.touch(root.appending(path: "003_Show/002_b.mov"))
        try Self.touch(root.appending(path: "003_Show/004_d.mov"))
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        index.rescan()
        #expect(LibraryIndex.nextFileNumber(in: root.appending(path: "003_Show")) == 3)
        #expect(LibraryIndex.nextFileNumber(in: root.appending(path: "003_Show"), pending: ["003_c.mov"]) == 5)
        #expect(LibraryIndex.nextFileNumber(in: root.appending(path: "009_Missing")) == 1)
        #expect(index.folderURL(number: 3)?.lastPathComponent == "003_Show")
        #expect(index.folderURL(number: 9) == nil)
        #expect(index.folderURL(number: 9, createAs: "New: Folder")?.lastPathComponent == "009_New_ Folder")
        #expect(index.folderURL(number: 9, createAs: "Other")?.lastPathComponent == "009_New_ Folder", "on disk, not yet indexed")
        try Self.touch(root.appending(path: "005_A"))  // a file, not a folder
        for name in ["5_Dup", "005_Show"] { try FileManager.default.createDirectory(at: root.appending(path: name), withIntermediateDirectories: false) }
        #expect(index.folderURL(number: 5)?.lastPathComponent == "005_Show")
        index.rescan()
        #expect(index.snapshot.folders.first { $0.number == 5 }?.name == "005_Show", "the folder the index keeps for a duplicate number")
        #expect(index.createFolder(number: 9, name: "Third") == .exists(root.appending(path: "009_New_ Folder")))
        #expect(index.createFolder(number: 10, name: "Ten") == .created(root.appending(path: "010_Ten")))
        #expect(LibraryIndex.destinationName(number: 7, originalName: "12 intro loop.MOV", pathExtension: "mov") == "007_intro loop.mov")
        #expect(LibraryIndex.destinationName(number: 7, originalName: "../../evil.mp4", pathExtension: "mov") == "007_evil.mov")
        #expect(LibraryIndex.destinationName(number: 7, originalName: "123", pathExtension: "png") == "007_media.png")
    }

    /// B141: twenty clients creating one number at once make one folder; the others see it exist.
    @Test func concurrentFolderCreatesMakeOneFolder() async throws {
        let root = try tempDir("fanous-library")
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        let results = await withTaskGroup(of: LibraryIndex.FolderCreate.self) { group in
            for i in 0..<20 { group.addTask { index.createFolder(number: 7, name: "Client \(i)") } }
            return await group.reduce(into: []) { $0.append($1) }
        }
        let created = results.compactMap { if case .created(let url) = $0 { url } else { nil } }
        #expect(created.count == 1, "\(results)")
        #expect(results.allSatisfy { $0 == .exists(created[0]) || $0 == .created(created[0]) }, "\(results)")  // any client may win the lock
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).filter { LibraryIndex.prefixNumber($0) == 7 }.count == 1)
    }

    /// B142: a root that cannot be written gives no URL for a folder that does not exist.
    @Test func folderCreateFailsOnAReadOnlyRoot() throws {
        let root = try tempDir("fanous-library")
        let readOnly = root.appending(path: "root")
        try FileManager.default.createDirectory(at: readOnly, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly.path) }
        let index = LibraryIndex(root: readOnly, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        #expect(index.createFolder(number: 1, name: "One") == .failed)
        #expect(index.folderURL(number: 1, createAs: "One") == nil)
        #expect(!FileManager.default.fileExists(atPath: readOnly.appending(path: "001_One").path))
    }

    /// B161: the common video containers are listed (they were skipped without a word); text and subtitles stay out.
    @Test func otherVideoContainersAreListed() throws {
        let root = try tempDir("fanous-library")
        for name in ["001_a.webm", "002_b.mpg", "003_c.m2ts", "004_d.WMV", "005_e.flv", "006_f.3gp", "notes.txt", "007_g.srt"] {
            try Self.touch(root.appending(path: "001_Show/\(name)"))
        }
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        index.rescan()
        let items = index.snapshot.folders[0].items
        #expect(items.map(\.name) == ["001_a.webm", "002_b.mpg", "003_c.m2ts", "004_d.WMV", "005_e.flv", "006_f.3gp"])
        #expect(items.allSatisfy { $0.kind == .movie && $0.status == .probing })
        #expect(items.map(\.file) == [1, 2, 3, 4, 5, 6])
    }

    /// B161: a newly listed container never takes a number from an entry listed before, also when its name sorts first;
    /// a sequence folder with a container's extension is no late file and keeps its number as before.
    @Test func newlyListedContainersKeepExistingNumbers() throws {
        let root = try tempDir("fanous-library")
        for name in ["001_0early.webm", "001_clip.mov", "002_gap.webm", "003_clip.mp4", "003_a.flv", "004_x.png"] {
            try Self.touch(root.appending(path: "001_Show/\(name)"))
        }
        try FileManager.default.createDirectory(at: root.appending(path: "001_Show/004_shots.mpg"), withIntermediateDirectories: true)
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        index.rescan()
        let items = index.snapshot.folders[0].items
        let numbered = Dictionary(uniqueKeysWithValues: items.compactMap { item in item.file.map { ($0, item.name) } })
        #expect(numbered == [1: "001_clip.mov", 2: "002_gap.webm", 3: "003_clip.mp4", 4: "004_shots.mpg"])
        let duplicates = items.filter { $0.status == .invalid }.map(\.name).sorted()
        #expect(duplicates == ["001_0early.webm", "003_a.flv", "004_x.png"])
        #expect(items.filter { $0.status == .invalid }.allSatisfy { $0.reason?.contains("duplicate file number") == true })
    }

    /// B161: a numbered file of a newly listed container is a CITP/MSEX media element like an `.mkv` (any probe status),
    /// so the elements after it shift by one; the DMX range keeps the file number.
    @Test func newlyListedContainersAreMSEXElements() throws {
        let root = try tempDir("fanous-library")
        for name in ["001_a.mov", "002_b.mkv", "003_c.webm", "004_d.mov"] { try Self.touch(root.appending(path: "001_Show/\(name)")) }
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        index.rescan()
        let elements = try #require(index.snapshot.msexLibraries.first?.elements)
        #expect(elements.map(\.name) == ["001_a.mov", "002_b.mkv", "003_c.webm", "004_d.mov"])
        #expect(elements.map(\.file) == [1, 2, 3, 4])
    }

    /// A probed library (one playable PNG, one empty `.mov` that cannot be opened) and its cache file; the cache holds the
    /// unreadable entry with `reason` and `version` as given (nil version = as a build from before B220 wrote it).
    private func probedLibrary(reason: String, version: Int?) async throws -> (root: URL, cache: URL, probed: String?) {
        let root = try tempDir("fanous-library")
        try Self.png(root.appending(path: "001_Show/001_still.png"))
        try Self.touch(root.appending(path: "001_Show/002_broken.mov"), bytes: 0)
        let cache = root.appending(path: ".cache")
        let first = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        first.start()
        #expect(await waitUntil(every: .milliseconds(50)) { first.snapshot.folders.first?.items.allSatisfy { $0.status != .probing } == true })
        first.stop()
        let file = cache.appending(path: "library-index.json")
        var entries = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: [String: Any]])
        let probed = first.snapshot.folders.first?.items.last?.reason  // what the first run wrote: the current text
        for (key, var entry) in entries where entry["reason"] != nil {
            entry["reason"] = reason
            entry["reasonsVersion"] = version
            entries[key] = entry
        }
        try JSONSerialization.data(withJSONObject: entries).write(to: file)
        return (root, cache, probed)
    }

    /// B220: a reason cached by an older build is stale, a playable entry is not.
    @Test func staleReasonsAreProbedAgainAndPlayableEntriesAreNot() async throws {
        let (root, cache, current) = try await probedLibrary(reason: "old text", version: nil)
        #expect(current != nil && current != "old text")
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        final class Thumbnails: Sendable { let count = Atomic<Int>(0) }
        let thumbnails = Thumbnails()
        index.thumbnailer = { _, _, _ in thumbnails.count.wrappingAdd(1, ordering: .relaxed); return "thumb.jpg" }
        index.rescan()  // no probe thread: what is still .probing now is what a probe would run
        var items = try #require(index.snapshot.folders.first?.items)
        #expect(items.map(\.status) == [.playable, .probing], "the playable entry hits the cache, the stale unreadable one is a miss")
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.allSatisfy { $0.status != .probing } == true })
        items = try #require(index.snapshot.folders.first?.items)
        #expect(items.map(\.status) == [.playable, .unreadable])
        #expect(items[1].reason == current, "the re-probe wrote the current text")
        #expect(thumbnails.count.load(ordering: .relaxed) == 0, "a cache hit is not thumbnailed again")
    }

    /// B220: written by this version, nothing is probed again.
    @Test func currentReasonsAreCacheHits() async throws {
        let (root, cache, _) = try await probedLibrary(reason: "current text", version: LibraryIndex.reasonsVersion)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        let items = try #require(index.snapshot.folders.first?.items)
        #expect(items.map(\.status) == [.playable, .unreadable])
        #expect(items[1].reason == "current text")
    }

    /// B216: a file whose probe failed once (no read permission) and that is fine later with the same size and date is
    /// read again at an explicit Rescan (`POST /api/library/rescan`), not at another scan (a change in Finder). The old
    /// Rescan took the cached unreadable entry, so the file stayed unreadable until it changed.
    @Test func anExplicitRescanReadsAnUnreadableFileAgain() async throws {
        let root = try tempDir("b216-library")
        let still = root.appending(path: "001_Show/001_still.png")
        try Self.png(still)
        // settled long ago (B430) and unreadable: the probe cannot open it
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600), .posixPermissions: 0o000], ofItemAtPath: still.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: still.path) }
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        let status = { index.snapshot.folders.first?.items.first?.status }
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { status() == .unreadable }, "the probe of the unreadable file did not fail")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: still.path)  // size and date stay
        index.rescan()
        #expect(status() == .unreadable, "a scan that is no Rescan read the unreadable file again")
        index.scheduleRescan(reprobingUnreadable: true)
        #expect(await waitUntil(every: .milliseconds(50)) { status() == .playable }, "the Rescan did not read the file again")
    }

    /// B216: three stills settled long ago (B430) whose cache entries say unreadable, the third because the engine stopped
    /// twice while reading it (B267); the files themselves read fine, so a probe makes them playable.
    private func unreadableStills() throws -> (root: URL, cache: URL) {
        let root = try tempDir("b216-unreadable")
        for n in 1...3 {
            let still = root.appending(path: "001_Show/00\(n)_still.png")
            try Self.png(still)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: still.path)
        }
        let cache = root.appending(path: ".cache")
        let lister = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        lister.rescan()
        let keys = try #require(lister.snapshot.folders.first?.items).map(LibraryIndex.cacheKey)
        let entries = [
            keys[0]: LibraryIndex.CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: "cannot read image", reasonsVersion: LibraryIndex.reasonsVersion),
            keys[1]: LibraryIndex.CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: "cannot read image", reasonsVersion: LibraryIndex.reasonsVersion),
            keys[2]: LibraryIndex.CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: LibraryIndex.stoppedTwice, reasonsVersion: LibraryIndex.reasonsVersion),
        ]
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: cache.appending(path: "library-index.json"))
        return (root, cache)
    }

    /// B216 (review): the files a Rescan queues for a re-read are all read, also when another scan (an FSEvent, a settle
    /// rescan) runs before the probes reach them; the first version's later scan took the cached entries again and
    /// replaced the queue, so the files not reached yet stayed unreadable. A file the engine stopped on twice is left.
    @Test func aScanDuringTheReReadKeepsTheFilesQueued() async throws {
        let (root, cache) = try unreadableStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        let statuses = { index.snapshot.folders.first?.items.map(\.status) ?? [] }
        index.rescan()
        #expect(statuses() == [.unreadable, .unreadable, .unreadable])
        index.scheduleRescan(after: 3600, reprobingUnreadable: true)  // sets the flag; the timer never fires in the test
        index.rescan()  // the Rescan's scan (no probe thread yet: nothing is read)
        index.rescan()  // another scan before the probes
        #expect(statuses() == [.probing, .probing, .unreadable], "a later scan dropped the re-read")
        #expect(index.pendingProbeCount == 2)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { statuses() == [.playable, .playable, .unreadable] }, "\(statuses())")
        #expect(index.snapshot.folders.first?.items.last?.reason == LibraryIndex.stoppedTwice)
    }

    /// B216 (review): a Rescan in show mode does not re-read the unreadable files (a bulk read on the volume the show
    /// plays from); its scan runs, and the re-read follows when show mode ends.
    @Test func aRescanInShowModeReReadsAfterIt() async throws {
        let (root, cache) = try unreadableStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        let statuses = { index.snapshot.folders.first?.items.map(\.status) ?? [] }
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.pendingProbeCount == 0 })
        index.paused = true
        let before = index.rescans.load(ordering: .relaxed)
        index.scheduleRescan(reprobingUnreadable: true)
        #expect(await waitUntil(every: .milliseconds(50)) { index.rescans.load(ordering: .relaxed) > before }, "the Rescan's scan did not run")
        #expect(statuses() == [.unreadable, .unreadable, .unreadable], "the Rescan re-read in show mode")
        index.paused = false
        #expect(await waitUntil(every: .milliseconds(50)) { statuses() == [.playable, .playable, .unreadable] }, "\(statuses())")
    }

    /// B220: the cache file of an older build, without the version field, still decodes.
    @Test func cacheEntriesWithoutAVersionDecode() throws {
        let old = #"{"k":{"status":"unreadable","reason":"Cannot Open"},"p":{"status":"playable"}}"#
        let cache = try JSONDecoder().decode([String: LibraryIndex.CacheEntry].self, from: Data(old.utf8))
        #expect(cache["k"]?.reason == "Cannot Open" && cache["k"]?.reasonsVersion == nil && cache["p"]?.status == .playable)
        let written = try JSONEncoder().encode(cache["k"])
        #expect(try JSONDecoder().decode(LibraryIndex.CacheEntry.self, from: written).reason == "Cannot Open")
    }

    // MARK: B328: cache writes

    /// `count` stills that do not decode (16 zero bytes): a fast probe each, unreadable, cached.
    private func brokenStills(_ count: Int) throws -> (root: URL, cache: URL) {
        let root = try tempDir("fanous-library")
        for n in 1...count { try Self.touch(root.appending(path: String(format: "%03d_Show/%03d_x.png", (n - 1) / 250 + 1, (n - 1) % 250 + 1))) }
        return (root, try tempDir("fanous-library-cache"))
    }

    private func probed(_ index: LibraryIndex) async -> Bool {
        await waitUntil(.seconds(30), every: .milliseconds(20)) { index.snapshot.folders.allSatisfy { $0.items.allSatisfy { $0.status != .probing } } }
    }

    /// 500 probes write the cache three times (at 200, at 400, at the drain), not 500 times; a wake with nothing new writes nothing.
    @Test func probesWriteTheCacheInBatches() async throws {
        let (root, cache) = try brokenStills(500)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.saveInterval = 3600  // the count rule alone; the 2 s rule depends on the machine's speed
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 3 })
        print("B328 measure: 500 probes, \(index.cacheWrites.load(ordering: .relaxed)) writes, \(index.cacheBytes.load(ordering: .relaxed)) bytes")
        index.rescan()  // wakes the library thread: nothing to probe, nothing to write
        try await Task.sleep(for: .milliseconds(200))
        #expect(index.cacheWrites.load(ordering: .relaxed) == 3)
        let again = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        again.rescan()
        #expect(again.snapshot.folders.allSatisfy { $0.items.allSatisfy { $0.status == .unreadable } }, "every probe reached the file")
    }

    /// A gone file's entry goes at the next drain, with its thumbnail; the other file's stay.
    @Test func aGoneFilesEntryAndThumbnailArePruned() async throws {
        let root = try tempDir("fanous-library")
        let gone = root.appending(path: "001_Show/001_gone.png"), kept = root.appending(path: "001_Show/002_kept.png")
        try Self.png(gone)
        try Self.png(kept)
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.saveInterval = 3600  // one write per drain, however slow the Mac
        let directory = index.thumbnailDirectory
        index.thumbnailer = { url, _, _ in
            let name = url.lastPathComponent + ".jpg"
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return (try? Data([1]).write(to: directory.appending(path: name))) != nil ? name : nil
        }
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 })
        try FileManager.default.removeItem(at: gone)
        index.rescan()
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 2 })
        let written = try JSONDecoder().decode([String: LibraryIndex.CacheEntry].self, from: Data(contentsOf: index.cacheDirectory.appending(path: "library-index.json")))
        #expect(written.keys.map { String($0.prefix { $0 != "|" }) } == [kept.path])
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "001_gone.png.jpg").path))
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "002_kept.png.jpg").path))
    }

    /// Show mode holds the write until it is off; a stop writes what waited, also in show mode.
    @Test func showModeHoldsTheCacheWriteAndAStopWritesIt() async throws {
        let (root, cache) = try brokenStills(3)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.paused = true
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        try await Task.sleep(for: .milliseconds(200))
        #expect(index.cacheWrites.load(ordering: .relaxed) == 0)
        index.paused = false
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 })

        let (root2, cache2) = try brokenStills(3)
        let stopped = LibraryIndex(root: root2, cacheDirectory: cache2, logger: testLogger)
        stopped.paused = true
        stopped.start()
        #expect(await probed(stopped))
        #expect(stopped.cacheWrites.load(ordering: .relaxed) == 0)
        try await offPool { stopped.stop() }
        #expect(stopped.cacheWrites.load(ordering: .relaxed) == 1)
    }

    /// The time rule: with no wait allowed, every probe writes (and the drain has nothing left to write).
    @Test func probesWriteTheCacheAfterTheInterval() async throws {
        let (root, cache) = try brokenStills(3)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.saveInterval = 0
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 3 })
        try await Task.sleep(for: .milliseconds(100))
        #expect(index.cacheWrites.load(ordering: .relaxed) == 3)
    }

    /// A scan whose listing failed (a folder that cannot be read: a volume grant reset, an I/O error) prunes nothing: the
    /// entries and thumbnails of the files it could not see stay.
    @Test func aFailedListingPrunesNothing() async throws {
        let root = try tempDir("fanous-library")
        let folder = root.appending(path: "001_Show")
        try Self.png(folder.appending(path: "001_a.png"))
        try Self.png(folder.appending(path: "002_b.png"))
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.saveInterval = 3600
        let directory = index.thumbnailDirectory
        index.thumbnailer = { url, _, _ in
            let name = url.lastPathComponent + ".jpg"
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return (try? Data([1]).write(to: directory.appending(path: name))) != nil ? name : nil
        }
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 })
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        index.rescan()
        #expect(index.snapshot.fileCount == 0, "the folder cannot be listed")
        try await Task.sleep(for: .milliseconds(300))
        #expect(index.cacheWrites.load(ordering: .relaxed) == 1, "nothing pruned, nothing written")
        #expect(FileManager.default.fileExists(atPath: directory.appending(path: "001_a.png.jpg").path))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        index.rescan()
        #expect(index.snapshot.folders.first?.items.map(\.status) == [.playable, .playable], "cache hits again")
    }

    /// A root that exists but lists no folder (a stale mountpoint, an empty automount) prunes nothing.
    @Test func anEmptyRootPrunesNothing() async throws {
        let (root, cache) = try brokenStills(2)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.saveInterval = 3600
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 })
        try FileManager.default.moveItem(at: root.appending(path: "001_Show"), to: root.appending(path: "_away"))
        index.rescan()
        #expect(index.snapshot.folders.isEmpty)
        try await Task.sleep(for: .milliseconds(300))
        #expect(index.cacheWrites.load(ordering: .relaxed) == 1, "nothing pruned, nothing written")
    }

    /// The entries of a root inside this one (`/Show/Act2` under `/Show`, used before) are not this root's to prune.
    @Test func aNestedRootsEntriesAreNotPruned() async throws {
        let outer = try tempDir("fanous-library"), cache = try tempDir("fanous-library-cache")
        try Self.png(outer.appending(path: "Act2/001_A/001_a.png"))
        try Self.png(outer.appending(path: "001_Show/001_b.png"))
        let inner = LibraryIndex(root: outer.appending(path: "Act2"), cacheDirectory: cache, logger: testLogger)
        inner.start()
        #expect(await probed(inner))
        try await offPool { inner.stop() }
        let index = LibraryIndex(root: outer, cacheDirectory: cache, logger: testLogger)
        index.saveInterval = 3600
        index.start()
        defer { index.stop() }
        #expect(await probed(index))
        #expect(await waitUntil(every: .milliseconds(20)) { index.cacheWrites.load(ordering: .relaxed) == 1 })
        let written = try JSONDecoder().decode([String: LibraryIndex.CacheEntry].self, from: Data(contentsOf: cache.appending(path: "library-index.json")))
        #expect(written.keys.contains { $0.hasPrefix(outer.appending(path: "Act2/001_A/001_a.png").path + "|") }, "\(written.keys)")
    }

    /// B51: the replaced index writes what it holds before the replacement reads the cache, and nothing after.
    @Test func aReplacedIndexWritesBeforeTheReplacementReads() async throws {
        let (root, cache) = try brokenStills(2)
        let old = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        old.paused = true  // holds its writes
        old.start()
        #expect(await probed(old))
        #expect(old.cacheWrites.load(ordering: .relaxed) == 0)
        let next = old.replacement(root: root)
        defer { next.stop() }
        #expect(old.cacheWrites.load(ordering: .relaxed) == 1)
        #expect(next.snapshot.folders.first?.items.map(\.status) == [.unreadable, .unreadable], "the replacement's scan hits the cache")
        // retired: a probe of the old index after the replacement writes nothing, nor does its stop
        old.paused = false
        try Self.touch(root.appending(path: "001_Show/003_x.png"))
        old.rescan()
        #expect(await probed(old))
        try await Task.sleep(for: .milliseconds(200))
        #expect(old.cacheWrites.load(ordering: .relaxed) == 1)
        try await offPool { old.stop() }
        #expect(old.cacheWrites.load(ordering: .relaxed) == 1)
    }

    /// B51: a swap refused after the replacement was made (`Engine.switchLibrary`'s re-check) keeps the old index, which
    /// writes its cache again.
    @Test func aKeptIndexWritesAgainAfterARefusedSwap() async throws {
        let (root, cache) = try brokenStills(2)
        let old = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        old.saveInterval = 3600
        old.start()
        #expect(await probed(old))
        #expect(await waitUntil(every: .milliseconds(20)) { old.cacheWrites.load(ordering: .relaxed) == 1 })
        let next = old.replacement(root: try tempDir("fanous-library"))
        try await offPool { next.stop() }
        old.keep()
        try Self.touch(root.appending(path: "001_Show/003_x.png"))
        old.rescan()
        #expect(await probed(old))
        try await offPool { old.stop() }
        let written = try JSONDecoder().decode([String: LibraryIndex.CacheEntry].self, from: Data(contentsOf: cache.appending(path: "library-index.json")))
        #expect(written.keys.contains { $0.contains("003_x.png") }, "a probe after a refused swap reaches the cache file")
    }

    /// B51: a write of the old index in flight (entries taken, file not yet renamed) when the replacement is made: the
    /// replacement reads the cache after it lands, so its scan hits what the old index probed.
    @Test func aReplacementWaitsForAWriteInFlight() async throws {
        let root = try tempDir("fanous-library"), cache = try tempDir("fanous-library-cache")
        try Self.png(root.appending(path: "001_Show/001_a.png"))
        try Self.png(root.appending(path: "001_Show/002_b.png"))
        let old = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        old.saveInterval = 3600
        final class Gate: Sendable {
            let entered = DispatchSemaphore(value: 0)
            let hold = Atomic<Bool>(false)
        }
        let gate = Gate()
        // the replacement takes this thumbnailer over: its own probes wait while the write is held, so its scan alone
        // decides what it shows
        old.thumbnailer = { _, _, _ in
            while gate.hold.load(ordering: .relaxed) { usleep(10_000) }
            return nil
        }
        old.beforeWrite = {
            gate.hold.store(true, ordering: .relaxed)
            gate.entered.signal()
            usleep(300_000)
        }
        old.start()
        #expect(try await offPool { gate.entered.wait(timeout: .now() + 10) == .success }, "the drain write")
        let next = try await offPool { old.replacement(root: root) }
        #expect(next.snapshot.folders.first?.items.map(\.status) == [.playable, .playable], "the replacement read the cache before the write landed")
        gate.hold.store(false, ordering: .relaxed)
        try await offPool {
            next.stop()
            old.stop()
        }
    }

    /// B325: in show mode a new file is read (it resolves, so a layer can play it) but gets no thumbnail and no cache
    /// entry; when show mode ends it is probed again and gets its thumbnail.
    @Test func showModeDefersThumbnailsNotPlayback() async throws {
        let root = try tempDir("fanous-library")
        try Self.png(root.appending(path: "001_Show/001_new.png"))
        let cache = try tempDir("fanous-library-cache")
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        final class Thumbnails: Sendable { let count = Atomic<Int>(0) }
        let thumbnails = Thumbnails()
        index.thumbnailer = { _, _, _ in thumbnails.count.wrappingAdd(1, ordering: .relaxed); return "thumb.jpg" }
        index.paused = true
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { index.resolve(MediaKey(folder: 1, file: 1)) != nil }, "probed in show mode")
        try await Task.sleep(for: .milliseconds(200))
        #expect(thumbnails.count.load(ordering: .relaxed) == 0)
        #expect(index.snapshot.folders.first?.items.first?.thumbnail == nil)
        #expect(!FileManager.default.fileExists(atPath: cache.appending(path: "library-index.json").path), "nothing cached without its thumbnail")
        // a rescan in show mode (a copy into the library) keeps it: still resolving, not queued for another read
        index.rescan()
        #expect(index.snapshot.folders.first?.items.first?.status == .playable)
        #expect(index.resolve(MediaKey(folder: 1, file: 1)) != nil)
        index.paused = false
        #expect(await waitUntil(every: .milliseconds(20)) { index.snapshot.folders.first?.items.first?.thumbnail == "thumb.jpg" })
        #expect(thumbnails.count.load(ordering: .relaxed) == 1)
        #expect(index.resolve(MediaKey(folder: 1, file: 1)) != nil)
    }

    /// B325: show mode left and entered again before the rescan that makes the thumbnails ran: the files read in show mode
    /// keep resolving through every scan; out of show mode they get their thumbnails and still resolve meanwhile.
    @Test func showModeReenteredBeforeTheRescanKeepsFilesResolving() async throws {
        let root = try tempDir("fanous-library")
        for n in 1...20 { try Self.png(root.appending(path: String(format: "001_Show/%03d_x.png", n))) }
        let index = LibraryIndex(root: root, cacheDirectory: try tempDir("fanous-library-cache"), logger: testLogger)
        index.thumbnailer = { _, _, _ in "t.jpg" }
        index.paused = true
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(.seconds(30), every: .milliseconds(20)) { index.snapshot.folders.first?.items.allSatisfy { $0.status == .playable } == true })
        index.paused = false
        index.paused = true
        index.rescan()  // the scan the setter scheduled, or any FSEvent, now in show mode again
        #expect((1...20).allSatisfy { index.resolve(MediaKey(folder: 1, file: $0)) != nil })
        index.paused = false
        index.rescan()
        #expect((1...20).allSatisfy { index.resolve(MediaKey(folder: 1, file: $0)) != nil }, "resolving while the thumbnail probes are queued")
        #expect(await waitUntil(.seconds(30), every: .milliseconds(20)) { index.snapshot.folders.first?.items.allSatisfy { $0.thumbnail == "t.jpg" } == true })
    }

    // MARK: B267: a file in work when the engine stopped

    /// Two stills; the cache key of the first, as a scan reads it.
    private func twoStills() throws -> (root: URL, cache: URL, first: URL, key: String) {
        let root = try tempDir("fanous-library")
        let first = root.appending(path: "001_Show/001_poison.png")
        try Self.png(first)
        try Self.png(root.appending(path: "001_Show/002_fine.png"))
        let cache = root.appending(path: ".cache")
        let scan = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        scan.rescan()
        let item = try #require(scan.snapshot.folders.first?.items.first)
        return (root, cache, first, LibraryIndex.cacheKey(item))
    }

    /// What a previous run left when it stopped inside the probe of `path`.
    private func leaveMarker(_ cache: URL, path: URL, key: String, stops: Int) throws {
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode(LibraryIndex.ProbeMarker(path: path.path, key: key, stops: stops)).write(to: cache.appending(path: "library-probing.json"))
    }

    /// Counts thumbnailer calls per file name, and reads the marker while the thumbnail is made (the probe is in work).
    private final class Thumbnails: Sendable {
        let made = Mutex<[String]>([])
        let markers = Mutex<[LibraryIndex.ProbeMarker?]>([])
    }

    private func started(_ root: URL, _ cache: URL, _ thumbnails: Thumbnails) async -> LibraryIndex {
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        let marker = index.markerFile
        index.thumbnailer = { url, _, _ in
            thumbnails.made.withLock { $0.append(url.lastPathComponent) }
            thumbnails.markers.withLock { $0.append((try? Data(contentsOf: marker)).flatMap { try? JSONDecoder().decode(LibraryIndex.ProbeMarker.self, from: $0) }) }
            return "thumb.jpg"
        }
        index.start()
        // the marker goes just after the item is updated
        _ = await waitUntil(every: .milliseconds(20)) {
            index.snapshot.folders.first?.items.allSatisfy { $0.status != .probing } == true && !FileManager.default.fileExists(atPath: marker.path)
        }
        return index
    }

    /// The file is recorded while it is probed and thumbnailed, and the record is gone after.
    @Test func aProbeIsRecordedWhileItRuns() async throws {
        let (root, cache, first, key) = try twoStills()
        let thumbnails = Thumbnails()
        let index = await started(root, cache, thumbnails)
        defer { index.stop() }
        let markers = thumbnails.markers.withLock { $0 }
        #expect(markers.count == 2)
        #expect(markers.first??.path == first.path && markers.first??.key == key && markers.first??.stops == 0)
        #expect(!FileManager.default.fileExists(atPath: index.markerFile.path), "removed after the probe")
    }

    /// Stopped once: read once more (and fine this time, so nothing stays); stopped twice: unreadable, not read, the rest is.
    @Test func aFileTheEngineStoppedInTwiceIsUnreadableAndNotReadAgain() async throws {
        let (root, cache, first, key) = try twoStills()
        try leaveMarker(cache, path: first, key: key, stops: 0)
        var thumbnails = Thumbnails()
        var index = await started(root, cache, thumbnails)
        index.stop()
        #expect(thumbnails.made.withLock { $0 } == ["001_poison.png", "002_fine.png"], "stopped once: read again")
        #expect(thumbnails.markers.withLock { $0.first??.stops } == 1, "the second try is recorded as one")
        #expect(index.snapshot.folders.first?.items.map(\.status) == [.playable, .playable])

        try FileManager.default.removeItem(at: cache.appending(path: "library-index.json"))
        try leaveMarker(cache, path: first, key: key, stops: 1)
        thumbnails = Thumbnails()
        index = await started(root, cache, thumbnails)
        defer { index.stop() }
        #expect(thumbnails.made.withLock { $0 } == ["002_fine.png"], "the poison file is not read a third time")
        let items = try #require(index.snapshot.folders.first?.items)
        #expect(items.map(\.status) == [.unreadable, .playable])
        #expect(items[0].reason == LibraryIndex.stoppedTwice)
        #expect(!FileManager.default.fileExists(atPath: index.markerFile.path))
        #expect(FileManager.default.fileExists(atPath: first.path), "the file stays where it is")

        // a rescan (the Rescan button) keeps it unreadable; a new copy of the file is read again
        index.rescan()
        #expect(index.snapshot.folders.first?.items.first?.status == .unreadable)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-3600)], ofItemAtPath: first.path)
        index.rescan()
        #expect(await waitUntil(every: .milliseconds(20)) { index.snapshot.folders.first?.items.first?.status == .playable })
    }

    /// Review of B336: a cache entry listed playable before the frame-rate bound (a header claiming 8.9e7 fps) is probed
    /// again instead of staying a hit; an entry with a normal rate stays one. On the previous head both were hits.
    @Test func aCachedEntryAboveTheFrameRateBoundIsProbedAgain() throws {
        let (root, cache, first, key) = try twoStills()
        let scan = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        scan.rescan()
        let second = try #require(scan.snapshot.folders.first?.items.last)
        var fast = MediaMetadata(), normal = MediaMetadata()
        (fast.frameRate, normal.frameRate) = (8.9e7, 25)
        let entries = [
            key: LibraryIndex.CacheEntry(metadata: fast, thumbnail: nil, status: .playable, reason: nil),
            LibraryIndex.cacheKey(second): LibraryIndex.CacheEntry(metadata: normal, thumbnail: nil, status: .playable, reason: nil),
        ]
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode(entries).write(to: cache.appending(path: "library-index.json"))
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.snapshot.folders.first?.items.map(\.status) == [.probing, .playable], "\(first.lastPathComponent) probed again")
    }

    /// B341: a HAP R file (`Hap7`) cached by a build that did not play it ("needs transcode", reasons version 1) is probed
    /// again after the update and plays; with version 1 still current it stayed a cache hit until the file changed.
    @Test func aHap7FileCachedAsNeedingATranscodeIsProbedAgain() async throws {
        let root = try tempDir("fanous-library")
        let file = root.appending(path: "001_Show/001_r.mov")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        _ = try await HAPBlockSizeTests.writeMovie(to: file, codec: "Hap7", size: (64, 64))
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)  // settled
        let cache = root.appending(path: ".cache")
        let scan = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        scan.rescan()
        let item = try #require(scan.snapshot.folders.first?.items.first)
        var metadata = MediaMetadata()
        metadata.codec = "Hap7"
        let old = LibraryIndex.CacheEntry(metadata: metadata, thumbnail: nil, status: .needsTranscode, reason: "Hap7 is not ProRes or HAP", reasonsVersion: 1)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode([LibraryIndex.cacheKey(item): old]).write(to: cache.appending(path: "library-index.json"))
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.thumbnailer = { _, _, _ in "thumb.jpg" }
        index.rescan()
        #expect(index.snapshot.folders.first?.items.first?.status == .probing, "a miss, not the cached reason")
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { index.snapshot.folders.first?.items.first?.status == .playable })
    }

    /// An update that rewords the reasons does not send a file that stopped the engine twice through two more stops.
    @Test func aStoppedTwiceEntryOutlivesAReasonsVersionChange() throws {
        let (root, cache, _, key) = try twoStills()
        let old = LibraryIndex.CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: LibraryIndex.stoppedTwice, reasonsVersion: LibraryIndex.reasonsVersion - 1)
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        try JSONEncoder().encode([key: old]).write(to: cache.appending(path: "library-index.json"))
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.snapshot.folders.first?.items.map(\.status) == [.unreadable, .probing], "a hit, not probed again")
    }

    /// A second probe of the file in the same run (a rescan while it is read) starts from no stops: one later stop does not
    /// mark it.
    @Test func theStopCountIsUsedOnce() async throws {
        let (root, cache, first, key) = try twoStills()
        try leaveMarker(cache, path: first, key: key, stops: 0)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        #expect(FileManager.default.fileExists(atPath: index.markerFile.path), "kept until the probe overwrites it")
        final class Seen: Sendable { let stops = Mutex<[Int]>([]) }
        let seen = Seen()
        let marker = index.markerFile
        index.thumbnailer = { [weak index] url, _, _ in
            guard url == first, let data = try? Data(contentsOf: marker), let m = try? JSONDecoder().decode(LibraryIndex.ProbeMarker.self, from: data) else { return nil }
            let count = seen.stops.withLock { $0.append(m.stops); return $0.count }
            if count == 1 { index?.rescan() }  // its cache entry is not written yet: queued again
            return nil
        }
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { seen.stops.withLock { $0.count } == 2 })
        #expect(seen.stops.withLock { $0 } == [1, 0])
    }

    /// A stop of our own that cuts a slow probe off (the join gives up, 10 s in production, then the process exits) blames no one.
    @Test func aStopThatCutsAProbeOffRemovesTheMarker() async throws {
        let (root, cache, first, _) = try twoStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.joinTimeout = .milliseconds(100)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        index.thumbnailer = { url, _, _ in
            if url == first { release.wait() }
            return nil
        }
        index.start()
        #expect(await waitUntil(every: .milliseconds(20)) { FileManager.default.fileExists(atPath: index.markerFile.path) })
        try await offPool { index.stop() }  // gives up after 100 ms: the probe is held
        #expect(!FileManager.default.fileExists(atPath: index.markerFile.path))
    }

    /// A still the engine stopped in twice is not handed to a decoder as an image mask (decoded at every start, no
    /// console needed): `still` has none for it, like for a missing file; the other still is found.
    @Test func aStoppedTwiceStillIsNoMask() throws {
        let (root, cache, _, key) = try twoStills()
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let entry = LibraryIndex.CacheEntry(metadata: nil, thumbnail: nil, status: .unreadable, reason: LibraryIndex.stoppedTwice, reasonsVersion: LibraryIndex.reasonsVersion)
        try JSONEncoder().encode([key: entry]).write(to: cache.appending(path: "library-index.json"))
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.still(MediaKey(folder: 1, file: 1)) == nil)
        #expect(index.still(MediaKey(folder: 1, file: 2)) != nil)
    }

    // MARK: B348: a decode outside the library thread (a layer's open, an image mask) when the engine stopped

    /// What a previous run left when it stopped inside a layer's or a mask's decode of `path`.
    private func leaveDecodeMarker(_ index: LibraryIndex, path: URL, key: String, stops: Int) throws {
        try FileManager.default.createDirectory(at: index.decodingDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(LibraryIndex.ProbeMarker(path: path.path, key: key, stops: stops))
            .write(to: index.decodingDirectory.appending(path: "\(UUID().uuidString).json"))
    }

    private func decodeMarkers(_ index: LibraryIndex) -> [LibraryIndex.ProbeMarker] {
        ((try? FileManager.default.contentsOfDirectory(at: index.decodingDirectory, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(LibraryIndex.ProbeMarker.self, from: $0) } }
    }

    /// A library file is recorded while it is decoded and the record is gone after, also when the decode throws; a file that
    /// is not in the library is decoded without one.
    @Test func aDecodeIsRecordedWhileItRuns() throws {
        let (root, cache, first, key) = try twoStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        let during = index.decoding(first) { decodeMarkers(index) }
        #expect(during.map(\.path) == [first.path] && during.first?.key == key && during.first?.stops == 0)
        #expect(decodeMarkers(index).isEmpty, "removed after the decode")
        struct Failed: Error {}
        #expect(throws: Failed.self) { try index.decoding(first) { throw Failed() } }
        #expect(decodeMarkers(index).isEmpty, "removed after a decode that threw")
        let outside = try tempDir("fanous-outside").appending(path: "scene.png")
        #expect(index.decoding(outside) { decodeMarkers(index) }.isEmpty)
    }

    /// Stopped once in a decode: decoded once more, recorded as one stop; stopped twice: unreadable, so a layer gets no file
    /// for its number and a mask none for its still, and the other still is untouched.
    @Test func aFileTheEngineStoppedInTwiceWhileDecodingIsUnreadable() throws {
        let (root, cache, first, key) = try twoStills()
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        try leaveDecodeMarker(index, path: first, key: key, stops: 0)
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)  // the next start
        index.rescan()
        #expect(index.item(MediaKey(folder: 1, file: 1))?.status == .probing, "stopped once: probed and played as before")
        #expect(decodeMarkers(index).isEmpty, "read at start")
        #expect(index.decoding(first) { decodeMarkers(index) }.first?.stops == 1, "the retry is recorded as the second try")

        try leaveDecodeMarker(index, path: first, key: key, stops: 1)
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.resolve(MediaKey(folder: 1, file: 1)) == nil, "a layer's open is refused")
        let item = index.item(MediaKey(folder: 1, file: 1))
        #expect(item?.status == .unreadable && item?.reason == LibraryIndex.stoppedTwice)
        #expect(index.still(MediaKey(folder: 1, file: 1)) == nil, "no mask from it at start")
        #expect(index.still(MediaKey(folder: 1, file: 2)) != nil)
        #expect(decodeMarkers(index).isEmpty)
        // kept in the cache: the start after this one refuses it too
        let later = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        later.rescan()
        #expect(later.item(MediaKey(folder: 1, file: 1))?.status == .unreadable)
    }

    /// A stop of our own while a decode is still in work (a layer's open blocked on a gone volume) blames no one.
    @Test func aStopRemovesTheDecodeMarkersInWork() async throws {
        let (root, cache, first, _) = try twoStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.start()
        let release = DispatchSemaphore(value: 0)
        let decoding = Thread { index.decoding(first) { release.wait() } }
        decoding.start()
        defer { release.signal() }
        #expect(await waitUntil(every: .milliseconds(20)) { decodeMarkers(index).count == 1 })
        try await offPool { index.stop() }
        #expect(decodeMarkers(index).isEmpty)
    }

    /// Review of B348: the first-stop count is read once, like the probe's: after a retry that came through, a third open
    /// of the file starts from no stops again, so a later engine stop in that open does not make it unreadable at once.
    @Test func theDecodeStopCountIsUsedOnce() throws {
        let (root, cache, first, key) = try twoStills()
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        try leaveDecodeMarker(index, path: first, key: key, stops: 0)
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.decoding(first) { decodeMarkers(index) }.first?.stops == 1, "the retry")
        #expect(index.decoding(first) { decodeMarkers(index) }.first?.stops == 0, "the open after the retry")
    }

    /// Second review of B348: decodes of the file at the same time (two layers holding it, or a still that is a mask and
    /// a layer) all carry the first stop, so the one that stops the engine marks it whichever began first; the next open
    /// after they came through starts from 0.
    @Test func decodesAtTheSameTimeAllCarryTheStopCount() throws {
        let (root, cache, first, key) = try twoStills()
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        try leaveDecodeMarker(index, path: first, key: key, stops: 0)
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        let both = index.decoding(first) { index.decoding(first) { decodeMarkers(index) } }  // the second begins inside the first
        #expect(both.map(\.stops) == [1, 1])
        #expect(index.decoding(first) { decodeMarkers(index) }.first?.stops == 0)
    }

    /// B440, in the loader's order: the open's marker of a retry ends without its first frames (capped, retired), which
    /// keeps the stop count; a long decode call after it is marked with the hang count, which an open stop does not raise;
    /// only a decode that came through uses the open count up. A second `end()` does nothing.
    @Test func aDecodeMarkerKeepsTheStopCountUntilADecodeComesThrough() throws {
        let (root, cache, first, key) = try twoStills()
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        try leaveDecodeMarker(index, path: first, key: key, stops: 0)
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        let open = try #require(index.beginDecoding(first))
        #expect(decodeMarkers(index).map(\.stops) == [1], "the retry, held")
        open.end(clean: false)
        #expect(decodeMarkers(index).isEmpty)
        let hang = try #require(open.again())
        #expect(decodeMarkers(index).map { [$0.stops] + ($0.hang == true ? [1] : []) } == [[0, 1]], "a long call: the hang kind, its own count")
        hang.end()
        let next = try #require(index.beginDecoding(first))
        #expect(decodeMarkers(index).map(\.stops) == [1], "the count was used up without a decode that came through")
        next.end()
        next.end()
        #expect(decodeMarkers(index).isEmpty)
        let after = try #require(index.beginDecoding(first))
        #expect(decodeMarkers(index).map(\.stops) == [0], "came through: the count is used")
        after.end()
        #expect(index.beginDecoding(try tempDir("fanous-outside").appending(path: "scene.png")) == nil)
    }

    /// B440: a stop in a long decode call counts in the hang kind: once, the next long call carries 1 while an open
    /// carries 0; twice, the file is unreadable. A marker file without the field (engines before B440) is an open's.
    @Test func aStopInALongDecodeCallCountsApart() throws {
        let (root, cache, first, key) = try twoStills()
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        try FileManager.default.createDirectory(at: index.decodingDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(LibraryIndex.ProbeMarker(path: first.path, key: key, stops: 0, hang: true))
            .write(to: index.decodingDirectory.appending(path: "hang.json"))
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        let open = try #require(index.beginDecoding(first))
        #expect(decodeMarkers(index).map(\.stops) == [0], "a hang stop does not raise the open count")
        open.end()
        let hang = try #require(open.again())
        #expect(decodeMarkers(index).map(\.stops) == [1])
        hang.end()
        let later = try #require(open.again())
        #expect(decodeMarkers(index).map(\.stops) == [1], "a long call that returned does not use the count up")
        later.end()
        try FileManager.default.createDirectory(at: index.decodingDirectory, withIntermediateDirectories: true)
        try JSONEncoder().encode(LibraryIndex.ProbeMarker(path: first.path, key: key, stops: 1, hang: true))
            .write(to: index.decodingDirectory.appending(path: "hang2.json"))
        index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.item(MediaKey(folder: 1, file: 1))?.status == .unreadable)
    }

    /// Review of B348: a decode that starts after `stop()` (the loader runs on until the process exits) writes no marker,
    /// which would outlive the exit as a false stop.
    @Test func aDecodeAfterStopWritesNoMarker() throws {
        let (root, cache, first, _) = try twoStills()
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        index.stop()
        #expect(index.decoding(first) { decodeMarkers(index) }.isEmpty)
        #expect(decodeMarkers(index).isEmpty)
    }

    /// A replacement index (B51, made while the engine runs) does not read the live marker of the index it replaces as a
    /// stop: nothing stopped.
    @Test func aReplacementDoesNotReadTheMarkerAsAStop() async throws {
        let (root, cache, first, key) = try twoStills()
        try leaveMarker(cache, path: first, key: key, stops: 1)  // what the old index writes for a file in its second try
        let old = LibraryIndex(root: try tempDir("fanous-library"), cacheDirectory: cache, logger: testLogger, readsStopMarker: false)
        let next = old.replacement(root: root)
        defer { next.stop() }
        #expect(await waitUntil(every: .milliseconds(20)) { next.snapshot.folders.first?.items.allSatisfy { $0.status != .probing } == true })
        #expect(next.snapshot.folders.first?.items.map(\.status) == [.playable, .playable])
    }

    /// A marker under another root is from a run on another root.
    @Test func aMarkerUnderAnotherRootIsLeftAlone() async throws {
        let (root, cache, _, _) = try twoStills()
        let elsewhere = try tempDir("fanous-library").appending(path: "001_Show/001_poison.png")
        try leaveMarker(cache, path: elsewhere, key: "\(elsewhere.path)|0|0|v2", stops: 1)
        let index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        #expect(index.snapshot.folders.first?.items.map(\.status) == [.probing, .probing])
        #expect(FileManager.default.fileExists(atPath: index.markerFile.path))
    }

    /// A marker kept at a first stop whose file is not probed again (it changed or went) goes when the queue drains, so the
    /// next start does not warn about it again.
    @Test func aKeptMarkerGoesWhenNothingIsInWork() async throws {
        let (root, cache, first, key) = try twoStills()
        let probed = await started(root, cache, Thumbnails())  // both cached: the next start probes nothing
        probed.stop()
        try leaveMarker(cache, path: first, key: key + "-gone", stops: 0)
        let thumbnails = Thumbnails()
        let index = await started(root, cache, thumbnails)
        defer { index.stop() }
        #expect(thumbnails.made.withLock { $0 }.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: index.markerFile.path))
    }
}

/// The LibraryIndexTests that need the GPU or a decoder: local and self-hosted runs only (scripts/test.sh --hosted leaves them out).
@Suite(.cleansTempFiles)
struct LibraryIndexGPUTests {
    /// B161: a newly listed container AVFoundation opens needs transcode; one it has no reader for is unreadable and says so.
    /// B195: the needs-transcode reason names what is wrong, the container (ProRes in a `.3gp`, HAP in a `.qt`) or the codec (H.264).
    @Test func newlyListedContainersProbeToTranscodeOrUnreadable() async throws {
        let folder = try tempDir("fanous-library").appending(path: "001_Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try await writePatternMovie(to: folder.appending(path: "001_phone.3gp"), size: (64, 64), fps: 25, frames: 2)
        try Data(repeating: 7, count: 4096).write(to: folder.appending(path: "002_web.webm"))
        try Data(repeating: 7, count: 4096).write(to: folder.appending(path: "003_broken.mp4"))
        try await IngestQueueTests.writeH264(to: folder.appending(path: "004_phone.mp4"))
        try await writePatternMovie(to: folder.appending(path: "005_hap.qt"), size: (64, 64), fps: 25, frames: 2, codec: .hap(.hap))
        let index = LibraryIndex(root: folder.deletingLastPathComponent(), cacheDirectory: folder.appending(path: "_cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.allSatisfy { $0.status != .probing } == true })
        let items = try #require(index.snapshot.folders.first?.items)
        #expect(items.map(\.status) == [.needsTranscode, .unreadable, .unreadable, .needsTranscode, .needsTranscode])
        #expect(items[0].reason == "apch in .3gp: plays only in .mov, transcode re-encodes it", "B195: ProRes is fine, the container is not")
        #expect(items[1].reason == "AVFoundation cannot open .webm files")
        #expect(items[2].reason == "Cannot Open", "a damaged file in a container AVFoundation reads keeps AVFoundation's text")
        #expect(items[3].reason == "avc1 is not ProRes or HAP", "B195: the codec is what is wrong")
        #expect(items[4].reason == "Hap1 in .qt: plays only in .mov, remux it to a .mov on another machine", "macOS cannot decode HAP to transcode it")
        #expect(index.resolve(MediaKey(folder: 1, file: 1)) == nil && index.resolve(MediaKey(folder: 1, file: 2)) == nil)
    }

    /// B264: a movie header with timescale 0 reads as a NaN duration (measured: `asset.duration` 0/0, `.seconds` NaN, the
    /// track's `timeRange` too). The probe's frame count trapped on it at every start, since no cache entry was written;
    /// now the file is not playable and says why, and opening it for playback throws instead of trapping.
    @Test func aMovieWithoutADurationIsUnreadable() async throws {
        let folder = try tempDir("fanous-library").appending(path: "001_Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: "001_no_duration.mov")
        try await writePatternMovie(to: movie, size: (64, 64), fps: 25, frames: 2)
        try patchAtom(movie, "mvhd", at: 20, to: 0)
        let index = LibraryIndex(root: folder.deletingLastPathComponent(), cacheDirectory: folder.appending(path: "_cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.first.map { $0.status != .probing } == true })
        let item = try #require(index.snapshot.folders.first?.items.first)
        #expect(item.status == .unreadable && item.reason == "unknown duration")
        let device = try #require(MTLCreateSystemDefaultDevice())
        await #expect { _ = try await MovieSource.open(url: movie, device: device, poolSize: 2) } throws: { "\($0)" == "unknown duration" }
    }

    /// B336: a track that claims 8.9e7 fps (timescale 89 000 000, one tick per frame) has a frame count inside the Int32
    /// bound, so it was listed playable; it is unreadable with its own reason, and `MovieSource` refuses it the same way.
    @Test func aMovieWithAnAbsurdFrameRateIsUnreadable() async throws {
        let folder = try tempDir("fanous-library").appending(path: "001_Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: "001_too_fast.mov")
        try await writePatternMovie(to: movie, size: (64, 64), fps: 25, frames: 2)
        try patchAtom(movie, "mdhd", at: 20, to: 89_000_000)
        try patchAtom(movie, "mdhd", at: 24, to: 2)
        try patchAtom(movie, "stts", at: 20, to: 1)  // one entry: both frames one tick long
        let index = LibraryIndex(root: folder.deletingLastPathComponent(), cacheDirectory: folder.appending(path: "_cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.first.map { $0.status != .probing } == true })
        let item = try #require(index.snapshot.folders.first?.items.first)
        #expect(item.status == .unreadable && item.reason == "frame rate above 1000 fps", "listed \(item.status), \(item.reason ?? "no reason")")
        let device = try #require(MTLCreateSystemDefaultDevice())
        await #expect { _ = try await MovieSource.open(url: movie, device: device, poolSize: 2) } throws: { "\($0)" == "frame rate above 1000 fps" }
    }

    /// Review of B336: a movie at 1000 fps is at the bound, not above it: playable, and `MovieSource` opens it; a rate a
    /// hair above 1000 (from a frame count over a duration) is allowed too.
    @Test func aMovieAtExactly1000FpsIsPlayable() async throws {
        let folder = try tempDir("fanous-library").appending(path: "001_Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: "001_thousand.mov")
        try await writePatternMovie(to: movie, size: (64, 64), fps: 1000, frames: 4)
        let index = LibraryIndex(root: folder.deletingLastPathComponent(), cacheDirectory: folder.appending(path: "_cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.first.map { $0.status != .probing } == true })
        let item = try #require(index.snapshot.folders.first?.items.first)
        #expect(item.status == .playable, "listed \(item.status), \(item.reason ?? "no reason"), \(item.metadata?.frameRate ?? 0) fps")
        let device = try #require(MTLCreateSystemDefaultDevice())
        _ = try await MovieSource.open(url: movie, device: device, poolSize: 2)
        #expect(MovieSource.playable(frameRate: 1000.0001) && !MovieSource.playable(frameRate: 1000.01))
    }

    /// B264: an edit list of 2^32 − 1 s at movie timescale 1 is taken as the track's length (measured: `asset.duration`
    /// 4294967295/1, 25 fps, ~1.1e11 frames). Such a count traps playback's frame arithmetic, so the probe refuses any
    /// count beyond Int32 like a missing duration; before, it was listed playable.
    @Test func aMovieLongerThanPlaybackCanCountIsUnreadable() async throws {
        let folder = try tempDir("fanous-library").appending(path: "001_Show")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: "001_endless.mov")
        try await writePatternMovie(to: movie, size: (64, 64), fps: 25, frames: 2)
        try patchAtom(movie, "mvhd", at: 20, to: 1)
        try patchAtom(movie, "mvhd", at: 24, to: .max)
        try patchAtom(movie, "tkhd", at: 28, to: .max)
        try patchAtom(movie, "elst", at: 16, to: .max)  // the one segment's duration, in the movie timescale
        let index = LibraryIndex(root: folder.deletingLastPathComponent(), cacheDirectory: folder.appending(path: "_cache"), logger: testLogger)
        index.start()
        defer { index.stop() }
        #expect(await waitUntil(every: .milliseconds(50)) { index.snapshot.folders.first?.items.first.map { $0.status != .probing } == true })
        let item = try #require(index.snapshot.folders.first?.items.first)
        #expect(item.status == .unreadable && item.reason == "unknown duration", "listed \(item.status), \(item.metadata?.frameCount ?? -1) frames")
        let device = try #require(MTLCreateSystemDefaultDevice())
        await #expect { _ = try await MovieSource.open(url: movie, device: device, poolSize: 2) } throws: { "\($0)" == "unknown duration" }
    }

    /// B358: while the library root is replaced, the old index's probe thread and the replacement's call one thumbnailer,
    /// whose parameter buffer has one writer. Four movies thumbnailed from four threads at once: one make at a time, and
    /// every thumbnail is made.
    @Test func aThumbnailerMakesOneThumbnailAtATime() async throws {
        let directory = try tempDir("fanous-library")
        var movies: [URL] = []
        for n in 1...4 {
            let movie = directory.appending(path: "00\(n)_clip.mov")
            try await writePatternMovie(to: movie, size: (64, 64), fps: 25, frames: 10)
            movies.append(movie)
        }
        let thumbnailer = Thumbnailer(context: try MetalContext(), directory: directory.appending(path: "thumbnails"), logger: testLogger)
        var metadata = MediaMetadata()
        (metadata.width, metadata.height) = (64, 64)
        let made = Mutex<[String?]>(Array(repeating: nil, count: movies.count)), files = movies, size = metadata
        try await offPool {
            DispatchQueue.concurrentPerform(iterations: files.count) { i in
                let name = thumbnailer.make(for: files[i], metadata: size, kind: .movie)
                made.withLock { $0[i] = name }
            }
        }
        #expect(made.withLock { $0.allSatisfy { $0 != nil } })
        #expect(thumbnailer.mostInFlight.load(ordering: .relaxed) == 1)
    }

    /// A playable movie resolves after probing, its thumbnail is requested, and FSEvents picks up a new file.
    @Test func probeResolvesAndWatcherRescans() async throws {
        let root = try tempDir("fanous-library")
        let folder = root.appending(path: "007_Test")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appending(path: "003_clip.mov")
        try await writePatternMovie(to: movie, size: (320, 176), fps: 25, frames: 5)
        let index = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
        // heap-allocated observers: callbacks may still run on the library thread after this function returns
        final class Observer: Sendable {
            let thumbnails = Mutex<[String]>([])
            let changes = Atomic<Int>(0)
        }
        let observer = Observer()
        index.thumbnailer = { url, _, _ in
            observer.thumbnails.withLock { $0.append(url.lastPathComponent) }
            return "thumb.jpg"
        }
        index.onChange = { observer.changes.wrappingAdd(1, ordering: .relaxed) }
        index.start()
        defer { index.stop() }
        var resolved: URL?
        for _ in 0..<100 {
            if let url = index.resolve(MediaKey(folder: 7, file: 3)) { resolved = url; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(resolved?.lastPathComponent == "003_clip.mov")
        let item = index.snapshot.folders[0].items[0]
        #expect(item.status == .playable && item.metadata?.codec == "apch" && item.metadata?.frameCount == 5 && item.thumbnail == "thumb.jpg")
        #expect(observer.thumbnails.withLock { $0 } == ["003_clip.mov"])
        // a second index on the same cache needs no probe (the first writes the cache just after it resolves)
        #expect(await waitUntil(every: .milliseconds(50)) {
            let again = LibraryIndex(root: root, cacheDirectory: root.appending(path: ".cache"), logger: testLogger)
            again.rescan()
            return again.resolve(MediaKey(folder: 7, file: 3)) != nil
        })

        // FSEvents: a new still appears within the debounce window plus some slack
        let before = observer.changes.load(ordering: .relaxed)
        try Data([0x89, 0x50]).write(to: folder.appending(path: "004_new.png"))
        var seen = false
        for _ in 0..<100 {
            if observer.changes.load(ordering: .relaxed) > before, index.snapshot.folders[0].items.count == 2 { seen = true; break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(seen, "the watcher did not pick up the new file within 5 s")
    }

    /// B51: a root change on a running engine. The old index stops watching and is freed, the new one indexes its root,
    /// layers re-resolve against it: a file not probed yet shows "missing" until its probe makes it playable, a file
    /// the root lacks stays "missing". Switching back needs no new probes.
    @Test func switchingRootsReindexesAndReresolvesLayers() async throws {
        let a = try tempDir("fanous-library"), b = try tempDir("fanous-library"), cache = try tempDir("fanous-library")
        try LibraryIndexTests.png(a.appending(path: "001_A/001_one.png"))
        try LibraryIndexTests.png(a.appending(path: "001_A/002_two.png"))
        try LibraryIndexTests.png(b.appending(path: "001_B/001_uno.png"))
        try LibraryIndexTests.png(b.appending(path: "001_B/002_dos.png"))
        final class Observer: Sendable {
            let changes = Atomic<Int>(0)
            let holdProbes = Atomic<Bool>(false)
        }
        let observer = Observer()
        // the engine's wiring: one box with the index of the moment (and no other strong reference), the loader
        // resolving through it, every library change asking the loader to retry its missing layers
        let current = Mutex<LibraryIndex?>(LibraryIndex(root: a, cacheDirectory: cache, logger: testLogger))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let layer = RenderLayer(index: 0)
        let loader = MediaLoader(layers: [layer], media: [], device: device, ringCapacity: 4, logger: testLogger)
        loader.resolver = { key in current.withLock { $0 }?.resolve(key) }
        current.withLock { first in
            first!.onChange = {
                observer.changes.wrappingAdd(1, ordering: .relaxed)
                loader.changed(.missingLibrary)
            }
            // a probe of a fresh file waits here while the test holds it: the window right after a switch
            first!.thumbnailer = { _, _, _ in
                while observer.holdProbes.load(ordering: .relaxed) { usleep(10_000) }
                return nil
            }
            first!.start()
        }
        #expect(await waitUntil { current.withLock { $0 }?.resolve(MediaKey(folder: 1, file: 2)) != nil })
        loader.start()
        defer { loader.stop() }
        layer.wanted.store(MediaKey(folder: 1, file: 2).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layer.mediaStatus.withLock { $0.name } == "002_two.png" })

        // as Engine.switchLibrary: build the new index, swap, re-resolve, stop the old one last
        observer.holdProbes.store(true, ordering: .relaxed)
        weak let old = current.withLock { $0 }
        let second = try #require(current.withLock { $0 }?.replacement(root: b))
        do {
            let replaced = current.withLock { box in
                defer { box = second }
                return box
            }
            loader.changed(.library)
            replaced?.stop()
        }
        #expect(second.snapshot.root == b.path && second.snapshot.folders.map(\.name) == ["001_B"])
        // B's files have never been probed: 1/2 does not resolve yet, so layer 1 shows "missing"
        #expect(second.resolve(MediaKey(folder: 1, file: 2)) == nil)
        #expect(await waitUntil { layer.mediaStatus.withLock { $0.kind == "missing" && $0.error == "no file 2 in folder 1" } })
        // the probe makes it playable; the change hook retries the missing layer
        observer.holdProbes.store(false, ordering: .relaxed)
        #expect(await waitUntil { layer.mediaStatus.withLock { $0.name } == "002_dos.png" }, "the missing layer was not retried")
        #expect(await waitUntil { second.resolve(MediaKey(folder: 1, file: 1))?.lastPathComponent == "001_uno.png" })
        // a number the root lacks: the existing "missing" state, no crash
        layer.wanted.store(MediaKey(folder: 1, file: 3).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layer.mediaStatus.withLock { $0.kind == "missing" && $0.error == "no file 3 in folder 1" } })

        // the old root is no longer watched and its index is gone
        #expect(await waitUntil { old == nil }, "the replaced index is still alive")
        let settled = observer.changes.load(ordering: .relaxed)
        try LibraryIndexTests.png(a.appending(path: "001_A/003_three.png"))
        try await Task.sleep(for: .milliseconds(1500))
        #expect(observer.changes.load(ordering: .relaxed) == settled, "an event from the old root reached the index")
        #expect(second.snapshot.root == b.path)

        // back to A: the probes are cached by path, so 1/2 resolves straight from the scan in start()
        let third = second.replacement(root: a)
        current.withLock { $0 = third }
        second.stop()
        defer { third.stop() }
        #expect(third.resolve(MediaKey(folder: 1, file: 2))?.lastPathComponent == "002_two.png")
    }
}
