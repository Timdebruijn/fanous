// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Synchronization
import Testing

@testable import FanousEngine

struct HTTPSServerLogTests {
    final class Lines: Sendable {
        let all = Mutex<[String]>([])
        /// The level each message was last logged at, by message (B42: show mode writes warnings and errors only).
        let levels = Mutex<[String: Logger.Level]>([:])
    }

    struct Capture: LogHandler {
        let lines: Lines
        var logLevel: Logger.Level = .debug
        var metadata: Logger.Metadata = [:]
        subscript(metadataKey key: String) -> Logger.Metadata.Value? {
            get { metadata[key] }
            set { metadata[key] = newValue }
        }
        /// The message, then the metadata as sorted `key=value` pairs.
        func log(event: LogEvent) {
            let pairs = (event.metadata ?? [:]).sorted { $0.key < $1.key }.map { " \($0.key)=\($0.value)" }.joined()
            lines.all.withLock { $0.append("\(event.message)\(pairs)") }
            lines.levels.withLock { $0[event.message.description] = event.level }
        }
    }

    /// The request line in the debug log carries the path only: the web UI takes a token as `?token=`.
    @Test func debugLineLeavesTheQueryOut() async throws {
        let lines = Lines()
        let logger = Logger(label: "test") { _ in Capture(lines: lines) }
        let server = try HTTPSServer(
            port: 0, identity: try StateServerTests.makeIdentity(), webRoot: URL(fileURLWithPath: "/nonexistent"), logger: logger
        ) { _ in .text(200, "ok") }
        server.start()
        defer { server.stop() }
        await waitUntil { server.boundPort != nil }
        let port = try #require(server.boundPort)
        let session = URLSession(configuration: .ephemeral, delegate: StateServerTests.TrustAll(), delegateQueue: nil)
        _ = try await session.data(from: URL(string: "https://127.0.0.1:\(port)/api/state?token=secret-4711")!)
        let logged = lines.all.withLock { $0 }
        #expect(logged.contains { $0.contains("GET /api/state") })
        #expect(!logged.contains { $0.contains("secret-4711") })
    }

    /// B42: a warning about a client that comes and goes is written at most once a minute per address.
    @Test func peerLinesAreOncePerMinutePerAddress() {
        var lines = PeerLines()
        let due = [lines.due("10.0.0.2", now: 100), lines.due("10.0.0.2", now: 159), lines.due("10.0.0.3", now: 159), lines.due("10.0.0.2", now: 160)]
        #expect(due == [true, false, true, true], "the second 10.0.0.2 line within the minute is held; another address is not")
        // a source cycling addresses within the minute: the table is cleared at its cap instead of growing
        var cycling = PeerLines()
        for i in 0..<(PeerLines.cap * 3) { _ = cycling.due("10.1.\(i / 256).\(i % 256)", now: 200) }
        #expect(cycling.count <= PeerLines.cap)
    }
}
