// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import CoreAudio
import CoreMIDI
import Foundation
import FanousCore
import Logging
import QuartzCore
import Synchronization

/// The timecode the engine chases (DESIGN.md §15.1): one sample written by the active source, read by
/// the compositor every tick (never blocks) and by the live feed. Frames are extrapolated from the host
/// time of the last decoded frame; after `freewheelSeconds` without frames the clock is lost.
public final class TimecodeClock: @unchecked Sendable {
    public enum State: String, Sendable { case off, locked, freewheel, lost }

    public struct Sample: Sendable, Equatable {
        public var frameCount: Int = 0
        public var rate: TimecodeRate = .fps25
        public var hostTime: Double = 0
        public var state: State = .off
        public var source: String = ""
        /// Frames between the source's updates: LTC decodes every frame, MTC assembles a time every 2 (B65); 0 promises
        /// none (a locate), and the clock stays locked at that position.
        public var updateFrames: Int = 1
        /// False while the source stands still: the clock holds that position, locked, until a running update (it still
        /// ages unless `updateFrames` is 0).
        public var running = true

        public var timecode: Timecode { Timecode(frameCount: max(0, frameCount), rate: rate) }
    }

    private let sample = Mutex<Sample>(Sample())
    nonisolated(unsafe) private var cached = Sample()
    /// Set by Control (`timecode.set`) while the compositor and the feed read it (B273): a Double's bits in an atomic.
    public var freewheelSeconds: Double {
        get { Double(bitPattern: freewheelBits.load(ordering: .relaxed)) }
        set { freewheelBits.store(newValue.bitPattern, ordering: .relaxed) }
    }
    private let freewheelBits = Atomic<UInt64>(2.0.bitPattern)
    /// Every decoded frame, on the thread that updates the clock (LTC: its delivery queue; MTC: its input queue), with
    /// `running` (cue triggers; the engine dispatches onward).
    nonisolated(unsafe) public var onFrame: ((Timecode, Double, Bool) -> Void)?
    public let framesSeen = Atomic<Int>(0)

    public init() {}

    /// Source thread: the time at `hostTime`. LTC passes the frame after the one whose last bit ended then (a still
    /// frame: that frame); MTC passes piece 0's frame + 2 at piece 7, which comes 1.75 frames after piece 0, so MTC reads
    /// a quarter frame ahead. `everyFrames` is the update interval the source promises, which sets the lock window (0:
    /// none). `running: false`: the source stands still and the clock holds `timecode`.
    public func update(_ timecode: Timecode, at hostTime: Double, source: String, everyFrames: Int = 1, running: Bool = true) {
        sample.withLock { s in
            s.frameCount = timecode.frameCount
            s.rate = timecode.rate
            s.hostTime = hostTime
            s.state = .locked
            s.source = source
            s.updateFrames = everyFrames
            s.running = running
        }
        framesSeen.wrappingAdd(1, ordering: .relaxed)
        onFrame?(timecode, hostTime, running)
    }

    public func stop() { sample.withLock { $0 = Sample() } }

    /// The source that fed the clock went at `hostTime` (B409): one held by a locate (no update promised) ages from then
    /// like any stopped clock, to Freewheel and Lost. It is not running, so the age moves only the state, not the
    /// position (`extrapolate`, `frames(at:)`). A running clock ages from its last update as it did.
    public func sourceGone(at hostTime: Double) {
        sample.withLock { s in
            guard s.updateFrames == 0 else { return }
            s.updateFrames = 1
            s.hostTime = hostTime
        }
    }

    /// Compositor thread: the last sample without ever blocking (a contended lock returns the previous read).
    public func read(at now: Double) -> Sample {
        if let latest = sample.withLockIfAvailable({ $0 }) { cached = latest }
        return Self.extrapolate(cached, at: now, freewheel: freewheelSeconds)
    }

    public func current(at now: Double = CACurrentMediaTime()) -> Sample {
        Self.extrapolate(sample.withLock { $0 }, at: now, freewheel: freewheelSeconds)
    }

