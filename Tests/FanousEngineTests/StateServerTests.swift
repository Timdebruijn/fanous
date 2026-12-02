// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Security
import Synchronization
import Testing

@testable import FanousEngine

/// End to end over TLS: a real `HTTPSServer`, the WebSocket upgrade, hello/welcome, commands, acks, patches,
/// show lock, login cookies and a second client seeing the same revision (DESIGN.md §11.2).
@Suite(.cleansTempFiles) struct StateServerTests {

    /// Accepts the self-signed test certificate.
    final class TrustAll: NSObject, URLSessionDelegate {
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
            guard let trust = challenge.protectionSpace.serverTrust else { return (.cancelAuthenticationChallenge, nil) }
            return (.useCredential, URLCredential(trust: trust))
        }
    }

    struct Fixture {
        let server: HTTPSServer
        let stateServer: StateServer
        let store: StateStore
        let auth: RoleAuth
        let port: UInt16
        let session: URLSession

        func socket(cookie: String? = nil) -> URLSessionWebSocketTask {
            var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(port)/ws")!)
            if let cookie { request.setValue("\(RoleAuth.cookieName)=\(cookie)", forHTTPHeaderField: "Cookie") }
            let task = session.webSocketTask(with: request)
            task.resume()
            return task
        }

        func post(_ path: String, _ body: String) async throws -> HTTPURLResponse {
            var request = URLRequest(url: URL(string: "https://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = "POST"
            request.httpBody = Data(body.utf8)
            let (_, response) = try await session.data(for: request)
            return response as! HTTPURLResponse
        }
    }

    static func makeIdentity() throws -> TLSIdentity {
        // the key through its DER file form and back, as `TLSIdentity.load` reads it on every restart of an unsigned build
        var error: Unmanaged<CFError>?
        let keyData = try #require(SecKeyCopyExternalRepresentation(try makeKey(), &error) as Data?)
        let key = try #require(SecKeyCreateWithData(keyData as CFData, TLSIdentity.keyAttributes as CFDictionary, &error))
        let (certificate, der) = try TLSIdentity.makeCertificate(privateKey: key, hostnames: ["localhost"], ipAddresses: ["127.0.0.1"])
        let identity = try #require(SecIdentityCreate(nil, certificate, key))
        return TLSIdentity(identity: identity, certificateDER: der, storage: .file)
    }

    static func start() async throws -> Fixture {
        let (store, auth) = testStore()
        let stateServer = StateServer(store: store, auth: auth, caps: ["schema": 1], logger: testLogger)
        let routes = try testRoutes(store: store, auth: auth).routes  // the engine's own `/api/login`
        let server = try HTTPSServer(port: 0, identity: try makeIdentity(), webRoot: URL(fileURLWithPath: "/nonexistent"), logger: testLogger) {
            routes.handle($0)
        }
        server.upgradeRoute = { stateServer.upgrade($0) }
        server.start()
        await waitUntil { server.boundPort != nil }
        let port = try #require(server.boundPort)
        let session = URLSession(configuration: .ephemeral, delegate: TrustAll(), delegateQueue: nil)
        return Fixture(server: server, stateServer: stateServer, store: store, auth: auth, port: port, session: session)
    }

    static func receive(_ task: URLSessionWebSocketTask) async throws -> JSONValue {
        switch try await task.receive() {
        case .string(let text): return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        case .data(let data): return ["binary": .number(Double(data.count))]
        @unknown default: return .null
        }
    }

    /// Reads messages until one with `t == type` arrives (patches and acks may interleave).
    static func receive(_ task: URLSessionWebSocketTask, until type: String) async throws -> JSONValue {
        for _ in 0..<10 {
            let message = try await receive(task)
            if message["t"]?.string == type { return message }
        }
        throw CommandError("timeout", "no \(type) message")
    }

    @Test func helloCommandsPatchesAndLock() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1,"role":"programmer"}"#))
        let welcome = try await Self.receive(a, until: "welcome")
        #expect(welcome["role"]?.string == "programmer")
        #expect(welcome["rev"]?.int == 0)
        #expect(welcome["project"]?["showLock"]?.bool == false)
        #expect(welcome["caps"]?["schema"]?.int == 1)

        let b = f.socket()
        try await b.send(.string(#"{"t":"hello","clientId":"b","schema":1}"#))
        #expect(try await Self.receive(b, until: "welcome")["role"]?.string == "monitor")

        try await a.send(.string(#"{"t":"cmd","id":"c1","name":"project.set","args":{"path":"/name","value":"Tour"}}"#))
        let ack = try await Self.receive(a, until: "ack")
        #expect(ack["id"]?.string == "c1")
        #expect(ack["ok"]?.bool == true)
        #expect(ack["rev"]?.int == 1)
        let patchForB = try await Self.receive(b, until: "patch")
        #expect(patchForB["rev"]?.int == 1)
        #expect(patchForB["ops"]?.array?.first?["value"]?.string == "Tour")

        try await b.send(.string(#"{"t":"cmd","id":"m1","name":"show.lock"}"#))
        let forbidden = try await Self.receive(b, until: "ack")
        #expect(forbidden["ok"]?.bool == false)
        #expect(forbidden["error"]?["code"]?.string == "forbidden")

        try await a.send(.string(#"{"t":"cmd","id":"c2","name":"show.lock"}"#))
        #expect(try await Self.receive(a, until: "ack")["ok"]?.bool == true)
        try await a.send(.string(#"{"t":"cmd","id":"c3","name":"project.set","args":{"path":"/name","value":"Nope"}}"#))
        let locked = try await Self.receive(a, until: "ack")
        #expect(locked["error"]?["code"]?.string == "showLocked")
        #expect(f.store.project["name"]?.string == "Tour")

        try await a.send(.string(#"{"t":"snapshot"}"#))
        let snapshot = try await Self.receive(a, until: "snapshot")
        #expect(snapshot["project"]?["showLock"]?.bool == true)
        #expect(snapshot["rev"]?.int == 2)

        try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:0.0.0"}"#))
        let sub = try await Self.receive(a, until: "sub")
        #expect(sub["id"]?.int != nil)
        // a refused preview (no renderer here) names its stream, so the client settles the waiting request (B62)
        try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"jpeg"}"#))
        let refused = try await Self.receive(a, until: "error")
        #expect(refused["code"]?.string == "noPreview")
        #expect(refused["stream"]?.string == "preview")
        #expect(refused["id"]?.int != nil && refused["id"]?.int != sub["id"]?.int)

        a.cancel(with: .normalClosure, reason: nil)
        b.cancel(with: .normalClosure, reason: nil)
        await waitUntil { f.store.clientCount == 0 }
        #expect(f.store.clientCount == 0)
    }

    @Test func dmxMonitorTimerFollowsTheSubscriptions() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let changes = Mutex<[Bool]>([])
        f.stateServer.onDMXActive = { on in changes.withLock { $0.append(on) } }
        let a = f.socket(), b = f.socket()
        for (task, name) in [(a, "a"), (b, "b")] {
            try await task.send(.string(#"{"t":"hello","clientId":"\#(name)","schema":1}"#))
            _ = try await Self.receive(task, until: "welcome")
        }
        #expect(changes.withLock { $0 }.isEmpty, "no subscription, no timer")
        try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:0.0.0"}"#))
        let id = try #require(try await Self.receive(a, until: "sub")["id"]?.int)
        try await b.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:0.0.0"}"#))
        _ = try await Self.receive(b, until: "sub")
        #expect(changes.withLock { $0 } == [true], "started once, with the first subscription")
        try await a.send(.string(#"{"t":"unsub","id":\#(id)}"#))
        try await Task.sleep(for: .milliseconds(200))
        #expect(changes.withLock { $0 } == [true], "b still watches")
        b.cancel(with: .normalClosure, reason: nil)
        await waitUntil { changes.withLock { $0.count } >= 2 }
        #expect(changes.withLock { $0 } == [true, false], "stopped with the last one (closing the socket counts)")
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// A connection holds at most `dmxStreamLimit` DMX monitor streams (B285): the next is refused with `tooManyStreams`
    /// and holds nothing; an unsub frees a place. On main every `sub dmx` was taken.
    @Test func dmxStreamsPerConnectionAreCapped() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await Self.receive(a, until: "welcome")
        var first: Int?
        for _ in 0..<StateServer.dmxStreamLimit {
            try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:9.9.9"}"#))
            let id = try #require(try await Self.receive(a, until: "sub")["id"]?.int)
            first = first ?? id
        }
        try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:9.9.9"}"#))
        let refused = try await Self.receive(a)
        #expect(refused["t"]?.string == "error" && refused["code"]?.string == "tooManyStreams")
        #expect(refused["stream"]?.string == "dmx" && refused["id"]?.int != nil)
        #expect(f.stateServer.dmxSubscriptions().count == StateServer.dmxStreamLimit)
        try await a.send(.string(#"{"t":"unsub","id":\#(try #require(first))}"#))
        try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:9.9.9"}"#))
        #expect(try await Self.receive(a)["t"]?.string == "sub")
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// The DMX monitor looks a universe up once per tick, also one never received (B285): 10 000 subscriptions to it
    /// cost one lookup, where the loop on main synced onto the DMX queue once per subscription.
    @Test func dmxFramesLookEachUniverseUpOnce() {
        let lookups = Mutex(0)
        let frames = Engine.dmxFrames(Array(repeating: "artnet:9.9.9", count: 10_000) + ["artnet:0.0.0", "nonsense"]) { id in
            lookups.withLock { $0 += 1 }
            return id == UniverseID(.artnet, 0) ? [1, 2, 3] : nil
        }
        #expect(lookups.withLock { $0 } == 2, "one per universe that parses, a miss included")
        #expect(frames == ["artnet:0.0.0": [1, 2, 3]])
    }

    /// An `unsub` id that is not a stream id (negative, past UInt32, fractional, huge) is ignored like an unknown id
    /// (no reply) instead of trapping the engine (B261); a valid `unsub` still ends its stream.
    @Test func unsubWithAnIdOutsideUInt32IsIgnored() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await Self.receive(a, until: "welcome")
        try await a.send(.string(#"{"t":"sub","stream":"dmx","universe":"artnet:0.0.0"}"#))
        let id = try #require(try await Self.receive(a, until: "sub")["id"]?.int)
        // 2^32 + id would end the live stream under a truncating conversion
        for bad in ["-1", "4294967296", "\(4_294_967_296 + id)", "1.5", "1e99", "99999"] {
            try await a.send(.string(#"{"t":"unsub","id":\#(bad)}"#))
        }
        try await a.send(.string(#"{"t":"snapshot"}"#))
        #expect(try await Self.receive(a)["t"]?.string == "snapshot", "no reply to any of them, and the connection lives")
        #expect(f.stateServer.dmxSubscriptions().count == 1)
        try await a.send(.string(#"{"t":"unsub","id":\#(id)}"#))
        await waitUntil { f.stateServer.dmxSubscriptions().isEmpty }
        #expect(f.stateServer.dmxSubscriptions().isEmpty)
        a.cancel(with: .normalClosure, reason: nil)
    }

    @Test func loginCookieUnlocksProtectedRole() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        try f.auth.setPassword("secret", for: .programmer)

        let anonymous = f.socket()
        try await anonymous.send(.string(#"{"t":"hello","clientId":"x","schema":1,"role":"programmer"}"#))
        #expect(try await Self.receive(anonymous, until: "welcome")["role"]?.string == "operator")
        anonymous.cancel(with: .normalClosure, reason: nil)

        #expect(try await f.post("/api/login", #"{"role":"programmer","password":"wrong"}"#).statusCode == 401)
        let ok = try await f.post("/api/login", #"{"role":"programmer","password":"secret"}"#)
        #expect(ok.statusCode == 204)
        let setCookie = try #require(ok.value(forHTTPHeaderField: "Set-Cookie"))
        let cookie = String(setCookie.dropFirst(RoleAuth.cookieName.count + 1).prefix { $0 != ";" })
        #expect(cookie.count == 64)

        let programmer = f.socket(cookie: cookie)
        try await programmer.send(.string(#"{"t":"hello","clientId":"p","schema":1,"role":"programmer"}"#))
        #expect(try await Self.receive(programmer, until: "welcome")["role"]?.string == "programmer")
        programmer.cancel(with: .normalClosure, reason: nil)
    }

    /// B332: JSON nested 480 deep, sent before authentication to `/api/login` and as a WebSocket message before `hello`,
    /// overflowed the 512 KB stack of the connection's queue while it was decoded and took the engine down (a debug build
    /// from about 300 levels, a release build from about 450). Now both are refused and the server lives.
    @Test func deeplyNestedJSONBeforeAuthIsRefused() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let deep = String(repeating: "[", count: 480) + String(repeating: "]", count: 480)
        #expect(try await f.post("/api/login", #"{"role":"# + deep + "}").statusCode == 400)
        let task = f.socket()
        try await task.send(.string(#"{"t":"hello","a":"# + deep + "}"))
        #expect(try await Self.receive(task, until: "error")["code"]?.string == "badMessage")
        try await task.send(.string(#"{"t":"hello","clientId":"x","schema":1}"#))
        #expect(try await Self.receive(task, until: "welcome")["t"]?.string == "welcome", "the connection lives")
        task.cancel(with: .normalClosure, reason: nil)
    }

    @Test func wrongSchemaAndUnknownPathAreRefused() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let task = f.socket()
        try await task.send(.string(#"{"t":"hello","clientId":"x","schema":2}"#))
        let error = try await Self.receive(task, until: "error")
        #expect(error["code"]?.string == "schema")
        var request = URLRequest(url: URL(string: "wss://127.0.0.1:\(f.port)/nope")!)
        request.timeoutInterval = 5
        let bad = f.session.webSocketTask(with: request)
        bad.resume()
        await #expect(throws: Error.self) { try await bad.receive() }
    }

    /// Cross-site WebSocket hijacking: a page on another origin must not get a socket that carries the session cookie.
    /// No Origin is the shell app; a browser always sends one, and it must name this host and port.
    @Test func upgradeAcceptsOnlyTheSameOrigin() throws {
        let (store, auth) = testStore()
        let server = StateServer(store: store, auth: auth, caps: ["schema": 1], logger: testLogger)
        func upgrade(host: String = "127.0.0.1:8443", origin: String?) throws -> StateServer.Connection? {
            let head = "GET /ws HTTP/1.1\r\nHost: \(host)\r\n" + (origin.map { "Origin: \($0)\r\n" } ?? "") + "\r\n"
            return server.upgrade(try #require(try HTTPRequest.parse(Array(head.utf8))).request)
        }
        #expect(try upgrade(origin: "https://127.0.0.1:8443") != nil)
        #expect(try upgrade(origin: nil) != nil)
        #expect(try upgrade(host: "fanous.local:8443", origin: "https://Fanous.LOCAL:8443") != nil)
        #expect(try upgrade(host: "[::1]:8443", origin: "https://[::1]:8443") != nil)  // URL.host drops the brackets
        #expect(try upgrade(origin: "https://evil.example") == nil)
        #expect(try upgrade(origin: "https://evil.example:8443") == nil)
        #expect(try upgrade(origin: "https://127.0.0.1:9443") == nil)
        #expect(try upgrade(origin: "https://127.0.0.1") == nil)
        #expect(try upgrade(origin: "null") == nil)
    }

    /// B287: `show.mode true` runs the readiness checks (2 s here) off the connection's queue, so a `cue.go` sent behind
    /// it on the same connection runs at once and its ack comes first; the show mode ack still waits for the checks and
    /// carries their outcome. Before, the GO waited the whole 2 s behind them. A leave keeps its place in the order.
    @Test func aGoIsNotHeldUpByShowModeReadiness() async throws {
        let f = try await Self.start()
        defer { f.server.stop() }
        let wentAt = Mutex<ContinuousClock.Instant?>(nil)
        var hooks = ShowCommands.Hooks.noop
        hooks.go = {
            wentAt.withLock { $0 = .now }
            return true
        }
        hooks.showMode = { on in
            if on { Thread.sleep(forTimeInterval: 2) }
            return on ? ["outputs"] : []
        }
        ShowCommands.register(on: f.store, hooks: hooks)
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1,"role":"operator"}"#))
        _ = try await Self.receive(a, until: "welcome")
        try await a.send(.string(#"{"t":"cmd","id":"s1","name":"show.mode","args":{"on":true}}"#))
        let sent = ContinuousClock.now
        try await a.send(.string(#"{"t":"cmd","id":"g1","name":"cue.go"}"#))
        let first = try await Self.receive(a, until: "ack")
        let second = try await Self.receive(a, until: "ack")
        #expect(first["id"]?.string == "g1" && second["id"]?.string == "s1", "the GO's ack first")
        #expect(second["ok"]?.bool == false && second["error"]?["code"]?.string == "notReady", "the checks' outcome: \(second)")
        let delay = try #require(wentAt.withLock { $0 }) - sent
        #expect(delay < .seconds(1), "the GO ran \(delay) after it was sent")

        // a leave behind an entry waits for it, and the next command waits for the leave: it may be one show mode refuses
        try await a.send(.string(#"{"t":"cmd","id":"s2","name":"show.mode","args":{"on":true}}"#))
        try await a.send(.string(#"{"t":"cmd","id":"s3","name":"show.mode","args":{"on":false}}"#))
        try await a.send(.string(#"{"t":"cmd","id":"g2","name":"cue.go"}"#))
        var order: [String] = []
        for _ in 0..<3 { order.append(try await Self.receive(a, until: "ack")["id"]?.string ?? "?") }
        #expect(order == ["s2", "s3", "g2"], "the entry, then the leave, then the GO")
        a.cancel(with: .normalClosure, reason: nil)
    }
}

/// The StateServerTests that need the GPU or a decoder: local and self-hosted runs only (scripts/test.sh --hosted leaves them out).
@Suite(.cleansTempFiles) struct StateServerGPUTests {
    /// B62: the client matches preview replies to its requests by order, so a refused request must be answered in its
    /// turn, with its own stream id and `stream`, and must leave no subscription behind.
    @Test func previewRepliesComeInRequestOrderAndARefusalKeepsNoSubscription() async throws {
        let f = try await StateServerTests.start()
        defer { f.server.stop() }
        let rig = try PreviewHubTests.Rig()  // a hub that previews "canvas" and "output:1"
        f.stateServer.preview = rig.hub
        let connection = Mutex<StateServer.Connection?>(nil)
        f.server.upgradeRoute = { [stateServer = f.stateServer] request in
            let handler = stateServer.upgrade(request)
            connection.withLock { $0 = handler }
            return handler
        }
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await StateServerTests.receive(a, until: "welcome")
        for target in ["canvas", "output:99", "output:1"] {
            try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"jpeg","target":"\#(target)"}"#))
        }
        var replies: [JSONValue] = []
        while replies.count < 3 {
            let message = try await StateServerTests.receive(a)
            if ["sub", "error"].contains(message["t"]?.string) { replies.append(message) }
        }
        #expect(replies.map { $0["t"]?.string } == ["sub", "error", "sub"])
        #expect(replies.map { $0["target"]?.string } == ["canvas", nil, "output:1"])
        #expect(replies[1]["code"]?.string == "badTarget" && replies[1]["stream"]?.string == "preview")
        let ids = replies.compactMap { $0["id"]?.int }
        #expect(ids.count == 3 && Set(ids).count == 3, "every reply has its own stream id: \(ids)")
        let table = try #require(connection.withLock { $0 }).subscriptions.withLock { $0 }
        #expect(Set(table.keys) == [UInt32(ids[0]), UInt32(ids[2])], "the refused id is not subscribed")
        #expect(!rig.hub.targets.contains("output:99"))
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// B301: past `PreviewSize.maxStreamers` with nothing to share, a preview is refused with `tooManyStreams`, in the
    /// shape of any refused preview (its stream id and `stream`), and keeps no subscription.
    @Test func aPreviewPastTheStreamerLimitIsRefused() async throws {
        let f = try await StateServerTests.start()
        defer { f.server.stop() }
        let rig = try PreviewHubTests.LimitRig().rig  // outputs on canvas 1, canvas 2 and 3 exist
        f.stateServer.preview = rig.hub
        for width in [320, 960, 1280] {
            for target in ["output:1", "output:2"] { try rig.hub.attach(target: target, width: width, connection: rig.connection(), stream: 1, jpeg: true) { _, _, _ in } }
        }
        try rig.hub.attach(target: "output:4", width: 320, connection: rig.connection(), stream: 1, jpeg: true) { _, _, _ in }
        #expect(rig.hub.keys.count + 1 == PreviewSize.maxStreamers)
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await StateServerTests.receive(a, until: "welcome")
        try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"jpeg","target":"canvas:3"}"#))
        var reply: JSONValue = .null
        while !["sub", "error"].contains(reply["t"]?.string) { reply = try await StateServerTests.receive(a) }
        #expect(reply["t"]?.string == "error" && reply["code"]?.string == "tooManyStreams" && reply["stream"]?.string == "preview" && reply["id"]?.int != nil)
        #expect(!rig.hub.targets.contains("canvas:3"))
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// An H.264 subscription gets `sub`, then the `stream` description (avcC) before any frame, now that the encoder is
    /// made by the first H.264 subscriber (B66).
    @Test func anAVCSubscriptionGetsSubThenTheStreamDescription() async throws {
        let f = try await StateServerTests.start()
        defer { f.server.stop() }
        let rig = try PreviewHubTests.Rig()
        f.stateServer.preview = rig.hub
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await StateServerTests.receive(a, until: "welcome")
        try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"avc"}"#))
        let ticks = Task {
            for i in 0..<3000 where !Task.isCancelled {
                rig.compositor.tick(target: 100 + Double(i) / 60, drawable: nil)
                try? await Task.sleep(for: .milliseconds(16))
            }
        }
        defer { ticks.cancel() }
        var seen: [String] = []
        var sub: JSONValue = .null, stream: JSONValue = .null
        for _ in 0..<200 where seen.count < 3 {
            let message = try await StateServerTests.receive(a)
            if message["binary"] != nil { seen.append("frame") }
            if message["t"]?.string == "sub" { (sub, seen) = (message, seen + ["sub"]) }
            if message["t"]?.string == "stream" { (stream, seen) = (message, seen + ["stream"]) }
        }
        #expect(seen == ["sub", "stream", "frame"])
        #expect(sub["codec"]?.string == "avc")
        #expect(stream["id"]?.int == sub["id"]?.int)
        #expect(stream["codec"]?.string?.hasPrefix("avc1.42") == true, "Baseline")
        #expect(stream["w"]?.int == sub["w"]?.int && stream["h"]?.int == sub["h"]?.int)

        // re-subscribing after the encoder was released gets a description every time. Race-sensitive: a frame of the
        // released session delivered after the release used to leave its avcC behind, and the next session's
        // identical parameter sets then sent none (2 in 30 before the fix)
        var id = try #require(sub["id"]?.int)
        for round in 0..<10 {
            try await a.send(.string(#"{"t":"unsub","id":\#(id)}"#))
            try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"avc"}"#))
            var gotSub = false, gotStream = false
            for _ in 0..<200 where !gotStream {
                let message = try await StateServerTests.receive(a)
                if message["t"]?.string == "sub" { (id, gotSub) = (message["id"]?.int ?? id, true) }
                if gotSub, message["t"]?.string == "stream", message["id"]?.int == id { gotStream = true }
            }
            #expect(gotStream, "round \(round): no stream description after re-subscribing")
        }
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// B32: `w` picks the size class; the reply says the size the stream has (the target's shape, 16:9 here).
    @Test func previewSubTakesAWantedWidthAndRepliesWithTheStreamSize() async throws {
        let f = try await StateServerTests.start()
        defer { f.server.stop() }
        let rig = try PreviewHubTests.Rig()
        f.stateServer.preview = rig.hub
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await StateServerTests.receive(a, until: "welcome")
        for w in ["", #","w":300"#, #","w":1e300"#, #","w":-5"#] {
            try await a.send(.string(#"{"t":"sub","stream":"preview","codec":"jpeg","target":"output:1"\#(w)}"#))
        }
        var sizes: [[Int]] = []
        while sizes.count < 4 {
            let message = try await StateServerTests.receive(a)
            if message["t"]?.string == "sub" { sizes.append([message["w"]?.int ?? 0, message["h"]?.int ?? 0]) }
        }
        #expect(sizes == [[640, 360], [320, 180], [1280, 720], [320, 180]])
        a.cancel(with: .normalClosure, reason: nil)
    }

    /// B29: `sub {stream:"thumbs"}` is answered like the other subs (stream id, cell width, rate) and subscribes this
    /// connection to the one thumbnail producer; `unsub` ends it; without a renderer it is refused with its stream named.
    @Test func thumbsSubIsAnsweredAndUnsubEndsIt() async throws {
        let f = try await StateServerTests.start()
        defer { f.server.stop() }
        let a = f.socket()
        try await a.send(.string(#"{"t":"hello","clientId":"a","schema":1}"#))
        _ = try await StateServerTests.receive(a, until: "welcome")
        try await a.send(.string(#"{"t":"sub","stream":"thumbs"}"#))
        let refused = try await StateServerTests.receive(a, until: "error")
        #expect(refused["code"]?.string == "noPreview" && refused["stream"]?.string == "thumbs" && refused["id"]?.int != nil)

        let rig = try PreviewHubTests.Rig()
        let thumbnails = try ThumbnailStreamer(context: rig.context, compositor: rig.compositor)
        rig.hub.thumbnails = thumbnails
        f.stateServer.preview = rig.hub
        try await a.send(.string(#"{"t":"sub","stream":"thumbs"}"#))
        let sub = try await StateServerTests.receive(a, until: "sub")
        #expect(sub["stream"]?.string == "thumbs" && sub["w"]?.int == 160 && sub["fps"]?.int == 4)
        let id = try #require(sub["id"]?.int)
        #expect(thumbnails.hasSubscribers && thumbnails.wantsFrames)
        try await a.send(.string(#"{"t":"unsub","id":\#(id)}"#))
        await waitUntil { !thumbnails.hasSubscribers }
        #expect(!thumbnails.hasSubscribers && !thumbnails.wantsFrames, "nobody wants thumbnails: no atlas pass")
        a.cancel(with: .normalClosure, reason: nil)
    }
}
