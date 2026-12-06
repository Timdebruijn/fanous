// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Testing

@testable import FanousEngine

@Suite(.cleansTempFiles)
struct RoleAuthTests {

    static func makeAuth(persist: Bool = false) -> (RoleAuth, URL) {
        let directory = try! tempDir("auth")
        let auth = RoleAuth(
            settingsURL: persist ? directory.appending(path: "settings.json") : nil, shellTokenURL: directory.appending(path: "shell-token"),
            iterations: 1000, logger: testLogger)
        return (auth, directory)
    }

    @Test func openRolesNeedNoPassword() throws {
        let (auth, _) = Self.makeAuth()
        #expect(auth.isOpen(.programmer))
        #expect(auth.grant(requested: .programmer, sessionRole: nil) == .programmer)
        let cookie = try auth.login(role: .operator, password: "", from: "10.0.0.1")
        #expect(auth.role(forCookie: cookie) == .operator)
        auth.logout(cookie: cookie)
        #expect(auth.role(forCookie: cookie) == nil)
    }

    @Test func passwordsPersistAndVerify() throws {
        let (auth, directory) = Self.makeAuth(persist: true)
        try auth.setPassword("correct horse", for: .programmer)
        #expect(!auth.isOpen(.programmer))
        #expect(auth.verify("correct horse", for: .programmer))
        #expect(!auth.verify("wrong", for: .programmer))
        #expect(auth.grant(requested: .programmer, sessionRole: nil) == .operator, "falls back to the highest open role")
        #expect(throws: RoleAuth.LoginError.wrongPassword) { try auth.login(role: .programmer, password: "wrong", from: "10.0.0.2") }
        let cookie = try auth.login(role: .programmer, password: "correct horse", from: "10.0.0.2")
        #expect(auth.grant(requested: .programmer, sessionRole: auth.role(forCookie: cookie)) == .programmer)
        #expect(auth.grant(requested: .operator, sessionRole: auth.role(forCookie: cookie)) == .operator)

        let settings = MachineSettings.load(from: directory.appending(path: "settings.json"))
        #expect(settings.passwords["programmer"]?.iterations == 1000)
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.appending(path: "settings.json").path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let reloaded = RoleAuth(settingsURL: directory.appending(path: "settings.json"), shellTokenURL: nil, iterations: 1000, logger: testLogger)
        #expect(reloaded.verify("correct horse", for: .programmer))
        try reloaded.setPassword(nil, for: .programmer)
        #expect(reloaded.isOpen(.programmer))
    }

    @Test func monitorStaysOpenWhenOthersAreProtected() throws {
        let (auth, _) = Self.makeAuth()
        try auth.setPassword("a", for: .programmer)
        try auth.setPassword("b", for: .operator)
        #expect(auth.grant(requested: .programmer, sessionRole: nil) == .monitor)
        try auth.setPassword("c", for: .monitor)
        #expect(auth.grant(requested: .monitor, sessionRole: nil) == nil)
    }

