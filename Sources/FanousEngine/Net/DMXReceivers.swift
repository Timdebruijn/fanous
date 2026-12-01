// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Network
import Synchronization

/// Art-Net 4 on UDP 6454: ArtDmx into the store, ArtPoll and ArtAddress answered with ArtPollReply (unicast to the
/// sender); of ArtAddress only AcCancelMerge acts (B306).
public final class ArtNetReceiver: @unchecked Sendable {
    private let store: DMXStore
    private let logger: Logger
    private let nodeName: String
    private let port: UInt16
    let flows: UDPFlows
    /// Made again when it fails (B272); its flows go with the failed one.
    private(set) var listener: RecoveringListener!

    public init(store: DMXStore, logger: Logger, nodeName: String, port: UInt16 = ArtNet.port) {
        self.store = store
        self.logger = logger
        self.nodeName = nodeName
        self.port = port
        flows = UDPFlows(queue: store.queue, logger: logger, name: "Art-Net")
        listener = RecoveringListener(name: "Art-Net listener", queue: store.queue, logger: logger) { [weak self] in
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                connection.start(queue: store.queue)
                receive(on: flows.adopt(connection), from: Self.host(of: connection.endpoint))
            }
            return listener
        } onState: { [logger, port, flows] state, listener, level in
            if case .ready = state { logger.log(level: level, "Art-Net listening", metadata: ["port": "\(listener.port?.rawValue ?? port)"]) }
            if case .failed = state { flows.stop() }
        }
    }

    /// The port listened on, once the listener is ready (nil or 0 before). Differs from the one given only for port 0
    /// (tests only: the kernel picks one).
    public var boundPort: UInt16? { listener.listener?.port?.rawValue }

    /// Why the listener is down (a program that holds UDP 6454 exclusively, B167; a network gone, B272), for readiness;
    /// nil while it listens.
    public var failure: String? { listener.failure }

    public func start() throws { try listener.start() }

    public func stop() {
        listener.stop()
        flows.stop()
    }

    /// `source`: the flow's sender as text, made once per flow (B307: per packet before).
    private func receive(on flow: UDPFlows.Flow, from source: String) {
        let connection = flow.connection
        connection.receiveMessage { [self] data, _, _, error in
            flows.touch(flow)
            if let data, let packet = try? ArtNet.parse(Array(data)) {
                switch packet {
                case .dmx(let dmx): store.receive(artnet: dmx, from: source)
                case .poll: reply(to: connection, from: source)
                case .address(let address):
                    // a node answers ArtAddress with an ArtPollReply (Art-Net 4); only AcCancelMerge acts (B306)
                    reply(to: connection, from: source)
                    if address.command == ArtAddress.cancelMerge { store.cancelMerge(from: source) }
                case .timeCode: break  // the Art-Net timecode source (docs/timecode-out.md §4) reads it; nothing yet
                }
            }
            if error != nil { return flows.release(flow) }
            receive(on: flow, from: source)
        }
    }

    /// One `getifaddrs` walk per ArtPoll, as before B166 (a desk polls every 2.5–3 s); `source` is the poller's address.
    private func reply(to connection: NWConnection, from source: String) {
        let (ip, mac) = Self.replyAddress(for: source, in: store.interfaceList())
        let replies = ArtPollReply.replies(
            universes: store.universes, ipAddress: ip, shortName: nodeName, longName: "\(Attribution.projectName) Media Server",
            nodeReport: "#0001 [0000] \(Attribution.projectName) \(FanousVersion.string)", merge: store.artnetMerge)
        for var reply in replies {
            reply.mac = mac
            connection.send(content: Data(reply.encoded()), completion: .idempotent)
        }
    }

    /// The IP and MAC an ArtPollReply names (B166): the interface whose subnet holds the poller, the longest mask when
    /// several do (a VPN's 10.0.0.0/8 next to a show adapter's 10.10.0.0/16; ties: the first), so a desk that unicasts to
    /// the nodes it found reaches the show adapter and not the Wi-Fi; otherwise the first non-loopback interface, as
    /// before; 127.0.0.1 without one. The MAC is zero when the interface has none.
    static func replyAddress(for source: String, in interfaces: [NetworkInterface]) -> (ip: [UInt8], mac: [UInt8]) {
        let candidates = interfaces.filter { !$0.loopback }
        var match: NetworkInterface?
        var longest: UInt32 = 0
        for candidate in candidates {
            guard let subnet = IPv4Subnet(address: candidate.address, netmask: candidate.netmask), subnet.contains(source),
                match == nil || subnet.mask > longest  // a contiguous mask: the larger one is the longer prefix
            else { continue }
            (match, longest) = (candidate, subnet.mask)
        }
        match = match ?? candidates.first
        guard let match, let address = IPv4Subnet.parse(match.address) else { return ([127, 0, 0, 1], [0, 0, 0, 0, 0, 0]) }
        return (withUnsafeBytes(of: address.bigEndian) { Array($0) }, match.mac ?? [0, 0, 0, 0, 0, 0])
    }

    static func host(of endpoint: NWEndpoint) -> String {
        if case .hostPort(let host, _) = endpoint { return "\(host)".split(separator: "%").first.map(String.init) ?? "\(host)" }
        return "\(endpoint)"
    }
}

