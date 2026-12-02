// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Metal
import Synchronization
import Testing

@testable import FanousEngine

/// B277: file opens run on threads of their own, a few at a time; a file that does not answer holds up only its layer.
@Suite(.cleansTempFiles) struct MediaLoaderTests {
    /// A playback whose `stop()` is counted.
    final class Stoppable: LiveTextureSource {
        let stops = Atomic<Int>(0)
        var latestFrame: LiveFrame? { nil }
        func stop() { stops.wrappingAdd(1, ordering: .relaxed) }
    }

    /// The opener tests stand in: a file whose name is held waits until the test lets it go, one whose name is failing
    /// then throws; running opens are counted.
    final class Opens: Sendable {
        struct Failed: Error {}
        let held = Mutex<Set<String>>([])
        let failing = Mutex<Set<String>>([])
        let started = Mutex<[String]>([])
        let finished = Mutex<[String]>([])
        let running = Atomic<Int>(0)
        let most = Atomic<Int>(0)

        func open(_ url: URL) throws -> MediaLoader.OpenedFile {
            let name = url.lastPathComponent
            started.withLock { $0.append(name) }
            let now = running.wrappingAdd(1, ordering: .relaxed).newValue
            most.max(now, ordering: .relaxed)
            while held.withLock({ $0.contains(name) }) { usleep(1000) }
            running.wrappingSubtract(1, ordering: .relaxed)
            finished.withLock { $0.append(name) }
            if failing.withLock({ $0.contains(name) }) { throw Failed() }
            return .still(DecodedFrame(poolIndex: 0))
        }
    }

    /// `count` layers on a loader whose files 1/1 … 1/9 are `<n>.png` (never read: `opens` stands in for the opener).
    static func loader(
        layers count: Int, opens: Opens?, deadline: Duration = .seconds(60), media: [MediaEntry]? = nil, logger: Logger = testLogger
    ) throws -> (MediaLoader, [RenderLayer]) {
        let layers = (0..<count).map { RenderLayer(index: $0) }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let entries = media ?? (1...9).map { MediaEntry(folder: 1, file: $0, path: "/nonexistent/\($0).png") }
        let loader = MediaLoader(layers: layers, media: entries, device: device, ringCapacity: 4, logger: logger)
        if let opens { loader.openFile = { url, _ in try opens.open(url) } }
        loader.openDeadline = deadline
        return (loader, layers)
    }

    /// What the loader handed `layer` since the last look, as the compositor takes it; nil = nothing new.
    static func take(_ layer: RenderLayer) -> MediaKey? {
        layer.pending.withLock { box -> MediaKey? in
            guard box.set else { return nil }
            defer { box.set = false; box.playback = nil }
            return box.playback?.key ?? MediaKey(packed: 0)
        }
    }

    static func select(_ layer: RenderLayer, _ file: Int, _ loader: MediaLoader) {
        layer.wanted.store(MediaKey(folder: 1, file: file).packed, ordering: .relaxed)
        loader.wake.signal()
    }

