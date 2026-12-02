// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import FanousCore
import Foundation
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// Query and subscribe/notify over loopback, on random ports (never 8000: an engine may be running).
@Suite(.serialized) struct OSCFeedbackServerTests {
    final class StateBox: Sendable {
        let state = Mutex<OSCFeedback.State>([:])
    }

    /// A controller: a UDP socket on 127.0.0.1 with a port of its own.
    struct Client {
        let fd: Int32
        let port: UInt16

        init() throws {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            self.fd = fd
            try #require(withSockaddr(host: "127.0.0.1") { bind(fd, $0, $1) } == 0)
            port = try #require(UDPSend.localPort(fd))
        }

        func close() { _ = Darwin.close(fd) }

        func send(_ message: OSCMessage, to port: UInt16) {
            let bytes = message.encoded()
            _ = withSockaddr(port: port, host: "127.0.0.1") { sendto(fd, bytes, bytes.count, 0, $0, $1) }
        }

        /// The next datagram, or nil after the timeout.
        func receive(timeout: Double = 2) -> OSCPacket? {
            setReceiveTimeout(fd, timeout)
            var buffer = [UInt8](repeating: 0, count: 65_536)
            let n = recv(fd, &buffer, buffer.count, 0)
            return n > 0 ? try? OSCPacket.parse(Array(buffer[0..<n])) : nil
        }

        /// How long a positive wait for a datagram lasts: long, it costs time only when none comes (at load 40 to 100 a
        /// reply took more than the 5 s and 10 s waits this suite had before). The wait returns at the datagram.
        static let wait = 60.0

        /// Messages from bundles and plain messages received within `seconds` of the first one, which may take up to
        /// `first` seconds: a loaded Mac answers late (B67). The window of `seconds` starts at the first datagram, so it
        /// never races the wait for it. Empty when nothing came; "nothing comes" is `receive(timeout:)`.
        func messages(for seconds: Double, first: Double = Client.wait) -> [OSCMessage] {
            guard let packet = receive(timeout: first) else { return [] }
            var out = Self.flatten(packet)
            let end = Date().addingTimeInterval(seconds)
            while Date() < end, let packet = receive(timeout: max(0.01, end.timeIntervalSinceNow)) {
                out += Self.flatten(packet)
            }
            return out
        }

        /// The messages of the next datagrams, read until `count` have come or a wait of `timeout` passed: no window,
        /// so a message that comes late is still counted here and not read by the next check.
        func messages(count: Int, timeout: Double = Client.wait) -> [OSCMessage] {
            var out: [OSCMessage] = []
            while out.count < count, let packet = receive(timeout: timeout) { out += Self.flatten(packet) }
            return out
        }

        static func flatten(_ packet: OSCPacket) -> [OSCMessage] {
            switch packet {
            case .message(let m): [m]
            case .bundle(let b): b.elements.flatMap(flatten)
            }
        }

        /// Whether one of the datagrams holds `message`, bundled or not.
        static func carries(_ datagrams: [[UInt8]], _ message: OSCMessage) -> Bool {
            datagrams.contains { bytes in (try? OSCPacket.parse(bytes)).map(flatten)?.contains(message) ?? false }
        }
    }

    static func start(
        store: DMXStore, fixed: OSCFeedbackTarget? = nil, hostLimit: (rate: Double, burst: Double) = OSCRateLimiter.perHost,
        state: @escaping @Sendable () -> OSCFeedback.State = { [:] }, fixtures: @escaping @Sendable () -> [FixtureRef: [UInt16]] = { [:] }
    ) async throws -> (OSCReceiver, OSCFeedbackServer, UInt16) {
        let feedback = OSCFeedbackServer(fixed: fixed, logger: testLogger, fixtures: fixtures, engine: state)
        feedback.limiter.hostLimit = hostLimit
        let receiver = OSCReceiver(store: store, logger: testLogger, port: 0, feedback: feedback)
        try receiver.start()
        feedback.start()
        var started = false
        defer {
            if !started {  // the caller gets nothing to stop: release the port here
                receiver.stop()
                feedback.stop()
            }
        }
        let port = try await listeningPort { receiver.boundUDPPort }
        // listening once a ping is answered (a fixed 300 ms was too short on a loaded Mac, B67)
        let probe = try Client()
        defer { probe.close() }
        let ready = await waitUntil {
            probe.send(OSCMessage("/fanous/ping"), to: port)
            return probe.receive(timeout: 0.1) != nil
        }
        try #require(ready, "no pong from the OSC receiver on \(port)")
        started = true
        return (receiver, feedback, port)
    }