/// sACN on UDP 5568: one BSD socket bound on every interface (unicast always works) that joins each universe's
/// multicast group on the interface the universe asks for ("any": every up, multicast, non-loopback interface). It
/// replaces `NWConnectionGroup`s, which cannot share the port per interface (the second fails with EADDRINUSE).
/// Changing a universe adds or drops only its own memberships; the socket is never rebound. Memberships are re-asserted
/// on every path change and every 5 s, so an adapter that is replugged (the kernel drops its memberships) or comes up
/// later is joined again (B28). SO_REUSEPORT lets another receiver (sACNView, a second Fanous) bind the port too: both
/// get multicast, but unicast goes to only one of them, the later one. A program that holds the port exclusively fails
/// the bind: the receiver keeps why (`failure`, readiness) and binds again after 1, 2, 4, then every 5 s, as
/// `RecoveringListener` does for the `NWListener`s (B355).
public final class SACNReceiver: @unchecked Sendable {
    private let store: DMXStore
    private let logger: Logger
    private let port: UInt16
    private struct Membership: Hashable {
        var universe: Int
        /// in_addr of the interface, network order.
        var interface: UInt32
    }
    /// Touched on the DMX queue.
    private var fd: Int32 = -1
    private var reader: DispatchSourceRead?
    private var timer: DispatchSourceTimer?
    private var wanted: [String: [Int]] = [:]
    private var joined: Set<Membership> = []
    /// Interfaces with universes but without their memberships (not present, or the join failed).
    private var failed: [String: [Int]] = [:]
    /// Universe 1 joined only because no universe asks for sACN: not worth a readiness warning.
    private var placeholder = false
    /// `read`'s buffers and each sender's address as text, reused from packet to packet (B307); DMX queue only. A flood
    /// of new source addresses empties the table at `sendersKept`.
    private var buffer = [UInt8](repeating: 0, count: 1500)
    private var control = [UInt8](repeating: 0, count: 64)  // the receive time's control message (B311)
    private var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    private var senders: [in_addr_t: String] = [:]
    static let sendersKept = 64
    private let monitor = NWPathMonitor()
    static let reassertInterval: TimeInterval = 5
    /// Seconds before bind attempt n (from 0), as `RecoveringListener.backoff`: 1, 2, 4, then every 5 s. Tests set it
    /// before `start`.
    var backoff = (first: 1.0, max: 5.0)
    private let problem = Mutex<String?>(nil)
    /// DMX queue only.
    private var attempts = 0
    private var retry: DispatchWorkItem?
    private var stopped = false

    public init(store: DMXStore, logger: Logger, port: UInt16 = SACN.port) {
        self.store = store
        self.logger = logger
        self.port = port
    }

    /// Binds the port (shared with other receivers, SO_REUSEPORT) and joins `groups` (interface → universes); returns
    /// the port bound, which differs only for port 0 (tests only: the kernel picks one), or nil when the bind failed
    /// and is tried again (`failure`).
    @discardableResult
    public func start(groups: [String: [Int]]) -> UInt16? {
        let timer = DispatchSource.makeTimerSource(queue: store.queue)
        timer.schedule(deadline: .now() + Self.reassertInterval, repeating: Self.reassertInterval)
        timer.setEventHandler { [weak self] in self?.apply() }
        timer.resume()
        monitor.pathUpdateHandler = { [weak self] _ in self?.apply() }
        monitor.start(queue: store.queue)
        return store.queue.sync {
            self.timer = timer
            want(groups)
            return open()
        }
    }

    /// Why the port is not bound ("…, trying again"), for readiness; nil while it is.
    public var failure: String? { problem.withLock { $0 } }

