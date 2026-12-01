// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Darwin
import FanousCore
import Foundation
import Logging
import QuartzCore
import Synchronization

/// `settings.json` › `sync` (DESIGN.md §23.2); read at start, changed with `sync.set`.
public struct SyncSettings: Codable, Sendable, Equatable {
    /// "any" (the first up, non-loopback interface) or an interface name or address; where broadcasts go out.
    public var interface = "any"
    public var port = defaultPort
    /// "broadcast", or an IPv4 address with an optional ":port" (two engines on one Mac listen on different ports).
    public var target = "broadcast"

    /// Fields that could not be read and kept their default; never written back.
    public private(set) var problems: [String] = []

    enum CodingKeys: String, CodingKey { case interface, port, target }

    public init() {}

    /// The sync port of an engine whose settings name none, so the installed engine's on this Mac.
    public static let defaultPort: UInt16 = 8002

    /// With `--no-network` the default port is neither bound nor sent to: it belongs to the installed engine, and a
    /// test instance started without settings.json stays off it (B337). Engines that sync on one Mac each name their
    /// own `port`.
    static func usable(_ port: UInt16, network: Bool) -> Bool { network || port != defaultPort }

    /// "broadcast", or an IPv4 address with an optional ":port" (1–65535): what the sender can send to.
    static func isValidTarget(_ target: String) -> Bool {
        target == "broadcast" || parseTarget(target).map { $0.1 != 0 } ?? false
    }

    /// An IPv4 address with an optional ":port": the address and the port (nil without one, 0 when it is not
    /// 1–65535); nil when the address part is not an IPv4 address or there is more than one ":".
    static func parseTarget(_ target: String) -> (in_addr, UInt16?)? {
        let parts = target.split(separator: ":", omittingEmptySubsequences: false)
        var address = in_addr()
        guard parts.count <= 2, inet_pton(AF_INET, String(parts[0]), &address) == 1 else { return nil }
        return (address, parts.count == 2 ? UInt16(parts[1]) ?? 0 : nil)
    }

    /// Field by field: a bad field keeps its default, the others are still read.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        do { interface = try c.decodeIfPresent(String.self, forKey: .interface) ?? interface } catch {
            problems.append("interface: \(error)")
        }
        do {
            let value = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? port
            if value == 0 { problems.append("port: 0 is not a port") } else { port = value }
        } catch { problems.append("port: \(error)") }
        do { target = try c.decodeIfPresent(String.self, forKey: .target) ?? target } catch {
            problems.append("target: \(error)")
        }
    }
}

/// One slot of the sender's triple buffer: the packet the compositor fills in place at the end of a tick, with the
/// tick's host time (`TickContext.now`) as its `sendTime`; the positions are for the tick's target, and the sender
/// thread adds the time since then before it sends.
final class SyncSlot: @unchecked Sendable {
    var packet: SyncPacket
    init(machine: UUID) {
        packet = SyncPacket(machineID: machine, tick: 0, sendTime: 0, layers: [])
        packet.layers.reserveCapacity(SyncPacket.maxLayers)
    }
}

/// Sends the newest master clocks (DESIGN.md §23.2) from a thread of its own: the compositor fills a slot and
/// signals `wake`; a packet goes out for each new tick with master layers, and a count-0 keepalive after 1 s without
/// one (no master, or masters whose tick did not change).
final class SyncSender: @unchecked Sendable {
    let machine: UUID
    var settings: SyncSettings { current.withLock { $0 } }
    let slots: TripleBuffer<SyncSlot>
    let wake = DispatchSemaphore(value: 0)
    let packetsOut = Atomic<Int>(0)
    /// Packets the non-blocking socket could not take at once (B123).
    let packetsDropped = Atomic<Int>(0)
    /// The local port every packet leaves from, bound in `init` so the receiver knows it before the first packet (B179):
    /// it tells its own broadcast echo by it. 0: the socket could not be made or bound, and nothing is sent.
    let sourcePort: UInt16
    /// Non-blocking (B123), SO_BROADCAST, bound to 0.0.0.0:`sourcePort`; -1 when that failed. Closed in `deinit` (the
    /// sender thread holds the sender until it ends).
    private let fd: Int32
    private let network: Bool
    private let logger: Logger
    private let running = Atomic<Bool>(false)
    private let current: Mutex<SyncSettings>
    /// Set by `apply`: the sender thread resolves the target again before its next packet.
    private let changed = Atomic<Bool>(false)

