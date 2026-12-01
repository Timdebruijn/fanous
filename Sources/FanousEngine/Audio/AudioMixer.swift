// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import AudioToolbox
import Foundation
import Synchronization

/// The engine's one audio output (ADR-0019): an `AVAudioEngine` with a single `AVAudioSourceNode` whose
/// real-time render callback mixes every layer's PCM ring (`LayerAudioChannel.pull`).
///
/// `@unchecked Sendable`: `channels` and the atomics are immutable or thread-safe; `engine` is touched by
/// `start` / `stop` on the control side only.
public final class AudioMixer: @unchecked Sendable {
    /// One per layer, preallocated; `channels[i]` belongs to layer `i`.
    public let channels: [LayerAudioChannel]

    private let callbackCount = Atomic<Int>(0)
    /// The offset the last `heard` applied, and the one the last render realigned for. Render thread only.
    nonisolated(unsafe) private var heardOffset: Int64 = 0
    nonisolated(unsafe) private var renderedOffset: Int64 = 0
    /// 5 ms: a heard time this far from where the last buffer ended is a step, not jitter (B445 review).
    static let heardStepNanos: Int64 = 5_000_000
    /// Where the last buffer ends in heard time, when its stamp had a host time; 0: none. Render thread only.
    nonisolated(unsafe) private var heardEnd: UInt64 = 0
    private var engine: AVAudioEngine?
    /// The output device's latency after the buffer's host time (B406), in nanoseconds; set by `start`, 0 until then.
    let outputLatencyNanos = Atomic<UInt64>(0)
    /// `offsetMs` in nanoseconds: positive plays the sound later.
    private let offsetNanos = Atomic<Int64>(0)

    /// The machine's A/V offset (settings.json `audio.offsetMs`, ±200 ms): positive plays the sound later than the
    /// picture (a projector or LED processor that delays the picture), negative earlier (a PA with its own delay).
    public var offsetMs: Double {
        get { Double(offsetNanos.load(ordering: .relaxed)) / 1e6 }
        // a change moves the heard time: the render thread sees it in `heard` and realigns every channel (B4 review)
        set { offsetNanos.store(Int64((min(200, max(-200, newValue.isFinite ? newValue : 0)) * 1e6).rounded()), ordering: .relaxed) }
    }

    /// Plays to the system default output until `use(device:)` names another (B4).
    public init(channels: Int) {
        self.channels = (0..<max(0, channels)).map { _ in LayerAudioChannel() }
        for channel in self.channels { channel.onActivate = { [weak self] in self?.ensureRunning() } }
    }

    deinit { engine?.stop() }

    // MARK: Lifecycle

    /// The engine stops this long after the last channel went inactive (unless `keepRunning` says otherwise).
    nonisolated(unsafe) public var idleStopSeconds = 10.0
    /// Tests: stand-ins for opening and closing the output device.
    nonisolated(unsafe) var startHook: (() throws -> Void)?
    nonisolated(unsafe) var stopHook: (() -> Void)?
    /// True while the output device is held open. Atomic so the compositor-side callback can look without a lock.
    private let runningFlag = Atomic<Bool>(false)
    private let control = DispatchQueue(label: "org.fanous.audio.control", qos: .utility)
    private var watchdog: DispatchSourceTimer?  // control queue only
    private var lastBusy = 0.0  // control queue only (host seconds)
    /// Show mode keeps the device open: no first-sound latency during a show. Read by the watchdog on the control queue
    /// once a second, set from any thread.
    public var keepRunning: (@Sendable () -> Bool)? {
        get { keepRunningBox.withLock { $0 } }
        set { keepRunningBox.withLock { $0 = newValue } }
    }
    private let keepRunningBox = Mutex<(@Sendable () -> Bool)?>(nil)
    /// The engine opened the output device, one second later: its name, the device and stream latency `start` read
    /// (B406), and which time the callbacks read the clocks at (`clockSource`), for the log. Control queue.
    nonisolated(unsafe) public var onOutputLatency: (@Sendable (_ device: String, _ millis: Double, _ clock: String) -> Void)?
    /// Set by the render callback: 1 = it used the buffer's host time, 2 = the stamp had none (callback time).
    private let stampKinds = Atomic<UInt8>(0)
    /// A failed start (no device, wrong configuration, the chosen device not connected): the layers play silent until
    /// the next attempt (a channel turning active). Called once per different error, not for every attempt.
    nonisolated(unsafe) public var onError: (@Sendable (Error) -> Void)?
    /// Set by a failed start or a restart (and by the engine for a device that is not connected); the next "audio output
    /// opened" ends that warning and is a warning itself (B42).
    public let troubled = Atomic<Bool>(false)
    public var isRunning: Bool { runningFlag.load(ordering: .relaxed) }

