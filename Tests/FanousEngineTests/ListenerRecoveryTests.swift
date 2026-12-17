// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Network
import Synchronization
import Testing

@testable import FanousEngine

/// B272: an `NWListener` that fails is made again on the same port, after a backoff that grows to a cap. The real
/// failure these tests cause is a port another socket holds exclusively at start (`.failed(EADDRINUSE)`, terminal: the
/// listener stays failed after the holder closes, measured). A ready listener that fails later (an interface gone, the
/// network stack restarting) could not be caused without changing system settings; that case is driven through
/// `RecoveringListener.stateChanged` with a `.failed` state. Backoffs are milliseconds here, 1 s to 5 s in the engine.
@Suite(.serialized) struct ListenerRecoveryTests {
    static let fast = (first: 0.01, max: 0.04)
    /// How long a test waits for the FIRST datagram of a step: long, since it costs time only when none comes. On a Mac
    /// at load 60 to 100 the feedback after a recreate (a new `NWConnection` of its own to the subscriber) did not arrive
    /// within the 5 s of `messages(for:)` or the 10 s of an earlier `receive` (3 of 4 failed full runs, 5.7 s and 11.3 s).
    /// A check that nothing MORE comes starts at that first datagram and lasts a window the test controls.
    static let first = 60.0

    static func capture() -> (Logger, HTTPSServerLogTests.Lines) {
        let lines = HTTPSServerLogTests.Lines()
        return (Logger(label: "test") { _ in HTTPSServerLogTests.Capture(lines: lines) }, lines)
    }

