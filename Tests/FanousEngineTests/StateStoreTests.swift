// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// A client that records what the store sends; `accepting` false simulates a full send queue.
final class RecordingClient: StateClient, @unchecked Sendable {
    let role: Role
    let messages = Mutex<[JSONValue]>([])
    let accepting = Mutex<Bool>(true)
    let disconnected = Mutex<String?>(nil)

    init(role: Role) { self.role = role }

    func send(text: String, droppable: Bool) -> Bool {
        guard accepting.withLock({ $0 }) else { return false }
        let value = try! JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        messages.withLock { $0.append(value) }
        return true
    }

    func disconnect(reason: String) { disconnected.withLock { $0 = reason } }

    var patches: [JSONValue] { messages.withLock { $0.filter { $0["t"]?.string == "patch" } } }
}

@Suite(.cleansTempFiles)
struct StateStoreTests {

    @Test func commandProducesPatchAndUndoRestores() throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .programmer)
        store.admit(client, role: client.role, caps: [:]) {}
        let result = try store.execute("project.set", args: ["path": "/name", "value": "Tour 2026"], role: .programmer).get()
        #expect(result.rev == 1)
        #expect(store.project["name"]?.string == "Tour 2026")
        let patch = try #require(client.patches.last)
        #expect(patch["doc"]?.string == "project")
        #expect(patch["rev"]?.int == 1)
        #expect(patch["ops"]?.array?.first?["op"]?.string == "replace")
        #expect(patch["ops"]?.array?.first?["path"]?.string == "/name")

        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Untitled")
        #expect(store.rev == 2)
        #expect(store.historyDepth == (0, 1))
        _ = try store.execute("redo", role: .programmer).get()
        #expect(store.project["name"]?.string == "Tour 2026")
        #expect(store.historyDepth == (1, 0))
        #expect(client.patches.count == 3)
    }

    /// B323: a drag (one client, one path, inside the coalescing window) is one undo step of one op. It grew by one op
    /// per step and was copied whole at each: 10 000 steps took about 4 s on the control queue, their undo 12 ms.
    @Test func aLongDragIsOneUndoStepOfOneOp() throws {
        let store = StateStore(project: ["x": 0], logger: testLogger)
        store.register(CommandSpec(name: "x.set", role: .programmer, summary: "") { project, args in
            try project.set(args["value"] ?? .null, at: "/x")
            return nil
        })
        let client = RecordingClient(role: .programmer)
        store.admit(client, role: client.role, caps: [:]) {}
        for i in 1...1000 { _ = try store.execute("x.set", args: ["path": "/x", "value": .number(Double(i))], role: .programmer, from: client).get() }
        #expect(store.historyDepth.undo == 1)
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["x"] == 0)
        #expect(client.patches.last?["ops"]?.array?.count == 1, "the undo is one op")
        _ = try store.execute("redo", role: .programmer).get()
        #expect(store.project["x"] == 1000)
        #expect(client.patches.last?["ops"]?.array?.count == 1, "and so is the redo")
    }

    /// B323: folding a coalesced run keeps undo and redo exact. Random runs of sets and removes on a small tree (keys that
    /// appear, change and go, parents replaced over their children), all one undo step: undo gives the document before
    /// the run, redo the one after it, and the step holds at most one op per path.
    @Test(arguments: 0..<20) func aFoldedRunUndoesAndRedoesExactly(_ seed: Int) throws {
        var state = UInt64(seed)
        func next() -> UInt64 {  // SplitMix64
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ z >> 30) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ z >> 27) &* 0x94D0_49BB_1331_11EB
            return z ^ z >> 31
        }
        let paths: [JSONPointer] = ["/a", "/a/x", "/a/y", "/b", "/b/x", "/c"]
        let start: JSONValue = ["a": ["x": 1], "b": 2]
        let store = StateStore(project: start, logger: testLogger)
        store.register(CommandSpec(name: "t.edit", role: .programmer, summary: "", coalesceKey: { _ in "run" }) { project, args in
            let pointer = try JSONPointer(args["at"]?.string ?? "")
            if let value = args["value"] { try? project.set(value, at: pointer) } else { try? JSONPatch(operations: [.remove(pointer)]).apply(to: &project) }
            return nil
        })
        let client = RecordingClient(role: .programmer)
        store.admit(client, role: client.role, caps: [:]) {}
        for _ in 0..<60 {
            let pointer = paths[Int(next() % UInt64(paths.count))]
            let roll = next() % 4
            let value: JSONValue? = roll == 0 ? nil : roll == 1 ? ["x": .number(Double(next() % 9))] : .number(Double(next() % 9))
            var args: JSONValue = ["at": .string(pointer.description)]
            if let value { try args.set(value, at: "/value") }
            _ = store.execute("t.edit", args: args, role: .programmer, from: client)
        }
        let end = store.project
        #expect(store.historyDepth.undo <= 1)
        guard store.historyDepth.undo == 1 else { return }
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project == start)
        #expect((client.patches.last?["ops"]?.array?.count ?? 0) <= paths.count)
        _ = try store.execute("redo", role: .programmer).get()
        #expect(store.project == end)
    }

    /// B377: the engine builds the live document only while a client is connected, so the first client after a gap got
    /// the live document of the last client's time in its welcome (none at all for the first client after the start).
    /// The store now has it refreshed before such a welcome, and only then.
    @Test func aWelcomeAfterAGapCarriesAFreshLiveDocument() throws {
        let store = StateStore(project: [:], logger: testLogger)
        let refreshes = Atomic<Int>(0)
        store.refreshLive = { [weak store] in store?.updateLive(["n": .number(Double(refreshes.add(1, ordering: .relaxed).newValue))]) }
        func welcomeLive(_ client: RecordingClient) -> JSONValue? { client.messages.withLock { $0.first { $0["t"] == "welcome" } }?["live"] }
        let first = RecordingClient(role: .programmer), second = RecordingClient(role: .programmer), third = RecordingClient(role: .programmer)
        store.admit(first, role: first.role, caps: [:]) {}
        #expect(welcomeLive(first)?["n"] == 1)
        store.admit(second, role: second.role, caps: [:]) {}
        #expect(refreshes.load(ordering: .relaxed) == 1, "a client is connected: the engine's timer keeps it fresh")
        store.detach(first)
        store.detach(second)
        store.admit(third, role: third.role, caps: [:]) {}
        #expect(welcomeLive(third)?["n"] == 2)
    }

    @Test func showLockRefusesConfigCommandsOnly() throws {
        let (store, _) = testStore(outputs: 0)
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.project["showLock"]?.bool == true)
        let refused = store.execute("project.set", args: ["path": "/name", "value": "x"], role: .programmer)
        #expect(refused == .failure(.showLocked))
        #expect(store.execute("undo", role: .programmer) == .failure(.showLocked))
        _ = try store.execute("show.unlock", role: .programmer).get()
        #expect(store.project["showLock"]?.bool == false)
        _ = try store.execute("project.set", args: ["path": "/name", "value": "x"], role: .programmer).get()
        // lock/unlock are not in the history
        #expect(store.historyDepth.undo == 1)
    }

    @Test func rolesAndValidation() {
        let (store, _) = testStore(outputs: 0)
        #expect(store.execute("project.set", args: ["path": "/name", "value": "x"], role: .operator) == .failure(.forbidden))
        #expect(store.execute("nope", role: .programmer) == .failure(.unknownCommand))
        #expect(store.execute("project.set", args: ["path": "/showLock", "value": true], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("project.set", args: ["path": "/layerCount", "value": 99], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("patch.set", args: ["fixture": "Camera 1", "universe": "artnet:0.0.0", "address": 1], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("patch.set", args: ["fixture": "Layer 1", "universe": "artnet:0.0.0", "address": 500], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("undo", role: .programmer).failureCode == "nothingToUndo")
    }

    @Test func patchSetRewritesTheProjectPatch() throws {
        let (store, _) = testStore(outputs: 0)
        _ = try store.execute("patch.set", args: ["fixture": "Layer 2", "universe": "sacn:3", "address": 129], role: .programmer).get()
        let patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .layer(2)) == PatchEntry(fixture: .layer(2), universe: UniverseID(.sacn, 3), address: 129))
        _ = try store.execute("patch.set", args: ["fixture": "Layer 2", "universe": "sacn:3", "address": 0], role: .programmer).get()
        #expect(ProjectDocument.patch(from: store.project)?.entry(for: .layer(2)) == nil)
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.patch(from: store.project)?.entry(for: .layer(2))?.address == 129)
    }

    @Test func liveUpdatesAreDiffedAndCoalesced() async throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .monitor)
        store.admit(client, role: client.role, caps: [:]) {}
        store.updateLive(["metrics": ["fps": 60], "dmx": ["a": 1]])
        store.updateLive(["metrics": ["fps": 59], "dmx": ["a": 1]])
        store.setLive(.number(58), at: JSONPointer(tokens: ["metrics", "fps"]))
        #expect(await waitUntil { !client.patches.isEmpty })
        let patches = client.patches
        #expect(patches.count == 1)
        let ops = try #require(patches.first?["ops"]?.array)
        // first update adds /metrics and /dmx; the two later fps changes collapse into one op (latest wins)
        #expect(ops.count == 3)
        #expect(Set(ops.compactMap { $0["path"]?.string }) == ["/dmx", "/metrics", "/metrics/fps"])
        #expect(ops.last?["path"]?.string == "/metrics/fps")
        #expect(ops.last?["value"]?.int == 58)
        #expect(store.live["metrics"]?["fps"]?.int == 58)
        store.updateLive(store.live)
        try await Task.sleep(for: .milliseconds(100))
        #expect(client.patches.count == 1)  // no change, no patch
    }

    /// B316: a NaN offset (a sync packet near 1e300) made every live message "{}" and every live patch `ops: []`.
    @Test func aNonFiniteLiveNumberKeepsTheRestOfTheDocument() async throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .monitor)
        store.admit(client, role: client.role, caps: [:]) {}
        store.updateLive(["layers": [["sync": ["offsetMs": .number(.nan)]]], "metrics": ["fps": 60]])
        #expect(await waitUntil { !client.patches.isEmpty })
        let ops = try #require(client.patches.first?["ops"]?.array)
        #expect(Set(ops.compactMap { $0["path"]?.string }) == ["/layers", "/metrics"])
        let welcome = try JSONDecoder().decode(JSONValue.self, from: Data(store.welcome(role: .monitor, caps: [:]).utf8))
        #expect(welcome["live"]?["metrics"]?["fps"]?.int == 60)
        #expect(welcome["live"]?["layers"]?[0]?["sync"]?["offsetMs"] == .null)
        store.updateLive(["layers": [["sync": ["offsetMs": .number(.nan)]]], "metrics": ["fps": 60]])
        try await Task.sleep(for: .milliseconds(100))
        #expect(client.patches.count == 1, "the same NaN again is no change, no patch")
    }

    @Test func laggingClientsDropLiveButNotProject() async throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .programmer)
        store.admit(client, role: client.role, caps: [:]) {}
        client.accepting.withLock { $0 = false }
        store.updateLive(["x": 1])
        store.queue.sync {}
        #expect(await waitUntil { store.laggingClients == 1 })
        #expect(client.disconnected.withLock { $0 } == nil)
        _ = try store.execute("project.set", args: ["path": "/name", "value": "x"], role: .programmer).get()
        #expect(client.disconnected.withLock { $0 } != nil)
        #expect(store.clientCount == 0)
    }

    @Test func welcomeCarriesBothDocuments() throws {
        let (store, _) = testStore(outputs: 0)
        let welcome = try JSONDecoder().decode(JSONValue.self, from: Data(store.welcome(role: .operator, caps: ["schema": 1]).utf8))
        #expect(welcome["t"]?.string == "welcome")
        #expect(welcome["role"]?.string == "operator")
        #expect(welcome["rev"]?.int == 0)
        #expect(welcome["project"]?["layerCount"]?.int == 2)
        #expect(welcome["live"] == [:])
        #expect(welcome["caps"]?["schema"]?.int == 1)
    }

    @Test func projectDocumentRoundTripsThePatch() throws {
        let patch = Patch.standard(layers: 16, outputs: 4)
        var document = ProjectDocument.initial(patch: patch, layerCount: 16, libraryRoot: "/x", policy: .ltp)
        #expect(ProjectDocument.patch(from: document) == patch)
        try document.set(try JSONValue(encoding: (1...4).map { OutputConfig(id: $0) }), at: "/outputs")
        let url = tempFile("project", ext: "json")
        try ProjectDocument.save(document, to: url)
        #expect(ProjectDocument.load(from: url) == document)
        // an Output fixture without its output is unpatched on load
        try document.set(try JSONValue(encoding: [1, 2, 9].map { OutputConfig(id: $0) }), at: "/outputs")
        var nine = patch
        nine.entries.append(PatchEntry(fixture: .output(9), universe: UniverseID(.artnet, 2), address: 73))
        nine.entries.append(PatchEntry(fixture: .keystone(3), universe: UniverseID(.artnet, 3), address: 1))
        try document.set(ProjectDocument.patchValue(nine), at: "/patch")
        try ProjectDocument.save(document, to: url)
        let loaded = try #require(ProjectDocument.load(from: url))
        #expect(ProjectDocument.patch(from: loaded)?.entries == patch.entries.filter { $0.fixture != .output(3) && $0.fixture != .output(4) }, "and 9: above the console's outputs; Keystone 3 has no output")
        #expect(FixtureRef(parsing: "layer 7") == .layer(7))
        #expect(FixtureRef(parsing: "Output 0") == nil)
        #expect(FixtureRef(parsing: "Keystone 2") == .keystone(2) && FixtureRef(parsing: "keystone 2")?.description == "Keystone 2")
        #expect(FixtureRef(parsing: "Keystone 0") == nil && FixtureRef(parsing: "Keystone") == nil)
        #expect(UniverseID(parsing: "artnet:1.2.3") == .artnet(net: 1, subnet: 2, universe: 3))
        #expect(UniverseID(parsing: "sacn:0") == nil)
    }

    /// B62: the engine sees a change before any client gets its patch, so a client that reacts to the patch at once
    /// (asks for the preview of a new output) finds the engine already knows it. For commands, undo, corrections and redo.
    @Test func projectChangedRunsBeforeClientsGetThePatch() throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .programmer)
        store.admit(client, role: client.role, caps: [:]) {}
        let seen = Mutex<[(name: String?, patchesSent: Int)]>([])
        store.onProjectChanged = { document in seen.withLock { $0.append((document["name"]?.string, client.patches.count)) } }
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Tour 2026"], role: .programmer).get()
        _ = try store.execute("undo", role: .programmer).get()
        store.correct("Fixed", at: "/name")
        _ = try store.execute("redo", role: .programmer).get()
        let calls = seen.withLock { $0 }
        #expect(calls.map(\.name) == ["Tour 2026", "Untitled", "Fixed", "Tour 2026"])
        #expect(calls.map(\.patchesSent) == [0, 1, 2, 3])
        #expect(client.patches.count == 4)
    }
}

