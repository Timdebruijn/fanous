// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Testing

@testable import FanousEngine

/// The REST routes' role gates (DESIGN.md §11, B25) as a table: method, path, credentials → status. Operator and
/// programmer have passwords, monitor is open (a usual install), so "nobody" is granted monitor. Each row's comment says
/// which regression it catches; a nil status is a path the routes decline (the static files answer it).
@Suite(.cleansTempFiles) struct RESTAuthTests {
    enum Who: String, Sendable {
        case nobody, monitor, `operator`, programmer, token, wrongToken
        /// No credentials on an engine where every role is open.
        case nobodyAllOpen
    }

    struct Row: Sendable, CustomTestStringConvertible {
        var method: String
        var target: String
        var who: Who
        var status: Int?
        var body = ""
        var testDescription: String { "\(method) \(target) as \(who) → \(status.map(String.init) ?? "nil")" }
        init(_ method: String, _ target: String, _ who: Who, _ status: Int?, body: String = "") {
            (self.method, self.target, self.who, self.status, self.body) = (method, target, who, status, body)
        }
    }

    struct Fixture {
        let routes: RESTRoutes
        let dir: URL
        let auth: RoleAuth
        var cookies: [Who: String] = [:]

        init(allOpen: Bool = false, locked: Bool = false) throws {
            auth = RoleAuth(settingsURL: nil, shellTokenURL: tempFile("shell-token"), iterations: 1000, logger: testLogger)
            (routes, dir) = try testRoutes(store: testStore().store, auth: auth)
            if locked { _ = try routes.store.execute("show.lock", role: .programmer).get() }
            guard !allOpen else { return }
            try auth.setPassword("op", for: .operator)
            try auth.setPassword("prog", for: .programmer)
            cookies[.monitor] = try auth.login(role: .monitor, password: "", from: "setup-monitor")
            cookies[.operator] = try auth.login(role: .operator, password: "op", from: "setup-operator")
            cookies[.programmer] = try auth.login(role: .programmer, password: "prog", from: "setup-programmer")
        }

        func request(_ method: String, _ target: String, _ who: Who, body: String = "", from address: String = "client") throws -> HTTPRequest {
            var head = "\(method) \(target) HTTP/1.1\r\nHost: a\r\n"
            if let cookie = cookies[who] { head += "Cookie: theme=dark; \(RoleAuth.cookieName)=\(cookie)\r\n" }
            if who == .token { head += "Authorization: Bearer \(try #require(auth.shellToken))\r\n" }
            if who == .wrongToken { head += "Authorization: Bearer \(String(repeating: "0", count: 64))\r\n" }
            var request = try #require(try HTTPRequest.parse(Array((head + "\r\n").utf8))).request
            request.body = Array(body.utf8)
            request.remoteAddress = address
            return request
        }

        func respond(_ row: Row) throws -> HTTPResponse? { routes.handle(try request(row.method, row.target, row.who, body: row.body)) }
    }

    func check(_ row: Row, _ fixture: Fixture? = nil) throws {
        let fixture = try fixture ?? Fixture(allOpen: row.who == .nobodyAllOpen)
        let response = try fixture.respond(row)
        #expect(response?.status == row.status, "\(row.testDescription): \(response.map { String(decoding: $0.body, as: UTF8.self) } ?? "nil")")
    }

    static let job = UUID().uuidString

    @Test(arguments: [
        // job lists carry file paths: dropping the operator gate on GET hands them to a monitor or anyone
        Row("GET", "/api/ingest", .nobody, 403),
        Row("GET", "/api/ingest", .monitor, 403),
        Row("GET", "/api/ingest", .wrongToken, 403),  // a bearer that is not the shell token must not count
        // the gate is operator, not programmer: raising it breaks the operator's Media screen
        Row("GET", "/api/ingest", .operator, 200),
        Row("GET", "/api/ingest", .token, 200),
        // queueing a job reads any file the engine can read: dropping the programmer gate lets lower roles do it
        Row("POST", "/api/ingest", .nobody, 403, body: "{}"),
        Row("POST", "/api/ingest", .monitor, 403, body: "{}"),
        Row("POST", "/api/ingest", .operator, 403, body: "{}"),
        Row("POST", "/api/ingest", .wrongToken, 403, body: "{}"),
        // past the gate the body is checked (400): the programmer cookie, the shell token and an open programmer pass
        Row("POST", "/api/ingest", .programmer, 400, body: "{}"),
        Row("POST", "/api/ingest", .token, 400, body: "{}"),
        Row("POST", "/api/ingest", .nobodyAllOpen, 400, body: "{}"),
        // cancel and remove share the POST gate
        Row("POST", "/api/ingest/\(job)/cancel", .operator, 403),
        Row("POST", "/api/ingest/\(job)/remove", .monitor, 403),
        Row("POST", "/api/ingest/\(job)/cancel", .programmer, 200),
        // a small upload goes through the route: the programmer gate keeps lower roles from writing into the library
        Row("PUT", "/api/upload/1/clip.mov", .monitor, 403, body: "x"),
        Row("PUT", "/api/upload/1/clip.mov", .operator, 403, body: "x"),
        Row("PUT", "/api/upload/1/clip.mov", .programmer, 202, body: "x"),
    ])
    func ingest(_ row: Row) throws { try check(row) }