    /// The Art-Net listener failed at start on a held port; once the holder lets go, it listens again on that port by
    /// itself and readiness turns green. On the old code the failure stayed until a restart: no reply ever came.
    @Test func aFailedArtNetListenerListensAgainOnItsPort() async throws {
        let holder = try holdUDP()
        var held = true
        defer { if held { close(holder.fd) } }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: holder.port)
        artnet.listener.backoff = Self.fast
        try artnet.start()
        defer { artnet.stop() }
        #expect(await waitUntil { artnet.failure?.contains("Address already in use") == true })
        close(holder.fd)
        held = false
        let replied = try await offPool { (0..<100).contains { _ in sendUDP([ArtPoll().encoded()], to: holder.port, reply: 0.1).replied } }
        #expect(replied, "no ArtPollReply on \(holder.port)")
        #expect(await waitUntil { artnet.failure == nil })
        #expect(artnet.boundPort == holder.port)
    }

    /// The same for OSC: the UDP listener failed on a held port, readiness names it, and once the port is free a ping
    /// is answered on it.
    @Test func aFailedOSCListenerListensAgainAndReadinessShowsIt() async throws {
        let holder = try holdUDP()
        var held = true
        defer { if held { close(holder.fd) } }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let feedback = OSCFeedbackServer(fixed: nil, logger: testLogger, fixtures: { [:] }, engine: { [:] })
        let osc = OSCReceiver(store: store, logger: testLogger, port: holder.port, feedback: feedback)
        osc.udp.backoff = Self.fast
        osc.tcp.backoff = Self.fast
        try osc.start()
        feedback.start()
        defer {
            osc.stop()
            feedback.stop()
        }
        #expect(await waitUntil { osc.failure?.hasPrefix("UDP: ") == true })
        var context = ReadinessContext()
        context.oscError = osc.failure
        let item = try #require(Readiness.check(context, acknowledged: []).first { $0.id == "oscport" })
        #expect(item.title == "OSC port 8000 available" && item.state == .warn && !item.blocks)
        #expect(item.detail.hasPrefix("not listening: UDP: ") && item.detail.contains("Address already in use, trying again"), "\(item.detail)")

        close(holder.fd)
        held = false
        let client = try OSCFeedbackServerTests.Client()
        defer { client.close() }
        #expect(await waitUntil { osc.failure == nil })
        let answered = try await offPool {
            for _ in 0..<50 {
                client.send(OSCMessage("/fanous/ping"), to: holder.port)
                if client.receive(timeout: 0.1) == OSCPacket.message(OSCMessage("/fanous/pong")) { return true }
            }
            return false
        }
        #expect(answered, "no pong on \(holder.port)")
    }

    /// B183: System › Network's list (`live.system.listeners`) names every listener that was started, in a fixed order,
    /// with why one does not listen, and a null error once it listens again; one not started (`--no-network`) is left out.
    @Test func liveListenersShowOneThatIsDown() async throws {
        let holder = try holdUDP()
        var held = true
        defer { if held { close(holder.fd) } }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let artnet = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: holder.port)
        artnet.listener.backoff = Self.fast
        let feedback = OSCFeedbackServer(fixed: nil, logger: testLogger, fixtures: { [:] }, engine: { [:] })
        let osc = OSCReceiver(store: store, logger: testLogger, port: 0, feedback: feedback)
        try artnet.start()
        try osc.start()
        defer {
            artnet.stop()
            osc.stop()
        }
        func listeners() -> JSONValue { Engine.listenersLive(https: nil, artnet: artnet, sacn: nil, osc: osc, citp: nil) }
        #expect(await waitUntil { artnet.failure?.contains("Address already in use") == true })
        let down = try #require(artnet.failure)
        #expect(listeners() == [["name": "Art-Net", "error": .string(down)], ["name": "OSC", "error": .null]])
        close(holder.fd)
        held = false
        #expect(await waitUntil { artnet.failure == nil })
        #expect(listeners() == [["name": "Art-Net", "error": .null], ["name": "OSC", "error": .null]])
    }

    /// B183: the HTTPS server forwards its listener's failure (a TCP socket holds its port), and `live.system` carries
    /// the list: empty for an engine that started no listener.
    @Test func httpsReportsAHeldPortAndSystemCarriesTheListeners() async throws {
        let holder = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(holder) }
        try #require(withSockaddr { bind(holder, $0, $1) } == 0 && listen(holder, 1) == 0)
        let port = try #require(UDPSend.localPort(holder))
        let server = try HTTPSServer(port: port, identity: try StateServerTests.makeIdentity(), webRoot: URL(fileURLWithPath: "/nonexistent"), logger: testLogger) { _ in
            .text(200, "ok")
        }
        server.start()
        defer { server.stop() }
        #expect(await waitUntil { server.failure?.contains("Address already in use") == true }, "\(server.failure ?? "no failure")")
        let engine = Engine(options: EngineOptions(webRoot: URL(fileURLWithPath: "/")), logger: testLogger)
        #expect(engine.systemLive(addresses: [], interfaces: [])["listeners"] == .array([]))
    }

    /// Failures in a row wait 10, 20, 40, 40 … ms (at least: a timer never fires early) and log one line; once a listener
    /// was ready, the next failure logs again, also with the same text. `make` counts the attempts.
    @Test func repeatedFailuresBackOffAndLogOncePerChange() async throws {
        let holder = try holdUDP()
        var held = true
        defer { if held { close(holder.fd) } }
        let (logger, lines) = Self.capture()
        let queue = DispatchQueue(label: "test.listener")
        let attempts = Mutex<[UInt64]>([])
        let keeper = RecoveringListener(name: "Test listener", queue: queue, logger: logger) {
            attempts.withLock { $0.append(DispatchTime.now().uptimeNanoseconds) }
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: holder.port)!)
            listener.newConnectionHandler = { $0.cancel() }
            return listener
        }
        keeper.backoff = (first: 0.01, max: 0.04)
        try keeper.start()
        defer { keeper.stop() }
        #expect(await waitUntil { attempts.withLock { $0.count } >= 6 })
        let times = attempts.withLock { $0 }
        for i in 1..<6 {
            let wanted = min(0.01 * pow(2, Double(i - 1)), 0.04)
            #expect(Double(times[i] - times[i - 1]) / 1e9 >= wanted * 0.95, "attempt \(i) came after \(Double(times[i] - times[i - 1]) / 1e6) ms")
        }
        let failedLines = { lines.all.withLock { $0.filter { $0.hasPrefix("Test listener failed; trying again") } } }
        #expect(failedLines().count == 1, "\(failedLines())")
        #expect(failedLines().first?.contains("Address already in use") == true)

        close(holder.fd)
        held = false
        #expect(await waitUntil { keeper.failure == nil && keeper.listener?.port?.rawValue == holder.port })
        // listening again: the next failure is a change and logs, also with the same error text as before
        let listener = try #require(keeper.listener)
        // read in the same block: the retry is 10 ms out and clears the failure once its listener is ready
        let failure = queue.sync {
            keeper.stateChanged(.failed(.posix(.ENETDOWN)), of: listener)
            return keeper.failure
        }
        #expect(failure == "\(NWError.posix(.ENETDOWN)), trying again")
        #expect(await waitUntil { keeper.failure == nil })
        #expect(failedLines().count == 2, "\(failedLines())")
    }

    /// `stop()` while a failed listener waits for its next attempt: no attempt follows, nothing holds the port.
    @Test func stopDuringTheBackoffMakesNoListener() async throws {
        let holder = try holdUDP()
        var held = true
        defer { if held { close(holder.fd) } }
        let attempts = Mutex(0)
        let keeper = RecoveringListener(name: "Test listener", queue: DispatchQueue(label: "test.listener"), logger: testLogger) {
            attempts.withLock { $0 += 1 }
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: holder.port)!)
            listener.newConnectionHandler = { $0.cancel() }
            return listener
        }
        keeper.backoff = (first: 0.1, max: 0.1)
        try keeper.start()
        #expect(await waitUntil(every: .milliseconds(1)) { keeper.failure != nil })
        keeper.stop()
        close(holder.fd)
        held = false
        // a negative check needs a window: three backoffs, in which a live timer would have made a listener
        try await Task.sleep(for: .milliseconds(300))
        #expect(attempts.withLock { $0 } <= 2)  // the first, and one that may have begun before the stop
        #expect(keeper.listener == nil || keeper.listener?.state == .cancelled)
        #expect(await waitUntil { UDPFlowTests.sockets(on: holder.port) == 0 }, "\(UDPFlowTests.sockets(on: holder.port)) sockets on the port after stop")
    }

    /// A `.ready` that reaches the handler after `stop()` (an attempt that ran just before the stop) is not passed on:
    /// CITP would start its beacon and HTTPS register `_https._tcp` again with nothing left to cancel them. Only
    /// `.cancelled` passes. Driven through the handler: the order of a real retry and a stop cannot be forced.
    @Test func statesAfterStopReachOnlyCancelled() async throws {
        let picked = try holdUDP()  // a free port, picked by the kernel
        close(picked.fd)
        let queue = DispatchQueue(label: "test.listener")
        let seen = Mutex<[String]>([])
        let keeper = RecoveringListener(name: "Test listener", queue: queue, logger: testLogger) {
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: picked.port)!)
            listener.newConnectionHandler = { $0.cancel() }
            return listener
        } onState: { state, _, _ in
            seen.withLock { $0.append("\(state)") }
        }
        try keeper.start()
        #expect(await waitUntil { seen.withLock { $0.contains("ready") } })
        let listener = try #require(keeper.listener)
        queue.sync { keeper.stop() }  // from inside the queue, as CITP does: it only dispatches
        queue.sync { keeper.stateChanged(.ready, of: listener) }  // after the stop's block
        #expect(await waitUntil { seen.withLock { $0.last == "cancelled" } })
        #expect(seen.withLock { $0.filter { $0 == "ready" }.count } == 1, "\(seen.withLock { $0 })")
    }

    /// B42: the "listening" line of a `.ready` is info at the start and a warning when it ends a logged failure, so show
    /// mode, which writes warnings and errors only, logs the end of every listener problem it logged.
    @Test func readyAfterAFailureIsAWarning() async throws {
        let picked = try holdUDP()  // a free port, picked by the kernel
        close(picked.fd)
        let queue = DispatchQueue(label: "test.listener")
        let readies = Mutex<[Logger.Level]>([])
        let keeper = RecoveringListener(name: "Test listener", queue: queue, logger: testLogger) {
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: picked.port)!)
            listener.newConnectionHandler = { $0.cancel() }
            return listener
        } onState: { state, _, level in
            if case .ready = state { readies.withLock { $0.append(level) } }
        }
        keeper.backoff = Self.fast
        try keeper.start()
        defer { keeper.stop() }
        #expect(await waitUntil { readies.withLock { $0.count } == 1 })
        let listener = try #require(keeper.listener)
        queue.sync { keeper.stateChanged(.failed(.posix(.ENETDOWN)), of: listener) }
        #expect(await waitUntil { readies.withLock { $0.count } == 2 })
        #expect(readies.withLock { $0 } == [.info, .warning])
    }

    /// A subscribed controller across a failure of the OSC UDP listener after it was ready: the old listener's flows,
    /// the subscriber's among them, are cancelled; its feedback goes on from a port of its own before it sends anything
    /// (B352: the connection took the OSC listener's port and waited with EADDRINUSE, 19 of 20 runs got nothing); the
    /// new listener takes datagrams on the same port, and once the controller sends again its feedback comes from the
    /// OSC port, on its new flow. Each switch of the path also sends its values once more (B555): the value current at
    /// that tick may come before the change, and nothing else.
    @Test func aSubscriberGetsFeedbackAgainAfterARecreate() async throws {
        let picked = try holdUDP()  // a free port, picked by the kernel
        close(picked.fd)
        let port = picked.port
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/cue/current": [.float32(1)]] }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let feedback = OSCFeedbackServer(fixed: nil, logger: testLogger, fixtures: { [:] }, engine: { box.state.withLock { $0 } })
        let osc = OSCReceiver(store: store, logger: testLogger, port: port, feedback: feedback)
        osc.udp.backoff = Self.fast
        try osc.start()
        feedback.start()
        defer {
            osc.stop()
            feedback.stop()
        }
        _ = try await listeningPort { osc.boundUDPPort }
        let p = try OSCFeedbackServerTests.Client()
        defer { p.close() }
        let cookie = try await offPool { try OSCFeedbackServerTests.subscribe(p, listener: p, prefix: "/fanous/cue", to: port) }
        p.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        #expect(try await offPool { p.messages(for: 0.3, first: Self.first).map(\.address) } == ["/fanous/cue/current"])
        let key = OSCSubscriptions.Key(host: "127.0.0.1", port: p.port)
        #expect(await waitUntil { store.queue.sync { osc.flows.pinnedKeys == [key] && !osc.flows.flows.isEmpty } })

        let old = try #require(osc.udp.listener)
        store.queue.sync { osc.udp.stateChanged(.failed(.posix(.ENETDOWN)), of: old) }
        #expect(await waitUntil { store.queue.sync { osc.flows.flows.isEmpty } }, "flows of the failed listener left")
        #expect(await waitUntil { osc.failure == nil && osc.udp.listener !== old && osc.boundUDPPort == port }, "\(osc.failure ?? "no failure")")
        box.state.withLock { $0["/fanous/cue/current"] = [.float32(3)] }
        let one = OSCMessage("/fanous/cue/current", [.float32(1)])
        let three = OSCMessage("/fanous/cue/current", [.float32(3)])
        let two = OSCMessage("/fanous/cue/current", [.float32(2)])
        let pong = OSCMessage("/fanous/pong")
        /// What comes at P until `wanted` has, with the port each message came from (pongs of earlier probes left out).
        func messages(after seen: [(OSCMessage, UInt16)] = [], until wanted: OSCMessage) -> [(OSCMessage, UInt16)] {
            var seen = seen
            while !seen.contains(where: { entry in entry.0 == wanted }), let datagram = Self.receive(p, timeout: Self.first) {
                let messages = datagram.0.map(OSCFeedbackServerTests.Client.flatten) ?? []
                seen += messages.filter { message in message != pong }.map { message in (message, datagram.1) }
            }
            return seen
        }
        // a send before the new connection is ready is queued and sent at ready, not lost (30 of 30 runs under 8 busy
        // processes: sent at `setup`, completed without error at `ready`), and a loaded Mac (load 60 to 100) took more than
        // 10 s to get there: wait for the change as long as `first` allows. The release resyncs P first (B555): the value
        // of that tick may come before the change; anything else fails it.
        let silent = try await offPool { messages(until: three) }
        #expect(silent.map(\.0) == [three] || silent.map(\.0) == [one, three], "feedback before the controller sent again: \(silent.map(\.0))")
        #expect(silent.allSatisfy { entry in entry.1 != port })

        // P sends again: the pong from the OSC port; its new flow replaced the connection of our own, so its values
        // come once more over the flow (B555), before or after the pong
        let (pongFrom, early) = try await offPool { () -> (UInt16?, [(OSCMessage, UInt16)]) in
            var early: [(OSCMessage, UInt16)] = []
            for _ in 0..<(Int(Self.first) * 10) {
                p.send(OSCMessage("/fanous/ping"), to: port)
                while let datagram = Self.receive(p, timeout: 0.1) {
                    let messages = datagram.0.map(OSCFeedbackServerTests.Client.flatten) ?? []
                    if messages == [pong] { return (datagram.1, early) }
                    early += messages.map { message in (message, datagram.1) }
                }
            }
            return (nil, early)
        }
        #expect(pongFrom == port)
        box.state.withLock { $0["/fanous/cue/current"] = [.float32(2)] }
        let change = try await offPool { messages(after: early, until: two) }
        #expect(change.map(\.0) == [two] || change.map(\.0) == [three, two], "\(change.map(\.0))")
        #expect(change.allSatisfy { entry in entry.1 == port }, "feedback came from \(change.map(\.1)), not from the OSC port \(port)")
    }

    /// The fixed feedback target (`settings.json`) that sent once and then only listens: after the listener's flows went
    /// with its failure, it gets the next change without sending anything (B352: the connection of our own took the OSC
    /// listener's port and waited with EADDRINUSE).
    @Test func theFixedTargetGetsFeedbackAfterARecreateWithoutSending() async throws {
        let picked = try holdUDP()
        close(picked.fd)
        let port = picked.port
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let target = try OSCFeedbackServerTests.Client()
        defer { target.close() }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let feedback = OSCFeedbackServer(
            fixed: OSCFeedbackTarget(host: "127.0.0.1", port: target.port), logger: testLogger, fixtures: { [:] }, engine: { box.state.withLock { $0 } })
        let osc = OSCReceiver(store: store, logger: testLogger, port: port, feedback: feedback)
        osc.udp.backoff = Self.fast
        try osc.start()
        feedback.start()
        defer {
            osc.stop()
            feedback.stop()
        }
        _ = try await listeningPort { osc.boundUDPPort }
        #expect(try await offPool { target.messages(for: 0.3, first: Self.first) } == [OSCMessage("/fanous/show/mode", [.int32(0)])])
        target.send(OSCMessage("/fanous/ping"), to: port)  // its flow is now its reply path (and resyncs it, B555)
        // the pong, and the values once more as its flow replaced the connection of our own (B555), in either order
        let mode0 = OSCMessage("/fanous/show/mode", [.int32(0)])
        let answered = try await offPool { target.messages(count: 2, timeout: Self.first) }
        #expect(answered.sorted { $0.address < $1.address } == [OSCMessage("/fanous/pong"), mode0])
        #expect(await waitUntil { store.queue.sync { !osc.flows.flows.isEmpty } })

        let old = try #require(osc.udp.listener)
        store.queue.sync { osc.udp.stateChanged(.failed(.posix(.ENETDOWN)), of: old) }
        #expect(await waitUntil { store.queue.sync { osc.flows.flows.isEmpty } })
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        // the old value may come first: the release resyncs the target over the connection of our own (B555)
        let mode1 = OSCMessage("/fanous/show/mode", [.int32(1)])
        let seen = try await offPool { () -> [OSCMessage] in
            var seen: [OSCMessage] = []
            while !seen.contains(mode1), let packet = target.receive(timeout: Self.first) {
                seen += OSCFeedbackServerTests.Client.flatten(packet)
            }
            return seen
        }
        #expect(seen == [mode1] || seen == [mode0, mode1], "\(seen)")
    }

    /// The fixed target named "localhost" (matched to its 127.0.0.1 flow by name), which also sends from its feedback
    /// port: after a listener recreate it gets the next change. Its flow was stored under "localhost" and only the
    /// 127.0.0.1 one was cleared, so that dead reply took every notification (0 of 3 runs, measured).
    @Test func aFixedTargetNamedLocalhostGetsFeedbackAfterARecreate() async throws {
        let (fd, targetPort) = try dualStackUDP()  // "localhost" may resolve to ::1 or 127.0.0.1
        defer { close(fd) }
        func send(_ message: OSCMessage, to port: UInt16) {
            var to = sockaddr_in6()
            to.sin6_family = sa_family_t(AF_INET6)
            to.sin6_port = port.bigEndian
            to.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            _ = inet_pton(AF_INET6, "::ffff:127.0.0.1", &to.sin6_addr)
            let bytes = message.encoded()
            _ = withUnsafePointer(to: &to) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) } }
        }
        /// Waits up to `Self.first` for `wanted` (any non-pong message when nil), then collects for `window` more: the
        /// wait does not race the check that nothing else comes.
        func changes(window: Double, wanted: OSCMessage? = nil) -> [OSCMessage] {
            setReceiveTimeout(fd, 0.1)
            var out: [OSCMessage] = []
            var buffer = [UInt8](repeating: 0, count: 2000)
            var end = Date().addingTimeInterval(Self.first)
            var found = false
            while Date() < end {
                let n = recv(fd, &buffer, buffer.count, 0)
                if n > 0, let packet = try? OSCPacket.parse(Array(buffer[0..<n])) { out += OSCFeedbackServerTests.Client.flatten(packet).filter { $0.address != "/fanous/pong" } }
                if !found, wanted.map(out.contains) ?? !out.isEmpty {
                    found = true
                    end = Date().addingTimeInterval(window)
                }
            }
            return out
        }
        let picked = try holdUDP()
        close(picked.fd)
        let port = picked.port
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let feedback = OSCFeedbackServer(
            fixed: OSCFeedbackTarget(host: "localhost", port: targetPort), logger: testLogger, fixtures: { [:] }, engine: { box.state.withLock { $0 } })
        let osc = OSCReceiver(store: store, logger: testLogger, port: port, feedback: feedback)
        osc.udp.backoff = Self.fast
        try osc.start()
        feedback.start()
        defer {
            osc.stop()
            feedback.stop()
        }
        _ = try await listeningPort { osc.boundUDPPort }
        #expect(try await offPool { changes(window: 0.3) } == [OSCMessage("/fanous/show/mode", [.int32(0)])])
        send(OSCMessage("/fanous/ping"), to: port)  // its flow becomes its reply path, stored under "localhost"
        let mode0 = OSCMessage("/fanous/show/mode", [.int32(0)])
        // its values once more: its flow replaced the connection of our own (B555)
        #expect(try await offPool { changes(window: 0, wanted: mode0) } == [mode0])
        #expect(await waitUntil { store.queue.sync { !osc.flows.flows.isEmpty } })
        try await Task.sleep(for: .milliseconds(200))

        let old = try #require(osc.udp.listener)
        store.queue.sync { osc.udp.stateChanged(.failed(.posix(.ENETDOWN)), of: old) }
        #expect(await waitUntil { osc.failure == nil && osc.udp.listener !== old && osc.boundUDPPort == port })
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        let mode1 = OSCMessage("/fanous/show/mode", [.int32(1)])
        // the release resyncs the target (B555): the value of that tick may come before the change
        let after = try await offPool { changes(window: 0, wanted: mode1) }
        #expect(after == [mode1] || after == [mode0, mode1], "\(after)")
    }

    /// `dualStackUDP` never lands on a port an IPv4 socket holds (B562). With 128 held and 800 sockets made, a plain
    /// dual-stack bind to port 0 lands on a held one 6 times on average (128 x 800 / 16 384 kernel-picked ports), so
    /// that way this test passes about once in 500 runs.
    @Test func aDualStackSocketNeverGetsAPortAnIPv4SocketHolds() throws {
        var held: [Int32] = []
        defer { for fd in held { close(fd) } }
        var ports: Set<UInt16> = []
        for _ in 0..<128 {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            held.append(fd)
            try #require(withSockaddr { bind(fd, $0, $1) } == 0)
            ports.insert(try #require(UDPSend.localPort(fd)))
        }
        var shared: [UInt16] = []
        for _ in 0..<800 {
            let (fd, port) = try dualStackUDP()
            close(fd)
            if ports.contains(port) { shared.append(port) }
        }
        #expect(shared.isEmpty, "\(shared.count) of 800 dual-stack sockets on a port an IPv4 socket held")
    }

    /// The next datagram at `client` and the port it came from.
    static func receive(_ client: OSCFeedbackServerTests.Client, timeout: Double) -> (OSCPacket?, UInt16)? {
        setReceiveTimeout(client.fd, timeout)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        var from = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = withUnsafeMutablePointer(to: &from) { f in
            f.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(client.fd, &buffer, buffer.count, 0, $0, &length) }
        }
        guard n > 0 else { return nil }
        return (try? OSCPacket.parse(Array(buffer[0..<n])), UInt16(bigEndian: from.sin_port))
    }
}