extension StateStoreTests {
    /// DESIGN.md §6.6: `projectChanged` hands the DMX store the fixtures that exist as well as the patch. Layer 9 lands on
    /// the Master's slot and stays unpatched, so the patch does not change, yet Layer 9 gets a resolver and plays from
    /// the UI. An unparseable patch keeps the running one and still brings a new fixture set.
    @Test func aFixtureSetChangeAloneReachesTheDMXStore() throws {
        let (store, _) = testStore(outputs: 0)
        _ = try store.execute("layers.setCount", args: ["count": 8], role: .programmer).get()
        let dmx = DMXStore(
            patch: try #require(ProjectDocument.effectivePatch(from: store.project)), fixtures: ProjectDocument.fixtures(from: store.project),
            logger: testLogger)
        dmx.setPolicy(.internal)
        var last = ProjectDocument.fixtures(from: store.project)
        func apply(_ document: JSONValue) -> Bool {
            Engine.applyPatch(of: document, outputs: ProjectDocument.outputs(from: document), to: dmx, lastFixtures: &last)
        }
        #expect(!apply(store.project), "nothing changed")
        let before = dmx.currentPatch
        _ = try store.execute("layers.setCount", args: ["count": 9], role: .programmer).get()
        #expect(ProjectDocument.effectivePatch(from: store.project) == before, "Layer 9's slot is the Master's: still unpatched")
        #expect(apply(store.project))
        dmx.setUI(.layer(9), .layer(.intensity), raw: 40000)
        dmx.queue.sync {}
        let value = dmx.snapshot().fixtures["Layer 9"]?.first { $0.key == "intensity" }
        #expect(value?.raw == 40000 && value?.source == "ui", "\(String(describing: value))")
        var broken = store.project
        try broken.set(.array([.string("junk")]), at: "/patch")
        try broken.set(.number(10), at: "/layerCount")
        #expect(apply(broken))
        #expect(dmx.currentPatch == before && dmx.resolvedRaw(.layer(10), .layer(.intensity)) != nil)
    }

    @Test func layerCountPatchesNewLayersAndDropsRemovedOnes() throws {
        let (store, _) = testStore(outputs: 0)  // 2 layers patched at 1 and 65 on artnet:0.0.0
        _ = try store.execute("layers.setCount", args: ["count": 4], role: .programmer).get()
        var patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(store.project["layerCount"]?.int == 4)
        #expect(patch.entry(for: .layer(3))?.address == 129)
        #expect(patch.entry(for: .layer(4))?.address == 193)
        _ = try store.execute("layers.setCount", args: ["count": 2], role: .programmer).get()
        patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .layer(3)) == nil && patch.entry(for: .layer(4)) == nil)
        #expect(ProjectDocument.effectivePatch(from: store.project)?.entries.count == patch.entries.count)
        #expect(store.execute("layers.setCount", args: ["count": 65], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("project.set", args: ["path": "/layerCount", "value": 3], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["layerCount"]?.int == 4)
    }
}

