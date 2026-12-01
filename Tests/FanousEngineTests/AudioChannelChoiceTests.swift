// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Metal
import Testing

@testable import FanousEngine

/// B399: the compositor's swap gives a layer's next file the audio channel its other playback does not hold. Chosen at
/// load (alternating per movie), a load that was replaced before it was shown skipped a channel and the next file landed
/// on the one the current file still played on. Local and self-hosted runs only (Metal, media).
@Suite(.serialized, .cleansTempFiles) struct AudioChannelChoiceTests {
    /// One layer on a 2 s clip with sound, decoders running so a staged file gets its first frame and is swapped in.
    /// Every playback opens the clip for itself: a source and a reader serve one decode thread at a time.
    final class Rig {
        let compositor: Compositor
        let layer = RenderLayer(index: 0)
        let channels = [LayerAudioChannel(), LayerAudioChannel()]
        let url: URL
        let device: MTLDevice
        private var playbacks: [LayerPlayback] = []
        private let parameters: TripleBuffer<ParameterSnapshotSlot>
        private var ticks = 0
        private var sequence: UInt64 = 0
        var dissolve: Float = 0
        var blend: BlendMode = .normal

        init() async throws {
            let directory = try tempDir("fanous-audio-channel-tests")
            url = directory.appending(path: "clip.mov")
            try await IngestQueueTests.writeSource(to: url, seconds: 2, audio: true)
            let context = try MetalContext()
            device = context.device
            (compositor, parameters) = try makeCompositor(context, size: (64, 36), maxLayers: 1, metrics: MetricsRing(capacity: 4096))
            compositor.skipsIdleWork = true
            layer.wanted.store(MediaKey(folder: 1, file: 1).packed, ordering: .relaxed)
            compositor.setLayers([layer])
            publish()
        }

        /// A loaded movie with sound, as the loader hands it over: reader and the layer's channel pair, no channel yet.
        func playback() async throws -> LayerPlayback {
            let source = try await MovieSource.open(url: url, device: device, poolSize: 4)
            let ring = FrameRing(capacity: 4)
            let decoder = LayerDecoder(source: source, ring: ring, logger: testLogger)
            decoder.audioReader = try await AudioTrackReader.open(url: url)
            decoder.audioChannels = channels
            decoder.start(name: "test.decode")
            let playback = LayerPlayback(key: MediaKey(folder: 1, file: 1), movie: source, decoder: decoder, ring: ring)
            playbacks.append(playback)
            return playback
        }

        func publish() {
            sequence += 1
            let sequence = sequence, dissolve = dissolve, blend = blend
            parameters.write { slot in
                slot.sequence = sequence
                slot.layers[0].intensity = 1
                slot.layers[0].speed = 1  // explicit: the default, 100 %, the only speed with audio
                slot.layers[0].folder = 1
                slot.layers[0].file = 1
                slot.layers[0].dissolve = dissolve
                slot.layers[0].blendMode = blend
                slot.layers[0].audioVolume = 1
            }
        }

        /// Hands `playback` to the compositor as the loader does, and ticks until it is current (its first frame decoded).
        func load(_ playback: LayerPlayback) async throws {
            layer.pending.withLock { $0.set = true; $0.playback = playback }
            tick()  // taken: staged, first frame requested
            let deadline = Date().addingTimeInterval(5)
            while layer.current !== playback, Date() < deadline {
                try await Task.sleep(for: .milliseconds(5))
                tick()
            }
            try #require(layer.current === playback, "the staged file did not get its first frame")
        }

        func tick() {
            compositor.tick(target: 3600 + Double(ticks) / 60, drawable: nil)
            ticks += 1
        }

        /// Fades to no media (the current becomes the outgoing when `dissolve` > 0).
        func fadeToNothing() {
            layer.pending.withLock { $0.set = true; $0.playback = nil }
            tick()
        }

        func stop() { for p in playbacks { p.stop() } }  // every decoder thread, also those of retired playbacks
    }

