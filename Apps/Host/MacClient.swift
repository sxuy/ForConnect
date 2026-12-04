import AppKit
import SwiftUI
import CryptoKit
import WebRTC
import ForConnectCore

struct MacSavedHost: Codable, Identifiable {
    var id: String { hostID }
    var address: String
    var name: String
    var hardwareModel: String? = nil
    var hostID: String
}

struct MacFileTransfer: Identifiable, Equatable {
    enum Direction: Equatable { case toThisMac, toRemote }
    enum Phase: Equatable { case active, finished, failed(String) }
    let id: UUID
    var direction: Direction
    var names: [String]
    var bytes: Int64
    var total: Int64
    var phase: Phase
    var title: String {
        if names.isEmpty { return "文件" }
        if names.count == 1 { return names[0] }
        return "\(names[0]) 等 \(names.count) 个"
    }
    var fraction: Double? {
        guard total > 0 else { return nil }
        return min(1, Double(bytes) / Double(total))
    }
    var detail: String {
        let amount = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
        switch phase {
        case .active:
            if total > 0 { return "\(direction == .toThisMac ? "接收" : "发送") \(amount) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))" }
            return direction == .toThisMac ? "正在从远端接收…" : "正在发往远端…"
        case .finished:
            return direction == .toThisMac ? "已保存到「下载」" : "已保存到远端「下载」"
        case .failed(let message):
            return message
        }
    }
}

@MainActor final class MacClientModel: ObservableObject {
    let desktopAccess = DesktopAccessClient()
    let network = NetworkStatusModel()
    @Published private(set) var connectionState = DesktopConnectionState()
    private var supportsExperience = false

    private var logicalSessionID = UUID()
    private var supportsInteractiveV2 = false
    private var supportsHEVC = false
    @Published private(set) var supportsRemoteTerminal = false
    private let remoteTerminal = RemoteTerminal()
    func openRemoteTerminal() {
        guard connected, supportsRemoteTerminal else { return }
        do { try remoteTerminal.openClient { [weak self] id, record in self?.rtc?.send(.terminal(id, record)) } }
        catch { self.error = error.localizedDescription }
    }
    private var hostUpdateDeadline: Date?
    @Published var hosts: [MacSavedHost] = []
    @Published var status = "从侧边栏选择一台主机"
    @Published private(set) var connectionPhase = "正在连接"
    @Published private(set) var connectionDetail = ""
    private var connectionBegan: TimeInterval?
    private var firstPictureMS: Double?
    private var connectionEvents: [[String: String]] = []
    var connectionElapsed: Double { connectionBegan.map { max(0, ProcessInfo.processInfo.systemUptime - $0) } ?? 0 }
    private func connectionProgress(_ phase: String, _ detail: String) {
        guard wantConnection, !connected else { return }
        connectionPhase = phase; connectionDetail = detail
        if connectionEvents.count < 64 { connectionEvents.append(["phase": phase, "elapsedMS": String(Int(connectionElapsed * 1000))]) }
        writeConnectionTiming()
    }
    private func writeConnectionTiming() {
        var record: [String: Any] = ["attempt": logicalSessionID.uuidString, "time": ISO8601DateFormatter().string(from: Date()), "elapsedMS": Int(connectionElapsed * 1000), "stages": connectionEvents]
        if let firstPictureMS { record["firstPictureMS"] = firstPictureMS; record["withinFiveSeconds"] = firstPictureMS <= 5000 }
        guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
        let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ForConnection")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("client-connection-timing.json")
        try? data.write(to: file, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
    }
    fileprivate func firstPictureDisplayed() {
        guard wantConnection, connectionBegan != nil else { return }
        if firstPictureMS == nil {
            firstPictureMS = connectionElapsed * 1000
            connectionProgress("首帧已显示", "桌面画面已就绪")
        }
        connectionState.receivedFrame()
        if !connected, supportsInteractiveV2 { rtc?.send(.decodedFrame) }

        connected = true; recovering = false; hostUpdateDeadline = nil; error = nil
        status = "正在控制 " + (selected?.name ?? "Mac")
        writeConnectionTiming()
    }
    var presentsDesktop: Bool { wantConnection || video != nil }
    var connectedHostName: String { selected?.name ?? "Mac" }
    var connectedHostID: String? { selected?.hostID }
    @Published var focusedHostID: String?
    @Published var revealLocalHost = false
    @Published var remoteFullscreen = false
    @Published var transfers: [MacFileTransfer] = []
    var canTransferFiles: Bool { connected && !recovering && fileStream != nil }
    var openFullscreenWindow: (() -> Void)?
    @Published var error: String?
    @Published var pairingText = ""
    @Published var placement: DesktopPlacement = .mirror
    fileprivate var displayDiagnostics: (() -> [String: String])?
    @Published var video: RTCVideoTrack?
    @Published var connected = false
    @Published var recovering = false
    @Published var quality: Quality = .balanced
    @Published var frameRate: VideoFrameRate = .standard
    @Published var compression = VideoCompression.automatic
    private let requestedTransportMode: DesktopTransportMode = .direct
    @Published var supportsCompression = false
    private var activeCompression: VideoCompression = .balanced
    var compressionStatus: String { activeCompression == compression ? compression.detail : "已自动回退到\(activeCompression.title)模式" }
    @Published var qualityStatus = ""
    @Published var statistics = SessionStatistics()
    @Published var remoteCursor: NSCursor = .arrow
    @Published var transferStatus = ""
    private var fileStream: MacClipboardStream?
    private var requestedDownload: UUID?
    private var downloadDeadline: Task<Void, Never>?
    private func endDownload() {
        downloadDeadline?.cancel(); downloadDeadline = nil
        requestedDownload = nil
    }
    func downloadSelection() {
        guard fileStream != nil else { error = "请先更新远端 Mac 以传输文件。"; return }
        guard requestedDownload == nil else { error = "正在传输上一批文件。"; return }
        error = nil; transferStatus = "正在读取远端所选文件…"
        let id = UUID(); requestedDownload = id
        recordTransfer(MacFileTransfer(id: id, direction: .toThisMac, names: [], bytes: 0, total: 0, phase: .active))
        rtc?.send(.downloadSelection(id))
        downloadDeadline = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, self.requestedDownload == id else { return }
            self.endDownload(); self.failTransfer(id, "未收到文件，请重新选择")
            self.transferStatus = "未收到文件，请重新选择"
        }
    }
    private var supportsStreaming = false
    private var textSync: Timer?
    private var observedLocalChange = NSPasteboard.general.changeCount
    private var lastPushedText = ""
    private var inputGeneration = 0
    private var preparingClipboard = false
    private var sendingPaste = false
    private var supportsMissionControl = false
    @Published var busyDevice: String?
    var focused = false
    private var timer: Timer?
    private var supportsClipboardFiles = false
    private var peerFileByteLimit = ProtocolLimits.legacyClipboardFileBytes
    private var clipboard = ClipboardAssembler()
    private var pendingQuality: UUID?
    private var qualityDeadline: Date?

    private var transport: RelayTransport?
    private var wire: DesktopSignal?
    private var rtc: RTCSession?
    private var sessionID: UUID?
    private var sequence: UInt64 = 0
    private var pointerSequence: UInt64 = 0
    var lastPointer = NormalizedPoint(x: 0.5, y: 0.5)
    private var pointerSettleTask: Task<Void, Never>?
    private var selected: MacSavedHost?
    private var ending = false
    private var wantConnection = false
    private var lastSignal = Date()
    private var sessionStartDeadline: Date?
    private var supportsResumption = false
    private var signalSession: RelaySession?
    private var watchdog: DesktopMediaWatchdog?
    private var latestHostTime: TimeInterval?
    private var recoveryPlan = DesktopRecoveryPlan()
    private var recoveryTask: Task<Void, Never>?

