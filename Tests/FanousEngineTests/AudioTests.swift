// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AVFoundation
import Foundation
import Testing

@testable import FanousEngine

/// Frame source for driving a `LayerAudioChannel` without a reader: left = n, right = -n for source frame n.
final class RampSource {
    var next = 0
    func read(_ destination: UnsafeMutablePointer<Float>, _ count: Int) -> (framesRead: Int, firstFramePTS: Double) {
        let first = next
        for i in 0..<count {
            destination[2 * i] = Float(first + i)
            destination[2 * i + 1] = -Float(first + i)
        }
        next += count
        return (count, Double(first) / 48_000)
    }
    func seek(_ seconds: Double) { next = Int((seconds * 48_000).rounded()) }
}

/// Frame source of a sine, the same on both channels: `sin(2π · frequency · n / 48 000 + phase)` for source frame n.
final class SineSource {
    let frequency: Double
    let phase: Double
    var next = 0
    init(frequency: Double, phase: Double) {
        self.frequency = frequency
        self.phase = phase
    }
    func read(_ destination: UnsafeMutablePointer<Float>, _ count: Int) -> (framesRead: Int, firstFramePTS: Double) {
        let first = next
        for i in 0..<count {
            let value = Float(sin(2 * .pi * frequency * Double(first + i) / 48_000 + phase))
            destination[2 * i] = value
            destination[2 * i + 1] = value
        }
        next += count
        return (count, Double(first) / 48_000)
    }
    func seek(_ seconds: Double) { next = Int((seconds * 48_000).rounded()) }
}

extension LayerAudioChannel {
    /// `fill` with the layer clock given explicitly (the public one extrapolates it with the host clock).
    func fill(_ source: RampSource, wanted: Double) {
        fill(wanted: wanted, read: { source.read($0, $1) }, seek: { source.seek($0) })
    }

    /// `fill` from a reader at an explicit layer clock.
    func fill(from reader: AudioTrackReader, wanted: Double, producer: Int = 0) {
        fill(wanted: wanted, producer: producer, read: { reader.read(into: $0, frameCount: $1) }, seek: { reader.seek(toSeconds: $0) })
    }
}

