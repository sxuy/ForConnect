import Foundation
import CryptoKit
import Network
import os
import ForConnectCore

/// App-facing ordered signaling; all application messages remain end-to-end encrypted.
@MainActor final class DesktopSignal {
    let id = UUID()
    private var sentBytes: UInt64 = 0
    private var receivedBytes: UInt64 = 0
    var traffic: TrafficCounter { .init(id: "signal:" + id.uuidString, sent: sentBytes, received: receivedBytes) }
    let device: DeviceIdentity
    let session: RelaySession
    var onMessage: ((SignalMessage) -> Void)?
    var onClose: ((String?) -> Void)?
    var didClose: (() -> Void)?
    private var closed = false
    var ready: Bool { !closed && session.ready && session.transport.ready }
    init(session: RelaySession, device: DeviceIdentity) {
        self.session = session; self.device = device
        session.onData = { [weak self] data in
            guard let self, !self.closed else { return }
            self.receivedBytes &+= UInt64(data.count)
            guard let value = try? JSONDecoder().decode(SignalMessage.self, from: data) else { self.cancel("信令格式无效"); return }
            self.onMessage?(value)
        }
        session.onError = { [weak self] in self?.cancel($0) }
    }
    func send(_ value: SignalMessage) {
        guard ready, let data = try? JSONEncoder().encode(value) else { return }
        sentBytes &+= UInt64(data.count)
        session.send(data)
    }
    func cancel(_ reason: String? = nil) {
        guard !closed else { return }; closed = true
        session.reset(); let callback = onClose; onClose = nil
        didClose?(); didClose = nil; callback?(reason)
    }
}

#if os(macOS)
@MainActor final class DesktopHostService {
    let transport: RelayTransport
    let chats = ProjectChatHost()
    let files = FileTransferHost()
    var onIM: ((RelayMessage) -> Void)?
    var onPeer: ((DesktopSignal) -> Void)?
    var onReady: (() -> Void)?
    var onDisconnect: (() -> Void)?
    var onState: ((String) -> Void)?
    var onPairing: ((String) -> Void)?
    var onPairingRenew: (() -> Void)?
    var onDevices: (([DeviceIdentity]) -> Void)?
    var onICE: (([RelayICE]) -> Void)?
    var onError: ((String) -> Void)?
    private var sessions: [String: RelaySession] = [:]
    private var wires: [String: DesktopSignal] = [:]
    private var trusted: [String: Data]
    private var devices: [RelayDevice] = []
    private var invite: RelayPairing?
    private var recentHellos: [UUID: Date] = [:]
    private var invitationExpiry: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    var ice: [RelayICE] { transport.ice }
    var rawICE: [RelayICE] { transport.rawICE }
    var keepsConnection: Bool { transport.keepsConnection }

