// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Darwin
import Foundation

/// The engine's raw UDP sockets: the senders (CITP PLoc, sync) and the receivers' bound sockets (sACN, sync, `bound`).
/// A sender never blocks (B123): the socket is `O_NONBLOCK`, and a datagram the
/// kernel cannot take at once (a full send buffer, a stalled interface) is dropped and counted by the caller, so a
/// stuck network path cannot hold a queue or thread that a `stop()` waits on.
enum UDPSend {
    /// `sendto`'s shape, so tests can inject a full buffer.
    typealias Function = (Int32, UnsafeRawPointer?, Int, Int32, UnsafePointer<sockaddr>?, socklen_t) -> Int

    enum Outcome: Equatable {
        case sent
        /// EAGAIN (= EWOULDBLOCK) or ENOBUFS: no room right now, the datagram is gone.
        case dropped
        case failed(Int32)
    }

    /// "a.b.c.d", composed on the stack: no heap (at most 15 bytes, a small string).
    static func text(_ address: in_addr) -> String {
        var address = address
        return withUnsafeTemporaryAllocation(of: CChar.self, capacity: Int(INET_ADDRSTRLEN)) { text in
            String(cString: inet_ntop(AF_INET, &address, text.baseAddress, socklen_t(text.count))!)
        }
    }

    /// An IPv4 datagram socket with `O_NONBLOCK`; -1 (errno set) when either step fails.
    static func socket() -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return -1 }
        guard fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            let error = errno
            close(fd)
            errno = error
            return -1
        }
        return fd
    }

    /// `recvmsg` into `buffer`, with the datagram's SCM_TIMESTAMP_MONOTONIC (mach absolute time, CACurrentMediaTime's
    /// clock; the socket asks for it with SO_TIMESTAMP_MONOTONIC) in `stamp`, left 0 when the kernel gave none, and the
    /// sender's address in `sender` when one is given (sync since B317, sACN since B311). Only the first control message
    /// is read: these sockets ask for no other. An option that adds one (`IP_RECVPKTINFO`) would need a walk over the
    /// messages, or the stamp could silently go missing.
    static func receive(_ fd: Int32, into buffer: inout [UInt8], control: inout [UInt8], stamp: inout UInt64, sender: UnsafeMutablePointer<sockaddr_in>? = nil) -> Int {
        buffer.withUnsafeMutableBytes { data in
            control.withUnsafeMutableBytes { control in
                var iov = iovec(iov_base: data.baseAddress, iov_len: data.count)
                return withUnsafeMutablePointer(to: &iov) { iov in
                    var message = msghdr(
                        msg_name: sender.map { UnsafeMutableRawPointer($0) }, msg_namelen: sender == nil ? 0 : socklen_t(MemoryLayout<sockaddr_in>.size),
                        msg_iov: iov, msg_iovlen: 1, msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    let count = recvmsg(fd, &message, 0)
                    let header = MemoryLayout<cmsghdr>.size  // 12: CMSG_DATA's offset (4-byte alignment on Darwin)
                    // the only control message: no other option asks for one
                    if count > 0, Int(message.msg_controllen) >= header + 8 {
                        let h = control.loadUnaligned(as: cmsghdr.self)
                        if h.cmsg_level == SOL_SOCKET, h.cmsg_type == SCM_TIMESTAMP_MONOTONIC, Int(h.cmsg_len) >= header + 8 {
                            stamp = control.loadUnaligned(fromByteOffset: header, as: UInt64.self)
                        }
                    }
                    return count
                }
            }
        }
    }

    /// A receiver's socket (sACN, sync): SO_REUSEADDR and SO_REUSEPORT (other receivers share the port), the receive
    /// buffer when given, bound to `port` on `address`, then `O_NONBLOCK`; closed again when a step fails. Port 0 (tests
    /// only) takes a port the kernel picks: `localPort` tells which.
    static func bound(port: UInt16, address: in_addr_t, receiveBuffer: Int32? = nil) throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        if var buffer = receiveBuffer { setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &buffer, socklen_t(MemoryLayout<Int32>.size)) }
        var bindAddress = sockaddr_in()
        bindAddress.sin_family = sa_family_t(AF_INET)
        bindAddress.sin_port = port.bigEndian
        bindAddress.sin_addr.s_addr = address
        let bound = withUnsafePointer(to: &bindAddress) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK) == 0 else {
            let error = POSIXError(.init(rawValue: errno) ?? .EIO)
            close(fd)
            throw error
        }
        return fd
    }

    /// The port `fd` is bound to; nil when `getsockname` fails.
    static func localPort(_ fd: Int32) -> UInt16? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &address) { p in p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) == 0 } }
        return ok ? UInt16(bigEndian: address.sin_port) : nil
    }

    static func send(_ fd: Int32, _ bytes: [UInt8], to address: sockaddr_in, using sendto: Function = Darwin.sendto) -> Outcome {
        var address = address
        let sent = withUnsafePointer(to: &address) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, bytes, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if sent >= 0 { return .sent }
        let error = errno
        return error == EAGAIN || error == ENOBUFS ? .dropped : .failed(error)
    }
}

/// The log lines of a send path that fails and recovers (sync packets, the CITP beacon; B42): a failure line only when
/// the path was fine and at most once a minute, the end line once per failure line. A path that flaps between failed
/// and sent logs at most two lines a minute, not two per round. A plain value owned by the sending thread or queue:
/// no lock, no allocation.
struct FlapLines {
    /// A failure line has no end line yet.
    private(set) var open = false
    private var lastFailure = -Double.infinity

    /// A send failed: true when its line is due.
    mutating func failed(now: Double) -> Bool {
        guard !open, now - lastFailure >= 60 else { return false }
        lastFailure = now
        open = true
        return true
    }

    /// A failure line was logged under its own gate ("sync packets dropped", once a minute with a count).
    mutating func noteFailure() { open = true }

    /// A send went: true when the end line is due.
    mutating func sent() -> Bool {
        defer { open = false }
        return open
    }
}