    /// Locked within 1.5 update intervals of the last decode, freewheeling up to `freewheel` seconds, then lost; a
    /// stopped clock holds its position through all three, and one that promised no update stays locked there.
    static func extrapolate(_ s: Sample, at now: Double, freewheel: Double) -> Sample {
        guard s.state != .off, s.updateFrames > 0 else { return s }
        var out = s
        let age = now - s.hostTime
        let interval = Double(s.updateFrames) / s.rate.exactFrameRate
        out.state = age > freewheel ? .lost : age > interval * 1.5 ? .freewheel : .locked
        let counted = s.running ? min(max(0, age), freewheel) : 0
        out.frameCount = s.frameCount + Int((counted * s.rate.exactFrameRate).rounded(.down))
        return out
    }

    /// Fractional frames at `now` for chasing (sub-frame phase), nil when there is no usable timecode.
    public func frames(at now: Double) -> Double? {
        let s = read(at: now)
        guard s.state == .locked || s.state == .freewheel else { return nil }
        return Double(cached.frameCount) + (cached.running ? max(0, now - cached.hostTime) * cached.rate.exactFrameRate : 0)
    }
}

/// The peak of an audio channel over windows of a tenth of a second (B137): fed by the real-time callback, read by
/// the live document. No allocation and no lock: the last window's peak is one atomic.
struct PeakWindow {
    private let window: Int
    private var peak: Float = 0
    private var count = 0
    init(sampleRate: Double) { window = max(1, Int(sampleRate / 10)) }

    /// The peak (0…1, absolute sample value) of every window that completes in `samples`; the last one is returned.
    mutating func feed(_ samples: UnsafeBufferPointer<Float>) -> Float? {
        var done: Float?
        for sample in samples {
            peak = max(peak, abs(sample))
            count += 1
            if count == window {
                done = peak
                (peak, count) = (0, 0)
            }
        }
        return done
    }

    /// dBFS of a peak, −96 for silence; one decimal.
    static func dBFS(_ peak: Float) -> Double {
        peak > 0 ? max(-96, (20 * log10(Double(peak)) * 10).rounded() / 10) : -96
    }

    /// The level to show: nil before the first window, and once the last window is older than half a second (the
    /// device went or stopped delivering: no callback clears it). `bits` and the host times as the input stores them.
    static func level(bits: UInt32, at: UInt64, now: UInt64, ticksPerSecond: Double) -> Double? {
        guard bits != .max, now >= at, Double(now - at) / ticksPerSecond <= 0.5 else { return nil }
        return dBFS(Float(bitPattern: bits))
    }
}

