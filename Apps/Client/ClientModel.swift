import SwiftUI
import UIKit
import CryptoKit
import AVFoundation
import WebRTC
import ForConnectCore

struct SavedHost: Codable, Identifiable {
    var id: String { fingerprint }
    var address: String
    var name: String
    var hardwareModel: String? = nil
    var port: UInt16
    var fingerprint: String
    var hostID: String?
}

enum RemoteDesktopResolution: String, CaseIterable {
    case mainDisplay, fit, compactHD

    var title: String {
        switch self {
        case .mainDisplay: "Mac 主屏幕"
        case .fit: "适配当前窗口"
        case .compactHD: "1280 × 720"
        }
    }
    var placement: DesktopPlacement { self == .mainDisplay ? .mirror : .extend }

    func logicalSize(in viewport: CGSize) -> CGSize {
        guard self == .fit, viewport.width.isFinite, viewport.height.isFinite,
              viewport.width > 0, viewport.height > 0 else { return CGSize(width: 1280, height: 720) }
        // Use points for a readable desktop. Preserve the canvas aspect within
        // the host's supported range; extreme split-view ratios hit its limits.
        let lower = max(640 / viewport.width, 480 / viewport.height)
        let upper = min(2048 / viewport.width, 1536 / viewport.height)
        let scale = min(upper, max(1, lower))
        return CGSize(width: min(2048, max(640, (viewport.width * scale / 2).rounded() * 2)),
                      height: min(1536, max(480, (viewport.height * scale / 2).rounded() * 2)))
    }
}