    init(loadSavedHosts: Bool = true) {
        network.onEnvironmentChange = { [weak self] in self?.applyExperience() }
        chat.onFileSignal = { [weak self] raw in self?.chatFiles.receiveChatSignal(raw) }
        chatFiles.fallbackSendSignal = { [weak self] raw in self?.chat.sendFileSignal(raw) ?? false }
        chatFiles.fallbackICEProvider = { [weak self] in self?.chat.link?.transport.ice ?? [] }
        chat.sendChatFiles = { [weak self] urls, caption, scope in
            guard let self, chat.ready, chat.workspaceScope == scope, let config = try credentials(for: scope.host)
            else { throw ConnectionFault.untrustedDevice }
            _ = try await chatFiles.sendFiles(urls, credentials: config, purpose: .chat(requestID: UUID(), roomID: scope.room,
                                                                                      project: scope.project, thread: chat.thread, caption: caption))
        }
        chat.openChatAttachment = { [weak self] id, scope in
            guard let self, chat.ready, chat.workspaceScope == scope, let config = try credentials(for: scope.host)
            else { throw ConnectionFault.untrustedDevice }
            let urls = try await chatFiles.pullRemoteSelection(credentials: config, attachment: .init(room: scope.room, message: id))
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
        guard loadSavedHosts else { return }
        do {
            if let data = try PairingStore.readData("mac-client-hosts") { hosts = try JSONDecoder().decode([MacSavedHost].self, from: data) }
        } catch { self.error = "无法读取最近设备：" + error.localizedDescription }
        network.configure(service: hosts.first.flatMap { URL(string: $0.address) } ?? ShortPairing.service, active: false)
    }

    let chat = ProjectChatClient()
    private let chatFiles = FileTransferClient(receivedRoot: FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ForConnect", isDirectory: true))
    func openChat(_ host: MacSavedHost?) {
        if chat.hostID != host?.id { chatFiles.disconnect() }
        chat.connect(host.flatMap { try? credentials(for: $0.hostID) })
        if let host { UserDefaults.standard.set(host.id, forKey: "chat.macHost") }
    }
    private var pairingInProgress = false
    @discardableResult func pair(_ text: String, connectNow: Bool = false) -> Bool {
        if let code = ShortPairing.code(from: text) {
            guard !pairingInProgress else { return false }
            pairingInProgress = true
            error = nil; status = "正在核验配对码"
            Task { [weak self] in
                defer { self?.pairingInProgress = false }
                do { let resolved = try await ShortPairing.resolve(code); guard let self else { return }; _ = self.pair(resolved, connectNow: connectNow) }
                catch { self?.error = error.localizedDescription; self?.status = "配对未完成" }
            }
            return true
        }
        do {
            let offer = try RelayPairing.decode(text.trimmingCharacters(in: .whitespacesAndNewlines))
            let existing = try credentials(for: offer.host.id)
            let key: P256.Signing.PrivateKey
            if let existing, existing.device.hostID == offer.host.id { key = try existing.signingKey }
            else { key = P256.Signing.PrivateKey() }
            let device = RelayDevice(name: Host.current().localizedName ?? "Mac", publicKey: key.publicKey.x963Representation, hostID: offer.host.id)
            let credentials = RelayCredentials(service: offer.service, device: device, privateKey: key.rawRepresentation, hostPublicKey: offer.host.publicKey,
                                               enrollment: RelayPairing.enrollmentToken(for: offer.token), pairingSecret: offer.token)
            try PairingStore.write(credentials, account: "mac-client-" + offer.host.id)
            let host = MacSavedHost(address: offer.service.absoluteString, name: offer.host.name, hardwareModel: offer.host.hardwareModel, hostID: offer.host.id)
            hosts.removeAll { $0.hostID == host.hostID }
            hosts.insert(host, at: 0)
            try PairingStore.writeData(JSONEncoder().encode(hosts), account: "mac-client-hosts")
            focusedHostID = host.hostID
            error = nil
            if connectNow { connect(host) }
            else { openChat(host); status = "已配对 \(host.name)" }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func forget(_ host: MacSavedHost) {
        if chat.hostID == host.id { openChat(nil) }
        if selected?.hostID == host.hostID { disconnect() }
        hosts.removeAll { $0.hostID == host.hostID }
        if focusedHostID == host.hostID { focusedHostID = nil }
        do { try PairingStore.writeData(JSONEncoder().encode(hosts), account: "mac-client-hosts") }
        catch { self.error = error.localizedDescription }
    }

    func connect(_ host: MacSavedHost) {
        let clickedAt = ProcessInfo.processInfo.systemUptime
        disconnect()
        hosts.removeAll { $0.id == host.id }; hosts.insert(host, at: 0)
        do { try PairingStore.writeData(JSONEncoder().encode(hosts), account: "mac-client-hosts") }
        catch { self.error = error.localizedDescription; return }
        ending = false; wantConnection = true; recoveryPlan = DesktopRecoveryPlan(); activeTransportMode = requestedTransportMode.initialAttempt
        logicalSessionID = UUID(); network.begin(logicalSessionID, service: URL(string: host.address))
        connectionBegan = clickedAt; firstPictureMS = nil; connectionEvents = []
        connectionProgress("连接信令服务", "正在联系远端 Mac")
        connectionState.begin()
        selected = host; focusedHostID = host.hostID; activeCompression = compression; supportsCompression = false
        applyExperience(); activeCompression = compression
        error = nil
        status = "正在连接 \(host.name)"
        do {
            guard let config = try credentials(for: host.hostID), config.device.hostID == host.hostID,
                  let publicKey = config.hostPublicKey else { throw ConnectionFault.unavailable("请重新粘贴这台 Mac 的配对链接。") }
            let transport = RelayTransport(credentials: config, endpoint: "desktop")
            self.transport = transport

            let session = RelaySession(transport: transport, peerID: config.device.hostID, peerEndpoint: "desktop", peerKey: publicKey, pairingToken: config.pairingSecret)
            signalSession = session
            transport.onReady = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                self.connectionProgress("确认设备身份", "正在验证已配对的远端 Mac")
                do { try self.saveCredentials(transport.credentials, hostID: host.hostID); session.begin() }
                catch { self.fail(error.localizedDescription) }
            }
            transport.onICE = { [weak self, weak transport] servers in
                guard let self, let transport, self.transport === transport else { return }
                self.rtc?.updateICEServers(self.activeTransportMode.iceServers(from: servers))
            }
            transport.onMessage = { [weak self, weak session, weak transport] message in
                guard let self, let transport, self.transport === transport else { return }

                if message.type == "offline" { self.status = "对方 Mac 暂时离线"; self.connectionProgress("远端暂时离线", "正在等待已配对的 Mac 恢复在线") }
                session?.receive(message)
            }
            session.onReady = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                let wire = DesktopSignal(session: session, device: .init(id: config.device.hostID, name: host.name, publicKey: publicKey))
                let old = self.wire; self.wire = nil; old?.cancel()
                self.wire = wire; self.lastSignal = Date()
                wire.onMessage = { [weak self, weak wire] message in
                    guard let self, self.wire === wire else { return }
                    self.lastSignal = Date(); self.receive(message)
                }
                wire.onClose = { [weak self, weak wire] reason in
                    guard let self, self.wire === wire else { return }
                    self.wire = nil; self.rtc?.setSignalingAvailable(false); self.connectionState.signaling(available: false)
                    if let reason { self.error = reason }
                    self.status = self.connected ? "桌面保持连接，正在恢复连接服务" : "正在恢复连接"
                }
            }
            session.onError = { [weak self, weak transport] message in
                guard let self, self.transport === transport else { return }; self.error = message
            }
            transport.onPermanentError = { [weak self, weak transport] message in
                guard let self, self.transport === transport else { return }; self.fail(message)
            }
            transport.onDisconnect = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                self.wire?.cancel(); session.reset(); self.rtc?.setSignalingAvailable(false); self.connectionState.signaling(available: false)
                self.status = self.connected ? "桌面保持连接，正在恢复连接服务" : "正在重新连接服务"
            }
            transport.start(); startTimer(); startTextSync()
        } catch { fail(error.localizedDescription) }
    }

    private func saveCredentials(_ value: RelayCredentials, hostID: String) throws {
        try PairingStore.write(value, account: "mac-client-" + hostID)
    }
    private func credentials(for hostID: String) throws -> RelayCredentials? {
        if let saved = try PairingStore.read("mac-client-" + hostID, as: RelayCredentials.self) { return saved }
        let legacy = try PairingStore.read("mac-client", as: RelayCredentials.self)
        return legacy?.device.hostID == hostID ? legacy : nil
    }

    private func applyExperience() {
        let target = DesktopExperiencePolicy.target(hot: network.hot)
        let changed = quality != target.quality || frameRate != target.frameRate
        quality = target.quality; frameRate = target.frameRate; compression = target.compression
        if changed, sessionID != nil { updateQuality() }
    }
    func diagnosticJSON() -> String {
        let report = DesktopDiagnosticReport(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown", state: connectionState, stats: statistics)
        return (try? report.json()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    private func updateQuality() {
        guard sessionID != nil, wire?.ready == true else { qualityStatus = "连接恢复后应用"; return }
        let id = UUID(); pendingQuality = id; qualityDeadline = Date().addingTimeInterval(8)
        qualityStatus = "正在应用…"
        wire?.send(.quality(quality, frameRate: frameRate, requestID: id, experience: supportsExperience ? .automatic : nil))
    }
    func shortcut(_ hid: UInt16, modifiers: KeyModifiers) {
        sendInput(.key(hid: hid, down: true, modifiers: modifiers, isRepeat: false))
        sendInput(.key(hid: hid, down: false, modifiers: modifiers, isRepeat: false))
        // Keep this release behind a paste acknowledgement; lifecycle cancellation
        // uses releaseInputs() instead.
        if let sessionID, let rtc {
            sequence += 1; rtc.send(.input(.init(sessionID: sessionID, sequence: sequence, event: .releaseAll, pointerSequence: pointerSequence, hostTime: latestHostTime)))
        }
    }
    func takeOver() { busyDevice = nil; wire?.send(.start(sessionRequest(takeover: true))) }
    private func startTimer() {
        timer?.invalidate()
        let transport = self.transport
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak transport] _ in
            Task { @MainActor in
                guard let self, let transport, self.transport === transport else { return }
                if self.wire == nil, self.transport?.ready == true { self.signalSession?.begin() }
                self.wire?.send(.ping); self.rtc?.send(.heartbeat)
                if self.wire != nil, Date().timeIntervalSince(self.lastSignal) > 15 { self.lastSignal = Date(); self.transport?.reconnectSoon() }
                switch self.watchdog?.poll(now: ProcessInfo.processInfo.systemUptime, signalingReady: self.wire?.ready == true) ?? .none {
                case .none: break
                case .restartICE:

                    self.releaseInputs(); self.connectionState.waitForMedia(.media)
                    self.recovering = true; self.connected = false; self.status = self.watchdog?.repairStatus ?? "正在恢复桌面连接"
                    if self.supportsResumption, let id = self.sessionID { self.wire?.send(.start(self.sessionRequest(resume: id, restartICE: true))) }
                    else { self.rebuildMedia("正在重新建立画面连接") }
                case .rebuildSession: self.rebuildMedia("正在通过服务器恢复画面")
                }
                if let deadline = self.sessionStartDeadline, Date() > deadline, self.wire?.ready == true {
                    self.sessionStartDeadline = nil; self.rebuildMedia("主机准备超时，正在重试")
                }
                if let deadline = self.qualityDeadline, Date() > deadline {
                    self.qualityDeadline = nil; self.qualityStatus = "主机尚未确认，请重试或更新主机"
                }
                if self.rtc == nil { self.network.pauseRates() }
                let current = self.rtc
                current?.statistics { [weak self, weak current] stats in
                    guard let self, let current, self.rtc === current else { return }
                    let progressed = (stats.media?.frames ?? 0) > 0 && stats.media?.frames != self.statistics.media?.frames
                    self.network.observe(stats, signaling: self.wire?.traffic)
                    self.statistics = stats
                    self.watchdog?.observe(frames: stats.media?.frames ?? 0, now: ProcessInfo.processInfo.systemUptime)
                    if progressed, self.firstPictureMS != nil {
                        self.connectionState.receivedFrame()
                        if !self.connected, self.supportsInteractiveV2 { self.rtc?.send(.decodedFrame) }
                        self.recoveryPlan.healthy(now: ProcessInfo.processInfo.systemUptime, path: stats.media?.transportMode)
                        if !self.connected || self.recovering { self.error = nil }
                        self.hostUpdateDeadline = nil; self.connected = true; self.recovering = false; self.status = "正在控制 " + (self.selected?.name ?? "Mac")
                    }
                }
            }
        }
    }
    func openMissionControl() {
        guard connected, connectionState.acceptsInput else { return }
        if supportsMissionControl, let sessionID {
            rtc?.send(.openMissionControl(sessionID: sessionID, hostTime: latestHostTime ?? 0))
        } else {
            // Older Hosts accept HID events. Send the physical Control transition too.
            sendInput(.key(hid: 224, down: true, modifiers: .control, isRepeat: false))
            shortcut(82, modifiers: .control)
        }
    }
    func copyRemote() { error = nil; shortcut(6, modifiers: .command) }
    func pasteClipboard() {
        guard connected, !preparingClipboard else { return }
        guard rtc?.isTransferringClipboard != true else { error = "正在传输上一条文字，请稍后再粘贴。"; return }
        let files = MacClipboardStream.files
        let text = NSPasteboard.general.string(forType: .string)
        if !files.isEmpty, text?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            error = "文件请用「传输列表」发送，不能使用快捷键。"
            return
        }
        guard let text, !text.isEmpty else { error = "剪贴板中没有可粘贴的文本。"; return }
        deliverText(text, paste: true)
    }
    private func deliverText(_ text: String, paste: Bool) {
        guard connected, let session = rtc, !preparingClipboard else { return }
        if !paste, session.isTransferringClipboard { return }
        lastPushedText = text
        do {
            let chunks = try ClipboardAssembler.splitContent(.text(text), chunkBytes: supportsInteractiveV2 ? 4096 : 24_576, peerFileByteLimit: peerFileByteLimit)
            if paste {
                preparingClipboard = true
                session.beginClipboardBarrier(chunks) { [weak self] in
                    guard let self, self.rtc === session, self.connected else { return }
                    self.sendingPaste = true
                    self.shortcut(25, modifiers: .command)
                    self.sendingPaste = false
                }
                preparingClipboard = false
            } else {
                chunks.forEach { session.send(.clipboard($0)) }
            }
        } catch { self.error = error.localizedDescription; preparingClipboard = false }
    }
    private func startTextSync() {
        textSync?.invalidate()
        observedLocalChange = NSPasteboard.general.changeCount
        textSync = Timer.scheduledTimer(withTimeInterval: 0.35, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pushLocalText() }
        }
    }
    private func pushLocalText() {
        guard connected, !preparingClipboard, !sendingPaste, rtc?.isTransferringClipboard != true else { return }
        let change = NSPasteboard.general.changeCount
        guard change != observedLocalChange else { return }
        observedLocalChange = change
        guard MacClipboardStream.files.isEmpty,
              let text = NSPasteboard.general.string(forType: .string),
              !text.isEmpty, text != lastPushedText else { return }
        deliverText(text, paste: false)
    }
    private func receiveControl(_ message: SessionMessage) {
        switch message {
        case .terminal(let id, let record): remoteTerminal.receiveClient(id, record: record)
        case .statistics(let value):
            if let health = value.health {
            watchdog?.observeHost(health, now: ProcessInfo.processInfo.systemUptime)
            if health.failure == .codec { rebuildMedia("主机编码不可用，正在切换兼容画面", failure: .codec) }
        }
        case .heartbeat: watchdog?.observeHeartbeat(now: ProcessInfo.processInfo.systemUptime)
        case .updatingHost: hostUpdateDeadline = Date().addingTimeInterval(240); status = "Host 正在更新，完成后自动重连"; sessionStartDeadline = Date().addingTimeInterval(180)
        case .cursor(let cursor):
            if !supportsInteractiveV2 || cursor.imagePNG == nil,
               (cursor.hostTime ?? 0) >= (latestHostTime ?? 0) { latestHostTime = cursor.hostTime }
            if let data = cursor.imagePNG, let image = NSImage(data: data) {
                image.size = NSSize(width: max(1, cursor.width), height: max(1, cursor.height))
                remoteCursor = NSCursor(image: image, hotSpot: NSPoint(x: cursor.hotX, y: cursor.hotY))
            }
        case .fileStream(let id, let frame):
            if case .cancel = frame, requestedDownload == id { endDownload(); transferStatus = "未取回文件" }
            do { try fileStream?.receive(id, frame) } catch { self.error = error.localizedDescription }
        case .fileReceipt(let id, let n, let ok): fileStream?.acknowledge(id, n, ok)
        case .clipboard(let chunk):
            do {
                guard chunk.files != true else {
                    self.error = "文件请使用「传输文件」或「传输列表」，不能通过复制粘贴传输。"
                    return
                }
                if let content = try clipboard.appendContent(chunk) {
                    try ClipboardBridge.install(content)
                    if case .text(let text) = content { lastPushedText = text }
                    observedLocalChange = NSPasteboard.general.changeCount
                    if supportsInteractiveV2 { rtc?.send(.clipboardAcknowledged(chunk.id)) }
                }
            } catch { self.error = error.localizedDescription }
        case .status(let value): error = value
        default: break
        }
    }

