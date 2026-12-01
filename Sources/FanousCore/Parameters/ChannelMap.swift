// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

/// The single source of truth for the DMX personality (DESIGN.md §6, ADR-0008).
/// DMX decoding, GDTF export, OSC addresses, UI labels and docs/channel-map.md
/// are all derived from these tables.
public enum ChannelMap {
    /// The channels a mode keeps free after its last parameter; nil when it uses all of them (Keystone).
    public static func reserved(for mode: FixtureMode) -> ClosedRange<Int>? {
        switch mode {
        case .layer: 52...64
        case .master: 7...8
        case .output: 8...8
        case .keystone: nil
        case .timecode: 8...8
        }
    }

    public static func specs(for mode: FixtureMode) -> [ParameterSpec] {
        switch mode {
        case .layer: layer
        case .master: master
        case .output: output
        case .keystone: keystone
        case .timecode: timecode
        }
    }

    /// Spec order position per parameter, built once (these lookups sit on the per-packet DMX path).
    private static let indexTable: [ParameterID: Int] = {
        var table: [ParameterID: Int] = [:]
        for mode in FixtureMode.allCases {
            for (i, spec) in specs(for: mode).enumerated() { table[spec.id] = i }
        }
        return table
    }()

    public static func spec(_ id: ParameterID) -> ParameterSpec { specs(for: id.mode)[index(of: id)] }

    public static func index(of id: ParameterID) -> Int { indexTable[id]! }

    /// Raw values of a fixture at `address` (1-based) in a universe of 512 slots, in spec order.
    public static func rawValues(mode: FixtureMode, slots: [UInt8], address: Int) -> [UInt16]? {
        guard fits(mode, at: address, in: slots.count) else { return nil }
        return specs(for: mode).map { raw($0, slots: slots, address: address) }
    }

    /// Whether a fixture of `mode` at `address` (1-based) lies inside `count` slots; compared before any arithmetic: a
    /// hand-edited project can hold any Int (B266).
    static func fits(_ mode: FixtureMode, at address: Int, in count: Int) -> Bool {
        address >= 1 && address <= count - mode.footprint + 1
    }

    /// One parameter's raw value, the fixture at `address` (1-based, `fits`) in `slots`.
    static func raw(_ spec: ParameterSpec, slots: [UInt8], address: Int) -> UInt16 {
        let i = address - 1 + spec.channel - 1
        return spec.bits == 16 ? UInt16(slots[i]) << 8 | UInt16(slots[i + 1]) : UInt16(slots[i])
    }

    public static func defaults(for mode: FixtureMode) -> [UInt16] { specs(for: mode).map(\.defaultRaw) }

    // MARK: - Kinds

    static func percent(_ max: Double = 100) -> ParameterKind { .curve([CurvePoint(0, 0), CurvePoint(255, max)], unit: "%") }
    static let percent16: ParameterKind = .curve([CurvePoint(0, 0), CurvePoint(65535, 100)], unit: "%")
    static let centred16: ParameterKind = .curve([CurvePoint(0, -100), CurvePoint(32768, 0), CurvePoint(65535, 100)], unit: "%")
    static let centred8: ParameterKind = .curve([CurvePoint(0, -100), CurvePoint(128, 0), CurvePoint(255, 100)], unit: "%")
    static let gain8: ParameterKind = .curve([CurvePoint(0, 0), CurvePoint(128, 100), CurvePoint(255, 200)], unit: "%")
    static let degrees16: ParameterKind = .curve([CurvePoint(0, -180), CurvePoint(32768, 0), CurvePoint(65535, 180)], unit: "°")
    static let speed16: ParameterKind = .curve(
        [CurvePoint(0, 0), CurvePoint(32767, 100), CurvePoint(32768, 100), CurvePoint(65535, 400)], unit: "%")
    static let scale16: ParameterKind = .curve(
        [CurvePoint(0, 0), CurvePoint(32767, 100), CurvePoint(32768, 100), CurvePoint(65535, 800)], unit: "%")

    static func bands(width: Int, _ names: [String], fallback: Int = 0) -> ParameterKind {
        let bands = names.enumerated().map { index, name in
            Band(from: UInt8(index * width), to: UInt8(min(255, (index + 1) * width - 1)), name: name, value: index)
        }
        return .bands(bands, fallback: fallback)
    }

    // MARK: - Layer (64 channels, 8 per universe)