    /// `network` false (`--no-network`): only a unicast target on 127.0.0.1 is sent to.
    init(machine: UUID, settings: SyncSettings, network: Bool, logger: Logger) {
        self.machine = machine
        current = Mutex(settings)
        self.network = network
        self.logger = logger
        slots = TripleBuffer { SyncSlot(machine: machine) }
        (fd, sourcePort) = Self.boundSocket()
        if fd < 0 { logger.error("sync socket failed; not sending", metadata: ["errno": "\(errno)"]) }
    }

    deinit { if fd >= 0 { close(fd) } }

    /// The sending socket on the port the first send would have picked, taken now (B179); (-1, 0) on failure, errno set.
    private static func boundSocket() -> (Int32, UInt16) {
        let fd = UDPSend.socket()
        guard fd >= 0 else { return (-1, 0) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size))
        var any = sockaddr_in()
        any.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &any) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, let port = UDPSend.localPort(fd), port != 0 else {
            let error = errno
            close(fd)
            errno = error
            return (-1, 0)
        }
        return (fd, port)
    }

    /// Once; a second call does nothing (the slot has one reader). Without a socket (`init` logged why) nothing is sent.
    func start() {
        guard fd >= 0, running.compareExchange(expected: false, desired: true, ordering: .relaxed).exchanged else { return }
        let fd = self.fd
        let thread = Thread { [self] in loop(fd) }
        thread.name = "org.fanous.sync.send"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    func stop() {
        running.store(false, ordering: .relaxed)
        wake.signal()
    }

    /// New interface, port or target (`sync.set`): the next packet goes to the new destination.
    func apply(_ settings: SyncSettings) {
        current.withLock { $0 = settings }
        changed.store(true, ordering: .relaxed)
        wake.signal()
    }

    private func loop(_ fd: Int32) {
        var buffer: [UInt8] = []
        buffer.reserveCapacity(SyncPacket.maxSize)
        var lastTick: UInt32?
        var lastSent = 0.0
        var destination: sockaddr_in?
        var resolvedAt = -Double.infinity
        var lastError: Int32 = 0
        var lastDropLog = -Double.infinity
        while running.load(ordering: .relaxed) {
            _ = wake.wait(timeout: .now() + .seconds(1))
            let slot = slots.read()
            let now = CACurrentMediaTime()  // after the read: a tick published in between is never newer than now
            if !slot.packet.layers.isEmpty, slot.packet.tick != lastTick {
                lastTick = slot.packet.tick
                // B425: `sendTime` holds the tick's host time; the positions are for its target, and the time since is added
                // here, as the packet leaves, so a slave aging the entry from its arrival is not behind by the tick's CPU
                // work and this thread's wake
                // Outside 0…100 ms it is not this thread's delay but a slot whose time is not its tick's (a test, a later
                // writer; `sendTime` 0 would add rate × uptime): the tick's own positions go out, as before B425. A real
                // stall that long is followed by the next tick's packet within a tick, which is sent on time.
                let delay = now - slot.packet.sendTime
                let late = (0...0.1).contains(delay) ? delay : 0
                for i in slot.packet.layers.indices { slot.packet.layers[i].position += Double(slot.packet.layers[i].rate) * late }
                slot.packet.sendTime = now
                slot.packet.encode(into: &buffer)
            } else if now - lastSent >= 1 {
                SyncPacket(machineID: machine, tick: slot.packet.tick, sendTime: now, layers: []).encode(into: &buffer)
            } else {
                continue
            }
            lastSent = now
            if changed.exchange(false, ordering: .relaxed) || now - resolvedAt >= 5 {  // new settings, an interface that comes up later, or a new address
                resolvedAt = now
                destination = resolve()
            }
            guard let address = destination else { continue }
            switch UDPSend.send(fd, buffer, to: address) {
            case .sent:
                packetsOut.wrappingAdd(1, ordering: .relaxed)
                lastError = 0
                if sendTrouble {  // ends "sync packet not sent" or "sync packets dropped" (B42)
                    sendTrouble = false
                    logger.warning("sync packets sent again", metadata: ["target": "\(settings.target)"])
                }
            case .dropped:
                let dropped = packetsDropped.wrappingAdd(1, ordering: .relaxed).newValue
                if now - lastDropLog >= 60 {
                    lastDropLog = now
                    sendTrouble = true
                    logger.warning("sync packets dropped (send buffer full)", metadata: ["dropped": "\(dropped)", "target": "\(settings.target)"])
                }
            case .failed(let error):
                if error != lastError {
                    lastError = error
                    sendTrouble = true
                    logger.warning("sync packet not sent", metadata: ["errno": "\(error)", "target": "\(settings.target)"])
                }
            }
        }
    }

    /// The target's address: the sync interface's subnet broadcast, or the unicast address (127.0.0.1 only without
    /// the network). nil = nowhere, logged when it changes to that. Sender thread, or a test on a sender not started.
    func resolve() -> sockaddr_in? {
        let settings = self.settings
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = settings.port.bigEndian
        if settings.target == "broadcast" {
            guard network else {
                return nowhere("broadcast is not sent with --no-network; set sync.target to 127.0.0.1:<port>")
            }
            let interfaces = SystemInfo.ipv4Interfaces.filter { $0.multicast && $0.broadcast }
            let match =
                settings.interface == "any"
                ? interfaces.first
                : interfaces.first { $0.name == settings.interface || $0.address == settings.interface }
            guard let match else {
                return nowhere("sync interface \(settings.interface) not found or without broadcast")
            }
            address.sin_addr.s_addr = inet_addr(match.address) | ~inet_addr(match.netmask)
        } else {
            guard let (ip, port) = SyncSettings.parseTarget(settings.target) else {
                return nowhere("sync target \(settings.target) is not an IPv4 address with an optional :port")
            }
            address.sin_addr = ip
            if let port {
                guard port > 0 else { return nowhere("sync target \(settings.target) has no valid port") }
                address.sin_port = port.bigEndian
            }
            let host = settings.target.prefix { $0 != ":" }
            guard network || host == "127.0.0.1" else {
                return nowhere("sync target \(host) is not sent to with --no-network; only 127.0.0.1")
            }
            guard SyncSettings.usable(UInt16(bigEndian: address.sin_port), network: network) else {
                return nowhere("sync port \(SyncSettings.defaultPort) is not sent to with --no-network; give the target another :port")
            }
        }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        let to =
            "\(String(cString: inet_ntop(AF_INET, &address.sin_addr, &text, socklen_t(text.count))!)):\(UInt16(bigEndian: address.sin_port))"
        // a warning when it ends "sync not sent" (B42)
        if to != lastHost { logger.log(level: notSent ? .warning : .info, "sync sending", metadata: ["to": "\(to)"]) }
        lastHost = to
        notSent = false
        return address
    }

    /// Sender thread only.
    private var lastHost = ""
    /// Sender thread only: "sync packet not sent" or "sync packets dropped" was logged and no packet has gone since.
    private var sendTrouble = false
    /// Sender thread only: the last outcome was "sync not sent".
    private var notSent = false

    private func nowhere(_ reason: String) -> sockaddr_in? {
        if lastHost != reason { logger.warning("sync not sent", metadata: ["reason": "\(reason)"]) }
        lastHost = reason
        notSent = true
        return nil
    }
}
