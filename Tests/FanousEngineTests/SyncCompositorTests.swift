// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import QuartzCore
import Testing

@testable import FanousEngine

/// The Sync channel in the compositor (DESIGN.md §23.2–23.3): slaves set their clock from the table, masters fill the
/// packet slot and the local table.
@Suite(.serialized, .cleansTempFiles)
struct SyncCompositorTests {
    static let own = UUID(uuidString: "40000000-0000-0000-0000-000000000000")!
    static let remote = UUID(uuidString: "30000000-0000-0000-0000-000000000000")!

    /// `sync.count` layers on one 20-frame 10 fps movie, opened but not decoding: the clocks run, nothing is drawn.
    final class Rig {
        let compositor: Compositor
        let layers: [RenderLayer]
        let receiver = SyncReceiver(machine: SyncCompositorTests.own, logger: testLogger)
        let sender = SyncSender(
            machine: SyncCompositorTests.own, settings: SyncSettings(), network: false,
            logger: testLogger)
        let metrics = MetricsRing(capacity: 4096)
        let source: MovieSource
        private let parameters: TripleBuffer<ParameterSnapshotSlot>
        private let directory: URL
        private var ticks = 0
        private var sequence: UInt64 = 0
        /// Written by `publish()`, which fills a whole slot (the triple buffer's slots are not copies of each other).
        var roles: [LayerSync]
        var freezeAll = false
        /// Master speed and every layer's speed, 1 = 100 %.
        var masterSpeed: Float = 1
        var speed: Float = 1
        /// Layer 1's in and out point.
        var inOut: (Float, Float) = (0, 1)
        /// Layer 1's play mode.
        var playMode = PlayMode.loopForward

        init(_ sync: [LayerSync]) async throws {
            directory = try tempDir("fanous-ingest-tests")
            let url = directory.appending(path: "clip.mov")
            try await IngestQueueTests.writeSource(to: url, seconds: 2, audio: false)
            let context = try MetalContext()
            source = try await MovieSource.open(url: url, device: context.device, poolSize: 4)
            roles = sync
            (compositor, parameters) = try makeCompositor(context, size: (64, 36), maxLayers: sync.count, metrics: metrics)
            compositor.skipsIdleWork = true  // nobody watches: clocks only, no GPU work
            layers = sync.indices.map { RenderLayer(index: $0) }
            for layer in layers {
                layer.current = playback()
                layer.wanted.store(MediaKey(folder: 1, file: 1).packed, ordering: .relaxed)
            }
            compositor.setLayers(layers)
            compositor.sync = (receiver, sender)
            publish()
        }

        func playback() -> LayerPlayback {
            let ring = FrameRing(capacity: 4)
            return LayerPlayback(
                key: MediaKey(folder: 1, file: 1), movie: source,
                decoder: LayerDecoder(source: source, ring: ring, logger: testLogger), ring: ring)
        }

        func publish() {
            sequence += 1
            let sequence = sequence
            let roles = roles
            let freezeAll = freezeAll
            let inOut = inOut
            let playMode = playMode
            let masterSpeed = masterSpeed
            let speed = speed
            parameters.write { slot in
                slot.sequence = sequence
                slot.masterControl = freezeAll ? .freezeAll : .normal
                slot.masterSpeed = masterSpeed
                for (i, role) in roles.enumerated() {
                    slot.layers[i].intensity = 1
                    slot.layers[i].speed = speed
                    slot.layers[i].folder = 1
                    slot.layers[i].file = 1
                    slot.layers[i].sync = role
                    slot.layers[i].inPoint = i == 0 ? inOut.0 : 0
                    slot.layers[i].outPoint = i == 0 ? inOut.1 : 1
                    if i == 0 { slot.layers[i].playMode = playMode }
                }
            }
        }

        func tick(_ n: Int = 1) {
            for _ in 0..<n {
                compositor.tick(target: 3600 + Double(ticks) / 60, drawable: nil)
                ticks += 1
            }
        }

        func position(_ layer: Int) -> Double { layers[layer].current!.clock.position }
        func status(_ layer: Int) -> LayerSyncStatus { layers[layer].syncStatus.withLock { $0 } }

