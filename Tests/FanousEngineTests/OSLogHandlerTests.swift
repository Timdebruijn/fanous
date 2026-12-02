// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import OSLog
import Testing

@testable import FanousEngine

@Suite(.cleansTempFiles)
struct OSLogHandlerTests {
    /// A line through the engine's handler reaches the unified log under subsystem org.fanous and the file, the call's
    /// metadata winning over the logger's, and info is kept as notice.
    @Test(.offPool) func lineReachesTheUnifiedLogAndTheFile() async throws {
        let marker = UUID().uuidString
        let file = tempFile("fanous-oslog", ext: "log")
        let sink = FileLogSink(url: file)
        var logger = Logging.Logger(label: "test") { EngineLogging.handler(label: $0, level: .info, sink: sink, floor: LogFloor()) }
        logger[metadataKey: "a"] = "logger"
        logger[metadataKey: "b"] = "2"
        logger.info("unified \(marker)", metadata: ["a": "call"])
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        var found: OSLogEntryLog?
        for _ in 0..<20 where found == nil {
            found = try store.getEntries(matching: NSPredicate(format: "subsystem == 'org.fanous'"))
                .lazy.compactMap { $0 as? OSLogEntryLog }.first { $0.composedMessage.contains(marker) }
            if found == nil { try await Task.sleep(for: .milliseconds(100)) }
        }
        let entry = try #require(found)
        #expect(entry.category == "test")
        #expect(entry.composedMessage == "unified \(marker) a=call b=2")
        #expect(entry.level == .notice)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("[test] unified \(marker) a=call b=2"))
    }

    /// B42: show mode writes warnings and errors only, to every sink of the engine's handler (one file stands for all
    /// three: they share the level), with its own entered/left lines; leaving, and the stop of a restart that keeps show
    /// mode, give the handler its own level back. swift-log asks the level before it builds a line.
    @Test func showModeWritesWarningsAndAboveOnly() throws {
        let file = tempFile("fanous-showlog", ext: "log")
        let floor = LogFloor()
        let logger = Logging.Logger(label: "show") { EngineLogging.handler(label: $0, level: .info, sink: FileLogSink(url: file), floor: floor) }
        let show = ShowModeController(logger: logger, logFloor: floor)
        logger.info("before")
        show.enter()
        #expect(logger.logLevel == .warning)
        logger.info("info in show")
        logger.notice("notice in show")
        logger.warning("warning in show")
        logger.error("error in show")
        show.leave()
        #expect(logger.logLevel == .info)
        logger.info("after")
        show.enter()
        show.stop(keepingState: true)  // a restart's stop: the next start enters again (`enter(since:)`)
        #expect(logger.logLevel == .info)
        let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map { $0.split(separator: " ", maxSplits: 1)[1] }
        #expect(lines == [
            "info [show] before", "warning [show] show mode entered", "warning [show] warning in show", "error [show] error in show",
            "warning [show] show mode left", "info [show] after", "warning [show] show mode entered", "warning [show] show mode kept for the restart",
        ])
    }

    /// B42: a resume at start enters show mode with the log at its level, so the "engine start" steps are still logged
    /// (B66); `quietLog()` at the end of start lowers it to warnings, and does nothing once show mode was left.
    @Test func aResumeQuietsTheLogOnlyAtTheEndOfStart() {
        let floor = LogFloor()
        let logger = Logging.Logger(label: "show") { EngineLogging.handler(label: $0, level: .info, sink: FileLogSink(url: tempFile("fanous-resumelog", ext: "log")), floor: floor) }
        let show = ShowModeController(logger: logger, logFloor: floor)
        show.enter(since: Date(timeIntervalSinceNow: -60), quietLog: false)
        #expect(show.isOn && logger.logLevel == .info, "start steps are logged")
        show.quietLog()
        #expect(logger.logLevel == .warning)
        show.leave()
        show.quietLog()
        #expect(logger.logLevel == .info, "left before the end of start: nothing to quiet")
    }

    @Test func levels() {
        #expect(OSLogHandler.type(.trace) == .debug)
        #expect(OSLogHandler.type(.debug) == .debug)
        #expect(OSLogHandler.type(.warning) == .default)
        #expect(OSLogHandler.type(.error) == .error)
        #expect(OSLogHandler.type(.critical) == .fault)
    }
}