    /// On the DMX queue: binds the port and reads it, or keeps why it failed and tries again after the backoff. One log
    /// line per change of outcome, not one per attempt.
    private func open() -> UInt16? {
        retry = nil
        guard !stopped else { return nil }
        let fd: Int32
        do {
            // 32 universes at 44 Hz while the DMX queue is busy for a moment: 4 MB holds several seconds of packets
            fd = try UDPSend.bound(port: port, address: INADDR_ANY, receiveBuffer: 4 << 20)
        } catch {
            let reason = (error as? POSIXError).map { String(cString: strerror($0.code.rawValue)) } ?? "\(error)"
            let text = "\(reason), trying again"
            if problem.withLock({ $0 }) != text {
                logger.error("sACN port not bound: \(reason); trying again", metadata: ["port": "\(port)", "error": "\(reason)", "retry": "\(String(format: "every %g s at most", backoff.max))"])
            }
            problem.withLock { $0 = text }
            let item = DispatchWorkItem { [weak self] in _ = self?.open() }
            retry = item
            store.queue.asyncAfter(deadline: .now() + min(backoff.first * pow(2, Double(attempts)), backoff.max), execute: item)
            attempts = min(attempts + 1, 30)
            return nil
        }
        attempts = 0
        let wasFailing = problem.withLock { problem in defer { problem = nil }; return problem != nil }
        var on: Int32 = 1  // each datagram carries the mach time the kernel queued it at (B311, as sync does since B317)
        setsockopt(fd, SOL_SOCKET, SO_TIMESTAMP_MONOTONIC, &on, socklen_t(MemoryLayout<Int32>.size))
        let reader = DispatchSource.makeReadSource(fileDescriptor: fd, queue: store.queue)
        reader.setEventHandler { [weak self] in self?.read() }
        reader.setCancelHandler { close(fd) }
        self.fd = fd
        self.reader = reader
        reader.resume()
        let port = UDPSend.localPort(fd) ?? port
        // a warning when it ends "sACN port not bound": show mode logs the end of every problem it logged (B42)
        logger.log(level: wasFailing ? .warning : .info, "sACN listening", metadata: ["port": "\(port)"])
        joined = []  // a new socket has no memberships
        apply()
        return port
    }

    /// Patch or universe settings changed. Without sACN universes, universe 1 is joined on any interface (as before B28).
    public func update(groups: [String: [Int]]) {
        store.queue.async { [self] in
            want(groups)
            apply()
        }
    }

    private func want(_ groups: [String: [Int]]) {
        placeholder = groups.isEmpty
        wanted = placeholder ? [UniverseSettings.anyInterface: [1]] : groups
    }

    /// Interfaces whose universes are not joined, for readiness: a named interface, "any" (no multicast interface at
    /// all), or "any via en5" (the join failed on that interface, e.g. EADDRNOTAVAIL on an isolated LAN).
    public func unjoined() -> [String: [Int]] { store.queue.sync { placeholder ? [:] : failed } }

    /// A path update or the periodic re-assert (tests).
    func pathUpdated() { store.queue.sync { apply() } }

    /// Drops every membership behind the receiver's back, as the kernel does when an adapter goes away, and returns
    /// whether the kernel then holds none of them, asked in the same block: the path monitor's first update comes at a
    /// moment of its own and re-joins, so a separate `isMember` after this may already see them back (B369) (tests).
    func dropMembershipsBehindItsBack() -> Bool {
        store.queue.sync {
            for m in joined { _ = setMembership(m, IP_DROP_MEMBERSHIP) }
            return !joined.contains { member($0) }
        }
    }

    /// Whether the socket is a member of `universe`'s group on `interface` (an IPv4 address, "0.0.0.0" = default) (tests).
    func isMember(_ universe: Int, on interface: String) -> Bool {
        store.queue.sync { member(Membership(universe: universe, interface: inet_addr(interface))) }
    }

    /// Asked of the kernel: adding a membership it already has fails with EADDRINUSE. DMX queue (tests).
    private func member(_ m: Membership) -> Bool {
        let error = setMembership(m, IP_ADD_MEMBERSHIP)
        if error == 0 { _ = setMembership(m, IP_DROP_MEMBERSHIP) }
        return error == EADDRINUSE
    }