    /// settings.json `audio.device` (B4): the UID of the output device, nil = the system default.
    private let device = Mutex<String?>(nil)
    /// Why the last start failed; nil after a start that worked (`live.audio.output.error`).
    private let startError = Mutex<String?>(nil)
    public var deviceUID: String? { device.withLock { $0 } }
    public var lastError: String? { startError.withLock { $0 } }

    /// Starts the engine in the background if it is not running (first media with audio opened, a channel turned active).
    /// Never blocks the caller; a running engine makes this one atomic load.
    public func ensureRunning() {
        guard !runningFlag.load(ordering: .relaxed) else { return }
        control.async { [self] in tryStart() }
    }

    /// Control queue.
    private func tryStart() {
        do {
            try startLocked()
            startError.withLock { $0 = nil }
        } catch {
            let text = "\(error)"
            // named, not `$0` inside a `defer`: Swift 6.3 (the CI runner's) rejects that as outside a closure
            let changed = startError.withLock { last in
                let changed = last != text
                last = text
                return changed
            }
            troubled.store(true, ordering: .relaxed)
            if changed { onError?(error) }
        }
    }

    /// Plays to the output device with this UID from now on (nil: the system default). A running engine is stopped and
    /// built again on it at once, a glitch of a few milliseconds, and every channel lands on the clock at its next pull
    /// (the new device's latency moves the heard time); a chosen device that is not connected plays nowhere, not on the
    /// default (DESIGN §12.1: never the Mac's speakers in a venue), and is tried again at the next start. The same UID
    /// does nothing unless `rebuild` (an `audio.set` that names a device: a replugged device has a new CoreAudio id).
    public func use(device uid: String?, rebuild: Bool = false) {
        control.async { [self] in
            let changed = device.withLock { chosen in
                let changed = chosen != uid
                chosen = uid
                return changed
            }
            guard changed || rebuild else { return }
            let reopen = runningFlag.load(ordering: .relaxed) || channels.contains(where: \.isActive)
            if runningFlag.load(ordering: .relaxed) { stopLocked() }
            engine = nil  // a new engine: one whose output was set to a device no longer follows the system default
            startError.withLock { $0 = nil }
            for channel in channels { channel.realign() }
            if reopen { tryStart() }
        }
    }

    /// CoreAudio says the device list changed: an output that is not open (a chosen device missing at its last start,
    /// or one the watchdog closed) is opened now when a layer plays or show mode holds it, not at the next cue. An open
    /// output that died is the watchdog's (`checkIdle`): the HAL's notice and the engine's own stop come in no order.
    public func devicesChanged() {
        control.async { [self] in
            if !runningFlag.load(ordering: .relaxed), channels.contains(where: \.isActive) || keepRunning?() == true { tryStart() }
        }
    }

    /// Tests: stands in for `AVAudioEngine.isRunning` (no device here); with it set the watchdog also watches callbacks.
    nonisolated(unsafe) var engineRunningHook: (() -> Bool)?
    /// Tests: the watchdog's period; a test sets a long one and looks itself (`look(at:)`), so no real second passes.
    nonisolated(unsafe) var watchdogInterval = 1.0
    /// The watchdog restarted an open output that died: "stopped" (its engine stopped by itself) or "stalled" (no render
    /// callback since the last look). At most one call per reason a minute.
    nonisolated(unsafe) public var onRestart: (@Sendable (String) -> Void)?
    // Control queue: the callbacks counted at this start and at the last look, the uptime of that look, the last
    // restart logged.
    private var startCallbacks = 0
    private var watchedCallbacks = 0
    private var lastLook = 0.0
    private var restartLogged: (reason: String, at: Double) = ("", -.infinity)

