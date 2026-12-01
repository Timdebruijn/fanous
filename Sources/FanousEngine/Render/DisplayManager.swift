// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import AppKit
import CoreGraphics
import Foundation
import FanousCore
import Logging

/// A connected display as the engine sees it (DESIGN.md §9.6).
public struct DisplayInfo: Sendable, Equatable {
    public var id: CGDirectDisplayID
    public var uuid: String
    public var name: String
    public var pixelWidth: Int
    public var pixelHeight: Int
    public var scale: Double
    public var hz: Double
    public var isMain: Bool
    public var isBuiltin: Bool
    public var modes: [DisplayModeConfig]
    /// In a mirror set (`CGDisplayIsInMirrorSet`): it shows another display's picture, or another shows its (B42).
    public var mirrored = false

    public var mode: DisplayModeConfig { DisplayModeConfig(width: pixelWidth, height: pixelHeight, hz: hz) }
}

/// Enumerates displays by stable identity and reports reconfigurations (hot-plug, mode changes).
@MainActor
public final class DisplayManager {
    private let logger: Logger
    private var registered = false
    private var pending: DispatchWorkItem?
    /// AppKit's screens when the last change was reported. AppKit can list a hot-plugged display's `NSScreen` after the
    /// CoreGraphics callbacks have settled; its own notification then reports the change (a window needs the screen).
    var lastScreens: [CGDirectDisplayID] = []
    private var screensObserver: NSObjectProtocol?
    /// Called on the main actor after the display set settled (300 ms after the last change).
    public var onChange: (@MainActor ([DisplayInfo]) -> Void)?

    public init(logger: Logger) { self.logger = logger }

    /// The online displays' ids. CoreGraphics only, so any thread.
    nonisolated static func onlineDisplayIDs() -> [CGDirectDisplayID] {
        var count: UInt32 = 0
        CGGetOnlineDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetOnlineDisplayList(count, &ids, &count)
        return Array(ids.prefix(Int(count)))
    }

    public static func current() -> [DisplayInfo] {
        let screens = NSScreen.screens
        return onlineDisplayIDs().compactMap { id -> DisplayInfo? in
            guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return nil }
            let mode = CGDisplayCopyDisplayMode(id)
            let screen = screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == id }
            let modes = DisplayModeMatching.offered(CGDisplayModeBackend.modes(id).map(CGDisplayModeBackend.descriptor)).map(\.config)
            var unique: [DisplayModeConfig] = []
            for m in modes where !unique.contains(m) { unique.append(m) }
            let hz = mode?.refreshRate ?? 0
            return DisplayInfo(
                id: id, uuid: CFUUIDCreateString(nil, uuid) as String, name: screen?.localizedName ?? "Display \(id)",
                pixelWidth: mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)), pixelHeight: mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id)),
                scale: Double(screen?.backingScaleFactor ?? 1), hz: hz > 0 ? hz : 60, isMain: CGDisplayIsMain(id) != 0,
                isBuiltin: CGDisplayIsBuiltin(id) != 0, modes: unique.sorted { ($0.width, $0.height, $0.hz) > ($1.width, $1.height, $1.hz) },
                mirrored: CGDisplayIsInMirrorSet(id) != 0)
        }
    }

    public func start() {
        guard !registered else { return }
        registered = true
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        CGDisplayRegisterReconfigurationCallback(displayReconfigured, pointer)
        lastScreens = Self.screenNumbers()
        // also sent for changes that leave the screen set alone (the menu bar, the Dock): only a different set reports
        screensObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) {
            [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, DisplayManager.screenNumbers() != self.lastScreens else { return }
                self.changed(flags: [])
            }
        }
    }

    static func screenNumbers() -> [CGDirectDisplayID] {
        NSScreen.screens.compactMap { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value }.sorted()
    }

    public func stop() {
        guard registered else { return }
        registered = false
        CGDisplayRemoveReconfigurationCallback(displayReconfigured, Unmanaged.passUnretained(self).toOpaque())
        if let screensObserver { NotificationCenter.default.removeObserver(screensObserver) }
        screensObserver = nil
    }

    /// Several callbacks arrive per event (begin/end per display); act once they stop coming.
    fileprivate func changed(flags: CGDisplayChangeSummaryFlags) {
        guard !flags.contains(.beginConfigurationFlag) else { return }
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let displays = Self.current()
            lastScreens = Self.screenNumbers()
            logger.warning("displays changed", metadata: ["count": "\(displays.count)", "names": "\(displays.map(\.name))"])
            onChange?(displays)
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}

private func displayReconfigured(_ display: CGDirectDisplayID, _ flags: CGDisplayChangeSummaryFlags, _ userInfo: UnsafeMutableRawPointer?) {
    guard let userInfo else { return }
    let manager = Unmanaged<DisplayManager>.fromOpaque(userInfo).takeUnretainedValue()
    MainActor.assumeIsolated { manager.changed(flags: flags) }
}
