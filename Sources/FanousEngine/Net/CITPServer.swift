// SPDX-License-Identifier: GPL-3.0-only
// Copyright (c) 2026 Tim de Bruijn
// Additional terms under GPLv3 §7 apply: see LICENSE-ADDITIONAL-TERMS.md

import Foundation
import FanousCore
import Logging
import Network
import Synchronization

/// CITP/MSEX media-server side (DESIGN.md §16.1): PLoc every 5 s on both multicast groups, one TCP listener
/// (ephemeral port, advertised in PLoc), per connection the MSEX version negotiated from CInf (1.0 when none comes within 2 s, B78), SInf, layer
/// status at 4 Hz, element libraries (= numbered folders) and media elements (= numbered files) by 0-based index, JPEG thumbnails
/// from the library cache, video sources (the canvas and each layer) and JPEG streaming frames of a source from the
/// preview path (canvas) or the live thumbnails (layers, B29). Packets come from FanousCore.
public final class CITPServer: @unchecked Sendable {
    public struct LayerInfo: Sendable, Equatable {
        public var index: Int  // 1-based
        public var folder: Int
        public var file: Int
        public var name: String
        public var positionMs: UInt32
        public var lengthMs: UInt32
        public var fps: UInt8
        public var flags: UInt32
    }

    public struct Providers: Sendable {
        public var layers: @Sendable () -> [LayerInfo]
        public var library: @Sendable () -> LibrarySnapshot
        /// JPEG bytes of a library item's thumbnail by its cache file name.
        public var thumbnail: @Sendable (String) -> [UInt8]?
        /// The latest JPEG (bytes, width, height) of a stream source (`layer(ofSource:)`: the canvas or one layer), nil
        /// when none was produced yet.
        public var frame: @Sendable (UInt16) -> ([UInt8], Int, Int)?
        /// What `VSrc` lists: the canvas (source 0) and one source per layer.
        public var sources: @Sendable () -> [VideoSource] = { [] }
        /// Render layers (layer stream sources 1…n), without reading the parameters (`layers` does).
        public var layerCount: @Sendable () -> Int = { 0 }
    }

    public struct Status: Sendable, Equatable {
        public var port: UInt16
        public var clients: [String]
        public var streams: Int
        /// PLoc datagrams dropped because the socket could not take them at once (B123).
        public var beaconsDropped = 0
        /// Connections refused at the cap per address since start (B269).
        public var refused = 0
        /// Layer status and stream frames not sent to a console that had more than `Session.maxQueuedBytes` waiting (B303;
        /// tests, the first per session is logged).
        var dropped = 0
    }

    public static let productName = "Fanous"
    /// "1.0.0-rc.1" → (1, 0, 0); MSEX has no room for a pre-release tag.
    static let productVersion: (UInt8, UInt8, UInt8) = {
        let parts = FanousVersion.string.split(separator: "-").first?.split(separator: ".").compactMap { UInt8($0) } ?? []
        return (parts.count > 0 ? parts[0] : 0, parts.count > 1 ? parts[1] : 0, parts.count > 2 ? parts[2] : 0)
    }()
    private let name: String
    private let uuid: String
    private let providers: Providers
    private let logger: Logger
    private let queue = DispatchQueue(label: "org.fanous.citp", qos: .utility)
    /// Made again when it fails (B272), on a port of its own again: the beacon announces the new one.
    private var listener: RecoveringListener?
    private var multicastSocket: Int32 = -1
    /// The beacon's lines (B42): "every 5 s" at the first beacon sent, as info; "failed" and its end, "every 5 s" again as a
    /// warning, each at most once a minute (`FlapLines`), so a flapping interface or firewall does not log every round.
    private var beaconReported = false
    private var beaconLines = FlapLines()
    private var lastDropLog = -Double.infinity
    /// `sendto` for the PLoc beacon; tests inject a full send buffer. Set before `start()`.
    var sendDatagram: UDPSend.Function = Darwin.sendto
    private var locationTimer: DispatchSourceTimer?
    private var statusTimer: DispatchSourceTimer?
    private var frameTimer: DispatchSourceTimer?
    private var connections: [ObjectIdentifier: Session] = [:]
    /// Sessions one address holds at once; the next connection is closed at accept and logged (B269). Set before `start()`.
    var perAddress = 8
    /// The longest a session may hold half a message, or wait for its console to take what was sent to it (B269).
    var stallLimit = 30.0
    /// The uptime clock the stall check and the sessions' stall times read; replaced by a test only, which then moves time
    /// by hand so that a starved test client cannot make a console "stalled" (set before `start()`, as `HTTPSServer.uptime`).
    nonisolated(unsafe) var uptime: @Sendable () -> Double = { ProcessInfo.processInfo.systemUptime }
    private var refusals = RefusalLog()
    /// "CITP client", once a minute per address (B42).
    private var clientLines = PeerLines()
    private var lastStallCheck = 0.0
    /// Layer status at 4 Hz; the stall check runs with it.
    static let statusInterval = 0.25
    public let status = Mutex(Status(port: 0, clients: [], streams: 0))
    /// Set while any client streams the canvas, so the preview encoder produces JPEGs.
    public let wantsFrames = Atomic<Bool>(false)
    /// Set while any client streams a layer, so the live thumbnails (B29) are drawn.
    public let wantsLayerFrames = Atomic<Bool>(false)
    /// Why the listener is down ("…, trying again"), for System › Network (B183); nil while it listens.
    public var failure: String? { listener?.failure }