    init(service: URL, bootstrap: String?) throws {
        let credentials: RelayCredentials
        if var saved = try PairingStore.read("host", as: RelayCredentials.self) {
            saved.service = service; credentials = saved
        } else {
            let key = P256.Signing.PrivateKey()
            credentials = RelayCredentials(service: service, device: RelayDevice(name: Host.current().localizedName ?? "Mac", publicKey: key.publicKey.x963Representation), privateKey: key.rawRepresentation, enrollment: bootstrap?.isEmpty == false ? bootstrap : nil)
            try PairingStore.write(credentials, account: "host")
        }
        trusted = try PairingStore.read("host-trusted", as: [String: Data].self) ?? [:]
        transport = RelayTransport(credentials: credentials, endpoint: "desktop")
        files.iceProvider = { [weak self] in
            guard let self else { return [] }
            return self.ice.isEmpty ? self.rawICE : self.ice
        }
        chats.attachFileHost(files)
        transport.onState = { [weak self] in self?.onState?($0) }
        transport.onPermanentError = { [weak self] in self?.onError?($0) }
        transport.onReady = { [weak self] in
            guard let self else { return }
            do { try PairingStore.write(self.transport.credentials, account: "host") }
            catch { self.onError?(error.localizedDescription); self.transport.stop(); return }
            self.transport.send(RelayMessage("devices")); self.onReady?()
        }
        transport.onDisconnect = { [weak self] in
            guard let self else { return }
            self.clearPeers(); self.invitationExpiry?.cancel(); self.invite = nil; self.onPairing?(""); self.onDisconnect?()
        }
        transport.onICE = { [weak self] in self?.onICE?($0) }
        transport.onMessage = { [weak self] in

            self?.receive($0)
        }
    }
    func start() {
        transport.start()
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                self?.transport.send(RelayMessage("devices")); self?.transport.send(RelayMessage("ice"))
            }
        }
    }
    func stop() { files.stop(); chats.stop(); refreshTask?.cancel(); invitationExpiry?.cancel(); transport.stop() }
    func pair() {
        guard transport.ready else { return }
        let offer = RelayPairing(service: transport.credentials.service, host: transport.credentials.device,
                                 token: IdentityCrypto.randomBytes(count: 32).base64URLEncoded, expiresAt: Date().addingTimeInterval(600))
        invite = offer; onPairing?("")
        var request = RelayMessage("invite"); request.token = RelayPairing.enrollmentToken(for: offer.token)
        if ShortPairing.isOfficialService(offer.service), let encoded = try? offer.encoded() { request.payload = Data(encoded.utf8) }
        transport.send(request)
        invitationExpiry?.cancel()
        invitationExpiry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(600)) } catch { return }
            self?.retireInvite(renew: true)
        }
    }
    /// Drops the current one-time code. Renewal happens after use or expiry so another installed app can pair.
    private func retireInvite(renew: Bool) {
        invite = nil
        invitationExpiry?.cancel()
        onPairing?("")
        if renew { onPairingRenew?() }
    }
    func revoke(_ id: String) {
        files.revoke(id); chats.revoke(id)
        sessions.removeValue(forKey: "chat:" + id)?.reset()
        sessions.removeValue(forKey: "files:" + id)?.reset()
        wires[id]?.cancel("授权已撤销")
        trusted.removeValue(forKey: id)
        do { try PairingStore.write(trusted, account: "host-trusted") }
        catch { onError?(error.localizedDescription) }
        var request = RelayMessage("revoke"); request.to = id; transport.send(request)
    }
    private func clearPeers() {
        files.stop(); chats.disconnected(); let old = wires; wires.removeAll(); sessions.removeAll(); old.values.forEach { $0.cancel() }
    }
    private func receive(_ message: RelayMessage) {
        if ["imStatus","imTask","imAck"].contains(message.type) { onIM?(message); return }
        if message.type == "chatPeerOffline", let id = message.from {
            sessions.removeValue(forKey: "chat:" + id)?.reset(); chats.detach(id); return
        }
        if message.type == "filePeerOffline", let id = message.from {
            sessions.removeValue(forKey: "files:" + id)?.reset(); files.detach(id); return
        }
        if message.type == "voipFailed", let id = message.eventID { chats.pushFailed(id); return }
        do {
            if message.type == "devices", let devices = message.devices {
                self.devices = devices
                // A second endpoint may have completed enrollment; reload only locally pinned keys.
                trusted = try PairingStore.read("host-trusted", as: [String: Data].self) ?? [:]
                let allowed = Set(devices.map(\.id))
                for id in Array(wires.keys) where !allowed.contains(id) { wires[id]?.cancel("设备已撤销") }
                chats.updateDevices(devices.filter { trusted[$0.id] == $0.publicKey && $0.role == "client" })
                onDevices?(devices.filter { trusted[$0.id] == $0.publicKey }.map { .init(id: $0.id, name: $0.name, publicKey: $0.publicKey, hardwareModel: $0.hardwareModel) })
            } else if message.type == "invited", let invite {
                onPairing?(try message.pairingCode.flatMap { ShortPairing.link($0) } ?? invite.encoded())
            }
            else if message.type == "revoked" { transport.send(RelayMessage("devices")) }
            else if message.type == "error" { onError?(message.error ?? "服务器拒绝请求") }
            else if message.type == "route", let id = message.from, let endpoint = message.fromEndpoint, ["chat", "files", "desktop"].contains(endpoint), let payload = message.payload {
                let slot = endpoint == "desktop" ? id : "\(endpoint):\(id)"
                let envelope = try JSONDecoder().decode(RelayEnvelope.self, from: payload)
                if envelope.type == "hello" {
                    guard sessions[slot] != nil || sessions.count < 24, envelope.type == "hello", let hello = envelope.hello,
                          hello.sender == id, hello.receiver == transport.credentials.device.id,
                          hello.senderEndpoint == endpoint, hello.receiverEndpoint == "desktop" else { throw ConnectionFault.untrustedDevice }
                    let token = (invite?.expiresAt ?? .distantPast) > Date() ? invite?.token : nil
                    try hello.verify(expectedKey: trusted[id], pairingToken: token)
                    recentHellos = recentHellos.filter { Date().timeIntervalSince($0.value) < 240 }
                    guard recentHellos[hello.session] == nil, recentHellos.count < 1024 else { throw ConnectionFault.staleSession }
                    recentHellos[hello.session] = Date()
                    if endpoint == "desktop" { wires[id]?.cancel() }; sessions.removeValue(forKey: slot)
                    if trusted[id] == nil {
                        trusted[id] = hello.publicKey; try PairingStore.write(trusted, account: "host-trusted")
                        transport.send(RelayMessage("devices"))
                    }
                    // Re-pairing an already trusted phone also consumes its short
                    // code. Rotate only after proof of this invitation, not an
                    // unrelated reconnect using the previously pinned key.
                    if hello.provesPairingInvitation(token) { retireInvite(renew: true) }
                    let session = RelaySession(transport: transport, peerID: id, peerEndpoint: endpoint, peerKey: hello.publicKey)
                    sessions[slot] = session
                    session.onReady = { [weak self, weak session] in
                        guard let self, let session else { return }
                        if endpoint == "chat" {
                            self.chats.attach(id, session: session)
                            return
                        }
                        if endpoint == "files" {
                            self.files.attach(id, session: session)
                            return
                        }
                        // A fresh authenticated handshake invalidates the previous desktop session.
                        self.sessions[slot] = session
                        let device = DeviceIdentity(id: id, name: self.devices.first { $0.id == id }?.name ?? "移动设备", publicKey: hello.publicKey, hardwareModel: self.devices.first { $0.id == id }?.hardwareModel)
                        let wire = DesktopSignal(session: session, device: device)
                        wire.didClose = { [weak self, weak wire] in
                            guard let self, self.wires[id] === wire else { return }
                            self.wires.removeValue(forKey: id); self.sessions.removeValue(forKey: id)
                        }
                        self.wires[id] = wire; self.onPeer?(wire)
                    }
                    session.onError = { [weak self] reason in self?.sessions.removeValue(forKey: slot); self?.onError?(reason) }
                }
                sessions[slot]?.receive(message)
            }
        } catch { onError?("设备信令验证失败：\(error.localizedDescription)") }
    }
}

#endif
