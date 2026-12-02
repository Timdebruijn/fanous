// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Synchronization
import Testing

@testable import FanousEngine

@Suite(.cleansTempFiles) struct LiveCatalogTests {
    /// B335: a hand-edited file may spell one number twice ("1" and "01"); which entry won followed the hash order, and
    /// the next write of the object dropped the other one. Now the canonical key wins, the others are named.
    @Test func aNumberSpelledTwiceResolvesToTheCanonicalKey() throws {
        let file = #"""
            {"layerCanvas": {"01": 3, "1": 2, "001": 4, "+1": 5, "0001": 6, "00001": 7, "000001": 8, "02": 3},
             "capture": {"01": {"uid": "cam-b", "name": "B"}, "1": {"uid": "cam-a", "name": "A"}, "002": {"uid": "cam-c", "name": "C"}, "02": {"uid": "cam-d", "name": "D"}}}
            """#
        let project = try JSONDecoder().decode(JSONValue.self, from: Data(file.utf8))
        #expect(ProjectDocument.layerCanvases(from: project) == [1: 2, 2: 3], "a canonical key wins; a number spelled only otherwise still reads")
        let numbers = ProjectDocument.liveNumbers(.capture, from: project)
        #expect(numbers.map(\.file) == [1, 2], "one entry per number")
        #expect(numbers.map(\.source) == ["cam-a", "cam-c"], "the canonical key, else the smallest key")
        let catalog = LiveCatalog(.capture, numbers: numbers)
        #expect(ProjectDocument.liveValue(catalog.entries)["1"]?["uid"] == "cam-a")
        #expect(
            Set(ProjectDocument.numberKeyIssues(in: project)) == Set(
                ["/layerCanvas/+1", "/layerCanvas/001", "/layerCanvas/0001", "/layerCanvas/00001", "/layerCanvas/000001", "/layerCanvas/01", "/capture/01", "/capture/02"]
                    .map { "\($0) names the same number as another key and is dropped at the next save; the start version keeps it" }))
        // keys that are no number: read as nothing (no trap), and named
        let odd = try JSONDecoder().decode(JSONValue.self, from: Data(#"{"layerCanvas": {" 1": 3, "1.0": 2, "99999999999999999999": 4, "2": 2}}"#.utf8))
        #expect(ProjectDocument.layerCanvases(from: odd) == [2: 2])
        #expect(ProjectDocument.numberKeyIssues(in: odd) == [
            #"/layerCanvas: keys that are no number are dropped at the next save (the start version keeps them): " 1", "1.0", "99999999999999999999""#
        ])
    }

    /// The Syphon state machine on capture devices (B73): files 1–20, `/capture` `{"1": {uid, name, model}}`, kept by uid.
    @Test func captureCatalogNumbersKeepsAndForgetsDevicesLikeSyphon() throws {
        let first = LiveCatalog(.capture)
        first.update(running: [Self.device("cam-a", "FaceTime HD Camera"), Self.device("cam-b", "Cam Link 4K")])
        #expect(first.entries.map(\.file) == [1, 2])
        #expect(first.entries.map(\.label) == ["FaceTime HD Camera", "Cam Link 4K"])
        let project: JSONValue = ["capture": ProjectDocument.liveValue(first.entries)]
        #expect(project["capture"]?["2"] == ["uid": "cam-b", "name": "Cam Link 4K", "model": ""])

        // a restart: every number held, gone until the device is seen; back by uid, also under a new name
        let next = LiveCatalog(.capture, numbers: ProjectDocument.liveNumbers(.capture, from: project))
        #expect(next.entries.allSatisfy { $0.gone && !$0.running })
        next.update(running: [Self.device("cam-b", "Cam Link 4K"), Self.device("cam-a", "Tim's Camera")])
        #expect(next.entry(file: 1)?.running == true && next.entry(file: 1)?.label == "Tim's Camera")
        #expect(next.entry(file: 2)?.running == true && next.entry(file: 2)?.gone == false)

        // unplugged: keeps its number, not running; a new device takes the lowest free number
        next.update(running: [Self.device("cam-b", "Cam Link 4K"), Self.device("iphone", "iPhone")])
        #expect(next.entry(file: 1)?.running == false && next.entry(file: 3)?.label == "iPhone")

        // a forget frees a number that is not running; a running device keeps its number
        #expect(next.adopt(next.entries.filter { $0.file != 1 && $0.file != 2 }))
        #expect(next.entries.map(\.file) == [2, 3])
        next.update(running: [Self.device("cam-b", "Cam Link 4K"), Self.device("iphone", "iPhone"), Self.device("usb", "USB Capture")])
        #expect(next.entry(file: 1)?.label == "USB Capture")

        // past 20 a device waits for a number (1–3 stay held, not running)
        next.update(running: (0..<21).map { Self.device("d\($0)", "Device \($0)") })
        #expect(next.entries.count == 20 && next.unnumbered == ["Device 17", "Device 18", "Device 19", "Device 20"])
        #expect((1...3).allSatisfy { next.entry(file: $0)?.running == false })

        // entries of another kind are ignored, running or from the project
        let syphon = LiveCatalog.Entry(kind: .syphon, file: 150, source: "App", name: "", runtimeID: "s")
        next.update(running: [syphon])
        #expect(!next.adopt(next.entries + [syphon]))
        #expect(next.entries.allSatisfy { $0.kind == .capture && !$0.running } && next.unnumbered.isEmpty)

        // the undo/redo check of `/syphon` covers `/capture`: a number taken meanwhile is refused
        let held: JSONValue = ["capture": ["3": ["uid": "other", "name": "Other"]]]
        let undo = JSONPatch(operations: [.add("/capture/3", ["uid": "cam-a", "name": "FaceTime HD Camera"])])
        #expect(throws: CommandError("historyConflict", "Capture number 3 is now held by Other; undo/redo refused")) {
            try ProjectDocument.checkLiveReplay(undo, undoing: JSONPatch(operations: [.remove("/capture/3")]), on: held)
        }
        // and a revert's one-field diff below `/capture/N` folds into the whole entry
        let folded = ProjectDocument.wholeLiveEntries(JSONPatch(operations: [.replace("/capture/3/name", "X")]), in: held)
        #expect(folded == JSONPatch(operations: [.replace("/capture/3", ["uid": "other", "name": "Other"])]))
    }
}

/// Step 2b (B73): capture devices as folder 0 files 1–20.
extension LiveCatalogTests {
    static func device(_ uid: String, _ name: String, model: String = "", inUse: Bool = false) -> LiveCatalog.Entry {
        LiveCatalog.Entry(kind: .capture, file: 0, source: uid, name: name, runtimeID: uid, model: model, inUse: inUse)
    }
    static func numbered(_ file: Int, _ uid: String, _ name: String, model: String) -> LiveCatalog.Entry {
        LiveCatalog.Entry(kind: .capture, file: file, source: uid, name: name, model: model)
    }

    /// A UVC device on another USB port has a new uid: with its model and name it finds exactly one entry not running and
    /// takes that number, and the entry records the new uid. Two such entries: neither (a new number).
    @Test func captureDeviceWithANewUidTakesTheNumberOfItsOnlyModelAndNameTwin() throws {
        let project: JSONValue = ["capture": ProjectDocument.liveValue([Self.numbered(1, "usb-1", "Cam Link 4K", model: "UVC 0fd9:0066")])]
        #expect(project["capture"]?["1"] == ["uid": "usb-1", "name": "Cam Link 4K", "model": "UVC 0fd9:0066"])
        let catalog = LiveCatalog(.capture, numbers: ProjectDocument.liveNumbers(.capture, from: project))
        #expect(catalog.entry(file: 1)?.model == "UVC 0fd9:0066")
        catalog.update(running: [Self.device("usb-2", "Cam Link 4K", model: "UVC 0fd9:0066")])
        #expect(catalog.entries.map(\.file) == [1])
        #expect(catalog.entry(file: 1)?.source == "usb-2" && catalog.entry(file: 1)?.running == true && catalog.entry(file: 1)?.gone == false)
        #expect(ProjectDocument.liveValue(catalog.entries)["1"]?["uid"] == "usb-2")

        // the uid wins over the fallback, whatever the order: the old uid back on 1, the newcomer on 2
        let back = LiveCatalog(.capture, numbers: [Self.numbered(1, "usb-1", "Cam Link 4K", model: "m")])
        back.update(running: [Self.device("usb-9", "Cam Link 4K", model: "m"), Self.device("usb-1", "Cam Link 4K", model: "m")])
        #expect(back.entry(file: 1)?.source == "usb-1" && back.entry(file: 2)?.source == "usb-9")

        // two twins not running: ambiguous, the device gets a number of its own; another model never matches
        let two = LiveCatalog(.capture, numbers: [Self.numbered(1, "a", "Cam Link 4K", model: "m"), Self.numbered(2, "b", "Cam Link 4K", model: "m")])
        two.update(running: [Self.device("c", "Cam Link 4K", model: "m"), Self.device("d", "Cam Link 4K", model: "other")])
        #expect(two.entries.map(\.source) == ["a", "b", "c", "d"])
        #expect(two.entry(file: 1)?.running == false && two.entry(file: 2)?.running == false)
        // the same name with another model is another device: a new number, the entry stays
        let model = LiveCatalog(.capture, numbers: [Self.numbered(1, "a", "USB Camera", model: "m")])
        model.update(running: [Self.device("b", "USB Camera", model: "n")])
        #expect(model.entry(file: 1)?.source == "a" && model.entry(file: 1)?.running == false && model.entry(file: 2)?.source == "b")
        // two newcomers with the model and name of one entry: ambiguous too, both get numbers of their own
        let pair = LiveCatalog(.capture, numbers: [Self.numbered(1, "a", "Cam Link 4K", model: "m")])
        pair.update(running: [Self.device("b", "Cam Link 4K", model: "m"), Self.device("c", "Cam Link 4K", model: "m")])
        #expect(pair.entries.map(\.source) == ["a", "b", "c"] && pair.entry(file: 1)?.running == false)
        // Syphon has no model: never a fallback (and no number for a server nobody picked, B343)
        let syphon = LiveCatalog(.syphon, numbers: [LiveCatalog.Entry(kind: .syphon, file: 150, source: "App", name: "Out")])
        syphon.update(running: [LiveCatalog.Entry(kind: .syphon, file: 0, source: "Other", name: "Out", runtimeID: "x")])
        #expect(syphon.entries.map(\.source) == ["App"] && syphon.entry(file: 150)?.running == false && syphon.unnumbered == ["Other/Out"])
    }

    /// A device another app has open is running and `inUse` (Continuity Camera in FaceTime); the flag follows the device,
    /// a device that goes drops it, and `live.capture` carries it with the permissions.
    @Test func captureInUseFlagAndLiveFeed() throws {
        let catalog = LiveCatalog(.capture, numbers: [Self.numbered(3, "gone", "Old Cam", model: "")])
        let changes = Atomic<Int>(0)
        catalog.onChange = { changes.add(1, ordering: .relaxed) }
        catalog.update(running: [Self.device("cam", "FaceTime HD Camera", model: "m"), Self.device("phone", "iPhone", model: "p", inUse: true)])
        #expect(catalog.entry(file: 2)?.running == true && catalog.entry(file: 2)?.inUse == true)
        #expect(
            Engine.captureLive(catalog.entries, camera: .authorized, screen: false, microphone: .denied) == [
                "devices": [
                    ["file": 1, "name": "FaceTime HD Camera", "running": true],
                    ["file": 2, "name": "iPhone", "running": true, "inUse": true],
                    ["file": 3, "name": "Old Cam", "running": false, "gone": true],
                ],
                "screens": [],
                "permissions": ["camera": "granted", "screen": "denied", "microphone": "denied"],
            ])
        let before = changes.load(ordering: .relaxed)
        catalog.update(running: [Self.device("cam", "FaceTime HD Camera", model: "m"), Self.device("phone", "iPhone", model: "p")])
        #expect(catalog.entry(file: 2)?.inUse == false && changes.load(ordering: .relaxed) == before + 1)
        catalog.update(running: [Self.device("phone", "iPhone", model: "p", inUse: true)])
        catalog.update(running: [])
        #expect(catalog.entry(file: 2)?.running == false && catalog.entry(file: 2)?.inUse == false)
        #expect(Engine.permissionWord(.restricted) == "denied" && Engine.permissionWord(.denied) == "denied")
        #expect(Engine.permissionWord(.notDetermined) == "notDetermined")
        #expect(
            Engine.captureLive([], camera: .notDetermined, screen: true, microphone: .authorized)["permissions"]
                == ["camera": "notDetermined", "screen": "granted", "microphone": "granted"])
    }

    /// `capture.forget` as `syphon.forget` (B69) on 1–20: one number or every one not running, never a running one;
    /// programmer, undoable, refused under show lock. `capture.authorize` asks for the camera, the screen or the
    /// microphone (B137) outside show mode only.
    @Test func captureForgetAndAuthorize() throws {
        var project = testProject(layers: 2, outputs: 1)
        #expect(project["capture"] == [:])
        try project.set(ProjectDocument.liveValue([1, 2, 3].map { Self.numbered($0, "uid-\($0)", "Cam \($0)", model: "m") }), at: "/capture")
        try project.set(ProjectDocument.liveValue([LiveCatalog.Entry(kind: .syphon, file: 150, source: "App", name: "")]), at: "/syphon")
        let showMode = Atomic<Bool>(false), asked = Atomic<Int>(0), askedScreen = Atomic<Int>(0), askedMicrophone = Atomic<Int>(0)
        let (store, _) = testStore(project: project) { store, auth in
            ProjectDocument.registerCommands(
                on: store, auth: auth, showModeOn: { showMode.load(ordering: .relaxed) }, liveRunning: { [1] },
                authorizeCamera: { asked.add(1, ordering: .relaxed) }, authorizeScreen: { askedScreen.add(1, ordering: .relaxed) },
                authorizeMicrophone: { askedMicrophone.add(1, ordering: .relaxed) })
        }
        func files() -> [Int] { ProjectDocument.liveNumbers(.capture, from: store.project).map(\.file) }

        #expect(store.execute("capture.forget", args: ["file": 2], role: .operator).failureCode == "forbidden")
        #expect(
            store.execute("capture.forget", args: ["file": 1], role: .programmer)
                == .failure(.invalidArgs("Capture device 1 is running; only one that is not running can be forgotten")))
        #expect(store.execute("capture.forget", args: ["file": 9], role: .programmer) == .failure(.invalidArgs("no capture device numbered 9")))
        _ = try store.execute("capture.forget", args: ["file": 2], role: .programmer).get()
        #expect(files() == [1, 3])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(files() == [1, 2, 3])
        #expect(store.project["capture"]?["2"] == ["uid": "uid-2", "name": "Cam 2", "model": "m"])
        _ = try store.execute("capture.forget", role: .programmer).get()
        #expect(files() == [1])
        #expect(ProjectDocument.liveNumbers(.syphon, from: store.project).map(\.file) == [150])  // the other kind stays

        #expect(store.execute("capture.authorize", args: ["kind": "speaker"], role: .programmer).failureCode == "invalidArgs")
        let depth = store.historyDepth.undo
        _ = try store.execute("capture.authorize", args: ["kind": "microphone"], role: .programmer).get()
        #expect(askedMicrophone.load(ordering: .relaxed) == 1 && asked.load(ordering: .relaxed) == 0 && store.historyDepth.undo == depth)
        _ = try store.execute("capture.authorize", args: ["kind": "camera"], role: .programmer).get()
        #expect(asked.load(ordering: .relaxed) == 1 && store.historyDepth.undo == depth)
        _ = try store.execute("capture.authorize", args: ["kind": "screen"], role: .programmer).get()
        #expect(askedScreen.load(ordering: .relaxed) == 1 && asked.load(ordering: .relaxed) == 1 && store.historyDepth.undo == depth)
        showMode.store(true, ordering: .relaxed)
        #expect(store.execute("capture.authorize", args: ["kind": "camera"], role: .programmer).failureCode == "showMode")
        #expect(store.execute("capture.authorize", args: ["kind": "screen"], role: .programmer).failureCode == "showMode")
        #expect(store.execute("capture.authorize", args: ["kind": "microphone"], role: .programmer).failureCode == "showMode")
        showMode.store(false, ordering: .relaxed)
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(store.execute("capture.forget", role: .programmer) == .failure(.showLocked))
        #expect(store.execute("capture.authorize", args: ["kind": "camera"], role: .programmer) == .failure(.showLocked))
        #expect(store.execute("capture.authorize", args: ["kind": "screen"], role: .programmer) == .failure(.showLocked))
        #expect(asked.load(ordering: .relaxed) == 1 && askedScreen.load(ordering: .relaxed) == 1 && askedMicrophone.load(ordering: .relaxed) == 1)
    }

    /// A revert diffs `/capture` too: one field below `/capture/N` folds into the whole entry, and its undo is refused when
    /// another device took the number meanwhile (B91, B104 on the capture key).
    @Test func captureRevertUndoIsCheckedLikeSyphon() throws {
        let f = ProjectVersionsTests.make()
        let store = f.store
        store.correct(at: "/capture") { ProjectDocument.liveValue([Self.numbered(3, "a", "Old", model: "m")]) }
        let id = try #require(try store.execute("project.snapshot", args: ["name": "Doors"], role: .programmer).get().value?["id"]?.string)
        store.correct(at: "/capture") { ProjectDocument.liveValue([Self.numbered(3, "a", "New", model: "m")]) }
        _ = try store.execute("project.revert", args: ["id": .string(id)], role: .programmer).get()
        #expect(store.project["capture"]?["3"] == ["uid": "a", "name": "Old", "model": "m"])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(store.project["capture"]?["3"] == ["uid": "a", "name": "New", "model": "m"])
        _ = try store.execute("redo", role: .programmer).get()
        // 3 is freed and another device takes it, then goes
        store.correct(at: "/capture") { ProjectDocument.liveValue([]) }
        store.correct(at: "/capture") { ProjectDocument.liveValue([Self.numbered(3, "b", "Other", model: "x")]) }
        #expect(store.execute("undo", role: .programmer) == .failure(CommandError("historyConflict", "Capture number 3 is now held by Other; undo/redo refused")))
        #expect(store.project["capture"]?["3"]?["uid"] == "b")
    }

    /// The load migration gives a project from before step 2b its `/capture` key, so it never appears mid-session.
    @Test func loadAddsTheCaptureKey() throws {
        guard case .object(var map) = testProject(layers: 1, outputs: 0) else {
            Issue.record("the initial project is an object")
            return
        }
        map["capture"] = nil
        let url = tempFile("fanous-capture", ext: "json")
        try ProjectDocument.save(.object(map), to: url)
        let loaded = try #require(ProjectDocument.load(from: url))
        #expect(loaded["capture"] == [:])
    }

    /// Readiness items `camera` and `screen` (B122): only inputs in use count (a layer on folder 0 1–20 / 21–28, or a
    /// scene entry's `capture:` / `screen:`). Not granted fails (acknowledgeable, each by its own id); a display in use
    /// with the grant warns (macOS asks again about monthly); nothing in use is ok whatever the permissions.
    @Test func captureReadinessItems() throws {
        func items(
            shown: [Int] = [], sceneScreen: Bool = false, camera: String = "granted", screen: String = "granted", acknowledged: Set<String> = []
        ) throws -> (camera: ReadinessItem, screen: ReadinessItem) {
            var context = ReadinessContext()
            (context.shownFolder0, context.sceneScreen, context.cameraPermission, context.screenPermission) = (shown, sceneScreen, camera, screen)
            let all = Readiness.check(context, acknowledged: acknowledged)
            return (try #require(all.first { $0.id == "camera" }), try #require(all.first { $0.id == "screen" }))
        }
        let idle = try items(shown: [0, 29, 100, 150], camera: "denied", screen: "denied")
        #expect(idle.camera.state == .ok && idle.screen.state == .ok && idle.camera.detail == "no capture device in use" && idle.screen.detail == "no display in use")
        let camera = try items(shown: [3], camera: "notDetermined", screen: "denied")
        #expect(camera.camera.state == .fail && camera.camera.blocks && camera.camera.title == "Camera permission granted" && camera.camera.detail == "camera: notDetermined")
        #expect(camera.camera.fix == "System Settings › Privacy & Security › Camera, then Engine › Restart" && camera.screen.state == .ok)
        let scene = try items(sceneScreen: true, screen: "denied")
        #expect(scene.screen.state == .fail && scene.screen.blocks && scene.screen.title == "Screen recording granted" && scene.screen.detail == "screen: denied")
        #expect(scene.screen.fix == "System Settings › Privacy & Security › Screen & System Audio Recording, then Engine › Restart" && scene.camera.state == .ok)
        let display = try items(shown: [21])
        #expect(display.screen.state == .warn && !display.screen.blocks && display.screen.fix.contains("monthly") && display.camera.state == .ok)
        let granted = try items(shown: [3])
        #expect(granted.camera.state == .ok && granted.screen.state == .ok)
        // acknowledging one never hides the other
        let both = try items(shown: [3, 22], camera: "denied", screen: "denied", acknowledged: ["camera"])
        #expect(!both.camera.blocks && both.screen.blocks)
    }

    /// Readiness item `microphone` (B137): only while timecode is set to LTC (the switch aside: the operator may turn
    /// it on in show mode); missing blocks until acknowledged, as the camera does.
    @Test func microphoneReadinessItem() throws {
        func item(ltc: Bool, microphone: String, acknowledged: Set<String> = []) throws -> ReadinessItem {
            var context = ReadinessContext()
            (context.ltcInUse, context.microphonePermission) = (ltc, microphone)
            return try #require(Readiness.check(context, acknowledged: acknowledged).first { $0.id == "microphone" })
        }
        let idle = try item(ltc: false, microphone: "denied")
        #expect(idle.state == .ok && idle.detail == "timecode not on LTC")
        let missing = try item(ltc: true, microphone: "notDetermined")
        #expect(missing.state == .fail && missing.blocks && missing.title == "Microphone permission granted" && missing.detail == "microphone: notDetermined")
        #expect(missing.fix == "Inputs › Authorize microphone, or System Settings › Privacy & Security › Microphone")
        #expect(try !item(ltc: true, microphone: "denied", acknowledged: ["microphone"]).blocks)
        #expect(try item(ltc: true, microphone: "granted").state == .ok)
    }

    /// `live.audio.inputs` (B137): name and channel count per input device, `default` only on the system default.
    @Test func audioInputsLiveFeed() {
        let devices = [LTCInput.Device(name: "MacBook Pro Microphone", channels: 1, isDefault: true), LTCInput.Device(name: "UMC404HD", channels: 4, isDefault: false)]
        #expect(
            Engine.audioInputsLive(devices) == [
                ["name": "MacBook Pro Microphone", "channels": 1, "default": true],
                ["name": "UMC404HD", "channels": 4],
            ])
    }

    /// `live.audio.outputs` (B4): UID, name and channel count per output device, `default` only on the system default.
    @Test func audioOutputsLiveFeed() {
        let devices = [
            AudioMixer.OutputDevice(uid: "BuiltInSpeakerDevice", name: "MacBook Pro Speakers", channels: 2, isDefault: true),
            AudioMixer.OutputDevice(uid: "AppleUSBAudioEngine:Behringer:UMC404HD:1", name: "UMC404HD", channels: 4, isDefault: false),
        ]
        #expect(
            Engine.audioOutputsLive(devices) == [
                ["uid": "BuiltInSpeakerDevice", "name": "MacBook Pro Speakers", "channels": 2, "default": true],
                ["uid": "AppleUSBAudioEngine:Behringer:UMC404HD:1", "name": "UMC404HD", "channels": 4],
            ])
    }

    /// B4 review: the readiness item and `live.audio.output.state` read the cached device list, never the HAL; an empty
    /// list (not read yet) counts as unknown, not as missing.
    @Test func aMissingDeviceIsReadFromTheCachedList() {
        let list = [AudioMixer.OutputDevice(uid: "BuiltInSpeakerDevice", name: "Speakers", channels: 2, isDefault: true)]
        #expect(Engine.missingDevice(nil, in: list) == nil)
        #expect(Engine.missingDevice("BuiltInSpeakerDevice", in: list) == nil)
        #expect(Engine.missingDevice("usb:1", in: list) == "usb:1")
        #expect(Engine.missingDevice("usb:1", in: []) == nil)
    }

    /// Readiness item `audiodevice` (B4): fails, and blocks until acknowledged, while settings.json chooses an output
    /// device that is not connected (nothing plays then); the system default or a connected device passes.
    @Test func audioDeviceReadinessItem() throws {
        func item(missing: String?, acknowledged: Set<String> = []) throws -> ReadinessItem {
            var context = ReadinessContext()
            context.audioDeviceMissing = missing
            return try #require(Readiness.check(context, acknowledged: acknowledged).first { $0.id == "audiodevice" })
        }
        let fine = try item(missing: nil)
        #expect(fine.state == .ok && fine.detail == "connected, or the system default")
        let missing = try item(missing: "AppleUSBAudioEngine:1")
        #expect(missing.state == .fail && missing.blocks && missing.title == "Audio device connected")
        #expect(missing.detail == "not connected, so no sound plays: AppleUSBAudioEngine:1" && missing.fix == "Connect it, or choose another device (Outputs › Audio)")
        #expect(try !item(missing: "AppleUSBAudioEngine:1", acknowledged: ["audiodevice"]).blocks)
    }

    /// B137 step 3: running entries move when the project names each of them once, on numbers of their own (a
    /// renumber, its undo or redo); a value that lacks one (an older version) leaves them where they are, and one
    /// named twice stays where it is while the others may move.
    @Test func adoptMovesRunningEntriesNamedOnce() throws {
        let catalog = LiveCatalog(.capture, numbers: [Self.numbered(3, "old", "Old Cam", model: "o")])
        catalog.update(running: [Self.device("a", "Cam A", model: "m"), Self.device("b", "Cam B", model: "m")])
        func files() -> [String: Int] { Dictionary(uniqueKeysWithValues: catalog.entries.map { ($0.source, $0.file) }) }
        #expect(files() == ["a": 1, "b": 2, "old": 3])
        func value(_ numbers: [String: Int]) -> [LiveCatalog.Entry] {
            catalog.entries.compactMap { e in numbers[e.source].map { LiveCatalog.Entry(kind: .capture, file: $0, source: e.source, name: e.name, model: e.model) } }
        }
        // a swap of two running devices
        #expect(catalog.adopt(value(["a": 2, "b": 1, "old": 3])))
        #expect(files() == ["a": 2, "b": 1, "old": 3] && catalog.entry(file: 2)?.runtimeID == "a" && catalog.entry(file: 1)?.running == true)
        // a running device to a free number, and a swap with one that is not running
        #expect(catalog.adopt(value(["a": 7, "b": 1, "old": 3])))
        #expect(files() == ["a": 7, "b": 1, "old": 3])
        #expect(catalog.adopt(value(["a": 3, "b": 1, "old": 7])))
        #expect(files() == ["a": 3, "b": 1, "old": 7] && catalog.entry(file: 7)?.gone == true && catalog.entry(file: 3)?.running == true)
        // one unplugged this session (not gone: seen since the start) keeps that state when it moves
        catalog.update(running: [Self.device("a", "Cam A", model: "m")])
        #expect(catalog.entry(file: 1)?.running == false && catalog.entry(file: 1)?.gone == false)
        #expect(catalog.adopt(value(["a": 3, "b": 9, "old": 7])))
        #expect(catalog.entry(file: 9)?.source == "b" && catalog.entry(file: 9)?.gone == false)
        catalog.update(running: [Self.device("a", "Cam A", model: "m"), Self.device("b", "Cam B", model: "m")])
        #expect(catalog.adopt(value(["a": 3, "b": 1, "old": 7])))
        // a value without a running device (a forget of another number) moves nobody: the old rule
        #expect(!catalog.adopt(value(["a": 5, "old": 7])))
        #expect(files()["a"] == 3 && files()["b"] == 1)
        // a value naming a running device twice: that one stays, the duplicate is dropped
        let twice = value(["a": 3, "b": 1, "old": 7]) + [LiveCatalog.Entry(kind: .capture, file: 9, source: "b", name: "Cam B")]
        _ = catalog.adopt(twice)
        #expect(files()["b"] == 1 && catalog.entry(file: 9) == nil)
    }

    /// Twins (two Syphon servers with one app and name) stay where they are; another server moves all the same (review
    /// of PR #211: before, any twin kept every running server in place and the write-back undid the renumber).
    @Test func adoptMovesOthersWhileTwinsStay() {
        // numbered before B343 (twins could each get one then): kept
        let catalog = LiveCatalog(.syphon, numbers: [syphonServer(150, "Other", name: ""), syphonServer(151, "fanousd", name: "Canvas"), syphonServer(152, "fanousd", name: "Canvas")])
        catalog.update(running: [SyphonTests.info("Other", "", "o"), SyphonTests.info("fanousd", "Canvas", "x"), SyphonTests.info("fanousd", "Canvas", "y")])
        #expect(catalog.entries.map(\.file) == [150, 151, 152] && catalog.entry(file: 152)?.runtimeID == "y")
        let value = catalog.entries.map { LiveCatalog.Entry(kind: .syphon, file: $0.source == "Other" ? 155 : $0.file, source: $0.source, name: $0.name) }
        #expect(catalog.adopt(value))
        #expect(catalog.entry(file: 155)?.runtimeID == "o" && catalog.entry(file: 151)?.runtimeID == "x" && catalog.entry(file: 152)?.runtimeID == "y")
        // a move onto a twin's number moves nobody
        let onto = catalog.entries.map { LiveCatalog.Entry(kind: .syphon, file: $0.source == "Other" ? 151 : ($0.file == 151 ? 160 : $0.file), source: $0.source, name: $0.name) }
        _ = catalog.adopt(onto)
        #expect(catalog.entry(file: 155)?.runtimeID == "o" && catalog.entry(file: 151)?.runtimeID == "x")
    }

    /// `capture.renumber` (B137 step 3): a free number moves, a taken one swaps, within the kind's range; programmer,
    /// undoable, refused under show lock and in show mode, its undo and redo too; an undo that would overwrite a
    /// number taken meanwhile is refused (B90, as Forget's).
    @Test func captureRenumberMovesSwapsAndUndoes() throws {
        var project = testProject(layers: 2, outputs: 1)
        try project.set(ProjectDocument.liveValue([1, 2, 3].map { Self.numbered($0, "uid-\($0)", "Cam \($0)", model: "m") }), at: "/capture")
        try project.set(ProjectDocument.liveValue([LiveCatalog.Entry(kind: .screens, file: 21, source: "disp", name: "Built-in")]), at: "/screens")
        let showMode = Atomic<Bool>(false)
        let (store, _) = testStore(project: project) {
            ProjectDocument.registerCommands(on: $0, auth: $1, showModeOn: { showMode.load(ordering: .relaxed) }, liveRunning: { [1, 2, 21] })
        }
        func uids() -> [Int: String] { Dictionary(uniqueKeysWithValues: ProjectDocument.liveNumbers(.capture, from: store.project).map { ($0.file, $0.source) }) }
        func renumber(_ file: Int, _ to: Int) -> Result<CommandResult, CommandError> { store.execute("capture.renumber", args: ["file": .number(Double(file)), "to": .number(Double(to))], role: .programmer) }

        #expect(store.execute("capture.renumber", args: ["file": 3, "to": 7], role: .operator).failureCode == "forbidden")
        #expect(renumber(3, 22) == .failure(.invalidArgs("a capture device takes a number from 1 to 20, not 22")))
        #expect(renumber(21, 3) == .failure(.invalidArgs("a display takes a number from 21 to 28, not 3")))
        #expect(renumber(9, 4) == .failure(.invalidArgs("no capture device numbered 9")))
        #expect(renumber(150, 151).failureCode == "invalidArgs")

        _ = try renumber(3, 7).get()
        #expect(uids() == [1: "uid-1", 2: "uid-2", 7: "uid-3"])
        _ = try renumber(1, 2).get()  // a swap of two running devices
        #expect(uids() == [1: "uid-2", 2: "uid-1", 7: "uid-3"])
        _ = try store.execute("undo", role: .programmer).get()
        #expect(uids() == [1: "uid-1", 2: "uid-2", 7: "uid-3"])
        _ = try store.execute("redo", role: .programmer).get()
        #expect(uids() == [1: "uid-2", 2: "uid-1", 7: "uid-3"])
        _ = try store.execute("capture.renumber", args: ["file": 21, "to": 24], role: .programmer).get()
        #expect(ProjectDocument.liveNumbers(.screens, from: store.project).map(\.file) == [24])

        showMode.store(true, ordering: .relaxed)
        #expect(renumber(7, 8).failureCode == "showMode")
        #expect(store.execute("undo", role: .programmer).failureCode == "showMode")
        #expect(ProjectDocument.liveNumbers(.screens, from: store.project).map(\.file) == [24])
        showMode.store(false, ordering: .relaxed)

        // a device takes 7's old number 3 meanwhile (the engine records it): undoing the move of 3 → 7 is refused
        _ = try store.execute("undo", role: .programmer).get()  // the display back to 21
        _ = try store.execute("undo", role: .programmer).get()  // the swap
        store.correct(at: "/capture") { ProjectDocument.liveValue([Self.numbered(1, "uid-1", "Cam 1", model: "m"), Self.numbered(2, "uid-2", "Cam 2", model: "m"), Self.numbered(3, "new", "New Cam", model: "n"), Self.numbered(7, "uid-3", "Cam 3", model: "m")]) }
        #expect(store.execute("undo", role: .programmer).failureCode == "historyConflict")
        #expect(uids()[3] == "new")

        // its own number changes nothing and leaves no undo step
        let depth = store.historyDepth.undo
        _ = try renumber(7, 7).get()
        #expect(store.historyDepth.undo == depth)

        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(renumber(7, 8) == .failure(.showLocked))
    }

    /// A source the catalog numbered in the last tenth of a second is not in the project yet: a renumber then is refused
    /// (the catalog would not find the value naming it and the write-back would undo the change).
    @Test func renumberRefusedWhileTheProjectLagsTheCatalog() throws {
        var project = testProject(layers: 2, outputs: 1)
        let numbers = [Self.numbered(1, "uid-1", "Cam 1", model: "m")]
        try project.set(ProjectDocument.liveValue(numbers), at: "/capture")
        let catalog = Mutex<[LiveCatalog.Entry]>(numbers + [Self.numbered(2, "uid-2", "Cam 2", model: "m")])
        let (store, _) = testStore(project: project) {
            ProjectDocument.registerCommands(on: $0, auth: $1, liveNow: { kind in kind == .capture ? ProjectDocument.liveValue(catalog.withLock { $0 }) : nil })
        }
        #expect(store.execute("capture.renumber", args: ["file": 1, "to": 5], role: .programmer).failureCode == "liveChanged")
        store.correct(at: "/capture") { ProjectDocument.liveValue(catalog.withLock { $0 }) }  // the write-back lands
        _ = try store.execute("capture.renumber", args: ["file": 1, "to": 5], role: .programmer).get()
    }

    /// `syphon.renumber` refuses a server that shares its app and name with another numbered one (two engines'
    /// canvases): the catalog could not tell a swap of such twins from no change.
    @Test func syphonRenumberRefusesTwins() throws {
        let (store, _) = testStore(outputs: 0)
        store.correct(at: "/syphon") { ProjectDocument.liveValue([syphonServer(150, "fanousd", name: "Canvas"), syphonServer(151, "fanousd", name: "Canvas"), syphonServer(152, "Other", name: "")]) }
        func renumber(_ file: Int, _ to: Int) -> Result<CommandResult, CommandError> { store.execute("syphon.renumber", args: ["file": .number(Double(file)), "to": .number(Double(to))], role: .programmer) }
        #expect(renumber(150, 160).failureCode == "invalidArgs")
        #expect(renumber(152, 151).failureCode == "invalidArgs")  // the swap would move a twin
        #expect(renumber(152, 3).failureCode == "invalidArgs")
        _ = try renumber(152, 155).get()
        #expect(ProjectDocument.liveNumbers(.syphon, from: store.project).map(\.file) == [150, 151, 155])
    }

    /// `syphon.number` (B343): the operator's pick gives a running server without a number the lowest free one, in the
    /// project, which the engine hands to the catalog; existing numbers stay. Refused for a name nobody announced, one
    /// numbered already (also a second server with that app and name), a full range, under show lock (also in show mode)
    /// and below programmer; not undoable (the catalog keeps a running server's number whatever an undo writes). Allowed in
    /// show mode (owner, 2026-12-02): a server that first appears during the show is usable without leaving it.
    @Test func syphonNumberPicksTheLowestFreeNumber() throws {
        let catalog = LiveCatalog(.syphon, numbers: [syphonServer(151, "Kept", name: "")])
        let (resolume, other) = (SyphonTests.info("Resolume", "Out", "a"), SyphonTests.info("Other", "", "b"))
        catalog.update(running: [resolume, other, SyphonTests.info("Kept", "", "k")])
        let showMode = Mutex(false)
        let (store, _) = testStore(outputs: 0) {
            ProjectDocument.registerCommands(
                on: $0, auth: $1, showModeOn: { showMode.withLock { $0 } },
                liveNow: { kind in kind == .syphon ? ProjectDocument.liveValue(catalog.entries) : nil }, syphonUnnumbered: { catalog.unnumberedEntries })
        }
        store.correct(at: "/syphon") { ProjectDocument.liveValue(catalog.entries) }  // the write-back of the start
        func number(_ server: String, role: Role = .programmer) -> Result<CommandResult, CommandError> {
            let result = store.execute("syphon.number", args: ["server": .string(server)], role: role)
            catalog.adopt(ProjectDocument.liveNumbers(.syphon, from: store.project))  // as the engine's projectChanged does
            return result
        }
        #expect(catalog.unnumbered == ["Resolume/Out", "Other"])
        #expect(number("Resolume/Out", role: .operator).failureCode == "forbidden")
        // in show mode: written into the project's /syphon at once (the autosave writes it like any change), no history
        showMode.withLock { $0 = true }
        #expect(try number("Resolume/Out").get().value == 150)
        #expect(store.project["syphon"]?["150"] == ["app": "Resolume", "server": "Out"])
        #expect(catalog.entry(file: 150)?.runtimeID == "a" && catalog.entry(file: 151)?.label == "Kept")
        #expect(store.execute("undo", role: .programmer).failureCode == "nothingToUndo", "an undo during the show leaves it")
        showMode.withLock { $0 = false }
        #expect(try number("Other").get().value == 152, "151 is taken")
        #expect(syphonFiles(store) == [150, 151, 152] && catalog.unnumbered.isEmpty)
        #expect(store.historyDepth.undo == 0)
        #expect(number("Other").failureCode == "invalidArgs", "numbered already")
        // a number the catalog holds and the project lacks (an undo before the write-back) is not free
        catalog.update(running: [resolume, other, SyphonTests.info("Kept", "", "k"), SyphonTests.info("Late", "", "l")])
        store.correct(at: "/syphon") { ProjectDocument.liveValue(catalog.entries.filter { $0.file != 150 }) }
        #expect(try store.execute("syphon.number", args: ["server": "Late"], role: .programmer).get().value == 153, "150 still runs Resolume")
        catalog.adopt(ProjectDocument.liveNumbers(.syphon, from: store.project))
        store.correct(at: "/syphon") { ProjectDocument.liveValue(catalog.entries) }  // the write-back
        #expect(syphonFiles(store) == [150, 151, 152, 153])
        #expect(number("Nobody/Here").failureCode == "invalidArgs")
        // a second canvas with a numbered one's app and name: the catalog could not tell them apart
        catalog.update(running: [resolume, other, SyphonTests.info("Kept", "", "k"), SyphonTests.info("Resolume", "Out", "a2")])
        #expect(catalog.unnumbered == ["Resolume/Out"] && number("Resolume/Out").failureCode == "invalidArgs")
        // full: the 21st pick is refused and names the way out
        store.correct(at: "/syphon") { ProjectDocument.liveValue((150...169).map { syphonServer($0, "App", name: "S\($0)") }) }
        catalog.adopt(ProjectDocument.liveNumbers(.syphon, from: store.project))
        catalog.update(running: [SyphonTests.info("New", "", "n")])
        guard case .failure(let full) = number("New") else { Issue.record("a pick on a full range was taken"); return }
        #expect(full.message == "all 20 Syphon numbers (150–169) are taken; forget a server that is not running first")
        // under show lock, like Forget and Number
        store.correct(at: "/syphon") { [:] }
        catalog.adopt([])
        _ = try store.execute("show.lock", role: .programmer).get()
        #expect(number("New").failureCode == "showLocked")
        showMode.withLock { $0 = true }
        #expect(number("New").failureCode == "showLocked", "the lock stays stricter than show mode")
    }
}
