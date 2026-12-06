// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import Logging
import Synchronization
import Testing

@testable import FanousEngine

/// B123: the raw UDP senders never block. A full send buffer cannot be produced reliably on loopback (the kernel
/// delivers there at once), so the socket's `O_NONBLOCK` flag is checked and EAGAIN/ENOBUFS are injected.
struct UDPSendTests {
    static func loopback(port: UInt16) -> sockaddr_in {
        var sin = sockaddr_in()
        sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        sin.sin_family = sa_family_t(AF_INET)
        sin.sin_port = port.bigEndian
        sin.sin_addr.s_addr = inet_addr("127.0.0.1")
        return sin
    }

    /// The sender of an sACN source, sync's "sync sending" target and System › Sync's same-id sender as text: the dotted
    /// address, composed with no heap in an optimised build (it runs once per new sACN source, on the DMX queue).
    @Test(.mallocCounter)
    func mallocCounterAddressTextAllocatesNothing() throws {
        try requireMallocCounter()
        let dotted = ["0.0.0.0", "10.0.0.12", "127.0.0.1", "192.168.100.200", "255.255.255.255"]
        var texts: [String] = [], counts: [Int] = []
        for address in dotted.map({ in_addr(s_addr: inet_addr($0)) }) {
            var text = ""
            counts.append(MallocCounter.count { text = UDPSend.text(address) })
            texts.append(text)
        }
        #expect(texts == dotted)
        print("address text allocations: \(counts)")
        #if !DEBUG
            #expect(counts == [0, 0, 0, 0, 0])
        #endif
    }

    static func failing(_ error: Int32) -> UDPSend.Function {
        { _, _, _, _, _, _ in
            errno = error
            return -1
        }
    }

    /// B332: the receivers' 4 MB `SO_RCVBUF` (sACN) on this machine. XNU grants a request up to `kern.ipc.maxsockbuf` ×
    /// 2048 / (256 + 2048) (`sb_max_adj`); above that `setsockopt` fails, unchecked, and the socket keeps its default. So
    /// this pins: where the limit allows 4 MB, 4 MB is what the socket reads back; elsewhere the default stays (no error,
    /// a smaller buffer). A stock macOS (`maxsockbuf` 8 MB) is the first case.
    @Test func theReceiveBufferIsGrantedWhereTheKernelAllowsIt() throws {
        var maxSockBuf: Int64 = 0
        var length = MemoryLayout<Int64>.size
        #expect(sysctlbyname("kern.ipc.maxsockbuf", &maxSockBuf, &length, nil, 0) == 0)
        func received(_ fd: Int32) -> Int32 {
            var size: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            _ = getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, &length)
            return size
        }
        let plain = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(plain) }
        let fd = try UDPSend.bound(port: 0, address: inet_addr("127.0.0.1"), receiveBuffer: 4 << 20)
        defer { close(fd) }
        let allowed = (4 << 20) <= maxSockBuf * 2048 / (256 + 2048)
        #expect(received(fd) == (allowed ? 4 << 20 : received(plain)), "maxsockbuf \(maxSockBuf)")
    }

    @Test func socketIsNonBlocking() {
        let fd = UDPSend.socket()
        #expect(fd >= 0)
        defer { close(fd) }
        #expect(fcntl(fd, F_GETFL) & O_NONBLOCK != 0)
    }

    @Test func aFullBufferDropsAndOtherErrorsFail() {
        let fd = UDPSend.socket()
        defer { close(fd) }
        let to = Self.loopback(port: 9)  // discard; nothing listens
        #expect(UDPSend.send(fd, [1, 2, 3], to: to) == .sent)
        #expect(UDPSend.send(fd, [1, 2, 3], to: to, using: Self.failing(EAGAIN)) == .dropped)
        #expect(UDPSend.send(fd, [1, 2, 3], to: to, using: Self.failing(ENOBUFS)) == .dropped)
        #expect(UDPSend.send(fd, [1, 2, 3], to: to, using: Self.failing(EHOSTUNREACH)) == .failed(EHOSTUNREACH))
    }

    /// The live check's hang: the PLoc beacon on a socket that cannot take a datagram. The beacon is dropped and
    /// counted, and `stop()` (a sync join on the CITP queue) returns at once.
    @Test func citpStopReturnsWhileTheBeaconCannotBeSent() async throws {
        let nonBlocking = Mutex<Bool?>(nil)
        let server = CITPServer(
            name: "full-buffer", uuid: "550e8400-e29b-41d4-a716-446655440000",
            providers: CITPServer.Providers(layers: { [] }, library: CITPServerTests.library, thumbnail: { _ in nil }, frame: { _ in nil }),
            logger: testLogger)
        server.sendDatagram = { fd, _, _, _, _, _ in
            nonBlocking.withLock { $0 = fcntl(fd, F_GETFL) & O_NONBLOCK != 0 }
            errno = EAGAIN
            return -1
        }
        try server.start()
        // first beacon 0.5 s after the listener is ready, one datagram per group
        #expect(await waitUntil { server.status.withLock { $0.beaconsDropped } >= 2 })
        #expect(nonBlocking.withLock { $0 } == true)
        let start = Date()
        server.stop()
        #expect(Date().timeIntervalSince(start) < 2)  // a blocked send hangs here for good
    }

    /// B42 review: the lines of a send path that flaps (sync packets every frame, the CITP beacon every 5 s): a failure line
    /// only when the path was fine and at most once a minute, its end once per failure line. Before, sync logged "not
    /// sent" at every errno change (every failure after a sent packet) and its end after each: two lines per packet pair.
    @Test func aFlappingSendPathLogsAtMostTwoLinesAMinute() {
        // sync: a packet every 1/60 s for two minutes, every other one failing
        var lines = FlapLines()
        var logged = 0
        for i in 0..<(120 * 60) {
            let now = Double(i) / 60
            if i % 2 == 0 ? lines.failed(now: now) : lines.sent() { logged += 1 }
        }
        #expect(logged == 4, "a failure line and its end in each minute")
        // the beacon: a round every 5 s for two minutes, every other one failing
        var beacon = FlapLines()
        var beaconLogged = 0
        for round in 0..<24 where round % 2 == 0 ? beacon.failed(now: Double(round * 5)) : beacon.sent() { beaconLogged += 1 }
        #expect(beaconLogged == 4)
        // a failure that persists: one line, and its end at the first send
        var steady = FlapLines()
        let failures = (0..<600).filter { steady.failed(now: Double($0)) }.count
        #expect(failures == 1 && steady.sent() && !steady.sent())
        // "dropped" logs under its own gate and opens the episode too
        var dropped = FlapLines()
        dropped.noteFailure()
        #expect(dropped.sent() && !dropped.sent())
    }
}