    private func setMembership(_ m: Membership, _ option: Int32) -> Int32 {
        var request = ip_mreq()
        request.imr_multiaddr.s_addr = inet_addr(SACN.multicastAddress(universe: m.universe))
        request.imr_interface.s_addr = m.interface
        return setsockopt(fd, IPPROTO_IP, option, &request, socklen_t(MemoryLayout<ip_mreq>.size)) == 0 ? 0 : errno
    }

    /// On the DMX queue: drop memberships nobody wants, then (re)add every wanted one. Adding is idempotent
    /// (EADDRINUSE = already a member), so re-asserting also restores memberships the kernel dropped, and one a drop
    /// removed while another interface spec ("any" and an interface name) still needs it.
    private func apply() {
        guard fd >= 0 else { return }
        let interfaces = store.interfaceList()
        var desired: Set<Membership> = []
        var failed: [String: [Int]] = [:]
        for (interface, universes) in wanted {
            // "any": every up, multicast, non-loopback interface (a console on a NIC without a gateway must work)
            let targets: [(label: String, address: String)]
            if interface == UniverseSettings.anyInterface {
                targets = interfaces.filter(\.multicast).map { ("\(interface) via \($0.name)", $0.address) }
            } else {
                let match = interfaces.first { $0.address == interface } ?? interfaces.first { $0.name == interface }
                targets = match.map { [(interface, $0.address)] } ?? []
            }
            if targets.isEmpty { failed[interface] = universes }
            for target in targets {
                for universe in universes {
                    let m = Membership(universe: universe, interface: inet_addr(target.address))
                    let error = setMembership(m, IP_ADD_MEMBERSHIP)
                    // EADDRINUSE: already a member (a second address of the interface, or another spec wants it too)
                    if error == 0 || error == EADDRINUSE {
                        desired.insert(m)
                    } else {
                        failed[target.label, default: []].append(universe)
                    }
                }
            }
        }
        for m in joined.subtracting(desired) { _ = setMembership(m, IP_DROP_MEMBERSHIP) }
        if !joined.subtracting(desired).isEmpty {
            for m in desired { _ = setMembership(m, IP_ADD_MEMBERSHIP) }
        }
        if failed != self.failed || desired != joined {
            if !failed.isEmpty { logger.warning("sACN multicast not joined; retrying", metadata: ["interfaces": "\(failed)"]) }
            // a warning when it follows "not joined" (B42)
            if desired != joined { logger.log(level: self.failed.isEmpty ? .info : .warning, "sACN multicast joined", metadata: ["groups": "\(wanted)"]) }
        }
        self.failed = failed
        joined = desired
    }

    /// At most `drainLimit` packets per read event, so a flood cannot hold the DMX queue (the source fires again).
    static let drainLimit = 256

    private func read() {
        var sender = sockaddr_in()
        for _ in 0..<Self.drainLimit {
            var stamp: UInt64 = 0
            let count = UDPSend.receive(fd, into: &buffer, control: &control, stamp: &stamp, sender: &sender)
            guard count > 0 else { return }  // EAGAIN: drained
            guard case .data(let packet)? = try? SACN.parse(Array(buffer[0..<count])) else { continue }
            let from: String
            if let known = senders[sender.sin_addr.s_addr] {
                from = known
            } else {
                from = inet_ntop(AF_INET, &sender.sin_addr, &host, socklen_t(INET_ADDRSTRLEN)) != nil ? String(decoding: host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : ""
                if senders.count >= Self.sendersKept { senders.removeAll(keepingCapacity: true) }
                senders[sender.sin_addr.s_addr] = from
            }
            // the kernel's time, where dmxToPhoton starts (B311): the wait for the DMX queue counts
            store.receive(sacn: packet, from: from, receivedAt: stamp > 0 ? Double(stamp) / PacedThread.ticksPerSecond : nil)
        }
    }

    public func stop() {
        monitor.cancel()
        store.queue.async { [self] in
            stopped = true
            retry?.cancel()
            timer?.cancel()
            reader?.cancel()  // closes the socket, which drops its memberships
            fd = -1
        }
    }
}

/// OSC on UDP and TCP (SLIP). Commands go to the store, which hands cue/show commands to the engine (`onCommand`).
public final class OSCReceiver: @unchecked Sendable {
    private let store: DMXStore
    private let logger: Logger
    private let port: UInt16
    /// B36: `get`, `subscribe`, `unsubscribe` and `ping`; nil ignores them.
    private let feedback: OSCFeedbackServer?
    let flows: UDPFlows

    /// OSC in; 8001 next to it is reserved for OSC out (DESIGN.md OPEN-24).
    public static let defaultPort: UInt16 = 8000