    public static let layer: [ParameterSpec] = [
        p(.layer(.intensity), "Intensity", 1, 16, 0, percent16, "Intensity"),
        p(.layer(.folder), "Folder", 3, 8, 0, .index(max: 255), "Media"),
        p(.layer(.file), "File", 4, 8, 0, .index(max: 255), "Media"),
        p(.layer(.playMode), "Play mode", 5, 8, 0, bands(width: 16, [
            "Loop fwd", "Loop rev", "Once hold", "Once hold rev", "Once black", "Once black rev", "Bounce", "Freeze",
            "Timecode", "Scrub",
        ]), "Playback"),
        p(.layer(.speed), "Speed", 6, 16, 32768, speed16, "Playback"),
        p(.layer(.inPoint), "In point", 8, 16, 0, percent16, "Playback"),
        p(.layer(.outPoint), "Out point", 10, 16, 65535, percent16, "Playback"),
        p(.layer(.dissolve), "Dissolve", 12, 8, 0, .curve([CurvePoint(0, 0), CurvePoint(255, 25.5)], unit: "s"), "Playback"),
        p(.layer(.positionX), "Position X", 13, 16, 32768, centred16, "Geometry"),
        p(.layer(.positionY), "Position Y", 15, 16, 32768, centred16, "Geometry"),
        p(.layer(.positionZ), "Position Z", 17, 16, 32768, centred16, "Geometry"),
        p(.layer(.scaleX), "Scale X", 19, 16, 32768, scale16, "Geometry"),
        p(.layer(.scaleY), "Scale Y", 21, 16, 32768, scale16, "Geometry"),
        p(.layer(.fitMode), "Fit mode", 23, 8, 0, bands(width: 64, ["Fit", "Fill", "Stretch", "Native"]), "Geometry"),
        p(.layer(.rotationX), "Rotation X", 24, 16, 32768, degrees16, "Geometry"),
        p(.layer(.rotationY), "Rotation Y", 26, 16, 32768, degrees16, "Geometry"),
        p(.layer(.rotationZ), "Rotation Z", 28, 16, 32768, degrees16, "Geometry"),
        p(.layer(.red), "Red", 30, 8, 255, percent(), "Colour"),
        p(.layer(.green), "Green", 31, 8, 255, percent(), "Colour"),
        p(.layer(.blue), "Blue", 32, 8, 255, percent(), "Colour"),
        p(.layer(.brightness), "Brightness", 33, 8, 128, centred8, "Colour"),
        p(.layer(.contrast), "Contrast", 34, 8, 128, gain8, "Colour"),
        p(.layer(.saturation), "Saturation", 35, 8, 128, gain8, "Colour"),
        p(.layer(.hue), "Hue", 36, 8, 0, .curve([CurvePoint(0, 0), CurvePoint(255, 360)], unit: "°"), "Colour"),
        p(.layer(.blendMode), "Blend mode", 37, 8, 0, bands(width: 16, [
            "Normal", "Add", "Screen", "Multiply", "Subtract", "Difference", "Lighten", "Darken",
        ]), "Compositing"),
        p(.layer(.effect1), "Effect 1", 38, 8, 0, effectBands, "Effects"),
        p(.layer(.effect1A), "Effect 1 param A", 39, 8, 0, percent(), "Effects"),
        p(.layer(.effect1B), "Effect 1 param B", 40, 8, 0, percent(), "Effects"),
        p(.layer(.effect2), "Effect 2", 41, 8, 0, effectBands, "Effects"),
        p(.layer(.effect2A), "Effect 2 param A", 42, 8, 0, percent(), "Effects"),
        p(.layer(.effect2B), "Effect 2 param B", 43, 8, 0, percent(), "Effects"),
        p(.layer(.cropLeft), "Crop left", 44, 8, 0, percent(), "Crop"),
        p(.layer(.cropRight), "Crop right", 45, 8, 0, percent(), "Crop"),
        p(.layer(.cropTop), "Crop top", 46, 8, 0, percent(), "Crop"),
        p(.layer(.cropBottom), "Crop bottom", 47, 8, 0, percent(), "Crop"),
        p(.layer(.audioVolume), "Audio volume", 48, 8, 0, percent(), "Audio"),
        p(.layer(.audioPan), "Audio pan", 49, 8, 128, centred8, "Audio"),
        p(.layer(.control), "Control", 50, 8, 0, bands(width: 8, ["Idle", "Retrigger", "Resync audio", "Clear error"]), "Control"),
        p(.layer(.sync), "Sync", 51, 8, 0, syncBands, "Playback"),
    ]

    /// Layer channel 51 (DESIGN.md §23.1): band value v (1–16) covers 10v…10v+9; `LayerSync(bandValue:)` decodes it.
    static let syncBands: ParameterKind = .bands(
        [Band(from: 0, to: 9, name: "Off", value: 0)]
            + (1...2 * LayerSync.groups).map { v in
                let name = v <= LayerSync.groups ? "Master \(v)" : "Slave \(v - LayerSync.groups)"
                return Band(from: UInt8(10 * v), to: UInt8(10 * v + 9), name: name, value: v)
            }
            // Explicit, so the GDTF set "Slave 8" ends at 169 (GDTF sets run to the next set's DMXFrom − 1).
            + [Band(from: 170, to: 255, name: "Off", value: 0)],
        fallback: 0)

    static let effectBands = bands(width: 16, [
        "None", "Blur", "Pixelate", "Mirror", "Kaleidoscope", "Invert", "Strobe", "Luma key", "Chroma key", "Edge",
        "Threshold", "Tint",
    ])

    // MARK: - Master (8 channels)