    /// A 1 s dissolve crossfades the sound in every blend mode: the outgoing file's volume falls with `1 − progress`
    /// while the incoming one's rises. Under Normal the outgoing picture stays at full weight underneath, and its sound
    /// used to follow that weight: full volume for the whole dissolve, then a hard cut at its end.
    @Test(arguments: [BlendMode.normal, .add]) func aDissolveFadesTheOutgoingSound(blend: BlendMode) async throws {
        let rig = try await Rig()
        defer { rig.stop() }
        rig.blend = blend
        rig.publish()
        let a = try await rig.playback()
        try await rig.load(a)
        let channelA = try #require(a.audioChannel)
        rig.dissolve = 1
        rig.publish()
        let b = try await rig.playback()
        try await rig.load(b)
        #expect(rig.layer.outgoing === a)
        let channelB = try #require(b.audioChannel)
        var volumes: [(a: Float, b: Float)] = []
        for _ in 0..<40 {  // 40 of the 60 ticks of the dissolve
            rig.tick()
            volumes.append((channelA.volume, channelB.volume))
        }
        #expect(zip(volumes, volumes.dropFirst()).allSatisfy { $1.a < $0.a && $1.b > $0.b }, "A falls, B rises every tick")
        #expect(volumes.allSatisfy { abs($0.a + $0.b - 1) < 0.001 }, "a crossfade: the two add up to the layer's volume")
        #expect(volumes.last!.a < 0.5, "A at \(volumes.last!.a) two thirds into the dissolve")
    }

    @Test func aReplacedLoadDoesNotPutTheNextFileOnTheCurrentFilesChannel() async throws {
        let rig = try await Rig()
        defer { rig.stop() }
        let a = try await rig.playback()
        try await rig.load(a)
        let channelA = try #require(a.audioChannel)
        #expect(rig.channels.contains { $0 === channelA })
        #expect(a.decoder?.audioEnabled.load(ordering: .relaxed) == true)

        // B is loaded and replaced by C before it is shown. At load time B would have taken the other channel and C the
        // one A plays on; chosen at the swap, C gets the one A does not hold.
        let b = try await rig.playback()
        rig.layer.pending.withLock { $0.set = true; $0.playback = b }
        rig.tick()  // B staged (its frame requested, but we do not wait for it)
        let c = try await rig.playback()
        try await rig.load(c)  // C's take retires B (never shown), C is swapped in: a cut, A retired
        #expect(b.audioChannel == nil)  // never on air: never given a channel
        let channelC = try #require(c.audioChannel)
        #expect(channelC !== channelA)
        #expect(a.decoder?.audioEnabled.load(ordering: .relaxed) == false)

        // A dissolve: C stays on air as the outgoing; D must take the other channel.
        rig.dissolve = 10  // virtual seconds: the swaps below happen while it runs
        rig.publish()
        let d = try await rig.playback()
        try await rig.load(d)
        #expect(rig.layer.outgoing === c)
        let channelD = try #require(d.audioChannel)
        #expect(channelD !== channelC)
        #expect(c.decoder?.audioEnabled.load(ordering: .relaxed) == true && d.decoder?.audioEnabled.load(ordering: .relaxed) == true)

        // E fired while D dissolves in: C is retired, D stays on air as the outgoing; E must not take D's channel, so it
        // gets C's (the one just retired, the only one left).
        let e = try await rig.playback()
        try await rig.load(e)
        #expect(rig.layer.outgoing === d)
        let channelE = try #require(e.audioChannel)
        #expect(channelE !== channelD && channelE === channelC)
        #expect(c.decoder?.audioEnabled.load(ordering: .relaxed) == false)
        rig.tick()  // still active one tick on (prepare set it in the swap's tick)
        #expect(channelE.isActive)
        // The loader's late stop of the retired C must not touch the channel E plays on.
        c.stop()
        #expect(channelE.isActive)
    }

    /// From the review: a fade to no media makes the current the outgoing with no current; a file fired within the fade
    /// must not take the outgoing's channel (the first version chose against the current only).
    @Test func aFileFiredDuringAFadeToNothingAvoidsTheOutgoingsChannel() async throws {
        let rig = try await Rig()
        defer { rig.stop() }
        rig.dissolve = 10  // virtual seconds: B lands well inside the fade, also on a slow machine
        rig.publish()
        let a = try await rig.playback()
        try await rig.load(a)
        let channelA = try #require(a.audioChannel)
        rig.fadeToNothing()
        #expect(rig.layer.current == nil && rig.layer.outgoing === a)
        let b = try await rig.playback()
        try await rig.load(b)
        #expect(rig.layer.outgoing === a)  // still fading
        let channelB = try #require(b.audioChannel)
        #expect(channelB !== channelA)
        #expect(a.decoder?.audioEnabled.load(ordering: .relaxed) == true && b.decoder?.audioEnabled.load(ordering: .relaxed) == true)
    }
}