        /// A clock from another machine for `group`, received `age` seconds ago (10 fps, by default playing at 1×).
        func inject(
            group: Int, position: Double, age: Double = 0, direction: Int8 = 1, finished: Bool = false, rate: Float = 10, fps: Float = 10,
            range: SyncPacket.Range? = nil
        ) {
            let clock = SyncPacket.Layer(
                group: UInt8(group), layer: 7, mediaKey: 0x0101, fps: fps, position: position, direction: direction,
                finished: finished, rate: rate, range: range)
            receiver.table.withLock {
                $0.offer(clock, from: SyncCompositorTests.remote, at: CACurrentMediaTime() - age)
            }
        }
    }

    /// B276: a display driver stopped while it waited in `nextDrawable()` (up to 1 s, longer than its stop's join) could
    /// tick once more after the next driver took over, with a target about 1 s behind: every playing clock stepped back
    /// 1 s (and a sync master published that) and the next tick stepped forward again. Such a tick is skipped and counted,
    /// and the tick after it advances by one interval.
    @Test func aLateTickWithATargetASecondBehindChangesNoClock() async throws {
        let rig = try await Rig([.off])
        rig.tick(60)
        let position = rig.position(0), ticks = rig.compositor.ticks.load(ordering: .relaxed)
        #expect(abs(position - 10) < 1e-9, "one second of a 10 fps clip: \(position)")
        rig.compositor.tick(target: 3600 + 59.0 / 60 - 1, drawable: nil)  // the last target was 3600 + 59/60
        #expect(rig.position(0) == position, "the clock did not step back: \(rig.position(0))")
        #expect(rig.compositor.ticks.load(ordering: .relaxed) == ticks, "no tick ran")
        #expect(rig.compositor.staleTargets.load(ordering: .relaxed) == 1)
        rig.tick()
        #expect(abs(rig.position(0) - (position + 10.0 / 60)) < 1e-9, "the next tick advances one interval: \(rig.position(0))")
    }

    @Test func aSlaveFollowsItsMasterAndFreewheelsWhenTheEntryGoesStale() async throws {
        let rig = try await Rig([.slave(group: 1)])
        rig.tick()
        #expect(rig.status(0).state == .noMaster, "no entry ever: plays on its own clock")
        #expect(abs(rig.position(0) - 10.0 / 60) < 1e-9, "its own clock advanced")

        rig.inject(group: 1, position: 5)
        rig.tick()
        #expect(rig.status(0).state == .locked)
        #expect(rig.status(0).master?.machine == Self.remote)
        #expect(
            rig.position(0) >= 5 && rig.position(0) < 5.05,
            "set from the entry, extrapolated by its age: \(rig.position(0))")
        rig.inject(group: 1, position: 12)
        rig.tick()
        #expect(rig.position(0) >= 12 && rig.position(0) < 12.05, "follows the next entry: \(rig.position(0))")