    /// Subscribe step one; returns the cookie from `/fanous/subscribe/confirm`, which arrives at `listener`.
    static func subscribe(_ sender: Client, listener: Client, prefix: String, to port: UInt16) throws -> String {
        sender.send(
            OSCMessage("/fanous/subscribe", [.string("127.0.0.1"), .int32(Int32(listener.port)), .string(prefix)]),
            to: port)
        let confirm = listener.messages(for: 0.3)
        try #require(confirm.count == 1 && confirm[0].address == "/fanous/subscribe/confirm")
        guard case .string(let cookie)? = confirm[0].arguments.first else { throw POSIXError(.EPROTO) }
        return cookie
    }

    /// A value set over OSC is read back with `/get`, as a bundle to the sender's own port, in the units it was set in.
    @Test(.offPool) func queryAnswersTheSender() async throws {
        let store = DMXStore(patch: .standard(layers: 2, outputs: 1), logger: testLogger)
        for n in 1...2 { store.setPolicy(.internal, for: .layer(n)) }  // OSC values win, as with a project set to internal
        let (receiver, feedback, port) = try await Self.start(store: store, fixtures: { store.resolvedRaw() })
        defer {
            receiver.stop()
            feedback.stop()
        }
        let client = try Client()
        defer { client.close() }

        client.send(OSCMessage("/fanous/layer/1/intensity", [.float32(0.5)]), to: port)
        client.send(OSCMessage("/fanous/layer/1/intensity/get"), to: port)
        let packet = try #require(client.receive(timeout: Client.wait))
        guard case .bundle(let bundle) = packet else {
            Issue.record("expected a bundle, got \(packet)")
            return
        }
        #expect(bundle.timetag == OSCPacket.immediately)
        // 0.5 lands on raw 32768 of 65535; the reply is that raw value as a fraction (sending it back sets the same raw)
        #expect(Client.flatten(packet) == [OSCMessage("/fanous/layer/1/intensity", [.float32(Float(32768.0 / 65535))])])

        // a whole layer, media included
        client.send(OSCMessage("/fanous/layer/2/media", [.int32(3), .int32(7)]), to: port)
        // answers come from a state at most half a tick (25 ms) old, once the store has the set
        var layer: [OSCMessage] = []
        #expect(await waitUntil {
            client.send(OSCMessage("/fanous/layer/2/get"), to: port)
            layer = client.messages(for: 0.5)
            return layer.contains(OSCMessage("/fanous/layer/2/media", [.int32(3), .int32(7)]))
        })
        #expect(layer.count == ChannelMap.specs(for: .layer).count + 1)
        #expect(layer.allSatisfy { $0.address.hasPrefix("/fanous/layer/2/") })

        // ping → pong
        client.send(OSCMessage("/fanous/ping"), to: port)
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/pong")])

        // a port nobody confirmed: the answer still goes to the sender, never to that port
        let other = try Client()
        defer { other.close() }
        client.send(OSCMessage("/fanous/layer/1/intensity/get", [.int32(Int32(other.port))]), to: port)
        #expect(client.messages(for: 0.3).map(\.address) == ["/fanous/layer/1/intensity"])
        #expect(other.receive(timeout: 0.1) == nil)

        // a burst of 40 requests from one host: the bucket answers about 20 of them
        for _ in 0..<40 { client.send(OSCMessage("/fanous/ping"), to: port) }
        // the answers of a starved Mac can span more than one 0.5 s window: collect until 15 are in, then 1 s of quiet
        var pongs = 0
        let end = Date().addingTimeInterval(Client.wait)
        while pongs < 15, Date() < end { pongs += client.messages(for: 0.5, first: 1).count }
        pongs += client.messages(for: 0.5, first: 1).count
        #expect(pongs >= 15 && pongs <= 25)
    }

    /// Subscribe: a full sync, then only changes, coalesced to one message per address per 50 ms tick; unsubscribe stops it.
    @Test(.offPool) func subscribersGetCoalescedChanges() async throws {
        let box = StateBox()
        box.state.withLock {
            $0 = [
                "/fanous/cue/current": [.float32(1)], "/fanous/cue/count": [.int32(4)],
                "/fanous/show/mode": [.int32(0)],
            ]
        }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await Self.start(store: store) { box.state.withLock { $0 } }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let client = try Client()
        defer { client.close() }

        // step one gets only the cookie; values stream after the ack
        let cookie = try Self.subscribe(client, listener: client, prefix: "/fanous/cue", to: port)
        client.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        let sync = client.messages(for: 0.3)
        #expect(Set(sync.map(\.address)) == ["/fanous/cue/current", "/fanous/cue/count"])

        // 300 changes in about 0.6 s: at most one message per tick, and the last value arrives
        let started = Date()
        let writer = Task.detached {
            for v in 1...300 {
                box.state.withLock { $0["/fanous/cue/current"] = [.float32(Float(v))] }
                try? await Task.sleep(for: .milliseconds(2))
            }
        }
        var flood: [OSCMessage] = []
        while flood.last != OSCMessage("/fanous/cue/current", [.float32(300)]), let packet = client.receive(timeout: Client.wait) {
            flood += Client.flatten(packet).filter { $0.address == "/fanous/cue/current" }
        }
        await writer.value
        #expect(flood.count >= 2)
        #expect(flood.count <= Int(Date().timeIntervalSince(started) / OSCFeedbackServer.tick) + 2)
        #expect(flood.last == OSCMessage("/fanous/cue/current", [.float32(300)]))

        // invalidate (every cue go) re-sends an unchanged value
        feedback.invalidate(prefix: "/fanous/cue")
        #expect(Set(client.messages(for: 0.3).map(\.address)) == ["/fanous/cue/current", "/fanous/cue/count"])

        client.send(OSCMessage("/fanous/unsubscribe"), to: port)
        client.send(OSCMessage("/fanous/ping"), to: port)  // requests are handled in order: the pong means unsubscribed
        var pong = false
        while !pong, let packet = client.receive(timeout: Client.wait) { pong = Client.flatten(packet).contains(OSCMessage("/fanous/pong")) }
        #expect(pong)
        box.state.withLock { $0["/fanous/cue/count"] = [.int32(5)] }
        #expect(client.receive(timeout: 0.3) == nil)
    }

    /// Feedback never goes to a third party: a subscribe naming another host is refused with an error to the sender.
    @Test(.offPool) func subscribeForAnotherHostIsRefused() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await Self.start(store: store) { ["/fanous/show/mode": [.int32(1)]] }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let client = try Client()
        defer { client.close() }
        client.send(OSCMessage("/fanous/subscribe", [.string("10.1.2.3"), .int32(Int32(client.port))]), to: port)
        let replies = client.messages(for: 0.4)
        #expect(replies.map(\.address) == ["/fanous/error"])
    }

    /// The fixed target from settings.json gets notifications without subscribing; once it sends from that port,
    /// its own flow carries them and a query is answered once, not twice.
    @Test(.offPool) func fixedTargetIsNotifiedWithoutSubscribing() async throws {
        let box = StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let client = try Client()
        defer { client.close() }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await Self.start(
            store: store, fixed: OSCFeedbackTarget(host: "127.0.0.1", port: client.port)
        ) {
            box.state.withLock { $0 }
        }
        defer {
            receiver.stop()
            feedback.stop()
        }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(0)])])
        client.send(OSCMessage("/fanous/show/mode/get"), to: port)
        // the answer, and the values once more: its flow replaced the connection of our own (B555)
        #expect(client.messages(count: 2) == [OSCMessage("/fanous/show/mode", [.int32(0)]), OSCMessage("/fanous/show/mode", [.int32(0)])])
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(1)])])
    }

    /// B555: a change sent through the fixed target's flow after that flow was cancelled (a failed listener) and before
    /// its release reached the feedback queue was lost, and marked sent: the target kept the old value until the next
    /// change. Driven by hand here: the dead flow takes the change (its reply drops it, as a cancelled connection does),
    /// then the release comes. The value now arrives over the connection of our own; before, nothing came.
    @Test(.offPool) func aChangeLostOnAReleasedFlowIsSentAgain() async throws {
        let box = StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let client = try Client()
        defer { client.close() }
        let feedback = OSCFeedbackServer(
            fixed: OSCFeedbackTarget(host: "127.0.0.1", port: client.port), logger: testLogger, fixtures: { [:] },
            engine: { box.state.withLock { $0 } })
        feedback.start()
        defer { feedback.stop() }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(0)])])

        let dropped = Mutex<[[UInt8]]>([])
        let dead = OSCSource(host: "127.0.0.1", port: client.port) { bytes in dropped.withLock { $0.append(bytes) } }
        #expect(feedback.adopt(dead), "the fixed target's flow")
        // the pong comes after the adoption on the feedback queue: from here on the flow is the way to the target
        feedback.handle(.ping, from: dead)
        let pong = OSCMessage("/fanous/pong").encoded()
        #expect(await waitUntil { dropped.withLock { $0.contains(pong) } }, "the pong")
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        let mode = OSCMessage("/fanous/show/mode", [.int32(1)])
        #expect(await waitUntil { dropped.withLock { Client.carries($0, mode) } }, "the change went into the dead flow")
        feedback.release(dead)
        #expect(client.messages(for: 0.3) == [mode])
    }

    /// B555 (review): adopting a flow cancels the connection of our own, and a datagram still queued on it ends with
    /// ECANCELED, unsent, while the table marked it sent. Here the connection cannot leave (an `.invalid` name, RFC 6761:
    /// measured `waiting(NoSuchRecord)`, then ECANCELED at the adoption); the value now goes out again over the flow.
    /// Before, the flow got nothing.
    @Test(.offPool) func aSendQueuedOnTheOwnConnectionGoesOutOverTheAdoptedFlow() async throws {
        let reads = Mutex(0)
        let feedback = OSCFeedbackServer(
            fixed: OSCFeedbackTarget(host: "fanous-b555.invalid", port: 9), logger: testLogger, fixtures: { [:] },
            engine: {
                reads.withLock { $0 += 1 }
                return ["/fanous/show/mode": [.int32(0)]]
            })
        feedback.start()
        defer { feedback.stop() }
        // the first tick read the state, and its send went to the connection of our own in the same block on the queue
        #expect(await waitUntil { reads.withLock { $0 } > 0 })
        let got = Mutex<[[UInt8]]>([])
        let flow = OSCSource(host: "fanous-b555.invalid", port: 9) { bytes in got.withLock { $0.append(bytes) } }
        #expect(feedback.adopt(flow), "the fixed target's flow")
        #expect(await waitUntil { !got.withLock(\.isEmpty) }, "the value over the flow")
        let packet = try #require(got.withLock { $0.first }.flatMap { try? OSCPacket.parse($0) })
        #expect(Client.flatten(packet) == [OSCMessage("/fanous/show/mode", [.int32(0)])])
    }

    /// B555 (review): a bundle held for its timetag (a ping from the target's flow) that runs after the listener failed
    /// and that flow was released put the dead reply back as the way to the target, and cancelled the connection of our
    /// own: every value went into the dead flow until the target sent again. A released source is no longer taken; the
    /// change now reaches the target. Before, nothing came.
    @Test(.offPool) func aLateRequestFromAReleasedFlowDoesNotTakeTheTarget() async throws {
        let box = StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let client = try Client()
        defer { client.close() }
        let feedback = OSCFeedbackServer(
            fixed: OSCFeedbackTarget(host: "127.0.0.1", port: client.port), logger: testLogger, fixtures: { [:] },
            engine: { box.state.withLock { $0 } })
        feedback.start()
        defer { feedback.stop() }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(0)])])

        let dropped = Mutex<[[UInt8]]>([])
        let dead = OSCSource(host: "127.0.0.1", port: client.port) { bytes in dropped.withLock { $0.append(bytes) } }
        #expect(feedback.adopt(dead), "the fixed target's flow")
        feedback.release(dead)
        // the held ping runs now; its pong (into the dead reply, as a held bundle's answer goes) marks it handled
        feedback.handle(.ping, from: dead)
        let pong = OSCMessage("/fanous/pong").encoded()
        #expect(await waitUntil { dropped.withLock { $0.contains(pong) } }, "the late ping")
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        let mode = OSCMessage("/fanous/show/mode", [.int32(1)])
        var seen: [OSCMessage] = []
        while !seen.contains(mode), let packet = client.receive(timeout: Client.wait) { seen += Client.flatten(packet) }
        #expect(seen.contains(mode), "the change at the target")
        #expect(!dropped.withLock { Client.carries($0, mode) }, "nothing into the dead flow")
    }

    /// B352: a controller that sent from its feedback port before it subscribed from another one. Network.framework
    /// gave the connection of our own to that host:port the OSC listener's port as its local port, which the bind
    /// refused (EADDRINUSE, `waiting`): the cookie never came (20 of 20 runs). It now comes, and so do the values.
    @Test(.offPool) func aPortThatSentBeforeItWasNamedGetsTheConfirmAndTheValues() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await Self.start(store: store) { ["/fanous/cue/current": [.float32(1)]] }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let sender = try Client()
        let listener = try Client()
        defer {
            sender.close()
            listener.close()
        }
        listener.send(OSCMessage("/fanous/ping"), to: port)  // a flow from the feedback port, never subscribed
        #expect(listener.messages(for: 0.2).map(\.address) == ["/fanous/pong"])
        let cookie = try Self.subscribe(sender, listener: listener, prefix: "/fanous/cue", to: port)
        sender.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        #expect(listener.messages(for: 0.3) == [OSCMessage("/fanous/cue/current", [.float32(1)])])
    }

    /// Companion style: commands from one port, feedback to another. The cookie goes to the feedback port; the ack
    /// comes from the same host; only then does that port get values, and a `get` naming it is answered there.
    @Test(.offPool) func subscriptionToAnotherPortNeedsTheAck() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await Self.start(store: store) { ["/fanous/show/mode": [.int32(1)]] }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let sender = try Client()
        let listener = try Client()
        defer {
            sender.close()
            listener.close()
        }
        let cookie = try Self.subscribe(sender, listener: listener, prefix: "/fanous", to: port)
        #expect(sender.receive(timeout: 0.1) == nil)
        #expect(listener.receive(timeout: 0.2) == nil)  // nothing before the ack
        sender.send(OSCMessage("/fanous/subscribe/ack", [.string("wrong")]), to: port)
        #expect(sender.messages(for: 0.3).map(\.address) == ["/fanous/error"])
        sender.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        #expect(listener.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(1)])])
        sender.send(OSCMessage("/fanous/show/mode/get", [.int32(Int32(listener.port))]), to: port)
        #expect(listener.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(1)])])
        #expect(sender.receive(timeout: 0.1) == nil)
    }

    /// The host a request names is compared without a link-local IPv6 sender's scope.
    @Test func sameHostIgnoresTheScope() {
        #expect(OSCFeedbackServer.sameHost("fe80::1", "fe80::1%lo0"))
        #expect(OSCFeedbackServer.sameHost("localhost", "127.0.0.1"))
        #expect(!OSCFeedbackServer.sameHost("10.0.0.5", "10.0.0.6"))
    }

    /// A missing or broken field never drops the others: the role passwords survive a typo in `oscFeedback`.
    @Test func settingsDecodeFieldByField() throws {
        let record = #"{"salt": "AAAA", "hash": "AAAA", "iterations": 1000}"#
        var json =
            #"{"passwords": {"programmer": \#(record)}, "oscFeedback": {"host": "10.0.0.5", "port": 9000, "prefix": "/fanous/cue"}}"#
        var settings = try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8))
        #expect(settings.oscFeedback == OSCFeedbackTarget(host: "10.0.0.5", port: 9000, prefix: "/fanous/cue"))
        #expect(settings.passwords["programmer"]?.iterations == 1000 && settings.problems.isEmpty)

        json =
            #"{"passwords": {"programmer": \#(record)}, "oscFeedback": {"host": "10.0.0.5", "port": "nine thousand"}}"#
        settings = try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8))
        #expect(settings.passwords["programmer"]?.iterations == 1000)
        #expect(settings.oscFeedback == nil && settings.problems.count == 1)

        json = #"{"oscFeedback": {"host": "10.0.0.5", "port": 9000}}"#
        settings = try JSONDecoder().decode(MachineSettings.self, from: Data(json.utf8))
        #expect(settings.passwords.isEmpty && settings.oscFeedback?.port == 9000 && settings.problems.isEmpty)

        // what is written back carries no problems list
        let written = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
        #expect(!written.contains("problems"))
    }
}