/// LTC from a CoreAudio input device through an `AVAudioSinkNode` (real-time thread → biphase decoder).
public final class LTCInput: @unchecked Sendable {
    let engine = AVAudioEngine()  // internal for the B280 test
    private let clock: TimecodeClock
    private let logger: Logger
    private let channel: Int
    nonisolated(unsafe) private var decoder: LTCDecoder?
    nonisolated(unsafe) private var sampleBase: Int64 = 0
    nonisolated(unsafe) private var peakWindow: PeakWindow?
    /// B308: frames decoded on the audio thread wait here (a single-producer, single-consumer ring) for `delivery`, a
    /// serial queue that hands them to the clock: the audio thread takes no lock and allocates nothing. Half a second at
    /// 30 fps; a frame that finds the ring full (the queue stalled that long) is dropped.
    static let decodedCapacity = 16
    private let decoded = UnsafeMutablePointer<(timecode: Timecode, hostTime: Double, running: Bool)>.allocate(capacity: decodedCapacity)
    private let written = Atomic<Int>(0)  // audio thread
    private let delivered = Atomic<Int>(0)  // delivery queue
    private let delivering = Atomic<Bool>(true)  // false from `stop`
    /// Frames that found the ring full; the delivery queue logs them, at most once per `dropLogEvery` seconds.
    let framesDropped = Atomic<Int>(0)
    static let dropLogEvery = 10.0
    nonisolated(unsafe) private var dropsLogged = 0  // delivery queue only
    nonisolated(unsafe) private var lastDropLog = -Double.infinity  // delivery queue only
    /// Frames decoded and not yet handed to the clock (tests).
    var undelivered: Int { written.load(ordering: .acquiring) - delivered.load(ordering: .acquiring) }
    let deliveryQueue = DispatchQueue(label: "org.fanous.ltc", qos: .userInteractive)  // internal for a test (B308)
    private let delivery: DispatchSourceUserDataAdd
    /// The last tenth of a second's peak as `Float` bits, `UInt32.max` until the first window, and the host time of
    /// the buffer that completed it (B137).
    private let peakBits = Atomic<UInt32>(.max)
    private let peakAt = Atomic<UInt64>(0)
    /// The LTC channel's level over the last tenth of a second in dBFS; nil before the first window and when no audio
    /// has arrived for half a second.
    public var level: Double? {
        PeakWindow.level(bits: peakBits.load(ordering: .relaxed), at: peakAt.load(ordering: .relaxed), now: mach_absolute_time(), ticksPerSecond: PacedThread.ticksPerSecond)
    }
    /// `stop()` may come while `start()` still waits for the permission answer: the flag, taken with the attach and
    /// the engine start under one lock, keeps a stopped input from opening afterwards. The sink is kept to detach it,
    /// which breaks the input → engine → sink → closure → input cycle.
    private let lifecycle = Mutex<(stopped: Bool, sink: AVAudioSinkNode?, opened: (device: AudioDeviceID?, rate: Double)?)>((false, nil, nil))
    /// Written by `start` on a cooperative thread, read by the feed queue and Control (B273); off the audio thread.
    public private(set) var deviceName: String {
        get { report.withLock { $0.device } }
        set { report.withLock { $0.device = newValue } }
    }
    public private(set) var lastError: String? {
        get { report.withLock { $0.error } }
        set { report.withLock { $0.error = newValue } }
    }
    /// `fellBack`: a named device was missing (or could not be selected) at open, so the default input was taken (B280).
    public private(set) var fellBack: Bool {
        get { report.withLock { $0.fellBack } }
        set { report.withLock { $0.fellBack = newValue } }
    }
    private let report = Mutex<(device: String, error: String?, fellBack: Bool)>(("", nil, false))
    /// The input's device dropped, changed its sample rate, or the default input moved (B280): the engine stopped on
    /// its own, or runs on another device or rate, and the decoder's sample rate may be stale, so the owner opens a
    /// new input. Called on AVFAudio's queue with the input, after `start` opened it and until `stop`.
    private let onConfigurationChange: @Sendable (LTCInput) -> Void
    private var configurationObserver: (any NSObjectProtocol)?
    public var isStopped: Bool { lifecycle.withLock { $0.stopped } }