    public init(store: DMXStore, logger: Logger, port: UInt16 = defaultPort, feedback: OSCFeedbackServer? = nil) {
        self.store = store
        self.logger = logger
        self.port = port
        self.feedback = feedback
        flows = UDPFlows(queue: store.queue, logger: logger, name: "OSC")
        // a live subscription keeps its flow: a hop to the DMX queue per change of the subscriber set (subscribe, ack,
        // unsubscribe, expiry), never per datagram
        feedback?.onPins = { [flows, queue = store.queue] keys in queue.async { flows.pinnedKeys = keys } }
        udp = RecoveringListener(name: "OSC UDP", queue: store.queue, logger: logger) { [weak self, feedback, store] in
            let parameters = NWParameters.udp
            parameters.allowLocalEndpointReuse = true
            let udp = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            udp.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                connection.start(queue: store.queue)
                let source = Self.source(connection) { connection.send(content: Data($0), completion: .idempotent) }
                // the fixed feedback target's own flow carries its feedback: kept however long it is silent (B268); a
                // cancelled flow is no longer a subscriber's reply path
                let fixed = feedback?.adopt(source) ?? false
                let flow = flows.adopt(connection, pinned: fixed, key: .init(host: source.host, port: source.port)) { [feedback] in
                    feedback?.release(source)
                }
                receiveDatagrams(on: flow, from: source)
            }
            return udp
        } onState: { [logger, port, flows] state, udp, level in
            if case .ready = state { logger.log(level: level, "OSC listening", metadata: ["udp": "\(udp.port?.rawValue ?? port)", "tcp": "\(port)"]) }
            // a subscriber's or the fixed target's reply path goes too: its next datagram makes a new flow (`adopt`)
            if case .failed = state { flows.stop() }
        }
        tcp = RecoveringListener(name: "OSC TCP", queue: store.queue, logger: logger) { [weak self, store] in
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let tcp = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: port)!)
            tcp.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                connection.start(queue: store.queue)
                receiveStream(
                    on: connection, decoder: SLIPDecoder(), from: Self.source(connection) { connection.send(content: Data(SLIPDecoder.encode($0)), completion: .idempotent) })
            }
            return tcp
        } onState: { [logger, port] state, tcp, level in
            if case .ready = state { logger.log(level: level, "OSC TCP listening", metadata: ["tcp": "\(tcp.port?.rawValue ?? port)"]) }
        }
    }

    /// Made again when they fail (B272). An accepted TCP connection outlives its listener; UDP flows go with theirs.
    private(set) var udp: RecoveringListener!
    private(set) var tcp: RecoveringListener!

    /// The UDP port listened on, once the listener is ready (nil or 0 before). Differs from the one given only for port 0
    /// (tests only), where the kernel picks one for UDP and another for TCP.
    public var boundUDPPort: UInt16? { udp.listener?.port?.rawValue }

    /// Why a listener is down ("UDP: …; TCP: …"), for readiness; nil while both listen.
    public var failure: String? {
        let down = [udp.failure.map { "UDP: \($0)" }, tcp.failure.map { "TCP: \($0)" }].compactMap { $0 }
        return down.isEmpty ? nil : down.joined(separator: "; ")
    }

    public func start() throws {
        try udp.start()
        try tcp.start()
    }

    public func stop() {
        stopped.store(true, ordering: .relaxed)
        store.queue.async { [self] in
            heldTimer?.cancel()
            heldTimer = nil
            heldQueue = []
        }
        udp.stop()
        tcp.stop()
        flows.stop()
    }

    private func receiveDatagrams(on flow: UDPFlows.Flow, from source: OSCSource) {
        flow.connection.receiveMessage { [self] data, _, _, error in
            flows.touch(flow)
            if let data { handle(Array(data), from: source) }
            if error != nil { return flows.release(flow) }
            receiveDatagrams(on: flow, from: source)
        }
    }

    private func receiveStream(on connection: NWConnection, decoder: SLIPDecoder, from source: OSCSource) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
            var decoder = decoder
            let dropped = decoder.dropped
            if let data { for packet in decoder.feed(Array(data)) { handle(packet, from: source) } }
            if decoder.dropped > dropped {
                logger.warning(
                    "OSC TCP packet dropped: longer than \(SLIPDecoder.maxPacketBytes) bytes",
                    metadata: ["peer": "\(connection.endpoint)", "dropped": "\(decoder.dropped)"])
            }
            if isComplete || error != nil { return connection.cancel() }
            receiveStream(on: connection, decoder: decoder, from: source)
        }
    }

    private static func source(_ connection: NWConnection, reply: @escaping @Sendable ([UInt8]) -> Void) -> OSCSource {
        // the IPv6 scope stays (fe80::…%en0): feedback connections to a link-local host need it
        guard case .hostPort(let host, let port) = connection.endpoint else {
            return OSCSource(host: "\(connection.endpoint)", port: 0, reply: reply)
        }
        return OSCSource(host: "\(host)", port: port.rawValue, reply: reply)
    }

    private func handle(_ bytes: [UInt8], from source: OSCSource) {
        guard let packet = try? OSCPacket.parse(bytes) else { return }
        dispatch(packet, from: source, latest: .now() + horizon)
    }

    /// `latest`: the packet's arrival plus `horizon`; a nested bundle is held no later than that (B312), however deep.
    private func dispatch(_ packet: OSCPacket, from source: OSCSource, latest: DispatchTime) {
        switch packet {
        case .message(let message):
            if let request = OSCFeedback.request(for: message) {
                feedback?.handle(request, from: source)
                return
            }
            guard let command = OSCAddressMap.command(for: message) else { return }
            store.apply(command, from: message)
        case .bundle(let bundle):
            // NTP timetag: seconds since 1900 in the high word, fraction in the low word; 1 = immediately
            let delay = bundle.timetag <= 1 ? 0 : (Double(bundle.timetag >> 32) - 2_208_988_800 + Double(bundle.timetag & 0xFFFF_FFFF) / 4_294_967_296) - Date().timeIntervalSince1970
            if delay > 0.001 {
                if delay <= horizon, held < heldLimit {
                    if delay > Self.noticeable { delayed(by: delay) }
                    hold(Held(due: min(.now() + delay, latest), timetag: bundle.timetag, order: heldCount, bundle: bundle, source: source, latest: latest))
                    return
                }
                runEarly(ahead: delay)
            }
            for element in bundle.elements { dispatch(element, from: source, latest: latest) }
        }
    }

    /// B312: a bundle timetag at most this many seconds ahead of the Mac's clock delays its contents; further ahead (a
    /// sender whose clock runs ahead: its GO must not wait for it) they run at once and are counted. At most `heldLimit`
    /// bundles wait at once (a flood of future bundles holds no more memory); over it they run at once too. Tests set
    /// both before the receiver starts. A held bundle runs at most `horizon` after its packet arrived, nested ones too, and
    /// none starts once `stop()` has set its flag (one already running on the DMX queue then finishes).
    var horizon: Double = 1
    var heldLimit = 256
    /// A bundle held longer than this is counted and logged (once a minute): a sender whose clock runs 0.1 to 1 s ahead
    /// delays its commands by that much, which the operator should see.
    static let noticeable: Double = 0.1
    /// A bundle waiting for its time, its order (timetag, then arrival) and when it is due.
    private struct Held {
        var due: DispatchTime
        var timetag: UInt64
        var order: UInt64
        var bundle: OSCBundle
        var source: OSCSource
        var latest: DispatchTime
    }
    /// DMX queue only: the held bundles in (timetag, arrival) order, and one timer for the next one due (B312). One
    /// `asyncAfter` per bundle ran bundles whose deadlines were microseconds apart out of order (15 of 20 test runs):
    /// Dispatch does not order timers that close; and ordering by due alone did not keep equal timetags in order.
    private var heldQueue: [Held] = []
    private var heldCount: UInt64 = 0
    private var heldTimer: DispatchSourceTimer?
    /// DMX queue only: bundles waiting for their time, those run early, and those held longer than `noticeable`, since
    /// the receiver was made.
    var held: Int { heldQueue.count }
    private let stopped = Atomic(false)
    private(set) var ranEarly = 0
    private(set) var delayedLong = 0
    private var lastEarlyWarning: UInt64 = 0
    private var lastDelayWarning: UInt64 = 0

    private func hold(_ bundle: Held) {
        heldCount &+= 1
        let at = heldQueue.firstIndex { ($0.timetag, $0.order) > (bundle.timetag, bundle.order) } ?? heldQueue.endIndex
        heldQueue.insert(bundle, at: at)
        armHeldTimer()
    }

    /// The timer for the first held bundle in order. Bundles run strictly in (timetag, arrival) order: a bundle due
    /// earlier than one before it (equal timetags give dues a few microseconds apart either way, as the wall clock is
    /// read per bundle; a nested bundle's due is capped by its packet's horizon) waits for it.
    private func armHeldTimer() {
        guard let next = heldQueue.first?.due else { return }
        if heldTimer == nil {
            let timer = DispatchSource.makeTimerSource(queue: store.queue)
            timer.setEventHandler { [weak self] in self?.runHeld() }
            timer.resume()
            heldTimer = timer
        }
        heldTimer?.schedule(deadline: next, leeway: .never)
    }

    /// Runs the held bundles from the first in order while they are due; none once `stop()` has set its flag (one
    /// already running on the DMX queue then finishes).
    private func runHeld() {
        let now = DispatchTime.now()
        let count = heldQueue.prefix { $0.due <= now }.count
        let due = Array(heldQueue.prefix(count))
        heldQueue.removeFirst(count)
        if !stopped.load(ordering: .relaxed) {
            for held in due { for element in held.bundle.elements { dispatch(element, from: held.source, latest: held.latest) } }
        }
        armHeldTimer()
    }

    private func delayed(by delay: Double) {
        delayedLong += 1
        let now = DispatchTime.now().uptimeNanoseconds
        guard lastDelayWarning == 0 || now - lastDelayWarning > 60_000_000_000 else { return }
        lastDelayWarning = now
        logger.warning(
            "OSC bundle delayed by its timetag: the sender's clock may run ahead", metadata: [
                "delay": "\(String(format: "%.3f", delay)) s", "total": "\(delayedLong)",
            ])
    }

    private func runEarly(ahead: Double) {
        ranEarly += 1
        let now = DispatchTime.now().uptimeNanoseconds
        guard lastEarlyWarning == 0 || now - lastEarlyWarning > 60_000_000_000 else { return }
        lastEarlyWarning = now
        logger.warning(
            "OSC bundle timetag ignored: run at once", metadata: [
                "ahead": "\(String(format: "%.3f", ahead)) s", "horizon": "\(horizon) s", "waiting": "\(held)", "limit": "\(heldLimit)", "total": "\(ranEarly)",
            ])
    }
}