    func setPlacement(_ value: DesktopPlacement) {
        guard placement != value else { return }
        guard !wantConnection || (connected && !recovering && wire?.ready == true) else { qualityStatus = "连接恢复后，可切换显示器。"; return }
        placement = value
        guard sessionID != nil else { return }
        restartForSettings("正在切换显示器")
    }
    private func restartForSettings(_ reason: String) {
        releaseInputs(); endDownload(); fileStream?.close(); fileStream = nil; remoteTerminal.close(); rtc?.close(); rtc = nil; sessionID = nil; watchdog = nil
        connectionState.waitForMedia(.media)
        connected = false; recovering = true; sessionStartDeadline = Date().addingTimeInterval(25)
        status = reason
        wire?.send(.start(sessionRequest()))
    }

    func disconnect() {
        desktopAccess.cancel()
        guard !ending else { return }
        connectionState.stop()
        network.finish()
        ending = true; wantConnection = false
        releaseInputs()
        wire?.send(.end)
        exitRemoteFullscreen()
        tearDown()
        status = "已断开"
        connected = false
    }

    func releaseInputs() {
        inputGeneration += 1
        pointerSettleTask?.cancel(); pointerSettleTask = nil
        guard let sessionID, let rtc else { return }
        sequence += 1; rtc.releaseInputs(.init(sessionID: sessionID, sequence: sequence, event: .releaseAll, pointerSequence: pointerSequence, hostTime: latestHostTime))
    }
    func sendInput(_ event: InputEvent) {
        guard (connected && connectionState.acceptsInput) || event == .releaseAll else { return }
        if event == .releaseAll { releaseInputs(); return }
        // Stamp the paste shortcut only after the remote pasteboard is ready.
        if !sendingPaste, case .key(25, let down, let modifiers, let repeated) = event, modifiers.contains(.command) {
            if down && !repeated { pasteClipboard() }; return
        }
        guard let id = sessionID, let rtc else { return }
        if case .move(let point) = event {
            lastPointer = point
            pointerSettleTask?.cancel()
            pointerSettleTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(80)) } catch { return }
                guard let self, self.connected, let sessionID = self.sessionID else { return }
                self.pointerSequence += 1
                self.rtc?.send(.input(.init(sessionID: sessionID, sequence: self.pointerSequence, event: .move(self.lastPointer), hostTime: self.latestHostTime)))
            }
            pointerSequence += 1
            rtc.send(.input(.init(sessionID: id, sequence: pointerSequence, event: event, hostTime: latestHostTime)), lossy: true)
        } else {
            sequence += 1
            rtc.send(.input(.init(sessionID: id, sequence: sequence, event: event, pointerSequence: pointerSequence, hostTime: latestHostTime)))
        }
    }

    private func receive(_ message: SignalMessage) {
        switch message {
        case .lockedUse(let message): desktopAccess.receive(message)
        case .authenticated(let capabilities):
            connectionProgress("准备远端桌面", "身份已确认，正在连接桌面")
            guard capabilities.directMediaOnly == true else { fail("请更新远端 Host。"); return }
            activeTransportMode = .direct
            connectionState.signaling(available: true)
            if capabilities.updatePending == true { hostUpdateDeadline = Date().addingTimeInterval(240) }
            if let deadline = hostUpdateDeadline, deadline > Date(), (!capabilities.screenCapture || !capabilities.accessibility) {
                status = "Host 正在更新或回滚，等待重新连接"
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(3))
                    guard let self, self.wantConnection else { return }
                    self.transport?.reconnectSoon()
                }
                return
            }
            do {
                guard capabilities.screenCapture else { throw ConnectionFault.unavailable("请在对方 Mac 的系统设置 → 隐私与安全性 → 屏幕录制中允许 ForConnect。") }
                guard capabilities.accessibility else { throw ConnectionFault.unavailable("请在对方 Mac 的系统设置 → 隐私与安全性 → 辅助功能中允许 ForConnect。") }
                if placement == .extend, !capabilities.virtualDisplay { throw ConnectionFault.unavailable("对方 Mac 不能创建拓展显示器。") }
                supportsResumption = capabilities.sessionResumption == true
                supportsCompression = capabilities.compressionSelection == true
                supportsExperience = capabilities.desktopExperience == true
                supportsInteractiveV2 = capabilities.interactiveChannelsV2 == true
                supportsClipboardFiles = supportsInteractiveV2 && capabilities.clipboardFiles == true
                peerFileByteLimit = capabilities.clipboardFileByteLimit ?? ProtocolLimits.legacyClipboardFileBytes
                supportsStreaming = supportsClipboardFiles && capabilities.clipboardStreaming == true
                supportsMissionControl = capabilities.opensMissionControl == true
                supportsRemoteTerminal = capabilities.remoteTerminalV1 == true
                supportsHEVC = capabilities.codecs?.contains("H265") == true
                sessionStartDeadline = Date().addingTimeInterval(25)
                if supportsResumption, let id = sessionID, rtc != nil { wire?.send(.start(sessionRequest(resume: id, restartICE: !connected))) }
                else if let wire, let transport {
                    let handled = desktopAccess.negotiate(capabilities: capabilities, wire: wire,
                        hostID: wire.device.id, deviceID: transport.credentials.device.id, request: sessionRequest(),
                        status: { [weak self] in self?.status = $0 },
                        start: { [weak self] in self?.status = "正在准备桌面"; self?.sessionStartDeadline = Date().addingTimeInterval(25) },
                        failure: { [weak self] in self?.fail($0, failure: .permission) },
                        disconnect: { [weak self] in self?.disconnect() })
                    if handled { sessionStartDeadline = nil } else { status = "正在准备桌面"; wire.send(.start(sessionRequest())) }
                }
            } catch { fail(error.localizedDescription) }
        case .started(let id):
            sessionStartDeadline = nil
            if id == sessionID, let rtc { rtc.setSignalingAvailable(true); updateQuality(); return }
            recoveryTask?.cancel(); recoveryTask = nil
            watchdog = DesktopMediaWatchdog(now: ProcessInfo.processInfo.systemUptime)
            connected = false; pendingQuality = nil; qualityDeadline = nil
            sessionID = id; latestHostTime = nil
            sequence = 0
            pointerSequence = 0
            remoteTerminal.close(); rtc?.close()
            let servers = activeTransportMode.iceServers(from: transport?.ice ?? [])
            let session = RTCSession(host: false, iceServers: servers, transmitAudio: false, interactiveV2: supportsInteractiveV2)
            rtc = session
            fileStream?.close(); fileStream = supportsStreaming ? MacClipboardStream(session) : nil
            fileStream?.acceptClipboardFiles = false
            fileStream?.onSnapshot = { [weak self] snapshot in self?.applyTransfer(snapshot) }
            fileStream?.acceptDownloads = { [weak self] id, _ in
                guard let self, self.requestedDownload == id else { return false }
                self.downloadDeadline?.cancel(); return true
            }
            fileStream?.downloaded = { [weak self] id, _ in
                if self?.requestedDownload == id { self?.endDownload() }
            }
            fileStream?.failed = { [weak self] id in
                self?.failTransfer(id, "传输已中断")
                if self?.requestedDownload == id { self?.endDownload(); self?.transferStatus = "传输已中断" }
            }
            fileStream?.progress = { [weak self] in self?.transferStatus = $0 }
            transferStatus = ""
            let generation = connectionState.replaceMedia()
            session.onCodecFailure = { [weak self] in
                guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }
                self.rebuildMedia("HEVC 不可用，正在切换兼容画面", failure: .codec)
            }
            session.onSignal = { [weak self] message in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.wire?.send(message) }
            session.onMessage = { [weak self] message in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.receiveControl(message) }
            session.onVideo = { [weak self] track in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.video = track }
            session.onError = { [weak self] reason in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.rebuildMedia(reason) }
            session.onState = { [weak self] state in
                guard self?.sessionID == id, self?.connectionState.accepts(generation) == true else { return }
                if state == .connected { self?.connectionProgress("等待桌面首帧", "视频通道已连接，正在接收并显示第一帧") }
                if state == .failed { self?.rebuildMedia("正在恢复媒体路径") }
                else if state == .disconnected { self?.remoteTerminal.close(); self?.releaseInputs(); self?.connectionState.waitForMedia(.network); self?.recovering = true; self?.connected = false; self?.status = "网络变化，正在恢复" }
            }
            status = "正在接收桌面"
        case .sdp(let type, let value): rtc?.receiveSDP(type: type, value: value)
        case .ice(let sdp, let mid, let index): rtc?.addICE(sdp: sdp, mid: mid, index: index)
        case .quality(let value, let rate, let requestID, _):
            guard requestID == pendingQuality else { return }
            quality = value; frameRate = rate ?? VideoFrameRate(rawValue: value.fps)!
            pendingQuality = nil; qualityDeadline = nil; qualityStatus = "已应用"
        case .busy(let name): sessionStartDeadline = nil; watchdog = nil; busyDevice = name; status = "对方正在使用中"
        case .status(let value): error = value
        case .end: disconnect(); status = "对方结束了会话"
        case .error(let reason, let failure): fail(reason, failure: failure ?? .media)
        default: break
        }
    }

    private var activeTransportMode: DesktopTransportMode = .direct
    private func sessionRequest(takeover: Bool = false, resume: UUID? = nil, restartICE: Bool? = nil) -> SessionRequest {
        let screen = NSScreen.main?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let width = min(2048, max(640, Int(screen.width)))
        let height = min(1536, max(480, Int(screen.height)))
        var request = SessionRequest(takeover: takeover, display: .init(logicalWidth: width, logicalHeight: height, hiDPI: true, quality: quality, frameRate: frameRate), transportMode: activeTransportMode, placement: placement, resumeSessionID: resume, restartICE: restartICE, freshInput: true, compression: supportsCompression ? ((activeCompression == .automatic || activeCompression == .hevc) && !supportsHEVC ? .compatible : activeCompression) : nil)
        request.directMediaOnly = activeTransportMode == .direct

        request.experienceMode = supportsExperience ? .automatic : nil


        request.connectionBudgetMS = 10000
        request.clipboardStreaming = supportsStreaming
        request.explicitFileTransfer = true
        request.clipboardFileByteLimit = ProtocolLimits.clipboardFileBytes
        request.clipboardFiles = supportsClipboardFiles; request.interactiveChannelsV2 = supportsInteractiveV2; request.logicalSessionID = logicalSessionID
        return request
    }

    private func rebuildMedia(_ reason: String, failure: DesktopFailureReason = .network) {
        guard wantConnection, recoveryTask == nil else { return }
        let next = recoveryPlan.failed(requested: requestedTransportMode, available: transport?.ice ?? [], current: statistics.media?.transportMode)
        activeCompression = DesktopExperiencePolicy.fallback(activeCompression, reason: failure)
        connectionState.recover(failure)
        activeTransportMode = next.mode; recovering = true; connected = false; status = reason
        connectionProgress("重新建立桌面连接", "正在重新协商画面；已等待时间继续累计")
        releaseInputs(); endDownload(); fileStream?.close(); fileStream = nil; remoteTerminal.close(); rtc?.close(); rtc = nil; sessionID = nil; watchdog = nil; sessionStartDeadline = nil
        recoveryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.delay))
            guard !Task.isCancelled, let self, self.wantConnection else { return }
            self.recoveryTask = nil
            if self.wire?.ready == true { self.sessionStartDeadline = Date().addingTimeInterval(25); self.wire?.send(.start(self.sessionRequest())) }
            else if self.transport?.ready == true { self.transport?.reconnectSoon() }
        }
    }
    private func tearDown() {
        recoveryTask?.cancel(); recoveryTask = nil; watchdog = nil; sessionStartDeadline = nil; recovering = false; signalSession = nil
        timer?.invalidate(); timer = nil; textSync?.invalidate(); textSync = nil
        clipboard.reset(); pendingQuality = nil; qualityDeadline = nil
        remoteCursor = .arrow; statistics = SessionStatistics()
        let oldWire = wire; wire = nil; oldWire?.cancel()
        let oldTransport = transport; transport = nil; oldTransport?.stop()
        endDownload(); fileStream?.close(); fileStream = nil; remoteTerminal.close(); rtc?.close(); rtc = nil; video = nil; sessionID = nil
        interruptTransfers()
    }

    private func fail(_ reason: String, failure: DesktopFailureReason = .media) { disconnect(); connectionState.fail(failure); error = reason; status = "连接需要处理"; ending = false }

    func uploadLocalFiles(_ urls: [URL]) {
        guard connected, let stream = fileStream else { error = "请先连接远端 Mac。"; return }
        guard !urls.isEmpty else { return }
        let id = UUID()
        let names = urls.map(\.lastPathComponent)
        recordTransfer(MacFileTransfer(id: id, direction: .toRemote, names: names, bytes: 0, total: 0, phase: .active))
        error = nil
        Task { [weak self, weak stream] in
            guard let stream else {
                self?.failTransfer(id, "传输已中断")
                return
            }
            do { try await stream.send(urls, downloadID: id) }
            catch {
                guard let self else { return }
                self.error = error.localizedDescription
                self.failTransfer(id, error.localizedDescription)
            }
        }
    }
    func enterRemoteFullscreen() {
        guard connected, !recovering, !remoteFullscreen else { return }
        remoteFullscreen = true
        DispatchQueue.main.async { [weak self] in
            guard let self, self.remoteFullscreen else { return }
            self.openFullscreenWindow?()
        }
    }
    func exitRemoteFullscreen() {
        guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "forconnection.remote-fullscreen" }) else {
            remoteFullscreen = false
            return
        }
        window.close()
    }
    private func recordTransfer(_ item: MacFileTransfer) {
        transfers.removeAll { $0.id == item.id }
        transfers.insert(item, at: 0)
        if transfers.count > 40 { transfers.removeLast(transfers.count - 40) }
    }
    private func applyTransfer(_ snapshot: MacStreamSnapshot) {
        let direction: MacFileTransfer.Direction = snapshot.outgoing ? .toRemote : .toThisMac
        let phase: MacFileTransfer.Phase
        if let message = snapshot.message, !snapshot.finished { phase = .failed(message) }
        else if snapshot.finished { phase = .finished }
        else { phase = .active }
        if let index = transfers.firstIndex(where: { $0.id == snapshot.id }) {
            if !snapshot.names.isEmpty { transfers[index].names = snapshot.names }
            transfers[index].bytes = snapshot.bytes
            transfers[index].total = max(snapshot.total, transfers[index].total)
            if case .failed = transfers[index].phase, snapshot.message == nil, !snapshot.finished { return }
            transfers[index].phase = phase
        } else {
            recordTransfer(MacFileTransfer(id: snapshot.id, direction: direction, names: snapshot.names, bytes: snapshot.bytes, total: snapshot.total, phase: phase))
        }
        if case .failed(let message) = phase { transferStatus = message }
        else if snapshot.finished { transferStatus = direction == .toThisMac ? "文件已保存到下载" : "已保存到远端下载" }
    }
    private func failTransfer(_ id: UUID, _ message: String) {
        guard let index = transfers.firstIndex(where: { $0.id == id }), case .active = transfers[index].phase else { return }
        transfers[index].phase = .failed(message)
        transferStatus = message
    }
    private func interruptTransfers() {
        for index in transfers.indices {
            if case .active = transfers[index].phase { transfers[index].phase = .failed("连接已断开") }
        }
    }
}

