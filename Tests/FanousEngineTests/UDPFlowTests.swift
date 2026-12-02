// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Network
import Synchronization
import Testing

@testable import FanousEngine

/// B268: the UDP receivers keep one `NWConnection`, and one descriptor, per source address and port. Silent flows are
/// cancelled and their number is capped, so senders that come and go cannot use up the process's open-file limit.
/// Descriptors are counted from the kernel: the UDP sockets of this process bound to the receiver's port (its listener's
/// and one per live flow), which other tests running at the same time do not hold (a TCP socket of theirs can have the
/// same number: it is not counted, B560). The idle time passes without waiting for it (B378): a test sets the flows'
/// last datagram back and runs the sweep, as the timer would after that time; `theSweepTimerRunsOnItsOwn` covers the
/// timer itself.
@Suite(.serialized) struct UDPFlowTests {
    final class Seen: Sendable { let list = Mutex<[Double]>([]) }

    /// UDP sockets of this process whose local port is `port`. TCP has a port space of its own: another test's TCP
    /// socket can hold the number the kernel gave the receiver's UDP listener; counted, it ends a test with "-1 flow
    /// sockets left" once it closes (B560: once in a full run).
    static func sockets(on port: UInt16) -> Int {
        let pid = getpid()
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)) / stride + 64)
        let used = Int(proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, Int32(fds.count * stride))) / stride
        return fds.prefix(used).filter { fd in
            guard fd.proc_fdtype == PROX_FDTYPE_SOCKET else { return false }
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size)) > 0 else { return false }
            return info.psi.soi_type == SOCK_DGRAM && UInt16(bigEndian: UInt16(truncatingIfNeeded: info.psi.soi_proto.pri_in.insi_lport)) == port
        }.count
    }

    /// A TCP socket with the number of a UDP one is not counted (B560): the kernel picks TCP and UDP ports apart, so in
    /// a full run they meet (on the development Mac 500 sockets of each, bound to port 0 in one process, had 19 numbers
    /// in common).
    @Test func aTCPSocketWithTheSameNumberIsNotCounted() {
        // a number free for UDP is free for TCP too, unless another socket on this Mac holds it there by chance
        for _ in 0..<20 {
            let udp = socket(AF_INET, SOCK_DGRAM, 0)
            let tcp = socket(AF_INET, SOCK_STREAM, 0)
            defer {
                close(udp)
                close(tcp)
            }
            guard withSockaddr(host: "127.0.0.1", { bind(udp, $0, $1) }) == 0, let port = UDPSend.localPort(udp),
                withSockaddr(port: port, host: "127.0.0.1", { bind(tcp, $0, $1) }) == 0
            else { continue }
            #expect(Self.sockets(on: port) == 1)
            return
        }
        Issue.record("no number free for both UDP and TCP in 20 tries")
    }

    /// An OSC receiver on a kernel-picked port that records every `cue/goto` in arrival order, with the flow rules
    /// given; returns it with its store, its port and the listener's own socket count.
    static func osc(floor: Double = UDPFlows.floor, cap: Int = UDPFlows.cap) async throws -> (OSCReceiver, DMXStore, UInt16, Int, Seen) {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let seen = Seen()
        store.onCommand = { if case .cueGoto(let n) = $0 { seen.list.withLock { $0.append(n) } } }
        let receiver = OSCReceiver(store: store, logger: testLogger, port: 0)
        receiver.flows.floor = UInt64(floor * 1e9)
        receiver.flows.cap = cap
        try receiver.start()
        let port = try await listeningPort { receiver.boundUDPPort }
        let listener = sockets(on: port)
        // listening once a goto 0 arrives; its flows (one per try) go with the others
        #expect(await waitUntil(every: .milliseconds(50)) {
            sendUDP(OSCMessage("/fanous/cue/goto", [.float32(0)]).encoded(), to: port)
            return seen.list.withLock { $0.contains(0) }
        })
        return (receiver, store, port, listener, seen)
    }

    static func goto(_ n: Int) -> [UInt8] { OSCMessage("/fanous/cue/goto", [.float32(Float(n))]).encoded() }

    /// Every flow's last datagram `nanoseconds` earlier (never before boot). On the flows' queue.
    static func setBack(_ flows: UDPFlows, by nanoseconds: UInt64) {
        for flow in flows.flows { flow.lastSeen = flow.lastSeen > nanoseconds ? flow.lastSeen - nanoseconds : 0 }
    }

    /// The idle time passes for every flow and the sweep runs, as its timer would then.
    static func idleTimePasses(_ flows: UDPFlows, on queue: DispatchQueue) {
        queue.sync {
            setBack(flows, by: flows.idle + 1)
            flows.sweep()
        }
    }

    /// 200 senders that each send one datagram from a port of their own (an OSC app that rebinds its socket): no flow
    /// and no descriptor of theirs is left once they have been silent for the idle time.
    @Test func silentOSCFlowsAreReleased() async throws {
        let (receiver, store, port, listener, seen) = try await Self.osc()
        defer { receiver.stop() }
        for n in 1...200 { sendUDP(Self.goto(n), to: port) }
        #expect(await waitUntil { seen.list.withLock { Set($0).isSuperset(of: (1...200).map(Double.init)) } })
        #expect(
            await waitUntil {
                Self.idleTimePasses(receiver.flows, on: store.queue)
                return Self.sockets(on: port) == listener
            }, "\(Self.sockets(on: port) - listener) flow sockets left")
    }

    /// A burst of 300 new source ports against a cap of 16 loses nothing: every sender has just delivered (inside the
    /// floor), so none may go and the table runs over the cap. Measured before the floor (cap 16, 5 runs): 274 to 290
    /// flows adopted, every one of them read, 280 to 287 datagrams arrived (as many as flows), so the datagrams that
    /// came out of a flow not their own were lost when that flow had gone for the cap; without a cap all 300 arrived.
    @Test func aBurstOfNewPortsLosesNothing() async throws {
        let (receiver, store, port, _, seen) = try await Self.osc(cap: 16)
        defer { receiver.stop() }
        seen.list.withLock { $0 = [] }
        for n in 1...300 { sendUDP(Self.goto(n), to: port) }
        let all = Set((1...300).map(Double.init))
        #expect(await waitUntil { seen.list.withLock { all.isSubset(of: $0) } }, "\(seen.list.withLock { all.intersection($0).count }) of 300 read")
        #expect(store.queue.sync { receiver.flows.flows.count } > 16)
    }

    /// The cap's rule on the table itself (unstarted connections, times set back): over the cap the flow silent longest
    /// goes, only among flows silent for at least the floor; with none left the table runs over; a pinned flow stays.
    @Test func capDropsTheFlowSilentLongestOutsideTheFloor() {
        let queue = DispatchQueue(label: "test.flows")
        let flows = UDPFlows(queue: queue, logger: testLogger, name: "test")
        flows.cap = 3
        defer { flows.stop() }
        queue.sync {
            let pinned = Self.flow(1, in: flows, pinned: true, silent: 100)
            let a = Self.flow(2, in: flows, silent: 10)
            let b = Self.flow(3, in: flows, silent: 20)
            #expect(flows.flows.count == 3)
            let c = Self.flow(4, in: flows)  // over the cap: b goes (silent longest; the pinned one never)
            #expect(flows.flows.map(ObjectIdentifier.init) == [pinned, a, c].map(ObjectIdentifier.init))
            let d = Self.flow(5, in: flows)  // then a
            #expect(flows.flows.map(ObjectIdentifier.init) == [pinned, c, d].map(ObjectIdentifier.init))
            _ = b
            let e = Self.flow(6, in: flows)  // c, d and e inside the floor: nothing may go, the table runs over
            #expect(flows.flows.map(ObjectIdentifier.init) == [pinned, c, d, e].map(ObjectIdentifier.init))
        }
    }

    /// A flow on an unstarted connection that has delivered a datagram, silent for `seconds` (the clock is uptime
    /// without sleep: a time before boot becomes 0, never an underflow). On the table's queue.
    static func flow(_ port: UInt16, in flows: UDPFlows, pinned: Bool = false, silent seconds: UInt64 = 0, read: Bool = true) -> UDPFlows.Flow {
        let flow = flows.adopt(NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp), pinned: pinned)
        if read { flows.touch(flow) }
        let back = seconds * 1_000_000_000
        flow.lastSeen = flow.lastSeen > back ? flow.lastSeen - back : 0
        return flow
    }

    /// The ceiling: over the cap with every flow inside the floor the table runs over, but above `ceiling` the flow
    /// silent longest goes at once, inside the floor and unread too (a flood); a pinned one never.
    @Test func ceilingDropsTheOldestEvenInsideTheFloor() {
        let queue = DispatchQueue(label: "test.flows")
        let flows = UDPFlows(queue: queue, logger: testLogger, name: "test")
        flows.cap = 2
        flows.ceiling = 4
        defer { flows.stop() }
        queue.sync {
            let pinned = Self.flow(1, in: flows, pinned: true, silent: 100)
            let x = Self.flow(2, in: flows, silent: 2)
            let y = Self.flow(3, in: flows, silent: 1)
            let z = Self.flow(4, in: flows)
            #expect(flows.flows.count == 4)  // over the cap of 2, nobody outside the floor
            let w = Self.flow(5, in: flows, read: false)  // a fifth, not even read yet: x goes, inside the floor
            #expect(flows.flows.map(ObjectIdentifier.init) == [pinned, y, z, w].map(ObjectIdentifier.init))
            _ = x
            let v = Self.flow(6, in: flows, read: false)  // then y
            #expect(flows.flows.map(ObjectIdentifier.init) == [pinned, z, w, v].map(ObjectIdentifier.init))
        }
    }

    /// A console on one socket keeps its flow while others are swept around it: it sends one datagram, 50 senders send
    /// one each and fall silent, then the console sends 299 more. Time passes in two steps, all but a second of the idle
    /// time after its 100th datagram and two seconds after its 199th has been read, with a sweep: the 50 are swept in
    /// the middle of the stream, the console, heard from in between, is not; every datagram of the console arrives in
    /// the order sent, on the flow it had at the start.
    @Test func aSenderThatKeepsSendingKeepsItsFlow() async throws {
        let (receiver, store, port, listener, seen) = try await Self.osc()
        defer { receiver.stop() }
        #expect(await waitUntil {  // the probe's flows are gone
            Self.idleTimePasses(receiver.flows, on: store.queue)
            return Self.sockets(on: port) == listener
        })
        seen.list.withLock { $0 = [] }
        let console = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(console) }
        func send(_ n: Int) {
            let bytes = Self.goto(n)
            _ = withSockaddr(port: port, host: "127.0.0.1") { sendto(console, bytes, bytes.count, 0, $0, $1) }
        }
        send(1)
        #expect(await waitUntil { seen.list.withLock { $0.contains(1) } })
        let consolePort = try #require(UDPSend.localPort(console))
        let flow = try #require(store.queue.sync {
            receiver.flows.flows.first { if case .hostPort(_, let p) = $0.connection.endpoint { p.rawValue == consolePort } else { false } }
        })
        for n in 1...50 { sendUDP(Self.goto(10_000 + n), to: port) }  // the silent ones
        #expect(await waitUntil { seen.list.withLock { $0.count { $0 > 10_000 } } == 50 })  // their flows are in the table
        let second: UInt64 = 1_000_000_000
        for n in 2...300 {
            send(n)
            if n == 100 { store.queue.sync { Self.setBack(receiver.flows, by: receiver.flows.idle - second) } }
            if n == 200 {
                #expect(await waitUntil { seen.list.withLock { $0.contains(199) } })  // heard from since the first step
                store.queue.sync {
                    Self.setBack(receiver.flows, by: 2 * second)
                    receiver.flows.sweep()
                }
            }
        }
        #expect(await waitUntil { seen.list.withLock { $0.contains(300) } })
        // the console's alone: a goto 0 of the start probe (sent every 50 ms until one arrived) may still come in
        #expect(seen.list.withLock { $0.filter { (1..<10_000).contains($0) } } == (1...300).map(Double.init))
        #expect(await waitUntil { Self.sockets(on: port) - listener == 1 }, "\(Self.sockets(on: port) - listener) flow sockets left")
        #expect(store.queue.sync { receiver.flows.flows.count == 1 && receiver.flows.flows[0] === flow }, "the console's flow was replaced")
    }

    /// `stop()` closes the listener and every flow: no socket on the port is left.
    @Test func stopClosesEveryFlow() async throws {
        let (receiver, _, port, listener, seen) = try await Self.osc()
        for n in 1...20 { sendUDP(Self.goto(n), to: port) }
        #expect(await waitUntil { seen.list.withLock { Set($0).count } >= 20 })
        #expect(Self.sockets(on: port) > listener)
        receiver.stop()
        #expect(await waitUntil { Self.sockets(on: port) == 0 }, "\(Self.sockets(on: port)) sockets left after stop")
    }

    /// Art-Net has the same flows: 100 senders of one ArtDmx frame each from ports of their own leave no flow once the
    /// idle time has passed (only the end state is asserted: flows that come after a sweep go at the next). (Not
    /// ArtPoll: the reply to a socket that is closed already ends the flow with a receive error.)
    @Test func silentArtNetFlowsAreReleased() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let receiver = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        try receiver.start()
        defer { receiver.stop() }
        let port = try await listeningPort { receiver.boundPort }
        let listener = Self.sockets(on: port)
        #expect(await waitUntil { sendUDP([ArtPoll().encoded()], to: port, reply: 0.1).replied })
        for _ in 1...100 { sendUDP(UniverseSettingsEngineTests.artnet(255), to: port) }
        #expect(await waitUntil { store.queue.sync { receiver.flows.flows.count } >= 1 })
        #expect(
            await waitUntil {
                Self.idleTimePasses(receiver.flows, on: store.queue)
                return Self.sockets(on: port) == listener
            }, "\(Self.sockets(on: port) - listener) flow sockets left")
    }

    /// The sweep's own timer, in real time with a short idle time: a flow silent for longer is cancelled without a call.
    @Test func theSweepTimerRunsOnItsOwn() async throws {
        let queue = DispatchQueue(label: "test.flows")
        let flows = UDPFlows(queue: queue, logger: testLogger, name: "test")
        flows.idle = 100_000_000  // a sweep every 25 ms
        defer { flows.stop() }
        _ = queue.sync { Self.flow(1, in: flows) }  // the first flow starts the timer
        #expect(await waitUntil { queue.sync { flows.flows.isEmpty } })
    }

    /// The Art-Net receiver keeps to its cap: 100 senders against a cap of 16 with no floor settle at 16 flows.
    @Test func artNetFlowsKeepToTheCap() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let receiver = ArtNetReceiver(store: store, logger: testLogger, nodeName: "test", port: 0)
        receiver.flows.cap = 16
        receiver.flows.floor = 0
        try receiver.start()
        defer { receiver.stop() }
        let port = try await listeningPort { receiver.boundPort }
        let listener = Self.sockets(on: port)
        #expect(await waitUntil { sendUDP([ArtPoll().encoded()], to: port, reply: 0.1).replied })
        for _ in 1...100 { sendUDP(UniverseSettingsEngineTests.artnet(255), to: port) }
        // both settle once every flow is read; the kernel count can pass 16 on its way down before the table does
        #expect(
            await waitUntil { store.queue.sync { receiver.flows.flows.count } == 16 && Self.sockets(on: port) - listener == 16 },
            "\(store.queue.sync { receiver.flows.flows.count }) flows, \(Self.sockets(on: port) - listener) flow sockets with a cap of 16")
    }

    /// The fixed feedback target sends from the port it listens on, so its own flow carries its feedback (from port
    /// 8000). That flow is kept however long the target is silent: once it is cancelled, a connection of our own to
    /// the same host:port fails with EADDRINUSE and the target would get nothing more.
    @Test func fixedTargetKeepsItsFlowWhenSilent() async throws {
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/show/mode": [.int32(0)]] }
        let client = try OSCFeedbackServerTests.Client()
        defer { client.close() }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await OSCFeedbackServerTests.start(
            store: store, fixed: OSCFeedbackTarget(host: "127.0.0.1", port: client.port)
        ) {
            box.state.withLock { $0 }
        }
        defer {
            receiver.stop()
            feedback.stop()
        }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(0)])])
        client.send(OSCMessage("/fanous/show/mode/get"), to: port)  // from now on its own flow carries its feedback
        // the answer, and the values once more: its flow replaced the connection of our own (B555)
        #expect(client.messages(count: 2) == [OSCMessage("/fanous/show/mode", [.int32(0)]), OSCMessage("/fanous/show/mode", [.int32(0)])])
        // the probe's flows go; the target's stays
        #expect(await waitUntil {
            Self.idleTimePasses(receiver.flows, on: store.queue)
            return store.queue.sync { receiver.flows.flows.count } == 1
        })
        Self.idleTimePasses(receiver.flows, on: store.queue)  // silent for more than two idle times
        Self.idleTimePasses(receiver.flows, on: store.queue)
        #expect(store.queue.sync { receiver.flows.flows.count } == 1)
        box.state.withLock { $0["/fanous/show/mode"] = [.int32(1)] }
        #expect(client.messages(for: 0.3) == [OSCMessage("/fanous/show/mode", [.int32(1)])])
    }

    /// A subscriber that listens on the port it sends from (P) and is renewed from another port of its host (Q): P's
    /// flow is pinned while the subscription lives, so feedback keeps arriving however long P is silent. Once the
    /// subscription is gone (here unsubscribed from Q; expiry takes the same path) the flow is an ordinary one again
    /// and is swept after the idle time.
    @Test func silentSubscriberKeepsItsFlowWhileSubscribed() async throws {
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/cue/current": [.float32(1)]] }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await OSCFeedbackServerTests.start(store: store) { box.state.withLock { $0 } }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let p = try OSCFeedbackServerTests.Client()
        defer { p.close() }
        let q = try OSCFeedbackServerTests.Client()
        defer { q.close() }
        let cookie = try OSCFeedbackServerTests.subscribe(p, listener: p, prefix: "/fanous/cue", to: port)
        p.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        #expect(p.messages(for: 0.3).map(\.address) == ["/fanous/cue/current"])
        let key = OSCSubscriptions.Key(host: "127.0.0.1", port: p.port)
        #expect(await waitUntil { store.queue.sync { receiver.flows.pinnedKeys == [key] } })

        func flowOf(_ client: OSCFeedbackServerTests.Client) -> Bool {
            store.queue.sync {
                receiver.flows.flows.contains { if case .hostPort(_, let port) = $0.connection.endpoint { port.rawValue == client.port } else { false } }
            }
        }
        q.send(OSCMessage("/fanous/ping"), to: port)  // the host renews from Q
        #expect(q.messages(for: 0.3) == [OSCMessage("/fanous/pong")])
        Self.idleTimePasses(receiver.flows, on: store.queue)  // P silent for more than two idle times
        Self.idleTimePasses(receiver.flows, on: store.queue)
        #expect(flowOf(p))
        box.state.withLock { $0["/fanous/cue/current"] = [.float32(2)] }
        #expect(p.messages(for: 0.3) == [OSCMessage("/fanous/cue/current", [.float32(2)])])

        q.send(OSCMessage("/fanous/unsubscribe", [.string("127.0.0.1"), .int32(Int32(p.port))]), to: port)
        #expect(await waitUntil { store.queue.sync { receiver.flows.pinnedKeys.isEmpty } })
        Self.idleTimePasses(receiver.flows, on: store.queue)
        #expect(!flowOf(p), "the flow stayed after the subscription went")
    }

    /// Pins are bounded by the subscription table: 20 controllers ask, 16 (`OSCSubscriptions.limit`) are confirmed and
    /// pinned, the rest are refused and pin nothing. The per-host rate limit is raised: 36 requests from one host would
    /// otherwise have to be paced over seconds.
    @Test func pinsStayWithinTheSubscriptionLimit() async throws {
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await OSCFeedbackServerTests.start(store: store, hostLimit: (rate: 1000, burst: 1000)) { [:] }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let clients = try (0..<20).map { _ in try OSCFeedbackServerTests.Client() }
        defer { for c in clients { c.close() } }
        for c in clients {
            c.send(OSCMessage("/fanous/subscribe", [.string("127.0.0.1"), .int32(Int32(c.port)), .string("/fanous/cue")]), to: port)
            if let reply = c.messages(for: 0, first: 1).first, reply.address == "/fanous/subscribe/confirm", case .string(let cookie)? = reply.arguments.first {
                c.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
            }
        }
        #expect(await waitUntil { store.queue.sync { receiver.flows.pinnedKeys.count } == OSCSubscriptions.limit })
        #expect(store.queue.sync { receiver.flows.pinnedKeys.count } == OSCSubscriptions.limit)
    }

    /// The rebind in `adopt`: a subscriber confirmed for port P from another port Q (P has never sent) is reached on a
    /// connection of the server's own; once P sends anything, its new inbound flow becomes the reply path, so feedback
    /// then comes from the OSC port itself. The switch sends its values once more (B555): the value current at that tick
    /// may come before the change.
    @Test func aConfirmedSubscribersNewFlowBecomesItsReplyPath() async throws {
        let box = OSCFeedbackServerTests.StateBox()
        box.state.withLock { $0 = ["/fanous/cue/current": [.float32(1)]] }
        let store = DMXStore(patch: .standard(layers: 1, outputs: 1), logger: testLogger)
        let (receiver, feedback, port) = try await OSCFeedbackServerTests.start(store: store) { box.state.withLock { $0 } }
        defer {
            receiver.stop()
            feedback.stop()
        }
        let p = try OSCFeedbackServerTests.Client()
        defer { p.close() }
        let q = try OSCFeedbackServerTests.Client()
        defer { q.close() }
        /// The next datagram at P and the port it came from.
        func next() -> (OSCPacket, UInt16)? {
            setReceiveTimeout(p.fd, 5)
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var from = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = withUnsafeMutablePointer(to: &from) { f in
                f.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(p.fd, &buffer, buffer.count, 0, $0, &length) }
            }
            guard n > 0, let packet = try? OSCPacket.parse(Array(buffer[0..<n])) else { return nil }
            return (packet, UInt16(bigEndian: from.sin_port))
        }
        // Q subscribes for P: the cookie goes to P, the ack comes from Q (the same host)
        let cookie = try OSCFeedbackServerTests.subscribe(q, listener: p, prefix: "/fanous/cue", to: port)
        q.send(OSCMessage("/fanous/subscribe/ack", [.string(cookie)]), to: port)
        let sync = try #require(next())
        #expect(OSCFeedbackServerTests.Client.flatten(sync.0).map(\.address) == ["/fanous/cue/current"])
        #expect(sync.1 != port)  // the server's own connection

        p.send(OSCMessage("/fanous/nothing"), to: port)  // P's first datagram: a new flow of a confirmed key
        #expect(await waitUntil {
            store.queue.sync { receiver.flows.flows.contains { if case .hostPort(_, let x) = $0.connection.endpoint { x.rawValue == p.port } else { false } } }
        })
        // the bind was queued on the feedback queue before the flow was in the table: every tick after this sees it
        box.state.withLock { $0["/fanous/cue/current"] = [.float32(2)] }
        let one = OSCMessage("/fanous/cue/current", [.float32(1)])
        let two = OSCMessage("/fanous/cue/current", [.float32(2)])
        var change: [(OSCMessage, UInt16)] = []
        while !change.contains(where: { entry in entry.0 == two }), let datagram = next() {
            change += OSCFeedbackServerTests.Client.flatten(datagram.0).map { message in (message, datagram.1) }
        }
        #expect(change.map(\.0) == [two] || change.map(\.0) == [one, two], "\(change.map(\.0))")
        #expect(change.allSatisfy { entry in entry.1 == port }, "feedback came from \(change.map(\.1)), not from the OSC port \(port)")
    }
}