/// The inbound UDP flows of one `NWListener` (B268): it gives every source address and port an `NWConnection`, and a
/// descriptor, that stays until it is cancelled, so senders that come and go (an OSC app that rebinds its socket, a
/// flood of source ports) would use up the process's open-file limit. A flow silent for `idle` seconds is cancelled
/// (its sender's next datagram makes a new one). Above `cap` live flows the one silent longest goes, among those that
/// have delivered a datagram and been silent for at least `floor`; when none qualifies the table runs over the cap, up
/// to `ceiling`, above which the one silent longest goes at once.
/// A pinned flow (the fixed OSC feedback target's, or one whose key is in `pinnedKeys`: a live OSC subscription) is
/// never cancelled. DMX queue only: a datagram costs a store of the time into its flow, no lookup,
/// no lock, no allocation.
final class UDPFlows: @unchecked Sendable {
    final class Flow: @unchecked Sendable {
        let connection: NWConnection
        fileprivate let pinned: Bool
        /// The sender's host and port as OSC feedback keys them (OSC only).
        fileprivate let key: OSCSubscriptions.Key?
        fileprivate let released: (() -> Void)?
        /// Uptime nanoseconds of the last datagram (tests set it back).
        var lastSeen = DispatchTime.now().uptimeNanoseconds
        fileprivate var read = false
        fileprivate var live = true