// every test at most 2 min: the suite writes ProRes and LPCM movies on the hosted runner too (B379), where a stalled
// encoder would otherwise hold the run (MovieWriter waits for the writer without a deadline)
@Suite(.cleansTempFiles, .timeLimit(.minutes(2))) struct AudioTests {
    // MARK: Helpers

    /// 320×180 ProRes 422 HQ at 30 fps, `seconds` long, with the `TestTone` track when `audio` is set.
    static func writeMovie(to url: URL, seconds: Int = 3, audio: Bool = true) async throws {
        try await writePatternMovie(to: url, size: (320, 180), fps: 30, frames: seconds * 30, audio: audio)
    }

    /// An audio-only movie, one second, 16-bit LPCM; channel `c` holds the constant `(c + 1) * 3000`. Mono, stereo or
    /// discrete by count unless `layoutTag` names the layout.
    static func writeConstantAudio(to url: URL, rate: Double, channels: Int, layoutTag: AudioChannelLayoutTag? = nil) async throws {
        try await offPool { try writeConstantAudioBlocking(to: url, rate: rate, channels: channels, layoutTag: layoutTag) }
    }

    private static func writeConstantAudioBlocking(to url: URL, rate: Double, channels: Int, layoutTag: AudioChannelLayoutTag?) throws {
        try? FileManager.default.removeItem(at: url)
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        var description = AudioStreamBasicDescription(
            mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: UInt32(2 * channels), mFramesPerPacket: 1, mBytesPerFrame: UInt32(2 * channels),
            mChannelsPerFrame: UInt32(channels), mBitsPerChannel: 16, mReserved: 0)
        var settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: channels, AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag =
            layoutTag ?? (channels == 1 ? kAudioChannelLayoutTag_Mono : channels == 2 ? kAudioChannelLayoutTag_Stereo : kAudioChannelLayoutTag_DiscreteInOrder | UInt32(channels))
        settings[AVChannelLayoutKey] = Data(bytes: &layout, count: MemoryLayout<AudioChannelLayout>.size)
        var format: CMAudioFormatDescription?
        let status = CMAudioFormatDescriptionCreate(
            allocator: nil, asbd: &description, layoutSize: MemoryLayout<AudioChannelLayout>.size, layout: &layout, magicCookieSize: 0,
            magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        guard status == noErr, let format else { throw MovieWriter.WriterError.failed("format \(status)") }
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings, sourceFormatHint: format)
        writer.add(input)
        guard writer.startWriting() else { throw MovieWriter.WriterError.failed("startWriting") }
        writer.startSession(atSourceTime: .zero)
        let frames = Int(rate)
        let samples = (0..<frames * channels).map { Int16(($0 % channels + 1) * 3000) }
        let block = try samples.withUnsafeBytes { try MovieWriter.blockBuffer(copying: $0) }
        var sample: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: frames, presentationTimeStamp: .zero,
            packetDescriptions: nil, sampleBufferOut: &sample)
        guard let sample, input.append(sample) else { throw MovieWriter.WriterError.failed(writer.error?.localizedDescription ?? "append") }
        input.markAsFinished()
        try writer.finishBlocking()
    }

    /// Sign changes (negative to non-negative or back) of one channel of an interleaved stereo buffer.
    static func crossings(_ interleaved: [Float], channel: Int, frames: Range<Int>) -> Int {
        var count = 0
        for i in frames.dropFirst() where (interleaved[2 * (i - 1) + channel] < 0) != (interleaved[2 * i + channel] < 0) { count += 1 }
        return count
    }

    static func peak(_ interleaved: [Float], channel: Int, frames: Range<Int>) -> Float {
        frames.reduce(0) { max($0, abs(interleaved[2 * $1 + channel])) }
    }

    static func read(_ reader: AudioTrackReader, frames: Int) -> (samples: [Float], framesRead: Int, pts: Double) {
        var samples = [Float](repeating: 0, count: 2 * frames)
        let (n, pts) = samples.withUnsafeMutableBufferPointer { reader.read(into: $0.baseAddress!, frameCount: frames) }
        return (samples, n, pts)
    }

    /// A mixer that never opens the output device: a channel turning active calls `ensureRunning`, which without these
    /// hooks builds a real `AVAudioEngine` whose IO thread then renders this mixer at the same time as the test (and plays
    /// on the Mac's output).
    static func mixer(channels: Int) -> AudioMixer {
        let mixer = AudioMixer(channels: channels)
        mixer.startHook = {}
        mixer.stopHook = {}
        return mixer
    }

    /// Pulls `frames` frames; returns left and right.
    @discardableResult
    static func pull(_ channel: LayerAudioChannel, frames: Int, wanted: Double) -> (left: [Float], right: [Float]) {
        var left = [Float](repeating: 0, count: frames)
        var right = [Float](repeating: 0, count: frames)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                channel.pull(into: l.baseAddress!, right: r.baseAddress!, frames: frames, wantedPTS: wanted)
            }
        }
        return (left, right)
    }

    // MARK: AudioTrackReader

    /// B336: the reader's format check on synthetic descriptions: a rate outside 1 Hz–768 kHz, +infinity and NaN are
    /// refused; every rate that played before reads (below 8 kHz, DXD's 352.8 and 384 kHz). `mSampleRate > 0` took
    /// +infinity (a trap in `chunkFrames`) and any huge finite rate.
    @Test func theReaderRefusesASampleRateOutsideOneHzTo768kHz() {
        func pcm(_ rate: Double) -> AudioStreamBasicDescription {
            AudioStreamBasicDescription(
                mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        }
        for rate in [1.0, 4_000, 7_999, 8_000, 44_100, 48_000, 192_000, 352_800, 384_000, 768_000] { #expect(AudioTrackReader.reads(pcm(rate)), "\(rate)") }
        for rate in [Double.infinity, .nan, 0, 0.5, 768_001, 4_294_967_296] { #expect(!AudioTrackReader.reads(pcm(rate)), "\(rate)") }
    }

    /// B471: the refusals a layer's status shows read plainly: no Double formatting, no padded four-character code.
    @Test func theReaderRefusalsReadPlainly() {
        #expect(AudioError.sampleRate(1_000_000).description == "audio sample rate 1000000 Hz outside 1 Hz–768 kHz")
        #expect(AudioError.sampleRate(0.5).description == "audio sample rate 0.5 Hz outside 1 Hz–768 kHz")
        #expect(AudioError.sampleRate(.nan).description == "invalid audio sample rate")
        #expect(AudioError.sampleRate(.infinity).description == "invalid audio sample rate")
        #expect(AudioError.unsupportedFormat(kAudioFormatMPEG4AAC).description == "unsupported audio format aac")
    }

    @Test func readerSeeksToOneSecondAndFindsTheTestTone() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "tone.mov")
        try await Self.writeMovie(to: url)

        let reader = try await AudioTrackReader.open(url: url)
        #expect(reader.hasAudio)
        #expect(reader.sampleRate == 48_000)
        #expect(reader.channelCount == 2)
        #expect(abs(reader.duration - 3) < 0.02)

        reader.seek(toSeconds: 1.0)
        let first = Self.read(reader, frames: 4800)
        #expect(first.framesRead == 4800)
        #expect(abs(first.pts - 1.0) < 0.001)
        // 1 kHz on the left: 2 crossings per period, 100 periods in 0.1 s. 440 Hz on the right: 88.
        let left = Self.crossings(first.samples, channel: 0, frames: 0..<4800)
        let right = Self.crossings(first.samples, channel: 1, frames: 0..<4800)
        #expect(abs(left - 200) <= 10, "left crossings \(left)")
        #expect(abs(right - 88) <= 5, "right crossings \(right)")
        // The click starts exactly at the whole second: full level for 10 ms, half level after. This pins the seek to the sample.
        #expect(Self.peak(first.samples, channel: 0, frames: 0..<480) > 0.9)
        #expect(Self.peak(first.samples, channel: 1, frames: 0..<480) > 0.9)
        #expect(Self.peak(first.samples, channel: 0, frames: 480..<4800) < 0.55)

        // Reads continue where the last one stopped.
        let second = Self.read(reader, frames: 4800)
        #expect(abs(second.pts - 1.1) < 1e-6)
        #expect(second.framesRead == 4800)
        #expect(Self.peak(second.samples, channel: 0, frames: 0..<4800) < 0.55)
    }

    @Test func readerReturnsFewerFramesAtTheEnd() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "end.mov")
        try await Self.writeMovie(to: url)

        let reader = try await AudioTrackReader.open(url: url)
        reader.seek(toSeconds: 2.9)
        let tail = Self.read(reader, frames: 10_000)
        #expect(tail.framesRead == 4800)  // 0.1 s left of a 3 s track
        #expect(Self.read(reader, frames: 100).framesRead == 0)
        reader.seek(toSeconds: 99)
        #expect(Self.read(reader, frames: 100).framesRead == 0)
        reader.seek(toSeconds: 0)  // and it can start over
        #expect(Self.read(reader, frames: 100).framesRead == 100)
    }

    @Test func movieWithoutAudioHasNoAudio() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "silent.mov")
        try await Self.writeMovie(to: url, seconds: 1, audio: false)

        let reader = try await AudioTrackReader.open(url: url)
        #expect(!reader.hasAudio)
        reader.seek(toSeconds: 0.5)
        #expect(Self.read(reader, frames: 100).framesRead == 0)
    }

    @Test(arguments: [(48_000.0, 1), (48_000.0, 3), (44_100.0, 2)])
    func readerMapsChannelsAndConvertsTheRate(rate: Double, channels: Int) async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "constant.mov")
        try await Self.writeConstantAudio(to: url, rate: rate, channels: channels)

        let reader = try await AudioTrackReader.open(url: url)
        #expect(reader.sampleRate == rate)
        #expect(reader.channelCount == channels)
        reader.seek(toSeconds: 0.25)
        let result = Self.read(reader, frames: 4800)
        #expect(result.framesRead == 4800)
        #expect(abs(result.pts - 0.25) < 0.001)
        // Mono is duplicated, more than two channels keep the first two; a constant survives rate conversion.
        let expectedLeft = Float(3000) / 32768
        let expectedRight = channels == 1 ? expectedLeft : Float(6000) / 32768
        for i in stride(from: 300, to: 4700, by: 97) {  // past the converter's start-up transient
            #expect(abs(result.samples[2 * i] - expectedLeft) < 0.002)
            #expect(abs(result.samples[2 * i + 1] - expectedRight) < 0.002)
        }
    }

    /// B143: a 5.1 file is mixed to stereo by its layout, so the centre is heard in both sides whichever channel carries it
    /// (MPEG order L R C LFE Ls Rs, AAC order C L R Ls Rs LFE); a discrete six-channel file keeps its first two.
    @Test(arguments: [kAudioChannelLayoutTag_MPEG_5_1_A, kAudioChannelLayoutTag_AAC_5_1, kAudioChannelLayoutTag_DiscreteInOrder | 6])
    func readerMixesFiveOneByItsLayout(tag: AudioChannelLayoutTag) async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "five-one.mov")
        try await Self.writeConstantAudio(to: url, rate: 48_000, channels: 6, layoutTag: tag)
        let reader = try await AudioTrackReader.open(url: url)
        #expect(reader.channelCount == 6)
        reader.seek(toSeconds: 0.25)
        let result = Self.read(reader, frames: 4800)
        #expect(result.framesRead == 4800)
        for frame in [2400, 4700] {  // the second converter piece (4096 frames each with a matrix) lands at the right offset
            if tag == kAudioChannelLayoutTag_DiscreteInOrder | 6 {
                let left = result.samples[2 * frame] * 32768, right = result.samples[2 * frame + 1] * 32768
                #expect(abs(left - 3000) < 30 && abs(right - 6000) < 30, "\(frame): \(left) \(right)")
            } else {
                Self.expectFiveOneFold(result.samples, frame: frame, tag: tag)
            }
        }
    }

    /// Stereo frame `frame` of `samples` read from a 5.1 file of constants, (i + 1) × 3000 on channel i in `tag`'s order,
    /// folded whatever Apple's coefficients (L + 0.7071 (C + Ls) on macOS 27): something is added to both sides, and the
    /// sides differ by no more than the surrounds do (Rs − Ls is +3000 in both orders): the centre went to both, each
    /// surround to its own; nothing clips.
    static func expectFiveOneFold(_ samples: [Float], frame: Int, tag: AudioChannelLayoutTag, sourceLocation: SourceLocation = #_sourceLocation) {
        let left = samples[2 * frame] * 32768, right = samples[2 * frame + 1] * 32768
        let order = tag == kAudioChannelLayoutTag_MPEG_5_1_A ? ["L", "R", "C", "LFE", "Ls", "Rs"] : ["C", "L", "R", "Ls", "Rs", "LFE"]
        let value: (String) -> Float = { Float(order.firstIndex(of: $0)! + 1) * 3000 }  // the constant the file holds on that channel
        let addedLeft = left - value("L"), addedRight = right - value("R")
        let surrounds = value("Rs") - value("Ls")
        #expect(
            addedLeft > 0 && addedRight > addedLeft && addedRight - addedLeft <= surrounds + 30 && max(left, right) < 32767,
            "\(frame): \(left) \(right)", sourceLocation: sourceLocation)
    }

    // MARK: LayerAudioChannel

    @Test func panLawIsBalanceWithUnityAtCentre() {
        let center = LayerAudioChannel.panGains(0)
        #expect(center.left == 1 && center.right == 1)
        let left = LayerAudioChannel.panGains(-1)
        #expect(left.left == 1 && left.right == 0)
        let right = LayerAudioChannel.panGains(1)
        #expect(right.left == 0 && right.right == 1)
        let half = LayerAudioChannel.panGains(0.5)
        #expect(half.left == 0.5 && half.right == 1)
        var previous = LayerAudioChannel.panGains(-1)
        for pan in stride(from: Float(-0.875), through: 1, by: 0.125) {
            let g = LayerAudioChannel.panGains(pan)
            #expect(g.left <= previous.left && g.right >= previous.right)
            previous = g
        }
    }

    /// B264: a loop that is no whole number of frames in the 32 bits it is packed in is no loop. A loop end from a huge
    /// frame count over a tiny frame rate trapped `Int(_:)` here, on the compositor thread; one over ~25 h overflowed the packing.
    @Test func unrepresentableLoopIsNoLoop() {
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0, loop: (0, 2))
        #expect(channel.loopBits.load(ordering: .relaxed) == 96_000)
        for loop in [(0, 1e15), (0, .nan), (0, 100_000), (-1, 2)] as [(Double, Double)] {
            channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0, loop: loop)
            #expect(channel.loopBits.load(ordering: .relaxed) == 0, "loop \(loop)")
        }
    }

    @Test func layerClockIsExtrapolatedWithTheHostClock() {
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 5.0, active: true, volume: 1, pan: 0, atHostNanos: 1_000_000_000)
        #expect(abs(channel.wantedPTS(atHostNanos: 1_000_000_000) - 5.0) < 1e-9)
        #expect(abs(channel.wantedPTS(atHostNanos: 1_016_700_000) - 5.0167) < 1e-9)
        // A later tick replaces the whole line: no pairing of a new position with an old time.
        channel.setState(wantedPTS: 7.0, active: true, volume: 1, pan: 0, atHostNanos: 2_000_000_000)
        #expect(abs(channel.wantedPTS(atHostNanos: 2_010_000_000) - 7.01) < 1e-9)
    }

    /// B320 review: the compositor stamps its position with the tick's target, ahead of now, so before the target the
    /// clock reads up to one tick's lead before that position. The producer takes its clock at the stamp: a segment
    /// cued at an in point (1 s) starts there, not before it, and the first pull waits silent until the clock reaches
    /// it (a real target is a tick ahead). `fill(now:)` is what `fill(from:producer:)` calls with the time of the
    /// call; only the reader is a stand-in.
    @Test func theProducerNeverTakesItsClockBeforeTheStamp() {
        let channel = LayerAudioChannel()
        let now = LayerAudioChannel.hostNanos()
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: now + 1_000_000_000)
        let source = RampSource()
        var seeks: [Double] = []
        channel.fill(now: now, read: { source.read($0, $1) }, seek: { seeks.append($0); source.seek($0) })
        #expect(seeks.count == 1 && abs(seeks[0] - 1) < 1e-6, "seeked to \(seeks), not before the in point")
        var out = AudioTests.pull(channel, frames: 480, wanted: 0.99)  // before the target: waits
        #expect(out.left.allSatisfy { $0 == 0 } && abs(channel.nextFramePTS - 1) < 1e-6, "nothing heard, nothing consumed")
        out = AudioTests.pull(channel, frames: 480, wanted: 1)  // at the target: from the in point
        #expect(abs(channel.nextFramePTS - 1.01) < 1e-6)
        #expect(abs(out.left[479] - 48_479) < 1, "the in point's frames: \(out.left[479])")
        #expect(channel.statistics.corrections == 0)
    }

    /// B320 review: the clock at the stamp runs up to one lead (40 ms here, 25 Hz) ahead of the consumer's. Whether
    /// the producer reseeks is judged on the consumer's clock, so neither threshold shrinks by the lead. Ring 0–250 ms,
    /// 200 ms played, a lead of 40 ms, `at` is the clock now (consumer).
    private func reseeks(at consumer: Double, lead: Double = 0.04) -> (seeks: Int, buffered: Int, channel: LayerAudioChannel) {
        let channel = LayerAudioChannel()
        let source = RampSource()
        var seeks = 0
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0, atHostNanos: 1_000_000_000)
        channel.fill(now: 1_000_000_000, read: { source.read($0, $1) }, seek: { seeks += 1; source.seek($0) })
        for k in 0..<20 { AudioTests.pull(channel, frames: 480, wanted: Double(k) * 0.01) }  // head at 0.2 s, tail 0.25 s
        let now: UInt64 = 2_000_000_000
        channel.setState(wantedPTS: consumer + lead, active: true, volume: 1, pan: 0, atHostNanos: now + UInt64(lead * 1e9))
        channel.fill(now: now, read: { source.read($0, $1) }, seek: { seeks += 1; source.seek($0) })
        return (seeks, channel.bufferedFrames, channel)
    }

    @Test func aRingWithAudioLeftBeforeTheTargetIsToppedUpNotReseeked() {
        // 10 ms left on the consumer's clock (0.24 s against the tail's 0.25 s); 30 ms past the tail at the stamp
        let r = reseeks(at: 0.24)
        #expect(r.seeks == 1, "only the first seek")
        #expect(r.buffered == LayerAudioChannel.capacity, "topped up: \(r.buffered)")
    }

    @Test func aHeadLagUnderTheResyncThresholdIsNudgedNotReseeked() {
        // the head (0.2 s) 65 ms behind the consumer's clock, 105 ms behind the clock at the stamp
        let r = reseeks(at: 0.265)
        #expect(r.seeks == 1, "only the first seek")
        let out = AudioTests.pull(r.channel, frames: 480, wanted: 0.265)
        #expect(r.channel.statistics.corrections >= 1 && r.channel.statistics.underruns == 0)
        #expect(out.left.contains { $0 != 0 }, "heard while it is nudged")
    }

    /// B406 with B320: an A/V offset above the output latency makes the lead negative (here −150 ms), so the stamp
    /// (10 ms ahead) is 160 ms ahead of the consumer's clock. The segment starts at the stamp; a fill 10 ms later must
    /// not take that 150 ms for a jump and reseek to the stamp again (which by then has moved on: silent for ever). The
    /// consumer waits silent, nothing consumed, and plays once its clock reaches the first stamp.
    @Test func aNegativeLeadWaitsForTheStampWithoutReseeking() {
        let mixer = Self.mixer(channels: 1)
        let channel = mixer.channels[0]
        let source = RampSource()
        var seeks: [Double] = []
        let t = LayerAudioChannel.hostNanos()
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: t + 10_000_000)
        var left = [Float](repeating: 0, count: 480)
        var right = [Float](repeating: 0, count: 480)
        let before = LayerAudioChannel.hostNanos()
        left.withUnsafeMutableBufferPointer { l in  // a callback reading 150 ms before now publishes the lead
            right.withUnsafeMutableBufferPointer { r in
                mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: before - 150_000_000)
            }
        }
        let after = LayerAudioChannel.hostNanos()
        let lead = channel.outputLeadNanos.load(ordering: .relaxed)
        #expect(lead <= -150_000_000 && lead >= Int64(before) - 150_000_000 - Int64(after), "\(lead)")
        let underruns = channel.statistics.underruns  // the render above, on an empty ring
        var firstHeard: Int?
        for k in 0..<26 {
            let now = t + UInt64(k) * 10_000_000
            // the compositor's tick: the same clock, stamped 10 ms ahead of now each time
            channel.setState(wantedPTS: 1 + Double(k) * 0.01, active: true, volume: 1, pan: 0, atHostNanos: now + 10_000_000)
            channel.fill(now: now, read: { source.read($0, $1) }, seek: { seeks.append($0); source.seek($0) })
            let out = AudioTests.pull(channel, frames: 480, wanted: channel.wantedPTS(atHostNanos: UInt64(Int64(now) + lead)))
            if firstHeard == nil, out.left.contains(where: { $0 != 0 }) { firstHeard = k }
        }
        #expect(seeks.count == 1 && abs(seeks[0] - 1) < 1e-6, "one seek, at the stamp: \(seeks)")
        // heard at the first pull less than one callback before the stamp: k = 16 for a lead of −150 ms
        #expect(firstHeard == Int(-lead / 10_000_000) + 1, "heard once the clock reaches the stamp: \(String(describing: firstHeard))")
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.underruns == underruns, "a landing that waits for the clock is no underrun")
    }

    /// B406 review: with a positive A/V offset (100 ms here: lead 28 − 100 = −72 ms) the picture shows the old clip
    /// until a retrigger's stamp, which the callback reaches about 90 ms later. It plays the old segment on until
    /// then instead of going silent, and the new one lands on the stamp: at most one silent pull at the cut.
    @Test func aRetriggerWithAPositiveOffsetPlaysTheOldSegmentUntilItsStamp() {
        let channel = LayerAudioChannel()
        let source = RampSource()
        let lead: Int64 = -72_000_000
        channel.outputLeadNanos.store(lead, ordering: .relaxed)
        let t: UInt64 = 10_000_000_000
        var silent = 0
        var held: Float = 0
        var last: [Float] = []
        for k in 0..<60 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000  // the tick's target
            let jumped = k == 30
            let position = k < 30 ? 2 + Double(k) * 0.01 : 0.5 + Double(k - 30) * 0.01  // retriggered to 0.5 s at k = 30
            channel.setState(wantedPTS: position, active: true, volume: 1, pan: 0, jumped: jumped, atHostNanos: stamp)
            channel.fill(now: now, read: { source.read($0, $1) }, seek: { source.seek($0) })
            let heard = UInt64(Int64(now) + lead)
            var left = [Float](repeating: 0, count: 480)
            var right = [Float](repeating: 0, count: 480)
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    channel.pull(into: l.baseAddress!, right: r.baseAddress!, frames: 480, wantedPTS: channel.wantedPTS(atHostNanos: heard), atHostNanos: heard)
                }
            }
            if k > 30, k <= 50, left.allSatisfy({ $0 == 0 }) { silent += 1 }
            if k == 33 { held = left[0] }
            last = left
        }
        #expect(silent <= 1, "silent pulls after the retrigger: \(silent)")
        #expect(held > 2 * 48_000, "the hold plays the old clip (after 2 s): \(held)")
        #expect(last[0] > 0.5 * 48_000 && last[0] < 1 * 48_000, "the new clip by the end: \(last[0])")
    }

    /// B472: a cut from file A to file B with an A/V offset (the output latency 28 ms, so the callback reads the clock
    /// `offset − 28` ms behind the picture). The picture shows A until the swap's stamp, so A's channel plays on,
    /// straight, until the callback's clock reaches it, and B starts at its in point there: on another channel (a plain
    /// cut) or on the one A just let go of (a cut during a dissolve, where the outgoing holds the other; one silent
    /// pull while that channel drains). 10 ms pulls, a producer fill before each. On the old code A went silent at
    /// the swap: 0, 1, 4, 8 and 18 silent pulls at 0, 30, 60, 100 and 200 ms (1 at 0 ms on the same channel).
    @Test(arguments: [0, 30, 60, 100, 200], [false, true]) func aCutWithAnOffsetPlaysTheOldFileUntilTheSwapsStamp(offsetMillis: Int, sameChannel: Bool) {
        let channels = [LayerAudioChannel(), LayerAudioChannel()]
        let lead = Int64(28 - offsetMillis) * 1_000_000
        let t: UInt64 = 10_000_000_000
        let a = channels[0], b = sameChannel ? a : channels[1]
        let tokenA = a.handOver()
        var tokenB = 0
        let first = RampSource(), next = RampSource()  // left frame n, right −n
        var silent = 0
        var fromA = 0, fromB = 0, overlap = 0
        for k in 0..<70 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000  // the tick's target
            if k < 30 {
                a.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: 1, pan: sameChannel ? 0 : -1, atHostNanos: stamp)
            } else {
                if k == 30 {
                    a.end(atHostNanos: stamp)  // the swap: A retired (`releaseAudio`), then B handed the channel
                    tokenB = b.handOver()
                }
                b.setState(wantedPTS: 0.5 + Double(k - 30) * 0.01, active: true, volume: 1, pan: sameChannel ? 0 : 1, atHostNanos: stamp)
            }
            a.fill(now: now, producer: tokenA, read: { first.read($0, $1) }, seek: { first.seek($0) })
            if k >= 30 { b.fill(now: now, producer: tokenB, read: { next.read($0, $1) }, seek: { next.seek($0) }) }
            let (left, right) = Self.render(channels, now: now, lead: lead)
            guard k >= 30 else { continue }
            // A's frames are 2 s and later (≥ 96 000), B's from 0.5 s; on two channels A is on the left, B on the right
            let a = left.contains { $0 >= 96_000 }, b = sameChannel ? left.contains { $0 > 0 && $0 < 96_000 } : right.contains { $0 != 0 }
            if !a && !b { silent += 1 }
            if a { fromA += 1 }
            if b { fromB += 1 }
            if a && b { overlap += 1 }
        }
        // the hold: the callback reaches the stamp (cut + 16.7 ms) after offset − 28 + 16.7 ms
        let held = max(0, Int(((Double(offsetMillis) - 11.3) / 10).rounded(.up)))
        #expect(silent <= 1, "silent pulls after the cut: \(silent)")
        #expect(fromA == held, "A heard in \(fromA) pulls after the cut, \(held) wanted")
        #expect(overlap <= 1, "A and B together in \(overlap) pulls: the one in which the callback reaches the stamp")
        #expect(fromB >= 40 - held - 1, "B heard in \(fromB) of 40 pulls")
    }

    /// B472 review: two cuts 40 ms apart at offset 100 ms (A → B on two channels, then B → C on A's). B's segment is
    /// still waiting for its landing (the callback reaches B's stamp only 88.7 ms after the first cut) when B stops, so
    /// nothing of it was heard and its hold must not play it: before the fix the hold played B from its in point at
    /// once, early and over A. Now B stays silent (a segment that never landed is not held), A plays until the first
    /// stamp, C starts at its own.
    @Test func aCutDuringTheNextFilesLandingDoesNotPlayItEarly() {
        let a = LayerAudioChannel(), b = LayerAudioChannel()
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        let tokenA = a.handOver()
        var tokenB = 0, tokenC = 0
        let sa = RampSource(), sb = RampSource(), sc = RampSource()
        var heardA: [Int] = [], heardB: [Int] = [], heardC: [Int] = []
        for k in 0..<70 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000
            if k < 30 { a.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: 1, pan: -1, atHostNanos: stamp) }
            if k == 30 { a.end(atHostNanos: stamp); tokenB = b.handOver() }
            if (30..<34).contains(k) { b.setState(wantedPTS: 0.5 + Double(k - 30) * 0.01, active: true, volume: 1, pan: 1, atHostNanos: stamp) }
            if k == 34 { b.end(atHostNanos: stamp); tokenC = a.handOver() }
            if k >= 34 { a.setState(wantedPTS: 5 + Double(k - 34) * 0.01, active: true, volume: 1, pan: -1, atHostNanos: stamp) }
            a.fill(now: now, producer: k < 34 ? tokenA : tokenC, read: { (k < 34 ? sa : sc).read($0, $1) }, seek: { (k < 34 ? sa : sc).seek($0) })
            if k >= 30 { b.fill(now: now, producer: tokenB, read: { sb.read($0, $1) }, seek: { sb.seek($0) }) }
            let (left, right) = Self.render([a, b], now: now, lead: lead)
            if left.contains(where: { $0 > 0 && $0 < 4 * 48_000 }) { heardA.append(k) }  // A's frames: 2 s to 4 s, left
            if right.contains(where: { $0 != 0 }) { heardB.append(k) }  // B: right only
            if left.contains(where: { $0 >= 5 * 48_000 }) { heardC.append(k) }  // C's frames: from 5 s, left
        }
        #expect(heardB.isEmpty, "B was never heard before it stopped, so it is not held: \(heardB)")
        #expect(heardA.last == 38, "A until the first cut's stamp: \(heardA.suffix(3))")
        #expect(heardC.first == 42 || heardC.first == 43, "C from its own stamp: \(heardC.prefix(3))")
    }

    /// B472 review: a hold that runs the ring dry on a stopped channel (no producer fills it then) is no underrun.
    @Test func aHoldThatRunsDryOnAStoppedChannelIsNoUnderrun() {
        let channel = LayerAudioChannel()
        let source = RampSource()
        let t = LayerAudioChannel.hostNanos()  // `end` clamps its stamp to a second from the real host time
        channel.setState(wantedPTS: 2, active: true, volume: 1, pan: 0, atHostNanos: t)
        channel.fill(now: t, read: { source.read($0, $1) }, seek: { source.seek($0) })
        _ = Self.render([channel], now: t, lead: 0)
        channel.end(atHostNanos: t + 900_000_000)  // held 0.9 s: longer than the 250 ms ring
        for k in 1..<60 { _ = Self.render([channel], now: t + UInt64(k) * 10_000_000, lead: 0) }
        #expect(channel.bufferedFrames == 0 && channel.statistics.underruns == 0, "\(channel.statistics.underruns) underruns while stopped")
    }

    /// B472 review: a pause of 30 ms, shorter than the hold (offset 100 ms), is heard as a 30 ms gap at its time. Before
    /// the fix the hold played straight through it and the sound came back 30 ms ahead of the picture (15 corrections).
    @Test func aPauseShorterThanTheHoldIsHeardAsAGap() {
        let channel = LayerAudioChannel()
        let source = RampSource()
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        var silent: [Int] = []
        for k in 0..<120 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000
            let paused = (30..<33).contains(k)
            let position = k < 30 ? 2 + Double(k) * 0.01 : paused ? 2.30 : 2.30 + Double(k - 33) * 0.01
            channel.setState(wantedPTS: position, active: !paused, volume: 1, pan: 0, atHostNanos: stamp)
            channel.fill(now: now, read: { source.read($0, $1) }, seek: { source.seek($0) })
            let left = Self.render([channel], now: now, lead: lead).left
            if k >= 30, left.allSatisfy({ $0 == 0 }) { silent.append(k) }
            if k == 60 { channel.resetPeakDrift() }
        }
        #expect(silent == [39, 40, 41], "the pause is heard when the callback reaches it: \(silent)")
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 1, "on the clock after it: \(channel.statistics.maxDriftMillis) ms")
    }

    /// B472 + B445 second review (the merged tree): a realign during a hold (an offset or device change, or a step in
    /// the heard time the mixer saw) waits until the hold is over; it used to set `alignNext`, which ends a hold at the
    /// next pull. Offset 100 ms, 10 ms pulls: a stop's hold plays 9 pulls after the stop (it played 3 after a realign),
    /// a retrigger's plays the old clip until its stamp (it lost it 5 pulls early, then 4 silent).
    @Test(arguments: [false, true]) func aRealignDuringAHoldWaitsForItsEnd(retrigger: Bool) {
        let channel = LayerAudioChannel()
        let source = RampSource()
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        var held: [Int] = [], newFrom: Int?
        for k in 0..<60 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000
            if retrigger {
                let position = k < 30 ? 2 + Double(k) * 0.01 : 0.5 + Double(k - 30) * 0.01
                channel.setState(wantedPTS: position, active: true, volume: 1, pan: 0, jumped: k == 30, atHostNanos: stamp)
            } else if k < 30 {
                channel.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: 1, pan: 0, atHostNanos: stamp)
            } else if k == 30 {
                channel.end(atHostNanos: stamp)
            }
            channel.fill(now: now, read: { source.read($0, $1) }, seek: { source.seek($0) })
            if (31...36).contains(k) { channel.realign() }  // inside the hold, every pull
            let left = Self.render([channel], now: now, lead: lead).left
            guard k >= 30 else { continue }
            if left.contains(where: { $0 >= 2 * 48_000 }) { held.append(k) }  // the old clip (from 2 s)
            if newFrom == nil, left.contains(where: { $0 > 0 && $0 < 2 * 48_000 }) { newFrom = k }
        }
        #expect(held == Array(30...38), "the hold, undisturbed: \(held)")
        if retrigger { #expect(newFrom == 40, "the new clip after one silent pull (the drain): \(String(describing: newFrom))") }
    }

    /// The merged tree's `landings` counts steps only: a pause shorter than the hold (offset 100 ms), heard as its own
    /// gap when the hold ends on the playing channel, is no step and not counted.
    @Test func thePauseAfterAHoldIsNoLanding() {
        let channel = LayerAudioChannel()
        let source = RampSource()
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        var silent: [Int] = []
        for k in 0..<80 {
            let now = t + UInt64(k) * 10_000_000
            let paused = (30..<33).contains(k)
            let position = k < 30 ? 2 + Double(k) * 0.01 : paused ? 2.30 : 2.30 + Double(k - 33) * 0.01
            channel.setState(wantedPTS: position, active: !paused, volume: 1, pan: 0, atHostNanos: now + 16_700_000)
            channel.fill(now: now, read: { source.read($0, $1) }, seek: { source.seek($0) })
            if k >= 30, Self.render([channel], now: now, lead: lead).left.allSatisfy({ $0 == 0 }) { silent.append(k) }
            if k < 30 { _ = Self.render([channel], now: now, lead: lead) }
        }
        #expect(silent == [39, 40, 41], "\(silent)")
        #expect(channel.statistics.landings == 0, "\(channel.statistics.landings) landings")
    }

    /// The same with the mixer's own step detection: one callback 6 ms late inside a stop's hold (a step on a host-time
    /// stamp, so the mixer realigns every channel) does not shorten it (4 pulls instead of 9 before the fix).
    @Test func aHeardStepDuringAHoldDoesNotEndIt() {
        let mixer = Self.mixer(channels: 1)
        let channel = mixer.channels[0]
        let source = RampSource()
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        var held: [Int] = []
        for k in 0..<60 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000
            if k < 30 { channel.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: 1, pan: 0, atHostNanos: stamp) }
            if k == 30 { channel.end(atHostNanos: stamp) }
            var heard = UInt64(Int64(now) + lead)
            if k == 33 { heard += 6_000_000 }
            if k < 30 { channel.fill(source, wanted: channel.wantedPTS(atHostNanos: heard)) }
            var left = [Float](repeating: 0, count: 480), right = [Float](repeating: 0, count: 480)
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: heard, hostTimed: true) }
            }
            if k >= 30, left.contains(where: { $0 != 0 }) { held.append(k) }
        }
        #expect(held == Array(30...38), "\(held)")
    }

    /// B472: a dissolve is unchanged: both channels sound during the fade at their weights, and the outgoing, retired
    /// at the fade's end, plays on at its last volume until that tick's stamp (offset 100 ms, lead −72 ms).
    @Test func aDissolveSoundsBothFilesAtTheirWeights() {
        let channels = [LayerAudioChannel(), LayerAudioChannel()]
        let lead: Int64 = -72_000_000
        let t: UInt64 = 10_000_000_000
        let a = channels[0], b = channels[1]
        let tokenA = a.handOver()
        var tokenB = 0
        let first = RampSource(), next = RampSource()
        var lastA: Float = 1
        for k in 0..<90 {
            let now = t + UInt64(k) * 10_000_000
            let stamp = now + 16_700_000
            let weight = Float(min(max(k - 20, 0), 40)) / 40  // B fades in over 400 ms from k = 20
            if k == 20 { tokenB = b.handOver() }
            if k < 60 {
                lastA = 1 - weight
                a.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: lastA, pan: -1, atHostNanos: stamp)  // left only
            } else if k == 60 {
                a.end(atHostNanos: stamp)  // the fade's end
            }
            if k >= 20 { b.setState(wantedPTS: 0.5 + Double(k - 20) * 0.01, active: true, volume: weight, pan: 1, atHostNanos: stamp) }  // right only
            a.fill(now: now, producer: tokenA, read: { first.read($0, $1) }, seek: { first.seek($0) })
            if k >= 20 { b.fill(now: now, producer: tokenB, read: { next.read($0, $1) }, seek: { next.seek($0) }) }
            let (left, right) = Self.render(channels, now: now, lead: lead)
            if k == 40 {  // mid-fade: A at 1/2 on the left, B at 1/2 on the right (the ramps are frame numbers)
                let frameA = a.nextFramePTS * 48_000 - 1, frameB = b.nextFramePTS * 48_000 - 1
                #expect(abs(left[479] - Float(frameA) * 0.5) < 2, "A at half: \(left[479]) for frame \(frameA)")
                #expect(abs(right[479] + Float(frameB) * 0.5) < 2, "B at half: \(right[479]) for frame \(frameB)")
            }
            if k == 61 { #expect(left.contains { $0 != 0 } && left.allSatisfy { abs($0) <= lastA * 4 * 48_000 }, "A plays on at its last volume") }
            if k >= 72 { #expect(left.allSatisfy { $0 == 0 }, "A silent once the callback is past the fade's end") }
            if k >= 30 { #expect(right.contains { $0 != 0 }, "B sounds from the fade on (pull \(k))") }
        }
    }

    /// One 480-frame callback of `channels` mixed, heard at `now + lead`, as `AudioMixer.render` makes it on synthetic
    /// host times (the mixer takes the lead from the real host clock).
    static func render(_ channels: [LayerAudioChannel], now: UInt64, lead: Int64) -> (left: [Float], right: [Float]) {
        let heard = UInt64(Int64(now) + lead)
        var left = [Float](repeating: 0, count: 480), right = [Float](repeating: 0, count: 480)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                for channel in channels {
                    channel.outputLeadNanos.store(lead, ordering: .relaxed)
                    channel.pull(into: l.baseAddress!, right: r.baseAddress!, frames: 480, wantedPTS: channel.wantedPTS(atHostNanos: heard), atHostNanos: heard)
                }
            }
        }
        return (left, right)
    }

    /// One 480-frame pull at the heard time `now + lead`, as the mixer makes it.
    private func pullHeard(_ channel: LayerAudioChannel, now: UInt64, lead: Int64) -> [Float] {
        let heard = UInt64(Int64(now) + lead)
        var left = [Float](repeating: 0, count: 480)
        var right = [Float](repeating: 0, count: 480)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                channel.pull(into: l.baseAddress!, right: r.baseAddress!, frames: 480, wantedPTS: channel.wantedPTS(atHostNanos: heard), atHostNanos: heard)
            }
        }
        return left
    }

    /// B406 review: the first `setState` after a hand-over also turns the channel active; that is one start, so a
    /// first fill that lags a tick still seeks at the in point (0.5 s), not at the next tick's stamp.
    @Test func aHandOverIsOneStartNotTwo() {
        let channel = LayerAudioChannel()
        channel.outputLeadNanos.store(-72_000_000, ordering: .relaxed)
        let token = channel.handOver()
        let t: UInt64 = 10_000_000_000
        channel.setState(wantedPTS: 0.5, active: true, volume: 1, pan: 0, atHostNanos: t + 16_700_000)
        channel.setState(wantedPTS: 0.51, active: true, volume: 1, pan: 0, atHostNanos: t + 26_700_000)  // the next tick
        let source = RampSource()
        var seeks: [Double] = []
        channel.fill(now: t + 10_000_000, producer: token, read: { source.read($0, $1) }, seek: { seeks.append($0); source.seek($0) })
        #expect(seeks.count == 1 && abs(seeks[0] - 0.5) < 1e-4, "at the in point: \(seeks)")
    }

    /// B406 review: a bogus far-future target (100 s) is taken as at most 1 s ahead, so it holds the layer silent for
    /// at most a second, not until the next start.
    @Test func aFarFutureStampCountsAsOneSecond() {
        let channel = LayerAudioChannel()
        let t = LayerAudioChannel.hostNanos()
        channel.setState(wantedPTS: 100, active: true, volume: 1, pan: 0, atHostNanos: t + 100_000_000_000)
        let source = RampSource()
        var seeks: [Double] = []
        channel.fill(now: t, read: { source.read($0, $1) }, seek: { seeks.append($0); source.seek($0) })
        #expect(seeks.count == 1 && seeks[0] >= 1 && seeks[0] < 1.5, "the clock 1 s from now, not at 100 s: \(seeks)")
    }

    /// B406 review: a cue swap (a hand-over and a retrigger in one tick) with a positive offset. The old file's segment
    /// is never heard again, so its drain does not wait for the retrigger's stamp: the new producer seeks at once, at
    /// the in point, and the consumer waits silent for it (no underruns for the wait).
    @Test func aCueSwapDrainsTheHandedOverSegmentAtOnce() {
        let channel = LayerAudioChannel()
        let lead: Int64 = -72_000_000
        channel.outputLeadNanos.store(lead, ordering: .relaxed)
        let t: UInt64 = 10_000_000_000
        let a = channel.handOver()
        let first = RampSource()
        for k in 0..<20 {
            let now = t + UInt64(k) * 10_000_000
            channel.setState(wantedPTS: 2 + Double(k) * 0.01, active: true, volume: 1, pan: 0, atHostNanos: now + 16_700_000)
            channel.fill(now: now, producer: a, read: { first.read($0, $1) }, seek: { first.seek($0) })
            _ = pullHeard(channel, now: now, lead: lead)
        }
        let b = channel.handOver()
        let next = RampSource()
        var seeks: [Double] = []
        let underruns = channel.statistics.underruns
        var heard = false
        for k in 20..<45 {
            let now = t + UInt64(k) * 10_000_000
            channel.setState(
                wantedPTS: 0.5 + Double(k - 20) * 0.01, active: true, volume: 1, pan: 0, jumped: k == 20, atHostNanos: now + 16_700_000)
            channel.fill(now: now, producer: b, read: { next.read($0, $1) }, seek: { seeks.append($0); next.seek($0) })
            if pullHeard(channel, now: now, lead: lead).contains(where: { $0 != 0 }) { heard = true }
        }
        #expect(seeks.first.map { abs($0 - 0.5) < 1e-4 } == true, "the new file from its in point: \(seeks)")
        #expect(channel.statistics.underruns - underruns <= 2, "\(channel.statistics.underruns - underruns) underruns")
        #expect(heard)
    }

    @Test func inactiveChannelIsSilentAndConsumesNothing() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)

        channel.setState(wantedPTS: 0, active: false, volume: 1, pan: -1)
        let out = Self.pull(channel, frames: 480, wanted: 0)
        #expect(out.left.allSatisfy { $0 == 0 } && out.right.allSatisfy { $0 == 0 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        #expect(channel.statistics.callbacks == 0)

        // Back on: the same audio comes out, scaled by volume (pan -1 is all left), added to what is in the buffer.
        channel.setState(wantedPTS: 0, active: true, volume: 0.5, pan: -1)
        Self.pull(channel, frames: 480, wanted: 0)  // the first pull ramps the gain from 0
        let steady = Self.pull(channel, frames: 480, wanted: 480.0 / 48_000)
        #expect(steady.left[0] == 480 * 0.5 && steady.left[479] == 959 * 0.5)
        #expect(steady.right.allSatisfy { abs($0) < 1e-6 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - 960)
    }

    /// A lag of 30 ms during playback (a stall) is nudged out 3 frames per 480-frame pull (B445) until the audio is on
    /// the clock: 480 corrections, 4.8 s. The old code stopped at the window's edge (B394); before B445 it took 96
    /// frames a pull, 15 corrections.
    @Test func dropsFramesWhenAudioIsBehindAndConvergesToTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        channel.fill(source, wanted: 0)  // ring: source frames 0 ..< 12000
        let frames = 480
        Self.pull(channel, frames: frames, wanted: 0)  // the segment's first pull, on the clock: head 480
        #expect(channel.statistics.corrections == 0)

        let lead = 1440  // from here the layer clock runs 30 ms ahead of the audio (a drift during playback)
        var consumedTotal = frames
        var firstPeak = 0.0
        for k in 1..<482 {
            let wanted = Double(lead + k * frames) / 48_000
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: 0)
            channel.fill(source, wanted: wanted)  // the ring holds 250 ms: topped up, never reseeked (30 ms is inside the threshold)
            let before = channel.bufferedFrames
            let out = Self.pull(channel, frames: frames, wanted: wanted)
            let consumed = before - channel.bufferedFrames
            #expect(consumed >= frames && consumed - frames <= 3, "pull \(k) consumed \(consumed)")
            // gain is steady after the first pull: the output is the source ramp, from the frame after the last one
            // heard to the last one consumed (B321: the dropped frames are spread over the callback, not cut at its start)
            #expect(out.left[0] == Float(consumedTotal))
            #expect(out.left[frames - 1] == Float(consumedTotal + consumed - 1))
            #expect(out.right[0] == -Float(consumedTotal) && out.right[frames - 1] == -Float(consumedTotal + consumed - 1))
            if k == 1 { firstPeak = channel.statistics.maxDriftMillis }
            if k == 10 { #expect(channel.statistics.corrections == 10, "still correcting inside the window") }
            consumedTotal += consumed
        }
        #expect(abs(firstPeak - 30) < 0.01, "first drifted pull saw \(firstPeak) ms")
        // 30 ms -> 0 at 3 frames per pull: 480 corrections, then no more.
        #expect(channel.statistics.corrections == 480)
        #expect(consumedTotal == 482 * frames + lead)
        channel.resetPeakDrift()
        for k in 482..<486 {
            let wanted = Double(lead + k * frames) / 48_000
            Self.pull(channel, frames: frames, wanted: wanted)
        }
        #expect(channel.statistics.maxDriftMillis < 0.1)
        #expect(channel.statistics.corrections == 480)
        #expect(channel.statistics.underruns == 0)
    }

    /// B445: how fast a correction plays and how long it runs, at 512-frame callbacks (this Mac's output), for a lag
    /// and a lead of just over 20 ms (where a correction starts) and of 50 ms. The rate stays within 0.6 % (3 frames
    /// in 512, about 10 cents: the old 96 frames were +3 or −3.6 semitones), and the audio ends on the clock: about
    /// 3.6 s for 21 ms and 8.5 s for 50 ms.
    @Test(arguments: [21, 50, -21, -50]) func aCorrectionIsSlowAndEndsOnTheClock(clockAheadMillis: Int) {
        let source = RampSource()
        let channel = LayerAudioChannel()
        let frames = 512
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0)
        channel.fill(source, wanted: 1)
        Self.pull(channel, frames: frames, wanted: 1)  // landed
        var rate = 0.0
        var pulls = 0
        for k in 1..<2000 {
            let wanted = 1 + Double(clockAheadMillis) / 1000 + Double(k * frames) / 48_000
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: 0)
            channel.fill(source, wanted: wanted)
            let before = channel.bufferedFrames
            let corrections = channel.statistics.corrections
            Self.pull(channel, frames: frames, wanted: wanted)
            rate = max(rate, abs(Double(before - channel.bufferedFrames - frames)) / Double(frames))
            if channel.statistics.corrections > corrections { pulls = k }
        }
        let seconds = Double(pulls * frames) / 48_000
        let frameLag = abs(clockAheadMillis) * 48
        #expect(rate <= 3.0 / 512 + 1e-9, "the fastest pull played \(rate * 100) % off")
        #expect(abs(seconds - Double(frameLag / 3) * 512 / 48_000) < 0.05, "corrected in \(seconds) s")
        #expect(channel.statistics.underruns == 0)
        channel.resetPeakDrift()
        Self.pull(channel, frames: frames, wanted: 1 + Double(clockAheadMillis) / 1000 + Double(2000 * frames) / 48_000)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B394: a retrigger within 100 ms of a start (the compositor says so with `jumped`) is a new segment: the
    /// reader seeks, and the first pull lands on the clock instead of repeating frames until the window's edge. The
    /// old producer reseeked only beyond 100 ms.
    @Test func aRetriggerWithinTheResyncThresholdReseeks() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        for k in 0..<10 { Self.pull(channel, frames: 480, wanted: Double(k * 480) / 48_000) }  // played to 100 ms
        channel.setState(wantedPTS: 0.050, active: true, volume: 1, pan: -1, jumped: true)  // retriggered: the clock is at 50 ms
        var out = Self.pull(channel, frames: 480, wanted: 0.050)  // before the producer has seen it: the old ring (50 ms ahead) is not repeated
        #expect(out.left.allSatisfy { $0 == 0 } && channel.bufferedFrames == LayerAudioChannel.capacity - 4800)
        channel.fill(source, wanted: 0.050)  // asks for a drain
        Self.pull(channel, frames: 480, wanted: 0.050)  // drains, silent
        #expect(channel.bufferedFrames == 0)
        channel.fill(source, wanted: 0.050)  // the new segment, from 50 ms
        #expect(source.next == 2400 + LayerAudioChannel.capacity)
        out = Self.pull(channel, frames: 480, wanted: 0.060)
        #expect(out.left[0] == Float(2880))  // the clock's frame, landed
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
        // Without the signal a 50 ms jump back is not reseeked: the ring is topped up, not drained.
        channel.setState(wantedPTS: 0.020, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0.020)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
    }

    /// B394, from the review: between two pulls the head runs up to one callback ahead of the clock, and the
    /// consumer leaves a lead inside the window alone. A fill right after a pull, with 1024-frame callbacks, and a
    /// clock that steps back 12 ms (a sync slave's packet jitter) must not drain the ring: an inferred jump-back
    /// reseek at 20 ms did.
    @Test func aFillBetweenPullsDoesNotReseek() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        for k in 0..<20 {
            let wanted = Double(k * 1024) / 48_000
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1)
            Self.pull(channel, frames: 1024, wanted: wanted)  // the head is now 21 ms past the clock
            channel.fill(source, wanted: wanted + 0.001)
            #expect(channel.bufferedFrames == LayerAudioChannel.capacity, "pull \(k)")  // topped up, not drained
        }
        let stepped = Double(20 * 1024) / 48_000 - 0.012
        channel.setState(wantedPTS: stepped, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: stepped)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        Self.pull(channel, frames: 1024, wanted: stepped)
        #expect(channel.statistics.underruns == 0)
    }

    /// B394: a correction keeps its direction. When the clock's jitter makes a nudge overshoot, the drift changes
    /// sign and the correction ends there; it does not nudge back and forth, counting each step.
    @Test func aCorrectionEndsWhenTheDriftChangesSign() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        Self.pull(channel, frames: 480, wanted: 0)
        let lead = 1440  // the clock runs 30 ms ahead: a correction starts
        for k in 1..<417 {
            channel.fill(source, wanted: Double(lead + k * 480) / 48_000)
            Self.pull(channel, frames: 480, wanted: Double(lead + k * 480) / 48_000)
        }
        var previous = channel.bufferedFrames
        #expect(channel.statistics.corrections == 416)  // 3 frames each: 192 frames of lag left
        // The clock reads 300 frames early on this pull (jitter): the audio is 108 frames ahead now.
        Self.pull(channel, frames: 480, wanted: Double(lead + 417 * 480 - 300) / 48_000)
        #expect(previous - channel.bufferedFrames == 480)  // neither dropped nor repeated
        #expect(channel.statistics.corrections == 416)
        previous = channel.bufferedFrames
        Self.pull(channel, frames: 480, wanted: Double(lead + 418 * 480) / 48_000)  // the clock is back on its line
        #expect(previous - channel.bufferedFrames == 480)  // 192 frames inside the window: left alone
        #expect(channel.statistics.corrections == 416)
    }

    /// B394: a landing that empties the ring (it held the lag plus less than one callback) underruns for the rest of
    /// that callback, and the frames that were not there are a lag inside the window from then on. Nothing of them was
    /// heard, so the next pull lands on the clock (B445 review): B394 nudged them out, 2 ms a pull, and at B445's 3
    /// frames a pull that would have taken 94 pulls.
    @Test func theLagLeftByAnUnderrunIsDroppedAtTheNextPull() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        Self.pull(channel, frames: 11_700, wanted: 0)  // head 11 700
        channel.setState(wantedPTS: 11_700.0 / 48_000, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 11_700.0 / 48_000)  // tail 23 700: the next segment's first contiguous run is 300 frames
        channel.setState(wantedPTS: 2.0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 2.0)  // the producer asks for a drain
        Self.pull(channel, frames: 480, wanted: 2.0)  // drained, silent
        #expect(channel.bufferedFrames == 0)
        // The refill: the first read is the 300 frames to the end of the storage. The callback comes right after
        // it, 100 frames behind the clock: it lands, plays the 200 left and misses 280.
        var reads = 0
        var between: (buffered: Int, underruns: UInt64)?
        channel.fill(wanted: 2.0, read: { buffer, n in
            reads += 1
            if reads == 2 { Self.pull(channel, frames: 480, wanted: 2.0 + 100.0 / 48_000); between = (channel.bufferedFrames, channel.statistics.underruns) }
            return source.read(buffer, n)
        }, seek: { source.seek($0) })
        #expect(between?.buffered == 0 && between?.underruns == 2)  // the drained pull counted the first
        var wanted = 2.0 + Double(100 + 480) / 48_000
        channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: wanted)
        var before = channel.bufferedFrames
        let landed = Self.pull(channel, frames: 480, wanted: wanted)
        #expect(before - channel.bufferedFrames == 480 + 280, "the 280 frames missed are skipped, not heard")
        #expect(landed.left[0] == Float(96_000 + 580))  // the clock's frame
        channel.resetPeakDrift()
        wanted += 480.0 / 48_000
        before = channel.bufferedFrames
        Self.pull(channel, frames: 480, wanted: wanted)
        #expect(before - channel.bufferedFrames == 480)
        #expect(channel.statistics.maxDriftMillis < 0.1)
        #expect(channel.statistics.corrections == 0 && channel.statistics.landings == 1, "the underrun's landing is counted, the segment's first is not")
    }

    /// One 480-frame render of `mixer` at heard time `host` (synthetic), the buffer's own host time or the fallback
    /// (callback time); returns left. Every channel is filled first at the clock it reads there.
    static func mixerPull(_ mixer: AudioMixer, source: RampSource, host: UInt64, hostTimed: Bool) -> [Float] {
        let channel = mixer.channels[0]
        channel.fill(source, wanted: channel.wantedPTS(atHostNanos: host))
        var left = [Float](repeating: 0, count: 480), right = [Float](repeating: 0, count: 480)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: host, hostTimed: hostTimed) }
        }
        return left
    }

    /// B445 review: a step in the heard time while a layer plays (IO cycles missed under load, a rebuilt device) is
    /// never heard, so the mixer realigns every channel and the next pull lands on the clock. With only the 3-frame
    /// correction a 40 ms step took 6.2 s and 90 ms 14.2 s (0.19 s and 0.44 s at the old 96 frames).
    @Test(arguments: [6, 11, 40, 90, -40]) func aStepInTheHeardTimeLandsAtTheNextPull(stepMillis: Int) {
        let source = RampSource()
        let mixer = Self.mixer(channels: 1)
        let channel = mixer.channels[0]
        let t: UInt64 = 10_000_000_000
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: t)  // the layer clock runs with host time
        var host = t
        func pull() -> [Float] {
            defer { host += 10_000_000 }
            return Self.mixerPull(mixer, source: source, host: host, hostTimed: true)
        }
        for _ in 0..<20 { _ = pull() }
        host = UInt64(Int64(host) + Int64(stepMillis) * 1_000_000)
        if stepMillis > 0 {
            let first = pull()
            #expect(first[0] == Float(48_000 + 20 * 480 + stepMillis * 48), "on the clock at once: \(first[0])")
        } else {  // heard earlier: what the clock reads then was played already, so the pulls wait silent for it
            var silent = 0
            while pull().allSatisfy({ $0 == 0 }) && silent < 50 { silent += 1 }
            #expect(silent == -stepMillis / 10, "\(silent) silent pulls")
        }
        channel.resetPeakDrift()
        for _ in 0..<5 { _ = pull() }
        let s = mixer.statistics
        #expect(channel.statistics.maxDriftMillis < 0.1 && s.corrections == 0 && s.underruns == 0 && s.landings == 1)
    }

    /// B445 second review: callback jitter is no step. On the fallback (a stamp without a host time, heard time = the
    /// callback's time) no step is judged at all; on the buffer's host time a jitter of ±2 ms (4 ms between two
    /// buffers) stays under the 5 ms tolerance. Each pull then plays on from the frame after the last one: no skip, no
    /// silent lead. The per-channel check of cd009199 landed at ±3 ms on the fallback (2 to 3 times a second).
    @Test(arguments: [(2, false), (3, false), (2, true)]) func callbackJitterDoesNotLand(jitterMillis: Int, hostTimed: Bool) {
        let source = RampSource()
        let mixer = Self.mixer(channels: 1)
        let channel = mixer.channels[0]
        let t: UInt64 = 10_000_000_000
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: t)
        var last: Float?
        var breaks = 0
        for k in 0..<500 {
            let jitter = Int64(k % 2 == 0 ? jitterMillis : -jitterMillis) * 1_000_000
            let out = Self.mixerPull(mixer, source: source, host: UInt64(Int64(t) + Int64(k) * 10_000_000 + jitter), hostTimed: hostTimed)
            if k > 1, let last, out[0] != last + 1 { breaks += 1 }
            last = out[479]
        }
        #expect(breaks == 0, "\(breaks) discontinuities")
        #expect(mixer.statistics.landings == 0 && mixer.statistics.corrections == 0)
    }

    /// B445 review: `realign()` (an offset change, a device rebuild) lands the next pull on the clock, also for a step
    /// inside the ±20 ms window, which would otherwise stay.
    @Test func realignLandsTheNextPullOnTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0)
        channel.fill(source, wanted: 1)
        Self.pull(channel, frames: 480, wanted: 1)
        Self.pull(channel, frames: 480, wanted: 1.010)
        var out = Self.pull(channel, frames: 480, wanted: 1.020 + 0.015)  // the heard time moved 15 ms: inside the window
        #expect(out.left[0] == 48_960)  // not corrected
        channel.realign()
        out = Self.pull(channel, frames: 480, wanted: 1.030 + 0.015)
        #expect(out.left[0] == Float(48_000 + 1440 + 720))  // landed
        #expect(channel.statistics.corrections == 0 && channel.statistics.landings == 1)
    }

    /// B445 review: a layer at 100.49 % (inside the ±0.5 % that plays sound) is followed by the 3-frame correction:
    /// no silent pull, no reseek, the drift held near the 20 ms window. Pins the rounding up of the step (2 frames,
    /// 0.39 %, would fall behind).
    @Test func aClockAt100Point49PercentIsFollowed() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        let frames = 512
        let rate = 1.0049
        var silent = 0
        for k in 0..<6000 {  // 64 s
            let wanted = 1 + rate * Double(k * frames) / 48_000
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: 0)
            channel.fill(source, wanted: wanted)
            let out = Self.pull(channel, frames: frames, wanted: wanted)
            if k > 0, out.left.allSatisfy({ $0 == 0 }) { silent += 1 }
        }
        let s = channel.statistics
        #expect(silent == 0 && s.underruns == 0)
        #expect(s.maxDriftMillis < 21, "drift held near the window: \(s.maxDriftMillis) ms")
        #expect(s.corrections > 1000, "\(s.corrections) correcting pulls")
    }

    /// B394: a segment that starts ahead of the clock (a clock that jumped back less than the window before the
    /// first pull) waits for the clock: silent until it reaches the first frame, then exact, no correction.
    @Test func aSegmentThatStartsAheadWaitsForTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0.015, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0.015)  // ring from 15 ms (frame 720); the clock is then found at 0
        var out = Self.pull(channel, frames: 480, wanted: 0)  // a whole callback ahead: silent, nothing consumed
        #expect(out.left.allSatisfy { $0 == 0 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        out = Self.pull(channel, frames: 480, wanted: 480.0 / 48_000)  // 240 frames ahead: 240 of silence, then the ring
        #expect(out.left[239] == 0 && abs(out.left[240] - 720.0 / 240) < 0.01)  // frame 720, the gain ramping from 0 over the 240 audible frames
        #expect(abs(out.left[479] - 959) < 0.01)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - 240)
        out = Self.pull(channel, frames: 480, wanted: 960.0 / 48_000)
        #expect(out.left[0] == Float(960))  // on the clock
        #expect(channel.statistics.corrections == 0 && channel.statistics.underruns == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B394: a resume where the pull before the pause ran past the pause point (it consumes a whole callback at the
    /// clock of its start): the audio is ahead on the resume and waits for the clock instead of being repeated.
    @Test func aResumeAheadOfTheClockWaitsForIt() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        Self.pull(channel, frames: 480, wanted: 0)  // frames 0 ..< 480 heard; the head is at 10 ms
        channel.setState(wantedPTS: 0.005, active: false, volume: 1, pan: -1)  // paused at 5 ms
        Self.pull(channel, frames: 480, wanted: 0.005)
        channel.setState(wantedPTS: 0.005, active: true, volume: 1, pan: -1)  // resumed at 5 ms: the ring is 240 frames ahead
        let out = Self.pull(channel, frames: 480, wanted: 0.005)
        #expect(out.left[239] == 0 && abs(out.left[240] - 480.0 / 240) < 0.01)  // frame 480 at the first step of the fade-in: no click
        #expect(abs(out.left[479] - Float(480 + 239)) < 0.01)  // the ramp continues from frame 480 (the gain has ramped to 1 by the last frame)
        #expect(abs(channel.nextFramePTS - 0.015) < 1e-9)
        #expect(channel.statistics.corrections == 0 && channel.statistics.underruns == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B393: the output device starts about 30 ms after the producer seeked at the clock, so the segment's first
    /// pull finds the audio behind. It lands on the clock at once, also inside the ±20 ms window, where the old code
    /// left the lag for the whole clip; and a seek later in the clip does the same.
    @Test(arguments: [15, 35]) func theFirstPullOfASegmentLandsOnTheClock(lagMillis: Int) {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)  // ring: source frames 0 ..< 12000
        let frames = 480
        let lag = lagMillis * 48
        var wanted = Double(lag) / 48_000  // the clock ran on while the device started
        var out = Self.pull(channel, frames: frames, wanted: wanted)  // the gain ramps up over this pull: the ring position says where it landed
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - lag - frames)
        #expect(abs(channel.nextFramePTS - Double(lag + frames) / 48_000) < 1e-9)
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
        for k in 1..<6 {
            wanted = Double(lag + k * frames) / 48_000
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1)
            out = Self.pull(channel, frames: frames, wanted: wanted)
            #expect(out.left[0] == Float(lag + k * frames))
        }
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)

        // A seek to 1.0 s (the producer restarts the segment) with the clock 10 ms past it by the next pull.
        channel.setState(wantedPTS: 1.0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 1.0)  // drains next pull
        Self.pull(channel, frames: frames, wanted: 1.0)
        channel.fill(source, wanted: 1.0)  // the new segment, at 1.0 s
        out = Self.pull(channel, frames: frames, wanted: 1.010)
        #expect(out.left[0] == Float(48_000 + 480))
        #expect(channel.statistics.corrections == 0)
    }

    /// B393: a pull that falls between the two reads of a new segment's first fill finds less in the ring than the
    /// lag. It must not spend the alignment on that: the next pull lands.
    @Test func aSegmentWhoseFirstReadIsShortStillLandsOnTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        Self.pull(channel, frames: 11_900, wanted: 0)  // head 11 900
        channel.setState(wantedPTS: 11_900.0 / 48_000, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 11_900.0 / 48_000)  // tail 23 900: the next segment's first contiguous run is 100 frames
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        channel.setState(wantedPTS: 2.0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 2.0)  // the producer asks for a drain
        Self.pull(channel, frames: 480, wanted: 2.0)  // drained, silent
        #expect(channel.bufferedFrames == 0)
        // The refill: the first read is the 100 frames to the end of the storage. The callback comes right after it,
        // 10 ms behind the clock, before the second read; then the clock has moved one callback on.
        var reads = 0
        var between: (buffered: Int, corrections: UInt64)?
        channel.fill(wanted: 2.0, read: { buffer, n in
            reads += 1
            if reads == 2 { Self.pull(channel, frames: 480, wanted: 2.010); between = (channel.bufferedFrames, channel.statistics.corrections) }
            return source.read(buffer, n)
        }, seek: { source.seek($0) })
        #expect(between?.buffered == 0 && between?.corrections == 0)  // it took the 100 frames and played nothing
        let out = Self.pull(channel, frames: 480, wanted: 2.020)
        #expect(out.left[0] == Float(96_000 + 960))  // landed: the clock's frame, not 860 frames behind it
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)  // the short ring's 100 frames were taken, not played as a 10 ms lag
    }

    /// B393: a resume after a pause. The clock ran on while the output device started again; the first pull lands.
    @Test func theFirstPullAfterAPauseLandsOnTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        Self.pull(channel, frames: 480, wanted: 0)
        channel.setState(wantedPTS: 0.010, active: false, volume: 1, pan: -1)  // paused at 10 ms
        Self.pull(channel, frames: 480, wanted: 0.010)  // silent
        channel.setState(wantedPTS: 0.060, active: true, volume: 1, pan: -1)  // resumed; the device took 50 ms to come back
        Self.pull(channel, frames: 480, wanted: 0.060)
        #expect(abs(channel.nextFramePTS - 0.070) < 1e-9)  // landed on the clock
        let out = Self.pull(channel, frames: 480, wanted: 0.070)
        #expect(out.left[0] == Float(3360))
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B396: a layer's channel goes to the next file (the loader alternates two per layer). The ring still holds the
    /// previous file, stopped 10 ms into its clip, and the new file starts at 10 ms, where the old ring's head is:
    /// within 100 ms, so the old producer rule saw no reason to reseek, appended the new file's frames to the old
    /// PTS line, and the old frames played first. After `handOver()` nothing of the old ring is heard and the new
    /// file starts over at the clock.
    @Test func aChannelHandedToAnotherFileStartsOver() {
        let old = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(old, wanted: 0)  // the old file: frames 0 ..< 12000 at 0 ... 0.25 s
        Self.pull(channel, frames: 480, wanted: 0)  // 10 ms of it heard
        channel.setState(wantedPTS: 0.010, active: false, volume: 0, pan: 0)  // the old file is stopped (releaseAudio)
        Self.pull(channel, frames: 480, wanted: 0.010)

        let token = channel.handOver()
        // The new file's frames are its frame number plus a million, so the two files cannot be confused.
        var next = 0
        let read: (UnsafeMutablePointer<Float>, Int) -> (framesRead: Int, firstFramePTS: Double) = { buffer, n in
            for i in 0..<n { buffer[2 * i] = Float(1_000_000 + next + i); buffer[2 * i + 1] = 0 }
            defer { next += n }
            return (n, Double(next) / 48_000)
        }
        let seek: (Double) -> Void = { next = Int(($0 * 48_000).rounded()) }
        channel.setState(wantedPTS: 0.010, active: true, volume: 1, pan: -1)  // the new file starts at 10 ms: exactly where the old ring's head is
        var out = Self.pull(channel, frames: 480, wanted: 0.010)  // before the new producer's first fill: the old ring would land and play
        #expect(out.left.allSatisfy { $0 == 0 })  // stale segment: silent, nothing consumed
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - 480 && channel.statistics.underruns == 1)
        channel.fill(wanted: 0.010, producer: token, read: read, seek: seek)  // sees the hand-over: asks for a drain, reads nothing yet
        #expect(next == 0)
        out = Self.pull(channel, frames: 480, wanted: 0.010)  // drains; the old segment is never heard
        #expect(out.left.allSatisfy { $0 == 0 })
        #expect(channel.bufferedFrames == 0)
        channel.fill(wanted: 0.010, producer: token, read: read, seek: seek)  // the new segment, from the clock
        #expect(abs(channel.nextFramePTS - 0.010) < 1e-9)
        out = Self.pull(channel, frames: 480, wanted: 0.020)  // lands: the new file's frame at 20 ms
        #expect(out.left[0] == Float(1_000_000 + 960))
        #expect(out.left.allSatisfy { $0 == 0 || $0 >= 1_000_000 })
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B397: the channel is handed to file C while file A's decode thread is still inside a fill (a sample read can
    /// stall for tens of milliseconds, B391). Without the guard C's first fill ran at the same time: both wrote the
    /// same ring, A's samples landed under C's PTS line and were heard as C. Now C's fill does nothing until A's
    /// has returned, what A wrote is never heard, and C starts the ring over at its clock. A fill from A after the
    /// hand-over reads nothing at all.
    @Test func aProducerStillInsideAFillFinishesAloneBeforeTheNextFileFillsTheChannel() {
        let channel = LayerAudioChannel()
        let a = channel.handOver()
        var c = 0
        var readsA = 0
        var readsC = 0
        let readC: (UnsafeMutablePointer<Float>, Int) -> (framesRead: Int, firstFramePTS: Double) = { buffer, n in
            for i in 0..<n { buffer[2 * i] = 0.75; buffer[2 * i + 1] = 0.75 }
            readsC += 1
            return (n, 0.010 + Double(readsC - 1) * Double(n) / 48_000)
        }
        let readA: (UnsafeMutablePointer<Float>, Int) -> (framesRead: Int, firstFramePTS: Double) = { buffer, n in
            readsA += 1
            if readsA == 1 {
                // A's read stalls, and meanwhile the compositor swaps: A is released, C gets the channel and its clock (10 ms, where A's
                // frames are too: within the resync window), and C's decode thread asks to fill
                channel.setState(wantedPTS: 0, active: false, volume: 0, pan: 0)
                c = channel.handOver()
                channel.setState(wantedPTS: 0.010, active: true, volume: 1, pan: 0)
                channel.fill(wanted: 0.010, producer: c, read: readC, seek: { _ in })
                #expect(readsC == 0)  // A is still inside: nothing
            }
            for i in 0..<n { buffer[2 * i] = 0.25; buffer[2 * i + 1] = 0.25 }
            return (n, Double(readsA - 1) * Double(n) / 48_000)
        }
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        channel.fill(wanted: 0, producer: a, read: readA, seek: { _ in })  // A's fill, with the swap inside its first read
        #expect(readsA > 0 && channel.bufferedFrames == LayerAudioChannel.capacity)  // A filled the whole ring after the swap
        channel.fill(wanted: 0.010, producer: a, read: readA, seek: { _ in })  // A's thread once more before it sees its flag cleared
        let late = readsA
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)

        var out = Self.pull(channel, frames: 480, wanted: 0.010)  // A's frames under C's clock: never heard
        #expect(out.left.allSatisfy { $0 == 0 } && channel.statistics.underruns == 1)
        channel.fill(wanted: 0.010, producer: c, read: readC, seek: { _ in })  // C: a new producer, asks for a drain first
        #expect(readsC == 0)
        out = Self.pull(channel, frames: 480, wanted: 0.010)
        #expect(out.left.allSatisfy { $0 == 0 } && channel.bufferedFrames == 0)
        channel.fill(wanted: 0.010, producer: c, read: readC, seek: { _ in })  // C's segment, from its clock
        #expect(readsC > 0 && abs(channel.nextFramePTS - 0.010) < 1e-9)
        out = Self.pull(channel, frames: 480, wanted: 0.010)
        #expect(out.left.allSatisfy { $0 == 0.75 } && out.right.allSatisfy { $0 == 0.75 })
        channel.fill(wanted: 0.020, producer: a, read: readA, seek: { _ in })  // A once more, with room in the ring: ignored
        #expect(readsA == late)
        out = Self.pull(channel, frames: 480, wanted: 0.020)
        #expect(out.left.allSatisfy { $0 == 0.75 } && channel.statistics.corrections == 0)
    }

    @Test func staysSilentWhenTheAudioIsFarFromTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)
        // The clock jumped a second; the producer has not noticed yet. Do not play (or nudge) stale audio.
        let out = Self.pull(channel, frames: 480, wanted: 1.0)
        #expect(out.left.allSatisfy { $0 == 0 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        let stats = channel.statistics
        #expect(stats.underruns == 1 && stats.corrections == 0 && stats.maxDriftMillis == 0)
        // 90 ms off at the segment's first audible pull: it lands on the clock (B393), no nudge.
        let landed = Self.pull(channel, frames: 480, wanted: 0.090)
        #expect(landed.left.contains { $0 != 0 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - 4320 - 480)
        #expect(channel.statistics.corrections == 0)
        // 90 ms off during playback (inside the 100 ms window) is nudged, 3 frames per 480-frame pull (B445).
        let nudged = Self.pull(channel, frames: 480, wanted: 0.190)
        #expect(nudged.left.contains { $0 != 0 })
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity - 4320 - 480 - 480 - 3)
        #expect(channel.statistics.corrections == 1)
    }

    /// A clock that steps back 30 ms during playback leaves the audio ahead (inside the threshold: topped up, not
    /// reseeked); it is played slower, 3 frames per 480-frame pull (B445), until it is on the clock: 480 corrections
    /// (B394: the old code stopped at the window's edge).
    @Test func repeatsFramesWhenAudioIsAheadUntilItIsOnTheClock() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0.050, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0.050)  // ring starts at 50 ms
        Self.pull(channel, frames: 480, wanted: 0.050)  // landed; the head is at 60 ms

        let frames = 480
        for k in 0..<482 {
            let wanted = 0.030 + Double(k * frames) / 48_000  // the clock stepped back: 30 ms behind the audio
            channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1)
            channel.fill(source, wanted: wanted)
            let before = channel.bufferedFrames
            Self.pull(channel, frames: frames, wanted: wanted)
            let consumed = before - channel.bufferedFrames
            #expect(consumed <= frames && frames - consumed <= 3, "pull \(k) consumed \(consumed)")
            if k == 400 { #expect(channel.statistics.corrections == 401, "still correcting inside the window") }
        }
        #expect(channel.statistics.corrections == 480)
        channel.resetPeakDrift()
        Self.pull(channel, frames: frames, wanted: 0.030 + 482 * Double(frames) / 48_000)
        #expect(channel.statistics.maxDriftMillis < 0.1)
    }

    /// B321: a correction is spread over the callback, so the waveform runs on without a jump. A 750 Hz sine (96
    /// frames are one and a half periods: the worst case for a hard drop, which turns the wave over) is played
    /// through a whole 30 ms correction at 512-frame callbacks, from one pull on the clock before it to two after,
    /// at eight phases. The old hard drop jumped by up to twice the amplitude between two samples, the old repeat held
    /// one sample for 2 ms (a kink as steep as the sine's own steepest step). Checked: the largest step between
    /// adjacent samples stays under the sine's own at the fastest playback rate of a correction (515 frames into 512
    /// since B445, 607 before),
    /// and the largest change of that step (second difference) under half the sine's steepest step.
    @Test(arguments: [30, -30]) func aCorrectionHasNoJumpInTheWaveform(clockAheadMillis: Int) {
        let frames = 512
        let omega = 2 * Double.pi * 750 / 48_000  // the sine's steepest step between two samples, at amplitude 1
        var worst = (step: 0.0, bend: 0.0)
        for p in 0..<8 {
            let source = SineSource(frequency: 750, phase: Double(p) * .pi / 4)
            let channel = LayerAudioChannel()
            channel.setState(wantedPTS: 0.050, active: true, volume: 1, pan: 0)
            channel.fill(wanted: 0.050, read: { source.read($0, $1) }, seek: { source.seek($0) })
            Self.pull(channel, frames: frames, wanted: 0.050)  // landed; the gain ramps from 0 here
            var out: [Float] = []
            for k in 1..<484 {  // k == 1 on the clock, then the clock is 30 ms ahead (drop) or behind (repeat): 480 corrections, two pulls after
                let wanted = 0.050 + Double(k * frames) / 48_000 + (k > 1 ? Double(clockAheadMillis) / 1000 : 0)
                channel.fill(wanted: wanted, read: { source.read($0, $1) }, seek: { source.seek($0) })
                out += Self.pull(channel, frames: frames, wanted: wanted).left
            }
            #expect(channel.statistics.corrections == 480)
            for i in 2..<out.count {
                worst.step = max(worst.step, Double(abs(out[i] - out[i - 1])))
                worst.bend = max(worst.bend, Double(abs(out[i] - 2 * out[i - 1] + out[i - 2])))
            }
        }
        #expect(worst.step < omega * Double(frames + LayerAudioChannel.maxCorrectionFrames(perCallback: frames) - 1) / Double(frames - 1), "step \(worst.step)")
        #expect(worst.bend < omega / 2, "second difference \(worst.bend)")
    }

    /// B321: the resample reads across the end of the storage like the plain copy, and a drop that finds fewer frames
    /// than the callback plus the drop plays what there is, resampled, consumes it all and leaves the rest silent.
    @Test func aCorrectionReadsAcrossTheStorageEndAndIntoAnUnderrun() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        channel.fill(source, wanted: 0)  // tail 12 000
        Self.pull(channel, frames: 11_800, wanted: 0)  // landed, the gain ramped: head 11 800
        channel.fill(source, wanted: 11_800.0 / 48_000)  // tail 23 800: the head is 200 frames before the storage end
        var out = Self.pull(channel, frames: 480, wanted: Double(11_800 + 1440) / 48_000)  // 30 ms behind: drop 3
        #expect(channel.bufferedFrames == 12_000 - 483 && channel.statistics.corrections == 1)
        for k in 0..<480 {  // the ramp is linear, so its interpolation is exact: 483 frames at a step of 482/479
            let expected = 11_800 + Float(k) * 482 / 479
            #expect(abs(out.left[k] - expected) < 0.01 && abs(out.right[k] + expected) < 0.01, "frame \(k): \(out.left[k])")
        }

        let other = LayerAudioChannel()
        other.setState(wantedPTS: 0, active: true, volume: 1, pan: 0)
        other.fill(source, wanted: 0)
        Self.pull(other, frames: 480, wanted: 0)  // landed
        Self.pull(other, frames: 11_039, wanted: 480.0 / 48_000)  // on the clock: 481 frames left
        out = Self.pull(other, frames: 480, wanted: Double(11_519 + 1440) / 48_000)  // 30 ms behind: drop 3 of 481
        #expect(other.bufferedFrames == 0 && other.statistics.corrections == 1 && other.statistics.underruns == 1)
        #expect(out.left[0] == 11_519 && out.left[477] == 11_999 && out.right[477] == -11_999)  // 481 frames into 478
        #expect(out.left[478...].allSatisfy { $0 == 0 } && out.right[478...].allSatisfy { $0 == 0 })
    }

    @Test func ringKeepsTheRampContinuousAcrossTheWrap() {
        let source = RampSource()
        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 0)  // tail 12000
        Self.pull(channel, frames: 3000, wanted: 0)
        channel.setState(wantedPTS: 3000.0 / 48_000, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 3000.0 / 48_000)  // tail 15000: written at the start of the storage
        Self.pull(channel, frames: 10_000, wanted: 3000.0 / 48_000)  // head 13000
        channel.setState(wantedPTS: 13_000.0 / 48_000, active: true, volume: 1, pan: -1)
        channel.fill(source, wanted: 13_000.0 / 48_000)  // 10 000 free frames, 9000 of them before the end of the storage: two reads
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        #expect(source.next == 25_000)
        let out = Self.pull(channel, frames: LayerAudioChannel.capacity, wanted: 13_000.0 / 48_000)  // reads across the wrap
        #expect((0..<out.left.count).allSatisfy { out.left[$0] == Float(13_000 + $0) && out.right[$0] == 0 })
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.underruns == 0)
    }

    // MARK: Producer reseek

    @Test func wantedPTSJumpReseeksTheReaderAndRefills() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "jump.mov")
        try await Self.writeMovie(to: url)
        let reader = try await AudioTrackReader.open(url: url)

        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1)
        channel.fill(from: reader, wanted: 0)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        #expect(abs(channel.nextFramePTS - 0) < 0.001)

        // The layer jumps 2 s. The producer notices, but only the consumer may move the head: nothing changes yet.
        channel.setState(wantedPTS: 2.0, active: true, volume: 1, pan: -1)
        channel.fill(from: reader, wanted: 2.0)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        #expect(abs(channel.nextFramePTS - 0) < 0.001)

        // The next render callback drains (and, with an empty ring, is silent).
        let gap = Self.pull(channel, frames: 480, wanted: 2.0)
        #expect(gap.left.allSatisfy { $0 == 0 })
        #expect(channel.bufferedFrames == 0)
        #expect(channel.statistics.underruns == 1)

        // Then the producer seeks the reader to the new position and refills.
        channel.fill(from: reader, wanted: 2.0)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
        #expect(abs(channel.nextFramePTS - 2.0) < 0.001)

        // The audio that comes out is the click at 2.0 s followed by the quieter tone, in sync: no correction.
        let out = Self.pull(channel, frames: 960, wanted: 2.0)
        #expect(out.left[0..<480].map { abs($0) }.max()! > 0.9)
        #expect(out.left[480..<960].map { abs($0) }.max()! < 0.55)
        #expect(channel.statistics.corrections == 0)
        #expect(channel.statistics.maxDriftMillis < 1)  // the 2 s jump itself was never measured: the ring was empty

        // A jump backwards (a loop wrap) does the same.
        channel.setState(wantedPTS: 0.5, active: true, volume: 1, pan: -1)
        channel.fill(from: reader, wanted: 0.5)
        Self.pull(channel, frames: 480, wanted: 0.5)
        channel.fill(from: reader, wanted: 0.5)
        #expect(abs(channel.nextFramePTS - 0.5) < 0.001)
        #expect(channel.bufferedFrames == LayerAudioChannel.capacity)
    }

    @Test func endOfMediaIsNotAnUnderrunAndDoesNotReseekForever() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "tail.mov")
        try await Self.writeMovie(to: url)
        let reader = try await AudioTrackReader.open(url: url)

        let channel = LayerAudioChannel()
        channel.setState(wantedPTS: 2.9, active: true, volume: 1, pan: -1)
        channel.fill(from: reader, wanted: 2.9)
        #expect(channel.bufferedFrames == 4800)  // 0.1 s left
        Self.pull(channel, frames: 4800, wanted: 2.9)
        // The clock holds at the end of the media; the ring is empty and stays that way.
        for _ in 0..<5 {
            channel.setState(wantedPTS: 3.5, active: true, volume: 1, pan: -1)
            channel.fill(from: reader, wanted: 3.5)
            Self.pull(channel, frames: 480, wanted: 3.5)
        }
        #expect(channel.bufferedFrames == 0)
        #expect(channel.statistics.underruns == 0)
    }

    /// B3: a forward loop is read across the wrap, so 120 wraps of a 1 s file never run the ring dry.
    @Test func loopWrapIsGaplessOverManyWraps() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "loop.mov")
        try await Self.writeMovie(to: url, seconds: 1)
        let reader = try await AudioTrackReader.open(url: url)

        for looped in [true, false] {
            let channel = LayerAudioChannel()
            let frames = 480  // 10 ms callbacks
            var silent = 0
            channel.setState(wantedPTS: 0, active: true, volume: 1, pan: -1, loop: looped ? (0, 1) : nil)
            channel.fill(from: reader, wanted: 0)
            for step in 0..<(120 * 100) {
                let wanted = Double(step * frames % 48_000) / 48_000
                channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1, loop: looped ? (0, 1) : nil)
                // the callback runs before the producer thread gets to react to this tick's clock
                let out = Self.pull(channel, frames: frames, wanted: wanted)
                if step > 0 && out.left.allSatisfy({ $0 == 0 }) { silent += 1 }  // a silent callback (the tone is never 0 for 10 ms)
                channel.fill(from: reader, wanted: wanted)
            }
            print("loop wraps looped=\(looped): underruns \(channel.statistics.underruns), silent callbacks \(silent)")
            if looped {
                #expect(channel.statistics.underruns == 0)
                #expect(silent == 0)
            }
        }
    }

    /// Loop-end edge cases of the gapless wrap: a 44.1 kHz source looped over its whole (converted) length, a loop
    /// a little longer than the audio (padded), and a restart whose clock is already past the loop end.
    @Test func loopEdgeCases() async throws {
        let directory = try tempDir("fanous-audio-tests")
        let url = directory.appending(path: "edge.mov")
        try await Self.writeConstantAudio(to: url, rate: 44_100, channels: 2)
        let reader = try await AudioTrackReader.open(url: url)

        func run(loopEnd: Double, startWanted: Double = 0, laps: Int = 30) -> (underruns: UInt64, silent: Int, channel: LayerAudioChannel) {
            let channel = LayerAudioChannel()
            let frames = 480
            let period = Int((loopEnd * 48_000).rounded())
            var silent = 0
            var step = Int((startWanted * 48_000).rounded()) / frames
            channel.setState(wantedPTS: startWanted, active: true, volume: 1, pan: -1, loop: (0, loopEnd))
            channel.fill(from: reader, wanted: startWanted)
            for _ in 0..<(laps * period / frames) {
                let wanted = Double(step * frames % period) / 48_000
                channel.setState(wantedPTS: wanted, active: true, volume: 1, pan: -1, loop: (0, loopEnd))
                let out = Self.pull(channel, frames: frames, wanted: wanted)
                if step > 1 && out.left.allSatisfy({ $0 == 0 }) { silent += 1 }
                channel.fill(from: reader, wanted: wanted)
                step += 1
            }
            return (channel.statistics.underruns, silent, channel)
        }

        let whole = run(loopEnd: reader.duration)  // end = the clamped duration, the converter may return a few frames short
        #expect(whole.underruns == 0 && whole.silent == 0, "whole: \(whole.underruns) underruns, \(whole.silent) silent")
        let longer = run(loopEnd: reader.duration + 0.03)  // audio shorter than the loop: padded, never stuck at the end
        #expect(longer.underruns == 0, "longer: \(longer.underruns) underruns")
        #expect(longer.silent <= 30 * 4, "longer: \(longer.silent) silent")  // only the 30 ms of padding per lap is silent
        let past = run(loopEnd: reader.duration, startWanted: reader.duration + 0.016, laps: 3)  // restart just past the end
        #expect(past.underruns == 0 && past.silent == 0, "past: \(past.underruns) underruns, \(past.silent) silent")
    }

    // MARK: AudioMixer

    @Test func mixerSumsChannels() {
        let mixer = Self.mixer(channels: 3)
        #expect(mixer.channels.count == 3)
        let a = RampSource()
        let b = RampSource()
        // the layer clock and the buffer's heard time are given by hand: the channel extrapolates its clock with the host
        // clock, so any real time between a `setState` and the render (a preempted test thread on a loaded Mac, measured:
        // 60 ms between them moves the landing and the left sum) would move what is heard
        let base = LayerAudioChannel.hostNanos()
        for (channel, source, pan) in [(mixer.channels[0], a, Float(-1)), (mixer.channels[1], b, Float(-1))] {
            channel.setState(wantedPTS: 0, active: true, volume: 1, pan: pan, atHostNanos: base)
            channel.fill(source, wanted: 0)
        }
        // mixer.channels[2] stays inactive.
        var left = [Float](repeating: 99, count: 480)  // the render overwrites what is there
        var right = [Float](repeating: 99, count: 480)
        var rendered = 0
        func render() {
            let host = base + UInt64(rendered) * 1_000_000_000 / 48_000
            for channel in mixer.channels { channel.setState(wantedPTS: Double(rendered) / 48_000, active: channel !== mixer.channels[2], volume: 1, pan: -1, atHostNanos: host) }
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: host) }
            }
            rendered += 480
        }
        render()  // first callback ramps the gains
        render()
        #expect(left[0] == 2 * 480 && left[479] == 2 * 959)
        #expect(right.allSatisfy { abs($0) < 1e-6 })

        let stats = mixer.statistics
        #expect(stats.callbacks == 2)
        #expect(stats.underruns == 0)
        mixer.resetPeakDrift()
        #expect(mixer.statistics.maxDriftMillis == 0)
    }


    /// B406: the output latency is the device's plus its stream's, in frames at the device rate.
    @Test func mixerSumsTheOutputLatency() {
        #expect(AudioMixer.outputLatency(device: 0) == (0, ""), "no device: no latency, no name")
        #expect(AudioMixer.latencyNanos(frames: 70 + 690, sampleRate: 48_000) == 15_833_333)
        #expect(AudioMixer.latencyNanos(frames: 0, sampleRate: 48_000) == 0)
        #expect(AudioMixer.latencyNanos(frames: 760, sampleRate: 0) == 0, "a device without a rate counts no latency")
    }

    /// B406: the render callback reads the clocks at the host time its buffer is heard: the stamp's host time plus the
    /// output latency; now when the stamp has no host time.
    @Test func mixerReadsTheClockWhenItsBufferIsHeard() {
        let mixer = Self.mixer(channels: 1)
        mixer.outputLatencyNanos.store(15_833_333, ordering: .relaxed)
        var stamp = AudioTimeStamp()
        let buffer = LayerAudioChannel.hostNanos() + 12_000_000  // a buffer's host time lies ahead of its callback
        stamp.mHostTime = AudioConvertNanosToHostTime(buffer)
        stamp.mFlags = .hostTimeValid
        let host = AudioConvertHostTimeToNanos(stamp.mHostTime)
        #expect(abs(Int64(host) - Int64(buffer)) < 100, "the round trip: \(host)")
        #expect(mixer.heard(stamp).nanos == host + 15_833_333)
        stamp.mFlags = .sampleTimeValid
        let before = LayerAudioChannel.hostNanos()
        let now = mixer.heard(stamp).nanos
        #expect(now >= before + 15_833_333 && now <= LayerAudioChannel.hostNanos() + 15_833_333, "no host time: now plus the latency")

        // the A/V offset: positive plays the sound later, so the clock is read that much earlier; both paths
        mixer.offsetMs = 30
        stamp.mFlags = .hostTimeValid
        #expect(mixer.heard(stamp).nanos == host + 15_833_333 - 30_000_000)
        stamp.mFlags = .sampleTimeValid
        let early = LayerAudioChannel.hostNanos()
        let offsetNow = mixer.heard(stamp).nanos
        #expect(offsetNow >= early + 15_833_333 - 30_000_000 && offsetNow <= LayerAudioChannel.hostNanos() + 15_833_333 - 30_000_000)
        mixer.offsetMs = -12.5
        stamp.mFlags = .hostTimeValid
        #expect(mixer.heard(stamp).nanos == host + 15_833_333 + 12_500_000)
        mixer.offsetMs = 500
        #expect(mixer.offsetMs == 200, "clamped to ±200 ms")
        mixer.offsetMs = .nan
        #expect(mixer.offsetMs == 0)

        // a bogus host time (0, or anything more than 5 s from now) counts as none: now plus the latency
        stamp.mFlags = .hostTimeValid
        stamp.mHostTime = 0
        let bogusBefore = LayerAudioChannel.hostNanos()
        let bogus = mixer.heard(stamp).nanos
        #expect(bogus >= bogusBefore + 15_833_333 && bogus <= LayerAudioChannel.hostNanos() + 15_833_333, "\(bogus)")

        // the pulls read the clock at the render's host time: on the clock there (1 s at host 1 s), 10 ms play from 1 s
        let channel = mixer.channels[0]
        let source = RampSource()
        channel.setState(wantedPTS: 1, active: true, volume: 1, pan: 0, atHostNanos: 1_000_000_000)
        channel.fill(source, wanted: 1)
        var left = [Float](repeating: 0, count: 480)
        var right = [Float](repeating: 0, count: 480)
        left.withUnsafeMutableBufferPointer { l in
            right.withUnsafeMutableBufferPointer { r in
                mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: 1_000_000_000)
            }
        }
        #expect(abs(channel.nextFramePTS - 1.01) < 1e-6, "\(channel.nextFramePTS)")
        #expect(channel.statistics.corrections == 0 && channel.statistics.underruns == 0)
    }

    /// B406 review: the callback reads the clock an output lead ahead of now (150 ms here: AirPlay, Bluetooth, a large
    /// offset). The producer reads it as far ahead, so its segment starts where the callback reads; at now it would
    /// start 150 ms behind, past the resync threshold, and the callback would stay silent for ever.
    @Test func theProducerReadsTheClockWithTheOutputLead() {
        let mixer = Self.mixer(channels: 1)
        let channel = mixer.channels[0]
        let source = RampSource()
        let t = LayerAudioChannel.hostNanos()
        channel.setState(wantedPTS: 0, active: true, volume: 1, pan: 0, atHostNanos: t)
        var left = [Float](repeating: 0, count: 480)
        var right = [Float](repeating: 0, count: 480)
        func render(at host: UInt64) {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in mixer.render(frames: 480, left: l.baseAddress!, right: r.baseAddress!, atHostNanos: host) }
            }
        }
        render(at: t + 150_000_000)  // a first callback publishes the lead: 150 ms less the time since t
        let after = LayerAudioChannel.hostNanos()
        let lead = channel.outputLeadNanos.load(ordering: .relaxed)
        #expect(lead >= Int64(t + 150_000_000) - Int64(after) && lead <= 150_000_000, "\(lead)")
        channel.fill(now: t, read: { source.read($0, $1) }, seek: { source.seek($0) })
        #expect(abs(channel.nextFramePTS - Double(lead) / 1e9) < 1e-4, "seeked where the callback reads: \(channel.nextFramePTS)")
        var heard = 0
        for k in 0..<5 {
            render(at: t + 150_000_000 + UInt64(k) * 10_000_000)
            if left.contains(where: { $0 != 0 }) { heard += 1 }
        }
        #expect(heard >= 4, "plays after the landing: \(heard) of 5")
    }
}