// Use AppKit's native window and green-button fullscreen behavior for both roles.
@MainActor func configureNativeMacWindow(_ window: NSWindow, allowsFullScreen: Bool = true) {
    window.styleMask.formUnion([.titled, .closable, .miniaturizable, .resizable])
    window.titlebarAppearsTransparent = false
    window.backgroundColor = .windowBackgroundColor
    window.isOpaque = true
    window.toolbarStyle = .unified
    window.titlebarSeparatorStyle = .line
    var behavior = window.collectionBehavior
    behavior.subtract([.fullScreenNone, .fullScreenAuxiliary, .fullScreenPrimary])
    behavior.formUnion(allowsFullScreen ? [.fullScreenPrimary, .managed] : [.fullScreenAuxiliary, .managed])
    window.collectionBehavior = behavior
}

@MainActor final class MacClientFullscreen: ObservableObject {
    @Published private(set) var active = false
    private weak var window: NSWindow?
    private var tokens: [NSObjectProtocol] = []

    func attach(_ window: NSWindow) {
        guard self.window !== window else { return }
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        self.window = window
        configureNativeMacWindow(window)
        let names: [(Notification.Name, Bool)] = [
            (NSWindow.didEnterFullScreenNotification, true),
            (NSWindow.didExitFullScreenNotification, false),
        ]
        for (name, entered) in names {
            tokens.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.active = entered }
            })
        }
        active = window.styleMask.contains(.fullScreen)
    }

    func toggle() { window?.toggleFullScreen(nil) }

    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

