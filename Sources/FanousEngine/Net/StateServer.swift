// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Synchronization

/// The `/ws` endpoint (DESIGN.md §11.2): hello/welcome, commands with acks, project and live patches,
/// snapshots for lagging clients and stream subscriptions. One `Connection` per socket.
public final class StateServer: @unchecked Sendable {
    public static let schema = 1
    public static let path = "/ws"
    /// Binary frame kinds: `[u8 kind][u32 stream id][payload]`.
    public enum StreamKind: UInt8 { case h264 = 1, jpeg = 2, dmx = 3 }

    public let store: StateStore
    public let auth: RoleAuth
    /// Installed by the engine when it renders; nil → preview subscriptions are refused.
    nonisolated(unsafe) public var preview: PreviewHub?
    private let capsBox: Mutex<JSONValue>
    private var caps: JSONValue { capsBox.withLock { $0 } }
    private let logger: Logger
    private let connections = Mutex<[ObjectIdentifier: Connection]>([:])
    private let nextStream = Atomic<UInt32>(1)

    public init(store: StateStore, auth: RoleAuth, caps: JSONValue, logger: Logger) {
        self.store = store
        self.auth = auth
        capsBox = Mutex(caps)
        self.logger = logger
    }

    /// The canvas rate changed (B31): clients that connect from now on get it in their welcome.
    public func setCaps(fps: Double) {
        capsBox.withLock { try? $0.set(.number(fps), at: "/fps") }
    }

    /// `HTTPSServer.upgradeRoute`: same-origin check, then a connection pre-authenticated from the session cookie.
    public func upgrade(_ request: HTTPRequest) -> Connection? {
        guard request.path == Self.path else { return nil }
        if let origin = request.header("Origin"), let host = request.header("Host") {
            guard let url = URL(string: origin), let originHost = url.host(percentEncoded: false) else { return nil }
            let bracketed = originHost.contains(":") ? "[\(originHost)]" : originHost  // an IPv6 literal, as the Host header carries it
            let originAuthority = url.port.map { "\(bracketed):\($0)" } ?? bracketed
            guard originAuthority.caseInsensitiveCompare(host) == .orderedSame else {
                logger.warning("WebSocket origin refused", metadata: ["origin": "\(origin)", "host": "\(host)"])
                return nil
            }
        }
        let connection = Connection(server: self, cookieRole: auth.role(forCookie: RoleAuth.cookie(in: request)))
        connections.withLock { $0[ObjectIdentifier(connection)] = connection }
        return connection
    }

    /// Every DMX subscription: (connection, stream id, universe description).
    public func dmxSubscriptions() -> [(connection: Connection, stream: UInt32, universe: String)] {
        connections.withLock { all in
            all.values.flatMap { c in
                c.subscriptions.withLock { subs in subs.compactMap { id, sub -> (Connection, UInt32, String)? in if case .dmx(let u) = sub { (c, id, u) } else { nil } } }
            }
        }
    }

    fileprivate func forget(_ connection: Connection) { connections.withLock { _ = $0.removeValue(forKey: ObjectIdentifier(connection)) } }

    /// Called with true when the first DMX monitor subscription appears and false when the last one is gone,
    /// so the engine only runs its 20 Hz monitor timer while somebody watches.
    nonisolated(unsafe) public var onDMXActive: (@Sendable (Bool) -> Void)?
    private let dmxActive = Mutex(false)

    fileprivate func dmxSubscriptionsChanged() {
        let now = !dmxSubscriptions().isEmpty
        let changed = dmxActive.withLock { was -> Bool in
            defer { was = now }
            return was != now
        }
        if changed { onDMXActive?(now) }
    }

    /// DMX monitor streams per connection (B285): the web UI watches one universe; every stream costs a frame per tick.
    static let dmxStreamLimit = 16

    public enum Subscription: Equatable, Sendable {
        case dmx(String)
        case preview
    }

    public final class Connection: StateClient, @unchecked Sendable {
        private let server: StateServer
        private let cookieRole: Role?
        private let session = Mutex<WebSocketSession?>(nil)
        private let grantedRole = Mutex<Role?>(nil)
        public let clientId = Mutex<String>("")
        public var logName: String { clientId.withLock { $0 } }
        let subscriptions = Mutex<[UInt32: Subscription]>([:])
        /// B287: this connection's `show.mode` commands run here, in the order sent; an entry off its receive queue, as
        /// entering runs the readiness checks (up to about 12 s). Nothing here waits on the receive queue.
        private let showModeQueue = DispatchQueue(label: "org.fanous.ws.show-mode", qos: .userInitiated)