    public init(clock: TimecodeClock, channel: Int = 0, logger: Logger, onConfigurationChange: @escaping @Sendable (LTCInput) -> Void = { _ in }) {
        self.clock = clock
        self.channel = channel
        self.logger = logger
        self.onConfigurationChange = onConfigurationChange
        decoded.initialize(repeating: (Timecode(frameCount: 0, rate: .fps25), 0, false), count: Self.decodedCapacity)
        delivery = DispatchSource.makeUserDataAddSource(queue: deliveryQueue)
        delivery.setEventHandler { [weak self] in self?.deliver() }
        delivery.activate()
        configurationObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            guard let self, let opened = lifecycle.withLock({ $0.stopped ? nil : $0.opened }) else { return }
            let device = Self.currentDevice(of: engine.inputNode.audioUnit)
            let rate = engine.inputNode.inputFormat(forBus: 0).sampleRate
            guard !Self.isTheSameConfiguration(running: engine.isRunning, device: device, rate: rate, opened: opened) else { return }
            logger.info("LTC input: audio configuration changed; reopening", metadata: ["running": "\(engine.isRunning)", "device": "\(device ?? 0)", "rate": "\(rate)"])
            onConfigurationChange(self)
        }
    }

    /// Selecting a device posts a configuration change of its own a few tenths of a second later (measured, review of
    /// PR #495),
    /// so a running engine on the device and rate it opened with is no change: only a stopped engine (the device
    /// dropped, the default input moved) or another device or rate (the interface was switched) is one.
    static func isTheSameConfiguration(running: Bool, device: AudioDeviceID?, rate: Double, opened: (device: AudioDeviceID?, rate: Double)) -> Bool {
        running && device == opened.device && rate == opened.rate
    }

    /// `start` opened the engine on this device at this rate: configuration changes count from here. Internal for the
    /// B280 test, which cannot open an input (the microphone).
    func noteOpened(device: AudioDeviceID?, rate: Double) {
        lifecycle.withLock { $0.opened = (device, rate) }
    }

    deinit {
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        delivery.cancel()  // a handler in flight holds `self` (so this runs after it); a later one finds it gone
        decoded.deallocate()
    }

    /// Starts on the named input device (nil = the system default). Asks for the microphone permission once.
    /// `afterError`: the input it replaces had failed, so "LTC input running" ends a logged problem and is a warning,
    /// written in show mode too (B42).
    public func start(device name: String?, afterError: Bool = false) async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .audio)
        guard granted else {
            lastError = "microphone permission denied: allow Fanous under Privacy & Security › Microphone"
            logger.warning("LTC input: \(lastError!)")
            return false
        }
        if let name, let id = Self.inputDevice(named: name) {
            var deviceID = id
            let status = AudioUnitSetProperty(
                engine.inputNode.audioUnit!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size))
            if status != noErr { logger.warning("LTC input: cannot select device \(name) (\(status)); using the default input") }
            fellBack = status != noErr
        } else {
            fellBack = name != nil
        }
        let format = engine.inputNode.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            lastError = "no audio input device"
            logger.warning("LTC input: \(lastError!)")
            return false
        }
        // the device the input unit opened: a named one that is missing falls back to the default input (B137)
        let openedDevice = Self.currentDevice(of: engine.inputNode.audioUnit)
        deviceName = openedDevice.flatMap(Self.name(of:)) ?? name ?? "default input"
        let sampleRate = format.sampleRate
        let channel = max(0, min(self.channel, Int(format.channelCount) - 1))
        prepare(sampleRate: sampleRate)
        let sink = AVAudioSinkNode { [self] timestamp, frameCount, audioBufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: audioBufferList))
            guard channel < buffers.count, let data = buffers[channel].mData else { return noErr }
            receive(UnsafeBufferPointer(start: data.assumingMemoryBound(to: Float.self), count: Int(frameCount)), hostTime: timestamp.pointee.mHostTime)
            return noErr
        }
        let started: Result<Bool, any Error> = lifecycle.withLock { state in
            guard !state.stopped else { return .success(false) }
            engine.attach(sink)
            engine.connect(engine.inputNode, to: sink, format: format)
            state.sink = sink
            return Result {
                try engine.start()
                state.opened = (openedDevice, sampleRate)  // under the lock: a change during the open is not lost
                return true
            }
        }
        switch started {
        case .success(false):
            return false  // stopped while it waited for the permission
        case .failure(let error):
            lastError = "audio engine: \(error)"
            logger.error("LTC input failed", metadata: ["error": "\(error)"])
            return false
        case .success(true):
            break
        }
        logger.log(level: afterError ? .warning : .info, "LTC input running", metadata: ["device": "\(deviceName)", "rate": "\(sampleRate)", "channel": "\(channel)"])
        return true
    }

    /// The decoder and level window for a device at `sampleRate`, before the sink runs (internal for the B308 test).
    func prepare(sampleRate: Double) {
        decoder = LTCDecoder(sampleRate: sampleRate, nominalFrameRate: 25)
        peakWindow = PeakWindow(sampleRate: sampleRate)
    }

    /// The real-time callback: one buffer of the LTC channel and the host time of its first sample (internal for the
    /// B308 test). No allocation and no lock: the decoder runs in place on the buffer, and each frame goes into
    /// `decoded` for the delivery queue.
    func receive(_ input: UnsafeBufferPointer<Float>, hostTime: UInt64) {
        let sampleRate = decoder?.sampleRate ?? 1
        if let peak = peakWindow?.feed(input) {
            peakBits.store(peak.bitPattern, ordering: .relaxed)
            peakAt.store(hostTime, ordering: .relaxed)
        }
        let bufferStart = sampleBase
        sampleBase += Int64(input.count)
        let bufferHostTime = Double(hostTime) * (1 / PacedThread.ticksPerSecond)
        var any = false
        decoder?.process(input) { frame in
            // sub-frame phase: the host time at which the frame's last bit ended
            let offset = Double(frame.endSampleIndex - bufferStart) / sampleRate
            let written = written.load(ordering: .relaxed)
            guard written - delivered.load(ordering: .acquiring) < Self.decodedCapacity else {
                framesDropped.wrappingAdd(1, ordering: .relaxed)
                return
            }
            decoded[written % Self.decodedCapacity] = (Self.timeAtEnd(of: frame), bufferHostTime + offset, frame.running)
            self.written.store(written + 1, ordering: .releasing)
            any = true
        }
        // ponytail: waking an idle delivery queue can make one kernel call (a workqueue thread request), no allocation
        // and no lock; a dedicated thread on a semaphore if that ever shows in the audio callback's time
        if any { delivery.add(data: 1) }
    }

    /// Delivery queue: hands the decoded frames to the clock in order. The clock's Mutex and `onFrame`'s hop to the cue
    /// runner (about 2 allocations per frame) happen here, not on the audio thread. Nothing after `stop`.
    private func deliver() {
        logDrops()
        var next = delivered.load(ordering: .relaxed)
        while delivering.load(ordering: .acquiring), next < written.load(ordering: .acquiring) {
            let frame = decoded[next % Self.decodedCapacity]
            next += 1
            delivered.store(next, ordering: .releasing)
            clock.update(frame.timecode, at: frame.hostTime, source: "LTC", running: frame.running)
        }
    }

    /// Delivery queue: the frames dropped since the last line, at most once per `dropLogEvery` unless `now` (`stop`).
    private func logDrops(now: Bool = false) {
        let dropped = framesDropped.load(ordering: .relaxed)
        guard dropped > dropsLogged else { return }
        let time = CACurrentMediaTime()
        guard now || time - lastDropLog >= Self.dropLogEvery else { return }
        logger.warning("LTC frames dropped: the delivery queue fell half a second behind", metadata: ["dropped": "\(dropped - dropsLogged)", "total": "\(dropped)"])
        (dropsLogged, lastDropLog) = (dropped, time)
    }

    /// The time when a decoded frame's last bit has ended: the frame after it (B290). A frame's 80 bits carry its own
    /// address and end with the sync word, so the decoder has the address only as the next frame starts. A still frame
    /// (B291) is followed by itself: it keeps its own address.
    static func timeAtEnd(of frame: LTCFrame) -> Timecode {
        Timecode(frameCount: frame.timecode.frameCount + (frame.running ? 1 : 0), rate: frame.timecode.rate)
    }

    public func stop() {
        lifecycle.withLock { state in
            state.stopped = true
            engine.stop()
            if let sink = state.sink { engine.detach(sink) }
            state.sink = nil
        }
        // the frames still on their way are dropped, so none lands on the clock after its stop
        delivering.store(false, ordering: .releasing)
        deliveryQueue.sync { logDrops(now: true) }  // and the drops not logged yet are
        clock.stop()
    }

    /// The device an input unit is set to (`kAudioOutputUnitProperty_CurrentDevice`).
    static func currentDevice(of unit: AudioUnit?) -> AudioDeviceID? {
        guard let unit else { return nil }
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        return AudioUnitGetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, &size) == noErr && id != 0 ? id : nil
    }

    /// CoreAudio's device list; a listener on it (Engine's host facts) hears devices come and go.
    static let devicesAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    /// The system's default input device; a listener on it (Engine's host facts) hears the default change.
    static let defaultInputAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

    /// One input device for the Inputs screen and the timecode device list (B137).
    public struct Device: Equatable, Sendable {
        public var name: String
        public var channels: Int
        public var isDefault: Bool
    }

    /// Input devices (CoreAudio): name, input channel count, and which one is the system default.
    public static func inputDevices() -> [Device] {
        var defaultAddress = Self.defaultInputAddress
        var defaultID = AudioDeviceID(0)
        var idSize = UInt32(MemoryLayout<AudioDeviceID>.size)
        if AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &defaultAddress, 0, nil, &idSize, &defaultID) != noErr { defaultID = 0 }
        return deviceIDs().compactMap { id in
            let channels = inputChannels(id)
            guard channels > 0, let name = name(of: id) else { return nil }
            return Device(name: name, channels: channels, isDefault: id == defaultID)
        }
    }

    static func inputDevice(named name: String) -> AudioDeviceID? {
        deviceIDs().first { inputChannels($0) > 0 && self.name(of: $0) == name }
    }

    /// Every CoreAudio device; empty when the list cannot be read.
    static func deviceIDs() -> [AudioDeviceID] {
        var address = Self.devicesAddress
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr else { return [] }
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else { return [] }
        return ids
    }

    static func name(of id: AudioDeviceID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyName, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var name: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &name) { AudioObjectGetPropertyData(id, &address, 0, nil, &size, $0) }
        return status == noErr ? name as String? : nil
    }

    /// The device's input channels over all its input streams; 0 for an output-only device.
    static func inputChannels(_ id: AudioDeviceID) -> Int { channels(id, scope: kAudioDevicePropertyScopeInput) }

    /// The device's channels in `scope` (input or output) over all its streams there.
    static func channels(_ id: AudioDeviceID, scope: AudioObjectPropertyScope) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let list = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 8)
        defer { list.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, list) == noErr else { return 0 }
        let buffers = UnsafeMutableAudioBufferListPointer(list.assumingMemoryBound(to: AudioBufferList.self))
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }
}