extension StateStoreTests {
    @Test func outputFixtureFollowsItsOutput() throws {
        let (store, _) = testStore(outputs: 0)  // Master at artnet:0.0.1 1, no outputs and no Output fixtures yet
        let sacn5 = UniverseID(.sacn, 5)
        _ = try store.execute("output.add", role: .programmer).get()
        #expect(ProjectDocument.patch(from: store.project)?.entry(for: .output(1)) == PatchEntry(fixture: .output(1), universe: UniverseID(.artnet, 1), address: 9))
        #expect(store.execute("patch.set", args: ["fixture": "Output 2", "universe": "sacn:5", "address": 1], role: .programmer).failureCode == "invalidArgs", "no output 2")
        #expect(store.execute("patch.set", args: ["fixture": "Keystone 2", "universe": "sacn:5", "address": 1], role: .programmer).failureCode == "invalidArgs", "no output 2")
        // a new Output fixture goes next to the Master, wherever that is
        _ = try store.execute("patch.set", args: ["fixture": "Master", "universe": "sacn:5", "address": 101], role: .programmer).get()
        _ = try store.execute("output.add", role: .programmer).get()
        var patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .output(2)) == PatchEntry(fixture: .output(2), universe: sacn5, address: 117))
        // a taken range leaves it unpatched
        _ = try store.execute("patch.set", args: ["fixture": "Layer 1", "universe": "sacn:5", "address": 125], role: .programmer).get()
        _ = try store.execute("output.add", role: .programmer).get()
        #expect(ProjectDocument.patch(from: store.project)?.entry(for: .output(3)) == nil, "125–132 overlaps Layer 1")
        // removing the output unpatches its Output and Keystone fixtures, in the same undo step
        _ = try store.execute("patch.set", args: ["fixture": "Keystone 2", "universe": "sacn:5", "address": 201], role: .programmer).get()
        _ = try store.execute("output.remove", args: ["id": 2], role: .programmer).get()
        patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .output(2)) == nil && patch.entry(for: .keystone(2)) == nil)
        _ = try store.execute("undo", role: .programmer).get()
        patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .output(2))?.address == 117 && patch.entry(for: .keystone(2))?.address == 201)
        #expect(ProjectDocument.outputs(from: store.project).map(\.id) == [1, 2, 3])
        // console control covers outputs 1–8 (ParameterSnapshotSlot.maxOutputs)
        _ = try store.execute("patch.set", args: ["fixture": "Layer 1", "universe": "artnet:0.0.0", "address": 1], role: .programmer).get()
        for _ in 4...9 { _ = try store.execute("output.add", role: .programmer).get() }
        patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .output(8))?.address == 165 && patch.entry(for: .output(9)) == nil)
        // PR #109's rule is the slot rule of an Outputs block right after the Master (DESIGN.md §6.6 item 2)
        for n in [2, 4, 5, 6, 7, 8] {
            let slot = patch.entry(for: .output(n)).map { Patch.Slot($0.universe, $0.address) }
            #expect(slot == Patch.slot(of: n, from: Patch.Slot(sacn5, 101 + 8), footprint: 8), "Output \(n)")
        }
        #expect(store.execute("patch.set", args: ["fixture": "Output 9", "universe": "sacn:5", "address": 300], role: .programmer).failureCode == "invalidArgs")
    }

    @Test func outputCommandsAddSetValidateAndRemove() throws {
        let (store, _) = testStore(outputs: 0)
        let id = try store.execute("output.add", args: ["display": ["uuid": "U1", "name": "Epson"]], role: .programmer).get().value?.int
        #expect(id == 1)
        var outputs = ProjectDocument.outputs(from: store.project)
        #expect(outputs.count == 1 && outputs[0].display?.uuid == "U1" && outputs[0].slices.count == 1)
        _ = try store.execute("output.set", args: ["id": 1, "path": "/blend/right/overlap", "value": 240], role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/warp/mesh", "value": ["cols": 3, "rows": 3, "points": .array((0..<9).map { ["x": .number(Double($0 % 3) / 2), "y": .number(Double($0 / 3) / 2)] })]], role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/intensity", "value": 7], role: .programmer).get()
        outputs = ProjectDocument.outputs(from: store.project)
        #expect(outputs[0].blend.right.overlap == 240)
        #expect(outputs[0].warp.mesh?.cols == 3)
        #expect(outputs[0].intensity == 1, "clamped")
        // the seam-check fields (8–11) are settable from the UI; beyond the last pattern clamps to it
        _ = try store.execute("output.set", args: ["id": 1, "path": "/testPattern", "value": 11], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].testPattern == TestPattern.white.rawValue)
        _ = try store.execute("output.set", args: ["id": 1, "path": "/testPattern", "value": 99], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].testPattern == TestPattern.white.rawValue, "clamped")
        // per-output colour: gain 0…2 per channel, black 0…0.2
        _ = try store.execute("output.set", args: ["id": 1, "path": "/color/gain/0", "value": 0.8], role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/color/gain/2", "value": 3], role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/color/black", "value": 0.5], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].color == OutputColor(gain: [0.8, 1, 2], black: 0.2), "clamped")
        _ = try store.execute("output.set", args: ["id": 1, "path": "/color/gain/1", "value": -1], role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/color/black", "value": -1], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].color == OutputColor(gain: [0.8, 0, 2], black: 0), "clamped")
        #expect(store.execute("output.set", args: ["id": 1, "path": "/color/gain", "value": [1, 1]], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("output.set", args: ["id": 1, "path": "/warp/mesh/cols", "value": 40], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("output.set", args: ["id": 1, "path": "/slices", "value": []], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("output.set", args: ["id": 1, "path": "/id", "value": 9], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("output.set", args: ["id": 2, "path": "/name", "value": "x"], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("output.add", role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project).map(\.id) == [1, 2])
        _ = try store.execute("output.remove", args: ["id": 1], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project).map(\.id) == [2])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project).map(\.id) == [1, 2])
        _ = try store.execute("canvas.set", args: ["id": 1, "path": "/clockMaster", "value": 2], role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).first?.clockMaster == 2)
        #expect(store.execute("canvas.set", args: ["id": 1, "path": "/width", "value": 10], role: .programmer).failureCode == "invalidArgs")
    }

    /// B51: `project.set /library/root` expands `~`, normalises the path and asks the engine; refusals leave the project as it was.
    @Test func libraryRootIsNormalisedAndChecked() throws {
        let root = try tempDir("fanous-root")
        let state = Mutex((showMode: false, ingestBusy: false))
        let (store, _) = testStore(layers: 1) { store, auth in
            ProjectDocument.registerCommands(
                on: store, auth: auth,
                checkLibraryRoot: { path in
                    let s = state.withLock { $0 }
                    if let refusal = Engine.libraryRootRefusal(path, showMode: s.showMode, ingestBusy: s.ingestBusy) { throw refusal }
                })
        }
        func set(_ value: JSONValue) -> Result<CommandResult, CommandError> { store.execute("project.set", args: ["path": "/library/root", "value": value], role: .programmer) }

        _ = try set(.string(root.path + "/")).get()
        let canonical = URL(fileURLWithPath: root.path).standardizedFileURL.path
        #expect(store.project["library"]?["root"]?.string == canonical)
        #expect(set("relative/path").failureCode == "invalidArgs")
        #expect(set(.string(root.appending(path: "missing").path)).failureCode == "invalidArgs")
        #expect(set(1).failureCode == "invalidArgs")
        #expect(set("~").failureCode == nil && store.project["library"]?["root"]?.string == NSHomeDirectory())
        state.withLock { $0.showMode = true }
        #expect(set(.string(root.path)).failureCode == "showMode")
        state.withLock { $0 = (false, true) }
        #expect(set(.string(root.path)).failureCode == "ingestBusy")
        #expect(store.project["library"]?["root"]?.string == NSHomeDirectory())
        state.withLock { $0.ingestBusy = false }
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(set(.string(root.path)) == .failure(.showLocked))
    }

    @Test func canvasSetChangesSizeAndRateWithinLimits() throws {
        let showMode = Mutex(false)
        let (store, _) = testStore { ProjectDocument.registerCommands(on: $0, auth: $1, showModeOn: { showMode.withLock { $0 } }) }
        func format(_ w: Int, _ h: Int, _ fps: Double) -> JSONValue { ["id": 1, "width": .number(Double(w)), "height": .number(Double(h)), "fps": .number(fps)] }
        #expect(ProjectDocument.canvases(from: store.project).first?.fps == 60)

        _ = try store.execute("canvas.set", args: format(3840, 2160, 50), role: .programmer).get()
        var canvas = try #require(ProjectDocument.canvases(from: store.project).first)
        #expect((canvas.width, canvas.height, canvas.fps) == (3840, 2160, 50))
        _ = try store.execute("canvas.set", args: format(1280, 720, 24000.0 / 1001), role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).first?.fps == 23.976, "snapped to the list entry")

        for bad in [format(1921, 1080, 60), format(200, 200, 60), format(8194, 1080, 60), format(1920, 1080, 48), format(1920, 1080, 0)] {
            #expect(store.execute("canvas.set", args: bad, role: .programmer).failureCode == "invalidArgs")
        }
        #expect(store.execute("canvas.set", args: format(1920, 1080, 60), role: .operator).failureCode == "forbidden")
        showMode.withLock { $0 = true }
        #expect(store.execute("canvas.set", args: format(1920, 1080, 60), role: .programmer).failureCode == "showMode")
        _ = try store.execute("canvas.set", args: ["id": 1, "path": "/name", "value": "Main"], role: .programmer).get()
        showMode.withLock { $0 = false }
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.execute("canvas.set", args: format(1920, 1080, 60), role: .programmer) == .failure(.showLocked))
        _ = try store.execute("show.unlock", role: .programmer).get()

        _ = try store.execute("undo", role: .programmer).get()  // the name
        _ = try store.execute("undo", role: .programmer).get()  // 1280×720
        canvas = try #require(ProjectDocument.canvases(from: store.project).first)
        #expect((canvas.width, canvas.height, canvas.fps, canvas.name) == (3840, 2160, 50, "Canvas 1"))
    }

    /// B60: `sync.set` validates, writes `settings.json` › `sync` next to the passwords, applies, and is refused in show mode.
    @Test func syncSetValidatesSavesAndApplies() throws {
        let directory = try tempDir("sync")
        let file = directory.appending(path: "settings.json")
        let auth = RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger)
        try auth.setPassword("pw", for: .programmer)
        let store = StateStore(project: testProject(layers: 1, outputs: 1, libraryRoot: "/x"), logger: testLogger)
        let showMode = Mutex(false), applied = Mutex<[SyncSettings]>([])
        ProjectDocument.registerCommands(
            on: store, auth: auth, showModeOn: { showMode.withLock { $0 } }, applySync: { s in applied.withLock { $0.append(s) } })
        func stored() throws -> JSONValue? { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))["sync"] }

        _ = try store.execute("sync.set", args: ["port": 48812, "target": "127.0.0.1:48813"], role: .programmer).get()
        #expect(try stored() == ["port": 48812, "target": "127.0.0.1:48813"], "only the members given are written")
        _ = try store.execute("sync.set", args: ["interface": "en0", "target": "broadcast"], role: .programmer).get()
        #expect(try stored() == ["interface": "en0", "port": 48812, "target": "broadcast"], "fields left out keep their value")
        #expect(applied.withLock { $0.map(\.port) } == [48812, 48812])
        #expect(auth.verify("pw", for: .programmer), "the passwords stay in the file")
        #expect(MachineSettings.load(from: file).sync?.interface == "en0")
        #expect(store.rev == 0, "a machine setting, not a project change")

        for bad: JSONValue in [
            [:], ["port": 0], ["port": 65536], ["port": 8002.5], ["port": "8002"], ["port": 6454], ["port": 5568], ["port": 8000], ["port": 8001],
            ["interface": ""], ["interface": 1],
            ["target": "nope"], ["target": "10.0.0.256"], ["target": "10.0.0.2:0"], ["target": "10.0.0.2:x"], ["target": "10.0.0.2:1:2"],
        ] {
            #expect(store.execute("sync.set", args: bad, role: .programmer).failureCode == "invalidArgs", "\(bad)")
        }
        #expect(store.execute("sync.set", args: ["port": 9000], role: .operator).failureCode == "forbidden")
        showMode.withLock { $0 = true }
        #expect(store.execute("sync.set", args: ["port": 9000], role: .programmer).failureCode == "showMode")
        #expect(try stored()?["port"]?.int == 48812)
        #expect(applied.withLock { $0.count } == 2)
    }

    /// B4: `audio.set` validates, writes `settings.json` › `audio` next to the passwords, applies, and is refused in show
    /// mode; `device` null is the system default.
    @Test func audioSetValidatesSavesAndApplies() throws {
        let directory = try tempDir("audio")
        let file = directory.appending(path: "settings.json")
        let auth = RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger)
        try auth.setPassword("pw", for: .programmer)
        let store = StateStore(project: testProject(layers: 1, outputs: 1, libraryRoot: "/x"), logger: testLogger)
        let showMode = Mutex(false), applied = Mutex<[AudioOutputSettings]>([]), named = Mutex<[Bool]>([])
        ProjectDocument.registerCommands(
            on: store, auth: auth, showModeOn: { showMode.withLock { $0 } },
            applyAudio: { a, deviceNamed in
                applied.withLock { $0.append(a) }
                named.withLock { $0.append(deviceNamed) }
            })
        func stored() throws -> JSONValue? { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))["audio"] }

        _ = try store.execute("audio.set", args: ["device": "BuiltInSpeakerDevice"], role: .programmer).get()
        #expect(try stored() == ["device": "BuiltInSpeakerDevice"], "only the members given are written")
        _ = try store.execute("audio.set", args: ["offsetMs": 40], role: .programmer).get()
        #expect(try stored() == ["device": "BuiltInSpeakerDevice", "offsetMs": 40], "fields left out keep their value")
        _ = try store.execute("audio.set", args: ["device": .null], role: .programmer).get()
        #expect(try stored() == ["device": .null, "offsetMs": 40])
        #expect(applied.withLock { $0.map(\.device) } == ["BuiltInSpeakerDevice", "BuiltInSpeakerDevice", nil])
        #expect(applied.withLock { $0.map(\.offsetMs) } == [0, 40, 40])
        #expect(named.withLock { $0 } == [true, false, true], "an audio.set that names a device rebuilds the output, also the same one")
        #expect(auth.verify("pw", for: .programmer), "the passwords stay in the file")
        #expect(MachineSettings.load(from: file).audio == applied.withLock { $0.last })
        #expect(store.rev == 0, "a machine setting, not a project change")

        for bad: JSONValue in [[:], ["device": ""], ["device": .string(String(repeating: "x", count: 256))], ["device": 3], ["offsetMs": 200.5], ["offsetMs": -201], ["offsetMs": "10"]] {
            #expect(store.execute("audio.set", args: bad, role: .programmer).failureCode == "invalidArgs", "\(bad)")
        }
        #expect(store.execute("audio.set", args: ["offsetMs": 0], role: .operator).failureCode == "forbidden")
        showMode.withLock { $0 = true }
        #expect(store.execute("audio.set", args: ["offsetMs": 0], role: .programmer).failureCode == "showMode")
        #expect(try stored()?["offsetMs"]?.int == 40)
        #expect(applied.withLock { $0.count } == 3)
    }

    /// B283: `watchdog.set` validates against the watchdog's own bounds, writes `settings.json` › `watchdog` next to the
    /// passwords, applies, and like the other machine settings is programmer-only and refused under the show lock. Show
    /// mode refuses a bound and accepts off.
    @Test func watchdogSetValidatesSavesAndApplies() throws {
        let directory = try tempDir("watchdog")
        let file = directory.appending(path: "settings.json")
        let auth = RoleAuth(settingsURL: file, shellTokenURL: nil, iterations: 1000, logger: testLogger)
        try auth.setPassword("pw", for: .programmer)
        let store = StateStore(project: testProject(layers: 1, outputs: 1, libraryRoot: "/x"), logger: testLogger)
        let showMode = Mutex(false), applied = Mutex<[Double?]>([])
        ProjectDocument.registerCommands(
            on: store, auth: auth, showModeOn: { showMode.withLock { $0 } }, applyWatchdog: { seconds in applied.withLock { $0.append(seconds) } })
        func stored() throws -> JSONValue? { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file))["watchdog"] }

        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": 30], role: .programmer).get()
        #expect(try stored() == ["exitAfterSeconds": 30])
        #expect(MachineSettings.load(from: file).watchdog?.exitAfterSeconds == 30, "what the engine reads at its next start")
        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": 5], role: .programmer).get()
        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": 3600], role: .programmer).get()
        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": .null], role: .programmer).get()
        #expect(try stored() == ["exitAfterSeconds": .null])
        #expect(MachineSettings.load(from: file).watchdog?.exitAfterSeconds == nil, "off")
        #expect(applied.withLock { $0 } == [30, 5, 3600, nil])
        #expect(auth.verify("pw", for: .programmer), "the passwords stay in the file")
        #expect(store.rev == 0, "a machine setting, not a project change")

        for bad: JSONValue in [[:], ["exitAfterSeconds": 4.9], ["exitAfterSeconds": 0], ["exitAfterSeconds": -30], ["exitAfterSeconds": 3601], ["exitAfterSeconds": "30"], ["exitAfterSeconds": true]] {
            #expect(store.execute("watchdog.set", args: bad, role: .programmer).failureCode == "invalidArgs", "\(bad)")
        }
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": 30], role: .operator).failureCode == "forbidden")
        // show mode: a bound is refused and the one in use stays; off is accepted, saved and applied
        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": 30], role: .programmer).get()
        showMode.withLock { $0 = true }
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": 60], role: .programmer).failureCode == "showMode")
        #expect(try stored() == ["exitAfterSeconds": 30])
        #expect(applied.withLock { $0 } == [30, 5, 3600, nil, 30])
        _ = try store.execute("watchdog.set", args: ["exitAfterSeconds": .null], role: .programmer).get()
        #expect(try stored() == ["exitAfterSeconds": .null])
        #expect(applied.withLock { $0 } == [30, 5, 3600, nil, 30, nil])
        showMode.withLock { $0 = false }
        _ = try store.execute("show.lock", args: [:], role: .programmer).get()
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": 30], role: .programmer).failureCode == "showLocked")
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": .null], role: .programmer).failureCode == "showLocked")
        #expect(try stored() == ["exitAfterSeconds": .null])
        #expect(applied.withLock { $0.count } == 6)
        // a settings.json that does not read: refused, nothing applied, the file left as it is
        _ = try store.execute("show.unlock", args: [:], role: .programmer).get()
        try Data("{ not json".utf8).write(to: file)
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": 30], role: .programmer).failureCode == "failed")
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ not json")
        #expect(applied.withLock { $0.count } == 6)
        // off is the exception: it answers the failure and leaves the file, but holds for this run
        #expect(store.execute("watchdog.set", args: ["exitAfterSeconds": .null], role: .programmer).failureCode == "failed")
        #expect(try String(contentsOf: file, encoding: .utf8) == "{ not json")
        #expect(applied.withLock { $0 } == [30, 5, 3600, nil, 30, nil, nil])
    }

    /// B4: settings.json `audio.device` read by hand: a string is the UID, absent or null the system default, and an
    /// empty or non-string one is a problem that leaves the default and keeps `offsetMs`.
    @Test func audioDeviceIsReadFromTheSettingsFile() throws {
        func read(_ json: String) throws -> MachineSettings { try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8)) }
        #expect(try read(#"{"audio":{"device":"AppleUSBAudioEngine:1","offsetMs":30}}"#).audio?.device == "AppleUSBAudioEngine:1")
        #expect(try read(#"{"audio":{"device":null}}"#).audio?.device == nil)
        #expect(try read(#"{"audio":{"offsetMs":30}}"#).audio?.device == nil)
        for bad in [#"{"audio":{"device":"","offsetMs":30}}"#, #"{"audio":{"device":7,"offsetMs":30}}"#] {
            let settings = try read(bad)
            #expect(settings.audio?.device == nil && settings.audio?.offsetMs == 30 && settings.problems.contains { $0.hasPrefix("audio.device") }, "\(bad)")
        }
    }

    /// B31: undo in show mode changes the project but not the render until show mode ends; a failed switch puts the
    /// rendered canvas back into the project and reports the error.
    @MainActor @Test func canvasSwitchDefersInShowModeAndRevertsOnFailure() async throws {
        let showMode = Mutex(false), fail = Mutex(false), applied = Mutex<[Int]>([])
        let (store, _) = testStore(project: testProject(layers: 1, outputs: 1, libraryRoot: "/x")) {
            ProjectDocument.registerCommands(on: $0, auth: $1, showModeOn: { showMode.withLock { $0 } })
        }
        let switcher = CanvasSwitch(
            rendered: ProjectDocument.CanvasLayout(ProjectDocument.defaultCanvas), isDeferred: { showMode.withLock { $0 } },
            apply: { layout in
                if fail.withLock({ $0 }) { throw RenderError.pipeline("no memory") }
                applied.withLock { $0.append(layout.first.width) }
            },
            revert: { rendered, _ in
                var project = store.project
                try? ProjectDocument.setCanvasLayout(rendered, in: &project)
                store.correct(project["canvases"]!, at: "/canvases")
            })
        store.onProjectChanged = { document in switcher.request(ProjectDocument.layout(from: document)) }
        func settle() async throws { for _ in 0..<50 { try await Task.sleep(for: .milliseconds(5)) } }

        _ = try store.execute("canvas.set", args: ["id": 1, "width": 3840, "height": 2160, "fps": 50], role: .programmer).get()
        try await settle()
        #expect(applied.withLock { $0 } == [3840])
        showMode.withLock { $0 = true }
        _ = try store.execute("undo", role: .programmer).get()
        try await settle()
        #expect(ProjectDocument.canvases(from: store.project).first?.width == 1920)
        #expect(applied.withLock { $0 } == [3840], "not applied in show mode")
        #expect(switcher.live["pending"]?.bool == true && switcher.live["width"]?.int == 3840)
        showMode.withLock { $0 = false }
        switcher.run()  // the engine calls this when show mode ends
        try await settle()
        #expect(applied.withLock { $0 } == [3840, 1920])
        #expect(switcher.live["pending"]?.bool == false)

        fail.withLock { $0 = true }
        _ = try store.execute("canvas.set", args: ["id": 1, "width": 1280, "height": 720, "fps": 25], role: .programmer).get()
        try await settle()
        let canvas = try #require(ProjectDocument.canvases(from: store.project).first)
        #expect((canvas.width, canvas.fps) == (1920, 60), "the rendered canvas is back in the project")
        #expect(switcher.live["error"]?.string?.contains("no memory") == true && switcher.live["pending"]?.bool == false)
    }

    /// Multiple canvases: add (shared rate, cap), per-layer assignment, slices on a canvas, remove moves both to canvas 1.
    @Test func canvasAddRemoveAndLayerAssignment() throws {
        let showMode = Mutex(false)
        let (store, _) = testStore(project: testProject(layers: 8, outputs: 1, libraryRoot: "/x")) {
            ProjectDocument.registerCommands(on: $0, auth: $1, showModeOn: { showMode.withLock { $0 } })
        }
        func ids() -> [Int] { ProjectDocument.canvases(from: store.project).map(\.id) }

        #expect(try store.execute("canvas.add", args: ["width": 1280, "height": 720], role: .programmer).get().value == 2)
        let wall = try #require(ProjectDocument.canvases(from: store.project).last)
        #expect((wall.name, wall.width, wall.height, wall.fps) == ("Canvas 2", 1280, 720, 60))
        #expect(store.execute("canvas.add", args: ["width": 1280, "height": 720, "fps": 50], role: .programmer).failureCode == "invalidArgs", "one shared rate")
        #expect(store.execute("canvas.add", args: ["width": 1281, "height": 720], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("canvas.add", args: ["width": 1280, "height": 720], role: .operator).failureCode == "forbidden")
        showMode.withLock { $0 = true }
        #expect(store.execute("canvas.add", args: ["width": 1280, "height": 720], role: .programmer).failureCode == "showMode")
        #expect(store.execute("canvas.remove", args: ["id": 2], role: .programmer).failureCode == "showMode")
        showMode.withLock { $0 = false }
        _ = try store.execute("canvas.add", args: ["width": 640, "height": 480, "fps": 60, "name": "Side"], role: .programmer).get()
        _ = try store.execute("canvas.add", args: ["width": 640, "height": 480], role: .programmer).get()
        #expect(ids() == [1, 2, 3, 4])
        #expect(store.execute("canvas.add", args: ["width": 640, "height": 480], role: .programmer).failureCode == "invalidArgs", "at most 4")
        _ = try store.execute("canvas.remove", args: ["id": 4], role: .programmer).get()

        // the rate: canvas 1 changes it for all, another canvas may not differ
        _ = try store.execute("canvas.set", args: ["id": 1, "width": 1920, "height": 1080, "fps": 50], role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).allSatisfy { $0.fps == 50 })
        #expect(store.execute("canvas.set", args: ["id": 2, "width": 1280, "height": 720, "fps": 60], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("canvas.set", args: ["id": 2, "width": 1920, "height": 1080, "fps": 50], role: .programmer).get()
        #expect(ProjectDocument.layout(from: store.project).canvases.map(\.width) == [1920, 1920, 640])

        // layers 5–8 on canvas 2
        for layer in 5...8 { _ = try store.execute("layer.set", args: ["layer": .number(Double(layer)), "canvas": 2], role: .programmer).get() }
        #expect(ProjectDocument.layerCanvases(from: store.project) == [5: 2, 6: 2, 7: 2, 8: 2])
        #expect(Engine.layerCanvas(project: store.project, layers: 8) == [1, 1, 1, 1, 2, 2, 2, 2])
        #expect(store.execute("layer.set", args: ["layer": 9, "canvas": 2], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("layer.set", args: ["layer": 1, "canvas": 7], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("layer.set", args: ["layer": 1, "canvas": 2], role: .operator).failureCode == "forbidden")
        _ = try store.execute("layer.set", args: ["layer": 8, "canvas": 1], role: .programmer).get()
        #expect(ProjectDocument.layerCanvases(from: store.project)[8] == nil, "canvas 1 is stored as the default")

        // a slice on canvas 2; a canvas that does not exist is refused
        _ = try store.execute("output.add", role: .programmer).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/slices/0/canvas", "value": 2], role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].slices[0].canvas == 2)
        #expect(store.execute("output.set", args: ["id": 1, "path": "/slices/0/canvas", "value": 9], role: .programmer).failureCode == "invalidArgs")

        // remove: canvas 1 never, the others move their layers and slices to canvas 1 in one undo step
        #expect(store.execute("canvas.remove", args: ["id": 1], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("canvas.remove", args: ["id": 9], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("canvas.remove", args: ["id": 2], role: .programmer).get()
        #expect(ids() == [1, 3])
        #expect(ProjectDocument.layerCanvases(from: store.project).isEmpty)
        #expect(ProjectDocument.outputs(from: store.project)[0].slices[0].canvas == 1)
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.execute("layer.set", args: ["layer": 1, "canvas": 3], role: .programmer) == .failure(.showLocked))
        #expect(store.execute("canvas.add", args: ["width": 640, "height": 480], role: .programmer) == .failure(.showLocked))
        _ = try store.execute("show.unlock", role: .programmer).get()
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ids() == [1, 2, 3])
        #expect(ProjectDocument.layerCanvases(from: store.project) == [5: 2, 6: 2, 7: 2])
        #expect(ProjectDocument.outputs(from: store.project)[0].slices[0].canvas == 2)

        // fewer layers drop their assignment
        _ = try store.execute("layers.setCount", args: ["count": 6], role: .programmer).get()
        #expect(ProjectDocument.layerCanvases(from: store.project) == [5: 2, 6: 2])

        // a failed switch writes the rendered layout back: canvas 3 goes, canvas 2 keeps its name
        var project = store.project
        try ProjectDocument.setCanvasLayout(.init(fps: 50, canvases: [.init(id: 1, width: 1920, height: 1080), .init(id: 2, width: 1280, height: 720)]), in: &project)
        #expect(ProjectDocument.canvases(from: project).map(\.id) == [1, 2] && ProjectDocument.canvases(from: project)[1].width == 1280)
        // …and what was put on canvas 3 meanwhile goes back to canvas 1
        _ = try store.execute("layer.set", args: ["layer": 6, "canvas": 3], role: .programmer).get()
        project = store.project
        try ProjectDocument.moveToCanvas1(keeping: [1, 2], in: &project)
        #expect(ProjectDocument.layerCanvases(from: project) == [5: 2])

        // GPU memory: all canvases together at most 4 × UHD
        _ = try store.execute("canvas.set", args: ["id": 2, "width": 7680, "height": 3840, "fps": 50], role: .programmer).get()
        let tooMuch = store.execute("canvas.set", args: ["id": 3, "width": 3840, "height": 2160, "fps": 50], role: .programmer)
        #expect(tooMuch.failureCode == "invalidArgs")
        #expect(store.execute("canvas.add", args: ["width": 3840, "height": 2160], role: .programmer).failureCode == "invalidArgs")
    }

    /// While a canvas does not render (switch deferred in show mode, or failed), its layers draw into canvas 1 and the
    /// slices that show it show canvas 1; a slice on a canvas the project does not have stays black.
    @Test func layersAndSlicesWaitingForACanvasUseCanvas1() {
        var output = OutputConfig(id: 1)
        output.slices = [SliceConfig(id: 1), SliceConfig(id: 2), SliceConfig(id: 3)]
        output.slices[1].canvas = 2
        output.slices[2].canvas = 9
        let use = Engine.effectiveCanvasUse(layers: [1, 2, 3], outputs: [output], rendering: [1, 3], project: [1, 2, 3])
        #expect(use.layers == [1, 1, 3])
        #expect(use.outputs[0].slices.map(\.canvas) == [1, 1, 9])
        let rendering = Engine.effectiveCanvasUse(layers: [1, 2, 3], outputs: [output], rendering: [1, 2, 3], project: [1, 2, 3])
        #expect(rendering.layers == [1, 2, 3] && rendering.outputs == [output])
    }

    @Test func projectCanvasWinsOverSceneDefaultsAndASceneFileWinsOverTheProject() throws {
        var project = testProject(layers: 1, outputs: 1, libraryRoot: "/x")
        #expect(Engine.startCanvas(project: nil, scene: nil) == (1920, 1080, 60))
        try ProjectDocument.setCanvasFormat((3840, 2160, 50), in: &project)
        #expect(Engine.startCanvas(project: project, scene: nil) == (3840, 2160, 50))
        var scene = SceneConfig()
        scene.canvasWidth = 1280
        scene.canvasHeight = 720
        scene.fps = 30
        #expect(Engine.startCanvas(project: project, scene: scene) == (1280, 720, 30))
        try ProjectDocument.setCanvasFormat((7, 7, 13), in: &project)  // hand-edited
        #expect(Engine.startCanvas(project: project, scene: nil) == (1920, 1080, 60))

        // a project saved before canvases had a rate reads as 60
        let old = try JSONDecoder().decode(CanvasConfig.self, from: Data(#"{"id":1,"name":"Canvas 1","width":1920,"height":1080}"#.utf8))
        #expect(old.fps == 60)
    }

    @Test func removingTheClockMasterOutputClearsIt() throws {
        let (store, _) = testStore(outputs: 0)
        _ = try store.execute("output.add", role: .programmer).get()
        _ = try store.execute("output.add", role: .programmer).get()
        _ = try store.execute("canvas.set", args: ["id": 1, "path": "/clockMaster", "value": 2], role: .programmer).get()
        _ = try store.execute("output.remove", args: ["id": 1], role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).first?.clockMaster == 2)
        _ = try store.execute("output.remove", args: ["id": 2], role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).first?.clockMaster == nil)
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.canvases(from: store.project).first?.clockMaster == 2, "one undo restores both")
    }

    @Test func dragEditsFromOneClientCoalesceIntoOneUndoStep() throws {
        let (store, _) = testStore(outputs: 0)
        _ = try store.execute("output.add", role: .programmer).get()
        let a = RecordingClient(role: .programmer), b = RecordingClient(role: .programmer)
        let before = store.historyDepth.undo
        for v in [10, 20, 30] { _ = try store.execute("output.set", args: ["id": 1, "path": "/blend/right/overlap", "value": .number(Double(v))], role: .programmer, from: a).get() }
        #expect(store.historyDepth.undo == before + 1)
        _ = try store.execute("output.set", args: ["id": 1, "path": "/blend/right/overlap", "value": 40], role: .programmer, from: b).get()
        _ = try store.execute("output.set", args: ["id": 1, "path": "/blend/left/overlap", "value": 5], role: .programmer, from: b).get()
        #expect(store.historyDepth.undo == before + 3, "another client or another path starts a new entry")
        _ = try store.execute("undo", role: .programmer).get()
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].blend.right.overlap == 30)
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].blend.right.overlap == 0, "the whole drag undoes at once")
        _ = try store.execute("redo", role: .programmer).get()
        #expect(ProjectDocument.outputs(from: store.project)[0].blend.right.overlap == 30)
    }

    @Test func outputBindingResolvesByIdentityAndElectsTheMaster() {
        let displays = [
            DisplayInfo(id: 7, uuid: "A", name: "LG", pixelWidth: 3840, pixelHeight: 2160, scale: 2, hz: 60, isMain: true, isBuiltin: false, modes: []),
            DisplayInfo(id: 9, uuid: "B", name: "Epson", pixelWidth: 1920, pixelHeight: 1200, scale: 1, hz: 60, isMain: false, isBuiltin: false, modes: []),
        ]
        var left = OutputConfig(id: 1), right = OutputConfig(id: 2), gone = OutputConfig(id: 3), free = OutputConfig(id: 4)
        left.display = DisplayIdentity(uuid: "B", name: "Epson")
        right.display = DisplayIdentity(uuid: "B", name: "Epson")
        gone.display = DisplayIdentity(uuid: "Z", name: "Unplugged")
        let binding = OutputBinding.resolve(outputs: [left, right, gone, free], displays: displays)
        #expect(binding.byDisplay == [9: [1, 2]])
        #expect(binding.lost == [3] && binding.unassigned == [4])
        #expect(OutputBinding.master(outputs: [left, right, gone, free], binding: binding, clockMaster: nil) == 9)
        #expect(OutputBinding.master(outputs: [left, right, gone, free], binding: binding, clockMaster: 3) == 9, "a lost clock master falls back to the first bound output")
        // unplug B: everything on it is lost, the master is gone
        let after = OutputBinding.resolve(outputs: [left, right, gone, free], displays: [displays[0]])
        #expect(after.byDisplay.isEmpty && after.lost == [1, 2, 3])
        #expect(OutputBinding.master(outputs: [left, right, gone, free], binding: after, clockMaster: nil) == nil)
    }
}

