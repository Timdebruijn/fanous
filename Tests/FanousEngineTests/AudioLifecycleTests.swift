// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import Foundation
import Synchronization
import Testing

@testable import FanousEngine

/// The output device is opened on demand and closed after the last channel went quiet (no audio hardware involved).
@Suite(.serialized) struct AudioLifecycleTests {
    final class Counts: @unchecked Sendable {
        let starts = Atomic<Int>(0)
        let stops = Atomic<Int>(0)
    }

    static func mixer(counts: Counts, idleStop: Double = 0.5) -> AudioMixer {
        let mixer = AudioMixer(channels: 2)
        mixer.idleStopSeconds = idleStop
        mixer.startHook = { counts.starts.wrappingAdd(1, ordering: .relaxed) }
        mixer.stopHook = { counts.stops.wrappingAdd(1, ordering: .relaxed) }
        return mixer
    }

    @Test func nothingStartsUntilAudioOpensOrAChannelTurnsActive() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        try await Task.sleep(for: .milliseconds(200))
        #expect(!mixer.isRunning && counts.starts.load(ordering: .relaxed) == 0, "constructing a mixer opens no device")

        mixer.channels[0].setState(wantedPTS: 0, active: false, volume: 1, pan: 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!mixer.isRunning, "an inactive channel does not start it")

        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        await waitUntil { mixer.isRunning }
        #expect(mixer.isRunning && counts.starts.load(ordering: .relaxed) == 1, "the first active channel starts it, once")
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        mixer.ensureRunning()
        try await Task.sleep(for: .milliseconds(100))
        #expect(counts.starts.load(ordering: .relaxed) == 1)
        mixer.stop()
    }

    @Test func stopsAfterTheLastChannelWentInactiveAndRestartsOnDemand() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        await waitUntil { mixer.isRunning }
        #expect(mixer.isRunning)
        // still active: never stops
        try await Task.sleep(for: .milliseconds(2300))
        #expect(mixer.isRunning && counts.stops.load(ordering: .relaxed) == 0, "an active channel keeps the device open")
        mixer.channels[0].setState(wantedPTS: 0, active: false, volume: 1, pan: 0)
        await waitUntil { !mixer.isRunning }
        #expect(!mixer.isRunning && counts.stops.load(ordering: .relaxed) == 1, "closed once everything is quiet")
        // playing again opens it again
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        await waitUntil { mixer.isRunning }
        #expect(mixer.isRunning && counts.starts.load(ordering: .relaxed) == 2)
        mixer.stop()
    }

    @Test func showModeKeepsItOpen() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        mixer.keepRunning = { true }
        mixer.ensureRunning()
        await waitUntil { mixer.isRunning }
        try await Task.sleep(for: .milliseconds(2500))
        #expect(mixer.isRunning && counts.stops.load(ordering: .relaxed) == 0, "show mode: never stopped, even with every channel quiet")
        mixer.keepRunning = { false }
        await waitUntil { !mixer.isRunning }
        #expect(!mixer.isRunning, "and it goes once show mode is off")
    }

    /// B4: a chosen output device that is not connected plays nowhere (never the system default), says why once, and the
    /// readiness item names it; choosing the system default again opens the output at once while a channel is active.
    @Test func aChosenDeviceThatIsNotConnectedPlaysNowhere() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        let errors = Atomic<Int>(0)
        mixer.onError = { _ in errors.add(1, ordering: .relaxed) }
        let uid = "fanous-test-no-such-device"
        let troubled1 = mixer.troubled.load(ordering: .relaxed)
        #expect(!troubled1, "nothing failed yet: the next \"audio output opened\" is info")
        mixer.use(device: uid)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.lastError != nil })
        let troubled2 = mixer.troubled.load(ordering: .relaxed)
        #expect(troubled2, "a failed start: the next \"audio output opened\" ends it as a warning (B42)")
        mixer.channels[0].setState(wantedPTS: 0, active: false, volume: 1, pan: 0)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)  // tried again: the same error is not logged twice
        mixer.ensureRunning()
        try await Task.sleep(for: .milliseconds(200))
        #expect(!mixer.isRunning && counts.starts.load(ordering: .relaxed) == 0, "nothing opened, not the default either")
        #expect(mixer.lastError?.contains("not connected") == true && mixer.lastError?.contains(uid) == true)
        #expect(errors.load(ordering: .relaxed) == 1)
        #expect(mixer.deviceUID == uid)

        mixer.use(device: nil)  // the system default: opened at once, a channel is active
        #expect(await waitUntil { mixer.isRunning })
        #expect(counts.starts.load(ordering: .relaxed) == 1 && mixer.lastError == nil)
        mixer.use(device: uid)  // while running: closed, and the missing device plays nowhere
        // one block on the control queue: stop (the count, then `isRunning` false), clear the error, try the missing device
        // (the error). `isRunning` is false before the error is set, so wait for the whole outcome
        #expect(await waitUntil { !mixer.isRunning && mixer.lastError != nil })
        #expect(counts.stops.load(ordering: .relaxed) == 1 && mixer.lastError != nil)
        mixer.stop()
    }

    /// B4 review: a device switch moves the heard time of a playing layer; every channel is told to land on the clock
    /// at its next pull, or a step of 15 ms (inside the ±20 ms window) would stay for the clip.
    /// An `audio.set` that names the same device builds the output again (a replugged device has a new CoreAudio id);
    /// one that does not, leaves it.
    @Test func aDeviceOrOffsetChangeRealignsAndANamedDeviceRebuilds() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        _ = AudioTests.pull(mixer.channels[0], frames: 480, wanted: 0)  // takes the flag the start's offset may have set
        #expect(!mixer.channels[0].realignPending)
        // an offset change realigns on the render thread: `anOffsetChangeBetweenHeardAndThePullsStillLands`
        mixer.use(device: nil)  // unchanged, not named
        mixer.waitForControl()
        #expect(counts.starts.load(ordering: .relaxed) == 1 && counts.stops.load(ordering: .relaxed) == 0 && !mixer.channels[0].realignPending)
        mixer.use(device: nil, rebuild: true)  // `audio.set {device: null}`: built again
        #expect(await waitUntil { counts.starts.load(ordering: .relaxed) == 2 })
        #expect(counts.stops.load(ordering: .relaxed) == 1 && mixer.isRunning && mixer.channels[0].realignPending)
        mixer.stop()
    }

    /// A mixer whose watchdog never fires by itself: the test looks (`look(at:)`) at uptimes of its own, so no real second
    /// has to pass and a loaded Mac cannot add one. `engineRunningHook` stands in for `AVAudioEngine.isRunning`.
    final class Flag: @unchecked Sendable { let running = Atomic<Bool>(true) }

    static func watched(counts: Counts, engine: Flag) -> AudioMixer {
        let mixer = Self.mixer(counts: counts)
        mixer.watchdogInterval = 3600
        mixer.engineRunningHook = { engine.running.load(ordering: .relaxed) }
        return mixer
    }

    static func callback(_ mixer: AudioMixer) {
        var left = [Float](repeating: 0, count: 480), right = [Float](repeating: 0, count: 480)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: LayerAudioChannel.hostNanos()) }
        }
    }

    /// B4 third and fourth review: an open output whose engine stopped by itself is restarted at the watchdog's next
    /// look, whatever the order of CoreAudio's device notice (here first, while the engine still runs: the order that
    /// left a show silent) and the engine's own stop; the restart realigns every channel and says why once.
    @Test func theWatchdogReopensAnOutputThatStopped() async throws {
        let counts = Counts(), engine = Flag()
        let mixer = Self.watched(counts: counts, engine: engine)
        let reasons = Mutex<[String]>([])
        mixer.onRestart = { r in reasons.withLock { $0.append(r) } }
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        _ = AudioTests.pull(mixer.channels[0], frames: 480, wanted: 0)
        let t = ProcessInfo.processInfo.systemUptime
        mixer.devicesChanged()  // the device went; the engine has not noticed yet
        Self.callback(mixer)
        mixer.look(at: t + 1)
        #expect(counts.starts.load(ordering: .relaxed) == 1 && counts.stops.load(ordering: .relaxed) == 0, "running with callbacks: left alone")
        engine.running.store(false, ordering: .relaxed)  // now the engine stops itself
        mixer.look(at: t + 2)
        #expect(counts.starts.load(ordering: .relaxed) == 2 && counts.stops.load(ordering: .relaxed) == 1 && mixer.isRunning)
        #expect(mixer.channels[0].realignPending, "the restart lands every channel on the clock")
        #expect(reasons.withLock { $0 } == ["stopped"])
        let troubled3 = mixer.troubled.load(ordering: .relaxed)
        #expect(troubled3, "a restart: the next \"audio output opened\" is a warning (B42)")
        mixer.stop()
    }

    /// B4 fourth review: a restart whose start fails (a device still reconfiguring after a sample-rate change, which
    /// changes no device list) is tried again by the watchdog while a layer plays, with no device event and no channel
    /// turning active. The failed start used to cancel the watchdog, and the output waited for the next cue that starts
    /// a sound. The watchdog runs on its own timer here (every 50 ms), since what is tested is that it keeps running.
    @Test func aFailedRestartIsTriedAgainByTheWatchdog() async throws {
        struct Reconfiguring: Error {}
        let counts = Counts(), engine = Flag(), attempts = Counts()
        let mixer = Self.mixer(counts: counts)
        mixer.watchdogInterval = 0.05
        mixer.engineRunningHook = { engine.running.load(ordering: .relaxed) }
        mixer.startHook = {
            if attempts.starts.add(1, ordering: .relaxed).newValue == 2 { throw Reconfiguring() }  // the restart's first start
            counts.starts.add(1, ordering: .relaxed)
            engine.running.store(true, ordering: .relaxed)  // a new engine that runs
        }
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        engine.running.store(false, ordering: .relaxed)  // the engine stops itself; the restart's start will throw once
        #expect(await waitUntil(.seconds(3)) { attempts.starts.load(ordering: .relaxed) >= 3 }, "tried again: \(attempts.starts.load(ordering: .relaxed)) attempts")
        #expect(await waitUntil { mixer.isRunning } && counts.starts.load(ordering: .relaxed) == 2)
        mixer.stop()
    }

    /// B4 third and fourth review: an engine that "runs" but whose callbacks stopped is restarted; one that never had a
    /// callback since its start is not judged (a slow first IO callback), and a look less than 0.5 s after the last one
    /// judges no stall (a late watchdog tick followed by an on-time one).
    @Test func aStalledOutputIsRestartedButNotASlowFirstCallbackOrAShortWindow() async throws {
        let counts = Counts(), engine = Flag()
        let mixer = Self.watched(counts: counts, engine: engine)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        let t = ProcessInfo.processInfo.systemUptime
        for k in 1...3 { mixer.look(at: t + Double(k)) }  // no callback yet since this start
        #expect(counts.starts.load(ordering: .relaxed) == 1, "a slow first callback is waited for")
        Self.callback(mixer)  // the first callback
        mixer.look(at: t + 4)
        mixer.look(at: t + 4.05)  // 50 ms later, no callback in between: too short to judge
        #expect(counts.starts.load(ordering: .relaxed) == 1, "a short window is no stall")
        mixer.look(at: t + 5)  // a second without callbacks
        #expect(counts.starts.load(ordering: .relaxed) == 2 && counts.stops.load(ordering: .relaxed) == 1)
        mixer.stop()
        // show mode holds the output with every layer quiet: a device change opens a closed one
        mixer.channels[0].setState(wantedPTS: 0, active: false, volume: 1, pan: 0)
        mixer.keepRunning = { true }
        mixer.devicesChanged()
        #expect(await waitUntil { counts.starts.load(ordering: .relaxed) == 3 })
        mixer.keepRunning = nil
        mixer.stop()
    }

    /// B4 third review: an offset change moves the heard time; the render thread sees the offset `heard` used and
    /// lands every layer on the clock. A setter that ran between `heard` and the pulls (the old realign in the setter
    /// was then taken by a pull still at the old heard time) lost the landing, and 15 ms stayed for the clip.
    @Test func anOffsetChangeBetweenHeardAndThePullsStillLands() {
        let mixer = Self.mixer(counts: Counts())
        let channel = mixer.channels[0]
        let source = RampSource()
        let t: UInt64 = 10_000_000_000
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: t)
        var stamp = AudioTimeStamp()
        stamp.mFlags = .sampleTimeValid  // no host time: `heard` reads the offset and the callback time
        func render(_ heard: UInt64) -> [Float] {
            channel.fill(source, wanted: channel.wantedPTS(atHostNanos: heard))
            var left = [Float](repeating: 0, count: 480), right = [Float](repeating: 0, count: 480)
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: heard) }
            }
            return left
        }
        for k in 0..<20 { _ = mixer.heard(stamp); _ = render(t + UInt64(k) * 10_000_000) }
        _ = mixer.heard(stamp)  // this callback's heard time is taken with the old offset
        mixer.offsetMs = 15  // the setter runs now
        _ = render(t + 200_000_000)  // still the old heard time
        _ = mixer.heard(stamp)  // the next callback takes the new offset: 15 ms earlier
        let next = render(t + 210_000_000 - 15_000_000)
        let after = render(t + 220_000_000 - 15_000_000)
        // landed: the audio is 15 ms ahead of the clock now, so it waits silent for it (720 frames: this whole callback
        // and 240 of the next) instead of playing on 15 ms off
        #expect(next.allSatisfy { $0 == 0 } && after[239] == 0 && after[240] != 0, "\(next[0]), \(after[240])")
    }
}