/// MTC from CoreMIDI (quarter frames and full-frame SysEx) on every source, or one chosen by name, reconnecting when
/// sources come and go (B64, as `MIDIInput` does). Everything after the CoreMIDI callback runs on `queue`: one parse
/// state per source unique id, so two senders never mix their quarter frames, and one source feeds the clock (B292).
public final class MTCInput: @unchecked Sendable {
    public struct Status: Sendable {
        public var connected: [String] = []
        /// Why there is no MTC: no matching source connected, or CoreMIDI refused the client or port.
        public var error: String?
    }

    /// One source's assembly: quarter frames, and the 64-bit SysEx UMPs (two words each) of a full frame.
    struct Parse {
        var decoder = MTCDecoder()
        var sysex: [UInt8] = []
        var pendingSysexWord: UInt32?

        /// One UMP word: type 1 = system message (F1 quarter frame), type 3 = 64-bit SysEx (two words). Returns the
        /// timecode when one is complete: running for quarter frames, stopped for a full-frame locate (B292).
        mutating func feed(_ word: UInt32) -> (timecode: Timecode, running: Bool)? {
            if let first = pendingSysexWord {
                pendingSysexWord = nil
                return sysex(first: first, second: word).map { ($0, false) }
            }
            switch word >> 28 {
            case 1:
                guard (word >> 16) & 0xFF == 0xF1, let timecode = decoder.quarterFrame(UInt8((word >> 8) & 0xFF)) else { return nil }
                // the assembled time is that of piece 0: two frames ago
                return (Timecode(frameCount: timecode.frameCount + 2, rate: timecode.rate), true)
            case 3:
                pendingSysexWord = word
                return nil
            default:
                return nil
            }
        }