struct StateStoreRedactionTests {
    @Test func rolesGetRedactedDocumentsAndPatches() throws {
        let (store, _) = testStore(outputs: 0)
        store.setLive("/Users/x/lib", at: JSONPointer(tokens: ["library", "root"]))
        store.queue.sync {}
        let monitor = RecordingClient(role: .monitor)
        let programmer = RecordingClient(role: .programmer)
        store.admit(monitor, role: monitor.role, caps: [:]) {}
        store.admit(programmer, role: programmer.role, caps: [:]) {}

        let welcome = try JSONDecoder().decode(JSONValue.self, from: Data(store.welcome(role: .monitor, caps: [:]).utf8))
        #expect(welcome["project"]?["library"]?["root"]?.string == "")
        #expect(welcome["live"]?["library"]?["root"]?.string == "")
        let full = try JSONDecoder().decode(JSONValue.self, from: Data(store.welcome(role: .programmer, caps: [:]).utf8))
        #expect(full["project"]?["library"]?["root"]?.string == "/tmp/lib")

        _ = try store.execute("project.set", args: ["path": "/library/root", "value": "/elsewhere"], role: .programmer).get()
        #expect(monitor.patches.last?["ops"]?.array?.first?["value"]?.string == "")
        #expect(monitor.patches.last?["rev"] == programmer.patches.last?["rev"])
        #expect(programmer.patches.last?["ops"]?.array?.first?["value"]?.string == "/elsewhere")
        #expect(store.snapshot(role: .monitor).contains("/elsewhere") == false)
    }
}

