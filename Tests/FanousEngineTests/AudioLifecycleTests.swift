// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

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
        mixer.use(device: uid)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.lastError != nil })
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
        #expect(await waitUntil { !mixer.isRunning })
        #expect(counts.stops.load(ordering: .relaxed) == 1 && mixer.lastError != nil)
        mixer.stop()
    }

    /// B4 review: a device switch or an offset change moves the heard time of a playing layer; every channel is told
    /// to land on the clock at its next pull, or a step of 15 ms (inside the ±20 ms window) would stay for the clip.
    /// An `audio.set` that names the same device builds the output again (a replugged device has a new CoreAudio id);
    /// one that does not, leaves it.
    @Test func aDeviceOrOffsetChangeRealignsAndANamedDeviceRebuilds() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        _ = AudioTests.pull(mixer.channels[0], frames: 480, wanted: 0)  // takes the flag the start's offset may have set
        #expect(!mixer.channels[0].realignPending)
        mixer.offsetMs = 15
        #expect(mixer.channels.allSatisfy { $0.realignPending }, "an offset change realigns every channel")
        _ = AudioTests.pull(mixer.channels[0], frames: 480, wanted: 0.01)
        mixer.offsetMs = 15
        #expect(!mixer.channels[0].realignPending, "the same offset does not")
        mixer.use(device: nil)  // unchanged, not named
        try await Task.sleep(for: .milliseconds(100))
        #expect(counts.starts.load(ordering: .relaxed) == 1 && counts.stops.load(ordering: .relaxed) == 0 && !mixer.channels[0].realignPending)
        mixer.use(device: nil, rebuild: true)  // `audio.set {device: null}`: built again
        #expect(await waitUntil { counts.starts.load(ordering: .relaxed) == 2 })
        #expect(counts.stops.load(ordering: .relaxed) == 1 && mixer.isRunning && mixer.channels[0].realignPending)
        mixer.stop()
    }

    /// B4 second review: an output held open whose AVAudioEngine stopped by itself (its device unplugged while a layer
    /// played) is opened again when CoreAudio's device list changes; before, `ensureRunning` returned at once (the
    /// running flag still set) and, in show mode, nothing restarted it for the rest of the show. A running engine is left
    /// alone, and with nothing running show mode's hold opens it. No device here: `engineRunningHook` stands in for
    /// `AVAudioEngine.isRunning`.
    @Test func aDeviceChangeReopensAnOutputThatStoppedByItself() async throws {
        let counts = Counts()
        let mixer = Self.mixer(counts: counts)
        let engineRunning = Atomic<Bool>(true)
        mixer.engineRunningHook = { engineRunning.load(ordering: .relaxed) }
        mixer.channels[0].setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        #expect(await waitUntil { mixer.isRunning })
        _ = AudioTests.pull(mixer.channels[0], frames: 480, wanted: 0)
        mixer.devicesChanged()  // a device came or went, the engine still runs: nothing
        try await Task.sleep(for: .milliseconds(100))
        #expect(counts.starts.load(ordering: .relaxed) == 1 && counts.stops.load(ordering: .relaxed) == 0)
        engineRunning.store(false, ordering: .relaxed)  // the device went: AVAudioEngine stopped itself
        mixer.devicesChanged()
        #expect(await waitUntil { counts.starts.load(ordering: .relaxed) == 2 })
        #expect(counts.stops.load(ordering: .relaxed) == 1 && mixer.isRunning && mixer.channels[0].realignPending)
        mixer.stop()
        // show mode holds the output with every layer quiet: a device change opens it
        mixer.channels[0].setState(wantedPTS: 0, active: false, volume: 1, pan: 0)
        mixer.keepRunning = { true }
        engineRunning.store(true, ordering: .relaxed)
        mixer.devicesChanged()
        #expect(await waitUntil { counts.starts.load(ordering: .relaxed) == 3 })
        mixer.keepRunning = nil
        mixer.stop()
    }
}