    /// Stream source ids (as `VSrc` lists them): n in 1…`layerCount` is layer n (the 0-based index is returned); 0 and
    /// anything else is the canvas, also for a console that streams without asking for the sources.
    public static func layer(ofSource source: UInt16, layerCount: Int) -> Int? { source >= 1 && Int(source) <= layerCount ? Int(source) - 1 : nil }

    public init(name: String, uuid: String, providers: Providers, logger: Logger) {
        self.name = name
        self.uuid = uuid
        self.providers = providers
        self.logger = logger
    }

    // MARK: Lifecycle

    public func start() throws {
        let listener = RecoveringListener(name: "CITP listener", queue: queue, logger: logger) { [weak self] in
            let parameters = NWParameters.tcp
            parameters.allowLocalEndpointReuse = true
            let listener = try NWListener(using: parameters, on: .any)
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return connection.cancel() }
                let host = HTTPSServer.peer(connection.endpoint).host
                guard connections.values.count(where: { $0.host == host }) < perAddress else { return refuse(connection, from: host) }
                let session = Session(connection: connection, host: host, server: self)
                connections[ObjectIdentifier(session)] = session
                session.start()
                publishStatus()
            }
            return listener
        } onState: { [weak self] state, listener, level in
            guard let self else { return }
            switch state {
            case .ready:
                let port = listener.port?.rawValue ?? 0
                status.withLock { $0.port = port }
                logger.log(level: level, "CITP listening", metadata: ["tcp": "\(port)"])
                if multicastSocket < 0 { startMulticast() }
            case .failed: status.withLock { $0.port = 0 }  // no beacon for a dead port; System › Network shows `failure`
            default: break
            }
        }
        try listener.start()
        self.listener = listener
    }

    /// Layer status (4 Hz) runs while a session has a version (from CInf, or 1.0 after `Session.fallbackDelay`), stream frames (10 Hz) while one streams;
    /// a server nobody talks to has only the 5 s beacon. Server queue only.
    private func updateTimers() {
        let negotiated = connections.values.contains { $0.version != nil }
        let streaming = connections.values.contains { !$0.streams.isEmpty }
        func sync(_ timer: inout DispatchSourceTimer?, wanted: Bool, interval: Double, _ tick: @escaping @Sendable (CITPServer) -> Void) {
            if wanted, timer == nil {
                timer = DispatchSource.repeating(every: interval, on: queue) { [weak self] in if let self { tick(self) } }
            } else if !wanted, let running = timer {
                running.cancel()
                timer = nil
            }
        }
        // the stall check rides on the layer status: every session has a version (and is sent status) 2 s after it connects
        sync(&statusTimer, wanted: negotiated, interval: Self.statusInterval) {
            $0.sendLayerStatus()
            $0.closeStalledSessions()
        }
        sync(&frameTimer, wanted: streaming, interval: 0.1) { $0.sendFrames() }
    }

    /// Bytes handed to the sessions' connections and not yet taken by the transport (tests, B303).
    var queuedBytes: Int { queue.sync { connections.values.reduce(0) { $0 + $1.queued } } }

    /// Which periodic timers run (tests).
    var activeTimers: (status: Bool, frames: Bool) { queue.sync { (statusTimer != nil, frameTimer != nil) } }

    public func stop() {
        queue.sync {
            locationTimer?.cancel()
            statusTimer?.cancel()
            frameTimer?.cancel()
            statusTimer = nil
            frameTimer = nil
            listener?.stop()
            if multicastSocket >= 0 { close(multicastSocket) }
            multicastSocket = -1
            for (_, session) in connections { session.close() }
            connections.removeAll()
        }
    }

    private func startMulticast() {
        // A plain BSD socket: Network.framework's NWConnection does not deliver to multicast groups (an
        // NWConnectionGroup would, but PLoc is one datagram every 5 s). Default TTL 1 = this subnet. Non-blocking
        // (B123): `stop()` joins this queue, so a send must never wait on the network.
        multicastSocket = UDPSend.socket()
        guard multicastSocket >= 0 else {
            logger.warning("CITP multicast socket failed", metadata: ["errno": "\(errno)"])
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.5, repeating: 5)
        timer.setEventHandler { [weak self] in self?.sendLocation() }
        timer.resume()
        locationTimer = timer
    }

    private func sendLocation() {
        let port = status.withLock { $0.port }
        guard port > 0 else { return }
        let packet = CITPPacket.peerLocation(PeerLocation(listeningTCPPort: port, type: "MediaServer", name: name, state: "Running")).encoded()
        var sent = false
        var failure: (String, Int32)?
        for group in [CITPMulticast.address, CITPMulticast.addressSince2014] {
            var sin = sockaddr_in()
            sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            sin.sin_family = sa_family_t(AF_INET)
            sin.sin_port = CITPMulticast.port.bigEndian
            sin.sin_addr.s_addr = inet_addr(group)
            switch UDPSend.send(multicastSocket, packet, to: sin, using: sendDatagram) {
            case .sent:
                sent = true
            case .dropped:
                let dropped = status.withLock {
                    $0.beaconsDropped += 1
                    return $0.beaconsDropped
                }
                let now = ProcessInfo.processInfo.systemUptime
                if now - lastDropLog >= 60 {
                    lastDropLog = now
                    logger.warning("CITP PLoc beacon dropped (send buffer full)", metadata: ["to": "\(group):\(CITPMulticast.port)", "dropped": "\(dropped)"])
                }
            case .failed(let error):
                failure = failure ?? (group, error)
            }
        }
        // one outcome for both groups: sent when either went, failed when one failed and none went
        let now = uptime()
        if sent {
            let back = beaconLines.sent()
            if back || !beaconReported {
                logger.log(
                    level: back ? .warning : .info, "CITP PLoc beacon every 5 s",
                    metadata: ["groups": "\(CITPMulticast.address), \(CITPMulticast.addressSince2014)", "tcp": "\(port)"])
            }
            beaconReported = true
        } else if let failure, beaconLines.failed(now: now) {
            logger.warning(
                "CITP PLoc beacon failed (firewall?)",
                metadata: ["to": "\(failure.0):\(CITPMulticast.port)", "errno": "\(failure.1)", "error": "\(String(cString: strerror(failure.1)))"])
        }
    }

    /// Closes a connection from an address at `perAddress`; one log line a minute at most, with the count since the last.
    private func refuse(_ connection: NWConnection, from host: String) {
        connection.cancel()
        status.withLock { $0.refused += 1 }
        if let refused = refusals.add() { RefusalLog.warn(logger, "CITP", peer: host, limit: perAddress, refused: refused) }
    }

    /// Ends a session that held half a message, or had sends the console did not take, for `stallLimit`: a console that
    /// died without closing (its sends stop being taken once the kernel's buffer for it is full) or stopped reading.
    /// A console that is merely quiet takes the layer status and stays.
    private func closeStalledSessions() {
        let now = uptime()
        // a tick that comes four status intervals late found this queue busy (a slow provider): the receives and send
        // completions that queued behind it have not run yet, so judge nothing this round. The check runs on the status
        // timer: were that ever to run at a period of 4 intervals or more, this rule would never judge at all
        defer { lastStallCheck = now }
        guard now - lastStallCheck < 4 * Self.statusInterval else { return }
        for session in connections.values where session.stalled(now: now, limit: stallLimit) {
            logger.warning("CITP client closed: stalled", metadata: ["peer": "\(session.label)"])
            session.close()
        }
    }

    fileprivate func forget(_ session: Session) {
        connections.removeValue(forKey: ObjectIdentifier(session))
        publishStatus()
    }

    private func publishStatus() {
        updateTimers()
        let clients = connections.values.map(\.label)
        let streams = connections.values.reduce(0) { $0 + $1.streams.count }
        status.withLock {
            $0.clients = clients
            $0.streams = streams
        }
        let sources = connections.values.flatMap { $0.streams.map(\.source) }
        let layerCount = sources.isEmpty ? 0 : providers.layerCount()
        wantsFrames.store(sources.contains { Self.layer(ofSource: $0, layerCount: layerCount) == nil }, ordering: .relaxed)
        wantsLayerFrames.store(sources.contains { Self.layer(ofSource: $0, layerCount: layerCount) != nil }, ordering: .relaxed)
    }

    // MARK: Periodic

    private func sendLayerStatus() {
        let ready = connections.values.filter { $0.version != nil }
        guard !ready.isEmpty else { return }
        let libraries = providers.library().msexLibraries
        let layers = providers.layers().map { l in
            // number → index; live inputs (folder 0) and missing media are no library: library 255, element 255, indexes no
            // library or file can have (numbers run 1–255, so indexes 0–254); 1.0/1.1 carry only the library number, where the
            // root id {0,0,0,0} would read as library 0 = the first folder
            let library = libraries.firstIndex { $0.number == l.folder }
            let element = library.flatMap { libraries[$0].elements.firstIndex { $0.file == l.file } }
            return LayerStatus(
                layerNumber: UInt8(clamping: l.index - 1), physicalOutput: 0, mediaLibraryType: 1,
                mediaLibraryID: .topLevel(element == nil ? 255 : UInt8(library!)), mediaNumber: UInt8(element ?? 255), mediaName: l.name,
                mediaPosition: l.positionMs, mediaLength: l.lengthMs, mediaFPS: l.fps, statusFlags: l.flags)
        }
        for session in ready { session.send(.layerStatus(layers), droppable: true) }
    }

    private func sendFrames() {
        let now = Date().timeIntervalSince1970
        var expired = false
        for session in connections.values where !session.streams.isEmpty {
            let before = session.streams.count
            session.streams.removeAll { $0.expires < now }
            if session.streams.count != before { expired = true }
            for i in session.streams.indices where now - session.streams[i].lastSent >= 1 / Double(max(1, session.streams[i].fps)) {
                guard let (jpeg, width, height) = providers.frame(session.streams[i].source) else { continue }
                session.streams[i].lastSent = now
                session.send(
                    .streamFrame(
                        StreamFrame(
                            mediaServerUUID: uuid, sourceIdentifier: session.streams[i].source, frameFormat: "JPEG",
                            frameWidth: UInt16(clamping: width), frameHeight: UInt16(clamping: height), buffer: jpeg)),
                    droppable: true)
            }
        }
        if expired { publishStatus() }  // the status strings are only rebuilt when the set of streams changed
    }

    // MARK: Requests

    private func serverInformation() -> ServerInformation {
        ServerInformation(
            uuid: uuid, productName: Self.productName, productVersionMajor: Self.productVersion.0, productVersionMinor: Self.productVersion.1,
            productVersionBugfix: Self.productVersion.2,
            supportedVersions: [.v1_0, .v1_1, .v1_2], supportedLibraryTypes: 1 << 0, thumbnailFormats: ["JPEG", "RGB8"], streamFormats: ["JPEG"],
            layerDMXSources: providers.layers().map { "Layer \($0.index)" })
    }

    /// An MSEX 1.0/1.1 console sends no CInf (B78): a session still without a version `Session.fallbackDelay` after
    /// connecting gets 1.0, an unsolicited SInf and layer status. A later CInf sets the version as usual.
    fileprivate func assumeVersion1_0(_ session: Session) {
        guard session.version == nil, connections[ObjectIdentifier(session)] != nil else { return }
        session.version = .v1_0
        updateTimers()
        session.send(.serverInformation(serverInformation()))
        logger.info("CITP client without CInf", metadata: ["peer": "\(session.connection.endpoint)", "msex": "1.0"])
    }

    fileprivate func handle(_ packet: CITPClientMessage, requestIndex: UInt16, from session: Session) {
        switch packet {
        case .clientInformation(let supportedVersions):
            let version = supportedVersions.filter { $0 <= .v1_2 }.max() ?? .v1_0
            session.version = version
            updateTimers()
            let library = providers.library()
            session.send(.serverInformation(serverInformation()), requestIndex: requestIndex)
            if clientLines.due(session.host) { logger.warning("CITP client", metadata: ["peer": "\(session.connection.endpoint)", "msex": "\(version.major).\(version.minor)", "folders": "\(library.folders.count)"]) }
        case .getElementLibraryInformation(let request):
            let folders = providers.library().msexLibraries.enumerated().filter { request.libraryNumbers.isEmpty || request.libraryNumbers.contains(UInt8($0.offset)) }
            let libraries = folders.map { index, folder in
                // SerialNumber: the folder's file count, invalid names included. An added or removed file changes it, which a
                // 1.2 console sees on its next GELI (no ELUp is sent; 1.0/1.1 have no serial). ponytail: a renamed or
                // renumbered file, a file added and another removed, or a folder added, removed or renumbered (it shifts the
                // library indexes after it) keeps the counts, so a console keeps stale cached elements; a serial from the
                // folder's (number, name) list, kept across restarts, when that bites.
                ElementLibrary(
                    id: .topLevel(UInt8(index)), serialNumber: UInt32(folder.folder.items.count), dmxRangeMin: folder.number, dmxRangeMax: folder.number,
                    name: folder.folder.name, libraryCount: 0, elementCount: UInt16(folder.elements.count))
            }
            session.send(.elementLibraryInformation(ElementLibraryInformation(libraryType: 1, libraries: libraries)), requestIndex: requestIndex)
        case .getElementInformation(let request):
            let elements = providers.library().msexElements(request.libraryID, request.elementNumbers).map { index, item in
                let meta = item.metadata
                return MediaElement(
                    number: UInt8(index), serialNumber: 0, dmxRangeMin: UInt8(item.file!), dmxRangeMax: UInt8(item.file!),
                    name: item.name, versionTimestamp: 0, width: UInt16(clamping: meta?.width ?? 0), height: UInt16(clamping: meta?.height ?? 0),
                    length: UInt32(clamping: meta?.frameCount ?? 0), fps: UInt8(clamping: Int((meta?.frameRate ?? 0).rounded())))
            }
            session.send(.mediaElementInformation(MediaElementInformation(libraryID: request.libraryID, elements: elements)), requestIndex: requestIndex)
        case .getElementThumbnail(let request):
            for (index, item) in providers.library().msexElements(request.libraryID, request.elementNumbers) {
                guard let name = item.thumbnail, let jpeg = providers.thumbnail(name) else { continue }
                session.send(
                    .elementThumbnail(
                        ElementThumbnail(
                            libraryType: 1, libraryID: request.libraryID, elementNumber: UInt8(index),
                            format: "JPEG", width: UInt16(clamping: Thumbnailer.width), height: UInt16(clamping: item.metadata.map { Thumbnailer.width * $0.height / max(1, $0.width) } ?? 180),
                            buffer: jpeg)), requestIndex: requestIndex)
            }
        case .getVideoSources:
            session.send(.videoSources(providers.sources()), requestIndex: requestIndex)
        case .requestStream(let request):
            session.streams.removeAll { $0.source == request.sourceIdentifier }
            if request.fps > 0 {
                session.streams.append(Session.Stream(source: request.sourceIdentifier, fps: min(10, request.fps), expires: Date().timeIntervalSince1970 + Double(max(1, request.timeout)), lastSent: 0))
            }
            publishStatus()
        case .peerName:
            break
        case .unknown(let contentType, let body):
            // an MSEX message we do not model: the Nack names its MSEX content type (bytes 2..<6 after the version)
            let received = contentType == "MSEX" && body.count >= 6 ? String(decoding: body[2..<6], as: UTF8.self) : contentType
            session.send(.nack(receivedContentType: received), requestIndex: requestIndex)
        }
    }

    /// One TCP peer: CITP framing on the server queue; the negotiated MSEX version; its stream subscriptions.
    final class Session: @unchecked Sendable {
        struct Stream {
            var source: UInt16
            var fps: UInt8
            var expires: TimeInterval
            var lastSent: TimeInterval
        }
        let connection: NWConnection
        /// The peer as shown in the status, built once.
        let label: String
        /// The peer's address, as the cap per address counts it.
        let host: String
        /// Weak: a connection's last callbacks (a receive, a send completion, `.cancelled`) can run after the server that
        /// stopped it is freed, and must then do nothing (B303 review: through `unowned` they trapped).
        private weak var server: CITPServer?
        var version: MSEXVersion?
        var streams: [Stream] = []
        private var buffer: [UInt8] = []
        /// B368: the largest message a console may send; a larger header closes the session before its body is buffered. The
        /// largest a console sends is a request listing element numbers (GEIN, GETh: at most 65535 one-byte numbers, about
        /// 64 KiB); 1 MiB leaves margin for messages this codec does not model (SDMX, FPTC). Was 16 MiB.
        static let maxMessageBytes = 1 << 20
        /// How long a console has to send CInf before it is taken for MSEX 1.0 (B78).
        static let fallbackDelay = 2.0
        private var fallback: DispatchWorkItem?
        /// Uptime of the last time a receive was armed; sends the transport has not taken yet, and the uptime of the last one it
        /// took (or of the first send while none was pending).
        private var lastReceived = 0.0
        private var pendingSends = 0
        private var sendProgress = 0.0
        /// B303: bytes handed to the connection and not yet taken by the transport. Above `maxQueuedBytes` layer status and
        /// stream frames are dropped and the session reads no request (they wait in the kernel, the console's sends back up)
        /// until the console has taken enough: a console that stops reading holds at most this plus the answer to one request,
        /// and the stall check closes it after `stallLimit`. ponytail: an answer is not split, so a GETh of a whole folder
        /// (one EThn per element, up to 255 thumbnails, several MB) is queued whole; checking per element means resuming
        /// an answer midway, worth it if folders of hundreds of large thumbnails show up in the memory figures.
        private(set) var queued = 0
        static let maxQueuedBytes = 256 * 1024
        /// Over `maxQueuedBytes` with requests waiting: no receive is armed until a send completion brings it under.
        private var paused = false
        /// The first drop was logged.
        private var behind = false
        /// The behind line was logged for the current episode, so its end is logged too; at most once a minute (B42).
        private var behindLogged = false
        private var lastBehindLine = -Double.infinity

        init(connection: NWConnection, host: String, server: CITPServer) {
            self.connection = connection
            label = "\(connection.endpoint)"
            self.host = host
            self.server = server
        }

        func stalled(now: Double, limit: Double) -> Bool {
            // paused, the buffer holds requests we chose not to read yet: only the sends judge
            (!paused && !buffer.isEmpty && now - lastReceived > limit) || (pendingSends > 0 && now - sendProgress > limit)
        }

        func start() {
            connection.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                if case .failed = state { connection.cancel() }
                if case .cancelled = state {
                    self.fallback?.cancel()
                    server?.forget(self)
                }
            }
            guard let server else { return connection.cancel() }
            let item = DispatchWorkItem { [weak self] in if let self { self.server?.assumeVersion1_0(self) } }
            fallback = item
            server.queue.asyncAfter(deadline: .now() + Self.fallbackDelay, execute: item)
            connection.start(queue: server.queue)
            receive()
        }

        private func receive() {
            lastReceived = server?.uptime() ?? ProcessInfo.processInfo.systemUptime  // armed: the stall counts only time the server waits to read
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [self] data, _, isComplete, error in
                if let data { buffer.append(contentsOf: data) }
                if error == nil { process() }  // a failed or cancelled connection answers nothing more
                if isComplete || error != nil { return connection.cancel() }
                if !paused { receive() }  // paused: the send completion that ends it reads on
            }
        }

        private func process() {
            guard let server else { return connection.cancel() }
            while buffer.count >= CITPHeader.size {
                guard queued <= Self.maxQueuedBytes else {
                    paused = true
                    return
                }
                guard let header = try? CITPHeader.parse(buffer) else {
                    server.logger.warning("CITP: bad header; closing", metadata: ["peer": "\(connection.endpoint)"])
                    connection.cancel()
                    return
                }
                let size = Int(header.messageSize)
                guard size >= CITPHeader.size, size <= Self.maxMessageBytes else {
                    connection.cancel()
                    return
                }
                guard buffer.count >= size else { return }
                let message = Array(buffer[0..<size])
                buffer.removeFirst(size)
                do {
                    let packet = try CITPClientMessage.parse(message)
                    server.handle(packet, requestIndex: header.requestIndex, from: self)
                } catch {
                    server.logger.debug("CITP: unparsable \(header.contentType): \(error)")
                }
            }
        }

        /// For `stop()` and the stall check: no send completion after it reads on.
        func close() {
            paused = false
            connection.cancel()
        }

        /// `droppable`: the next one replaces it (layer status, a stream frame); not sent above `maxQueuedBytes`.
        func send(_ packet: CITPPacket, requestIndex: UInt16 = 0, droppable: Bool = false) {
            if droppable, queued > Self.maxQueuedBytes {
                server?.status.withLock { $0.dropped += 1 }
                if !behind {
                    behind = true
                    let now = ProcessInfo.processInfo.systemUptime
                    if now - lastBehindLine >= 60 {
                        lastBehindLine = now
                        behindLogged = true
                        server?.logger.warning("CITP client behind: layer status and stream frames dropped", metadata: ["peer": "\(label)", "queued": "\(queued)"])
                    }
                }
                return
            }
            if behind, queued <= Self.maxQueuedBytes {
                behind = false
                if behindLogged {
                    behindLogged = false
                    server?.logger.warning("CITP client caught up: layer status and stream frames sent again", metadata: ["peer": "\(label)"])
                }
            }
            let bytes = packet.encoded(version: version ?? .v1_0, requestIndex: requestIndex)
            if pendingSends == 0 { sendProgress = server?.uptime() ?? ProcessInfo.processInfo.systemUptime }
            pendingSends += 1
            queued += bytes.count
            connection.send(
                content: Data(bytes),
                completion: .contentProcessed { [self] error in
                    pendingSends -= 1
                    queued -= bytes.count
                    sendProgress = server?.uptime() ?? ProcessInfo.processInfo.systemUptime
                    guard error == nil, paused, queued <= Self.maxQueuedBytes else { return }
                    paused = false
                    process()
                    if !paused { receive() }
                })
        }
    }
}

/// MSEX numbering (B78, spec 2020-11-27 §9.4): library and element numbers are 0-based contiguous indexes (explicit
/// from MSEX 1.2, the intent before it, so every version gets them); the DMX range of each carries its folder or file
/// number, the DMX value that selects it. Live inputs (folder 0) are no library.
extension LibrarySnapshot {
    /// The numbered folders in number order, each with its numbered files in number order: the array index is the
    /// MSEX library number, the `elements` index the element number.
    var msexLibraries: [(number: UInt8, folder: LibraryFolder, elements: [LibraryItem])] {
        folders.compactMap { f in f.number.map { (UInt8($0), f, f.items.filter { $0.file != nil }) } }
    }

    /// The elements (index, item) of a library id, only those `numbers` names when it names any.
    func msexElements(_ id: MSEXLibraryID, _ numbers: [UInt8]) -> [(offset: Int, element: LibraryItem)] {
        let libraries = msexLibraries
        guard id.level == 1, Int(id.level1) < libraries.count else { return [] }  // one library level: the root or a deeper id names nothing
        return libraries[Int(id.level1)].elements.enumerated().filter { numbers.isEmpty || numbers.contains(UInt8($0.offset)) }
    }
}