@MainActor final class ClientModel: ObservableObject {
    let chat = ProjectChatClient()
    let callLog = CallLogStore()
    let files = FileTransferClient()
    private(set) lazy var live = CallLiveFeed(chat: chat, log: callLog)
    @Published var chatHost: String?
    @discardableResult func openChat(_ id: String) -> Bool {
        guard hosts.contains(where: { $0.hostID == id }), let config = try? credentials(for: id) else { return false }
        guard chat.callID == nil || chat.hostID == id else { return false }
        chatHost = id; UserDefaults.standard.set(id, forKey: "chat.host"); chat.connect(config); return true
    }
    private let desktopActivity = DesktopActivityController()
    private(set) var privateDesktop = false
    private var backgroundSince: Date?
    private var lastActivityRefresh = Date.distantPast
    let desktopAccess = DesktopAccessClient()
    let network = NetworkStatusModel()
    @Published private(set) var connectionState = DesktopConnectionState()
    @Published private(set) var supportsSimulator = false
    @Published private(set) var captureSurface: CaptureSurface?
    var showingSimulator: Bool { captureSurface?.simulator == true }
    func enterSimulator() {
        guard connected, !privateDesktop else { return }
        guard supportsSimulator else { notice = "请更新 Mac 主机以使用带主屏幕按钮的沉浸式模拟器。"; return }
        #if targetEnvironment(simulator)
        let model = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]
        #else
        let model = DeviceIcon.localModel
        #endif
        rtc?.send(.selectSimulatorWindow(preferredModel: model ?? (UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone")))
    }
    func returnToDesktop() {
        guard let rtc else {
            // A recovering session will start on the desktop. Retire its stale simulator frame now.
            video = nil
            captureSurface = nil
            return
        }
        rtc.send(.followIPhoneSimulator(false))
    }
    private var supportsExperience = false
    private var logicalSessionID = UUID()
    private var supportsInteractiveV2 = false
    private var supportsHEVC = false
    private var hostUpdateDeadline: Date?
    @Published var hosts: [SavedHost] = []
    @Published var selected: SavedHost?
    @Published var status = "连接家中的 Mac"
    @Published var error: String?
    @Published var connecting = false
    @Published var connected = false
    @Published var recovering = false
    @Published var signalingRecovering = false
    @Published var video: RTCVideoTrack?
    @Published var cursor = CursorState(point: .init(x: 0.5, y: 0.5), imagePNG: nil)
    @Published var stats = SessionStatistics()
    @Published var hostStats = SessionStatistics()
    @Published var transportMode: DesktopTransportMode = .direct
    private var activeTransportMode: DesktopTransportMode = .direct
    @Published var quality: Quality = .balanced
    @Published var frameRate: VideoFrameRate = .standard
    @Published var compression: VideoCompression = .automatic
    @Published var supportsCompression = false
    private var activeCompression: VideoCompression = .balanced
    var compressionStatus: String { activeCompression == compression ? compression.detail : "已自动回退到\(activeCompression.title)模式，提高连接兼容性。" }
    @Published var qualityStatus = "连接后应用"
    private var pendingQualityID: UUID?
    private var qualityTimeout: Task<Void, Never>?
    private var qualityProbe: Task<Void, Never>?
    @Published var trackpadMode = UIDevice.current.userInterfaceIdiom == .phone {
        didSet { UserDefaults.standard.set(trackpadMode, forKey: "input.trackpadMode") }
    }
    @Published var pointerSensitivity = 1.0 {
        didSet { UserDefaults.standard.set(pointerSensitivity, forKey: "input.sensitivity") }
    }
    @Published var naturalScrolling = true {
        didSet { UserDefaults.standard.set(naturalScrolling, forKey: "input.naturalScrolling") }
    }
    @Published var tapToClick = true {
        didSet { UserDefaults.standard.set(tapToClick, forKey: "input.tapToClick") }
    }
    private var pointerPrediction = PointerPrediction()
    private var pointerSettleTask: Task<Void, Never>?
    var desktopAspectRatio: Double { Double(stats.media?.width ?? 1920) / Double(max(1, stats.media?.height ?? 1080)) }
    @Published private(set) var resolution: RemoteDesktopResolution = .mainDisplay
    @Published private(set) var supportsVirtualDisplay = false
    @Published private(set) var supportsLiveResize = false
    private var resizeTask: Task<Void, Never>?
    private var lastRequestedSize: CGSize?
    var targetDisplaySize: CGSize { resolution.logicalSize(in: viewport) }
    @Published var receivedFiles: [URL] = []
    private var preparingClipboard = false
    @Published var showKeyboard = false
    @Published var showDisplayConfirmation = false
    @Published var busyDevice: String?
    @Published var notice: String?
    private var identity: DeviceIdentity?
    private var key: P256.Signing.PrivateKey?
    private var wire: DesktopSignal?
    private var transport: RelayTransport?
    private var signalSession: RelaySession?
    private var rtc: RTCSession?
    private let playbackAudio = RemotePlaybackAudioDevice()
    private var sessionID: UUID?
    private var recoveryPlan = DesktopRecoveryPlan()
    private var watchdog: DesktopMediaWatchdog?
    private var latestHostTime: TimeInterval?
    private var supportsResumption = false
    private var sessionStartDeadline: Date?
    private var initialConnectionStarted: TimeInterval?
    private var isPairingConnection = false
    private var recoveryConnectionStarted: TimeInterval?
    private var remainingConnectionBudgetMS: Int {
        let start = initialConnectionStarted ?? recoveryConnectionStarted
        return max(1, ConnectionAttemptTiming.remaining(started: start, now: ProcessInfo.processInfo.systemUptime, pairing: initialConnectionStarted != nil && isPairingConnection))
    }
    private var reconnectTask: Task<Void, Never>?
    private var timer: Timer?
    private var lastSignal = Date()
    @Published private(set) var wantConnection = false
    var presentsDesktop: Bool { wantConnection || connectionState.phase == .needsAttention || video != nil }
    private var foregroundProbe: Task<Void, Never>?
    private var resumeHeartbeat = false
    private var foreground = true
    private var inBackground = false
    private var sequence: UInt64 = 0
    private var pointerSequence: UInt64 = 0
    private var supportsClipboardFiles = false
    private var peerFileByteLimit = ProtocolLimits.legacyClipboardFileBytes
    private var clipboard = ClipboardAssembler()
    private var frameReceived = false
    private var viewport = CGSize(width: 1366, height: 1024)

    #if DEBUG && targetEnvironment(simulator)
    private var probeCredentials: RelayCredentials?
    private var debugInMemoryConnection = false
    var debugSignalTransport: RelayTransport? { transport }
    var debugSignalSession: RelaySession? { signalSession }
    @discardableResult func debugConnect(to offer: RelayPairing) throws -> Bool {
        debugInMemoryConnection = true
        return pair(try offer.encoded())
    }
    #endif
    private var isResilienceProbe: Bool {
        #if DEBUG && targetEnvironment(simulator)
        return debugInMemoryConnection
        #else
        return false
        #endif
    }

    init() {

        network.onEnvironmentChange = { [weak self] in self?.applyExperience() }
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "input.trackpadMode") != nil { trackpadMode = defaults.bool(forKey: "input.trackpadMode") }
        if defaults.object(forKey: "input.naturalScrolling") != nil { naturalScrolling = defaults.bool(forKey: "input.naturalScrolling") }
        if defaults.object(forKey: "input.tapToClick") != nil { tapToClick = defaults.bool(forKey: "input.tapToClick") }
        if let value = defaults.object(forKey: "input.sensitivity") as? Double, value.isFinite { pointerSensitivity = min(2.5, max(0.4, value)) }
        network.configure(service: ShortPairing.service, active: false)
        receivedFiles = files.receivedFiles
        chat.onFileSignal = { [weak self] raw in self?.files.receiveChatSignal(raw) }
        files.fallbackSendSignal = { [weak self] raw in self?.chat.sendFileSignal(raw) ?? false }
        files.fallbackICEProvider = { [weak self] in
            guard let self else { return [] }
            let chatICE = self.chat.link?.transport.ice ?? []
            return chatICE.isEmpty ? (self.transport?.ice ?? []) : chatICE
        }
        files.onReceivedFiles = { [weak self] urls in
            guard let self else { return }
            self.receivedFiles = self.files.receivedFiles
            if !urls.isEmpty {
                self.notice = "已收到 \(urls.count) 个文件"
            }
        }
        do {
            let playback = RTCAudioSessionConfiguration.webRTC()
            playback.category = AVAudioSession.Category.playback.rawValue
            playback.mode = AVAudioSession.Mode.default.rawValue
            playback.categoryOptions = []
            RTCAudioSessionConfiguration.setWebRTC(playback)
            let key = try PairingStore.signingKey(account: "client-device-key"); self.key = key
            identity = DeviceIdentity(id: IdentityCrypto.deviceID(publicKey: key.publicKey.x963Representation), name: UIDevice.current.name, publicKey: key.publicKey.x963Representation)
            if let saved = try PairingStore.readData("saved-hosts") { hosts = try JSONDecoder().decode([SavedHost].self, from: saved) }
            if let config = try PairingStore.read("phone", as: RelayCredentials.self), config.hostPublicKey != nil,
               !hosts.contains(where: { $0.hostID == config.device.hostID }) {
                hosts.append(SavedHost(address: config.service.absoluteString, name: "我的 Mac", port: 443, fingerprint: config.device.hostID, hostID: config.device.hostID))
            }
        } catch { self.error = error.localizedDescription }
        if !isResilienceProbe {
            live.describeHost = { [weak self] in
                guard let self, let id = chat.hostID else { return nil }
                return (id, hosts.first { $0.hostID == id }?.name ?? "Mac")
            }
            ProjectPhone.shared.attach(feed: live)
            ProjectPhone.shared.install(chat: chat) { [weak self] id in self?.openChat(id) == true }
            let saved = UserDefaults.standard.string(forKey: "chat.host")
            if let id = (hosts.first { $0.hostID == saved } ?? hosts.first)?.hostID { openChat(id) }
        }

    }
    private var pairingInProgress = false
    @discardableResult func pair(_ text: String, started: TimeInterval? = nil) -> Bool {
        let pairingStarted = started ?? ProcessInfo.processInfo.systemUptime
        if let code = ShortPairing.code(from: text) {
            guard !pairingInProgress else { return false }
            pairingInProgress = true
            error = nil; status = "正在核验配对码"
            Task { [weak self] in
                defer { self?.pairingInProgress = false }
                do { let resolved = try await ShortPairing.resolve(code); guard let self else { return }; _ = self.pair(resolved, started: pairingStarted) }
                catch { self?.error = error.localizedDescription; self?.status = "配对未完成" }
            }
            return true
        }
        do {
            let offer = try RelayPairing.decode(text.trimmingCharacters(in: .whitespacesAndNewlines))
            let existing = try isResilienceProbe ? nil : credentials(for: offer.host.id)
            let key = try existing?.device.hostID == offer.host.id ? existing!.signingKey : P256.Signing.PrivateKey()
            let device = RelayDevice(name: isResilienceProbe ? "ForConnect resilience probe" : UIDevice.current.name, publicKey: key.publicKey.x963Representation, hostID: offer.host.id)
            let credentials = RelayCredentials(service: offer.service, device: device, privateKey: key.rawRepresentation, hostPublicKey: offer.host.publicKey,
                                               enrollment: RelayPairing.enrollmentToken(for: offer.token), pairingSecret: offer.token)
            try saveCredentials(credentials)
            let host = SavedHost(address: offer.service.absoluteString, name: offer.host.name, hardwareModel: offer.host.hardwareModel, port: 443, fingerprint: offer.host.id, hostID: offer.host.id)
            if let index = hosts.firstIndex(where: { $0.id == host.id }) { hosts[index] = host }
            else { hosts.append(host) }
            try saveHosts()
            if isResilienceProbe { connect(host, pairingStarted: pairingStarted) } else { openChat(host.id) }
            return true
        } catch { self.error = error.localizedDescription; return false }
    }
    func connect(_ host: SavedHost, pairingStarted: TimeInterval? = nil) {
        guard host.hostID != nil else { error = "这是旧版连接记录，请重新扫描 Mac 的 V2 配对二维码。"; return }
        disconnect(clearIntent: true)
        if !isResilienceProbe {
            hosts.removeAll { $0.id == host.id }; hosts.insert(host, at: 0)
            do { try saveHosts() } catch { self.error = error.localizedDescription; return }
        }
        activeTransportMode = transportMode.initialAttempt; activeCompression = compression; supportsCompression = false
        logicalSessionID = UUID(); network.begin(logicalSessionID, service: URL(string: host.address))
        connectionState.begin()
        isPairingConnection = pairingStarted != nil
        initialConnectionStarted = pairingStarted ?? ProcessInfo.processInfo.systemUptime
        selected = host; wantConnection = true; recoveryPlan = DesktopRecoveryPlan(); error = nil; busyDevice = nil

        if !isResilienceProbe { applyExperience(); activeCompression = compression }
        establish()
    }
    func forget(_ host: SavedHost) {
        if let hostID = host.hostID {
            chat.clearHistory(for: hostID)
            ChatActivity.remove(hostID)
        }
        if chatHost == host.id || (host.hostID != nil && chatHost == host.hostID) {
            chat.connect(nil)
            chatHost = nil
        }
        files.disconnect()
        if selected?.id == host.id { disconnect() }
        hosts.removeAll { $0.id == host.id }
        do { try saveHosts() } catch { self.error = error.localizedDescription }
    }
    func disconnect(clearIntent: Bool = true) {
        if clearIntent { initialConnectionStarted = nil; recoveryConnectionStarted = nil }

        resizeTask?.cancel(); lastRequestedSize = nil
        foregroundProbe?.cancel(); foregroundProbe = nil
        privateDesktop = false
        supportsSimulator = false; captureSurface = nil
        if clearIntent { desktopActivity.end() }
        desktopAccess.cancel()
        qualityTimeout?.cancel(); qualityTimeout = nil; pendingQualityID = nil
        qualityProbe?.cancel(); qualityProbe = nil; qualityStatus = "连接后应用"
        if clearIntent || !wantConnection { connectionState.stop() } else { connectionState.pause() }
        if clearIntent { wantConnection = false; network.finish() } else { network.pauseRates() }
        releaseInputs(); wire?.send(.end)
        reconnectTask?.cancel(); reconnectTask = nil
        timer?.invalidate(); timer = nil
        let oldWire = wire; wire = nil; oldWire?.cancel()

        let oldTransport = transport; transport = nil; oldTransport?.stop()
        signalSession = nil
        rtc?.close(); rtc = nil; video = nil; sessionID = nil
        stats = SessionStatistics(); hostStats = SessionStatistics()
        connected = false; connecting = false; recovering = false; signalingRecovering = false; watchdog = nil; sessionStartDeadline = nil; frameReceived = false; clipboard.reset()
        showDisplayConfirmation = false; UIApplication.shared.isIdleTimerDisabled = false
        status = "连接已断开"
    }
    func sceneChanged(_ phase: ScenePhase) {
        foreground = phase == .active
        inBackground = phase == .background
        if phase != .active { chat.flushPendingRoomPersist() }
        network.configure(service: selected.flatMap { URL(string: $0.address) }, active: wantConnection, foreground: foreground)


        if phase != .active { releaseInputs() }
        if phase == .background, wantConnection {
            foregroundProbe?.cancel(); foregroundProbe = nil
            backgroundSince = Date()
            if !DesktopBackgroundPolicy.keepsSession(connected: connected, privateSession: privateDesktop) {
                desktopActivity.end()
                disconnect(clearIntent: false)
            } else {
                video?.isEnabled = false
                desktopActivity.update(paused: true)
                UIApplication.shared.isIdleTimerDisabled = false
            }
        } else if phase == .active, wantConnection {
            let returning = backgroundSince != nil
            backgroundSince = nil
            video?.isEnabled = true
            if transport == nil {
                connectionState.begin()
                establish()
            } else if returning, let id = sessionID, let rtc {
                resumeForeground(id, rtc: rtc)
            }
            UIApplication.shared.isIdleTimerDisabled = wantConnection
        }
    }

    private func resumeForeground(_ id: UUID, rtc: RTCSession) {
        foregroundProbe?.cancel()
        let now = ProcessInfo.processInfo.systemUptime
        watchdog = DesktopMediaWatchdog(now: now)
        watchdog?.observe(frames: stats.media?.frames ?? 0, now: now)
        connected = false; recovering = true; status = "正在恢复桌面"
        connectionState.waitForMedia(.media)
        lastSignal = Date()
        // Control may be live while the suspended hardware decoder has lost
        // its references. Only a newly presented frame completes warm resume.
        resumeHeartbeat = false
        frameReceived = false
        desktopSurface?.afterNextPicture { [weak self, weak rtc] in
            guard let self, self.foreground, let rtc, self.rtc === rtc, self.sessionID == id else { return }
            self.firstVideoFrame()
        }
        rtc.resumeVideo()
        rtc.send(.heartbeat)
        foregroundProbe = Task { [weak self, weak rtc] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled, let self, self.foreground, self.sessionID == id,
                  let rtc, self.rtc === rtc else { return }
            self.foregroundProbe = nil
            if self.resumeHeartbeat, self.wire?.ready == true {
                self.restartMedia("正在恢复视频")
            } else if self.supportsResumption, self.wire?.ready == true {
                self.status = "正在恢复媒体路径"
                self.wire?.send(.start(self.sessionRequest(resume: id, restartICE: true)))
                self.sessionStartDeadline = Date().addingTimeInterval(8)
            } else if self.wire?.ready != true {
                self.transport?.reconnectSoon()
            } else {
                self.rebuildMedia("正在重建桌面")
            }
        }
    }

    func resumeDesktop(from url: URL) -> Bool {
        guard (url.scheme == "forconnect" || url.scheme == "forconnection"), url.host == "desktop" else { return false }
        guard let fingerprint = desktopActivity.host(for: url), let host = hosts.first(where: { $0.fingerprint == fingerprint }) else {
            notice = "此远程桌面入口已过期，请从设备列表重新连接。"; return true
        }
        if selected?.id != host.id || !wantConnection { connect(host) }
        else if foreground, transport == nil { establish() }
        return true
    }
    func updateViewport(_ size: CGSize) {
        guard !showingSimulator, !showKeyboard, size.width > 0, size.height > 0, viewport != size else { return }
        viewport = size
        if resolution == .fit { scheduleDisplayResize() }
    }

    private func scheduleDisplayResize() {
        resizeTask?.cancel()
        guard let id = sessionID, !showingSimulator, supportsLiveResize, resolution.placement == .extend,
              targetDisplaySize != lastRequestedSize else { return }
        resizeTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(650)) } catch { return }
            guard let self, self.sessionID == id, self.connected, self.foreground, !self.showKeyboard,
                  !self.privateDesktop, !self.showingSimulator, let wire = self.wire, wire.ready else { return }
            let size = self.targetDisplaySize
            self.releaseInputs()
            self.lastRequestedSize = size
            wire.send(.resizeDisplay(sessionID: id, width: Int(size.width), height: Int(size.height)))
        }
    }
    var qualitySummary: String { "\(quality.resolutionTitle) · \(frameRate.title)" }
    private func applyExperience() {
        let target = DesktopExperiencePolicy.target(hot: network.hot)
        let changed = quality != target.quality || frameRate != target.frameRate
        quality = target.quality; frameRate = target.frameRate
        compression = target.compression
        if changed, sessionID != nil { sendQuality() }
    }
    func diagnosticJSON() -> String {
        let report = DesktopDiagnosticReport(version: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown", state: connectionState, stats: stats)
        return (try? report.json()).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }
    private func sendQuality() {
        guard sessionID != nil, let wire, wire.ready else { qualityStatus = "连接恢复后应用"; return }
        let id = UUID(); pendingQualityID = id
        qualityStatus = "正在应用…"
        qualityTimeout?.cancel()
        wire.send(.quality(quality, frameRate: frameRate, requestID: id, experience: supportsExperience ? .automatic : nil))
        qualityTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, let self, self.pendingQualityID == id else { return }
            self.qualityStatus = "主机尚未确认，请重试或更新 Mac 主机"
        }
    }
    func setResolution(_ value: RemoteDesktopResolution) {
        guard !privateDesktop else { notice = "请在普通桌面会话中切换分辨率。"; return }
        guard !wantConnection || (connected && !recovering && wire?.ready == true) else {
            notice = "连接恢复后，可调整分辨率。"; return
        }
        guard value == .mainDisplay || supportsVirtualDisplay else { notice = "这台 Mac 无法创建虚拟显示器。"; return }
        let sameDisplay = resolution.placement == value.placement
        resolution = value
        resizeTask?.cancel()
        guard sessionID != nil else { return }
        if sameDisplay, value.placement == .extend, supportsLiveResize {
            lastRequestedSize = nil
            scheduleDisplayResize()
        } else {
            restartMedia("正在切换远程桌面")
        }
    }
    private func restartMedia(_ reason: String) {
        releaseInputs()
        // Close the old channel locally before asking the host to replace it.
        // Its expected close must not race into the network-failure fallback.
        rtc?.close(); rtc = nil; sessionID = nil; watchdog = nil
        connectionState.waitForMedia(.media)
        frameReceived = false; connected = false; recovering = true; status = reason
        sessionStartDeadline = Date().addingTimeInterval(25)
        wire?.send(.start(sessionRequest()))
    }
    func requestTakeover() { busyDevice = nil; wire?.send(.start(sessionRequest(takeover: true))) }
    func confirmDisplay() { rtc?.send(.confirmDisplay); showDisplayConfirmation = false }
    func restoreDisplays() { rtc?.send(.restoreDisplay); showDisplayConfirmation = false }
    func firstVideoFrame() {
        guard !frameReceived || recoveryConnectionStarted != nil else { return }
        recoveryConnectionStarted = nil
        foregroundProbe?.cancel(); foregroundProbe = nil

        frameReceived = true; hostUpdateDeadline = nil; initialConnectionStarted = nil
        if supportsInteractiveV2 { rtc?.send(.decodedFrame) }
        connectionState.receivedFrame()
        connected = true; connecting = false; recovering = false; status = "已连接"; recoveryPlan.healthy(now: ProcessInfo.processInfo.systemUptime)
        scheduleDisplayResize()
        if foreground, !privateDesktop, let host = selected { desktopActivity.start(hostFingerprint: host.fingerprint) }
    }
    func sendInput(_ event: InputEvent) {
        if event == .releaseAll { releaseInputs(); return }
        guard foreground, (connected && connectionState.acceptsInput) || event == .releaseAll else { return }
        guard let id = sessionID, let rtc else { return }
        switch event {
        case .simulatorTouch, .simulatorHome: guard showingSimulator else { return }
        default: guard !showingSimulator else { return }
        }
        if case .move(let point) = event {
            pointerSequence += 1; cursor.point = point
            pointerPrediction.local(point, sequence: pointerSequence, time: ProcessInfo.processInfo.systemUptime)
            pointerSettleTask?.cancel()
            pointerSettleTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(80))
                guard !Task.isCancelled else { return }; self?.flushPointer()
            }
            rtc.send(.input(.init(sessionID: id, sequence: pointerSequence, event: event, hostTime: latestHostTime, surfaceID: captureSurface?.id)), lossy: true)
        } else {
            if case .button(_, _, let point, _) = event {
                cursor.point = point
                pointerPrediction.local(point, sequence: pointerSequence, time: ProcessInfo.processInfo.systemUptime)
            }
            sequence += 1; rtc.send(.input(.init(sessionID: id, sequence: sequence, event: event, pointerSequence: pointerSequence, hostTime: latestHostTime, surfaceID: captureSurface?.id)))
        }
    }
    func flushPointer() {
        pointerSettleTask?.cancel(); pointerSettleTask = nil
        guard !showingSimulator, connected, pointerSequence > 0, let id = sessionID, let rtc else { return }
        pointerSequence += 1
        pointerPrediction.local(cursor.point, sequence: pointerSequence, time: ProcessInfo.processInfo.systemUptime)
        // The final position is reliable even if the last lossy motion packet was dropped.
        rtc.send(.input(.init(sessionID: id, sequence: pointerSequence, event: .move(cursor.point), hostTime: latestHostTime, surfaceID: captureSurface?.id)))
    }
    func releaseInputs() {
        pointerSettleTask?.cancel(); pointerSettleTask = nil
        guard let sessionID, let rtc else { return }
        sequence += 1; rtc.releaseInputs(.init(sessionID: sessionID, sequence: sequence, event: .releaseAll, pointerSequence: pointerSequence, hostTime: latestHostTime, surfaceID: captureSurface?.id))
    }
    func shortcut(hid: UInt16, modifiers: KeyModifiers = []) {
        sendInput(.key(hid: hid, down: true, modifiers: modifiers, isRepeat: false))
        sendInput(.key(hid: hid, down: false, modifiers: [], isRepeat: false))
        // Explicitly release modifiers as well as the ordinary key.
        if let sessionID, let rtc {
            sequence += 1; rtc.send(.input(.init(sessionID: sessionID, sequence: sequence, event: .releaseAll, pointerSequence: pointerSequence, hostTime: latestHostTime, surfaceID: captureSurface?.id)))
        }
    }
    func copyRemote() { shortcut(hid: 6, modifiers: .command) }
    func paste(_ text: String) { transmitClipboard(.text(text)) }
    private func transmitClipboard(_ content: ClipboardContent) {
        guard connected, let rtc else { return }
        guard !rtc.isTransferringClipboard else { notice = "正在传输上一条剪贴板内容，请稍后再粘贴。"; return }
        do {
            if case .files = content, !supportsClipboardFiles { throw ConnectionFault.unavailable("请更新远端 Mac 后再粘贴文件。") }
            let chunks = try ClipboardAssembler.splitContent(content, chunkBytes: supportsInteractiveV2 ? 4096 : 24_576, peerFileByteLimit: peerFileByteLimit)
            rtc.beginClipboardBarrier(chunks) { [weak self] in self?.shortcut(hid: 25, modifiers: .command) }
        } catch { notice = error.localizedDescription }
    }
    func pasteFromKeyboard() { prepareClipboard(urls: nil) }
    func pasteFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if let targetHost = selected ?? hosts.first(where: { $0.hostID == chatHost }) {
            sendFilesToHost(urls, host: targetHost, purpose: connected ? .clipboard : .downloads)
            return
        }
        prepareClipboard(urls: urls)
    }

    func activeHostCredentials(for host: SavedHost? = nil) throws -> RelayCredentials {
        let resolvedHost = host ?? selected ?? hosts.first(where: { $0.hostID == chatHost })
        guard let hostID = resolvedHost?.hostID, let creds = try credentials(for: hostID) else {
            throw ConnectionFault.unavailable("请先选择已配对的 Mac 主机。")
        }
        return creds
    }

    func sendFilesToHost(_ urls: [URL], host: SavedHost? = nil, purpose: FileTransferPurposeWire = .downloads) {
        guard !urls.isEmpty else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let creds = try self.activeHostCredentials(for: host)
                _ = try await self.files.sendFiles(urls, credentials: creds, purpose: purpose)
                if purpose == .clipboard, self.connected {
                    self.shortcut(hid: 25, modifiers: .command)
                }
            } catch {
                if !(error is CancellationError) {
                    self.notice = error.localizedDescription
                }
            }
        }
    }

    func sendChatAttachments(_ urls: [URL], kind: String, caption: String, to host: SavedHost) {
        guard !urls.isEmpty else { return }
        guard chat.ready, chat.hostID == host.hostID, chat.project != nil || !chat.projects.isEmpty else {
            chat.notice = "请先连接 Mac 并选择项目，再发送聊天附件。"; return
        }
        var totalBytes: Int64 = 0
        var names: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            totalBytes += Int64(size)
            names.append(url.lastPathComponent)
        }
        let requestID = UUID()
        let meta = ChatAttachmentMeta(kind: kind, names: names, totalBytes: totalBytes, transferID: chat.supportsWorkspaceTools ? requestID : nil)
        guard let targetRoom = chat.appendLocalAttachmentMessage(id: requestID, text: caption, attachment: meta, delivered: false),
              let scope = chat.workspaceScope else {
            return
        }
        let currentProject = chat.project
        let currentThread = chat.thread
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let creds = try self.activeHostCredentials(for: host)
                async let cached: Void = self.chat.cacheAttachment(urls, message: requestID, in: scope)
                _ = try await self.files.sendFiles(
                    urls,
                    credentials: creds,
                    purpose: .chat(requestID: requestID, roomID: targetRoom, project: currentProject, thread: currentThread, caption: caption)
                )
                await cached
                if self.chat.hostID == scope.host { self.chat.markDelivered(requestID, in: targetRoom) }
            } catch {
                if !(error is CancellationError) {
                    self.chat.notice = "附件发送失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func fetchChatAttachment(_ message: UUID, in scope: ChatWorkspaceScope, from host: SavedHost) async throws {
        guard chat.ready, chat.workspaceScope == scope, host.hostID == scope.host else { throw ConnectionFault.unavailable("请先连接此聊天室的 Mac。") }
        let urls = try await files.pullRemoteSelection(credentials: activeHostCredentials(for: host), attachment: .init(room: scope.room, message: message))
        await chat.cacheAttachment(urls, message: message, in: scope)
        receivedFiles = files.receivedFiles
    }

    func pullRemoteFiles(from host: SavedHost? = nil) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let creds = try self.activeHostCredentials(for: host)
                let urls = try await self.files.pullRemoteSelection(credentials: creds)
                self.receivedFiles = self.files.receivedFiles
                if !urls.isEmpty {
                    self.notice = "已从 Mac 取回 \(urls.count) 个文件"
                }
            } catch {
                if !(error is CancellationError) {
                    self.notice = error.localizedDescription
                }
            }
        }
    }

    func deleteReceivedFile(_ url: URL) {
        files.deleteReceivedFile(url)
        receivedFiles = files.receivedFiles
    }
    private func prepareClipboard(urls: [URL]?) {
        guard connected, !preparingClipboard else { return }
        preparingClipboard = true
        let session = rtc
        Task { [weak self] in
            guard let self else { return }; defer { self.preparingClipboard = false }
            do {
                let content: ClipboardContent?
                if let urls { content = try await ClipboardBridge.readFiles(urls) }
                else { content = try await ClipboardBridge.read() }
                guard self.rtc === session, self.connected else { return }
                guard let content else { throw ConnectionFault.unavailable("剪贴板中没有可粘贴的文本或文件。") }
                self.transmitClipboard(content)
            } catch { self.notice = error.localizedDescription }
        }
    }
    private func establish() {
        guard let host = selected, wantConnection, foreground, transport == nil else { return }
        do {
            guard let hostID = host.hostID, let config = try credentials(for: hostID), config.device.hostID == hostID,
                  let publicKey = config.hostPublicKey else { throw ConnectionFault.unavailable("此主机需要重新扫码配对。") }
            connecting = true; connected = false; status = "正在连接 \(host.name)"
            let transport = RelayTransport(credentials: config, endpoint: "desktop"); self.transport = transport
            let session = RelaySession(transport: transport, peerID: config.device.hostID, peerEndpoint: "desktop", peerKey: publicKey, pairingToken: config.pairingSecret)
            signalSession = session
            transport.onReady = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                do { try self.saveCredentials(transport.credentials); if !self.connected { self.status = "正在验证主机" }; session.begin() }
                catch { self.fail(error.localizedDescription) }
            }
            transport.onICE = { [weak self, weak transport] servers in
                guard let self, let transport, self.transport === transport else { return }
                self.rtc?.updateICEServers(self.activeTransportMode.iceServers(from: servers))
            }
            transport.onMessage = { [weak self, weak session, weak transport] message in
                guard let self, let transport, self.transport === transport else { return }

                if message.type == "offline" { self.status = "主机暂时离线，正在等待" }
                session?.receive(message)
            }
            session.onReady = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                let old = self.wire; self.wire = nil; old?.cancel()
                let wire = DesktopSignal(session: session, device: .init(id: config.device.hostID, name: host.name, publicKey: publicKey))
                self.wire = wire; self.lastSignal = Date()
                wire.onMessage = { [weak self, weak wire] message in
                    guard let self, self.wire === wire else { return }; self.lastSignal = Date(); self.receive(message)
                }
                wire.onClose = { [weak self, weak wire] reason in
                    guard let self, self.wire === wire else { return }
                    self.wire = nil; self.rtc?.setSignalingAvailable(false); self.connectionState.signaling(available: false)
                    self.signalingRecovering = true
                    if let reason { self.error = reason }
                    self.status = self.connected ? "桌面保持连接，正在恢复连接服务" : "正在恢复连接"
                }
            }
            session.onError = { [weak self, weak transport] message in
                guard let self, self.transport === transport else { return }; self.error = message
            }
            transport.onState = { [weak self, weak transport] message in
                guard let self, self.transport === transport else { return }; if !self.connected { self.status = message }
            }
            transport.onPermanentError = { [weak self, weak transport] message in
                guard let self, self.transport === transport else { return }; self.fail(message)
            }
            transport.onDisconnect = { [weak self, weak transport, weak session] in
                guard let self, let transport, let session, self.transport === transport else { return }
                self.wire?.cancel(); session.reset(); self.rtc?.setSignalingAvailable(false); self.connectionState.signaling(available: false)
                self.signalingRecovering = true; self.connecting = self.wantConnection && !self.connected
            }
            transport.start()
            timer?.invalidate()
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak transport, weak session] _ in
                Task { @MainActor in
                    guard let self, let transport, let session, self.transport === transport else { return }
                    if self.rtc == nil { self.network.pauseRates() }
                    let currentRTC = self.rtc
                    currentRTC?.statistics { [weak self, weak currentRTC] stats in
                        guard let self, let currentRTC, self.rtc === currentRTC else { return }
                        self.observeStatistics(stats)
                    }
                    // A healthy media channel must keep its lease even while
                    // the signaling server is reachable but its host is offline.
                    self.rtc?.send(.heartbeat)
                    if self.wire == nil, transport.ready { session.begin() }
                    else { self.wire?.send(.ping) }

                    if self.wire != nil, Date().timeIntervalSince(self.lastSignal) > 15 {
                        self.lastSignal = Date(); transport.reconnectSoon()
                    }
                    guard self.foreground else { return }
                    if self.activeTransportMode == .direct, let started = self.recoveryConnectionStarted {
                        let elapsed = ProcessInfo.processInfo.systemUptime - started
                        if elapsed >= 10 {
                            self.fail("直连恢复超过 10 秒，当前阶段：\(self.status)。", failure: .network)
                            return
                        }
                        if elapsed >= 5 { self.status = "恢复已等待 \(Int(elapsed)) 秒 · \(self.status)" }
                    }
                    if self.activeTransportMode == .direct, let started = self.initialConnectionStarted, !self.frameReceived {
                        let elapsed = ProcessInfo.processInfo.systemUptime - started
                        let limit = self.isPairingConnection ? ConnectionAttemptTiming.pairingSeconds : ConnectionAttemptTiming.ordinarySeconds
                        if elapsed >= limit {
                            let stage = self.status
                            self.fail("直连连接超过 \(Int(limit)) 秒，当前阶段：\(stage)。请重试。")
                            return
                        }
                        if elapsed >= 5 { self.status = "连接已等待 \(Int(elapsed)) 秒 · \(self.status)" }
                    }
                    if self.connected, !self.privateDesktop, Date().timeIntervalSince(self.lastActivityRefresh) >= 15 {
                        self.lastActivityRefresh = Date(); self.desktopActivity.update(paused: false)
                    }
                    let action = self.watchdog?.poll(now: ProcessInfo.processInfo.systemUptime, signalingReady: self.wire?.ready == true) ?? .none
                    switch action {
                    case .none: break
                    case .restartICE:

                        self.releaseInputs(); self.connectionState.waitForMedia(.media)
                        self.recovering = true; self.connected = false; self.status = self.watchdog?.repairStatus ?? "正在恢复桌面连接"
                        if self.supportsResumption, let id = self.sessionID {
                            self.wire?.send(.start(self.sessionRequest(resume: id, restartICE: true)))
                        } else { self.rebuildMedia("正在重新建立画面连接") }
                    case .rebuildSession: self.rebuildMedia("正在通过服务器恢复画面", trigger: "watchdog")
                    }
                    if let deadline = self.sessionStartDeadline, Date() > deadline, self.wire?.ready == true {
                        self.sessionStartDeadline = nil; self.rebuildMedia("主机准备超时，正在重试", trigger: "hostStartTimeout")
                    }
                }
            }
        } catch { fail(error.localizedDescription) }
    }
    private func receive(_ message: SignalMessage) {
        switch message {
        case .lockedUse(let message):
            desktopAccess.receive(message)
            privateDesktop = privateDesktop || desktopAccess.privateSession
        case .authenticated(let capabilities):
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
                if var selected {
                    selected.name = capabilities.hostName; self.selected = selected
                    if let index = hosts.firstIndex(where: { $0.id == selected.id }) { hosts[index] = selected }
                    else { hosts.append(selected) }
                    try saveHosts()
                }
                guard capabilities.screenCapture else { fail("请在远端 Mac 的系统设置 → 隐私与安全性 → 屏幕录制中授权 ForConnect。", failure: .permission); return }
                guard capabilities.accessibility else { fail("请在远端 Mac 的系统设置 → 隐私与安全性 → 辅助功能中授权 ForConnect。", failure: .permission); return }
                supportsSimulator = capabilities.manualSimulatorWindowV1 == true && capabilities.simulatorHomeButtonV1 == true
                supportsVirtualDisplay = capabilities.virtualDisplay
                supportsLiveResize = capabilities.liveDisplayResize == true
                if !supportsVirtualDisplay { resolution = .mainDisplay }
                supportsResumption = capabilities.sessionResumption == true
                supportsCompression = capabilities.compressionSelection == true
                supportsExperience = capabilities.desktopExperience == true
                supportsInteractiveV2 = capabilities.interactiveChannelsV2 == true
                supportsClipboardFiles = supportsInteractiveV2 && capabilities.clipboardFiles == true
                peerFileByteLimit = capabilities.clipboardFileByteLimit ?? ProtocolLimits.legacyClipboardFileBytes
                supportsHEVC = capabilities.codecs?.contains("H265") == true
                sessionStartDeadline = Date().addingTimeInterval(25)
                if supportsResumption, let id = sessionID, rtc != nil {
                    wire?.send(.start(sessionRequest(resume: id, restartICE: !connected)))
                } else if let wire, let transport {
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
            sessionStartDeadline = nil; signalingRecovering = false
            if id == sessionID, let rtc {
                rtc.setSignalingAvailable(true)
                scheduleDisplayResize()
                status = connected ? "已连接" : "正在恢复桌面画面"
                sendQuality()
                return
            }
            foregroundProbe?.cancel(); foregroundProbe = nil
            reconnectTask?.cancel(); reconnectTask = nil
            watchdog = DesktopMediaWatchdog(now: ProcessInfo.processInfo.systemUptime)
            qualityTimeout?.cancel(); qualityTimeout = nil; pendingQualityID = nil
            qualityStatus = "正在应用…"; connected = false
            hostStats = SessionStatistics()
            captureSurface = nil
            sessionID = id; latestHostTime = nil; sequence = 0; pointerSequence = 0; pointerPrediction.reset(point: cursor.point); frameReceived = false
            let servers = activeTransportMode.iceServers(from: transport?.ice ?? [])
            rtc?.close()
            let session = RTCSession(host: false, audioDevice: playbackAudio, iceServers: servers, interactiveV2: supportsInteractiveV2); rtc = session

            let generation = connectionState.replaceMedia()
            session.onCodecFailure = { [weak self] in
                guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }
                self.rebuildMedia("HEVC 不可用，正在切换兼容画面", failure: .codec)
            }
            session.onSignal = { [weak self] message in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.wire?.send(message) }
            session.onMessage = { [weak self] message in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.receiveControl(message) }
            session.onVideo = { [weak self] track in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.video = track; track.isEnabled = self.foreground }
            session.onError = { [weak self] reason in guard let self, self.sessionID == id, self.connectionState.accepts(generation) else { return }; self.rebuildMedia(reason) }
            session.onState = { [weak self] state in
                guard self?.sessionID == id, self?.connectionState.accepts(generation) == true else { return }
                if state == .connected, self?.connected == false { self?.status = "正在等待首帧"; self?.error = nil }
                if state == .failed { self?.rebuildMedia("正在恢复媒体路径", trigger: "rtcFailure") }
                if state == .disconnected { self?.releaseInputs(); self?.connectionState.waitForMedia(.network); self?.recovering = true; self?.connected = false; self?.status = "网络变化，正在恢复" }
            }
            UIApplication.shared.isIdleTimerDisabled = true
            status = "正在连接桌面视频"
        case .sdp(let type, let value):
            if type == "offer", !connected { status = "已收到主机视频参数，等待媒体路径连通" }
            rtc?.receiveSDP(type: type, value: value)
        case .ice(let sdp, let mid, let index): rtc?.addICE(sdp: sdp, mid: mid, index: index)
        case .quality(let applied, let fps, let requestID, _):
            guard requestID == pendingQualityID else { return }
            qualityTimeout?.cancel(); qualityTimeout = nil; pendingQualityID = nil
            quality = applied; frameRate = fps ?? VideoFrameRate(rawValue: applied.fps)!
            qualityStatus = "已应用 " + qualitySummary
            case .busy(let name): sessionStartDeadline = nil; watchdog = nil; connecting = false; busyDevice = name; status = "Mac 正由 \(name) 控制"
        case .end: disconnect(); notice = "远程会话已结束。"
        case .error(let reason, let failure): fail(reason, failure: failure ?? .media)
        case .status(let value): notice = value
        case .pong: break
        default: break
        }
    }
    func displayCaptureSurface(_ surface: CaptureSurface) {
        guard surface.width > 0, surface.height > 0, captureSurface != surface else { return }
        if let rect = surface.deviceScreen {
            guard surface.simulator, rect.width > 0, rect.height > 0,
                  rect.minX >= 0, rect.minY >= 0, rect.maxX <= 1.000001, rect.maxY <= 1.000001 else { return }
        }
        releaseInputs()
        captureSurface = surface
        if surface.simulator { resizeTask?.cancel(); showKeyboard = false }
        rtc?.send(.requestVideoRefresh)
    }
    private func receiveControl(_ message: SessionMessage) {
        switch message {
        case .captureSurface(let surface):
            if supportsSimulator { displayCaptureSurface(surface) }
        case .updatingHost: hostUpdateDeadline = Date().addingTimeInterval(240); status = "Host 正在更新，完成后自动重连"; sessionStartDeadline = Date().addingTimeInterval(180)
        case .cursor(let value):
            if supportsInteractiveV2, let image = value.imagePNG {
                // A shape on the reliable bulk channel may arrive after newer
                // positions. Never roll position/acknowledgement time backward.
                cursor.imagePNG = image; cursor.width = value.width; cursor.height = value.height
                cursor.hotX = value.hotX; cursor.hotY = value.hotY
                break
            }
            if let stamp = value.hostTime, let latestHostTime, stamp < latestHostTime { break }
            latestHostTime = value.hostTime
            if showingSimulator { break }
            var next = value
            next.point = pointerPrediction.remote(value.point, acknowledged: value.pointerSequence, time: ProcessInfo.processInfo.systemUptime, roundTripMS: stats.roundTripMS)
            if next.imagePNG == nil { next.imagePNG = cursor.imagePNG }
            cursor = next
        case .statistics(let value): hostStats = value; if let health = value.health {
            watchdog?.observeHost(health, now: ProcessInfo.processInfo.systemUptime)
            if health.failure == .codec { rebuildMedia("主机编码不可用，正在切换兼容画面", failure: .codec) }
        }
        case .heartbeat:
            watchdog?.observeHeartbeat(now: ProcessInfo.processInfo.systemUptime)
            if foregroundProbe != nil { resumeHeartbeat = true }
        case .clipboard(let chunk):
            do {
                guard chunk.files != true || supportsClipboardFiles else { throw ConnectionFault.unsupportedVersion }
                if let content = try clipboard.appendContent(chunk) {
                    receivedFiles = try ClipboardBridge.install(content)
                    if supportsInteractiveV2 { rtc?.send(.clipboardAcknowledged(chunk.id)) }
                }
            } catch { notice = error.localizedDescription }
        case .displayConfirmationRequired: showDisplayConfirmation = true
        case .status(let value): notice = value
        default: break
        }
    }
    private func sessionRequest(takeover: Bool = false, resume: UUID? = nil, restartICE: Bool? = nil) -> SessionRequest {
        let size = targetDisplaySize
        if resume == nil { lastRequestedSize = size }
        var request = SessionRequest(takeover: takeover, display: .init(logicalWidth: Int(size.width), logicalHeight: Int(size.height), hiDPI: true, quality: quality, frameRate: frameRate), transportMode: activeTransportMode, placement: resolution.placement, resumeSessionID: resume, restartICE: restartICE, freshInput: true, compression: supportsCompression ? ((activeCompression == .automatic || activeCompression == .hevc) && !supportsHEVC ? .compatible : activeCompression) : nil)
        request.connectionBudgetMS = remainingConnectionBudgetMS
        request.followIPhoneSimulator = supportsSimulator ? false : nil
        request.directMediaOnly = activeTransportMode == .direct

        request.experienceMode = supportsExperience ? .automatic : nil
        request.clipboardFileByteLimit = ProtocolLimits.clipboardFileBytes
        request.clipboardFiles = supportsClipboardFiles; request.interactiveChannelsV2 = supportsInteractiveV2; request.logicalSessionID = logicalSessionID
        return request
    }
    private func observeStatistics(_ value: SessionStatistics) {
        let now = ProcessInfo.processInfo.systemUptime
        let progressed = (value.media?.frames ?? 0) > 0 && value.media?.frames != stats.media?.frames
        network.observe(value, signaling: wire?.traffic)
        stats = value
        watchdog?.observe(frames: value.media?.frames ?? 0, now: now)
        if progressed, foreground {
            recoveryPlan.healthy(now: now, path: value.media?.transportMode)
            if foregroundProbe == nil, frameReceived { connectionState.receivedFrame(); connected = true; connecting = false; recovering = false; error = nil; status = signalingRecovering ? "桌面保持连接，正在恢复连接服务" : "已连接" }
        }
    }
    private var lastRecoveryTrigger = ""
    private var lastRecoveryReason = ""
    private var lastRecoveryUptime: TimeInterval = 0
    private func rebuildMedia(_ reason: String, failure: DesktopFailureReason = .network, trigger: String = "rtcError") {
        guard wantConnection, foreground, reconnectTask == nil else { return }

        foregroundProbe?.cancel(); foregroundProbe = nil
        lastRecoveryTrigger = trigger
        lastRecoveryReason = failure.rawValue
        lastRecoveryUptime = ProcessInfo.processInfo.systemUptime
        let next = recoveryPlan.failed(requested: transportMode, available: transport?.ice ?? [], current: stats.media?.transportMode)
        activeCompression = DesktopExperiencePolicy.fallback(activeCompression, reason: failure)
        connectionState.recover(failure)
        activeTransportMode = next.mode; recovering = true; connected = false; connecting = true
        status = reason; releaseInputs()
        rtc?.close(); rtc = nil; sessionID = nil; watchdog = nil; frameReceived = false; sessionStartDeadline = nil
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(next.delay))
            guard !Task.isCancelled, let self, self.wantConnection, self.foreground else { return }
            self.reconnectTask = nil
            if self.wire?.ready == true {
                self.sessionStartDeadline = Date().addingTimeInterval(25)
                self.wire?.send(.start(self.sessionRequest()))
            } else if self.transport?.ready == true { self.transport?.reconnectSoon() }
        }
    }
    private func fail(_ reason: String, failure: DesktopFailureReason = .media) {

        disconnect(); connectionState.fail(failure); error = reason; status = "连接需要处理"
    }
    weak var desktopSurface: DesktopVideoSurface?
    private func credentials(for hostID: String) throws -> RelayCredentials? {
        #if DEBUG && targetEnvironment(simulator)
        if isResilienceProbe { return probeCredentials?.device.hostID == hostID ? probeCredentials : nil }
        #endif
        return try hostCredentials.credentials(for: hostID)
    }
    private func saveCredentials(_ value: RelayCredentials) throws {
        #if DEBUG && targetEnvironment(simulator)
        if isResilienceProbe { probeCredentials = value; return }
        #endif
        try hostCredentials.save(value)
    }
    private var hostCredentials: HostCredentialStore<RelayCredentials> {
        HostCredentialStore(prefix: "phone-desktop-", legacyAccount: "phone", hostID: { $0.device.hostID },
                            read: { try PairingStore.read($0, as: RelayCredentials.self) },
                            write: { try PairingStore.write($0, account: $1) })
    }
    private func saveHosts() throws { guard !isResilienceProbe else { return }; try PairingStore.writeData(JSONEncoder().encode(hosts), account: "saved-hosts") }
}