    /// Tests: waits until everything queued on the control queue so far has run.
    func waitForControl() { control.sync {} }

    /// Tests: one watchdog look now, at uptime `now`.
    func look(at now: Double) { control.sync { checkIdle(now: now) } }

    private func startLocked() throws {
        guard !runningFlag.load(ordering: .relaxed) else { return }
        var deviceID: AudioDeviceID?
        if let uid = device.withLock({ $0 }) {
            guard let id = Self.outputDeviceID(uid: uid) else {
                engine = nil  // it may hold the device that went: built again when it is back
                throw AudioError.outputDeviceMissing(uid)
            }
            deviceID = id
        }
        if let startHook { try startHook() } else { try start(deviceID: deviceID) }
        runningFlag.store(true, ordering: .relaxed)
        let now = ProcessInfo.processInfo.systemUptime
        startCallbacks = callbackCount.load(ordering: .relaxed)
        watchedCallbacks = startCallbacks
        lastLook = now
        lastBusy = now
        if watchdog == nil {  // a restart keeps the one it runs on
            watchdog = DispatchSource.repeating(every: watchdogInterval, on: control) { [weak self] in self?.checkIdle(now: ProcessInfo.processInfo.systemUptime) }
        }
    }

    /// The 1 s watchdog (control queue), at uptime `now`:
    /// - An open output that died is closed, built anew, realigned and opened again, on the chosen device if it is there,
    ///   else on the default: its engine stopped by itself (its device unplugged, the default switched, another sample
    ///   rate: B279), or it had callbacks since this start but none since the last look. A start that never gets a
    ///   callback is not judged stalled: a slow first IO callback (Bluetooth, AirPlay waking up) is no failure, and a
    ///   device that never calls back is not mended by reopening it every second; its "audio output opened" log line
    ///   says "no callback yet". A look less than 0.5 s after the last one judges no stall (a late tick followed by an
    ///   on-time one is a window shorter than one IO buffer).
    /// - A restart whose start failed is tried again at every look while a layer plays or show mode holds the output
    ///   (`onError` logs each distinct error once); with nothing to play the watchdog ends, and the next activation, device
    ///   change or `audio.set` starts again.
    /// - Otherwise the idle stop.
    private func checkIdle(now: Double) {
        let wanted = channels.contains(where: \.isActive) || keepRunning?() == true
        guard runningFlag.load(ordering: .relaxed) else {
            if wanted {
                tryStart()
            } else {
                watchdog?.cancel()
                watchdog = nil
            }
            return
        }
        let watched = engine != nil || engineRunningHook != nil
        let stopped = watched && !(engineRunningHook?() ?? engine?.isRunning ?? true)
        let callbacks = callbackCount.load(ordering: .relaxed)
        var stalled = false
        if now - lastLook >= 0.5 {
            stalled = watched && callbacks != startCallbacks && callbacks == watchedCallbacks
            watchedCallbacks = callbacks
            lastLook = now
        }
        if stopped || stalled {
            let reason = stopped ? "stopped" : "stalled"
            if restartLogged.reason != reason || now - restartLogged.at >= 60 {
                restartLogged = (reason, now)
                troubled.store(true, ordering: .relaxed)
                onRestart?(reason)
            }
            if let stopHook { stopHook() } else { engine?.stop() }
            runningFlag.store(false, ordering: .relaxed)  // the watchdog stays: a failed start is tried again at the next look
            engine = nil  // it may still point at the device that went
            for channel in channels { channel.realign() }
            tryStart()
            return
        }
        if wanted {
            lastBusy = now
        } else if now - lastBusy >= idleStopSeconds {
            stopLocked()
        }
    }

