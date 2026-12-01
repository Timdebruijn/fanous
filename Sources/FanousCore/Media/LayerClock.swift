// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation

extension PlayMode {
    public var isReverse: Bool { self == .loopReverse || self == .onceHoldReverse || self == .onceBlackReverse }
    public var endsBlack: Bool { self == .onceBlack || self == .onceBlackReverse }
}

/// Playback position of one layer, in media frames (DESIGN.md §4.2). Pure and
/// allocation-free: the compositor calls `advance` once per tick.
public struct LayerClock: Sendable, Equatable {
    public var position: Double = 0
    /// +1 or −1; bounce flips it.
    public var direction: Double = 1
    public var finished = false
    /// Set by `retrigger`: the next `advance` shows the first frame instead of one tick past it (B372). A sync slave
    /// never advances: the compositor clears it while the layer follows a master.
    public var triggered = false

    public init() {}

    /// How far before a frame's start the shown frame turns over, in frames (B372): frame k shows from position
    /// k − 11/24 to k + 13/24. Not 0 (the floor): at matched rates the position lands on a whole frame every tick and
    /// noise picks between two frames. Not 1/2 (the nearest frame): at a half rate (25p on 50 Hz, half speed) it lands
    /// on a half frame every other tick. 11/24 stays 1/24 frame clear of every position a trigger leads to at the rate
    /// ratios with a denominator dividing 8 or 12 (1, 1/2, 1/3, 1/4, 1/8, 5/6 for 50p on 60 Hz, 5/12 for 25p on 60 Hz)
    /// and 0.058 frame clear at 2/5 (24p on 60 Hz); 0.018 at 12/25 (24p on 50 Hz) and none at 5/24 (B382).
    public static let lead = 11.0 / 24

    /// The frame shown at `position` in `lo…hi`; from `hi` + 13/24 on (a slave's wrap within its file) it is `lo`
    /// again. A NaN or infinite position shows `lo`.
    public func frame(lo: Int, hi: Int) -> Int {
        let f = max(Double(lo), (position + Self.lead).rounded(.down))  // max(lo, NaN) is lo
        return f > Double(hi) ? lo : Int(f)
    }

    /// `position` looped within `lo…hi` and kept inside the window its frame shows in, `[lo − 11/24, hi + 13/24)`:
    /// the in point's frame starts 11/24 before `lo`, so a sync slave, the audio and a switch to freeze see the
    /// position of the frame on screen, not the out point's (B372).
    public static func looped(_ position: Double, lo: Double, hi: Double) -> Double {
        let span = hi - lo + 1
        var p = lo + (position - lo).truncatingRemainder(dividingBy: span)
        if p < lo { p += span }
        return p >= hi + 1 - lead ? p - span : p
    }

    /// Jumps to the start of the range for `mode` (the end for reverse modes).
    public mutating func retrigger(mode: PlayMode, inFrame: Int, outFrame: Int, frameCount: Int) {
        let (lo, hi) = Self.range(inFrame, outFrame, frameCount)
        position = mode.isReverse ? hi : lo
        direction = 1
        finished = false
        triggered = true
    }

    /// Back at `frame` after an engine restart (B334), right after `retrigger`, so the first `advance` shows it: kept
    /// within the range, and a once mode at its end frame has finished, as it had (a once-then-black one stays black).
    public mutating func resume(at frame: Int, mode: PlayMode, inFrame: Int, outFrame: Int, frameCount: Int) {
        let (lo, hi) = Self.range(inFrame, outFrame, frameCount)
        position = min(hi, max(lo, Double(frame)))
        switch mode {
        case .onceHold, .onceBlack: finished = position >= hi
        case .onceHoldReverse, .onceBlackReverse: finished = position <= lo
        default: break
        }
    }

    /// Advances by `dt` seconds and returns the frame to show; nil means black
    /// (a once-then-black mode that has finished, or an empty file).
    public mutating func advance(
        dt: Double, fps: Double, speed: Double, mode: PlayMode, inFrame: Int, outFrame: Int, frameCount: Int
    ) -> Int? {
        let first = triggered
        triggered = false
        guard frameCount > 0, fps > 0 else { return nil }
        let (lo, hi) = Self.range(inFrame, outFrame, frameCount)
        if mode == .scrub { finished = false }  // a finished once run leaving Scrub plays on from the In point, as any other; also with Out at or below In
        if hi <= lo {
            position = lo
            return Int(lo)
        }
        switch mode {
        case .scrub:  // the position is the In point (DESIGN.md §6, channel 5): Out does not hold it when In moves down
            position = lo
            return Int(lo)
        case .freeze, .timecode:
            position = min(hi, max(lo, position))
            return frame(lo: Int(lo), hi: Int(hi))
        default:
            break
        }
        if finished { return mode.endsBlack ? nil : frame(lo: Int(lo), hi: Int(hi)) }
        if first { return frame(lo: Int(lo), hi: Int(hi)) }
        let step = dt * fps * speed / 100 * (mode.isReverse ? -1 : 1) * direction
        var next = position + step
        switch mode {
        case .loopForward, .loopReverse:
            next = Self.looped(next, lo: lo, hi: hi)
        case .bounce:
            if next > hi {
                next = 2 * hi - next
                direction = -direction
            } else if next < lo {
                next = 2 * lo - next
                direction = -direction
            }
            next = min(hi, max(lo, next))
        default:  // once modes: the end frame shows for its whole frame, as every other frame
            if next + Self.lead >= hi + 1 {
                next = hi
                finished = true
            } else if next + Self.lead < lo {
                next = lo
                finished = true
            }
        }
        position = next
        if finished && mode.endsBlack { return nil }
        return frame(lo: Int(lo), hi: Int(hi))
    }

    /// The frames `advance` keeps the clock within: in and out clamped to the file, out not before in.
    public static func range(_ inFrame: Int, _ outFrame: Int, _ frameCount: Int) -> (Double, Double) {
        let last = frameCount - 1
        let lo = max(0, min(inFrame, last))
        let hi = max(lo, min(outFrame, last))
        return (Double(lo), Double(hi))
    }
}