        init(server: StateServer, cookieRole: Role?) {
            self.server = server
            self.cookieRole = cookieRole
        }

        public var role: Role { grantedRole.withLock { $0 ?? .monitor } }
        public var isAuthenticated: Bool { grantedRole.withLock { $0 != nil } }

        // MARK: StateClient

        public func send(text: String, droppable: Bool) -> Bool {
            session.withLock { $0?.send(text: text, droppable: droppable) ?? false }
        }

        public func send(document text: String) -> Bool { session.withLock { $0?.send(document: text) ?? false } }

        public func send(stream: UInt32, kind: StreamKind, payload: [UInt8]) -> Bool {
            var frame = [kind.rawValue, UInt8(stream >> 24), UInt8((stream >> 16) & 0xFF), UInt8((stream >> 8) & 0xFF), UInt8(stream & 0xFF)]
            frame.append(contentsOf: payload)
            return session.withLock { $0?.send(binary: frame, droppable: true) ?? false }
        }

        public func disconnect(reason: String) {
            session.withLock { $0?.close(code: 1008, reason: reason) }
        }

        // MARK: WebSocketSession

        public func sessionDidOpen(_ session: WebSocketSession) { self.session.withLock { $0 = session } }

        public func sessionDidClose(_ session: WebSocketSession) {
            if isAuthenticated { server.store.detach(self) }
            server.preview?.remove(connection: self)
            server.forget(self)
            server.dmxSubscriptionsChanged()
            server.logger.debug("client left", metadata: ["client": "\(clientId.withLock { $0 })"])
        }