    public static let master: [ParameterSpec] = [
        p(.master(.intensity), "Master intensity", 1, 16, 65535, percent16, "Intensity"),
        p(.master(.control), "Control", 3, 8, 0, bands(width: 64, ["Normal", "Freeze all", "Blackout"]), "Control"),
        p(.master(.testPattern), "Test pattern", 4, 8, 0, testPatternBands, "Control"),
        p(.master(.speed), "Master speed", 5, 16, 32768, speed16, "Playback"),
    ]

    static let testPatternBands = bands(width: 16, [
        "Off", "Grid", "Colour bars", "Blend check", "Output ID", "Crosshair", "Grey steps", "Checkerboard",
        "Grey 0 %", "Grey 25 %", "Grey 75 %", "White",
    ])

    // MARK: - Output (8 channels)

    public static let output: [ParameterSpec] = [
        p(.output(.intensity), "Output intensity", 1, 16, 65535, percent16, "Intensity"),
        p(.output(.control), "Control", 3, 8, 0, bands(width: 64, ["Normal", "Blackout", "Freeze"]), "Control"),
        p(.output(.testPattern), "Test pattern", 4, 8, 0, testPatternBands, "Control"),
        p(.output(.blend), "Blend", 5, 8, 0, .bands([Band(from: 0, to: 127, name: "On", value: 0), Band(from: 128, to: 255, name: "Raw", value: 1)], fallback: 0), "Mapping"),
        // DESIGN.md §9.10 item 3: 0 = the edited mapping, N = the output's preset N; an index, so it snaps (ch 7 morphs it)
        p(.output(.preset), "Mapping preset", 6, 8, 0, .index(max: 255), "Mapping"),
        // the morph when ch 6 changes, read at that change: 0 = cut, as Layer Dissolve (M2.5)
        p(.output(.fade), "Mapping fade", 7, 8, 0, .curve([CurvePoint(0, 0), CurvePoint(255, 25.5)], unit: "s"), "Mapping"),
    ]

    // MARK: - Timecode (8 channels, docs/timecode-out.md §2)

    /// Rate bands written out so the last one runs to 255 (as `syncBands`): no raw value falls back.
    static let rateBands: ParameterKind = .bands(
        [Band(from: 0, to: 50, name: "24", value: 0), Band(from: 51, to: 101, name: "25", value: 1), Band(from: 102, to: 152, name: "29.97 DF", value: 2),
         Band(from: 153, to: 203, name: "29.97 NDF", value: 3), Band(from: 204, to: 255, name: "30", value: 4)],
        fallback: 1)

    public static let timecode: [ParameterSpec] = [
        p(.timecode(.control), "Control", 1, 8, 0, bands(width: 64, ["Stop", "Run", "Locate", "Locate and run"]), "Control"),
        // the generator clamps a raw value above the range (`physical(fromRaw:)` does not)
        p(.timecode(.hours), "Hours", 2, 8, 1, .index(max: 23), "Time"),
        p(.timecode(.minutes), "Minutes", 3, 8, 0, .index(max: 59), "Time"),
        p(.timecode(.seconds), "Seconds", 4, 8, 0, .index(max: 59), "Time"),
        p(.timecode(.frames), "Frames", 5, 8, 0, .index(max: 29), "Time"),
        p(.timecode(.rate), "Rate", 6, 8, 51, rateBands, "Time"),
        // 231–255 take the fallback, Internal
        // 32 = the layers the engine renders (`ParameterSnapshotSlot.maxLayers`); a layer above the project's count stands
        p(.timecode(.source), "Source", 7, 8, 0, bands(width: 7, ["Internal"] + (1...32).map { "Layer \($0)" }), "Control"),
    ]

    // MARK: - Keystone (16 channels, DESIGN.md §6.4a)

    /// ±50 % of the output's width (X) or height (Y); + is right / down, 32768 = no change.
    static let offset16: ParameterKind = .curve([CurvePoint(0, -50), CurvePoint(32768, 0), CurvePoint(65535, 50)], unit: "%")

    public static let keystone: [ParameterSpec] = [
        k(.topLeftX, "Top-left X", 1), k(.topLeftY, "Top-left Y", 3), k(.topRightX, "Top-right X", 5), k(.topRightY, "Top-right Y", 7),
        k(.bottomRightX, "Bottom-right X", 9), k(.bottomRightY, "Bottom-right Y", 11), k(.bottomLeftX, "Bottom-left X", 13),
        k(.bottomLeftY, "Bottom-left Y", 15),
    ]

    private static func p(_ id: ParameterID, _ name: String, _ ch: Int, _ bits: Int, _ def: UInt16, _ kind: ParameterKind, _ group: String) -> ParameterSpec {
        ParameterSpec(id: id, name: name, channel: ch, bits: bits, defaultRaw: def, kind: kind, group: group)
    }
    private static func k(_ p: KeystoneParameter, _ name: String, _ ch: Int) -> ParameterSpec {
        ParameterSpec(id: .keystone(p), name: name, channel: ch, bits: 16, defaultRaw: 32768, kind: offset16, group: "Keystone")
    }
}