    /// The real opener on a FIFO: AVFoundation's open blocks until something writes, as on a volume that does not
    /// answer. Another layer's file opens meanwhile, and a playback the compositor let go of is stopped. On the old
    /// single loader thread both waited until the FIFO was released.
    @Test func aFileThatDoesNotAnswerHoldsUpOnlyItsOwnLayer() async throws {
        let dir = try tempDir("loader")
        let fifo = dir.appending(path: "hang.mov"), still = dir.appending(path: "still.png")
        try #require(mkfifo(fifo.path, 0o644) == 0)
        try writePNG(try cgImage(rgba: [255, 0, 0, 255], width: 1, height: 1), to: still)
        let (loader, layers) = try Self.loader(
            layers: 3, opens: nil, media: [MediaEntry(folder: 1, file: 1, path: fifo.path), MediaEntry(folder: 1, file: 2, path: still.path)])
        loader.start()
        defer { loader.stop() }
        // a write end opened and closed lets every blocked reader of the FIFO go (the open then fails): the cleanup
        let release = {
            let fd = open(fifo.path, O_WRONLY | O_NONBLOCK)  // fails at once (ENXIO) while no reader waits
            if fd >= 0 { close(fd) }
        }
        defer { release() }
        Self.select(layers[0], 1, loader)
        Self.select(layers[1], 2, loader)
        #expect(await waitUntil(.seconds(5)) { Self.take(layers[1]) == MediaKey(folder: 1, file: 2) }, "layer 2 waited for layer 1's file")
        let retired = Stoppable()
        layers[2].retired.withLock { $0.append(LayerPlayback(key: MediaKey(folder: 1, file: 3), live: retired)) }
        loader.wake.signal()
        #expect(await waitUntil(.seconds(5)) { retired.stops.load(ordering: .relaxed) == 1 }, "a retired playback was not stopped")
        #expect(Self.take(layers[0]) == nil, "the FIFO answered")
        // let it go: the open fails and the layer says so
        #expect(await waitUntil {
            release()
            return layers[0].mediaStatus.withLock { $0.error } != nil
        })
        #expect(Self.take(layers[0]) == MediaKey(packed: 0))
    }

    /// An open that does not answer within the deadline is given up: the layer says so, keeps its picture (nothing is
    /// handed over) and loads the next selection. When the given-up open answers later, it is dropped: the layer's last
    /// selection wins whatever order the opens answer in.
    @Test func aGivenUpOpenLetsTheLayerLoadAnotherAndItsLateAnswerIsDropped() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50))
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error == "1/1 1.png is not answering: the volume is slow or gone" } })
        #expect(Self.take(layers[0]) == nil, "a given-up open handed something over")
        Self.select(layers[0], 2, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 2) }, "the layer did not load the next file")
        #expect(layers[0].mediaStatus.withLock { $0.file == 2 && $0.error == nil })
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { opens.finished.withLock { $0 } == ["2.png", "1.png"] })
        // nothing to wait for: a late answer that is dropped changes nothing; three loader passes
        try await Task.sleep(for: .milliseconds(300))
        #expect(Self.take(layers[0]) == nil, "the late answer replaced the newer selection")
        #expect(layers[0].mediaStatus.withLock { $0.file } == 2)
    }

    /// B471: a movie whose audio track the reader refuses (here a 0.5 Hz sample rate, patched into the sound description)
    /// plays its picture without sound, with a warning on the layer and no error. The whole open failed before.
    @Test func aMovieWhoseAudioTheReaderRefusesPlaysWithoutSound() async throws {
        let dir = try tempDir("loader")
        let url = dir.appending(path: "odd.mov"), plain = dir.appending(path: "plain.mov")
        try await writePatternMovie(to: url, size: (320, 180), fps: 25, frames: 5, audio: true)
        try patchAtom(url, "lpcm", at: 40, to: 0x3FE0_0000)  // SoundDescriptionV2's Float64 rate: 48 000 -> 0.5
        try await writePatternMovie(to: plain, size: (320, 180), fps: 25, frames: 5)  // no audio track: no device started
        let (loader, layers) = try Self.loader(
            layers: 1, opens: nil, media: [MediaEntry(folder: 1, file: 1, path: url.path), MediaEntry(folder: 1, file: 2, path: plain.path)])
        loader.mixer = AudioMixer(channels: 2)
        loader.start()
        defer { loader.stop() }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil(.seconds(10)) { layers[0].mediaStatus.withLock { $0.kind != "none" || $0.error != nil } })
        let status = layers[0].mediaStatus.withLock { $0 }
        #expect(status.kind == "movie" && status.error == nil, "\(status.kind): \(status.error ?? "")")
        #expect(status.warning == "plays without sound: audio sample rate 0.5 Hz outside 1 Hz–768 kHz")
        let playback = try #require(layers[0].pending.withLock { box in defer { box.playback = nil }; return box.playback })
        #expect(playback.decoder != nil && playback.decoder?.audioReader == nil)
        playback.stop()
        // the warning belongs to that file: another movie, then no media, clear it
        Self.select(layers[0], 2, loader)
        #expect(await waitUntil(.seconds(10)) { layers[0].mediaStatus.withLock { $0.file == 2 && $0.kind == "movie" } })
        #expect(layers[0].mediaStatus.withLock { $0.warning } == nil)
        layers[0].pending.withLock { box in
            box.playback?.stop()
            (box.playback, box.set) = (nil, false)
        }
        layers[0].wanted.store(MediaKey(folder: 0, file: 0).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.kind == "none" && $0.file == 0 } })
        #expect(layers[0].mediaStatus.withLock { $0.warning } == nil)
    }

    // MARK: B440: a layer's decode after the open, under the library's marker

    /// A library holding one 30-frame movie, and a loader whose one layer opens it under the library's markers. `stops`: a
    /// marker a previous run left for the movie (the engine stopped in its decode that often before this start), of the
    /// hang kind when `hang`.
    static func markedMovie(stops: Int? = nil, hang: Bool = false) async throws -> (index: LibraryIndex, loader: MediaLoader, layer: RenderLayer, url: URL) {
        let root = try tempDir("loader-library")
        let url = root.appending(path: "001_Show/001_clip.mov")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await writePatternMovie(to: url, size: (64, 36), fps: 25, frames: 30)
        let cache = root.appending(path: ".cache")
        var index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)
        index.rescan()
        if let stops {
            let item = try #require(index.snapshot.folders.first?.items.first)
            try FileManager.default.createDirectory(at: index.decodingDirectory, withIntermediateDirectories: true)
            try JSONEncoder().encode(LibraryIndex.ProbeMarker(path: url.path, key: LibraryIndex.cacheKey(item), stops: stops, hang: hang ? true : nil))
                .write(to: index.decodingDirectory.appending(path: "left.json"))
            index = LibraryIndex(root: root, cacheDirectory: cache, logger: testLogger)  // the next start reads it
            index.rescan()
        }
        let (loader, layers) = try Self.loader(layers: 1, opens: nil, media: [MediaEntry(folder: 1, file: 1, path: url.path)])
        let library = index
        loader.marking = { library.beginDecoding($0) }
        return (library, loader, layers[0], url)
    }

    /// The stop counts of the markers in work; `hang`: only those of the hang kind.
    static func markers(_ index: LibraryIndex, hang: Bool = false) -> [Int] {
        ((try? FileManager.default.contentsOfDirectory(at: index.decodingDirectory, includingPropertiesForKeys: nil)) ?? [])
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(LibraryIndex.ProbeMarker.self, from: $0) } }
            .filter { !hang || $0.hang == true }.map(\.stops)
    }

    /// The movie handed over, with its decoder; the test stops it.
    static func handed(_ layer: RenderLayer) async -> LayerPlayback? {
        guard await waitUntil(.seconds(10), { layer.pending.withLock { $0.playback?.decoder != nil } }) else { return nil }
        return layer.pending.withLock { box in
            defer { (box.playback, box.set) = (nil, false) }
            return box.playback
        }
    }

    /// Selects the movie and lets its decoder fill its ring (`markedFrames`, 4 here): the playback, past its first frames
    /// and idle (the decode thread writes no start time until a frame is taken).
    static func playedThrough(_ layer: RenderLayer, _ loader: MediaLoader, _ index: LibraryIndex) async throws -> LayerPlayback {
        Self.select(layer, 1, loader)
        let playback = try #require(await Self.handed(layer))
        let decoder = try #require(playback.decoder)
        decoder.request(frame: 0, direction: 1)
        #expect(await waitUntil { decoder.decoded.load(ordering: .relaxed) == 4 && Self.markers(index).isEmpty })
        return playback
    }

    /// One decode call of `decoder` running past the loader's 1 s `hangAfter` (simulated through its start time, as the decode
    /// thread stores it): the hang marker's stop counts while it ran; none after it returned.
    static func longCall(_ decoder: LayerDecoder, _ index: LibraryIndex) async throws -> [Int] {
        decoder.decodeStarted.store(DispatchTime.now().uptimeNanoseconds, ordering: .relaxed)
        try await Task.sleep(for: .milliseconds(200))
        #expect(Self.markers(index).isEmpty, "a call under the bound is marked")
        _ = await waitUntil { !Self.markers(index, hang: true).isEmpty }
        let counts = Self.markers(index, hang: true)
        decoder.decodeStarted.store(0, ordering: .relaxed)
        #expect(await waitUntil { Self.markers(index).isEmpty }, "the marker outlived the call")
        return counts
    }

    /// The open's marker stays until the decoder has decoded `markedFrames` frames: at one frame fewer (a full ring of
    /// `markedFrames - 1`, nothing consumed) it is there, after one more it is gone and the count a previous stop left is
    /// used up. Before B440 it went with the open.
    @Test func theOpensMarkerStaysUntilTheFirstFramesDecoded() async throws {
        let (index, loader, layer, url) = try await Self.markedMovie(stops: 0)
        loader.markedFrames = 5  // the ring holds 4: the decoder stops at 4 until one is taken
        loader.markedFor = .seconds(60)
        loader.start()
        defer { loader.stop() }
        Self.select(layer, 1, loader)
        let playback = try #require(await Self.handed(layer))
        defer { playback.stop() }
        let decoder = try #require(playback.decoder)
        try await Task.sleep(for: .milliseconds(300))  // three loader passes: nothing decoded yet, no request (B294)
        #expect(decoder.decoded.load(ordering: .relaxed) == 0)
        #expect(Self.markers(index) == [1], "the marker went with the open")
        decoder.request(frame: 0, direction: 1)
        #expect(await waitUntil { decoder.decoded.load(ordering: .relaxed) == 4 })
        try await Task.sleep(for: .milliseconds(300))
        #expect(Self.markers(index) == [1], "the marker went before its first frames")
        decoder.ring.pop()
        decoder.nudge()
        #expect(await waitUntil { Self.markers(index).isEmpty }, "the marker stayed after the first frames")
        #expect(decoder.decoded.load(ordering: .relaxed) == 5)
        let next = try #require(index.beginDecoding(url))
        defer { next.end() }
        #expect(Self.markers(index) == [0], "the first frames came through: the count is used up")
    }

    /// A decoder that never reaches its first frames (never asked for one here) keeps the marker for `markedFor` only, and
    /// does not use up the count a previous stop left, so the next open of the file still carries it.
    @Test func theOpensMarkerHasATimeCap() async throws {
        let (index, loader, layer, url) = try await Self.markedMovie(stops: 0)
        loader.markedFor = .milliseconds(1500)
        loader.start()
        defer { loader.stop() }
        Self.select(layer, 1, loader)
        let playback = try #require(await Self.handed(layer))
        defer { playback.stop() }
        #expect(Self.markers(index) == [1])
        #expect(await waitUntil { Self.markers(index).isEmpty }, "held past the cap")
        let next = try #require(index.beginDecoding(url))
        defer { next.end() }
        #expect(Self.markers(index) == [1], "the capped open used up the count")
    }

    /// A retired playback's marker goes at once, and keeps the count when its first frames had not decoded.
    @Test func theOpensMarkerGoesWithThePlayback() async throws {
        let (index, loader, layer, url) = try await Self.markedMovie(stops: 0)
        loader.markedFor = .seconds(60)
        loader.start()
        defer { loader.stop() }
        Self.select(layer, 1, loader)
        let playback = try #require(await Self.handed(layer))
        #expect(Self.markers(index) == [1])
        layer.retired.withLock { $0.append(playback) }
        loader.wake.signal()
        #expect(await waitUntil { Self.markers(index).isEmpty }, "a retired playback kept its marker")
        let next = try #require(index.beginDecoding(url))
        defer { next.end() }
        #expect(Self.markers(index) == [1], "the retired open used up the count")
    }

    /// A decode call that runs past `hangAfter` marks the file until it returns, every time, with the file's hang count:
    /// after a hang stop (left from the previous start) it carries 1, so a second hang stop in a row lists the file. The
    /// first frames coming through do not use that count up.
    @Test func aDecodeCallThatRunsLongMarksItsFileUntilItReturns() async throws {
        let (index, loader, layer, _) = try await Self.markedMovie(stops: 0, hang: true)
        loader.hangAfter = .seconds(1)
        loader.start()
        defer { loader.stop() }
        let playback = try await Self.playedThrough(layer, loader, index)
        defer { playback.stop() }
        let decoder = try #require(playback.decoder)
        #expect(try await Self.longCall(decoder, index) == [1], "a call past the bound was not marked with the hang count")
        #expect(try await Self.longCall(decoder, index) == [1], "a second long call of the playback was not marked")
    }

    /// An open stop followed by a hang stop does not list the file: the long call after an open stop carries 0.
    @Test func anOpenStopDoesNotRaiseTheHangCount() async throws {
        let (index, loader, layer, _) = try await Self.markedMovie(stops: 0)
        loader.hangAfter = .seconds(1)
        loader.start()
        defer { loader.stop() }
        let playback = try await Self.playedThrough(layer, loader, index)
        defer { playback.stop() }
        #expect(try await Self.longCall(try #require(playback.decoder), index) == [0])
    }

    /// After a hang stop, a playback of the file that decoded its first frames and stopped with no long call uses up the hang
    /// count: a long call of the next playback carries 0.
    @Test func aPlaybackWithoutALongCallUsesUpTheHangCount() async throws {
        let (index, loader, layer, _) = try await Self.markedMovie(stops: 0, hang: true)
        loader.hangAfter = .seconds(1)
        loader.start()
        defer { loader.stop() }
        let first = try await Self.playedThrough(layer, loader, index)
        layer.retired.withLock { $0.append(first) }
        loader.wake.signal()
        try await Task.sleep(for: .milliseconds(300))  // stopped and its watch gone
        Self.select(layer, 2, loader)  // nothing: the layer leaves the file, then selects it anew
        #expect(await waitUntil { Self.take(layer) != nil })
        let second = try await Self.playedThrough(layer, loader, index)
        defer { second.stop() }
        #expect(try await Self.longCall(try #require(second.decoder), index) == [0])
    }

    /// B348: a library number with no playable file says why when the engine knows more than "no file" (a file it stopped
    /// in twice while decoding it), and the plain text otherwise.
    @Test func aRefusedLibraryFileSaysWhy() async throws {
        let (loader, layers) = try Self.loader(layers: 2, opens: Opens(), media: [])
        loader.refusal = { key in key.file == 1 ? "001_poison.mov: \(LibraryIndex.stoppedTwice)" : nil }
        loader.start()
        defer { loader.stop() }
        Self.select(layers[0], 1, loader)
        Self.select(layers[1], 2, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "001_poison.mov: \(LibraryIndex.stoppedTwice)" })
        #expect(await waitUntil { layers[1].mediaStatus.withLock { $0.error } == "no file 2 in folder 1" })
    }

    /// A given-up open that answers while it is still the layer's last selection plays (a disk that spun up late); its
    /// line ends "not answering" at warning (B42).
    @Test func aGivenUpOpenStillPlaysWhenItAnswers() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50), logger: logger)
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } != nil })
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
        #expect(layers[0].mediaStatus.withLock { $0.kind == "still" && $0.error == nil })
        #expect(lines.levels.withLock { $0["media open answered after it was given up; the file plays"] } == .warning)
    }

    /// B514: the layer plays 3; 1 is selected and given up ("is not answering", its open still stuck), then 3 is selected
    /// again. 3 goes on playing: not opened again (a movie restarted from its first frame), nor "is waiting" when every
    /// open thread is taken; 1's late answer, opened or failed, is dropped. Before, `loaded` was 1, so 3 counted as a new
    /// selection, and 1's answer, still the newest, set `loaded` to `.max`, which would have opened 3 again too.
    @Test(arguments: [(false, false), (true, false), (false, true)])
    func reSelectingThePlayingFileWhileANewerOneHasNotComeKeepsItPlaying(threadsTaken: Bool, failsLate: Bool) async throws {
        let opens = Opens()
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50), logger: logger)
        if threadsTaken { loader.maxOpenThreads = 1 }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 3) })
        opens.held.withLock { $0 = ["1.png"] }
        if failsLate { opens.failing.withLock { $0 = ["1.png"] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "1/1 1.png is not answering: the volume is slow or gone" })
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil } }, "the text of 1, or 3 is waiting")
        opens.held.withLock { $0 = [] }
        let dropped = "media open answered after a newer selection, dropped"
        #expect(await waitUntil { lines.levels.withLock { $0[dropped] } != nil }, "1's answer was not taken")
        #expect(lines.levels.withLock { $0[dropped] } == .warning, "it ends a logged \"not answering\"")
        #expect(opens.started.withLock { $0 } == ["3.png", "1.png"], "3 was opened again")
        #expect(Self.take(layers[0]) == nil, "3 was handed over again, or 1 replaced it")
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil })
    }

    /// Drives a loader that was not started: `pass()` once all `count` open threads have handed their answer back.
    static func passAfterAnswers(_ loader: MediaLoader, _ count: Int = 1) async {
        #expect(await waitUntil { loader.answersQueued == count }, "the open did not answer")
        loader.pass()
    }

    /// Review of B514: B's answer is taken while the layer wants C (waiting for the one open thread), and before the
    /// layers' loop reads the selection again it is B once more (the seam stands in for a console that moves on while
    /// the loader works). B is opened again: the layer wants it and nothing is in flight. The other direction, back to
    /// the clip it plays (3), keeps 3 playing. A first version left `loaded` at B: the layer showed 3 while B was wanted,
    /// silently.
    @Test(arguments: [1, 3])
    func aSelectionThatChangesWhileAnAnswerIsTakenIsServed(backTo: Int) async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .zero)
        loader.maxOpenThreads = 1
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png"] }
        Self.select(layers[0], 1, loader)
        loader.pass()  // 1 starts
        #expect(await waitUntil { opens.started.withLock { $0 } == ["3.png", "1.png"] })
        Self.select(layers[0], 2, loader)
        loader.pass()  // 1 is given up (deadline zero); 2 waits for the one thread
        #expect(layers[0].mediaStatus.withLock { $0.error } == "1/2 2.png is waiting: earlier files are not answering")
        opens.held.withLock { $0 = [] }
        loader.afterAnswers = { Self.select(layers[0], backTo, loader) }
        await Self.passAfterAnswers(loader)
        loader.afterAnswers = nil
        if backTo == 1 {
            #expect(await waitUntil { opens.started.withLock { $0 } == ["3.png", "1.png", "1.png"] }, "1 was not opened again")
            await Self.passAfterAnswers(loader)
            #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1))
        } else {
            #expect(loader.openThreads == 0, "3 was opened again")
            #expect(Self.take(layers[0]) == nil, "3 was handed over again")
            #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil })
        }
    }

    /// Review of B514: the clip the layer plays is selected again while the newer file is still in flight (not given up):
    /// the layer stops waiting for it, so its open slot is free for another layer at once, no "not answering" is logged,
    /// and its late answer is dropped at info.
    @Test func reSelectingThePlayingFileWhileTheNewerOneIsInFlightFreesItsSlot() async throws {
        let opens = Opens()
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, logger: logger)
        loader.maxOpens = 1
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png", "4.png"] }
        Self.select(layers[0], 1, loader)
        loader.pass()  // 1 starts and takes the one slot
        Self.select(layers[0], 3, loader)
        loader.pass()
        Self.select(layers[1], 4, loader)
        loader.pass()
        #expect(loader.openThreads == 2, "layer 2 waited for the slot of an open layer 1 left")
        #expect(await waitUntil { opens.started.withLock { $0.sorted() } == ["1.png", "3.png", "4.png"] })  // 1 and 4 start in any order
        opens.held.withLock { _ = $0.remove("1.png") }
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == nil, "3 was handed over again, or 1 replaced it")
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil })
        #expect(lines.levels.withLock { $0["media open answered after a newer selection, dropped"] } == .info)
        #expect(lines.all.withLock { $0 }.allSatisfy { !$0.hasPrefix("media open not answering") })
    }

    /// `file` on `layer`, 0 = a clear.
    static func want(_ layer: RenderLayer, _ file: Int) {
        layer.wanted.store(file == 0 ? 0 : MediaKey(folder: 1, file: file).packed, ordering: .relaxed)
    }

    /// Second review of B514: a selection rolled back and forth between the clip the layer plays (or a clear) and a file
    /// on a slow volume whose open is still running starts one thread on that file, not one at every return; when it
    /// answers it is handed over if the layer wants it then and dropped if not. Before, each return emptied `opening`
    /// and the next selection of 1 started a fresh thread: one layer took all 8 in a few rolls.
    @Test(arguments: [(3, true), (3, false), (0, true), (0, false)])
    func rollingBetweenThePlayingClipAndASlowFileStartsOneOpen(back: Int, endsOnSlow: Bool) async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens)
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png"] }
        for roll in 0..<3 {
            Self.want(layers[0], 1)
            loader.pass()
            #expect(loader.openThreads == 1, "roll \(roll): a second thread on 1")
            Self.want(layers[0], back)
            loader.pass()
            #expect(loader.openThreads == 1, "roll \(roll)")
            _ = Self.take(layers[0])  // a clear is handed over each time
        }
        if endsOnSlow {
            Self.want(layers[0], 1)
            loader.pass()
            #expect(loader.openThreads == 1)
        }
        opens.held.withLock { $0 = [] }
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == (endsOnSlow ? MediaKey(folder: 1, file: 1) : nil))
        #expect(opens.started.withLock { $0 } == ["3.png", "1.png"])
    }

    /// Second review of B514: the open is taken back also when every other open thread is taken (here the second of two
    /// is held by layer 2's file): the layer does not wait for a thread it already has.
    @Test func aSlowFileIsTakenBackWithEveryOtherThreadTaken() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 2, opens: opens)
        loader.maxOpenThreads = 2
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png", "9.png"] }
        Self.want(layers[1], 9)
        Self.want(layers[0], 1)
        loader.pass()
        #expect(loader.openThreads == 2)
        Self.want(layers[0], 3)
        loader.pass()
        Self.want(layers[0], 1)
        loader.pass()
        #expect(loader.openThreads == 2)
        opens.held.withLock { _ = $0.remove("1.png") }
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1), "1's own open was not taken back")
    }

    /// Second review of B514: a given-up open (its thread still stuck) is taken back when its file is selected again after
    /// the clip the layer plays while no fresh open can start (here the one open thread is that open's): the layer says
    /// again that it is not answering instead of "is waiting", and the file plays when it answers.
    @Test func aGivenUpOpenIsTakenBackWhenNoFreshOpenCanStart() async throws {
        let opens = Opens()
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .zero, logger: logger)
        loader.maxOpenThreads = 1
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png"] }
        let given = "1/1 1.png is not answering: the volume is slow or gone"
        Self.want(layers[0], 1)
        loader.pass()  // 1 starts
        loader.pass()  // and is given up (deadline zero)
        #expect(layers[0].mediaStatus.withLock { $0.error } == given)
        Self.want(layers[0], 3)
        loader.pass()
        #expect(layers[0].mediaStatus.withLock { $0.error } == nil)
        Self.want(layers[0], 1)
        loader.pass()
        #expect(loader.openThreads == 1, "a second thread on 1")
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == given })
        opens.held.withLock { $0 = [] }
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1))
        #expect(lines.levels.withLock { $0["media open answered after it was given up; the file plays"] } == .warning)
    }

    /// Third review of B514: a given-up open is not taken back while a fresh open can start: once its volume is back
    /// (here the stand-in lets both opens of 1 go at once), selecting the file again after the clip the layer plays opens
    /// it afresh and plays it; the stuck open's late answer is dropped. A version that always took a given-up open back
    /// kept the layer on "not answering" until the old thread returned, perhaps never.
    @Test func aGivenUpFileIsOpenedAfreshWhenAFreshOpenCanStart() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .zero)
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png"] }
        Self.want(layers[0], 1)
        loader.pass()  // 1 starts
        loader.pass()  // and is given up (deadline zero)
        Self.want(layers[0], 3)
        loader.pass()
        Self.want(layers[0], 1)
        loader.pass()
        #expect(loader.openThreads == 2, "the stuck open was taken back")
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil })
        #expect(await waitUntil { opens.started.withLock { $0 } == ["3.png", "1.png", "1.png"] })
        opens.held.withLock { $0 = [] }
        await Self.passAfterAnswers(loader, 2)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1))
        #expect(loader.openThreads == 0)
    }

    /// Second review of B514: a root switch while the layer plays a scene entry and a library number has not come keeps
    /// the scene entry when it is selected again (in the same pass): scene files do not depend on the library root.
    /// Before, the switch set `loaded` to `.max` and the scene entry was opened again (a restart).
    @Test func aRootSwitchKeepsAPlayingSceneEntrySelectedAgain() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .zero, media: [MediaEntry(folder: 5, file: 1, path: "/nonexistent/scene.png")])
        loader.resolver = { key in key.folder == 1 ? URL(fileURLWithPath: "/nonexistent/\(key.file).png") : nil }
        defer { opens.held.withLock { $0 = [] } }
        let scene = MediaKey(folder: 5, file: 1)
        layers[0].wanted.store(scene.packed, ordering: .relaxed)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == scene)
        opens.held.withLock { $0 = ["1.png"] }
        Self.want(layers[0], 1)
        loader.pass()  // 1 starts
        loader.pass()  // and is given up
        layers[0].wanted.store(scene.packed, ordering: .relaxed)
        loader.changed(.library)
        loader.pass()
        #expect(loader.openThreads == 1, "the scene entry was opened again")
        #expect(Self.take(layers[0]) == nil)
        #expect(layers[0].mediaStatus.withLock { $0.file == 1 && $0.folder == 5 && $0.error == nil })
    }

    /// Second review of B514: the root switch's marker on a shown library clip (`.max`, which unpacks to 255/255) is no
    /// capture: a permission change does not open a scene entry numbered 255/255 on that layer.
    @Test func theRootSwitchMarkerIsNoCameraOnAPermissionChange() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, media: [MediaEntry(folder: 255, file: 255, capture: "cam")])
        loader.resolver = { key in key.folder == 1 ? URL(fileURLWithPath: "/nonexistent/\(key.file).png") : nil }
        let device = try #require(MTLCreateSystemDefaultDevice())
        let cameras = Atomic<Int>(0)
        loader.captureFactory = { _ in
            cameras.wrappingAdd(1, ordering: .relaxed)
            return ScreenInputTests.input(device)
        }
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["3.png"] }
        loader.changed(.library)
        loader.pass()  // 3 opens again from the new root, held: the layer carries the marker
        loader.changed(.capturePermission)
        loader.pass()
        #expect(cameras.load(ordering: .relaxed) == 0, "the marker was opened as camera 255/255")
        #expect(Self.take(layers[0]) == nil)
    }

    /// Review of B514: after a library root switch the clip a layer plays is of the old root. Selecting it again, after a
    /// newer selection that is a library number given up (`.library` set `loaded` to `.max`, its reopen was given up too)
    /// or a scene entry the switch leaves alone, opens it from the new root; the first version kept the old one.
    @Test(arguments: [false, true])
    func aRootSwitchOpensThePlayingClipAgainWhenItIsSelectedAgain(sceneEntry: Bool) async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .zero, media: [MediaEntry(folder: 5, file: 1, path: "/nonexistent/scene.png")])
        loader.resolver = { key in key.folder == 1 ? URL(fileURLWithPath: "/nonexistent/\(key.file).png") : nil }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png", "3.png", "scene.png"] }
        if sceneEntry {
            layers[0].wanted.store(MediaKey(folder: 5, file: 1).packed, ordering: .relaxed)
            loader.pass()  // the scene file starts
            loader.changed(.library)
            loader.pass()  // it is given up; the switch leaves a scene entry alone
        } else {
            loader.changed(.library)
            loader.pass()  // 3 opens again from the new root
            Self.select(layers[0], 1, loader)
            loader.pass()  // that reopen is given up, 1 starts
            loader.pass()  // 1 is given up
        }
        let before = loader.openThreads
        Self.select(layers[0], 3, loader)
        loader.pass()
        #expect(loader.openThreads == before + 1, "the old root's clip was kept")
        // the threads start in any order: counted, not ordered
        #expect(await waitUntil { opens.started.withLock { $0.filter { $0 == "3.png" }.count } == (sceneEntry ? 2 : 3) }, "\(opens.started.withLock { $0 })")
    }

    /// PR #607 review: "media open answered after a newer selection, dropped" ends "media open not answering" at warning
    /// only where that was logged. A clear while the open is in flight (a console's file channel passing through 0 in a
    /// fade) logs nothing first: its line is info, which show mode does not write.
    @Test(arguments: [true, false])
    func aDroppedAnswerIsAWarningOnlyAfterNotAnswering(givenUp: Bool) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let lines = HTTPSServerLogTests.Lines()
        let logger = Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: givenUp ? .milliseconds(50) : .seconds(60), logger: logger)
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        if givenUp { #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } != nil }) }
        layers[0].wanted.store(0, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(packed: 0) })
        opens.held.withLock { $0 = [] }
        let dropped = "media open answered after a newer selection, dropped"
        #expect(await waitUntil { lines.levels.withLock { $0[dropped] } != nil })
        #expect(lines.levels.withLock { $0[dropped] } == (givenUp ? .warning : .info))
        #expect(lines.levels.withLock { $0["media open not answering: the layer keeps its picture; the file plays if it answers before another is selected"] } == (givenUp ? .warning : nil))
    }

    /// The last selection wins also when the newer one has not started: an open that answers after the layer moved on
    /// is dropped, whether it was given up (its newer file waits for the one open thread) or still in flight (its newer
    /// file waits for it). The dropped one is never handed over; nothing replaces it while the newer file is held.
    @Test(arguments: [true, false])
    func anAnswerTheLayerMovedAwayFromIsDropped(givenUp: Bool) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png", "2.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: givenUp ? .milliseconds(50) : .seconds(60))
        loader.maxOpenThreads = 1
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        if givenUp { #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } != nil }) }
        Self.select(layers[0], 2, loader)
        try await Task.sleep(for: .milliseconds(100))  // nothing to wait for: 2 cannot start while 1 holds the one thread
        opens.held.withLock { _ = $0.remove("1.png") }
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png", "2.png"] }, "1's answer was not taken")
        #expect(Self.take(layers[0]) == nil, "the open the layer moved away from was handed over")
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 2) })
    }

    /// After a give-up the layer's status keeps describing the clip it shows and gains the error, naming the selection
    /// that did not come; a later failure of that open replaces the error but hands nothing over (the picture stays).
    @Test func aGivenUpOpenThatFailsKeepsThePictureAndItsStatus() async throws {
        let opens = Opens()
        opens.failing.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50))
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 3) })
        opens.held.withLock { $0 = ["1.png"] }
        Self.select(layers[0], 1, loader)
        func shows3(_ error: (String?) -> Bool) -> Bool {
            layers[0].mediaStatus.withLock { $0.kind == "still" && $0.name == "3.png" && $0.folder == 1 && $0.file == 3 && error($0.error) }
        }
        #expect(await waitUntil { shows3 { $0 == "1/1 1.png is not answering: the volume is slow or gone" } })
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { shows3 { $0?.hasPrefix("1/1 1.png: ") == true } })
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: no hand-off follows the status
        #expect(Self.take(layers[0]) == nil, "a late failure cut the layer to black")
        #expect(shows3 { $0?.hasPrefix("1/1 1.png: ") == true })
    }

    /// A failure within the deadline is unchanged (B299): no media is handed over and the status is the failed file's.
    @Test func aFailureWithinTheDeadlineHandsNoMedia() async throws {
        let opens = Opens()
        opens.failing.withLock { $0 = ["2.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens)
        loader.start()
        defer { loader.stop() }
        Self.select(layers[0], 2, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(packed: 0) })
        #expect(layers[0].mediaStatus.withLock { $0.file == 2 && $0.name == "2.png" && $0.error != nil })
    }

    /// B299: a failed open is opened again when the library stamps its file otherwise (replaced, re-saved, done copying)
    /// and the number resolves, once per change; not on a library change that leaves the file as it was, not while the
    /// number does not resolve (unreadable, stopped twice), and not a second time while the retry is in flight.
    @Test func aFailedOpenIsOpenedAgainWhenTheLibraryFileChanges() async throws {
        let opens = Opens()
        opens.failing.withLock { $0 = ["1-1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, media: [])
        let stamp = Atomic<Int>(1), resolves = Atomic<Bool>(true)
        loader.resolver = { key in resolves.load(ordering: .relaxed) ? URL(fileURLWithPath: "/nonexistent/\(key.folder)-\(key.file).png") : nil }
        loader.fileStamp = { _ in resolves.load(ordering: .relaxed) ? "\(stamp.load(ordering: .relaxed))" : nil }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        func opened() -> Int { opens.started.withLock { $0.count } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(packed: 0) })
        loader.changed(.missingLibrary)  // another file changed
        resolves.store(false, ordering: .relaxed)
        stamp.store(2, ordering: .relaxed)
        loader.changed(.missingLibrary)  // this one changed, but is not playable (yet)
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: three loader passes
        #expect(opened() == 1, "opened again though the file did not change or does not resolve")
        opens.failing.withLock { $0 = [] }
        opens.held.withLock { $0 = ["1-1.png"] }
        resolves.store(true, ordering: .relaxed)
        loader.changed(.missingLibrary)
        #expect(await waitUntil { opened() == 2 }, "the changed file was not opened again")
        stamp.store(3, ordering: .relaxed)
        loader.changed(.missingLibrary)  // while the retry is in flight
        try await Task.sleep(for: .milliseconds(300))
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
        #expect(layers[0].mediaStatus.withLock { $0.kind == "still" && $0.error == nil })
        loader.changed(.missingLibrary)
        try await Task.sleep(for: .milliseconds(300))
        #expect(opened() == 2, "the file was opened again while or after its retry")
        #expect(Self.take(layers[0]) == nil)
    }

    /// B299: the file is replaced (and listed playable under a new stamp) while its open runs, and the open then fails: the
    /// failure is compared with the stamp from when the open started, so the replacement is opened, without a further
    /// library change. Stamped at the answer, the failure took the new stamp and the layer stayed black.
    @Test func aFileReplacedWhileItsOpenRanIsOpenedAgain() async throws {
        let (loader, layers) = try Self.loader(layers: 1, opens: nil, media: [])
        // the first open waits until let go, then fails (it read the file being replaced); later ones play
        let calls = Atomic<Int>(0), release = Atomic<Bool>(false)
        loader.openFile = { _, _ in
            if calls.wrappingAdd(1, ordering: .relaxed).newValue == 1 {
                while !release.load(ordering: .relaxed) { usleep(1000) }
                throw Opens.Failed()
            }
            return .still(DecodedFrame(poolIndex: 0))
        }
        let stamp = Atomic<Int>(1)
        loader.resolver = { key in URL(fileURLWithPath: "/nonexistent/\(key.folder)-\(key.file).png") }
        loader.fileStamp = { _ in "\(stamp.load(ordering: .relaxed))" }
        loader.start()
        defer { loader.stop() }
        defer { release.store(true, ordering: .relaxed) }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { calls.load(ordering: .relaxed) == 1 })
        stamp.store(2, ordering: .relaxed)
        loader.changed(.missingLibrary)  // the replacement listed and probed while the open runs
        try await Task.sleep(for: .milliseconds(200))  // nothing to wait for: two loader passes with the open in flight
        release.store(true, ordering: .relaxed)  // fails: handed over as no media, then the replacement plays
        #expect(await waitUntil { calls.load(ordering: .relaxed) == 2 }, "the replacement was not opened")
        #expect(await waitUntil { layers[0].pending.withLock { $0.playback?.key } == MediaKey(folder: 1, file: 1) })
        #expect(layers[0].mediaStatus.withLock { $0.kind == "still" && $0.error == nil })
    }

    /// A missing number that resolves is opened once: a library change while its open is in flight (a copy rescans every
    /// second) starts no second open, which would hand the file over twice and cut a movie back to its start.
    @Test func aMissingNumberIsOpenedOnceWhileItsRetryIsInFlight() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1-1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, media: [])
        let resolves = Atomic<Bool>(false)
        loader.resolver = { key in resolves.load(ordering: .relaxed) ? URL(fileURLWithPath: "/nonexistent/\(key.folder)-\(key.file).png") : nil }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(packed: 0) })
        resolves.store(true, ordering: .relaxed)
        loader.changed(.missingLibrary)
        #expect(await waitUntil { opens.started.withLock { $0.count } == 1 })
        loader.changed(.missingLibrary)
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: three loader passes
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
        try await Task.sleep(for: .milliseconds(300))
        #expect(opens.started.withLock { $0.count } == 1, "the number was opened twice")
    }

    /// A display the layer still shows while a file selection does not come (given up, or failed after the give-up)
    /// stays tracked: its status keeps the display with the error, the capture poll does not clear that error, and the
    /// display is halted when it is bound as an output; its "not running" does not replace the error either (B380).
    @Test(arguments: [false, true])
    func aDisplayOnScreenStaysTrackedWhileAFileDoesNotCome(failsLate: Bool) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        if failsLate { opens.failing.withLock { $0 = ["1.png"] } }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let catalog = LiveCatalog(.screens)
        catalog.onChange = { [loader] in loader.changed(.screens) }
        loader.screensCatalog = catalog
        let display = ScreenInputTests.display(2, "uuid-b", "DELL U2720Q")
        let other = ScreenInputTests.display(1, "uuid-a", "Built-in Retina Display")
        catalog.update(running: LiveCatalog.screens([other, display], bound: []))
        loader.screenFactory = { _ in ScreenInputTests.input(device) }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        layers[0].wanted.store(MediaKey(folder: 0, file: 22).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layers[0].pending.withLock { $0.playback?.live } != nil })
        let input = try #require(layers[0].pending.withLock { $0.playback?.live as? CaptureInput })
        #expect(Self.take(layers[0]) == MediaKey(folder: 0, file: 22))
        Self.select(layers[0], 1, loader)
        let expected = failsLate ? "1/1 1.png: " : "1/1 1.png is not answering: the volume is slow or gone"
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "1/1 1.png is not answering: the volume is slow or gone" })
        if failsLate { opens.held.withLock { $0 = [] } }
        func showsDisplay() -> Bool {
            layers[0].mediaStatus.withLock { $0.kind == "live" && $0.name == "Display: DELL U2720Q" && $0.error?.hasPrefix(expected) == true }
        }
        #expect(await waitUntil { showsDisplay() })
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: three capture polls keep the error
        #expect(showsDisplay(), "the capture poll cleared the error, or the status no longer shows the display")
        catalog.update(running: LiveCatalog.screens([other, display], bound: ["uuid-b"]))
        #expect(await waitUntil { !input.alive }, "the display bound as an output was not halted")
        // the loader halts the input first and writes the status after it (B401); the text of the selection that has
        // not come stays over it (B380)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.pictureError } == "not running" })
        #expect(showsDisplay(), "the display's \"not running\" replaced the text of the selection that has not come")
        #expect(Self.take(layers[0]) == nil)
    }

    /// A display that goes and comes back while the layer's selection is a file that has not come (in flight, or given
    /// up) is opened again on that layer (B366: it kept the halted last frame until another selection), but the file is
    /// not: no second open starts, the status still says the file has not come, and the file, once it answers, is handed
    /// over once. Layer 2 shows the same display and is reopened as well.
    @Test(arguments: [false, true])
    func aDisplayThatComesBackIsReopenedButNotAFileSelection(givenUp: Bool) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: givenUp ? .milliseconds(50) : .seconds(60))
        let device = try #require(MTLCreateSystemDefaultDevice())
        let catalog = LiveCatalog(.screens)
        catalog.onChange = { [loader] in loader.changed(.screens) }
        loader.screensCatalog = catalog
        let displays = [ScreenInputTests.display(1, "uuid-a", "Built-in Retina Display"), ScreenInputTests.display(2, "uuid-b", "DELL U2720Q")]
        catalog.update(running: LiveCatalog.screens(displays, bound: []))
        loader.screenFactory = { _ in ScreenInputTests.input(device) }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        for layer in layers {
            layer.wanted.store(MediaKey(folder: 0, file: 22).packed, ordering: .relaxed)
            loader.wake.signal()
            #expect(await waitUntil { Self.take(layer) == MediaKey(folder: 0, file: 22) })
        }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        if givenUp { #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error?.contains("is not answering") == true } }) }
        catalog.update(running: LiveCatalog.screens(displays, bound: ["uuid-b"]))
        #expect(await waitUntil { layers[1].mediaStatus.withLock { $0.error } == "not running" })
        catalog.update(running: LiveCatalog.screens(displays, bound: []))
        #expect(await waitUntil { Self.take(layers[1]) == MediaKey(folder: 0, file: 22) }, "the display did not come back on layer 2")
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 0, file: 22) }, "the display did not come back on layer 1")
        #expect(layers[0].mediaStatus.withLock { $0.name == "Display: DELL U2720Q" && ($0.error?.contains("1/1 1.png is not answering") ?? false) == givenUp })
        #expect(opens.started.withLock { $0 } == ["1.png"], "the display's return opened the file selection again")
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
        Self.select(layers[0], 2, loader)
        #expect(await waitUntil { opens.started.withLock { $0 }.contains("2.png") })
        #expect(opens.started.withLock { $0 } == ["1.png", "2.png"], "the file was opened twice")
    }

    /// Review of B366: the display comes back while the layer's file waits for a free open ("is waiting": the one open
    /// thread is stuck on layer 2's file). The display is opened again; the waiting file starts no open. The first version
    /// went by `loaded`, which a waiting file has not set, and tried the file instead: the halted frame stayed.
    @Test func aDisplayThatComesBackIsReopenedWhileAFileWaitsForAFreeOpen() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png", "2.png"] }
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .milliseconds(50))
        loader.maxOpenThreads = 1
        let device = try #require(MTLCreateSystemDefaultDevice())
        let catalog = LiveCatalog(.screens)
        catalog.onChange = { [loader] in loader.changed(.screens) }
        loader.screensCatalog = catalog
        let displays = [ScreenInputTests.display(1, "uuid-a", "Built-in Retina Display"), ScreenInputTests.display(2, "uuid-b", "DELL U2720Q")]
        catalog.update(running: LiveCatalog.screens(displays, bound: []))
        loader.screenFactory = { _ in ScreenInputTests.input(device) }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        layers[0].wanted.store(MediaKey(folder: 0, file: 22).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 0, file: 22) })
        Self.select(layers[1], 2, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["2.png"] })
        catalog.update(running: LiveCatalog.screens(displays, bound: ["uuid-b"]))
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "not running" })
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "1/1 1.png is waiting: earlier files are not answering" })
        catalog.update(running: LiveCatalog.screens(displays, bound: []))
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 0, file: 22) }, "the display did not come back")
        #expect(layers[0].mediaStatus.withLock { $0.name == "Display: DELL U2720Q" && $0.error == "1/1 1.png is waiting: earlier files are not answering" })
        #expect(opens.started.withLock { $0 } == ["2.png"], "the waiting file started an open")
    }

    /// Review of B366: a layer that goes back to a selection given up before ("is not answering", its open still stuck)
    /// after another selection waited for a free open says again that it has not come. The first version cleared the text:
    /// the row looked fine while the layer still wanted a file that did not come.
    @Test func goingBackToAGivenUpSelectionAfterAWaitKeepsItsText() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .milliseconds(50))
        loader.maxOpenThreads = 2
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 3) })
        opens.held.withLock { $0 = ["1.png", "2.png"] }
        Self.select(layers[1], 2, loader)
        Self.select(layers[0], 1, loader)
        let given = "1/1 1.png is not answering: the volume is slow or gone"
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == given })
        Self.select(layers[0], 4, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == "1/4 4.png is waiting: earlier files are not answering" })
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == given } }, "the text of the selection that has not come was cleared")
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
    }

    /// Review of B366: Clear error while a selection waits for a free open also forgets the given-up text it overwrote:
    /// going back to that selection does not bring back a text the operator cleared.
    @Test func aClearedTextDoesNotComeBackWithItsSelection() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .milliseconds(50))
        loader.maxOpenThreads = 2
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 3) })
        opens.held.withLock { $0 = ["1.png", "2.png"] }
        Self.select(layers[1], 2, loader)
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error?.contains("1.png is not answering") == true } })
        Self.select(layers[0], 4, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error?.contains("4.png is waiting") == true } })
        layers[0].clearErrorRequested.store(true, ordering: .relaxed)
        Self.select(layers[0], 1, loader)
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: three loader passes
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == nil }, "the cleared text came back")
    }

    /// Review of B366: a camera that failed on its permission and is still shown while the layer's file selection has not
    /// come opens when the permission is granted; the file starts no second open. The first version went by `loaded`.
    @Test func aCameraShownWhileAFileHasNotComeOpensWhenPermissionComes() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let media = (1...3).map { MediaEntry(folder: 1, file: $0, path: "/nonexistent/\($0).png") } + [MediaEntry(folder: 1, file: 9, capture: "cam")]
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50), media: media)
        let device = try #require(MTLCreateSystemDefaultDevice())
        let granted = Atomic<Bool>(false)
        loader.captureFactory = { _ in
            guard granted.load(ordering: .relaxed) else { throw RenderError.pipeline("camera: denied") }
            return ScreenInputTests.input(device)
        }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 9, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(packed: 0) })
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error?.contains("1.png is not answering") == true } })
        granted.store(true, ordering: .relaxed)
        loader.changed(.capturePermission)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 9) }, "the camera was not opened")
        #expect(layers[0].mediaStatus.withLock { $0.error?.contains("1.png is not answering") == true })
        #expect(opens.started.withLock { $0 } == ["1.png"])
    }

    /// A display's own "not running" comes back when the layer leaves a selection that did not come (an answer that
    /// arrives after a newer selection): before B380 leaving it set the error to nil.
    @Test func leavingASelectionThatHasNotComeBringsBackThePicturesOwnError() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png", "2.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(300))
        loader.maxOpenThreads = 1
        let device = try #require(MTLCreateSystemDefaultDevice())
        let catalog = LiveCatalog(.screens)
        catalog.onChange = { [loader] in loader.changed(.screens) }
        loader.screensCatalog = catalog
        let displays = [ScreenInputTests.display(1, "uuid-a", "Built-in Retina Display"), ScreenInputTests.display(2, "uuid-b", "DELL U2720Q")]
        catalog.update(running: LiveCatalog.screens(displays, bound: []))
        loader.screenFactory = { _ in ScreenInputTests.input(device) }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        layers[0].wanted.store(MediaKey(folder: 0, file: 22).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 0, file: 22) })
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error?.contains("1.png is not answering") == true } })
        catalog.update(running: LiveCatalog.screens(displays, bound: ["uuid-b"]))
        Self.select(layers[0], 2, loader)  // waits: the one open thread is 1.png's
        opens.held.withLock { _ = $0.remove("1.png") }  // 1.png answers after the newer selection: dropped
        // the text about 1.png goes and the display's own error is kept; 2.png may say why it has not come meanwhile
        #expect(await waitUntil {
            layers[0].mediaStatus.withLock { $0.name == "Display: DELL U2720Q" && $0.pictureError == "not running" && $0.error?.contains("1.png") != true }
        })
    }

    /// B380: the shown clip's own decode errors (B342) neither replace nor clear the text of a selection that has not
    /// come; that text goes with the hand-over of the file once it answers.
    @Test func aDecodeErrorOfTheShownClipKeepsTheTextOfASelectionThatHasNotCome() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(50))
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 3, loader)
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 3) })
        let failing = MediaLoader.decodeFailing(layers[0], MediaKey(folder: 1, file: 3))  // what 3's decoder calls
        opens.held.withLock { $0 = ["1.png"] }
        Self.select(layers[0], 1, loader)
        let text = "1/1 1.png is not answering: the volume is slow or gone"
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.error } == text })
        failing("HapDecode failed")
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == text }, "the decode error replaced the text")
        failing(nil)
        #expect(layers[0].mediaStatus.withLock { $0.file == 3 && $0.error == text }, "the recovery cleared the text")
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[0]) == MediaKey(folder: 1, file: 1) })
        #expect(layers[0].mediaStatus.withLock { $0.file == 1 && $0.error == nil })
    }

    /// B366: a selection that waits a whole deadline for a free open (here the one open thread is stuck on another
    /// layer's file) says so in the shape of a selection that has not come, and opens once a thread is free.
    @Test func aSelectionThatWaitsForAFreeOpenSaysSo() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .seconds(1))
        loader.maxOpenThreads = 1
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        let selected = ContinuousClock.now
        Self.select(layers[1], 2, loader)
        try await Task.sleep(for: Self.beforeTheDeadline)
        // within the deadline nothing is said yet. Judged only when the test got here within it: on a loaded Mac the
        // sleep ran past the 1 s deadline and the text was there, rightly (seen: the test took 5.4 s)
        let early = layers[1].mediaStatus.withLock { $0.error }
        if ContinuousClock.now - selected < .milliseconds(900) { #expect(early == nil) }
        #expect(await waitUntil { layers[1].mediaStatus.withLock { $0.error } == "1/2 2.png is waiting: earlier files are not answering" })
        #expect(opens.started.withLock { $0 } == ["1.png"])
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { Self.take(layers[1]) == MediaKey(folder: 1, file: 2) })
        #expect(layers[1].mediaStatus.withLock { $0.file == 2 && $0.error == nil })
    }

    /// The pause of `aSelectionThatWaitsForAFreeOpenSaysSo` before its early check; past the 1 s deadline must not fail it.
    static let beforeTheDeadline: Duration = .milliseconds(50)

    /// B366: a layer whose selection waited for a free open and that is set back to what it has drops the text.
    @Test func aWaitingSelectionThatIsTakenBackDropsItsText() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .milliseconds(50))
        loader.maxOpenThreads = 1
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[1], 3, loader)
        #expect(await waitUntil { Self.take(layers[1]) == MediaKey(folder: 1, file: 3) })
        opens.held.withLock { $0 = ["1.png"] }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 }.contains("1.png") })
        Self.select(layers[1], 2, loader)
        #expect(await waitUntil { layers[1].mediaStatus.withLock { $0.error?.contains("is waiting") == true } })
        Self.select(layers[1], 3, loader)
        #expect(await waitUntil { layers[1].mediaStatus.withLock { $0.file == 3 && $0.error == nil } })
    }

    /// A library change retries a missing number only on a layer that shows it, not on a layer whose missing picture
    /// stays while its file selection has not come. Layer 2 shows a missing number that now resolves: the sign that the
    /// change was handled.
    @Test func aLibraryChangeDoesNotReopenAFileThatHasNotCome() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1-1.png"] }
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .milliseconds(50), media: [])
        let folder3 = Atomic<Bool>(false)
        loader.resolver = { key in
            key.folder == 1 || (key.folder == 3 && folder3.load(ordering: .relaxed)) ? URL(fileURLWithPath: "/nonexistent/\(key.folder)-\(key.file).png") : nil
        }
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        layers[0].wanted.store(MediaKey(folder: 2, file: 1).packed, ordering: .relaxed)
        layers[1].wanted.store(MediaKey(folder: 3, file: 1).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layers.allSatisfy { layer in layer.mediaStatus.withLock { $0.kind } == "missing" } })
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.kind == "missing" && $0.error?.contains("is not answering") == true } })
        folder3.store(true, ordering: .relaxed)
        loader.changed(.missingLibrary)
        #expect(await waitUntil { opens.started.withLock { $0 }.contains("3-1.png") }, "layer 2's missing number was not retried")
        #expect(opens.started.withLock { $0 } == ["1-1.png", "3-1.png"], "the library change opened the file that has not come again")
    }

    /// A selection that is not a file (clear, a missing number, a live input) is handed over at once while an open is in
    /// flight on the layer, and the open's late answer is dropped.
    @Test func aSelectionThatIsNotAFileDoesNotWaitForAnOpen() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens)
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        layers[0].wanted.store(0, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil(.seconds(2)) { Self.take(layers[0]) == MediaKey(packed: 0) }, "a clear waited for the open")
        layers[0].wanted.store(MediaKey(folder: 2, file: 1).packed, ordering: .relaxed)  // no such file: "missing"
        loader.wake.signal()
        #expect(await waitUntil(.seconds(2)) { Self.take(layers[0]) == MediaKey(packed: 0) })
        #expect(layers[0].mediaStatus.withLock { $0.kind } == "missing")
        opens.held.withLock { $0 = [] }
        #expect(await waitUntil { opens.finished.withLock { $0 } == ["1.png"] })
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: the dropped answer changes nothing
        #expect(Self.take(layers[0]) == nil, "the late answer replaced the newer selection")
        #expect(layers[0].mediaStatus.withLock { $0.kind } == "missing")
    }

    /// After a non-file selection the layer no longer waits for its open: the deadline does not write "not answering"
    /// over the new selection's status.
    @Test func aGiveUpDoesNotWriteOverANewerSelection() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        let (loader, layers) = try Self.loader(layers: 1, opens: opens, deadline: .milliseconds(100))
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        Self.select(layers[0], 1, loader)
        #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
        layers[0].wanted.store(MediaKey(folder: 2, file: 1).packed, ordering: .relaxed)
        loader.wake.signal()
        #expect(await waitUntil { layers[0].mediaStatus.withLock { $0.kind } == "missing" })
        try await Task.sleep(for: .milliseconds(300))  // past the deadline of the open
        #expect(layers[0].mediaStatus.withLock { $0.kind == "missing" && $0.folder == 2 })
    }

    /// A thread stuck in an open keeps no stopped loader alive (the layers, the mixer, live inputs).
    @Test func aStuckOpenKeepsNoStoppedLoaderAlive() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = ["1.png"] }
        defer { opens.held.withLock { $0 = [] } }
        weak var gone: MediaLoader?
        do {
            let (loader, layers) = try Self.loader(layers: 1, opens: opens)
            gone = loader
            loader.start()
            Self.select(layers[0], 1, loader)
            #expect(await waitUntil { opens.started.withLock { $0 } == ["1.png"] })
            loader.stop()
        }
        #expect(await waitUntil { gone == nil }, "the open thread holds the stopped loader")
    }

    /// At most `maxOpens` opens run within their deadline, and at most `maxOpenThreads` threads are in opens at all
    /// (given-up ones included); every layer gets its file once they answer.
    @Test(arguments: [(Duration.seconds(60), 2), (.milliseconds(20), 3)])
    func opensAreBounded(deadline: Duration, bound: Int) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = Set((1...6).map { "\($0).png" }) }
        let (loader, layers) = try Self.loader(layers: 6, opens: opens, deadline: deadline)
        loader.maxOpens = 2
        loader.maxOpenThreads = 3
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        for layer in layers { Self.select(layer, layer.index + 1, loader) }
        #expect(await waitUntil { opens.started.withLock { $0.count } == bound })
        try await Task.sleep(for: .milliseconds(300))  // nothing to wait for: no further open starts
        #expect(opens.started.withLock { $0.count } == bound, "more opens ran than the bound")
        opens.held.withLock { $0 = [] }
        var got: [MediaKey?] = Array(repeating: nil, count: 6)
        #expect(await waitUntil {
            for layer in layers where got[layer.index] == nil { got[layer.index] = Self.take(layer) }
            return !got.contains(nil)
        })
        #expect(got == (1...6).map { MediaKey(folder: 1, file: $0) })
        #expect(opens.most.load(ordering: .relaxed) == bound)
    }

    /// B365: an operator steps through 8 clips on a share (or a cloud folder) that went away: its opens stay stuck, but at
    /// most 4 open threads are on that root, so a file on the boot disk still opens. Before, the 8 threads were global:
    /// the local file waited ("is waiting") with the other layers' files.
    @Test(arguments: ["/Volumes/Gone Share/show", "/Users/op/Library/CloudStorage/OneDrive-Personal/show", "/net/nas/show"])
    func filesOnARootThatDoesNotAnswerLeaveOpensForOthers(root: String) async throws {
        let opens = Opens()
        opens.held.withLock { $0 = Set((1...8).map { "\($0).png" }) }
        let media = (1...8).map { MediaEntry(folder: 1, file: $0, path: "\(root)/\($0).png") } + [MediaEntry(folder: 1, file: 9, path: "/nonexistent/9.png")]
        let (loader, layers) = try Self.loader(layers: 9, opens: opens, deadline: .milliseconds(50), media: media)
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        for layer in layers.prefix(8) { Self.select(layer, layer.index + 1, loader) }
        // four open on the root and are given up, four wait for the root's threads
        #expect(await waitUntil { layers.prefix(8).filter { layer in layer.mediaStatus.withLock { $0.error?.contains("is waiting") == true } }.count == 4 })
        #expect(opens.started.withLock { $0.count } == 4, "more than 4 threads on one root")
        Self.select(layers[8], 9, loader)
        #expect(await waitUntil { Self.take(layers[8]) == MediaKey(folder: 1, file: 9) }, "the local file waited for the root")
        opens.held.withLock { $0 = [] }
        var got: [MediaKey?] = Array(repeating: nil, count: 8)
        #expect(await waitUntil {
            for layer in layers.prefix(8) where got[layer.index] == nil { got[layer.index] = Self.take(layer) }
            return !got.contains(nil)
        })
        #expect(got == (1...8).map { MediaKey(folder: 1, file: $0) })
    }

    /// B365 with B514: four opens stuck on one named root (given up); layer 1 goes back to the clip it plays and selects
    /// its stuck file again. No fresh open can start on that root (it holds its 4), so the stuck open is taken back: no
    /// fifth thread there, "not answering" again rather than "is waiting", and a file on the boot disk still opens. When
    /// the root answers, the taken-back open plays.
    @Test func aGivenUpOpenOnARootAtItsCapIsTakenBack() async throws {
        let opens = Opens()
        let media = (1...4).map { MediaEntry(folder: 1, file: $0, path: "/Volumes/Gone/\($0).png") }
            + [MediaEntry(folder: 1, file: 8, path: "/nonexistent/8.png"), MediaEntry(folder: 1, file: 9, path: "/nonexistent/9.png")]
        let (loader, layers) = try Self.loader(layers: 5, opens: opens, deadline: .zero, media: media)
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 9)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 9))
        opens.held.withLock { $0 = Set((1...4).map { "\($0).png" }) }
        for layer in layers.prefix(4) { Self.want(layer, layer.index + 1) }
        loader.pass()  // four start on the root
        loader.pass()  // and are given up
        #expect(loader.openThreads == 4)
        Self.want(layers[0], 9)
        loader.pass()
        Self.want(layers[0], 1)
        loader.pass()
        #expect(loader.openThreads == 4, "a fifth thread on the root")
        #expect(layers[0].mediaStatus.withLock { $0.file == 9 && $0.error == "1/1 1.png is not answering: the volume is slow or gone" })
        Self.want(layers[4], 8)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[4]) == MediaKey(folder: 1, file: 8), "the boot disk waited for the root")
        opens.held.withLock { $0 = [] }
        await Self.passAfterAnswers(loader, 4)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1))
    }

    /// Review of B514 (the residual): a given-up open taken back because no fresh open could start gives way to a fresh
    /// one as soon as a thread frees, also while the old thread stays stuck: before, the layer kept waiting for an open
    /// that might never return. On main the selection waited for that free thread the same way.
    @Test func aTakenBackOpenGivesWayToAFreshOneWhenAThreadFrees() async throws {
        let opens = Opens()
        let (loader, layers) = try Self.loader(layers: 2, opens: opens, deadline: .zero)
        loader.maxOpenThreads = 2
        defer { opens.held.withLock { $0 = [] } }
        Self.want(layers[0], 3)
        loader.pass()
        await Self.passAfterAnswers(loader)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 3))
        opens.held.withLock { $0 = ["1.png", "9.png"] }
        Self.want(layers[1], 9)
        Self.want(layers[0], 1)
        loader.pass()  // 9 and 1 start: both threads taken
        loader.pass()  // both are given up
        Self.want(layers[0], 3)
        loader.pass()
        Self.want(layers[0], 1)
        loader.pass()  // no thread free: 1's stuck open is taken back
        #expect(loader.openThreads == 2)
        #expect(layers[0].mediaStatus.withLock { $0.error } == "1/1 1.png is not answering: the volume is slow or gone")
        opens.held.withLock { _ = $0.remove("9.png") }
        await Self.passAfterAnswers(loader)  // 9 answers: a thread frees, and 1 opens afresh in the same pass
        #expect(loader.openThreads == 2, "no fresh open of 1 started")
        #expect(await waitUntil { opens.started.withLock { $0.filter { $0 == "1.png" }.count } == 2 })
        opens.held.withLock { $0 = [] }
        await Self.passAfterAnswers(loader, 2)
        #expect(Self.take(layers[0]) == MediaKey(folder: 1, file: 1))
    }

    /// Review of B365: the boot disk has no cap of its own; files there are held by the total alone, as before (a
    /// first version capped it at 4 too, so 4 stuck cloud placeholders there locked out the local library).
    @Test func theBootDiskIsHeldOnlyByTheTotal() async throws {
        let opens = Opens()
        opens.held.withLock { $0 = Set((1...9).map { "\($0).png" }) }
        let (loader, layers) = try Self.loader(layers: 9, opens: opens, deadline: .milliseconds(50))
        loader.start()
        defer { loader.stop() }
        defer { opens.held.withLock { $0 = [] } }
        for layer in layers { Self.select(layer, layer.index + 1, loader) }
        #expect(await waitUntil { opens.started.withLock { $0.count } == 8 }, "the boot disk was capped below the total")
        #expect(await waitUntil { layers.contains { layer in layer.mediaStatus.withLock { $0.error?.contains("is waiting") == true } } })
        #expect(opens.started.withLock { $0.count } == 8)
    }

    /// B365: the named root of a file, by its path alone; nil for the boot disk.
    @Test(arguments: [
        ("/Volumes/Show Share/clips/a.mov", "/volumes/show share"), ("/Volumes/Show Share", "/volumes/show share"), ("/volumes/SHOW share/a.mov", "/volumes/show share"),
        ("/Users/op/Library/CloudStorage/OneDrive-Personal/show/a.mov", "/users/op/library/cloudstorage/onedrive-personal"),
        ("/net/nas/show/a.mov", "/net/nas"), ("/Volumes/A/../B/a.mov", "/volumes/a"),
        ("/Users/op/Movies/a.mov", nil), ("/Users/op/Library/CloudStorage", nil), ("/private/tmp/lib/a.mov", nil), ("/Volumes", nil), ("/network/a.mov", nil),
    ] as [(String, String?)])
    func aFilesRootIsItsPathUnderANamedRoot(path: String, volume: String?) {
        #expect(MediaLoader.volume(of: URL(fileURLWithPath: path)) == volume)
    }

    /// B2: the loader answers a layer's scratch request with a scratch set in `pendingScratch`, and the compositor's next
    /// tick adopts it for the playback that asked, which is still the layer's.
    @Test func theLoaderAnswersAScratchRequestAndTheCompositorAdoptsIt() async throws {
        let (loader, layers) = try Self.loader(layers: 1, opens: nil)
        let context = try MetalContext()
        let (compositor, _) = try makeCompositor(context, size: (64, 36))
        compositor.setLayers(layers)
        let playback = LayerPlayback(key: MediaKey(folder: 1, file: 1), still: DecodedFrame(poolIndex: 0))
        layers[0].current = playback
        loader.start()
        defer { loader.stop() }
        layers[0].scratchRequest.withLock { $0 = playback }
        loader.wake.signal()
        #expect(await waitUntil { layers[0].pendingScratch.withLock { $0.map { $0.playback === playback && $0.answer != nil } ?? false } })
        #expect(playback.scratch == nil)
        compositor.tick(target: 3600, drawable: nil)
        #expect(playback.scratch != nil && !playback.scratchLevels.isEmpty, "the compositor did not adopt the scratch set")
        #expect(layers[0].pendingScratch.withLock { $0 == nil }, "the answer was not taken")
    }

    /// B402: the playback was retired between its scratch request and the loader's answer (the loader stops its retired
    /// copy first, then answers), so the answer box held the playback's last reference and the compositor dropped it in
    /// the tick: its deinit and the textures' release ran on the render thread. Now the compositor adopts the answer and
    /// hands the playback back to the loader, which releases it on its own thread.
    @Test func aScratchAnswerForARetiredPlaybackGoesBackToTheLoader() async throws {
        let (loader, layers) = try Self.loader(layers: 1, opens: nil)
        let context = try MetalContext()
        let (compositor, _) = try makeCompositor(context, size: (64, 36))
        compositor.setLayers(layers)
        let current = LayerPlayback(key: MediaKey(folder: 1, file: 2), still: DecodedFrame(poolIndex: 0))
        // the asking playback is referenced by the request and the retired list only: a cut landed before the loader's pass
        let probe = Self.askAndRetire(on: layers[0], then: current)
        loader.start()
        defer { loader.stop() }
        #expect(await waitUntil { layers[0].pendingScratch.withLock { $0.map { $0.playback === probe.value && $0.answer != nil } ?? false } })
        #expect(layers[0].retired.withLock { $0.isEmpty }, "the loader stopped and let go of its retired copy before answering")
        compositor.tick(target: 3600, drawable: nil)
        #expect(layers[0].pendingScratch.withLock { $0 == nil })
        try Self.expectHandedBack(probe, on: layers[0])  // in a call of its own: no strong reference outlives the check
        #expect(current.scratch == nil)
        loader.wake.signal()
        #expect(await waitUntil { probe.value == nil }, "the loader did not release the playback")
    }

    private static func expectHandedBack(_ probe: Weak<LayerPlayback>, on layer: RenderLayer) throws {
        let playback = try #require(probe.value, "the playback was released in the tick, on the render thread")
        #expect(playback.scratch != nil, "the answer's textures belong to the playback, not to the render thread")
        #expect(
            layer.retired.withLock { $0.contains { $0 === playback } } || layer.retireLater.contains { $0 === playback },
            "the retired playback was not handed back to the loader")
    }

    /// A playback that asked for a scratch set and was retired before the answer: only the layer's boxes hold it, so the
    /// loader's pass leaves it to the answer box alone. The weak probe says where it goes.
    private static func askAndRetire(on layer: RenderLayer, then current: LayerPlayback) -> Weak<LayerPlayback> {
        let retired = LayerPlayback(key: MediaKey(folder: 1, file: 1), still: DecodedFrame(poolIndex: 0))
        layer.current = retired
        layer.scratchRequest.withLock { $0 = retired }
        layer.current = current
        layer.retired.withLock { $0.append(retired) }
        return Weak(retired)
    }
}

final class Weak<T: AnyObject>: @unchecked Sendable {
    weak var value: T?
    init(_ value: T) { self.value = value }
}
