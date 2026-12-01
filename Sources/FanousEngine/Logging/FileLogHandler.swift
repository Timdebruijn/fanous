// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import Synchronization

/// Appends log lines to one file; rotates once to `.1` past `maxBytes`.
public final class FileLogSink: @unchecked Sendable {
    private let url: URL
    private let maxBytes: UInt64
    private let lock = NSLock()
    private var handle: FileHandle?

    public init(url: URL, maxBytes: UInt64 = 10_000_000) {
        self.url = url
        self.maxBytes = maxBytes
    }

    func write(_ line: String) {
        lock.withLock {
            do {
                if handle == nil { handle = try open() }
                if let size = try handle?.seekToEnd(), size > maxBytes {
                    try handle?.close()
                    handle = nil
                    let rotated = url.appendingPathExtension("1")
                    try? FileManager.default.removeItem(at: rotated)
                    try FileManager.default.moveItem(at: url, to: rotated)
                    handle = try open()
                }
                try handle?.write(contentsOf: Data(line.utf8))
            } catch {
                FileHandle.standardError.write(Data("log file error: \(error)\n".utf8))
            }
        }
    }

    private func open() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        return handle
    }
}

public struct FileLogHandler: LogHandler {
    public var logLevel: Logger.Level = .info
    public var metadata: Logger.Metadata = [:]
    private let label: String
    private let sink: FileLogSink

    public init(label: String, sink: FileLogSink) {
        self.label = label
        self.sink = sink
    }

    public subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { metadata[key] }
        set { metadata[key] = newValue }
    }

    public func log(event: LogEvent) {
        let suffix = metadata.suffix(with: event.metadata)
        let stamp = Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(Date())
        sink.write("\(stamp) \(event.level) [\(label)] \(event.message)\(suffix)\n")
    }
}

public enum EngineLogging {
    /// stderr + unified log + rotating file. Call once, before the first Logger is created.
    public static func bootstrap(fileURL: URL, level: Logger.Level = .info) {
        let sink = FileLogSink(url: fileURL)
        LoggingSystem.bootstrap { handler(label: $0, level: level, sink: sink, floor: .shared) }
    }

    /// The handler `bootstrap` gives every logger (tests: the process is bootstrapped once, so they pass their own floor).
    static func handler(label: String, level: Logger.Level, sink: FileLogSink, floor: LogFloor) -> any LogHandler {
        var stderr = StreamLogHandler.standardError(label: label)
        stderr.logLevel = level
        var unified = OSLogHandler(label: label)
        unified.logLevel = level
        var file = FileLogHandler(label: label, sink: sink)
        file.logLevel = level
        return FloorLogHandler(inner: MultiplexLogHandler([stderr, unified, file]), floor: floor)
    }
}

/// Show mode's log level (DESIGN.md §14, B42): while `quiet`, no sink (stderr, the unified log, the file) writes a line
/// below `warning`; off, each writes at its own level again (info, or debug with `FANOUS_LOG=debug`).
public final class LogFloor: Sendable {
    /// The one `bootstrap` uses; the engine's show mode sets it.
    public static let shared = LogFloor()
    let quiet = Atomic<Bool>(false)
    public init() {}
}

/// In front of the three sinks: swift-log asks `logLevel` before it builds a line, so a line below the floor costs one
/// relaxed atomic load, no lock and no allocation (hot paths log too).
struct FloorLogHandler: LogHandler {
    var inner: MultiplexLogHandler
    let floor: LogFloor

    var logLevel: Logger.Level {
        get { floor.quiet.load(ordering: .relaxed) ? max(inner.logLevel, .warning) : inner.logLevel }
        set { inner.logLevel = newValue }
    }

    var metadata: Logger.Metadata {
        get { inner.metadata }
        set { inner.metadata = newValue }
    }

    var metadataProvider: Logger.MetadataProvider? {
        get { inner.metadataProvider }
        set { inner.metadataProvider = newValue }
    }

    subscript(metadataKey key: String) -> Logger.Metadata.Value? {
        get { inner[metadataKey: key] }
        set { inner[metadataKey: key] = newValue }
    }

    func log(event: LogEvent) { inner.log(event: event) }
}

extension Logger.Metadata {
    /// This metadata with the event's over it, as a line's " key=value …" suffix sorted by its text; "" when there is none.
    func suffix(with event: Logger.Metadata?) -> String {
        let merged = merging(event ?? [:]) { $1 }
        return merged.isEmpty ? "" : " " + merged.map { "\($0.key)=\($0.value)" }.sorted().joined(separator: " ")
    }
}