    @Test func emptyPasswordAndEmptySaltAreRefusedWithoutATrap() throws {
        // B330: an empty buffer may have a nil baseAddress; CommonCrypto must still answer, and pbkdf2 must not trap
        #expect(RoleAuth.pbkdf2("", salt: Data(repeating: 1, count: 16), iterations: 1000).count == 32)
        #expect(RoleAuth.pbkdf2("pw", salt: Data(), iterations: 1000).count == 32)
        #expect(RoleAuth.pbkdf2("", salt: Data(), iterations: 1000).count == 32)
        let (auth, file) = try Self.settingsAuth(nil)
        try auth.setPassword("op", for: .operator)
        #expect(!auth.verify("", for: .operator))
        #expect(throws: RoleAuth.LoginError.wrongPassword) { try auth.login(role: .operator, password: "", from: "10.0.0.9") }
        // a hand-edited record with an empty salt
        var edited = try Self.raw(file)
        try edited.set(.string(""), at: "/passwords/operator/salt")
        try JSONEncoder().encode(edited).write(to: file)
        let fresh = RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger)
        #expect(!fresh.isOpen(.operator))
        #expect(!fresh.verify("", for: .operator) && !fresh.verify("op", for: .operator))
    }

    @Test func loginIsRateLimitedPerAddress() throws {
        let (auth, _) = Self.makeAuth()
        try auth.setPassword("pw", for: .programmer)
        for _ in 0..<RoleAuth.loginsPerMinute {
            #expect(throws: RoleAuth.LoginError.wrongPassword) { try auth.login(role: .programmer, password: "x", from: "10.0.0.3") }
        }
        #expect(throws: RoleAuth.LoginError.rateLimited) { try auth.login(role: .programmer, password: "pw", from: "10.0.0.3") }
        // another address is unaffected
        _ = try auth.login(role: .programmer, password: "pw", from: "10.0.0.4")
    }

    @Test func shellTokenIsCreatedOnceWithMode600() throws {
        let (auth, directory) = Self.makeAuth()
        let token = try #require(auth.shellToken)
        #expect(token.count == 64)
        let file = directory.appending(path: "shell-token")
        #expect(try String(contentsOf: file, encoding: .utf8) == token)
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)
        let again = RoleAuth(settingsURL: nil, shellTokenURL: file, iterations: 1000, logger: testLogger)
        #expect(again.shellToken == token)
        try again.setPassword("pw", for: .programmer)
        #expect(again.grant(requested: .programmer, sessionRole: again.role(forToken: token)) == .programmer)
        #expect(again.grant(requested: .programmer, sessionRole: again.role(forToken: "nope")) == .operator)
        let wrong = String(token.dropLast()) + (token.last == "0" ? "1" : "0")  // differs from the token in its last character (B84)
        #expect(again.role(forToken: wrong) == nil)
    }

    /// A fresh directory with `settings.json` holding `contents` (none: no file), and a `RoleAuth` that loaded it.
    static func settingsAuth(_ contents: String?) throws -> (RoleAuth, URL) {
        let (_, directory) = makeAuth()
        let file = directory.appending(path: "settings.json")
        if let contents { try Data(contents.utf8).write(to: file) }
        return (RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger), file)
    }

    static func raw(_ file: URL) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file)) }

    @Test func writesKeepUnknownFields() throws {
        let (auth, file) = try Self.settingsAuth(#"{"future": [1, "x"], "sync": {"port": 48900, "mode": "fast"}}"#)
        try auth.setPassword("pw", for: .operator)
        let sync = try auth.setSync(["target": "127.0.0.1:48901"])
        #expect(sync.port == 48900 && sync.target == "127.0.0.1:48901")
        let raw = try Self.raw(file)
        #expect(raw["future"] == [1, "x"], "an unknown top-level field survives")
        #expect(raw["sync"] == ["port": 48900, "target": "127.0.0.1:48901", "mode": "fast"], "an unknown sync field survives")
        #expect(raw["passwords"]?["operator"]?["iterations"] == 1000)
        #expect(auth.verify("pw", for: .operator) && !auth.verify("x", for: .operator))
        #expect(MachineSettings.load(from: file).sync?.target == "127.0.0.1:48901", "the file the engine reads at start has it")
        try auth.setPassword(nil, for: .operator)
        #expect(try Self.raw(file)["passwords"] == [:], "clearing removes the record")
        #expect(try Self.raw(file)["future"] == [1, "x"])
        #expect(auth.isOpen(.operator))
    }

    @Test func handEditAfterLoadSurvivesTheNextWrite() throws {
        // unreadable at start (machine settings start empty), fixed by hand while the engine runs
        let (auth, file) = try Self.settingsAuth(#"{"passwords": "#)
        let (other, otherFile) = try Self.settingsAuth(nil)
        try other.setPassword("hand", for: .programmer)
        var edited = try Self.raw(otherFile)
        try edited.set("x", at: "/note")
        try edited.set(["prot": 1], at: "/oscFeedback")
        try edited.set(["interface": "en0", "port": 48950], at: "/sync")
        try JSONEncoder().encode(edited).write(to: file)

        let sync = try auth.setSync(["target": "127.0.0.1:48951"])
        #expect(sync.interface == "en0" && sync.port == 48950 && sync.target == "127.0.0.1:48951", "what is applied merges the file")
        #expect(MachineSettings.load(from: file).sync == sync)
        try auth.setPassword("pw", for: .operator)
        let raw = try Self.raw(file)
        #expect(raw["passwords"]?["programmer"] == edited["passwords"]?["programmer"], "the hand-set password record is kept")
        #expect(raw["note"] == "x" && raw["oscFeedback"] == ["prot": 1], "unknown and misspelled fields are kept")
        #expect(raw["sync"] == ["interface": "en0", "port": 48950, "target": "127.0.0.1:48951"], "the hand-edited port survives a target-only sync.set")
        #expect(MachineSettings.load(from: file).passwords.keys.sorted() == ["operator", "programmer"])
    }

    @Test func handEditedPasswordsTakeEffectAtTheNextWrite() throws {
        // B82: the copy in memory takes the passwords of the file as written by any command
        let (auth, file) = try Self.settingsAuth(nil)
        try auth.setPassword("op", for: .operator)
        let (other, otherFile) = try Self.settingsAuth(nil)
        try other.setPassword("hand", for: .programmer)
        var edited = try Self.raw(file)
        try edited.set(try #require(Self.raw(otherFile)["passwords"]?["programmer"]), at: "/passwords/programmer")
        try JSONEncoder().encode(edited).write(to: file)
        #expect(auth.isOpen(.programmer), "not before a write")
        _ = try auth.setSync(["port": 48980])
        #expect(!auth.isOpen(.programmer) && auth.verify("hand", for: .programmer) && !auth.verify("x", for: .programmer))
        #expect(auth.verify("op", for: .operator) && !auth.verify("x", for: .operator))

        var removed = try Self.raw(file)
        try removed.remove(at: "/passwords/operator")
        try JSONEncoder().encode(removed).write(to: file)
        _ = try auth.setSync(["port": 48981])
        #expect(auth.isOpen(.operator), "a record removed by hand opens the role, as at the next start")

        try auth.setPassword("op", for: .operator)
        var badRecord = try Self.raw(file)
        try badRecord.set("junk", at: "/passwords/admin")
        try JSONEncoder().encode(badRecord).write(to: file)
        _ = try auth.setSync(["port": 48982])
        #expect(auth.verify("hand", for: .programmer) && auth.verify("op", for: .operator) && !auth.isOpen(.operator),
                "passwords that do not decode keep the copy in memory")

        var broken = try Self.raw(file)
        try broken.set("oops", at: "/passwords")
        let brokenData = try JSONEncoder().encode(broken)
        try brokenData.write(to: file)
        let refusal = "passwords in settings.json could not be read; fix it first"
        #expect(throws: RoleAuth.UnreadableSettings(description: refusal)) { try auth.setPassword("mon", for: .monitor) }
        #expect(throws: RoleAuth.UnreadableSettings(description: refusal)) { _ = try auth.setSync(["port": 48983]) }
        #expect(try Data(contentsOf: file) == brokenData, "the file is left untouched")
        #expect(!auth.isOpen(.programmer) && !auth.isOpen(.operator) && auth.isOpen(.monitor), "a refused write opens no role")
    }

    @Test(arguments: [0, -1, Int(UInt32.max) + 1, MachineSettings.PasswordRecord.maxIterations + 1])
    func outOfRangeIterationsMakePasswordsUnreadable(_ iterations: Int) throws {
        // B93: such a record trapped in pbkdf2 at the next login or stalled the role's logins
        let (auth, file) = try Self.settingsAuth(nil)
        try auth.setPassword("op", for: .operator)
        var edited = try Self.raw(file)
        try edited.set(.number(Double(iterations)), at: "/passwords/operator/iterations")
        try JSONEncoder().encode(edited).write(to: file)
        #expect(MachineSettings.load(from: file).problems.contains { $0.hasPrefix("passwords:") && $0.contains("iterations") })
        _ = try auth.setSync(["port": 48990])
        #expect(auth.verify("op", for: .operator) && !auth.verify("x", for: .operator), "the copy in memory is kept")
        let fresh = RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger)
        #expect(fresh.isOpen(.operator), "the next start reads no passwords: every role is open until the file is fixed")
    }

    @Test func unparsableFileIsNotOverwritten() throws {
        // the last nests 65 deep (past `JSONValue.depthLimit`): written back, about 170 levels killed the engine (B332)
        let deep = #"{"deep": "# + String(repeating: "[", count: JSONValue.depthLimit) + String(repeating: "]", count: JSONValue.depthLimit) + "}"
        for contents in [#"{"passwords": "#, "[]", "\u{FF}", deep] {
            let (auth, file) = try Self.settingsAuth(contents)
            #expect(throws: RoleAuth.UnreadableSettings.self) { try auth.setPassword("pw", for: .programmer) }
            #expect(throws: RoleAuth.UnreadableSettings.self) { try auth.setSync(["port": 48960]) }
            #expect(try Data(contentsOf: file) == Data(contents.utf8), "the file is left untouched")
            #expect(auth.isOpen(.programmer), "a refused write changes nothing in memory")
            #expect("\(RoleAuth.UnreadableSettings())" == "settings.json could not be read; fix or remove it first")
        }
    }

    @Test func missingFileIsCreatedWithOnlyTheWrittenField() throws {
        let (auth, file) = try Self.settingsAuth(nil)
        #expect(try auth.setSync(["target": "broadcast"]) == SyncSettings())
        #expect(try Self.raw(file) == ["sync": ["target": "broadcast"]])
        let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
        #expect(permissions == 0o600)

        let (other, otherFile) = try Self.settingsAuth(nil)
        try other.setPassword("pw", for: .monitor)
        #expect(try Self.raw(otherFile).object?.keys.sorted() == ["passwords"])
        #expect(try Self.raw(otherFile)["passwords"]?.object?.keys.sorted() == ["monitor"])
    }

    @Test func settingsAreOwnerOnlyFromTheStart() throws {
        // B83: written to a temporary file created 0600 and renamed into place, never chmod-ed after the write
        let (auth, file) = try Self.settingsAuth(nil)
        let directory = file.deletingLastPathComponent()
        func mode(_ url: URL) throws -> Int? { try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int }
        func entries() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted() }
        try auth.setPassword("pw", for: .programmer)
        #expect(try mode(file) == 0o600, "a new file")
        _ = try auth.setSync(["port": 48970])
        #expect(try mode(file) == 0o600, "an existing file")
        #expect(try entries() == ["settings.json", "shell-token"], "no temporary file is left")

        let fresh = directory.appending(path: "fresh")
        try RoleAuth.writePrivately(Data("x".utf8), to: fresh)
        #expect(try mode(fresh) == 0o600, "the helper alone, with no chmod after it")
        let blocked = directory.appending(path: "blocked")
        try FileManager.default.createDirectory(at: blocked.appending(path: "inside"), withIntermediateDirectories: true)
        #expect(throws: (any Error).self) { try RoleAuth.writePrivately(Data("x".utf8), to: blocked) }
        #expect(try entries() == ["blocked", "fresh", "settings.json", "shell-token"], "a failed write leaves no temporary file")
    }

    @Test func cookieParsing() throws {
        var request = try #require(try HTTPRequest.parse(Array("GET /ws HTTP/1.1\r\nCookie: theme=dark; fanous_session=abc123; other=1\r\n\r\n".utf8))).request
        #expect(RoleAuth.cookie(in: request) == "abc123")
        request.headers = []
        #expect(RoleAuth.cookie(in: request) == nil)
        #expect(RoleAuth.cookieHeader("v").hasPrefix("fanous_session=v; Path=/; Secure; HttpOnly; SameSite=Strict"))
    }

    /// B406: settings.json `audio.offsetMs`, field by field like `sync`: out of range or not a number keeps 0 and is
    /// reported; a broken `audio` takes no other field with it.
    @Test func theAVOffsetComesFromTheSettingsFile() throws {
        func decode(_ json: String) throws -> MachineSettings { try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8)) }
        #expect(try decode(#"{"audio": {"offsetMs": 45.5}}"#).audio?.offsetMs == 45.5)
        #expect(try decode(#"{}"#).audio == nil)
        let far = try decode(#"{"audio": {"offsetMs": 300}}"#)
        #expect(far.audio?.offsetMs == 0 && far.problems.count == 1 && far.problems[0].hasPrefix("audio.offsetMs"), "\(far.problems)")
        let text = try decode(#"{"audio": {"offsetMs": "late"}}"#)
        #expect(text.audio?.offsetMs == 0 && text.problems.count == 1)
        let broken = try decode(#"{"audio": 7, "sync": {"port": 9000}}"#)
        #expect(broken.audio == nil && broken.sync?.port == 9000 && broken.problems.count == 1)
        let written = try JSONEncoder().encode(try decode(#"{"audio": {"offsetMs": -20}}"#))
        #expect(try decode(String(decoding: written, as: UTF8.self)).audio?.offsetMs == -20, "round trip without a hand-written encoder")
    }
}
