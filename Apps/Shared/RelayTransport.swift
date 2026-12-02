import Foundation
import CryptoKit
import Network
import ForConnectCore

struct RelayCredentials: Codable {
    var service: URL
    var device: RelayDevice
    var privateKey: Data
    var hostPublicKey: Data?
    var enrollment: String?
    var pairingSecret: String?
    var signingKey: P256.Signing.PrivateKey { get throws { try .init(rawRepresentation: privateKey) } }
}

@MainActor final class RelayTransport {
    private(set) var credentials: RelayCredentials
    let endpoint: String
    var onMessage: ((RelayMessage) -> Void)?
    var onState: ((String) -> Void)?
    var onReady: (() -> Void)?
    var onICE: (([RelayICE]) -> Void)?
    var onDiagnostic: ((String) -> Void)?
    var onDisconnect: (() -> Void)?
    var onPermanentError: ((String) -> Void)?
    private var socket: URLSessionWebSocketTask?
    private var worker: Task<Void, Never>?
    private var heartbeat: Task<Void, Never>?
    private var sender: Task<Void, Never>?
    private var queue: [Data] = []
    private var queuedBytes = 0
    private var running = false
    private var generation: UInt64 = 0
    private var monitor: NWPathMonitor?
    private var networkSignature: String?
    private var readySince: Date?
    private var pendingPing: Date?
    private var lastICERequest = Date.distantPast
    private var waitingForHostApproval = false
    private(set) var supportsIM = false
    private(set) var ready = false
    var keepsConnection: Bool { running }
    private(set) var ice: [RelayICE] = []
    private(set) var rawICE: [RelayICE] = []