        private mutating func sysex(first: UInt32, second: UInt32) -> Timecode? {
            let status = (first >> 20) & 0xF  // 0 complete, 1 start, 2 continue, 3 end
            let count = Int((first >> 16) & 0xF)
            let bytes = [UInt8((first >> 8) & 0xFF), UInt8(first & 0xFF), UInt8(second >> 24), UInt8((second >> 16) & 0xFF), UInt8((second >> 8) & 0xFF), UInt8(second & 0xFF)]
            if status == 0 || status == 1 { sysex = [0xF0] }
            sysex.append(contentsOf: bytes.prefix(count))
            // a full frame is F0 and 8 bytes before its F7: a longer message is not one, dropped as it grows (B292)
            guard sysex.count <= 9 else {
                sysex.removeAll(keepingCapacity: true)
                return nil
            }
            guard status == 0 || status == 3 else { return nil }
            sysex.append(0xF7)
            defer { sysex = [] }
            return MTCDecoder.fullFrame(sysex)
        }
    }

    let queue = DispatchQueue(label: "org.fanous.mtc", qos: .userInteractive)
    private let clock: TimecodeClock
    /// Owns the client, the port, the chosen source and the connected sources by unique id (two identical interfaces
    /// share a name).
    private(set) var listener: MIDISourceListener!
    private var parsers: [MIDIUniqueID: Parse] = [:]
    /// The source whose times the clock takes and the host time of its last one (B292): another takes over only once
    /// this one is unplugged or has been silent for the freewheel time, half a second at least (MIDI jitter stretches
    /// one 80 ms update gap past a 0.1 s freewheel), so two senders never feed the clock in turn.
    private var feeding: (uid: MIDIUniqueID, at: Double)?
    private let logger: Logger
    public let status = Mutex(Status())
    /// The host clock the packets' times are on (B409: when a source went); replaced by a test only.
    var now: @Sendable () -> Double = { CACurrentMediaTime() }