extension StateStoreTests {
    /// B69: forget one number or every one not running; never a running one; programmer, undoable, refused under show lock.
    @Test func syphonForgetFreesNumbersThatAreNotRunning() throws {
        var project = testProject(layers: 2, outputs: 1)
        let numbers = [(150, "Resolume"), (151, "Simple Server"), (152, "MadMapper")].map { LiveCatalog.Entry(kind: .syphon, file: $0.0, source: $0.1, name: "") }
        try project.set(ProjectDocument.liveValue(numbers), at: "/syphon")
        let (store, _) = testStore(project: project) { ProjectDocument.registerCommands(on: $0, auth: $1, liveRunning: { [150] }) }

        #expect(store.execute("syphon.forget", args: ["file": 151], role: .operator).failureCode == "forbidden")
        #expect(store.execute("syphon.forget", args: ["file": 150], role: .programmer).failureCode == "invalidArgs")
        #expect(store.execute("syphon.forget", args: ["file": 160], role: .programmer).failureCode == "invalidArgs")
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        #expect(syphonFiles(store) == [150, 152])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(syphonFiles(store) == [150, 151, 152])
        _ = try store.execute("syphon.forget", role: .programmer).get()
        #expect(syphonFiles(store) == [150])

        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.execute("undo", role: .programmer) == .failure(.showLocked))
        #expect(store.execute("syphon.forget", role: .programmer) == .failure(.showLocked))
        // the engine's own numbering still lands under show lock (a new server numbered mid-show)
        store.correct(at: "/syphon") { ProjectDocument.liveValue(numbers) }
        #expect(syphonFiles(store) == [150, 151, 152])
    }

    /// Keyed by file, a forget and its undo touch one key: numbers recorded in between stay (B69).
    @Test func syphonForgetUndoKeepsNumbersRecordedMeanwhile() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A", name: ""), syphonServer(153, "X", name: "")]) }
        _ = try store.execute("syphon.forget", args: ["file": 153], role: .programmer).get()
        // Y and Z get numbers (the engine records them); Z then stops, its entry stays
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A", name: ""), syphonServer(151, "Y", name: ""), syphonServer(152, "Z", name: "")]) }
        _ = try store.execute("undo", role: .programmer).get()
        #expect(syphonFiles(store) == [150, 151, 152, 153])
        #expect(ProjectDocument.liveNumbers(.syphon, from: store.project).map(\.source) == ["A", "Y", "Z", "X"])
    }

    /// Undoing a forget would overwrite a server that took the number meanwhile and has since stopped (B90).
    @Test func syphonForgetUndoRefusedWhenAnotherServerHoldsTheNumber() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "N")]) }
        _ = try store.execute("project.set", args: ["path": "/name", "value": "Tour"], role: .programmer).get()
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        // Y takes 151 as the lowest free number, then stops: the engine leaves its entry
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "App")]) }
        let refused = store.execute("undo", role: .programmer)
        #expect(refused == .failure(CommandError("historyConflict", "Syphon number 151 is now held by App/Server; undo/redo refused")))
        #expect(syphonApps(store) == ["A", "App"])
        // the conflict does not clear up by itself: the entry is dropped, the next undo reaches the change before it
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["name"] != "Tour")
        #expect(syphonApps(store) == ["A", "App"])
    }

    /// A free number, or the same name on it (the engine wrote it back), is no conflict (B90).
    @Test func syphonForgetUndoAllowedWhenTheNumberIsFreeOrHeldByTheSameName() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "N")]) }
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        _ = try store.execute("undo", role: .programmer).get()
        #expect(syphonApps(store) == ["A", "N"])
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "N")]) }
        _ = try store.execute("undo", role: .programmer).get()
        #expect(syphonApps(store) == ["A", "N"])
    }

    /// The entry a redo puts back is checked too: forget, undo, redo, Y takes the number, the undo is refused (B90).
    @Test func syphonForgetRedoneThenUndoRefusedWhenAnotherServerHoldsTheNumber() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "N")]) }
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        _ = try store.execute("undo", role: .programmer).get()
        _ = try store.execute("redo", role: .programmer).get()
        #expect(store.project["syphon"] == [:])
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(151, "App")]) }
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Syphon number 151 is now held by App/Server; undo/redo refused")))
        #expect(ProjectDocument.liveNumbers(.syphon, from: store.project).map(\.source) == ["App"])
    }

    /// Undoing a forget must not put a name on a second number: forget A@150 and N@151, N takes 150 and stops, the undo
    /// of the N forget would re-add 151=N (B92).
    @Test func syphonForgetUndoRefusedWhenTheNameSitsOnAnotherNumber() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "A"), syphonServer(151, "N")]) }
        _ = try store.execute("syphon.forget", args: ["file": 150], role: .programmer).get()
        _ = try store.execute("syphon.forget", args: ["file": 151], role: .programmer).get()
        // N announces again and takes 150 as the lowest free number, then stops
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "N")]) }
        let refused = store.execute("undo", role: .programmer)
        #expect(refused == .failure(CommandError("historyConflict", "Syphon server N/Server is now on number 150; undo/redo refused")))
        #expect(ProjectDocument.liveNumbers(.syphon, from: store.project).map(\.file) == [150])
        #expect(store.historyDepth.undo == 1)
    }

    /// A twin on a running server's number is no conflict: the catalog drops it (B92). Forget-all frees 151=N and 152=M,
    /// N starts and takes 150; the undo puts M back on 152.
    @Test func syphonForgetUndoAllowedWhenTheTwinRuns() throws {
        var project = testProject(layers: 2, outputs: 1)
        try project.set(ProjectDocument.liveValue([syphonServer(151, "N"), syphonServer(152, "M")]), at: "/syphon")
        let running = Mutex<Set<Int>>([])
        let (store, _) = testStore(project: project) { ProjectDocument.registerCommands(on: $0, auth: $1, liveRunning: { running.withLock { $0 } }) }
        _ = try store.execute("syphon.forget", role: .programmer).get()
        running.withLock { $0 = [150] }
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "N")]) }
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["syphon"]?["150"]?["app"]?.string == "N")
        #expect(store.project["syphon"]?["152"]?["app"]?.string == "M")
    }

    /// B332: a JSON Pointer path builds depth a message's own nesting does not show. `project.set` under `/ui`, `output.set`
    /// and `timecode.set` with a path of 5000 tokens (about 10 KB) are refused with invalidArgs, on a thread with a GCD
    /// worker's 512 KB stack, and the store answers afterwards; one token past the depth limit is refused, at it accepted.
    /// Before, the store built the document (or encoded it to check it) and overflowed the stack: in the engine from
    /// about 170 tokens (release build), where autosave and the patch broadcast encode it.
    @Test func deepPathsAreRefused() async throws {
        let (store, _) = testStore(outputs: 1) {
            ProjectDocument.registerCommands(on: $0, auth: $1)
            ShowCommands.register(on: $0, hooks: .noop)
        }
        func a(_ n: Int) -> String { String(repeating: "/a", count: n) }
        let calls: [(String, JSONValue)] = [
            ("project.set", ["path": .string("/ui" + a(5000)), "value": 1]),
            ("output.set", ["id": 1, "path": .string(a(5000)), "value": 1]),
            ("timecode.set", ["path": .string(a(5000)), "value": 1]),
            ("project.set", ["path": .string("/ui" + a(JSONValue.depthLimit)), "value": 1]),  // 65 tokens: 65 levels with the root
        ]
        for (name, args) in calls {
            let code = await onWorkerStack { store.execute(name, args: args, role: .programmer).failureCode }
            #expect(code == "invalidArgs", "\(name)")
        }
        let atLimit: JSONValue = ["path": .string("/ui" + a(JSONValue.depthLimit - 1)), "value": 1]  // 64 tokens
        #expect(await onWorkerStack { store.execute("project.set", args: atLimit, role: .programmer).failureCode } == nil)
        #expect(store.project.nests(deeperThan: JSONValue.depthLimit - 1) && !store.project.nests(deeperThan: JSONValue.depthLimit))
    }

    /// B332: a patch goes out whole when its value is as deep as a document may be: one 63 deep at a top-level key (64
    /// levels in the project) sits 65 deep in the message, past what `JSONValue` decodes, so the message is encoded
    /// without decoding the operations back first (which sent `"ops":[]`).
    @Test func aPatchAsDeepAsTheDocumentGoesOutWhole() throws {
        final class TextClient: StateClient, @unchecked Sendable {
            let role = Role.programmer, texts = Mutex<[String]>([])
            func send(text: String, droppable: Bool) -> Bool { texts.withLock { $0.append(text) }; return true }
            func disconnect(reason: String) {}
        }
        let (store, _) = testStore(outputs: 0)
        let client = TextClient()
        store.admit(client, role: client.role, caps: [:]) {}
        var value: JSONValue = [:]
        for _ in 0..<(JSONValue.depthLimit - 2) { value = ["a": value] }
        store.correct(value, at: "/deep")
        #expect(store.project.nests(deeperThan: JSONValue.depthLimit - 1) && !store.project.nests(deeperThan: JSONValue.depthLimit))
        let patch = try #require(client.texts.withLock { $0 }.last { $0.hasPrefix(#"{"doc":"project","ops":"#) })
        #expect(patch.hasPrefix(#"{"doc":"project","ops":[{"op":"add","path":"/deep","value":{"a":"#))
        #expect(patch.filter { $0 == "{" }.count == JSONValue.depthLimit + 1)
    }

    /// The engine records a new number with no client connected (a headless show driven by a console, B69).
    @Test func syphonNumbersAreRecordedWithoutClients() {
        let (store, _) = testStore(outputs: 0)
        let catalog = LiveCatalog(.syphon)
        catalog.update(running: [LiveCatalog.Entry(kind: .syphon, file: 0, source: "Resolume", name: "Out", runtimeID: "a")])
        pick(catalog, LiveCatalog.Entry(kind: .syphon, file: 0, source: "Resolume", name: "Out", runtimeID: "a"))
        #expect(store.clientCount == 0)
        Engine.recordLiveNumbers(catalog, into: store, applied: store.project["syphon"] ?? [:])
        #expect(store.project["syphon"]?["150"]?["app"]?.string == "Resolume")
        // B332: the 10 Hz feed records again only on a change: an unchanged catalog commits nothing, also against a stale
        // `applied` (the document hook not yet run)
        let rev = store.rev
        for _ in 0..<10 {
            Engine.recordLiveNumbers(catalog, into: store, applied: store.project["syphon"] ?? [:])
            Engine.recordLiveNumbers(catalog, into: store, applied: [:])
        }
        #expect(store.rev == rev)
    }
}