    init(credentials: RelayCredentials, endpoint: String) {
        self.credentials = credentials; self.endpoint = endpoint
        self.credentials.device.hardwareModel = DeviceIcon.localModel
    }
    func start() {
        guard !running else { return }; running = true
        let monitor = NWPathMonitor(); self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            let signature = "\(path.status)" + path.availableInterfaces.filter { path.usesInterfaceType($0.type) }.map { "\($0.type):\($0.name)" }.sorted().joined(separator: ",")
            DispatchQueue.main.async { [weak self] in
                guard let self, self.running else { return }
                let previous = self.networkSignature; self.networkSignature = signature
                if path.status == .satisfied, let previous, previous != signature { self.reconnectSoon() }
                else if path.status == .unsatisfied { self.onState?("网络暂不可用，正在等待恢复") }
            }
        }
        monitor.start(queue: DispatchQueue(label: "org.forconnect.app.path." + endpoint))
        launchWorker()
    }
    private func launchWorker() {
        generation &+= 1; let generation = generation
        worker = Task { [weak self] in
            var retry = 0
            while let self, self.running, self.generation == generation, !Task.isCancelled {
                do { try await self.connect() }
                catch {
                    guard self.generation == generation, !Task.isCancelled else { return }
                    self.onState?(self.waitingForHostApproval ? "设备已提交，等待管理员确认；确认后会自动连接" : (self.running ? "正在恢复服务器连接" : error.localizedDescription))
                }
                guard self.generation == generation, !Task.isCancelled else { return }
                if let since = self.readySince, Date().timeIntervalSince(since) >= 30 { retry = 0 }
                self.reset()
                guard self.running else { break }
                let delay = min(pow(2, Double(min(retry, 4))), 15) * Double.random(in: 0.85...1.15)
                retry += 1
                try? await Task.sleep(for: .seconds(delay))
            }
        }
    }
    func reconnectSoon() {
        guard running else { return }
        generation &+= 1; worker?.cancel(); worker = nil
        reset(); launchWorker()
    }
    func stop() {
        running = false; generation &+= 1; worker?.cancel(); worker = nil
        monitor?.cancel(); monitor = nil; networkSignature = nil; reset()
    }
    private func reset() {
        rawICE = []; ice = []
        ready = false; readySince = nil; pendingPing = nil; heartbeat?.cancel(); heartbeat = nil; sender?.cancel(); sender = nil
        queue.removeAll(); queuedBytes = 0; socket?.cancel(with: .goingAway, reason: nil); socket = nil
        onDisconnect?()
    }
    private func connect() async throws {
        guard var parts = URLComponents(url: credentials.service, resolvingAgainstBaseURL: false),
              parts.scheme == "https" || (parts.scheme == "http" && ["127.0.0.1", "localhost"].contains(parts.host ?? "")),
              parts.user == nil, parts.password == nil else { throw ConnectionFault.invalidMessage }
        parts.scheme = parts.scheme == "https" ? "wss" : "ws"; parts.path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        parts.path = (parts.path.isEmpty ? "" : "/" + parts.path) + "/v2/ws"; parts.query = nil; parts.fragment = nil
        guard let url = parts.url else { throw ConnectionFault.invalidMessage }
        var request = URLRequest(url: url); request.timeoutInterval = 15
        onDiagnostic?("controlConnecting")
        let connection = URLSession.shared.webSocketTask(with: request)
        connection.maximumMessageSize = 256 * 1024; socket = connection; connection.resume()
        let deadline = Task { [weak self, weak connection] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, let connection, self.socket === connection, !self.ready else { return }
            connection.cancel(with: .goingAway, reason: nil)
        }
        defer { deadline.cancel() }
        onState?("正在连接服务")
        while running, !Task.isCancelled, socket === connection {
            let message = try await connection.receive()
            guard socket === connection, running, !Task.isCancelled else { return }
            let data: Data
            switch message { case .data(let d): data = d; case .string(let s): data = Data(s.utf8); @unknown default: throw ConnectionFault.invalidMessage }
            let incoming = try JSONDecoder().decode(RelayMessage.self, from: data)
            switch incoming.type {
            case "challenge":
                guard !ready, let nonce = incoming.nonce, nonce.count == 43 else { throw ConnectionFault.invalidMessage }
                var reply = RelayMessage("authenticate"); reply.device = credentials.device; reply.endpoint = endpoint; reply.token = credentials.enrollment
                reply.signature = try credentials.signingKey.signature(for: RelayMessage.transcript(nonce: nonce, id: credentials.device.id, endpoint: endpoint)).derRepresentation
                try await connection.send(.data(JSONEncoder().encode(reply)))
            case "ready":
                var expected = credentials.device
                expected.hardwareModel = incoming.device?.hardwareModel
                guard incoming.device == expected else { throw ConnectionFault.untrustedDevice }
                prepareICE(incoming.ice ?? [], connection: connection)
                supportsIM = incoming.counts?["imVersion"] == 1
                onDiagnostic?("controlAuthenticated")
                waitingForHostApproval = false
                ready = true; readySince = Date(); credentials.enrollment = nil; onState?("服务器已连接"); onReady?()
                heartbeat?.cancel()
                heartbeat = Task { [weak self, weak connection] in
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(5))
                        guard !Task.isCancelled, let self, let connection, self.socket === connection else { return }
                        if let sent = self.pendingPing {
                            if Date().timeIntervalSince(sent) >= 8 { connection.cancel(with: .goingAway, reason: nil); return }
                        } else {
                            self.pendingPing = Date()
                            connection.sendPing { [weak self, weak connection] error in
                                Task { @MainActor in
                                    guard let self, let connection, self.socket === connection else { return }
                                    self.pendingPing = nil
                                    if error != nil { connection.cancel(with: .goingAway, reason: nil) }
                                }
                            }
                        }
                    }
                }
                onMessage?(incoming)
            case "ice":
                prepareICE(incoming.ice ?? [], connection: connection)
            case "error":
                if !ready, incoming.error == "host_pending_approval", credentials.device.role == "host" {
                    waitingForHostApproval = true
                    onState?("设备已提交，等待管理员确认；确认后会自动连接")
                    throw ConnectionFault.unavailable("等待设备确认")
                }
                if !ready {
                    running = false
                    let reason = "服务端拒绝身份认证，请重新配对。"
                    onPermanentError?(reason)
                    throw ConnectionFault.unavailable(reason)
                }
                onMessage?(incoming)
            default:
                guard ready else { throw ConnectionFault.untrustedDevice }; onMessage?(incoming)
            }
        }
    }
    private func prepareICE(_ servers: [RelayICE], connection: URLSessionWebSocketTask) {
        guard socket === connection else { return }
        ice = DesktopTransportMode.direct.iceServers(from: servers)
        rawICE = ice
        onICE?(ice)
    }
    func send(_ message: RelayMessage) {
        guard ready, let socket, let data = try? JSONEncoder().encode(message) else { return }
        enqueue(data, socket: socket)
    }
    private func enqueue(_ data: Data, socket: URLSessionWebSocketTask) {
        guard (queue.count < 64 && queuedBytes + data.count <= 2 * 1024 * 1024) else {
            onState?("转发队列已满，关闭失效会话"); socket.cancel(with: .policyViolation, reason: nil); return
        }
        queue.append(data); queuedBytes += data.count
        guard sender == nil else { return }
        sender = Task { [weak self, weak socket] in
            guard let self, let socket else { return }
            defer { if self.socket === socket { self.sender = nil } }
            while !self.queue.isEmpty, self.socket === socket, !Task.isCancelled {
                let bytes = self.queue.removeFirst(); self.queuedBytes -= bytes.count
                do { try await socket.send(.data(bytes)) }
                catch { socket.cancel(with: .goingAway, reason: nil); return }
            }
        }
    }
    func route(_ envelope: RelayEnvelope, to: String, endpoint: String) throws {
        var message = RelayMessage("route"); message.to = to; message.toEndpoint = endpoint
        message.payload = try JSONEncoder().encode(envelope); send(message)
    }

    /// Leave room for interactive messages while a chat sends a multi-packet history.
    func waitForHistoryCapacity() async -> Bool {
        let currentGeneration = generation
        let deadline = ContinuousClock.now + .seconds(12)
        while ready && generation == currentGeneration {
            if queue.count < 48 && queuedBytes < 1_500_000 { return true }
            if ContinuousClock.now >= deadline { return false }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        return false
    }
}