struct MacClientWindowProbe: NSViewRepresentable {
    var onWindow: (NSWindow) -> Void
    func makeNSView(context: Context) -> Probe { Probe(onWindow: onWindow) }
    func updateNSView(_ view: Probe, context: Context) { view.onWindow = onWindow }
    final class Probe: NSView {
        var onWindow: (NSWindow) -> Void
        init(onWindow: @escaping (NSWindow) -> Void) { self.onWindow = onWindow; super.init(frame: .zero) }
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.onWindow(window)
            }
        }
        override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            guard let window else { return }
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window else { return }
                self.onWindow(window)
            }
        }
    }
}

struct MacClientCommandBridge {
    var enabled: Bool
    var canLock: Bool
    var canTerminal: Bool
    var copy: () -> Void
    var paste: () -> Void
    var missionControl: () -> Void
    var disconnect: () -> Void
    var switchApps: () -> Void
    var switchInput: () -> Void
    var spotlight: () -> Void
    var lock: () -> Void
    var terminal: () -> Void
}

private struct MacClientCommandBridgeKey: FocusedValueKey {
    typealias Value = MacClientCommandBridge
}

extension FocusedValues {
    var macClientCommands: MacClientCommandBridge? {
        get { self[MacClientCommandBridgeKey.self] }
        set { self[MacClientCommandBridgeKey.self] = newValue }
    }
}

struct MacClientCommands: Commands {
    @FocusedValue(\.macClientCommands) private var bridge
    var body: some Commands {
        CommandMenu("控制") {
            Button("远程终端") { bridge?.terminal() }.disabled(bridge?.canTerminal != true)
            Button("复制文字") { bridge?.copy() }.disabled(bridge?.enabled != true)
            Button("粘贴文字") { bridge?.paste() }.disabled(bridge?.enabled != true)
            Button("远端调度中心") { bridge?.missionControl() }.disabled(bridge?.enabled != true)
            Divider()
            Button("切换远端应用") { bridge?.switchApps() }.disabled(bridge?.enabled != true)
            Button("远端切换输入法") { bridge?.switchInput() }.disabled(bridge?.enabled != true)
            Button("远端搜索") { bridge?.spotlight() }.disabled(bridge?.enabled != true)
            Divider()
            Button("锁定 Mac") { bridge?.lock() }.disabled(bridge?.canLock != true || bridge?.enabled != true)
            Button("断开") { bridge?.disconnect() }.disabled(bridge == nil)
        }
    }
}

enum MacSidebarPick: Hashable {
    case localChat
    case messages
    case local
    case host(String)
    case client(String)
}