        fileprivate init(_ connection: NWConnection, pinned: Bool, key: OSCSubscriptions.Key?, released: (() -> Void)?) {
            self.connection = connection
            self.pinned = pinned
            self.key = key
            self.released = released
        }
    }

    /// Senders do not stay silent this long in a show: a console sends Art-Net continuously or at least every few
    /// seconds. One that does comes back on a new flow. A subscribed OSC sender's flow is pinned meanwhile.
    static let idle: Double = 2 * OSCSubscriptions.lifetime
    /// Per receiver; two receivers hold at most 2048 of the 10240 descriptors the engine sets at start. A sender that
    /// uses a new port per message at 10 Hz makes 1200 flows in the idle time: the oldest go.
    static let cap = 1024
    /// Only a flow silent this long may go for the cap: a sender that just delivered keeps its flow.
    static let floor: Double = 5
    /// Above this the flow silent longest goes at once, inside the floor too (a source-port flood: a datagram of it can
    /// be lost); pinned flows never. Two receivers: 8192 descriptors at most, under the 10240 the engine sets.
    static let ceiling = 4096

    private let queue: DispatchQueue
    private let logger: Logger
    private let name: String
    /// Nanoseconds; tests set them and `cap` before the receiver starts.
    var idle = UInt64(UDPFlows.idle * 1e9)
    var floor = UInt64(UDPFlows.floor * 1e9)
    var cap = UDPFlows.cap
    var ceiling = UDPFlows.ceiling
    private var timer: DispatchSourceTimer?
    private var lastCapWarning: UInt64 = 0
    /// DMX queue only.
    private(set) var flows: [Flow] = []
    /// Keys of live OSC subscriptions, at most `OSCSubscriptions.limit` and the fixed target (DMX queue only; set from
    /// the feedback queue by a hop when the set changes). Read by the sweep and the cap, not per datagram.
    var pinnedKeys: Set<OSCSubscriptions.Key> = []

