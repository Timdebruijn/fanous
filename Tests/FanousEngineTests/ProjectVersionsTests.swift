// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// B23: project versions in `versions/` and the commands that make, list, restore and delete them.
@Suite(.cleansTempFiles)
struct ProjectVersionsTests {
    final class ShowModeFlag: Sendable {
        let on = Atomic<Bool>(false)
    }

    struct Fixture {
        var store: StateStore
        var versions: ProjectVersions
        var flag: ShowModeFlag
        /// The temporary folder holding `versions/` (and, for the traversal test, a `project.json` beside it).
        var base: URL
        var directory: URL { versions.directory }
    }

    static func make() -> Fixture {
        let base = tempFile("fanous-versions")
        let (store, _) = testStore(outputs: 0)
        let versions = ProjectVersions(directory: base.appending(path: "versions"), logger: testLogger)
        let flag = ShowModeFlag()
        versions.registerCommands(on: store, showModeOn: { flag.on.load(ordering: .relaxed) })
        return Fixture(store: store, versions: versions, flag: flag, base: base)
    }

    /// An unreadable project file is kept next to itself before the fresh project's autosave would write over it.
    @Test func anUnreadableProjectFileIsSetAside() throws {
        let file = tempFile("fanous-project", ext: "json")
        #expect(try ProjectDocument.setAside(file) == nil)  // no file, nothing to keep
        let garbage = Data("{\"schema\": 2, \"patch\": []}".utf8)  // reads as JSON, is another schema
        try garbage.write(to: file)
        #expect(ProjectDocument.load(from: file) == nil)
        let aside = try #require(try ProjectDocument.setAside(file, now: Date(timeIntervalSince1970: 1793786400)))
        #expect(aside.lastPathComponent == file.lastPathComponent + ".unreadable-20261104T100000.000Z")
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try Data(contentsOf: aside) == garbage)
        try FileManager.default.removeItem(at: aside)
    }

    /// B281: the kinds of damage a crash, a full disk, a hand edit or a downgrade leave in `project.json`. `tooDeep` (B332):
    /// nested past `JSONValue.depthLimit` (200 levels under `/ui`), which an engine of before the limit crashed on at start
    /// (from about 180 levels, encoding the start version on a 512 KB GCD thread).
    enum Damage: CaseIterable, Sendable { case truncated, otherSchema, empty, newerSchema, tooDeep }

    static func damaged(_ project: JSONValue, _ damage: Damage) throws -> Data {
        let data = try JSONEncoder().encode(project)
        var other = project
        switch damage {
        case .truncated: return data.prefix(data.count / 2)
        case .empty: return Data()
        case .otherSchema: try other.set(0, at: "/schema")
        case .newerSchema: try other.set(2, at: "/schema")
        case .tooDeep:
            // spliced in as text: neither a write nor JSONEncoder may build it (the test's own stack)
            try other.set("DEEP", at: "/ui/deep")
            let text = String(decoding: try JSONEncoder().encode(other), as: UTF8.self)
            let deep = String(repeating: #"{"a":"#, count: 200) + "1" + String(repeating: "}", count: 200)
            return Data(text.replacingOccurrences(of: #""DEEP""#, with: deep).utf8)
        }
        return try JSONEncoder().encode(other)
    }

    /// B281: an unreadable project at start runs the newest version that restores, says so for readiness and keeps the
    /// file byte for byte. Everything lives in a temporary folder: no engine runs, nothing reaches the real home.
    @Test(arguments: Damage.allCases) func anUnreadableProjectStartsOnTheNewestVersion(_ damage: Damage) throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json")
        _ = try f.versions.save(f.store.project, name: "Engine start", automatic: true, now: Date(timeIntervalSince1970: 1_795_000_000))
        _ = try f.store.execute("project.set", args: ["path": "/name", "value": "Doors"], role: .programmer).get()
        _ = try f.store.execute("layers.setCount", args: ["count": 6], role: .programmer).get()
        let newest = try f.versions.save(f.store.project, name: "Show mode", automatic: true, now: Date(timeIntervalSince1970: 1_795_000_600))
        let bytes = try Self.damaged(f.store.project, damage)
        try bytes.write(to: file)

        let start = f.versions.startProject(from: file, now: Date(timeIntervalSince1970: 1_795_001_000))
        #expect(start.project?["name"]?.string == "Doors")
        #expect(start.project?["layerCount"]?.int == 6)
        #expect(start.project == (try f.versions.document(id: newest.id)))
        let aside = f.base.appending(path: "project.json.unreadable-20261118T112320.000Z")
        #expect(try Data(contentsOf: aside) == bytes, "the damaged file is kept byte for byte")
        #expect(ProjectDocument.load(from: file) == start.project, "project.json is the version now, so a second restart finds it")
        let problem = try #require(start.problem)
        #expect(problem.contains("running project \"Doors\" from version \"Show mode\""))
        #expect(problem.contains(aside.lastPathComponent))
        #expect(problem.contains("newer Fanous (schema 2)") == (damage == .newerSchema), "a downgrade is named, not called damage")
        #expect(problem.hasSuffix(damage == .newerSchema ? "go back to the newer Fanous and put \(aside.lastPathComponent) back as project.json with the engine stopped." : "A repaired file goes back as project.json with the engine stopped."))
        #expect(problem.hasPrefix("At the start of 2026-11-18T"), "the notice says when it happened, also after a repair by hand")
        #expect(start.saves && start.fromVersion)
        #expect(f.versions.list().count == 2, "the fallback writes no version")

        // the notice outlives a restart (project.json reads now) until the item is acknowledged, which removes it
        let again = f.versions.startProject(from: file)
        #expect(again.project == start.project && again.problem == problem && !again.fromVersion)
        try ProjectVersions.markNoticeSeen(true, file: ProjectVersions.noticeFile(for: file), text: problem)
        #expect(f.versions.startProject(from: file).problem == nil)
    }

    /// B281: the notice is on disk before the file is kept aside or saved over, so whatever point a crash hits, the next
    /// start either finds the damaged `project.json` again (and falls back again) or a notice that says what it runs.
    @Test func theNoticeIsWrittenBeforeTheFilesChange() throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json"), notice = ProjectVersions.noticeFile(for: file)
        _ = try f.versions.save(f.store.project, name: "Periodic", automatic: true)
        try Data("{".utf8).write(to: file)
        let atSave = Mutex<String?>(nil)
        let start = f.versions.startProject(from: file) { project, url in
            atSave.withLock { $0 = try? String(contentsOf: notice, encoding: .utf8) }  // a crash right after the save sees this
            try ProjectDocument.save(project, to: url)
        }
        #expect(atSave.withLock { $0 } == start.problem, "the notice of the version branch is in place before the save")
        let next = f.versions.startProject(from: file)
        #expect(next.project == start.project && next.problem == start.problem)

        // no version: the notice says "a new project runs" before the file moves
        for id in f.versions.list().map(\.id) { try FileManager.default.removeItem(at: f.directory.appending(path: id + ".json")) }
        try Data("{".utf8).write(to: file)
        let empty = f.versions.startProject(from: file, now: Date(timeIntervalSince1970: 1_795_002_000))
        #expect(empty.problem?.contains("no version restores; a new project runs") == true)
        #expect(try String(contentsOf: notice, encoding: .utf8) == empty.problem)
        #expect(f.versions.startProject(from: file).problem == empty.problem, "a crash before the first autosave: no file, the notice still tells")
    }

    @Test func aDamagedNewestVersionFallsBackToTheOneBefore() throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json")
        _ = try f.store.execute("project.set", args: ["path": "/name", "value": "Doors"], role: .programmer).get()
        _ = try f.versions.save(f.store.project, name: "Periodic", automatic: true, now: Date(timeIntervalSince1970: 1_795_000_000))
        var noLayers = f.store.project
        try noLayers.set(0, at: "/layerCount")  // reads, does not restore
        _ = try f.versions.save(noLayers, name: "Show mode", automatic: true, now: Date(timeIntervalSince1970: 1_795_000_600))
        try Data("{ \"schema\": 1, \"snap".utf8).write(to: f.directory.appending(path: "20261118T113000.000Z-auto-periodic.json"))  // newest, cut off
        try Data().write(to: file)

        let start = f.versions.startProject(from: file)
        #expect(start.project?["name"]?.string == "Doors")
        #expect(start.problem?.contains("from version \"Periodic\"") == true)
    }

    @Test func noUsableVersionStartsANewProjectAsBefore() throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json")
        let none = f.versions.startProject(from: file)
        #expect(none.project == nil && none.problem == nil, "no file: a first start, nothing to say")
        _ = try f.versions.save(f.store.project, name: "Engine start", automatic: true)
        try ProjectDocument.save(f.store.project, to: file)
        let readable = f.versions.startProject(from: file)
        #expect(readable.project == f.store.project && readable.problem == nil, "a readable file runs as it is")
        for id in f.versions.list().map(\.id) { try FileManager.default.removeItem(at: f.directory.appending(path: id + ".json")) }
        try Data("{".utf8).write(to: file)

        let start = f.versions.startProject(from: file, now: Date(timeIntervalSince1970: 1_795_001_000))
        #expect(start.project == nil)
        #expect(start.problem?.contains("no version restores") == true)
        #expect(!FileManager.default.fileExists(atPath: file.path), "nothing is written over: the new project's autosave makes the file")
        #expect(try Data(contentsOf: f.base.appending(path: "project.json.unreadable-20261118T112320.000Z")) == Data("{".utf8))
    }

    /// B281: a full disk lets the copy aside be made (a few KB) but not the save: the damaged file stays `project.json`
    /// until a later save succeeds, or the next start falls back again; the kept copy is a separate file.
    @Test func aVersionThatCannotBeWrittenLeavesTheDamagedFileInPlace() throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json")
        _ = try f.versions.save(f.store.project, name: "Periodic", automatic: true)
        try Data("{".utf8).write(to: file)
        struct DiskFull: Error {}

        let start = f.versions.startProject(from: file, now: Date(timeIntervalSince1970: 1_795_001_000), save: { _, _ in throw DiskFull() })
        #expect(start.project != nil && start.saves && start.fromVersion)
        #expect(start.problem?.contains("not written to project.json (DiskFull()) until a later save succeeds; the file is kept as project.json.unreadable-20261118T112320.000Z.") == true)
        #expect(start.problem?.hasSuffix("Free disk space now: until a save succeeds, a stop loses the changes.") == true)
        #expect(try String(contentsOf: ProjectVersions.noticeFile(for: file), encoding: .utf8) == start.problem)
        #expect(try Data(contentsOf: file) == Data("{".utf8), "the damaged file is still project.json")
        #expect(try Data(contentsOf: f.base.appending(path: "project.json.unreadable-20261118T112320.000Z")) == Data("{".utf8))
        // a repair in place (an editor, `cp`) reaches project.json only, not the kept copy
        let handle = try FileHandle(forWritingTo: file)
        try handle.write(contentsOf: Data("x".utf8))
        try handle.close()
        #expect(try Data(contentsOf: f.base.appending(path: "project.json.unreadable-20261118T112320.000Z")) == Data("{".utf8))
        try Data("{".utf8).write(to: file)

        let next = f.versions.startProject(from: file, now: Date(timeIntervalSince1970: 1_795_001_100))
        #expect(next.fromVersion && next.problem?.contains("the file is kept as project.json.unreadable-20261118T112500.000Z") == true)
        #expect(ProjectDocument.load(from: file) == next.project)
        #expect(try Data(contentsOf: f.base.appending(path: "project.json.unreadable-20261118T112320.000Z")) == Data("{".utf8), "the save leaves the link's bytes")
    }

    /// B281: a file that can be neither linked, copied nor moved aside is the only copy: the engine saves no project.
    @Test func aFileThatCannotBeKeptAsideIsNeverWrittenOver() throws {
        let f = Self.make()
        let file = f.base.appending(path: "project.json")
        _ = try f.versions.save(f.store.project, name: "Periodic", automatic: true)
        try Data("{".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: f.base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: f.base.path) }

        let start = f.versions.startProject(from: file)
        #expect(start.project != nil && !start.saves)
        #expect(start.problem?.contains("could not be kept aside") == true)
        #expect(start.problem?.hasSuffix("changes are not saved to project.json (versions are still made). Fix the permissions of the folder that holds project.json or free disk space, then restart the engine.") == true)
        for id in f.versions.list().map(\.id) { try FileManager.default.removeItem(at: f.directory.appending(path: id + ".json")) }
        let empty = f.versions.startProject(from: file)
        #expect(empty.project == nil && !empty.saves)
        #expect(empty.problem?.contains("no version restores and it could not be moved aside") == true)
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: f.base.path).sorted() == ["project.json", "versions"])
    }

    /// B281: `readiness.acknowledge project` on the engine's command path marks the notice seen (the item passes from
    /// then on), Take back restores both, and a notice that cannot be removed refuses the command. A never-started
    /// engine: its only file is the temporary notice the test hands it.
    @Test func acknowledgingTheProjectItemMarksItSeen() throws {
        let base = tempFile("fanous-notice")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let notice = base.appending(path: "project.json.notice"), text = "At the start of …: project.json was not readable"
        try Data(text.utf8).write(to: notice)
        let engine = Engine(options: EngineOptions(webRoot: URL(fileURLWithPath: "/")), logger: testLogger)
        engine.projectNotice = notice
        engine.projectProblem.withLock { $0 = text }

        try engine.acknowledgeReadiness("project", true)
        #expect(!FileManager.default.fileExists(atPath: notice.path) && engine.projectProblem.withLock { $0 } == nil)
        try engine.acknowledgeReadiness("project", false)
        #expect(try String(contentsOf: notice, encoding: .utf8) == text && engine.projectProblem.withLock { $0 } == text)

        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: base.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: base.path) }
        #expect(throws: CommandError.self) { try engine.acknowledgeReadiness("project", true) }
        #expect(engine.projectProblem.withLock { $0 } == text, "refused: the item still fails")
    }

    /// B281: the operator sees it on the System screen (and, in show mode, in the status bar) until acknowledged.
    @Test func theReadinessItemSaysWhichVersionRuns() {
        var context = ReadinessContext()
        let ok = Readiness.check(context, acknowledged: []).first { $0.id == "project" }
        #expect(ok?.state == .ok && ok?.detail == "read")
        context.projectProblem = "project.json was not readable; running version \"Show mode\" of 2026-11-18T12:40:00+01:00"
        let item = Readiness.check(context, acknowledged: []).first { $0.id == "project" }
        #expect(item?.state == .fail && item?.blocks == true)
        #expect(item?.detail == context.projectProblem)
        #expect(Readiness.check(context, acknowledged: ["project"]).first { $0.id == "project" }?.blocks == false)
    }

    @Test func snapshotListRevertAndUndo() throws {
        let f = Self.make()
        let store = f.store
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Doors"], role: .programmer).get()
        let saved = try #require(try store.execute("project.snapshot", args: ["name": "Before doors"], role: .programmer).get().value)
        let id = try #require(saved["id"]?.string)
        #expect(id.hasSuffix("-before-doors"))
        #expect(saved["automatic"]?.bool == false)
        #expect(store.historyDepth.undo == 1)  // a snapshot is not a change of the project

        _ = try store.execute("project.set", args: ["path": "/name", "value": "Foolish"], role: .programmer).get()
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["name"]?.string == "Doors")
        #expect(store.project["snapshot"] == nil)

        let list = try #require(try store.execute("project.versions", role: .monitor).get().value?.array)
        #expect(list.count == 2)
        #expect(list[0]["automatic"]?.bool == true)
        #expect(list[0]["name"]?.string == "Before revert to Before doors")
        #expect(list[0]["layers"]?.int == 2)
        #expect(list[0]["outputs"]?.int == 0)
        #expect(list[1]["id"]?.string == id)

        // the revert is reversible twice over: undo, and the version of the state it left
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Foolish")
        _ = try store.execute("project.revert", args: ["id": list[0]["id"]!], role: .programmer).get()
        #expect(store.project["name"]?.string == "Foolish")
    }

    @Test func revertingToTheCurrentProjectChangesAndSavesNothing() throws {
        let f = Self.make()
        let id = try #require(try f.store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        // an OSC console repeating /fanous/project/load: every repeat is a no-op, no version piles up
        for _ in 0..<5 {
            let result = try f.store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
            #expect(result.value?["unchanged"]?.bool == true)
        }
        _ = try f.store.execute("project.set", args: ["path": "/name", "value": "Changed"], role: .programmer).get()
        for _ in 0..<5 { _ = try f.store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get() }
        #expect(f.versions.list().count == 2)  // the named one and one "Before revert"
        #expect(f.store.historyDepth.undo == 2)  // project.set and one revert
        // the state being left equals the newest version: no second "Before revert"
        _ = try f.store.execute("undo", role: .programmer).get()
        _ = try f.store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(f.versions.list().count == 2)
    }

    @Test func revertRefusedUnderShowLockAndInShowMode() throws {
        let f = Self.make()
        let store = f.store
        _ = try store.execute("show.lock", role: .programmer).get()
        // saving a version is allowed under the lock (before doors); it records the lock but a revert never changes it
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Locked"], role: .programmer).get().value?["id"]?.string)
        #expect(store.execute("project.revert", args: ["id": .string(id)], role: .programmer) == .failure(.showLocked))
        #expect(store.execute("project.deleteVersion", args: ["id": .string(id)], role: .programmer) == .failure(.showLocked))
        #expect(store.execute("project.revert", args: ["id": .string(id)], role: .operator) == .failure(.forbidden))
        _ = try store.execute("show.unlock", role: .programmer).get()
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Changed"], role: .programmer).get()

        f.flag.on.store(true, ordering: .relaxed)
        #expect(store.execute("project.revert", args: ["id": .string(id)], role: .programmer).failureCode == "showMode")
        #expect(f.versions.list().count == 1)  // a refused revert saves nothing

        f.flag.on.store(false, ordering: .relaxed)
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["showLock"]?.bool == false)
        #expect(store.project["name"]?.string == "Untitled")
    }

    @Test func undoAndRedoOfARevertAreRefusedInShowMode() throws {
        let f = Self.make()
        let store = f.store
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Changed"], role: .programmer).get()
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()

        f.flag.on.store(true, ordering: .relaxed)
        #expect(store.execute("undo", role: .programmer).failureCode == "showMode")
        #expect(store.project["name"]?.string == "Untitled")
        #expect(store.historyDepth == (2, 0))  // the refused entry stays

        f.flag.on.store(false, ordering: .relaxed)
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Changed")

        f.flag.on.store(true, ordering: .relaxed)
        #expect(store.execute("redo", role: .programmer).failureCode == "showMode")
        #expect(store.historyDepth == (1, 1))
        // other history entries still step in show mode
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Untitled")

        f.flag.on.store(false, ordering: .relaxed)
        _ = try store.execute("redo", role: .programmer).get()
        _ = try store.execute("redo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Untitled")
        #expect(store.historyDepth == (2, 0))
    }

    /// The undo of a revert that dropped 151 would re-add the old entry over a server that took 151 meanwhile (B91). The
    /// refusal drops the history below the revert too: it was recorded against the project the revert replaced.
    @Test func revertUndoRefusedWhenAnotherServerTookADroppedNumber() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "X")]) }
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Tour"], role: .programmer).get()
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["syphon"]?["151"] == nil)
        // Y takes 151 as the lowest free number, then stops: the engine leaves its entry
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "Y")]) }
        #expect(store.historyDepth.undo == 2)
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by Y/Server; undo/redo refused")))
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Y")
        #expect(store.historyDepth.undo == 0)
        #expect(store.execute("undo", role: .programmer).failureCode == "nothingToUndo")
        #expect(store.project["name"]?.string == "Untitled")
    }

    /// The undo of a revert that added 151 is a `remove /syphon/151`, which would free the number of a server that took
    /// 151 meanwhile (B91).
    @Test func revertUndoRefusedWhenItWouldFreeAnotherServersNumber() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "X")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([]) }
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        // X runs elsewhere: the catalog drops its twin on 151; Y takes 151, then stops
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "Y")]) }
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by Y/Server; undo/redo refused")))
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Y")
    }

    /// The undo of a revert that added 151 after the engine dropped the entry (a running server's twin) skips the remove
    /// of the missing key instead of failing and dropping the history; its redo is still checked (B91).
    @Test func revertUndoSkipsANumberTheEngineAlreadyDropped() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "X")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([]) }
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Tour"], role: .programmer).get()
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        // X runs elsewhere: the catalog drops its twin on 151 and writes /syphon back without it; nobody takes 151
        store.correct(at: "/syphon") { ProjectDocument.liveValue([]) }
        let depth = store.historyDepth.undo
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Tour")
        #expect(store.project["syphon"] == [:])
        #expect(store.historyDepth.undo == depth - 1)
        // Y takes 151, then stops: the redo would put X back over it
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "Y")]) }
        #expect(store.execute("redo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by Y/Server; undo/redo refused")))
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Y")
    }

    /// The undo of a revert that renamed 151, with nothing changed since, puts the old name back (B91); only `app`
    /// differs, and the whole entry comes back (B104).
    @Test func revertUndoRestoresARenamedNumber() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "Z")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "X")]) }
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Z")
        let depth = store.historyDepth.undo
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["syphon"]?["151"] == ["app": "X", "server": "Server"])
        #expect(store.historyDepth.undo == depth - 1)
    }

    /// The undo of a revert that renamed 151 is a `replace /syphon/151`, which would rename a server that took 151
    /// meanwhile (B91).
    @Test func revertUndoRefusedWhenItWouldRenameAnotherServersNumber() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "Z")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "X")]) }
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Z")
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "Y")]) }
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by Y/Server; undo/redo refused")))
        #expect(store.project["syphon"]?["151"]?["app"]?.string == "Y")
    }

    /// A revert that renamed only `app` on 151 (X/S → Y/S) records the whole entry: a server Y/T that took 151 meanwhile
    /// has the `app` the revert left but not its `server`, so the undo is refused instead of renaming it to X/T (B104).
    @Test func revertUndoRefusedWhenATakerSharesOnlyTheApp() throws {
        let f = Self.make()
        let store = f.store
        store.correct(at: "/syphon") { ProjectDocument.liveValue([LiveCatalog.Entry(kind: .syphon, file: 151, source: "Y", name: "S")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([LiveCatalog.Entry(kind: .syphon, file: 151, source: "X", name: "S")]) }
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["syphon"]?["151"] == ["app": "Y", "server": "S"])
        // 151 is freed and Y/T takes it, then stops
        store.correct(at: "/syphon") { ProjectDocument.liveValue([]) }
        store.correct(at: "/syphon") { ProjectDocument.liveValue([LiveCatalog.Entry(kind: .syphon, file: 151, source: "Y", name: "T")]) }
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by Y/T; undo/redo refused")))
        #expect(store.project["syphon"]?["151"] == ["app": "Y", "server": "T"])
    }

    @Test func invalidVersionsAreNotRestored() throws {
        let f = Self.make()
        var project = f.store.project
        try project.set(.number(0), at: "/layerCount")
        let noLayers = try f.versions.save(project, name: "No layers", automatic: false)
        project = f.store.project
        try project.set([["fixture": "Spotlight 1", "universe": "artnet:0.0.1", "address": 1]], at: "/patch")
        let badPatch = try f.versions.save(project, name: "Bad patch", automatic: false)
        project = f.store.project
        var canvas = try #require(project["canvases"]?[0])
        try canvas.set(7680, at: "/width")
        try canvas.set(4320, at: "/height")
        try project.set([canvas, canvas, canvas], at: "/canvases")
        let tooBig = try f.versions.save(project, name: "Too big", automatic: false)
        try project.set([canvas, canvas, canvas, canvas, canvas], at: "/canvases")
        let tooMany = try f.versions.save(project, name: "Too many", automatic: false)
        for (version, word) in [(noLayers, "layer count"), (badPatch, "patch"), (tooBig, "pixels"), (tooMany, "canvases")] {
            let result = f.store.execute("project.revert", args: ["id": .string(version.id)], role: .programmer)
            #expect(result.failureCode == "invalidArgs")
            #expect(result.failureMessage?.contains(word) == true, "\(version.name): \(result.failureMessage ?? "accepted")")
        }
        #expect(f.store.project == testStore(outputs: 0).store.project)
    }

    @Test func deleteNamedOnly() throws {
        let f = Self.make()
        let store = f.store
        let named = try #require(try store.execute("project.snapshot", args: ["name": "Keep"], role: .programmer).get().value?["id"]?.string)
        let automatic = try #require(try store.execute("project.snapshot", role: .programmer).get().value)
        #expect(automatic["automatic"]?.bool == true)
        #expect(automatic["name"]?.string == "Manual")
        #expect(store.execute("project.deleteVersion", args: ["id": automatic["id"]!], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("project.deleteVersion", args: ["id": .string(named)], role: .programmer).get()
        #expect(f.versions.list().map(\.id) == [automatic["id"]?.string])
        #expect(store.execute("project.deleteVersion", args: ["id": .string(named)], role: .programmer).failureCode == "notFound")
    }

    @Test func retentionKeepsNamedVersions() throws {
        let f = Self.make()
        var project = f.store.project
        try f.versions.save(project, name: "Premiere", automatic: false)
        for i in 0..<(ProjectVersions.keepAutomatic + 5) {
            try project.set(.string("v\(i)"), at: "/name")
            #expect(f.versions.saveAutomatic(project, reason: .periodic) != nil)
        }
        let list = f.versions.list()
        #expect(list.filter(\.automatic).count == ProjectVersions.keepAutomatic)
        #expect(list.filter { !$0.automatic }.map(\.name) == ["Premiere"])
        let newest = try f.versions.document(id: list[0].id)
        #expect(newest["name"]?.string == "v\(ProjectVersions.keepAutomatic + 4)")
        #expect(f.versions.live["lastAutomatic"]?.double == list[0].at)
    }

    @Test func aClockSetBackNeitherReordersNorPrunesTheNewVersion() throws {
        let f = Self.make()
        var project = f.store.project
        let future = Date(timeIntervalSince1970: 2_000_000_000)
        for i in 0..<ProjectVersions.keepAutomatic {
            try project.set(.string("future \(i)"), at: "/name")
            try f.versions.save(project, name: "Periodic", automatic: true, now: future)
        }
        // the engine restarts with the clock years behind the newest version
        let restarted = ProjectVersions(directory: f.directory, logger: testLogger)
        try project.set("after the restart", at: "/name")
        let saved = try #require(restarted.saveAutomatic(project, reason: .start, now: Date(timeIntervalSince1970: 1_000_000_000)))
        let list = restarted.list()
        #expect(list.count == ProjectVersions.keepAutomatic)
        #expect(list.first?.id == saved.id)
        #expect(saved.at > future.timeIntervalSince1970)
    }

    @Test func savesInOneMillisecondGetDistinctIDs() throws {
        let f = Self.make()
        let now = Date(timeIntervalSince1970: 1_792_938_612.345)
        let ids = try (0..<3).map { _ in try f.versions.save(f.store.project, name: "Same", automatic: false, now: now).id }
        #expect(Set(ids).count == 3)
        #expect(f.versions.list().count == 3)
    }

    @Test func automaticSnapshotSkipsAnUnchangedProject() throws {
        let f = Self.make()
        var project = f.store.project
        #expect(f.versions.saveAutomatic(project, reason: .start) != nil)
        #expect(f.versions.saveAutomatic(project, reason: .periodic) == nil)
        try project.set(true, at: "/showLock")
        #expect(f.versions.saveAutomatic(project, reason: .showMode) == nil)  // the lock alone is no change
        try project.set("Changed", at: "/name")
        #expect(f.versions.saveAutomatic(project, reason: .periodic)?.name == "Periodic")
        #expect(f.versions.list().count == 2)
        // after a restart the newest version is read once and compared the same way
        let restarted = ProjectVersions(directory: f.directory, logger: testLogger)
        #expect(restarted.saveAutomatic(project, reason: .start) == nil)
    }

    @Test func filesAddedOrRemovedByHandAreSeen() throws {
        let f = Self.make()
        let a = try f.versions.save(f.store.project, name: "A", automatic: false)
        let b = try f.versions.save(f.store.project, name: "B", automatic: false)
        #expect(f.versions.list().count == 2)
        try FileManager.default.removeItem(at: f.directory.appending(path: a.id + ".json"))
        try FileManager.default.copyItem(at: f.directory.appending(path: b.id + ".json"), to: f.directory.appending(path: "copied-by-hand.json"))
        #expect(Set(f.versions.list().map(\.id)) == [b.id, "copied-by-hand"])
    }

    @Test func corruptAndForeignFilesAreSkipped() throws {
        let f = Self.make()
        let good = try f.versions.save(f.store.project, name: "Good", automatic: false)
        let project = try JSONEncoder().encode(f.store.project)
        try Data("{ not json".utf8).write(to: f.directory.appending(path: "20260101T000000.000Z-broken.json"))
        // a valid project without snapshot info is not a version: listed nowhere, never restored
        try project.write(to: f.directory.appending(path: "no-snapshot-info.json"))
        try Data("x".utf8).write(to: f.directory.appending(path: "notes.txt"))
        #expect(f.versions.list().map(\.id) == [good.id])
        #expect(throws: CommandError.self) { try f.versions.document(id: "20260101T000000.000Z-broken") }
        #expect(throws: CommandError.self) { try f.versions.document(id: "no-snapshot-info") }
        // a readable version one level up must not be reachable through the id
        try FileManager.default.copyItem(at: f.directory.appending(path: good.id + ".json"), to: f.base.appending(path: "project.json"))
        #expect(ProjectDocument.load(from: f.directory.appending(path: "../project.json")) != nil)
        #expect(throws: CommandError.self) { try f.versions.document(id: "../project") }
        #expect(throws: CommandError.self) { try f.versions.document(id: "") }
        #expect(f.versions.resolve("good") == good.id)
        #expect(f.versions.resolve(good.id) == good.id)
        #expect(f.versions.resolve("missing") == nil)
    }

    @Test func fileNames() {
        #expect(ProjectVersions.slug("Before doors / Act 2!") == "before-doors-act-2")
        #expect(ProjectVersions.slug("///") == "version")
        #expect(ProjectVersions.stamp(1_792_938_612.345) == "20261025T143012.345Z")
        #expect(ProjectVersions.stamp(1) < ProjectVersions.stamp(2))
    }
}
