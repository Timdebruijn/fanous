// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Metal
import Synchronization
import Testing

@testable import FanousEngine

@Suite struct SyphonTests {
    static let size = 64

    /// B = x*4, G = y*4, R = 0x80, A = 0xFF: every row and column differs, so a flip in either axis shows.
    static func pattern() -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let i = (y * size + x) * 4
                bytes[i] = UInt8(x * 4)
                bytes[i + 1] = UInt8(y * 4)
                bytes[i + 2] = 0x80
                bytes[i + 3] = 0xFF
            }
        }
        return bytes
    }

    /// Syphon surfaces are in OpenGL order (row 0 at the bottom), so a published Metal texture arrives with its
    /// rows reversed and the compositor samples a Syphon input bottom-up; an OpenGL client such as the Syphon
    /// Simple Client then shows the canvas upright (checked by eye 2026-10-26). bgra8Unorm matches the surface
    /// format, rgba8Unorm takes the conversion path; both go through Syphon's flip draw.
    @Test(arguments: [MTLPixelFormat.bgra8Unorm, .rgba8Unorm])
    func publishedTextureArrivesBottomUpInASurfaceAndTheInputSaysSo(format: MTLPixelFormat) async throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return }  // no GPU: skip
        let name = "FanousTest-\(UUID().uuidString)"
        let output = try SyphonOutput(name: name, device: device)
        let input = SyphonInput(device: device)
        defer {
            input.disconnect()
            output.stop()
        }

        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: format, width: Self.size, height: Self.size, mipmapped: false)
        descriptor.usage = [.shaderRead]
        let source = try #require(device.makeTexture(descriptor: descriptor))
        let pattern = Self.pattern()
        var sourceBytes = pattern
        if format == .rgba8Unorm {  // same colours, red and blue swapped in memory
            for i in stride(from: 0, to: sourceBytes.count, by: 4) { sourceBytes.swapAt(i, i + 2) }
        }
        source.replace(region: MTLRegionMake2D(0, 0, Self.size, Self.size), mipmapLevel: 0, withBytes: sourceBytes, bytesPerRow: Self.size * 4)

        try input.connect(description: output.serverDescription)

        // The client registers for frames asynchronously, so keep publishing until one arrives.
        let arrived = await waitUntil {
            guard let commandBuffer = queue.makeCommandBuffer() else { return false }
            output.publish(texture: source, commandBuffer: commandBuffer)
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
            return input.latestFrame != nil
        }
        #expect(arrived)
        #expect(output.hasClients)
        let received = try #require(input.latestFrame?.texture0)
        #expect(received.width == Self.size && received.height == Self.size)

        let bytes = received.bytes()
        let row = Self.size * 4
        let reversed = (0..<Self.size).reversed().flatMap { y in pattern[(y * row)..<((y + 1) * row)] }
        #expect(bytes == reversed)
        #expect(bytes != pattern)
        #expect(input.latestFrame?.bottomUp == true && input.latestFrame?.kind == .rgba)

        input.disconnect()
        #expect(input.latestFrame == nil)
    }

    /// B109: one publish of an `rgba16Float` texture (the canvas format; `flipped`, so Syphon's draw, never its blit)
    /// allocates exactly 4 on the calling thread in an optimised build: the encoder (2) and the completion handler block
    /// (2). The render pass descriptor is made once (`VENDORED.md` local change 6); made per frame it added 4 (8 in all).
    /// A ratchet: fewer (or a hook that sees nothing) fails too, so the number here is updated with the change.
    @Test(.mallocCounter)
    func mallocCounterSyphonPublishReusesItsRenderPass() throws {
        try requireMallocCounter()
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else { return }  // no GPU: skip
        let output = try SyphonOutput(name: "FanousTest-\(UUID().uuidString)", device: device)
        defer { output.stop() }
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: MetalContext.canvasFormat, width: 64, height: 64, mipmapped: false)
        descriptor.usage = [.shaderRead, .renderTarget]
        let canvas = try #require(device.makeTexture(descriptor: descriptor))
        var measured: [Int] = []
        measured.reserveCapacity(20)
        for publish in 0..<40 {  // 20 to warm up (the surface, Metal's caches), then 20 measured
            let commandBuffer = try #require(queue.makeCommandBuffer())
            let count = MallocCounter.count { output.publish(texture: canvas, commandBuffer: commandBuffer) }
            if publish >= 20 { measured.append(count) }
            commandBuffer.commit()
            commandBuffer.waitUntilCompleted()
        }
        // at least 18 of the 20 at 4: now and then one publish allocates more on this thread (B376: 14 of 4,000 publishes
        // after the warm-up read 5 to 44, at random positions, with and without load; never two in a row), a cost inside
        // Metal or the autorelease pool. A change that allocates on every publish, or on one in three, fails
        let allocations = measured.min() ?? 0
        #if !DEBUG
            #expect(measured.count { $0 == 4 } >= 18, "Syphon publishes at 4 allocations on the calling thread: \(measured)")
        #endif
        print("Syphon publish: \(allocations) allocations on the calling thread")
    }

    /// B106: a message callback already past CFMessagePort's validity check went on to use a receiver its owner had
    /// just invalidated and released. Messages stream in from another thread while the receiver is invalidated and
    /// dropped, 100 times; the payload takes a while to unarchive, which holds the window open between the check and
    /// the callback's use of the receiver. Before the fix the process died here on every run.
    @Test func receiverOutlivesACallbackInFlightWhenInvalidated() async throws {
        let rounds = 100
        let (created, delivered, freed) = try await offPool {  // blocks on semaphores for about a second
            guard let receiverClass = NSClassFromString("SyphonMessageReceiver") else { return (0, 0, 0) }
            class_addProtocol(receiverClass, SyphonMessageReceiving.self)
            guard let receiverType = receiverClass as? SyphonMessageReceiving.Type else { return (0, 0, 0) }
            var created = 0, delivered = 0, freed = 0
            for _ in 0..<rounds {
                let name = "FanousTest-\(UUID().uuidString)"
                let firstMessage = DispatchSemaphore(value: 0), senderDone = DispatchSemaphore(value: 0)
                var receiver = receiverType.init(
                    forName: name, protocol: "SyphonMessagingProtocolCFMessage_v1", allowedClasses: NSSet(objects: NSArray.self, NSString.self),
                    handler: { _, _ in firstMessage.signal() })
                guard receiver != nil else { continue }
                created += 1
                Thread.detachNewThread {  // send until the port goes invalid
                    let payload = try! NSKeyedArchiver.archivedData(withRootObject: (0..<2000).map { "\($0)" } as NSArray, requiringSecureCoding: true)
                    if let remote = CFMessagePortCreateRemote(nil, name as CFString) {
                        while CFMessagePortSendRequest(remote, 1, payload as CFData, 1, 0, nil, nil) == kCFMessagePortSuccess {}
                        CFMessagePortInvalidate(remote)
                    }
                    senderDone.signal()
                }
                if firstMessage.wait(timeout: .now() + 2) == .success { delivered += 1 }
                weak let released = receiver
                receiver?.invalidate()
                receiver = nil
                senderDone.wait()
                let end = Date().addingTimeInterval(2)  // a thread of its own: no waitUntil
                while released != nil, Date() < end { Thread.sleep(forTimeInterval: 0.01) }
                if released == nil { freed += 1 }  // the port's reference went with -invalidate
            }
            return (created, delivered, freed)
        }
        #expect(created == rounds)
        #expect(delivered == rounds)
        #expect(freed == rounds)
    }

    // MARK: numbered servers (B61)

    static func info(_ app: String, _ server: String = "", _ uuid: String) -> LiveCatalog.Entry {
        LiveCatalog.Entry(kind: .syphon, file: 0, source: app, name: server, runtimeID: uuid)
    }

    /// A server description reaches the catalog as an entry: app → source, server name → name, id → runtimeID. B340: from a
    /// private server's description, the same dictionary the directory hands out: an announced server would take a number
    /// for good in every engine on the Mac, so no test announces one. What stays untested here is the vendored directory
    /// and a real server's announce, which the B340 measurement between two engines covers.
    @Test func catalogReadsAServerDescriptionAsAnEntry() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }  // no GPU: skip
        let output = try SyphonOutput(name: "FanousTest", device: device)
        defer { output.stop() }
        let info = SyphonInput.ServerInfo(description: output.serverDescription)
        let entry = LiveCatalog.syphonEntry(info)
        #expect(info.serverName == "FanousTest" && !info.appName.isEmpty)
        #expect(entry.kind == .syphon && entry.source == info.appName && entry.name == "FanousTest")
        #expect(entry.runtimeID == output.uuid && output.uuid != nil)
    }

    /// B340: a server made without asking, and a render service's canvas, do not broadcast, so they never reach the
    /// Syphon directory. `broadcasts` is the vendored server's own switch (`SyphonServerBase.m`, `_broadcasts`, set from
    /// `SyphonServerOptionIsPrivate`); read through KVC, it is the framework's state, not a copy of our flag.
    @Test @MainActor func serversOfTestsAndRenderServicesAreNotAnnounced() throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }  // no GPU: skip
        let plain = try SyphonOutput(name: "FanousTest", device: device)
        var scene = SceneConfig()
        (scene.canvasWidth, scene.canvasHeight, scene.audio, scene.syphonOutput) = (16, 9, false, true)
        let service = try RenderService(
            scene: scene, context: try MetalContext(), parameters: TripleBuffer { ParameterSnapshotSlot(maxLayers: 1) }, metrics: MetricsRing(capacity: 64),
            logger: testLogger)
        defer {
            plain.stop()
            service.stop()
        }
        func broadcasts(_ output: SyphonOutput) -> Bool? { output.server.value(forKey: "broadcasts") as? Bool }
        #expect(broadcasts(plain) == false, "a SyphonOutput not asked to announce broadcasts to the Syphon directory")
        #expect(broadcasts(try #require(service.syphon)) == false, "a render service not asked to announce broadcasts its canvas")
    }

    /// B343: an announced server has no number until it is picked; a picked one keeps its number when it goes.
    @Test func catalogNumbersPickedServersOnlyAndKeepsNumbersWhenTheyGo() {
        let (a, b, c) = (Self.info("Resolume", "Out", "a"), Self.info("Simple Server", "", "b"), Self.info("fanousd", "Fanous – Canvas", "c"))
        var list: [LiveCatalog.Entry] = []
        #expect(!LiveCatalog.assign(&list, running: [a, b]))
        #expect(list.isEmpty, "announced is not picked")
        // picked in this order: the lowest free number each, connected at once
        for server in [a, b] { list = LiveCatalog.picking(server, in: list) ?? list }
        #expect(LiveCatalog.assign(&list, running: [a, b]))
        #expect(list.map(\.file) == [150, 151])
        #expect(list.map(\.label) == ["Resolume/Out", "Simple Server"])
        #expect(list.allSatisfy { $0.running })
        #expect(!LiveCatalog.assign(&list, running: [a, b]))

        // a gone server keeps its number; a new one gets none until picked, then the next, never the gone one's
        #expect(LiveCatalog.assign(&list, running: [b, c]))
        #expect(list.map(\.file) == [150, 151])
        list = LiveCatalog.picking(c, in: list) ?? list
        _ = LiveCatalog.assign(&list, running: [b, c])
        #expect(list.map(\.file) == [150, 151, 152])
        #expect(list[0].runtimeID == nil && !list[0].running && list[0].label == "Resolume/Out")
        #expect(list[2].label == "fanousd/Fanous – Canvas" && list[2].running)

        // back under the same name with a new id: its old number, without a pick
        #expect(LiveCatalog.assign(&list, running: [Self.info("Resolume", "Out", "a2"), b, c]))
        #expect(list.count == 3 && list[0].runtimeID == "a2")

        // a second server with a numbered one's name (two engines' canvases) waits unnumbered; a rename keeps the number
        #expect(LiveCatalog.assign(&list, running: [c, Self.info("fanousd", "Fanous – Canvas", "d"), Self.info("Simple Server", "Renamed", "b")]))
        #expect(list.map(\.file) == [150, 151, 152])
        #expect(list[1].label == "Simple Server/Renamed" && list[2].runtimeID == "c" && list[0].runtimeID == nil)
    }

    /// Twenty numbers: the 21st pick finds none (`syphon.number` refuses it).
    @Test func catalogHasTwentyNumbers() {
        let servers = (0..<25).map { Self.info("App", "S\($0)", "u\($0)") }
        var list: [LiveCatalog.Entry] = []
        for server in servers { list = LiveCatalog.picking(server, in: list) ?? list }
        _ = LiveCatalog.assign(&list, running: servers)
        #expect(list.count == 20 && list.last?.file == 169 && list.last?.name == "S19" && list.allSatisfy(\.running))
        #expect(LiveCatalog.picking(servers[20], in: list) == nil)
        // full: a gone server still holds its number, a new one gets none
        _ = LiveCatalog.assign(&list, running: [Self.info("Other", "", "x")])
        #expect(list.count == 20 && list.allSatisfy { !$0.running })
    }

    // MARK: numbers kept in the project (B69)

    @Test func numberingSurvivesARestartThroughTheProject() {
        let first = LiveCatalog(.syphon)
        let servers = [Self.info("Resolume", "Out", "a"), Self.info("Simple Server", "", "b"), Self.info("MadMapper", "", "c")]
        first.update(running: servers)
        pick(first, servers[0], servers[1], servers[2])
        let project: JSONValue = ["syphon": ProjectDocument.liveValue(first.entries)]

        // the next engine starts from the project: every number held, gone until its server announces
        let next = LiveCatalog(.syphon, numbers: ProjectDocument.liveNumbers(.syphon, from: project))
        #expect(next.entries.map(\.file) == [150, 151, 152])
        #expect(next.entries.allSatisfy { $0.gone && !$0.running })
        #expect(next.entry(file: 151)?.label == "Simple Server")

        // they answer in another order, with new ids: each takes its own number back by name, without a pick
        next.update(running: [Self.info("MadMapper", "", "c2"), Self.info("Resolume", "Out", "a2")])
        #expect(next.entry(file: 150)?.runtimeID == "a2" && next.entry(file: 152)?.runtimeID == "c2")
        #expect(next.entry(file: 151)?.gone == true && next.entry(file: 150)?.gone == false)
        // a new server picked gets the lowest free number, not a held one
        let new = Self.info("New", "", "n")
        next.update(running: [Self.info("MadMapper", "", "c2"), Self.info("Resolume", "Out", "a2"), new])
        #expect(next.unnumbered == ["New"])
        pick(next, new)
        #expect(next.entry(file: 153)?.label == "New" && next.entry(file: 153)?.runtimeID == "n" && next.unnumbered.isEmpty)

        // forgetting 151 (the project without it) frees the number for the next server picked
        let forgotten = next.entries.filter { $0.file != 151 }
        #expect(next.adopt(forgotten))
        #expect(next.entry(file: 151) == nil)
        let later = Self.info("Later", "", "l")
        next.update(running: [Self.info("MadMapper", "", "c2"), Self.info("Resolume", "Out", "a2"), new, later])
        #expect(next.entry(file: 151) == nil)
        pick(next, later)
        #expect(next.entry(file: 151)?.label == "Later")

        // a project entry on a running server's number loses: the running server keeps it
        #expect(!next.adopt([LiveCatalog.Entry(kind: .syphon, file: 150, source: "Elsewhere", name: "")] + next.entries.filter { $0.file != 150 }))
        #expect(next.entry(file: 150)?.runtimeID == "a2")
    }

    /// Undo or a loaded version bringing back a name that runs on another number: dropped, or that server would move to
    /// the lower number at the next restart. A gone twin the catalog already holds (two canvases, one name) stays.
    @Test func adoptDropsANewEntryWithARunningServersName() {
        let catalog = LiveCatalog(.syphon, numbers: [syphonServer(150, "Other", name: ""), syphonServer(151, "fanousd", name: "Fanous – Canvas"), syphonServer(152, "fanousd", name: "Fanous – Canvas")])
        catalog.update(running: [Self.info("Other", "", "o"), Self.info("fanousd", "Fanous – Canvas", "x"), Self.info("fanousd", "Fanous – Canvas", "y")])
        catalog.update(running: [Self.info("Other", "", "o"), Self.info("fanousd", "Fanous – Canvas", "x")])
        #expect(catalog.entry(file: 152)?.running == false)  // the twin that stopped
        let restored = catalog.entries + [LiveCatalog.Entry(kind: .syphon, file: 160, source: "fanousd", name: "Fanous – Canvas")]
        #expect(!catalog.adopt(restored))
        #expect(catalog.entries.map(\.file) == [150, 151, 152])
        // nothing running under that name: a restored entry is taken as gone
        #expect(catalog.adopt(restored + [LiveCatalog.Entry(kind: .syphon, file: 161, source: "Gone App", name: "")]))
        #expect(catalog.entry(file: 161)?.gone == true)
    }

    /// A server that announced while all twenty numbers were taken waits unnumbered; a forget frees a number, and the
    /// server takes it when it is picked (B343), not by itself.
    @Test func aTwentyFirstServerWaitsForAForgottenNumberAndAPick() {
        let full = (150...169).map { LiveCatalog.Entry(kind: .syphon, file: $0, source: "App", name: "S\($0)") }
        let catalog = LiveCatalog(.syphon, numbers: full)
        let other = Self.info("Other", "", "x")
        catalog.update(running: [other])
        #expect(catalog.entries.count == 20 && catalog.entry(file: 150)?.label == "App/S150")
        #expect(catalog.unnumbered == ["Other"])
        #expect(catalog.adopt(full.filter { $0.file != 160 }))
        #expect(catalog.entry(file: 160) == nil && catalog.unnumbered == ["Other"])
        pick(catalog, other)
        #expect(catalog.entry(file: 160)?.runtimeID == "x" && catalog.unnumbered.isEmpty)
    }

    final class FakeLive: LiveTextureSource, @unchecked Sendable {
        let uuid: String?
        let stopped = Atomic<Bool>(false)
        init(uuid: String?) { self.uuid = uuid }
        var latestFrame: LiveFrame? { nil }
        func stop() { stopped.store(true, ordering: .relaxed) }
    }

    /// Folder 0 file 150+ resolves through the catalog to a live input made by the factory with the server's id; a gone
    /// server says "not running" and keeps the playback, and its return connects again without a new selection.
    @Test func loaderResolvesNumberedServersAndReconnects() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let catalog = LiveCatalog(.syphon)
        let rig = LoaderRig<FakeLive>(device, layers: 2, catalog: catalog), loader = rig.loader
        loader.liveFactory = { uuid in FakeLive(uuid: uuid) }
        catalog.update(running: [Self.info("Resolume", "Out", "a"), Self.info("Other", "", "b")])
        pick(catalog, Self.info("Resolume", "Out", "a"), Self.info("Other", "", "b"))
        loader.start()
        defer { loader.stop() }

        let (playback, status, select) = (rig.playback, rig.status, rig.select)
        select(0, 150)
        #expect(await waitUntil { playback(0)?.uuid == "a" && status(0).name == "Syphon: Resolume/Out" })
        #expect(status(0).kind == "live" && status(0).error == nil)

        // the server goes: "not running", the last picture stays (same playback, not stopped)
        let first = try #require(playback(0))
        catalog.update(running: [Self.info("Other", "", "b")])
        #expect(await waitUntil { status(0).error == "not running" })
        #expect(status(0).name == "Syphon: Resolume/Out" && status(0).kind == "live")
        #expect(playback(0) === first && !first.stopped.load(ordering: .relaxed))

        // it comes back with a new id: connected again without selecting the file again
        catalog.update(running: [Self.info("Other", "", "b"), Self.info("Resolume", "Out", "a2")])
        #expect(await waitUntil { playback(0)?.uuid == "a2" && status(0).error == nil })
        #expect(catalog.entry(file: 150)?.runtimeID == "a2")

        // a number no server has: missing; a gone server picked anew: not running, nothing to show
        select(1, 160)
        #expect(await waitUntil { status(1).kind == "missing" && status(1).error == "no Syphon server numbered 160 (folder 0, 150–169)" })
        catalog.update(running: [Self.info("Other", "", "b")])
        select(1, 150)
        #expect(await waitUntil { status(1).error == "not running" && status(1).name == "Syphon: Resolume/Out" && playback(1) == nil })
        // ... and connects when it starts
        catalog.update(running: [Self.info("Other", "", "b"), Self.info("Resolume", "Out", "a3")])
        #expect(await waitUntil { playback(1)?.uuid == "a3" && status(1).error == nil })

        // a rename while playing shows without a new selection (same connection, same number)
        let connected = try #require(playback(1))
        catalog.update(running: [Self.info("Other", "", "b"), Self.info("Resolume", "Main", "a3")])
        #expect(await waitUntil { status(1).name == "Syphon: Resolume/Main" })
        #expect(playback(1) === connected && catalog.entry(file: 150)?.file == 150)
    }

    /// A renumber (B137 step 3): a layer on the number a running server left shows what is on that number now, not
    /// the server it was connected to.
    @Test func loaderFollowsARenumberedServer() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let catalog = LiveCatalog(.syphon)
        let rig = LoaderRig<FakeLive>(device, layers: 2, catalog: catalog), loader = rig.loader
        loader.liveFactory = { uuid in FakeLive(uuid: uuid) }
        catalog.update(running: [Self.info("Resolume", "Out", "a")])
        pick(catalog, Self.info("Resolume", "Out", "a"))
        loader.start()
        defer { loader.stop() }
        let (playback, status, select) = (rig.playback, rig.status, rig.select)
        select(0, 150)
        #expect(await waitUntil { playback(0)?.uuid == "a" })
        let first = try #require(playback(0))
        catalog.adopt([LiveCatalog.Entry(kind: .syphon, file: 155, source: "Resolume", name: "Out")])
        #expect(catalog.entry(file: 155)?.runtimeID == "a")
        #expect(await waitUntil { status(0).error == "no Syphon server numbered 150 (folder 0, 150–169)" && playback(0) == nil })
        let stopped = first.stopped.load(ordering: .relaxed)
        #expect(stopped)
        select(1, 155)
        #expect(await waitUntil { playback(1)?.uuid == "a" && status(1).error == nil })
    }

    /// An old scene file's `{folder: 0, file: 151, syphon: …}` decodes to an entry without a source; the loader skips
    /// it, so 151 is the numbered server there, not "has no path".
    @Test func sceneEntryWithoutASourceLeavesTheNumberedServer() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let json = #"{"media": [{"folder": 0, "file": 151, "syphon": "Scene App/Fixed"}]}"#
        let scene = try JSONDecoder().decode(SceneConfig.self, from: Data(json.utf8))
        #expect(scene.media == [MediaEntry(folder: 0, file: 151)])
        let catalog = LiveCatalog(.syphon)
        let rig = LoaderRig<FakeLive>(device, layers: 1, media: scene.media, catalog: catalog)
        rig.loader.liveFactory = { uuid in FakeLive(uuid: uuid) }
        catalog.update(running: [Self.info("Resolume", "Out", "a"), Self.info("Other", "", "b")])
        pick(catalog, Self.info("Resolume", "Out", "a"), Self.info("Other", "", "b"))
        #expect(catalog.entry(file: 151)?.runtimeID == "b")
        rig.loader.start()
        defer { rig.loader.stop() }
        rig.select(0, 151)
        #expect(await waitUntil { rig.playback(0)?.uuid == "b" })
        #expect(rig.status(0).name == "Syphon: Other" && rig.status(0).error == nil)
    }

    @Test func loaderSaysCouldNotConnectWhenARunningServerRefuses() async throws {
        guard let device = MTLCreateSystemDefaultDevice() else { return }
        let catalog = LiveCatalog(.syphon)
        let rig = LoaderRig<FakeLive>(device, layers: 1, catalog: catalog)
        rig.loader.liveFactory = { _ in nil }
        catalog.update(running: [Self.info("App", "", "a")])
        pick(catalog, Self.info("App", "", "a"))
        rig.loader.start()
        defer { rig.loader.stop() }
        rig.select(0, 150)
        #expect(await waitUntil { rig.status(0).error == "could not connect" && rig.status(0).name == "Syphon: App" })
    }

    @Test func catalogLeavesTheEnginesOwnServerOut() {
        let catalog = LiveCatalog(.syphon, excluding: "own")
        catalog.update(running: [Self.info("fanousd", "Fanous – Canvas", "own"), Self.info("Resolume", "Out", "a")])
        #expect(catalog.unnumbered == ["Resolume/Out"], "not offered to be picked either")
        pick(catalog, Self.info("Resolume", "Out", "a"))
        #expect(catalog.entries.map(\.label) == ["Resolume/Out"])
        #expect(catalog.entry(file: 150)?.runtimeID == "a")
    }
}

/// The private SyphonMessageReceiver API, reached through the Objective-C runtime (its header is not public).
@objc private protocol SyphonMessageReceiving {
    @objc(initForName:protocol:allowedClasses:handler:)
    init?(forName name: String, protocol protocolName: String, allowedClasses: NSSet, handler: @escaping (AnyObject?, UInt32) -> Void)
    func invalidate()
}