struct LibraryRedactionTests {
    @Test func monitorSnapshotHasNoAbsolutePaths() {
        let item = LibraryItem(folder: 1, file: 1, name: "a.mov", path: "/Users/x/lib/001_a/001_a.mov", kind: .movie, status: .playable, reason: nil, metadata: nil, thumbnail: nil, modified: 0, size: 1)
        let snapshot = LibrarySnapshot(root: "/Users/x/lib", rootExists: true, folders: [LibraryFolder(number: 1, name: "a", path: "/Users/x/lib/001_a", items: [item])], scannedAt: 0, fileCount: 1, invalidCount: 0)
        let redacted = snapshot.redacted()
        #expect(redacted.root == "")
        #expect(redacted.folders[0].path == "001_a")
        #expect(redacted.folders[0].items[0].path == "001_a/001_a.mov")
        #expect(redacted.fileCount == 1)
    }

    @Test func admitSendsRedactedWelcomeAndSetsRoleAtomically() throws {
        let (store, _) = testStore(outputs: 0)
        let client = RecordingClient(role: .monitor)
        var set = false
        store.admit(client, role: .monitor, caps: [:]) { set = true }
        #expect(set)
        #expect(client.messages.withLock { $0.first?["t"]?.string } == "welcome")
        #expect(client.messages.withLock { $0.first?["project"]?["library"]?["root"]?.string } == "")
        #expect(store.clientCount == 1)
    }
}