    /// A large upload streams to `_incoming/` before the route runs; the sink is its only gate (nil: the server
    /// answers 413 and reads no body).
    @Test(arguments: [(Who.nobody, false), (.monitor, false), (.operator, false), (.wrongToken, false), (.programmer, true), (.token, true)])
    func uploadSink(_ who: Who, accepted: Bool) throws {
        let f = try Fixture()
        // dropping the role check lets any client fill the disk under the library root
        #expect((f.routes.uploadTarget(try f.request("PUT", "/api/upload/1/clip.mov", who)) != nil) == accepted)
    }

    /// B171: a locked show refuses the library writes as the WebSocket refuses a configuration command, 409 with its
    /// text; without the check, New folder, Import and Transcode changed the library under a locked show. Cancel and
    /// remove (they take load off the show) and Rescan (it reads what is on disk anyway) stay allowed; the role gate
    /// comes first.
    @Test(arguments: [false, true])
    func showLockCoversLibraryWrites(_ locked: Bool) throws {
        let f = try Fixture(locked: locked)
        let source = f.dir.appending(path: "clip.png")
        try Data([0]).write(to: source)
        let refused = 409
        func status(_ method: String, _ target: String, _ who: Who = .programmer, body: String = "") throws -> Int? {
            try f.respond(Row(method, target, who, nil, body: body))?.status
        }
        #expect(try status("POST", "/api/library/folder", body: #"{"number": 1, "name": "Intro"}"#) == (locked ? refused : 200))
        #expect(FileManager.default.fileExists(atPath: f.dir.appending(path: "library/001_Intro").path) == !locked)
        #expect(try status("POST", "/api/ingest", body: #"{"source": "\#(source.path)", "folder": 2}"#) == (locked ? refused : 202))
        #expect(try status("PUT", "/api/upload/3/clip.mov", body: "x") == (locked ? refused : 202))
        #expect(try status("POST", "/api/ingest", .token, body: "{}") == (locked ? refused : 400), "the shell token is no way past the lock")
        #expect(try status("POST", "/api/ingest", .operator, body: "{}") == 403, "the role gate first")
        let response = try #require(try f.respond(Row("PUT", "/api/upload/3/clip.mov", .programmer, nil, body: "x")))
        if locked { #expect(String(decoding: response.body, as: UTF8.self) == CommandError.showLocked.message) }
        // a large upload: refused before its body (the sink names no file), and one locked while it streamed is removed
        let upload = try f.request("PUT", "/api/upload/3/big.mov", .programmer)
        let target = f.routes.uploadTarget(upload)
        #expect((target == nil) == locked)
        let streamed = f.dir.appending(path: "streamed.mov")
        try Data([0]).write(to: streamed)
        #expect(f.routes.uploaded(upload, file: streamed).status == (locked ? refused : 202))
        #expect(FileManager.default.fileExists(atPath: streamed.path) == !locked)
        // what takes load off the show or only reads the disk
        let job = UUID()
        #expect(try status("POST", "/api/ingest/\(job)/cancel") == 200)
        #expect(try status("POST", "/api/ingest/\(job)/remove") == 200)
        #expect(try status("POST", "/api/library/rescan", .operator) == 202)
        #expect(try status("GET", "/api/ingest", .operator) == 200)
        // the exception is the cancel and remove routes only, not an upload whose name ends in them
        #expect(try status("PUT", "/api/upload/3/x/cancel", body: "x") == (locked ? refused : 202))
    }

    @Test(arguments: [
        // GET reaches the method check before the gate: 405, not 403, whoever asks
        Row("GET", "/api/library/folder", .nobody, 405),
        // creating folders under the root is programmer work: dropping the gate lets lower roles do it
        Row("POST", "/api/library/folder", .nobody, 403, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .monitor, 403, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .operator, 403, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .wrongToken, 403, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .programmer, 200, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .token, 200, body: #"{"number": 1, "name": "Intro"}"#),
        Row("POST", "/api/library/folder", .programmer, 400, body: #"{"number": 256, "name": "Intro"}"#),
        // B305: each rescan walks the whole root; a GET (a link, a crawler) or a client without a role must not start one
        Row("GET", "/api/library/rescan", .operator, 405),
        Row("POST", "/api/library/rescan", .nobody, 403),
        Row("POST", "/api/library/rescan", .monitor, 403),
        Row("POST", "/api/library/rescan", .wrongToken, 403),
        // the gate is operator, not programmer: raising it greys out the operator's Rescan button
        Row("POST", "/api/library/rescan", .operator, 202),
        Row("POST", "/api/library/rescan", .token, 202),
        Row("POST", "/api/library/rescan", .nobodyAllOpen, 202),
        Row("GET", "/api/library", .nobody, 200),
    ])
    func library(_ row: Row) throws { try check(row) }

    /// B305: rescan requests in a burst start one rescan, debounced with the FSEvents ones (a rescan per request let any
    /// client keep the disk busy).
    @Test func rescanRequestsAreDebounced() async throws {
        let f = try Fixture()
        let library = f.routes.library()
        library.start()
        defer { library.stop() }
        // the setup's own FSEvents can still start a rescan after start: the baseline is taken after 1.5 s without one
        var scans = library.rescans.load(ordering: .relaxed)
        var quietSince = ContinuousClock.now
        let settle = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now - quietSince < .milliseconds(1500), ContinuousClock.now < settle {
            try await Task.sleep(for: .milliseconds(50))
            let now = library.rescans.load(ordering: .relaxed)
            if now != scans { (scans, quietSince) = (now, .now) }
        }
        for _ in 0..<20 { _ = try f.respond(Row("POST", "/api/library/rescan", .operator, 202)) }
        #expect(await waitUntil { library.rescans.load(ordering: .relaxed) > scans }, "the request rescans")
        try await Task.sleep(for: .milliseconds(1000))  // the 0.5 s debounce, twice
        #expect(library.rescans.load(ordering: .relaxed) - scans == 1)
    }

    /// Below operator `/api/library` has no absolute paths (B25): dropping the redaction shows a monitor the root.
    @Test(arguments: [(Who.nobody, true), (.monitor, true), (.wrongToken, true), (.operator, false), (.programmer, false), (.token, false)])
    func libraryRootRedacted(_ who: Who, redacted: Bool) throws {
        let f = try Fixture()
        let response = try #require(f.routes.handle(try f.request("GET", "/api/library", who)))
        let root = try JSONDecoder().decode(JSONValue.self, from: Data(response.body))["root"]?.string
        #expect(root == (redacted ? "" : f.dir.appending(path: "library").path))
    }

    @Test(arguments: [
        // the engine log names files, hosts and errors: dropping the programmer gate shows it to lower roles
        Row("GET", "/api/logs", .nobody, 403),
        Row("GET", "/api/logs", .monitor, 403),
        Row("GET", "/api/logs", .operator, 403),
        Row("GET", "/api/logs", .wrongToken, 403),
        Row("GET", "/api/logs", .programmer, 200),
        Row("GET", "/api/logs?download=1", .token, 200),
    ])
    func logs(_ row: Row) throws {
        let f = try Fixture()
        try Data("engine log\n".utf8).write(to: f.dir.appending(path: "fanousd.log"))
        try check(row, f)
    }

    @Test(arguments: [
        Row("GET", "/api/login", .nobody, 405),  // a GET must not log in (cookies, links)
        Row("POST", "/api/login", .nobody, 400, body: "{}"),
        Row("POST", "/api/login", .nobody, 400, body: #"{"role": "admin", "password": "x"}"#),
        Row("POST", "/api/login", .nobody, 401, body: #"{"role": "programmer", "password": "wrong"}"#),  // a wrong password must not give a session
        Row("POST", "/api/login", .nobody, 401, body: #"{"role": "operator"}"#),  // nor a missing one
        Row("POST", "/api/login", .nobody, 204, body: #"{"role": "programmer", "password": "prog"}"#),
        Row("POST", "/api/login", .nobody, 204, body: #"{"role": "monitor"}"#),  // an open role needs no password
        Row("GET", "/api/logout", .programmer, 405),
        Row("POST", "/api/logout", .programmer, 204),
    ])
    func login(_ row: Row) throws { try check(row) }

    /// 5 logins a minute per address (RoleAuth.loginsPerMinute): the 6th is 429 even with the right password, another
    /// address is not limited. Dropping the 429 mapping turns the limit into a 401 a password guesser cannot tell apart.
    @Test func sixthLoginIs429() throws {
        let f = try Fixture()
        func login(_ password: String, from address: String) throws -> HTTPResponse? {
            f.routes.handle(try f.request("POST", "/api/login", .nobody, body: #"{"role": "programmer", "password": "\#(password)"}"#, from: address))
        }
        for _ in 0..<5 { #expect(try login("wrong", from: "10.0.0.9")?.status == 401) }
        #expect(try login("prog", from: "10.0.0.9")?.status == 429)
        #expect(try login("prog", from: "10.0.0.10")?.status == 204)
    }

    /// `GET /api/live` needs no role, so it is served from the feed's last snapshot while that is fresh (B285); on main
    /// every request built one on the DMX queue.
    @Test func liveIsServedFromTheFeedsSnapshot() throws {
        let f = try Fixture()
        func internals() throws -> JSONValue? {
            let response = try #require(f.routes.handle(try f.request("GET", "/api/live", .nobody)))
            return try JSONDecoder().decode(JSONValue.self, from: Data(response.body))["internalValues"]?["Layer 1"]
        }
        _ = f.routes.dmx.snapshot()  // the feed's
        f.routes.dmx.setUI(.layer(1), .layer(.intensity), raw: 77)
        f.routes.dmx.queue.sync {}
        #expect(try internals() == nil, "the feed's snapshot, from before the value")
        _ = f.routes.dmx.snapshot()
        #expect(try internals()?.array?.first?["raw"]?.int == 77)
        #expect(f.routes.dmx.recentSnapshot(maxAge: -1).internalValues["Layer 1"]?.first?.raw == 77, "a stale one is made anew")
    }

    /// The shell token as a bearer names the programmer (B177), else the cookie names the session's role; a wrong token falls through to null.
    @Test(arguments: [(Who.nobody, nil), (.monitor, "monitor"), (.operator, "operator"), (.programmer, "programmer"), (.token, "programmer"), (.wrongToken, nil)] as [(Who, String?)])
    func session(_ who: Who, role: String?) throws {
        let f = try Fixture()
        let response = try #require(f.routes.handle(try f.request("GET", "/api/session", who)))
        let body = try JSONDecoder().decode(JSONValue.self, from: Data(response.body))
        #expect(body["role"]?.string == role)
        #expect(body["open"] == ["monitor"])
    }

    @Test(arguments: [
        Row("GET", "/api/thumbnail/abc.jpg", .nobody, 200),  // any role: the library screen shows them to a monitor
    // the `/` and `..` checks back each other up: only with both dropped would `../secret.jpg` serve the file next to the cache
        Row("GET", "/api/thumbnail/..%2Fsecret.jpg", .nobody, 404),
        Row("GET", "/api/thumbnail/%2E%2E%2Fsecret.jpg", .nobody, 404),  // not percent-decoded: no such file in the cache
        Row("GET", "/api/thumbnail/../secret.jpg", .nobody, 404),
        Row("GET", "/api/thumbnail/sub/abc.jpg", .nobody, 404),
        Row("GET", "/api/thumbnail/secret.txt", .nobody, 404),  // only .jpg
    ])
    func thumbnail(_ row: Row) throws {
        let f = try Fixture()
        try FileManager.default.createDirectory(at: f.dir.appending(path: "thumbnails"), withIntermediateDirectories: true)
        try Data([0xFF, 0xD8]).write(to: f.dir.appending(path: "thumbnails/abc.jpg"))
        try Data("outside".utf8).write(to: f.dir.appending(path: "secret.jpg"))
        try Data("outside".utf8).write(to: f.dir.appending(path: "thumbnails/secret.txt"))
        try check(row, f)
    }

    /// Ungated routes: anyone gets them. A row fails when a route drops out of the switch (the static files answer 404
    /// or 405) or when a gate is added to a route monitoring tools read without a session.
    @Test(arguments: [
        Row("GET", "/healthz", .nobody, 200),
        Row("HEAD", "/healthz", .nobody, 200),  // the server strips the body; the route answers HEAD like GET
        Row("POST", "/healthz", .nobody, 200),  // no method check on the read-only routes
        Row("GET", "/metrics", .nobody, 200),
        Row("GET", "/api/metrics", .nobody, 200),
        Row("GET", "/api/live", .nobody, 200),
        Row("GET", "/api/patch", .nobody, 200),
        Row("GET", "/api/gdtf", .nobody, 200),
        Row("GET", "/api/channel-map.md", .nobody, 200),
        Row("GET", "/api/channel-map.json", .nobody, 200),
        // not a route: the static files answer (a catch-all here would hide the web UI)
        Row("GET", "/api/nope", .programmer, nil),
        Row("GET", "/index.html", .nobody, nil),
        Row("GET", "/api/library/x", .nobody, nil),
    ])
    func open(_ row: Row) throws { try check(row) }
}