    public init(clock: TimecodeClock, logger: Logger) {
        self.clock = clock
        self.logger = logger
        listener = MIDISourceListener(
            label: "MTC", port: "MTC in", queue: queue, logger: logger,
            receive: { [weak self] words, uid in self?.receive(words, uid: uid) },
            changed: { [weak self] connected, gone in self?.sourcesChanged(connected, gone: gone) },
            failed: { [weak self] error in self?.status.withLock { $0.error = error } })
    }

    public static func sources() -> [String] {
        (0..<MIDIGetNumberOfSources()).compactMap { MIDISourceListener.name(of: MIDIGetSource($0)) }
    }

    /// Connects every source (or the one named), now and on every CoreMIDI setup change. The client is made on the
    /// main thread (see `MIDISourceListener`): at engine start this runs on main, a runtime `timecode.set` on the
    /// control queue.
    public func start(source: String?) {
        queue.sync {
            listener.wanted = source
            status.withLock { $0.error = Self.missing(source) }
        }
        listener.start()
    }

    static func missing(_ wanted: String?) -> String {
        wanted.map { "MTC source \($0) is not connected" } ?? "no MIDI source connected"
    }

    /// On `queue`: the sources now connected. One that went away takes its parse state with it; for the clock an
    /// unplugged source is signal loss like a stopped sender: freewheel, then lost after the freewheel time.
    private func sourcesChanged(_ connected: [MIDIUniqueID: String], gone: Set<MIDIUniqueID>) {
        for uid in gone { parsers[uid] = nil }
        if let uid = feeding?.uid, gone.contains(uid) {
            feeding = nil
            clock.sourceGone(at: now())
        }
        let list = connected.values.sorted()
        let error = list.isEmpty ? Self.missing(listener.wanted) : nil
        status.withLock {
            $0.connected = list
            $0.error = error
        }
    }

    /// On `queue`: UMP words from one source, each with the host time of its packet.
    func receive(_ words: [(word: UInt32, hostTime: Double)], uid: MIDIUniqueID) {
        // still in flight from a source that has just gone, or after stop
        guard listener.names[uid] != nil else { return }
        var parse = parsers[uid] ?? Parse()
        for (word, hostTime) in words {
            guard let (timecode, running) = parse.feed(word) else { continue }
            if let feeding, feeding.uid != uid, hostTime - feeding.at < max(clock.freewheelSeconds, 0.5) { continue }
            if feeding?.uid != uid { logger.info("MTC input: timecode from \(listener.names[uid] ?? "source \(uid)")") }
            feeding = (uid, hostTime)
            clock.update(timecode, at: hostTime, source: "MTC", everyFrames: running ? 2 : 0, running: running)
        }
        parsers[uid] = parse
    }

    public func stop() {
        queue.sync {
            listener.stop()
            parsers = [:]
            feeding = nil
        }
        status.withLock { $0 = Status() }
        clock.stop()
    }
}