    private func stopLocked() {
        watchdog?.cancel()
        watchdog = nil
        if let stopHook { stopHook() } else { engine?.stop() }
        runningFlag.store(false, ordering: .relaxed)
    }

    /// Counters summed over all channels (`maxDriftMillis` is the worst channel); `callbacks` counts render callbacks.
    public var statistics: AudioStatistics {
        var total = AudioStatistics()
        total.callbacks = UInt64(callbackCount.load(ordering: .relaxed))
        for channel in channels {
            let s = channel.statistics
            total.underruns += s.underruns
            total.corrections += s.corrections
            total.maxDriftMillis = max(total.maxDriftMillis, s.maxDriftMillis)
            total.landings += s.landings
        }
        return total
    }

    public func resetPeakDrift() {
        for channel in channels { channel.resetPeakDrift() }
    }

    // MARK: Engine

    /// Builds the engine on first use (so constructing a mixer never touches audio hardware) and starts it, on the output
    /// device `deviceID` when one is chosen (B4; nil: the system default). Control queue (`startLocked`).
    func start(deviceID: AudioDeviceID?) throws {
        // an engine kept across an idle stop still holds the id the device had then: CoreAudio gives a replugged device
        // a new one, so build again on the id the UID resolves to now
        if let deviceID, let engine, engine.outputNode.auAudioUnit.deviceID != deviceID { self.engine = nil }
        if engine == nil {
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(LayerAudioChannel.sampleRate), channels: 2, interleaved: false) else {
                throw AudioError.converter(kAudioFormatUnsupportedDataFormatError)
            }
            // unowned(unsafe): the engine owns the node owns this block; a strong capture would be a cycle. `deinit`
            // stops the engine, which ends render callbacks, before `self` goes away.
            let node = AVAudioSourceNode(format: format) { [unowned(unsafe) self] _, timestamp, frameCount, audioBufferList in
                let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
                guard buffers.count >= 2, let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                    let right = buffers[1].mData?.assumingMemoryBound(to: Float.self)
                else { return noErr }
                let heard = self.heard(timestamp.pointee)
                self.render(frames: Int(frameCount), left: left, right: right, atHostNanos: heard.nanos, hostTimed: heard.hostTimed)
                return noErr
            }
            let engine = AVAudioEngine()
            // before the graph is connected, so the main mixer takes the device's format
            if let deviceID { try engine.outputNode.auAudioUnit.setDeviceID(deviceID) }
            engine.attach(node)
            // The main mixer feeds the output device. `connect(_:to:format:)` is deprecated since macOS 27, but its
            // successor `connectNode` exists only in the macOS 27 SDK and CI builds with an older one; the floor is 15.
            // ponytail: switch to connectNode when the minimum SDK for building is 27
            engine.connect(node, to: engine.mainMixerNode, format: format)
            self.engine = engine
        }
        // read at every open, before the first callback (whose landing would otherwise keep a lag of the latency):
        // the engine reopens after an idle stop, so a device changed meanwhile is read then
        // ponytail: a route change that leaves the engine running keeps the old latency until the next start; one that
        // stops AVAudioEngine itself (another sample rate or channel count, the device gone) is restarted by the watchdog
        // within about a second, which reads it again (`checkIdle`)
        let latency = engine.map { Self.outputLatency(device: $0.outputNode.auAudioUnit.deviceID) } ?? (0, "")
        outputLatencyNanos.store(latency.nanos, ordering: .relaxed)
        stampKinds.store(0, ordering: .relaxed)
        try engine?.start()
        control.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            self.onOutputLatency?(latency.name, Double(latency.nanos) / 1e6, Self.clockSource(self.stampKinds.load(ordering: .relaxed)))
        }
    }

    /// The output latency of `device` after a render buffer's host time: device latency plus the first output stream's
    /// latency. Not the IO buffer or the safety offset: the buffer's host time already lies that far ahead of the
    /// callback (measured 2026-11-25 on a 512-frame buffer with a 74-frame safety offset: 12.1 ms, which is 512 + 74
    /// frames at 48 kHz). A property the device does not have counts 0.
    static func outputLatency(device: AudioObjectID) -> (nanos: UInt64, name: String) {
        let output = kAudioObjectPropertyScopeOutput, global = kAudioObjectPropertyScopeGlobal
        var deviceFrames: UInt32 = 0, streamFrames: UInt32 = 0, rate: Float64 = 0
        var name: Unmanaged<CFString>?
        _ = read(device, kAudioDevicePropertyLatency, output, into: &deviceFrames)
        _ = read(device, kAudioDevicePropertyNominalSampleRate, global, into: &rate)
        var streams = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: output, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        if AudioObjectGetPropertyDataSize(device, &streams, 0, nil, &size) == noErr, size >= 4 {
            var ids = [AudioStreamID](repeating: 0, count: Int(size) / 4)
            if AudioObjectGetPropertyData(device, &streams, 0, nil, &size, &ids) == noErr {
                _ = read(ids[0], kAudioStreamPropertyLatency, global, into: &streamFrames)
            }
        }
        let named = read(device, kAudioObjectPropertyName, global, into: &name)
        let nanos = latencyNanos(frames: UInt64(deviceFrames) + UInt64(streamFrames), sampleRate: rate)
        return (nanos, named ? (name?.takeRetainedValue() as String?) ?? "" : "")
    }

    /// One output device for the Audio tab (B4): CoreAudio's UID, its name and output channels.
    public struct OutputDevice: Equatable, Sendable {
        public var uid: String
        public var name: String
        public var channels: Int
        public var isDefault: Bool
    }

    /// The system's default output device; a listener on it (Engine's host facts) hears the default change.
    static let defaultOutputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    /// Output devices (CoreAudio): UID, name, output channel count, and which one is the system default.
    public static func outputDevices() -> [OutputDevice] {
        var address = defaultOutputAddress
        var defaultID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &defaultID) != noErr { defaultID = 0 }
        return LTCInput.deviceIDs().compactMap { id in
            let channels = LTCInput.channels(id, scope: kAudioDevicePropertyScopeOutput)
            guard channels > 0, let name = LTCInput.name(of: id), let uid = uid(of: id) else { return nil }
            return OutputDevice(uid: uid, name: name, channels: channels, isDefault: id == defaultID)
        }
    }

    /// The connected output device with this UID.
    static func outputDeviceID(uid: String) -> AudioDeviceID? {
        LTCInput.deviceIDs().first { self.uid(of: $0) == uid && LTCInput.channels($0, scope: kAudioDevicePropertyScopeOutput) > 0 }
    }

    static func uid(of id: AudioDeviceID) -> String? {
        var uid: Unmanaged<CFString>?
        return read(id, kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, into: &uid) ? uid?.takeRetainedValue() as String? : nil
    }

    /// One fixed-size HAL property into `value`; false, `value` untouched, when `object` does not have it.
    private static func read<T>(
        _ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope, into value: inout T
    ) -> Bool {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutableBytes(of: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0.baseAddress!) } == noErr
    }

    /// `frames` at `sampleRate` in nanoseconds; 0 without a rate.
    static func latencyNanos(frames: UInt64, sampleRate: Double) -> UInt64 {
        sampleRate > 0 ? UInt64((Double(frames) / sampleRate * 1e9).rounded()) : 0
    }

    /// The host time (nanoseconds) at which the layer clocks are read for the buffer stamped `stamp`: when its first
    /// frame is heard (its host time plus the output latency; when the stamp carries no host time, now plus the output
    /// latency, short by the IO buffer and safety offset), less the A/V offset (a sound played later is the media of an
    /// earlier time). Real-time safe.
    /// A host time more than 5 s from now (a bogus stamp: 0 would make the lead minus the uptime) counts as none.
    func heard(_ stamp: AudioTimeStamp) -> (nanos: UInt64, hostTimed: Bool) {
        let now = LayerAudioChannel.hostNanos()
        let offset = offsetNanos.load(ordering: .relaxed)
        heardOffset = offset
        let host = AudioConvertHostTimeToNanos(stamp.mHostTime)
        let distance = Int64(bitPattern: host &- now)
        let hostTime = stamp.mFlags.contains(.hostTimeValid) && distance > -5_000_000_000 && distance < 5_000_000_000
        stampKinds.bitwiseOr(hostTime ? 1 : 2, ordering: .relaxed)
        let heard = (hostTime ? host : now) &+ outputLatencyNanos.load(ordering: .relaxed)
        return (UInt64(bitPattern: Int64(bitPattern: heard) &- offset), hostTime)
    }

    /// What `stampKinds` says, for the log.
    static func clockSource(_ kinds: UInt8) -> String {
        switch kinds {
        case 1: "buffer host time"
        case 2: "callback time (the stamps carry no host time)"
        case 3: "buffer host time, callback time for some buffers"
        default: "no callback yet"
        }
    }

    public func stop() { control.sync { stopLocked() } }

    // MARK: Render

    /// The render callback's body (also called directly by tests, which have no audio device). Overwrites
    /// `left` / `right` with the sum of all channels. `now`: the host time the buffer is heard at (`heard`), at which
    /// each channel's clock is read (B406); how far that is ahead of the time of the call goes to each channel's
    /// producer (`outputLeadNanos`), which reads its clock as far ahead. Real-time safe.
    /// ponytail: no limiter; a sum above full scale clips at the device. Add one on the master if programme material needs it.
    func render(
        frames: Int, left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
        atHostNanos now: UInt64, hostTimed: Bool = false
    ) {
        callbackCount.add(1, ordering: .relaxed)
        // the offset `heard` used moved the heard time: every layer lands on the clock (read here, on the render thread,
        // so a change between `heard` and the pulls is not lost)
        if heardOffset != renderedOffset {
            renderedOffset = heardOffset
            for channel in channels { channel.realign() }
        }
        // a heard time that does not follow on from the last buffer (IO cycles missed under load, a rebuilt device) is a
        // step nothing of which is heard: every layer lands on the clock (B445 review). Only on the buffer's own host
        // time: the fallback (callback time) jitters by the scheduling, a few milliseconds
        if hostTimed {
            if heardEnd != 0, Int64(bitPattern: now &- heardEnd).magnitude > UInt64(Self.heardStepNanos) { for channel in channels { channel.realign() } }
            heardEnd = now &+ UInt64(frames) * 1_000_000_000 / UInt64(LayerAudioChannel.sampleRate)
        } else {
            heardEnd = 0
        }
        left.update(repeating: 0, count: frames)
        right.update(repeating: 0, count: frames)
        let lead = Int64(bitPattern: now &- LayerAudioChannel.hostNanos())
        for i in 0..<channels.count {
            let channel = channels[i]
            channel.outputLeadNanos.store(lead, ordering: .relaxed)
            channel.pull(into: left, right: right, frames: frames, wantedPTS: channel.wantedPTS(atHostNanos: now), atHostNanos: now)
        }
    }
}

/// `settings.json` › `audio` (DESIGN.md §12.1, Audio tab): the output device and the A/V offset, read at start and
/// set by `audio.set`.
public struct AudioOutputSettings: Codable, Sendable, Equatable {
    /// The output device's CoreAudio UID; nil (absent or null) = the system default (B4).
    public var device: String?
    /// −200…+200 ms; positive plays the sound later than the picture.
    public var offsetMs = 0.0

    /// Fields that could not be read and kept their default; never written back.
    public private(set) var problems: [String] = []

    enum CodingKeys: String, CodingKey { case device, offsetMs }

    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do {
            let value = try c.decodeIfPresent(String.self, forKey: .device)
            if value?.isEmpty == true { problems.append("device: empty; the system default plays") } else { device = value }
        } catch { problems.append("device: \(error)") }
        do {
            let value = try c.decodeIfPresent(Double.self, forKey: .offsetMs) ?? offsetMs
            if (-200...200).contains(value) { offsetMs = value } else { problems.append("offsetMs: \(value) is outside -200...200") }
        } catch { problems.append("offsetMs: \(error)") }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(device, forKey: .device)
        try c.encode(offsetMs, forKey: .offsetMs)
    }
}