    init(queue: DispatchQueue, logger: Logger, name: String) {
        self.queue = queue
        self.logger = logger
        self.name = name
    }

    deinit { timer?.cancel() }

    /// A new flow (DMX queue); `released` runs on the DMX queue when it is cancelled.
    func adopt(_ connection: NWConnection, pinned: Bool = false, key: OSCSubscriptions.Key? = nil, released: (() -> Void)? = nil) -> Flow {
        let flow = Flow(connection, pinned: pinned, key: key, released: released)
        flows.append(flow)
        if flows.count > ceiling { trim() }
        if timer == nil {
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let interval = DispatchTimeInterval.nanoseconds(Int(idle / 4))
            timer.schedule(deadline: .now() + interval, repeating: interval)
            timer.setEventHandler { [weak self] in self?.sweep() }
            timer.resume()
            self.timer = timer
        }
        return flow
    }

    /// A datagram arrived on `flow` (DMX queue, every datagram).
    func touch(_ flow: Flow) {
        flow.lastSeen = DispatchTime.now().uptimeNanoseconds
        if !flow.read {
            flow.read = true
            if flows.count > cap { trim() }
        }
    }

    /// Cancels the flow and forgets it (DMX queue); a second call does nothing.
    func release(_ flow: Flow) {
        guard cancel(flow) else { return }
        flows.removeAll { $0 === flow }
    }

    /// Cancels the flow but leaves it in `flows` for one `removeAll` after a batch; false if it was cancelled already.
    private func cancel(_ flow: Flow) -> Bool {
        guard flow.live else { return false }
        flow.live = false
        flow.connection.cancel()
        flow.released?()
        return true
    }

    /// Down to `cap` flows, the one silent longest first, as far as flows outside the floor allow; then down to
    /// `ceiling` among every unpinned flow. One pass removes them all.
    private func trim() {
        let now = DispatchTime.now().uptimeNanoseconds
        var count = flows.count
        func oldest(_ eligible: (Flow) -> Bool) -> Flow? {
            var best: Flow?
            for flow in flows where flow.live && !isPinned(flow) && eligible(flow) && flow.lastSeen < best?.lastSeen ?? .max { best = flow }
            return best
        }
        while count > cap, let flow = oldest({ $0.read && now - $0.lastSeen >= self.floor }) {
            _ = cancel(flow)
            count -= 1
        }
        while count > ceiling, let flow = oldest({ _ in true }) {
            _ = cancel(flow)
            count -= 1
        }
        guard count < flows.count else { return }
        if now - lastCapWarning > 60_000_000_000 {
            lastCapWarning = now
            logger.warning("\(name): more than \(cap) UDP senders at once; those silent longest are dropped", metadata: ["dropped": "\(flows.count - count)"])
        }
        flows.removeAll { !$0.live }
    }

    private func isPinned(_ flow: Flow) -> Bool { flow.pinned || flow.key.map(pinnedKeys.contains) == true }

    /// Every `idle / 4` on the timer; tests run it themselves after setting the flows' times back (B378).
    func sweep() {
        let now = DispatchTime.now().uptimeNanoseconds
        var swept = false
        for flow in flows where !isPinned(flow) && now - flow.lastSeen > idle { swept = cancel(flow) || swept }
        if swept { flows.removeAll { !$0.live } }
        if flows.count > cap { trim() }
    }

    /// The listener stopped: every flow goes (from any thread).
    func stop() {
        queue.async { [self] in
            timer?.cancel()
            timer = nil
            for flow in flows { _ = cancel(flow) }
            flows = []
        }
    }
}