/// B120 step 2 (DESIGN.md §6.6 item 2): `patch.setMany`, the existence check and slot placement in `layers.setCount`.
extension StateStoreTests {
    static func entries(_ list: [(String, String, Int)]) -> JSONValue {
        ["entries": .array(list.map { ["fixture": .string($0.0), "universe": .string($0.1), "address": .number(Double($0.2))] })]
    }

    static func layers(_ store: StateStore) -> [Int: Patch.Slot] {
        var result: [Int: Patch.Slot] = [:]
        for e in ProjectDocument.patch(from: store.project)?.entries ?? [] {
            if case .layer(let n) = e.fixture { result[n] = Patch.Slot(e.universe, e.address) }
        }
        return result
    }

    @Test func patchSetManyIsOneUndoStepAndAllOrNothing() throws {
        let (store, _) = testStore(outputs: 0)  // Layers 1–2 at artnet:0.0.0 1 and 65, Master at artnet:0.0.1 1
        let before = try #require(ProjectDocument.patch(from: store.project))
        _ = try store.execute("patch.setMany", args: Self.entries([("Layer 1", "artnet:0.0.4", 1), ("Layer 2", "artnet:0.0.4", 65), ("Master", "sacn:9", 0)]), role: .programmer).get()
        let patch = try #require(ProjectDocument.patch(from: store.project))
        #expect(patch.entry(for: .layer(1)) == PatchEntry(fixture: .layer(1), universe: UniverseID(.artnet, 4), address: 1))
        #expect(patch.entry(for: .layer(2))?.address == 65 && patch.entry(for: .master) == nil)
        #expect(store.historyDepth == (1, 0))
        _ = try store.execute("undo", role: .programmer).get()
        #expect(ProjectDocument.patch(from: store.project) == before)
        let bad: [(entries: [(String, String, Int)], message: String)] = [
            ([("Layer 1", "artnet:0.0.4", 1), ("Layer 2", "artnet:0.0.4", 500)], "entry 2: Layer 2 does not fit at 500; nothing was patched"),
            ([("Layer 1", "artnet:0.0.4", 1), ("Camera 1", "artnet:0.0.4", 65)], "entry 2: fixture must be"),
            ([("Layer 1", "artnet:0.0.4", 1), ("Layer 2", "artnet:9", 65)], "entry 2: universe must be"),
            ([("Output 1", "artnet:0.0.4", 129), ("Layer 1", "artnet:0.0.4", 1)], "entry 1: there is no output 1"),
            ([("Layer 1", "artnet:0.0.4", 1), ("Layer 1", "artnet:0.0.4", 0)], "Layer 1 is listed twice; nothing was patched"),
        ]
        for c in bad {
            let result = store.execute("patch.setMany", args: Self.entries(c.entries), role: .programmer)
            #expect(result.failureCode == "invalidArgs" && result.failureMessage?.hasPrefix(c.message) == true, "\(c.entries): \(result)")
        }
        #expect(store.execute("patch.setMany", args: ["entries": "Layer 1"], role: .programmer).failureCode == "invalidArgs")
        #expect(ProjectDocument.patch(from: store.project) == before && store.historyDepth == (0, 1), "refused batches change nothing")
        let one = Self.entries([("Layer 1", "artnet:0.0.4", 1)])
        #expect(store.execute("patch.setMany", args: one, role: .operator) == .failure(.forbidden))
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.execute("patch.setMany", args: one, role: .programmer) == .failure(.showLocked))
    }

    /// DESIGN.md §6.6: an address only for a fixture that exists; address 0 for any, so a stale entry can still go.
    @Test func anAddressNeedsAFixtureThatExists() throws {
        let auth = testAuth()
        // a project from before the check: Layer 3 patched above a layer count of 2
        let store = StateStore(project: ProjectDocument.initial(patch: .standard(layers: 3, outputs: 0), layerCount: 2, libraryRoot: "/tmp/lib", policy: .dmx), logger: testLogger)
        ProjectDocument.registerCommands(on: store, auth: auth)
        func run(_ command: String, _ fixture: String, _ address: Int) -> Result<CommandResult, CommandError> {
            let args: JSONValue = ["fixture": .string(fixture), "universe": "sacn:7", "address": .number(Double(address))]
            return store.execute(command, args: command == "patch.set" ? args : ["entries": [args]], role: .programmer)
        }
        for command in ["patch.set", "patch.setMany"] {
            let message = run(command, "Layer 3", 1).failureMessage
            #expect(message?.contains("there is no layer 3: the project has 2 layers") == true, "\(command): \(message ?? "patched Layer 3 above the count")")
            #expect(run(command, "Layer 40", 1).failureCode == "invalidArgs")
            #expect(run(command, "Layer 2", 1).failureCode == nil)
            // address 0 removes the stale entry; undo brings it back for the next round
            _ = try run(command, "Layer 3", 0).get()
            #expect(ProjectDocument.patch(from: store.project)?.entry(for: .layer(3)) == nil)
            _ = try store.execute("undo", role: .programmer).get()
            _ = try store.execute("undo", role: .programmer).get()
            #expect(ProjectDocument.patch(from: store.project)?.entry(for: .layer(3)) != nil)
        }
        // layers above 32 never render: they get no address, also from layers.setCount
        _ = try store.execute("layers.setCount", args: ["count": 40], role: .programmer).get()
        #expect(Self.layers(store).keys.max() == 32)
        #expect(run("patch.set", "Layer 33", 1).failureMessage == "console control covers layers 1–32")
    }

    @Test func aNewLayerGoesOnItsSlot() throws {
        let (store, _) = testStore(outputs: 0)  // Layers 1–2 at artnet:0.0.0 1 and 65, Master at artnet:0.0.1 1
        _ = try store.execute("layers.setCount", args: ["count": 8], role: .programmer).get()
        #expect(Self.layers(store)[8] == Patch.Slot(UniverseID(.artnet, 0), 449))
        // the standard Layer 9 slot is the Master's: Layer 9 stays unpatched, rather than collide
        _ = try store.execute("layers.setCount", args: ["count": 9], role: .programmer).get()
        #expect(Self.layers(store)[9] == nil && store.project["layerCount"]?.int == 9)
        _ = try store.execute("undo", role: .programmer).get()
        // the block moved to A 0.0.4 from 129: Layers 7 and 8 carry to A 0.0.5, and so does Layer 9
        let start = Patch.Slot(UniverseID(.artnet, 4), 129)
        let moved = (1...8).map { n in Patch.slot(of: n, from: start, footprint: 64)! }
        _ = try store.execute("patch.setMany", args: Self.entries(moved.enumerated().map { ("Layer \($0.offset + 1)", $0.element.universe.description, $0.element.address) }), role: .programmer).get()
        #expect(Self.layers(store)[7] == Patch.Slot(UniverseID(.artnet, 5), 1))
        _ = try store.execute("layers.setCount", args: ["count": 9], role: .programmer).get()
        #expect(Self.layers(store)[9] == Patch.Slot(UniverseID(.artnet, 5), 129))
        // an unplaced layer does not break the block: Layer 10 continues it too
        _ = try store.execute("patch.set", args: ["fixture": "Layer 9", "universe": "artnet:0.0.5", "address": 0], role: .programmer).get()
        _ = try store.execute("layers.setCount", args: ["count": 10], role: .programmer).get()
        #expect(Self.layers(store)[10] == Patch.Slot(UniverseID(.artnet, 5), 193))
    }

    @Test func aNewLayerOfACustomGroupFollowsTheLayerBefore() throws {
        let (store, _) = testStore(outputs: 0)  // Layers 1–2 at artnet:0.0.0 1 and 65
        _ = try store.execute("patch.set", args: ["fixture": "Layer 2", "universe": "sacn:3", "address": 300], role: .programmer).get()
        _ = try store.execute("layers.setCount", args: ["count": 3], role: .programmer).get()
        #expect(Self.layers(store)[3] == Patch.Slot(UniverseID(.sacn, 3), 364), "right after Layer 2")
        // right after a layer at the end of a universe is address 1 of the next one
        _ = try store.execute("patch.set", args: ["fixture": "Layer 3", "universe": "sacn:3", "address": 449], role: .programmer).get()
        _ = try store.execute("layers.setCount", args: ["count": 4], role: .programmer).get()
        #expect(Self.layers(store)[4] == Patch.Slot(UniverseID(.sacn, 4), 1))
        // Layer 4 unpatched: Layer 5 goes to its standard address
        _ = try store.execute("patch.set", args: ["fixture": "Layer 4", "universe": "sacn:4", "address": 0], role: .programmer).get()
        _ = try store.execute("layers.setCount", args: ["count": 5], role: .programmer).get()
        #expect(Self.layers(store)[5] == Patch.Slot(UniverseID(.artnet, 0), 257))
    }
}