        public func session(_ session: WebSocketSession, didReceiveText text: String) {
            guard let message = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)), let type = message["t"]?.string else {
                sendError("badMessage", "expected a JSON object with t", on: session)
                return
            }
            if type == "hello" { return hello(message, on: session) }
            guard isAuthenticated else {
                sendError("helloFirst", "send hello before anything else", on: session)
                return
            }
            switch type {
            case "cmd":
                let id = message["id"] ?? .null
                guard let name = message["name"]?.string else {
                    reply(["t": "ack", "id": id, "ok": false, "error": ["code": "badMessage", "message": "cmd needs a name"]], on: session)
                    return
                }
                let (args, role) = (message["args"] ?? [:], role)
                let run = { @Sendable [self] in
                    let ack: JSONValue =
                        switch server.store.execute(name, args: args, role: role, from: self) {
                        case .success(let r):
                            ["t": "ack", "id": id, "ok": true, "rev": .number(Double(r.rev)), "result": r.value ?? .null]
                        case .failure(let e):
                            ["t": "ack", "id": id, "ok": false, "error": ["code": .string(e.code), "message": .string(e.message)]]
                        }
                    reply(ack, on: session)
                }
                // an entry's ack still waits for the checks, but a GO sent behind it does not: that ack may come first. A
                // leave waits for an entry still on the queue (inline it could run first and be lost) and is done before
                // the next command, which may be one show mode refuses
                if name == "show.mode" {
                    if args["on"]?.bool == true { showModeQueue.async(execute: run) } else { showModeQueue.sync(execute: run) }
                } else {
                    run()
                }
            case "snapshot":
                server.store.resnapshot(self, role: role)
            case "sub":
                switch message["stream"]?.string {
                case "dmx":
                    guard let universe = message["universe"]?.string else {
                        sendError("badStream", "stream dmx needs a universe", on: session)
                        return
                    }
                    let id = server.nextStream.wrappingAdd(1, ordering: .relaxed).oldValue
                    let added = subscriptions.withLock { subs in
                        guard subs.values.count(where: { if case .dmx = $0 { true } else { false } }) < StateServer.dmxStreamLimit else { return false }
                        subs[id] = .dmx(universe)
                        return true
                    }
                    guard added else {
                        // with the stream id it would have had and `stream`, as a refused preview
                        let text = "at most \(StateServer.dmxStreamLimit) dmx streams per connection"
                        return reply(["t": "error", "id": .number(Double(id)), "stream": "dmx", "code": "tooManyStreams", "message": .string(text)], on: session)
                    }
                    server.dmxSubscriptionsChanged()
                    reply(["t": "sub", "id": .number(Double(id)), "stream": "dmx", "universe": .string(universe)], on: session)
                case "preview":
                    // a refused preview carries the stream id it would have had and `stream`, like the `sub` reply, so the
                    // client settles its waiting request (an error with an id and no `stream` ends a stream that went away)
                    let id = server.nextStream.wrappingAdd(1, ordering: .relaxed).oldValue
                    func refused(_ code: String, _ text: String) {
                        reply(["t": "error", "id": .number(Double(id)), "stream": "preview", "code": .string(code), "message": .string(text)], on: session)
                    }
                    guard let preview = server.preview else { return refused("noPreview", "the engine is not rendering") }
                    let jpeg = message["codec"]?.string == "jpeg"
                    let target = message["target"]?.string ?? "canvas"
                    subscriptions.withLock { $0[id] = .preview }
                    // each (target, size) has its own streamer: this client's choice does not change what others see.
                    // `w` is the wanted width in pixels (B32), clamped before it becomes an Int
                    let width = message["w"]?.double.map { Int(min(1280, max(160, $0)).rounded(.up)) }
                    // past the encoder limit an H.264 request may be served as JPEG (B70): the reply says so
                    do {
                        try preview.attach(target: target, width: width, connection: self, stream: id, jpeg: jpeg) { streamer, jpeg, fallback in
                            self.reply(
                                [
                                    "t": "sub", "id": .number(Double(id)), "stream": "preview", "codec": jpeg ? "jpeg" : "avc", "w": .number(Double(streamer.width)),
                                    "h": .number(Double(streamer.height)), "fps": .number(jpeg ? 5 : streamer.fps), "target": .string(target),
                                    "fallback": .bool(fallback),
                                ], on: session)
                        }
                    } catch {
                        subscriptions.withLock { _ = $0.removeValue(forKey: id) }
                        switch error {
                        case .badTarget: refused("badTarget", "preview target \(target) is not canvas, an existing canvas:<id>, an existing output:<id> or layer:<n>")
                        case .tooManyStreams: refused("tooManyStreams", "at most \(PreviewSize.maxStreamers) preview streams, none of them of \(target) or its canvas")
                        }
                    }
                case "thumbs":
                    // live layer thumbnails (B29): one stream of per-layer JPEG frames, `ThumbnailAtlas.frame`
                    let id = server.nextStream.wrappingAdd(1, ordering: .relaxed).oldValue
                    guard let thumbnails = server.preview?.thumbnails else {
                        return reply(["t": "error", "id": .number(Double(id)), "stream": "thumbs", "code": "noPreview", "message": "the engine is not rendering"], on: session)
                    }
                    subscriptions.withLock { $0[id] = .preview }
                    let text = server.store.encode([
                        "t": "sub", "id": .number(Double(id)), "stream": "thumbs", "w": .number(Double(ThumbnailAtlas.cellWidth)), "fps": .number(1 / ThumbnailAtlas.interval),
                    ])
                    thumbnails.subscribe(connection: self, stream: id) { session.send(text: text, droppable: false) }
                default:
                    sendError("badStream", "streams: dmx, preview, thumbs", on: session)
                }
            case "unsub":
                // an id that is no stream id (negative, past UInt32) is ignored like an unknown one (B261)
                if let id = message["id"]?.int.flatMap(UInt32.init(exactly:)) {
                    let removed = subscriptions.withLock { $0.removeValue(forKey: id) }
                    if removed == .preview { server.preview?.remove(connection: self, stream: id) }
                    if case .dmx? = removed { server.dmxSubscriptionsChanged() }
                }
            default:
                sendError("badMessage", "unknown t \(type)", on: session)
            }
        }

        private func reply(_ value: JSONValue, on session: WebSocketSession) {
            session.send(text: server.store.encode(value), droppable: false)
        }

        private func sendError(_ code: String, _ message: String, on session: WebSocketSession) {
            reply(["t": "error", "code": .string(code), "message": .string(message)], on: session)
        }

        private func hello(_ message: JSONValue, on session: WebSocketSession) {
            guard message["schema"]?.int == StateServer.schema else {
                sendError("schema", "this engine speaks schema \(StateServer.schema)", on: session)
                session.close(code: 1002, reason: "schema")
                return
            }
            let requested = message["role"]?.string.flatMap(Role.init(rawValue:)) ?? .monitor
            let sessionRole = server.auth.role(forToken: message["token"]?.string) ?? cookieRole
            guard let granted = server.auth.grant(requested: requested, sessionRole: sessionRole) else {
                sendError("authRequired", "log in for role \(requested)", on: session)
                session.close(code: 4401, reason: "auth required")
                return
            }
            clientId.withLock { $0 = message["clientId"]?.string ?? "" }
            server.store.admit(self, role: granted, caps: server.caps) { grantedRole.withLock { $0 = granted } }
            server.logger.info("client joined", metadata: ["client": "\(clientId.withLock { $0 })", "role": "\(granted)", "from": "\(session.remoteAddress)"])
        }
    }
}