struct MacClientScreen: View {
    @ObservedObject var hostModel: HostModel
    @ObservedObject var model: MacClientModel
    @Environment(\.openWindow) private var openWindow
    @State private var selection: MacSidebarPick?
    @State private var showsSettings = false
    @State private var showsTransfers = false
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    var body: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 220, max: 320)
        } detail: {
            // Keep the detail flexible so content changes don't grow the window's
            // minimum width through the native split view's hosting constraints.
            detail.frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
                .overlay(alignment: .trailing) {
                    if showsSettings {
                        VStack(spacing: 0) {
                            HStack {
                                Text("设置").font(.headline)
                                Spacer()
                                Button { showsSettings = false } label: {
                                    Image(systemName: "xmark")
                                }
                                .buttonStyle(.plain)
                                .help("关闭设置")
                                .accessibilityLabel("关闭设置")
                            }
                            .padding()
                            Divider()
                            if selection == .local || selection == nil {
                                HostSettingsView(model: hostModel)
                            } else {
                                sessionSettings
                            }
                        }
                        .frame(width: 340)
                        .frame(maxHeight: .infinity)
                        .background(Color(nsColor: .windowBackgroundColor))
                        .overlay(alignment: .leading) { Divider() }
                        .shadow(color: .black.opacity(0.08), radius: 3, x: -2)
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .background(Color(nsColor: .controlBackgroundColor))
        .background(RemoteUnlockPrompt(access: model.desktopAccess))
        .frame(minWidth: 960, minHeight: 600)
        .background(MacClientWindowProbe { window in
            configureNativeMacWindow(window, allowsFullScreen: false)
            let showLabels: () -> Void = {
                if let toolbar = window.toolbar { toolbar.displayMode = .iconAndLabel }
            }
            showLabels()
            DispatchQueue.main.async(execute: showLabels)
        })
        .modifier(GamepadSessionModifier(active: model.connected && model.connectionState.acceptsInput && !showsSettings, point: { model.lastPointer }, send: model.sendInput))
        .focusedSceneValue(\.macClientCommands, commandBridge)
        .onAppear {
            if let id = model.focusedHostID { selection = .host(id) }
            else if selection == nil { selection = model.hosts.first(where: { $0.id == UserDefaults.standard.string(forKey: "chat.macHost") }).map { .host($0.id) } ?? .localChat }
            model.openFullscreenWindow = { openWindow(id: "mac-fullscreen") }
        }
        .onChange(of: model.focusedHostID) { _, id in
            if let id { selection = .host(id) }
            else if case .host = selection { selection = .local }
        }
        .onChange(of: model.revealLocalHost) { _, reveal in
            guard reveal else { return }
            selection = .local
            model.revealLocalHost = false
        }
        .onDisappear { model.disconnect() }
        .alert("接管控制", isPresented: Binding(get: { model.busyDevice != nil }, set: { if !$0 { model.busyDevice = nil } })) {
            Button("接管") { model.takeOver() }; Button("取消", role: .cancel) { model.disconnect() }
        } message: { Text("对方 Mac 正由 \(model.busyDevice ?? "另一台设备") 控制。") }
        .toolbar {
            ToolbarItem(placement: .automatic) { NetworkStatusBar(model: model.network) }
            ToolbarItem(placement: .primaryAction) {
                Button { model.openRemoteTerminal() } label: { Label("远程终端", systemImage: "terminal") }
                    .labelStyle(.titleAndIcon)
                    .help(model.supportsRemoteTerminal ? "打开本机终端，命令在对面 Mac 上执行" : "对端需更新以支持远程终端")
                    .disabled(!sessionReady || !model.supportsRemoteTerminal)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.enterRemoteFullscreen() } label: {
                    Label { Text("全屏") } icon: { Image(systemName: "arrow.up.left.and.arrow.down.right") }
                }
                .labelStyle(.iconOnly)
                .help("在新窗口全屏显示远程桌面")
                .disabled(!sessionReady || model.remoteFullscreen)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.disconnect() } label: {
                    Label { Text("断开连接") } icon: { Image(systemName: "xmark.circle") }
                }
                .labelStyle(.iconOnly)
                .disabled(!model.presentsDesktop)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { model.downloadSelection() } label: {
                    Label { Text("传输文件") } icon: { Image(systemName: "square.and.arrow.down") }
                }
                .labelStyle(.iconOnly)
                .help("把远端 Finder 里选中的文件传到这台 Mac。不能使用快捷键。")
                .disabled(!model.canTransferFiles)
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsTransfers.toggle() } label: {
                    Label { Text("传输列表") } icon: { Image(systemName: "list.bullet.rectangle") }
                }
                .labelStyle(.iconOnly)
                .help("查看双向传输进度，或把本机文件发到远端")
                .popover(isPresented: $showsTransfers, arrowEdge: .top) {
                    MacTransferList(model: model).frame(width: 380, height: 440)
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button { showsSettings.toggle() } label: {
                    Label { Text("设置") } icon: { Image(systemName: "slider.horizontal.3") }
                }
                .labelStyle(.iconOnly)
                .help("画面与连接")
            }
        }

    }
    private var sidebar: some View {
        List(selection: $selection) {
            Section("本机") {
                Label("项目聊天", systemImage: "message").tag(MacSidebarPick.localChat)
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("这台 Mac")
                        Text(hostModel.running ? hostModel.status : "主机未开启").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                } icon: {
                    Image(systemName: DeviceIcon.symbol(for: DeviceIcon.localModel))
                }
                .tag(MacSidebarPick.local)
                Label("项目与语音", systemImage: "folder.badge.gearshape").tag(MacSidebarPick.messages)
            }
            Section("主机") {
                if model.hosts.isEmpty {
                    Text("没有已配对的主机").foregroundStyle(.secondary)
                }
                ForEach(model.hosts) { host in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(host.name)
                            if model.connectedHostID == host.hostID, model.connected {
                                Text("已连接").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: DeviceIcon.symbol(for: host.hardwareModel))
                    }
                    .tag(MacSidebarPick.host(host.hostID))
                    .contextMenu {
                        Button("移除", role: .destructive) { model.forget(host) }
                    }
                }
            }
            Section("客户端") {
                if hostModel.pairedDevices.isEmpty {
                    Text("没有已配对的客户端").foregroundStyle(.secondary)
                }
                ForEach(hostModel.pairedDevices) { device in
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                            if hostModel.activeDevice == device.name {
                                Text("正在控制本机").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: DeviceIcon.symbol(for: device.hardwareModel))
                    }
                    .tag(MacSidebarPick.client(device.id))
                    .contextMenu {
                        Button("撤销授权", role: .destructive) { hostModel.revoke(device) }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("设备")
        .safeAreaInset(edge: .bottom) {
            Button { openWindow(id: "mac-pairing") } label: {
                Label("新建配对", systemImage: "plus")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.borderless)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }
    @ViewBuilder private var detail: some View {
        switch selection {
        case .localChat:
            ProjectChatView(chat: hostModel.localChat, hostName: "这台 Mac") { selection = .local }
        case .messages: StudioMessagesView(model: hostModel.messages, phones: hostModel.pairedDevices.filter { $0.hardwareModel?.hasPrefix("iPhone") == true })
        case .local:
            HostPairingPane(model: hostModel)
        case .host(let id):
            if let host = model.hosts.first(where: { $0.hostID == id }) { hostDetail(host) }
            else { emptyDetail }
        case .client(let id):
            if let device = hostModel.pairedDevices.first(where: { $0.id == id }) { clientDetail(device) }
            else { emptyDetail }
        case nil:
            ProjectChatView(chat: hostModel.localChat, hostName: "这台 Mac") { selection = .local }
        }
    }
    private var emptyDetail: some View {
        ContentUnavailableView {
            Label("选择一台设备", systemImage: "desktopcomputer")
        } description: {
            Text("主机可以在这里远程控制。客户端是已授权控制这台 Mac 的设备。")
        } actions: {
            Button("新建配对") { openWindow(id: "mac-pairing") }
        }
    }
    @ViewBuilder private func hostDetail(_ host: MacSavedHost) -> some View {
        if model.remoteFullscreen, model.connectedHostID == host.hostID {
            ZStack {
                Color(nsColor: .windowBackgroundColor)
                Button("退出全屏") { model.exitRemoteFullscreen() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            }
            .navigationTitle(host.name)
            .navigationSubtitle("全屏远程桌面")
        } else if model.presentsDesktop, model.connectedHostID == host.hostID {
            remote(host)
        } else {
            ProjectChatView(chat: model.chat, hostName: host.name) { model.connect(host) }
                .task(id: host.id) { model.openChat(host) }
        }
    }
    private func clientDetail(_ device: DeviceIdentity) -> some View {
        VStack(spacing: 16) {
            Image(systemName: DeviceIcon.symbol(for: device.hardwareModel))
                .font(.system(size: 40)).foregroundStyle(.secondary)
            Text(device.name).font(.title2)
            Text(hostModel.activeDevice == device.name ? "这台设备正在控制本机。" : "这台设备已获授权，可以连接并控制本机。")
                .foregroundStyle(.secondary)
            Button("撤销授权", role: .destructive) { hostModel.revoke(device) }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(device.name)
        .navigationSubtitle("客户端")
    }
    private var commandBridge: MacClientCommandBridge {
        let ready = model.connected && !model.recovering
        return MacClientCommandBridge(
            enabled: ready, canLock: model.desktopAccess.supportsLock, canTerminal: ready && model.supportsRemoteTerminal,
            copy: { model.copyRemote() }, paste: { model.pasteClipboard() },
            missionControl: { model.openMissionControl() }, disconnect: { model.disconnect() },
            switchApps: { model.shortcut(43, modifiers: .command) }, switchInput: { model.shortcut(44, modifiers: .control) },
            spotlight: { model.shortcut(44, modifiers: .command) }, lock: { model.desktopAccess.lockMac() },
            terminal: { model.openRemoteTerminal() })
    }
    private var sessionReady: Bool { model.connected && !model.recovering }
    private func remote(_ host: MacSavedHost) -> some View {
        MacRemoteDesktop(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .overlay {
                if !model.connected {
                    VStack(spacing: 12) {
                        ProgressView(model.connectionPhase)
                        Text(model.connectionDetail).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        TimelineView(.periodic(from: .now, by: 0.1)) { _ in
                            Text(model.connectionElapsed < 5 ? String(format: "已等待 %.1f 秒", model.connectionElapsed) : String(format: "已等待 %.1f 秒 · 超过 5 秒目标，仍在连接", model.connectionElapsed))
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }.padding(20).frame(maxWidth: 380).background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .overlay(alignment: .top) {
                if let error = model.error { Text(error).font(.caption).foregroundStyle(.orange).padding(8).background(Color(nsColor: .windowBackgroundColor), in: Capsule()).padding(.top, 8) }
            }
            .navigationTitle(host.name)
            .navigationSubtitle(model.connected ? (model.transferStatus.isEmpty ? "正在控制" : model.transferStatus) : model.status)
    }
    private var sessionSettings: some View {
        Form {
            Section("体验") {
                LabeledContent("请求上限", value: "\(model.quality.resolutionTitle) · \(model.frameRate.title)")
                LabeledContent("实际输出", value: "\(model.statistics.media?.width ?? 0)×\(model.statistics.media?.height ?? 0) · \(Int(model.statistics.framesPerSecond)) fps")
                Text(model.qualityStatus).font(.caption).foregroundStyle(.secondary)
                Text(model.compressionStatus).font(.caption).foregroundStyle(.secondary)
            }
            Section("显示器") {
                Picker("显示器", selection: Binding(get: { model.placement }, set: model.setPlacement)) {
                    ForEach(DesktopPlacement.allCases) { Text($0.title).tag($0) }
                }
            }
            Section("连接") {
                LabeledContent("当前路径", value: model.statistics.connection)
                NetworkStatusBar(model: model.network)
                Text("\(model.statistics.bitrateMbps, specifier: "%.1f") Mbps · \(model.statistics.media?.codec ?? "协商中")")
                    .font(.caption.monospaced()).foregroundStyle(.secondary)

            }

        }
        .formStyle(.grouped)
        .navigationTitle("设置")
    }
}


struct MacTransferList: View {
    @ObservedObject var model: MacClientModel
    var body: some View {
        NavigationStack {
            Group {
                if model.transfers.isEmpty {
                    ContentUnavailableView {
                        Label("没有传输", systemImage: "doc")
                    } description: {
                        Text("在远端 Finder 选中文件后，点工具栏「传输文件」传到这台 Mac。也可以把本机文件发到远端「下载」。")
                    }
                } else {
                    List(model.transfers) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            Label(item.title, systemImage: item.direction == .toThisMac ? "arrow.down" : "arrow.up")
                            if let fraction = item.fraction, case .active = item.phase {
                                ProgressView(value: fraction)
                            } else if case .active = item.phase {
                                ProgressView()
                            }
                            Text(item.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            .navigationTitle("传输列表")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("添加本机文件") { chooseFiles() }
                        .disabled(!model.canTransferFiles)
                }
            }
        }
    }
    private func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.prompt = "传输"
        panel.message = "这些文件会保存到远端 Mac 的「下载」。"
        guard panel.runModal() == .OK else { return }
        model.uploadLocalFiles(panel.urls)
    }
}

@MainActor final class MacFullscreenController: ObservableObject {
    private weak var window: NSWindow?
    private var tokens: [NSObjectProtocol] = []
    private var closing = false
    func attach(_ window: NSWindow, model: MacClientModel) {
        guard self.window !== window else { return }
        tokens.forEach(NotificationCenter.default.removeObserver)
        tokens.removeAll()
        self.window = window
        window.identifier = NSUserInterfaceItemIdentifier("forconnection.remote-fullscreen")
        configureNativeMacWindow(window, allowsFullScreen: true)
        tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { _ in
            Task { @MainActor in model.remoteFullscreen = false }
        })
        tokens.append(NotificationCenter.default.addObserver(forName: NSWindow.didExitFullScreenNotification, object: window, queue: .main) { [weak self, weak window] _ in
            Task { @MainActor in
                guard let self, let window, !self.closing, model.remoteFullscreen else { return }
                self.closing = true
                window.close()
            }
        })
        if !window.styleMask.contains(.fullScreen) {
            DispatchQueue.main.async { [weak window] in
                guard let window, !window.styleMask.contains(.fullScreen) else { return }
                window.toggleFullScreen(nil)
            }
        }
    }
    deinit { tokens.forEach(NotificationCenter.default.removeObserver) }
}

struct MacFullscreenDesktop: View {
    @ObservedObject var model: MacClientModel
    @StateObject private var fullscreen = MacFullscreenController()
    var body: some View {
        MacRemoteDesktop(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.black)
            .background(MacClientWindowProbe { fullscreen.attach($0, model: model) })
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button { model.openRemoteTerminal() } label: { Label("远程终端", systemImage: "terminal") }
                        .labelStyle(.titleAndIcon)
                        .help("打开本机终端，命令在对面 Mac 上执行")
                        .disabled(!model.connected || model.recovering || !model.supportsRemoteTerminal)
                }
            }
    }
}

struct MacRemoteDesktop: NSViewRepresentable {
    @ObservedObject var model: MacClientModel
    func makeNSView(context: Context) -> MacRemoteView { MacRemoteView(model: model) }
    static func dismantleNSView(_ view: MacRemoteView, coordinator: ()) { view.track = nil }
    func updateNSView(_ view: MacRemoteView, context: Context) { view.track = model.video; view.applyPreferences(cursor: model.remoteCursor) }
}

final class MacRemoteView: NSView {
    private let model: MacClientModel
    var onInput: ((InputEvent) -> Void)?
    private var videoView: DesktopVideoSurface?
    private var desktopSize = CGSize(width: 1440, height: 900)
    private var pointer = DesktopPointerState()
    private var heldKeys = Set<UInt16>()
    private var missionTap: CFMachPort?
    private var keyboardMonitor: Any?
    // AppKit receives shortcuts after Dock; intercept only while this video
    // view owns keyboard focus. Never intercept input injected by our Host.
    private func installMissionTap() {
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        let tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap,
            options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                return MainActor.assumeIsolated {
                    let view = Unmanaged<MacRemoteView>.fromOpaque(context).takeUnretainedValue()
                    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                        if let tap = view.missionTap { CGEvent.tapEnable(tap: tap, enable: true) }
                        return Unmanaged.passUnretained(event)
                    }
                    let key = event.getIntegerValueField(.keyboardEventKeycode)
                    let mods = event.flags.intersection([.maskCommand, .maskShift, .maskControl, .maskAlternate])
                    guard event.getIntegerValueField(.eventSourceUserData) != InputInjector.eventMarker,
                          view.model.connected, view.window?.isKeyWindow == true, view.window?.firstResponder === view,
                          ((key == 160 || key == 99) && mods.isEmpty || key == 126 && mods == .maskControl)
                    else { return Unmanaged.passUnretained(event) }
                    if type == .keyDown && event.getIntegerValueField(.keyboardEventAutorepeat) == 0 { view.model.openMissionControl() }
                    return nil
                }
            }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        if let tap {
            missionTap = tap
            CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, tap, 0), .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)
        }
    }
    private var remoteCursor = NSCursor.arrow
    private var lastPoint = NormalizedPoint(x: 0.5, y: 0.5)
    var track: RTCVideoTrack? {
        didSet {
            guard oldValue !== track else { return }
            releaseInput()
            if let videoView { oldValue?.remove(videoView.sink); videoView.removeFromSuperview() }
            videoView = nil
            guard let track else { return }
            let view = DesktopVideoSurface(frame: videoRect)
            view.onFirstPicture = { [weak model, weak track] in
                guard let model, let track, model.video === track else { return }
                model.firstPictureDisplayed()
            }
            view.sizeChanged = { [weak self] size in
                self?.desktopSize = size
                self?.needsLayout = true
            }
            model.displayDiagnostics = { [weak view, weak track, weak model] in
                guard let track, model?.video === track else { return [:] }
                return view?.diagnostics ?? [:]
            }
            videoView = view
            addSubview(view)
            track.add(view.sink)
        }
    }
    init(model: MacClientModel) {
        self.model = model
        self.onInput = { [weak model] in model?.sendInput($0) }
        super.init(frame: .zero)
        wantsLayer = true; layer?.backgroundColor = NSColor.black.cgColor
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    deinit {
        if let missionTap { CFMachPortInvalidate(missionTap) }
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor) }
        NotificationCenter.default.removeObserver(self)
    }
    override var acceptsFirstResponder: Bool { true }
    // The Metal renderer is display-only. AppKit must deliver wheel and pointer
    // events to this input view, even when the renderer covers the whole desktop.
    override func hitTest(_ point: NSPoint) -> NSView? {
        super.hitTest(point) == nil ? nil : self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        if let keyboardMonitor { NSEvent.removeMonitor(keyboardMonitor); self.keyboardMonitor = nil }
        if let missionTap { CFMachPortInvalidate(missionTap); self.missionTap = nil }
        guard let window else { model.focused = false; releaseInput(); return }
        installMissionTap()
        keyboardMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
            guard let self, self.consumeRemoteKeyboardEvent(event) else { return event }
            return nil // One owner; do not dispatch again through AppKit/IME.
        }
        window.acceptsMouseMovedEvents = true
        window.makeFirstResponder(self)
        for name in [NSWindow.didResignKeyNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(windowFocusChanged), name: name, object: window)
        }
        model.focused = window.isKeyWindow
    }
    @objc private func windowFocusChanged() {
        model.focused = window?.isKeyWindow == true
        if !model.focused { releaseInput() }
    }
    override func resignFirstResponder() -> Bool { releaseInput(); return super.resignFirstResponder() }
    private func releaseInput() {
        onInput?(.releaseAll); pointer.reset(); heldKeys.removeAll()
    }
    override var inputContext: NSTextInputContext? { nil }
    func applyPreferences(cursor: NSCursor) {
        if self.remoteCursor !== cursor { self.remoteCursor = cursor; window?.invalidateCursorRects(for: self) }
    }
    override func resetCursorRects() { addCursorRect(videoRect, cursor: remoteCursor) }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.activeInKeyWindow, .mouseMoved, .mouseEnteredAndExited, .inVisibleRect], owner: self, userInfo: nil))
    }
    private var videoRect: CGRect {
        guard bounds.width > 0, bounds.height > 0, desktopSize.width > 0, desktopSize.height > 0 else { return bounds }
        let scale = min(bounds.width / desktopSize.width, bounds.height / desktopSize.height)
        let size = CGSize(width: desktopSize.width * scale, height: desktopSize.height * scale)
        return CGRect(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2, width: size.width, height: size.height)
    }
    override func layout() { super.layout(); videoView?.frame = videoRect; window?.invalidateCursorRects(for: self) }

    private func coordinates(_ event: NSEvent) -> NormalizedPoint? {
        let location = convert(event.locationInWindow, from: nil), rect = videoRect
        guard rect.width > 0, rect.height > 0 else { return nil }
        return NormalizedPoint(x: (location.x - rect.minX) / rect.width, y: (rect.maxY - location.y) / rect.height)
    }
    private func button(_ event: NSEvent, index: Int, down: Bool) {
        guard let location = coordinates(event), let action = pointer.button(index, down: down, x: location.x, y: location.y, clicks: event.clickCount) else { return }
        if down { window?.makeFirstResponder(self) }
        synchronizeModifiers(event.modifierFlags)
        onInput?(action)
    }
    override func mouseMoved(with event: NSEvent) {
        if let location = coordinates(event), let point = pointer.point(x: location.x, y: location.y, dragging: true) {
            lastPoint = point; onInput?(.move(point))
        }
    }
    override func mouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func rightMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func otherMouseDragged(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseDown(with event: NSEvent) { button(event, index: 0, down: true) }
    override func mouseUp(with event: NSEvent) { button(event, index: 0, down: false) }
    override func rightMouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) {
            let menu = NSMenu()
            let copy = menu.addItem(withTitle: "复制文字", action: #selector(copyRemoteText(_:)), keyEquivalent: "")
            let paste = menu.addItem(withTitle: "粘贴文字", action: #selector(pasteRemoteText(_:)), keyEquivalent: "")
            copy.target = self
            paste.target = self
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return
        }
        button(event, index: 1, down: true)
    }
    @objc private func copyRemoteText(_ sender: Any?) { model.copyRemote() }
    @objc private func pasteRemoteText(_ sender: Any?) { model.pasteClipboard() }
    override func rightMouseUp(with event: NSEvent) { button(event, index: 1, down: false) }
    override func otherMouseDown(with event: NSEvent) { if event.buttonNumber == 2 { button(event, index: 2, down: true) } }
    override func otherMouseUp(with event: NSEvent) { if event.buttonNumber == 2 { button(event, index: 2, down: false) } }
    override func scrollWheel(with event: NSEvent) {
        guard let location = coordinates(event), location.isValid else { return }
        synchronizeModifiers(event.modifierFlags)
        onInput?(.move(location))
        let scale = event.hasPreciseScrollingDeltas ? 1.0 : 16.0
        let terminal = event.phase.contains(.ended) || event.phase.contains(.cancelled) || event.momentumPhase.contains(.ended)
        // Momentum deltas still pass through after the finger phase ends.
        // Mouse wheels have no gesture phase. Sending only `changed` without a
        // preceding `began` makes gesture-aware remote controls ignore the wheel.
        let phase = event.phase.isEmpty ? 0 : event.phase.contains(.cancelled) ? 4 : event.phase.contains(.ended) ? 3 : event.phase.contains(.began) ? 1 : 2
        guard terminal || event.scrollingDeltaX != 0 || event.scrollingDeltaY != 0 else { return }
        onInput?(.scroll(dx: min(4096, max(-4096, event.scrollingDeltaX * scale)), dy: min(4096, max(-4096, event.scrollingDeltaY * scale)), phase: event.momentumPhase.isEmpty ? phase : 0, momentum: event.momentumPhase.contains(.began) ? 1 : event.momentumPhase.contains(.ended) ? 3 : event.momentumPhase.contains(.changed) ? 2 : 0, point: location))
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown, window?.firstResponder === self,
              !event.modifierFlags.intersection([.command, .control]).isEmpty else { return false }
        // Control-Command-F opens the separate fullscreen window.
        if event.keyCode == 3, event.modifierFlags.contains([.command, .control]),
           event.modifierFlags.intersection([.option, .shift]).isEmpty {
            releaseInput()
            if model.remoteFullscreen { model.exitRemoteFullscreen() } else { model.enterRemoteFullscreen() }
            return true
        }
        if event.keyCode == 53, event.modifierFlags.contains([.command, .control, .option]) {
            releaseInput(); window?.makeFirstResponder(nil); return true
        }
        // AppKit may consume keyUp for menu equivalents, so pair it here.
        sendKey(event, down: true); sendKey(event, down: false)
        return true
    }
    func consumeRemoteKeyboardEvent(_ event: NSEvent) -> Bool {
        guard let window, event.window === window, window.firstResponder === self else { return false }
        switch event.type {
        case .keyDown:
            if !performKeyEquivalent(with: event) { keyDown(with: event) }
        case .keyUp: keyUp(with: event)
        case .flagsChanged: flagsChanged(with: event)
        default: return false
        }
        return true
    }
    override func keyDown(with event: NSEvent) {
        sendKey(event, down: true)
    }
    override func keyUp(with event: NSEvent) {
        guard let hid = InputInjector.hidUsage(for: event.keyCode), heldKeys.contains(hid) else { return }
        sendKey(event, down: false)
    }
    override func flagsChanged(with event: NSEvent) {
        guard let hid = InputInjector.hidUsage(for: event.keyCode) else { return }
        let down = event.modifierFlags.contains(Self.flag(for: hid)) && !heldKeys.contains(hid)
        if down { heldKeys.insert(hid) } else { heldKeys.remove(hid) }
        onInput?(.key(hid: hid, down: down, modifiers: Self.modifiers(event.modifierFlags), isRepeat: false))
        synchronizeModifiers(event.modifierFlags)
    }
    private static func flag(for hid: UInt16) -> NSEvent.ModifierFlags {
        switch hid {
        case 224, 228: return .control
        case 225, 229: return .shift
        case 226, 230: return .option
        case 227, 231: return .command
        case 57: return .capsLock
        default: return []
        }
    }
    private func synchronizeModifiers(_ flags: NSEvent.ModifierFlags) {
        let modifiers = Self.modifiers(flags)
        for group: [UInt16] in [[224, 228], [225, 229], [226, 230], [227, 231], [57]] {
            let held = group.filter { heldKeys.contains($0) }
            if flags.contains(Self.flag(for: group[0])) {
                if held.isEmpty {
                    heldKeys.insert(group[0]); onInput?(.key(hid: group[0], down: true, modifiers: modifiers, isRepeat: false))
                }
            } else {
                for hid in held { heldKeys.remove(hid); onInput?(.key(hid: hid, down: false, modifiers: modifiers, isRepeat: false)) }
            }
        }
    }
    private func sendKey(_ event: NSEvent, down: Bool) {
        guard let hid = InputInjector.hidUsage(for: event.keyCode) else { return }
        if down {
            guard event.isARepeat || !heldKeys.contains(hid) else { return }
            heldKeys.insert(hid)
        } else {
            guard heldKeys.remove(hid) != nil else { return }
        }
        onInput?(.key(hid: hid, down: down, modifiers: Self.modifiers(event.modifierFlags), isRepeat: event.isARepeat))
    }
    private static func modifiers(_ flags: NSEvent.ModifierFlags) -> KeyModifiers {
        var value: KeyModifiers = []
        if flags.contains(.shift) { value.insert(.shift) }; if flags.contains(.control) { value.insert(.control) }
        if flags.contains(.option) { value.insert(.option) }; if flags.contains(.command) { value.insert(.command) }
        if flags.contains(.capsLock) { value.insert(.capsLock) }; return value
    }
}