/// Used by both the probe and the production bridge. Only decrypted messages leave this object.
@MainActor final class RelaySession {
    let transport: RelayTransport
    let peerID: String
    let peerEndpoint: String
    var onData: ((Data) -> Void)?
    var onReady: (() -> Void)?
    var onError: ((String) -> Void)?
    private var channel: SecureRelayChannel?
    private let peerKey: Data
    private let pairingToken: String?
    private var recent: [UUID: Date] = [:]
    private var lastBegin = Date.distantPast
    var ready: Bool { channel?.ready == true }
    init(transport: RelayTransport, peerID: String, peerEndpoint: String, peerKey: Data, pairingToken: String? = nil) {
        self.transport = transport; self.peerID = peerID; self.peerEndpoint = peerEndpoint; self.peerKey = peerKey; self.pairingToken = pairingToken
    }
    func begin() {
        guard transport.ready, !ready, Date().timeIntervalSince(lastBegin) >= 10 else { return }
        lastBegin = Date()
        do {
            channel = try SecureRelayChannel(key: transport.credentials.signingKey, peer: peerID, endpoint: transport.endpoint, peerEndpoint: peerEndpoint, pairingToken: pairingToken)
            var envelope = RelayEnvelope("hello"); envelope.hello = channel!.localHello
            try transport.route(envelope, to: peerID, endpoint: peerEndpoint)
        } catch { onError?(error.localizedDescription) }
    }
    func receive(_ message: RelayMessage) {
        guard message.type == "route", message.from == peerID, message.fromEndpoint == peerEndpoint, let payload = message.payload else { return }
        do {
            let envelope = try JSONDecoder().decode(RelayEnvelope.self, from: payload)
            if envelope.type == "hello", let hello = envelope.hello {
                try hello.verify(expectedKey: peerKey, pairingToken: nil)
                recent = recent.filter { Date().timeIntervalSince($0.value) < 240 }
                guard recent[hello.session] == nil, recent.count < 1024 else { throw ConnectionFault.staleSession }
                recent[hello.session] = Date()
                channel = try SecureRelayChannel(key: transport.credentials.signingKey, peer: peerID, endpoint: transport.endpoint, peerEndpoint: peerEndpoint, respondingTo: hello)
                var response = RelayEnvelope("helloReply"); response.hello = channel!.localHello
                try transport.route(response, to: peerID, endpoint: peerEndpoint); onReady?()
            } else if envelope.type == "helloReply", let hello = envelope.hello, let channel {
                // A delayed reply to an earlier handshake must not invalidate the new one.
                if hello.session != channel.localHello.session || channel.ready {
                    try hello.verify(expectedKey: peerKey, pairingToken: nil)
                    return
                }
                try channel.accept(hello, expectedKey: peerKey); onReady?()
            } else if envelope.type == "sealed", let channel {
                // Old-session traffic can already be queued at the relay when a
                // fresh hello starts. Never decrypt it into the pending channel.
                guard channel.ready else { return }
                onData?(try channel.open(envelope))
            }
            else { throw ConnectionFault.invalidMessage }
        } catch { channel = nil; onError?("端到端身份或消息验证失败：\(error.localizedDescription)") }
    }
    func send(_ data: Data) {
        do { guard transport.ready else { return }; guard let channel, channel.ready else { throw ConnectionFault.staleSession }; try transport.route(channel.seal(data), to: peerID, endpoint: peerEndpoint) }
        catch { onError?(error.localizedDescription) }
    }
    func reset() { channel = nil; lastBegin = .distantPast }
}