        // no new entry: the one there ages past the lock window, the clock runs on at the entry's rate
        rig.inject(group: 1, position: 3, age: 0.5)
        let before = rig.position(0)
        rig.tick()
        #expect(rig.status(0).state == .freewheel)
        #expect(
            abs(rig.position(0) - (before + 10.0 / 60)) < 1e-9, "advanced by rate × dt, not set to the stale position")
        rig.inject(group: 1, position: 3, age: 3)
        rig.tick()
        #expect(rig.status(0).state == .lost)
        rig.inject(group: 1, position: 8)
        rig.tick()
        #expect(rig.status(0).state == .locked)
        #expect(rig.position(0) >= 8 && rig.position(0) < 8.05, "relocked")
    }

    /// B395: the master is retriggered (its entry jumps back 50 ms from where it would be one tick on: a 33 ms jump in
    /// host time, since the rig's ticks are milliseconds apart there, 50 ms in target time; both past 20 ms, inside the
    /// audio's 100 ms resync window). The slave's
    /// clock follows at once, and its audio must reseek to the new clock like the master's own does, not be repeated
    /// 2 ms per callback towards it. The channel is driven from the test (no reader on the decoder): a fill after the
    /// jump asks for a drain, and the next one starts a segment at the new clock.
    @Test func aSlavesAudioReseeksWhenItsMasterJumpsBack() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let channel = LayerAudioChannel()
        rig.layers[0].current!.decoder!.audioChannel = channel
        let source = RampSource()
        rig.inject(group: 1, position: 5)  // 10 fps: 0.5 s
        rig.tick()
        #expect(rig.status(0).state == .locked && channel.isActive)
        channel.fill(source, wanted: 0.5)
        _ = AudioTests.pull(channel, frames: 480, wanted: 0.5)  // lands on the clock, 10 ms heard
        #expect(abs(channel.nextFramePTS - 0.51) < 1e-6)

        rig.inject(group: 1, position: 5 + 10.0 / 60 - 0.5)  // retriggered: where the master would be one tick on, 50 ms back
        rig.tick()
        #expect(rig.status(0).state == .locked && abs(rig.status(0).offsetMs + 50) < 10, "\(rig.status(0).offsetMs)")
        channel.fill(source, wanted: 0.45)  // sees the jump: asks for a drain, reads nothing yet
        #expect(abs(channel.nextFramePTS - 0.51) < 1e-6)
        var out = AudioTests.pull(channel, frames: 480, wanted: 0.45)  // drains, silent
        #expect(out.left.allSatisfy { $0 == 0 } && channel.bufferedFrames == 0)
        channel.fill(source, wanted: 0.45)  // the new segment, from the clock
        #expect(abs(channel.nextFramePTS - 0.45) < 1e-6)
        out = AudioTests.pull(channel, frames: 480, wanted: 0.45)  // lands: 10 ms from 0.45 s heard, no correction
        #expect(abs(channel.nextFramePTS - 0.46) < 1e-6, "480 frames from 0.45 s consumed")
        #expect(channel.statistics.corrections == 0)
    }

    /// B400: a slave whose master runs past the slave file's end (frame 19 of the rig's 20) stands at its last frame;
    /// its audio goes silent there instead of staying active at 1× on a clock that does not move, where the producer
    /// reseeked every 100 ms and repeated the same 100 ms of sound (measured: 9 reseeks a second, the audio heard 92 %
    /// of the time). Back inside the file it plays again.
    @Test func aSlaveHeldAtItsLastFrameIsSilent() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let channel = LayerAudioChannel()
        rig.layers[0].current!.decoder!.audioChannel = channel
        let source = RampSource()
        rig.inject(group: 1, position: 15)
        rig.tick()
        #expect(rig.status(0).state == .locked && channel.isActive)
        channel.fill(source, wanted: 1.5)  // 10 fps: frame 15
        AudioTests.pull(channel, frames: 480, wanted: 1.5)
        #expect(abs(channel.nextFramePTS - 1.51) < 1e-6)
        for position in [25.0, 26, 27] {
            rig.inject(group: 1, position: position)
            rig.tick()
            #expect(rig.position(0) == 19 && rig.status(0).state == .locked && rig.status(0).offsetMs == 0, "\(rig.status(0))")
            #expect(!channel.isActive, "held at frame 19 under a master at \(position)")
        }
        rig.inject(group: 1, position: 2)
        rig.tick()
        #expect(channel.isActive, "back in the file")
        // and the sound lands on the clock again: the ring still holds 1.51 s on, so the producer drains it and reseeks
        channel.fill(source, wanted: 0.2)
        AudioTests.pull(channel, frames: 480, wanted: 0.2)
        channel.fill(source, wanted: 0.2)
        #expect(abs(channel.nextFramePTS - 0.2) < 1e-6, "\(channel.nextFramePTS)")
    }

    /// B320: the compositor computes the layer clock for the tick's target (the tick's nominal presentation time) and
    /// must stamp the audio channel's clock with that target, not with the time of the tick: stamped with now, the
    /// audio heard now was the media at the target, the tick's lead (a canvas period or more) ahead of the picture.
    /// The target is on the clock of `CACurrentMediaTime()`, the channel's host nanoseconds on `CLOCK_UPTIME_RAW`: the
    /// same `mach_absolute_time()` timebase, checked here too. Two ticks at realistic targets, one period apart, the
    /// first one period ahead of now.
    @Test func theAudioClockIsStampedWithTheTicksTarget() async throws {
        let before = LayerAudioChannel.hostNanos()
        let media = CACurrentMediaTime()
        let after = LayerAudioChannel.hostNanos()
        #expect(Double(before) / 1e9 - 1e-6 <= media && media <= Double(after) / 1e9 + 1e-6, "one timebase")
        let rig = try await Rig([.off])
        let channel = LayerAudioChannel()
        rig.layers[0].current!.decoder!.audioChannel = channel
        let playback = rig.layers[0].current!
        let first = CACurrentMediaTime() + 1.0 / 60
        for target in [first, first + 1.0 / 60] {
            rig.compositor.tick(target: target, drawable: nil)
            let pts = playback.clock.position / playback.frameRate
            let stamp = UInt64(target * 1e9)
            let off = (channel.wantedPTS(atHostNanos: stamp) - pts) * 1000
            #expect(abs(off) < 1e-3, "at the target: \(off) ms off")
            let earlier = channel.wantedPTS(atHostNanos: stamp - 10_000_000) - (pts - 0.01)
            #expect(abs(earlier) < 1e-6, "10 ms before the target, 10 ms before its position: \(earlier * 1000) ms off")
        }
    }

    @Test func aMasterLandsInTheSlotAndALocalSlaveFollowsInTheSameTick() async throws {
        let rig = try await Rig([.master(group: 2), .slave(group: 2), .off])
        rig.tick(5)
        let slot = rig.sender.slots.read()
        #expect(slot.packet.machineID == Self.own)
        #expect(slot.packet.tick == UInt32(rig.compositor.ticks.load(ordering: .relaxed)))
        let clock = try #require(slot.packet.layers.first)
        #expect(slot.packet.layers.count == 1, "only the master")
        #expect(
            clock
                == SyncPacket.Layer(
                    group: 2, layer: 1, mediaKey: 0x0101, fps: 10, position: rig.position(0), direction: 1,
                    finished: false, rate: 10, range: SyncPacket.Range(inFrame: 0, outFrame: 19, playMode: 0)))
        #expect(rig.position(1) == rig.position(0), "zero offset inside one machine")
        #expect(rig.status(1).state == .locked)
        #expect(rig.status(1).master?.machine == Self.own)
        #expect(rig.status(0).role == .master(group: 2) && rig.status(0).state == nil)
        #expect(
            rig.receiver.table.withLock { $0.entries[1]?.machine } == Self.own,
            "the local table holds the master for the next tick")
        #expect(abs(rig.position(2) - 5 * 10.0 / 60) < 1e-9, "a layer with Sync off plays on its own")

        // in == out: the master's clock stands, so it sends rate 0
        rig.inOut = (0.5, 0.5)
        rig.publish()
        rig.tick()
        #expect(rig.sender.slots.read().packet.layers.first?.rate == 0)
        // B426: the range as the clock applies it (in and out of 20 frames: 0.25 × 19 and 0.75 × 19, rounded) and the play mode
        rig.inOut = (0.25, 0.75)
        rig.playMode = .bounce
        rig.publish()
        rig.tick()
        #expect(rig.sender.slots.read().packet.layers.first?.range == SyncPacket.Range(inFrame: 5, outFrame: 14, playMode: UInt8(PlayMode.bounce.rawValue)))
    }

    /// B383: a once master sends rate 0 from the tick its clock shows the out frame, before it finishes, so a remote
    /// slave does not extrapolate past an out point it cannot see. Out at frame 10 of 20 (0.5 × 19, rounded); 10 fps on
    /// 60 Hz ticks.
    @Test func aOnceMasterSendsRate0WhileItShowsItsOutFrame() async throws {
        let rig = try await Rig([.master(group: 3)])
        rig.playMode = .onceHold
        rig.inOut = (0, 0.5)
        rig.publish()
        var rates: [(frame: Int, finished: Bool, rate: Float)] = []
        for _ in 0..<80 {
            rig.tick()
            let clock = rig.layers[0].current!.clock
            rates.append((clock.frame(lo: 0, hi: 10), clock.finished, rig.sender.slots.read().packet.layers.first?.rate ?? -1))
        }
        #expect(rates.filter { $0.frame < 10 }.allSatisfy { $0.rate == 10 }, "\(rates)")
        #expect(rates.contains { $0.frame == 10 && !$0.finished }, "the out frame shows before the clock finishes")
        #expect(rates.filter { $0.frame == 10 }.allSatisfy { $0.rate == 0 }, "\(rates)")
    }

    /// A dissolve on a slave: the new file follows the master, the outgoing one keeps its own clock.
    @Test func aSlavesOutgoingPictureKeepsItsOwnClock() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let outgoing = rig.playback()
        rig.layers[0].outgoing = outgoing
        rig.layers[0].dissolveStart = 3600
        rig.layers[0].dissolveDuration = 10
        rig.inject(group: 1, position: 15)
        rig.tick(3)
        #expect(rig.position(0) >= 15, "the current file follows")
        #expect(
            abs(outgoing.clock.position - 3 * 10.0 / 60) < 1e-9, "the outgoing one plays on: \(outgoing.clock.position)"
        )
        #expect(!outgoing.following)
    }

    /// Leaving the group gives the layer its own direction and end back.
    @Test func aSlaveThatStopsFollowingDropsTheMastersDirectionAndEnd() async throws {
        let rig = try await Rig([.slave(group: 1)])
        rig.inject(group: 1, position: 4, direction: -1, finished: true, rate: 0)
        rig.tick()
        #expect(rig.layers[0].current!.clock.direction == -1 && rig.layers[0].current!.clock.finished)
        rig.roles = [.off]
        rig.publish()
        rig.tick()
        let clock = rig.layers[0].current!.clock
        #expect(clock.direction == 1 && !clock.finished)
        #expect(abs(clock.position - (4 + 10.0 / 60)) < 1e-9, "forward on its own loop: \(clock.position)")
    }

    // B373 review: a master that scrubs (rate 0, its position moved from outside) going back: the slave's decoder is asked for
    // that direction once the position is 2.5 frames back, as a scrub of its own would be, and keeps it over a one-frame step
    // forward. Before, the slave asked for the entry's direction, +1: every tick drained its ring and held one picture
    @Test func aSlaveOfAScrubbingMasterFetchesInTheDirectionItMoves() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let decoder = try #require(rig.layers[0].current?.decoder)
        var directions: [Int] = []
        for position in [15.0, 14, 13, 12, 11, 12, 11, 10] {
            rig.inject(group: 1, position: position, rate: 0)
            rig.tick()
            directions.append(decoder.direction.load(ordering: .relaxed))
        }
        #expect(directions == [1, 1, 1, -1, -1, -1, -1, -1], "\(directions)")
        for position in [11.0, 12, 13] {
            rig.inject(group: 1, position: position, rate: 10)  // playing again at its own rate: the entry's direction
            rig.tick()
        }
        #expect(decoder.direction.load(ordering: .relaxed) == 1)
    }

    // B373 review: the turn is measured in the master's frames. A slave whose file runs at twice the master's rate sees a
    // master's dip of 2 frames (±1 of jitter) as 4 of its own; counted in its own frames that turned it on every dip
    @Test func aSlaveAtTwiceTheMastersRateTurnsOnTheMastersFrames() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let decoder = try #require(rig.layers[0].current?.decoder)
        var directions: [Int] = []
        for position in [2.0, 4, 2, 5, 3, 6, 4, 7] {  // a master at 5 fps on the slave's 10 fps file: slave frames twice these
            rig.inject(group: 1, position: position, rate: 0, fps: 5)
            rig.tick()
            directions.append(decoder.direction.load(ordering: .relaxed))
        }
        #expect(directions.allSatisfy { $0 == 1 }, "\(directions)")
        // and from above: a dip of 2.5 master frames (5 of its own, the scaled threshold), in two steps within the ring's
        // reach, turns it on the second
        rig.inject(group: 1, position: 5.5, rate: 0, fps: 5)
        rig.tick()
        #expect(decoder.direction.load(ordering: .relaxed) == 1, "1.5 master frames back")
        rig.inject(group: 1, position: 4.5, rate: 0, fps: 5)
        rig.tick()
        #expect(decoder.direction.load(ordering: .relaxed) == -1, "2.5 master frames back")
    }

    // B373 with B426: a master chasing timecode in a short loop (frames 10…13) wraps 13 → 10 every four ticks; the slave reads
    // the wrap as a seek from the master's range, not as a move back that turns its decoder
    @Test func aSlaveOfAChaseInAShortLoopKeepsFetchingForwardOverTheWrap() async throws {
        let rig = try await Rig([.slave(group: 1)])
        let decoder = try #require(rig.layers[0].current?.decoder)
        let range = SyncPacket.Range(inFrame: 10, outFrame: 13, playMode: UInt8(PlayMode.timecode.rawValue))
        var directions: [Int] = []
        for position in [10.0, 11, 12, 13, 10, 11, 12, 13, 10, 11] {
            rig.inject(group: 1, position: position, rate: 0, range: range)
            rig.tick()
            directions.append(decoder.direction.load(ordering: .relaxed))
        }
        #expect(directions.allSatisfy { $0 == 1 }, "\(directions)")
    }

    /// Freeze-all holds a locked slave like any other layer; the release relocks it.
    @Test func freezeAllHoldsASlave() async throws {
        let rig = try await Rig([.slave(group: 1)])
        rig.inject(group: 1, position: 6)
        rig.tick()
        let held = rig.position(0)
        rig.freezeAll = true
        rig.publish()
        rig.inject(group: 1, position: 9)
        rig.tick(2)
        #expect(rig.position(0) == held, "held while frozen")
        #expect(rig.status(0).state == .locked)
        rig.freezeAll = false
        rig.publish()
        rig.inject(group: 1, position: 11)
        rig.tick()
        #expect(rig.position(0) >= 11 && rig.position(0) < 11.05, "relocked")
    }

    /// Master speed (DESIGN.md §6.3) multiplies every layer's speed: the clock and the rate a master sends.
    @Test func masterSpeedMultipliesEveryLayersSpeed() async throws {
        let rig = try await Rig([.master(group: 1), .off])
        rig.masterSpeed = 0.5
        rig.publish()
        rig.tick()
        #expect(abs(rig.position(1) - 0.5 * 10.0 / 60) < 1e-9, "half speed: \(rig.position(1))")
        #expect(rig.position(0) == rig.position(1), "the master's own clock too")
        #expect(rig.sender.slots.read().packet.layers.first?.rate == 5, "slaves get the scaled rate")

        rig.speed = 2  // multiplied, not replaced: 2 × 0.5 plays at 100 %
        rig.publish()
        var before = rig.position(1)
        rig.tick()
        #expect(abs(rig.position(1) - before - 10.0 / 60) < 1e-9)
        #expect(rig.sender.slots.read().packet.layers.first?.rate == 10)

        rig.masterSpeed = 0
        rig.publish()
        before = rig.position(1)
        rig.tick()
        #expect(rig.position(1) == before, "0 stops every clip")
    }

    /// The compositor's CPU time per idle tick with 32 file layers, Sync off and all masters (printed), and no
    /// allocation on the ticking thread in steady state (§4.6), in an optimised build.
    @Test(.mallocCounter)
    func printMasterSlotCost() async throws {
        try requireMallocCounter()
        for role in [LayerSync.off, .master(group: 1)] {
            let rig = try await Rig(Array(repeating: role, count: SyncPacket.maxLayers))
            rig.tick(120)
            // Counted on this thread only (B89); the process-wide `blocks_in_use` delta is printed for information: in
            // a parallel run other suites allocate and free in the same window. The rule holds for the optimised build:
            // a debug tick allocates for unspecialised generics (see `MallocCounter`), so a debug run prints the count
            // and `scripts/check-mallocs.sh` checks it. One malloc of our own in the window is the canary: a hook that
            // sees nothing reads 0, not 1.
            let canary = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 1)
            defer { canary.deallocate() }
            var before = malloc_statistics_t()
            malloc_zone_statistics(nil, &before)
            let allocations = MallocCounter.count {
                rig.tick(1200)
                canary.pointee = malloc(16)
            }
            var after = malloc_statistics_t()
            malloc_zone_statistics(nil, &after)
            free(canary.pointee)
            let summary = rig.metrics.summary(seconds: 1e9, now: 1e9)
            #if !DEBUG
                #expect(allocations == 1, "\(role): \(allocations - 1) allocations on the ticking thread + the canary")
            #endif
            print(
                String(
                    format: "sync %@ × 32: cpu p50 %.1f µs  p99 %.1f µs  mallocs on the ticking thread %d (+ 1 canary)  "
                        + "process-wide Δ %d blocks",
                    "\(role)", summary.cpuP50 * 1000, summary.cpuP99 * 1000, allocations - 1,
                    Int(after.blocks_in_use) - Int(before.blocks_in_use)))
        }
    }
}
