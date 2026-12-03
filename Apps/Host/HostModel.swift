import AppKit
import Combine
import Network
import Security
import ServiceManagement
import IOKit.pwr_mgt
import ForConnectCore

@MainActor private final class HostPeer {
    var lockedUseNegotiated = false
    let wire: DesktopSignal
    var device: DeviceIdentity?
    var lastSeen = Date()
    init(_ wire: DesktopSignal) { self.wire = wire; self.device = wire.device }
}

@MainActor final class HostModel: ObservableObject {
    let lockedUse = LockedUseController()
    let localChat = ProjectChatClient()
    let messages = StudioMessages()
    let network = NetworkStatusModel()
    private var logicalSessionID = UUID()
    private var supportsInteractiveV2 = false
    @Published var running = false
    @Published var status = "准备连接你的设备"
    @Published var error: String?
    @Published var address = ""
    @Published var pairingCode = ""
    @Published var pairedDevices: [DeviceIdentity] = []
    @Published var activeDevice: String?
    @Published var screenPermission = false
    @Published var inputPermission = false
    @Published var privacyActive = false
    let quality: Quality = .balanced
    private let experienceMode: DesktopExperienceMode = .automatic
    private var supportsExperience = false
    private let frameRate: VideoFrameRate = .standard
    private var streamCompression: VideoCompression = .balanced
    @Published var statistics = SessionStatistics()
    @Published var launchOnLogin = false
    let display = VirtualDisplayBridge()
    @Published var serviceAddress = UserDefaults.standard.string(forKey: "gateway.address") ?? ShortPairing.service?.absoluteString ?? ""
    var gatewayURL: URL? {
        let address = serviceAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: address), url.scheme?.lowercased() == "https",
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        return url
    }
    @Published var bootstrapToken = ""
    @Published var registrationDeviceID = ""
    private var service: DesktopHostService?
    private var peers: [UUID: HostPeer] = [:]
    private var activePeer: UUID?
    private var rtc: RTCSession?
    private let simulatorDiscovery = SimulatorWindowDiscovery()
    private var simulatorMonitor: Task<Void, Never>?
    private var negotiatesSimulator = false
    private var simulatorWindow: SimulatorWindow?
    private var captureSurface: CaptureSurface?
    private var capture: ScreenCapture?
    private var injector: InputInjector?
    private var sessionDisplayID: CGDirectDisplayID = 0
    private var displayRevision = UUID()
    private var capturedDisplayMode: DisplayConfiguration?
    private var resizeRollbackMode: DisplayConfiguration?
    private var sessionPlacement: DesktopPlacement = .mirror
    private var currentSession: UUID?
    private var sessionLease: DesktopSessionLease?
    private var safety = DisplaySafetyState()
    private var hasCapturedFrame = false
    private var captureFailure: DesktopFailureReason?
    private var clientDecodedFrame = false
    private var announcedUpdate: String?
    private var fileStream: MacClipboardStream?
    private var supportsClipboardFiles = false
    private var peerFileByteLimit = ProtocolLimits.legacyClipboardFileBytes
    private var clipboard = ClipboardAssembler()
    private var pendingCopy: Task<Void, Never>?
    private var explicitFileTransfer = false
    private var clipboardWatch: Timer?
    private var observedBoard = 0
    private var ownBoardChange = 0
    private var lastPublishedText = ""
    private var lastInputAt = Date.distantPast
    private var timer: Timer?
    private var cursorTimer: Timer?
    private var lastCursorImage: Data?
    private var idleAssertion: IOPMAssertionID = 0
    private var displayAssertion: IOPMAssertionID = 0
    private var localMonitor: Any?
    private var globalMonitor: Any?
    private var recoveryAttempt = 0
    private var starting = false
    @Published private(set) var desiredRunning = false
    private var nextNetworkAttempt = Date.distantPast
    private var recoveryTask: Task<Void, Never>?
    private var permissionTick = 0
    private var inputCount = 0
    private var sessionMode = ""
    private var resumedSessions = 0
    private var startedSessions = 0

    init() {
        lockedUse.onStopDesktop = { [weak self] in self?.disconnectClient() }
        lockedUse.onLocked = { [weak self] in self?.finishDisplayTeardown() }
        messages.onVoiceConfigChanged = { [weak self] summary in
            self?.service?.chats.broadcastVoiceConfig(summary)
        }
        refreshPermissions()
        launchOnLogin = SMAppService.agent(plistName: "org.forconnect.app.host.agent.plist").status == .enabled
        let callback: CGDisplayReconfigurationCallBack = { displayID, flags, context in
            guard !flags.contains(.beginConfigurationFlag), let context else { return }
            let model = Unmanaged<HostModel>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                if flags.contains(.addFlag), displayID != model.display.displayID, model.privacyActive { model.restoreDisplays() }
                guard model.currentSession != nil, model.sessionPlacement == .mirror,
                      displayID == model.sessionDisplayID || model.sessionDisplayID == 0,
                      flags.contains(.removeFlag) || flags.contains(.setModeFlag) else { return }
                // Rebind capture and input together when the mirrored display
                // disappears. The logical remote desktop is not recreated.
                model.sessionDisplayID = CGMainDisplayID()
                model.injector?.updateDisplay(model.sessionDisplayID)
                model.recoverCapture()
            }
        }
        CGDisplayRegisterReconfigurationCallback(callback, Unmanaged.passUnretained(self).toOpaque())
        let restoreHotkey: (NSEvent) -> Void = { [weak self] event in
            guard event.keyCode == 53, event.modifierFlags.intersection(.deviceIndependentFlagsMask).contains([.command, .option, .control]), event.cgEvent?.getIntegerValueField(.eventSourceUserData) != InputInjector.eventMarker else { return }
            self?.restoreDisplays()
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: restoreHotkey)
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in restoreHotkey(event); return event }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.injector?.releaseAll() }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.recoverCapture()
                if self.desiredRunning, self.service?.keepsConnection != true { await self.restartSignaling() }
            }
        }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.injector?.releaseAll()
                self?.endSession()
                self?.messages.stop()
            }
        }
        startTimers()
        // First launch self-registers this Mac. An explicit Stop still persists.
        let shouldStart = UserDefaults.standard.object(forKey: "host.enabled") as? Bool ?? true
        let loginService = SMAppService.agent(plistName: "org.forconnect.app.host.agent.plist")
        let defaults = UserDefaults.standard
        if shouldStart, !serviceAddress.isEmpty, defaults.object(forKey: "host.loginConfigured") == nil {
            if loginService.status == .notRegistered {
                do { try loginService.register() }
                catch { self.error = "登录启动注册失败：" + error.localizedDescription }
            }
            launchOnLogin = loginService.status == .enabled
            if loginService.status != .notRegistered { defaults.set(true, forKey: "host.loginConfigured") }
        }
        if shouldStart, !serviceAddress.isEmpty { Task { await start() } }
    }
    func refreshPermissions() { screenPermission = CGPreflightScreenCaptureAccess(); inputPermission = AXIsProcessTrusted() }
    func requestScreenPermission() { PermissionGuide.shared.show(screen: true, model: self); _ = CGRequestScreenCaptureAccess(); refreshPermissions() }
    func requestInputPermission() { PermissionGuide.shared.show(screen: false, model: self); refreshPermissions() }
    func openPrivacySettings() { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
    func start() async {
        guard let url = gatewayURL else {
            error = "请输入完整的 HTTPS 网关地址，去掉账号、密码、查询参数和片段。"
            return
        }
        UserDefaults.standard.set(url.absoluteString, forKey: "gateway.address")
        network.configure(service: url, active: currentSession != nil)
        desiredRunning = true
        UserDefaults.standard.set(true, forKey: "host.enabled")
        guard !starting, service == nil else { return }; starting = true; defer { starting = false }
        nextNetworkAttempt = Date().addingTimeInterval(5)
        do {
            refreshPermissions()
            if bootstrapToken.isEmpty, let path = ProcessInfo.processInfo.environment["FC_BOOTSTRAP_FILE"],
               let text = try? String(contentsOfFile: path, encoding: .utf8) {
                bootstrapToken = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let service = try DesktopHostService(service: url, bootstrap: bootstrapToken)
            service.chats.manualProjects = { [weak self] in self?.messages.projects ?? [] }
            service.chats.voiceConfigProvider = { [weak self] in
                self?.messages.voiceConfigSummary ?? VoiceConfigSummary()
            }
            service.chats.thirdPartyVoiceRuntimeProvider = { [weak self] in
                self?.messages.thirdPartyRuntimeConfig()
            }
            service.files.onClipboardFilesInstalled = { [weak self] _ in
                guard let self else { return }
                self.ownBoardChange = NSPasteboard.general.changeCount
                self.observedBoard = self.ownBoardChange
            }
            service.files.resolveRemoteSelection = { [weak self] in
                guard let self else { return [] }
                let existing = MacClipboardStream.files
                if !existing.isEmpty { return existing }
                guard self.currentSession != nil,
                      let injector = self.injector,
                      NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else {
                    return []
                }
                let change = NSPasteboard.general.changeCount
                injector.copySelection()
                for _ in 0..<40 {
                    if NSPasteboard.general.changeCount != change {
                        let copied = MacClipboardStream.files
                        if !copied.isEmpty { return copied }
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return []
            }
            self.service = service; address = url.absoluteString
            registrationDeviceID = service.transport.credentials.device.id
            service.onIM = { [weak self, weak service] message in
                guard let self, self.service === service else { return }; self.messages.receive(message)
            }
            service.onICE = { [weak self, weak service] servers in
                guard let self, self.service === service else { return }
                let mode = DesktopTransportMode(rawValue: self.sessionMode) ?? .direct
                self.rtc?.updateICEServers(mode.iceServers(from: servers))
            }
            service.onPeer = { [weak self, weak service] peer in
                guard let self, self.service === service else { return }; self.accept(peer)
            }
            service.onReady = { [weak self, weak service] in
                guard let self, let service, self.service === service else { return }; self.running = true; self.bootstrapToken = ""
                self.status = self.currentSession == nil ? "等待已配对设备连接" : "桌面保持连接，正在恢复控制服务"; self.error = nil; self.keepAwake()
                service.chats.bind(self.localChat, transport: service.transport)
                self.messages.connect(service.transport)
                self.createPairingCode()
            }
            service.onDisconnect = { [weak self, weak service] in
                guard let self, self.service === service else { return }
                self.messages.disconnected()
                self.rtc?.setSignalingAvailable(false); self.peers.removeAll()
                self.running = false; self.pairingCode = ""
                self.nextNetworkAttempt = Date().addingTimeInterval(2)
                self.status = "连接服务中断，正在恢复"
            }
            service.onState = { [weak self, weak service] value in
                guard let self, self.service === service else { return }; if self.activeDevice == nil { self.status = value }
            }
            service.onPairing = { [weak self, weak service] code in
                guard let self, self.service === service else { return }; self.pairingCode = code
            }
            service.onPairingRenew = { [weak self, weak service] in
                guard let self, self.service === service, self.desiredRunning else { return }
                self.createPairingCode()
            }
            service.onDevices = { [weak self, weak service] devices in
                guard let self, self.service === service else { return }
                self.pairedDevices = devices
                let removedUnlockDevices = Set(self.lockedUse.approved.keys).subtracting(devices.map(\.id))
                for device in removedUnlockDevices { self.lockedUse.revoke(device) }
                if let lease = self.sessionLease {
                    if let device = devices.first(where: { $0.id == lease.deviceID }) { self.activeDevice = device.name }
                    else { self.endSession() }
                }
            }
            service.onError = { [weak self, weak service] value in
                guard let self, self.service === service else { return }; self.error = value
            }
            service.start()
        } catch { self.error = error.localizedDescription; status = "主机尚未就绪" }
    }
    private func restartSignaling() async {
        guard desiredRunning else { return }
        let old = service
        service = nil
        old?.stop()
        running = false
        await start()
    }
    func stop() {
        messages.stop()
        HostUpdateReadiness.cancelUpdate()
        desiredRunning = false
        UserDefaults.standard.set(false, forKey: "host.enabled")
        suspendNetwork()
        restoreDisplays(); display.destroy()
        if idleAssertion != 0 { IOPMAssertionRelease(idleAssertion); idleAssertion = 0 }
        network.finish()
        status = "主机已停止"
    }
    private func suspendNetwork() {
        endSession(); let oldPeers = peers; peers.removeAll(); oldPeers.values.forEach { $0.wire.cancel() }
        let oldService = service; service = nil; oldService?.stop()
        running = false; pairingCode = ""; nextNetworkAttempt = Date().addingTimeInterval(5)
        status = desiredRunning ? "网络不可用，等待连接服务恢复" : "主机已停止"
    }
    func createPairingCode() { service?.pair() }
    func revoke(_ device: DeviceIdentity) { lockedUse.revoke(device.id); if sessionLease?.deviceID == device.id { endSession() }; service?.revoke(device.id) }
    func setLoginItem(_ enabled: Bool) {
        do {
            let service = SMAppService.agent(plistName: "org.forconnect.app.host.agent.plist")
            if enabled { try service.register() } else { try service.unregister() }
            UserDefaults.standard.set(true, forKey: "host.loginConfigured")
            launchOnLogin = service.status == .enabled
            if enabled && !launchOnLogin { SMAppService.openSystemSettingsLoginItems() }
        } catch { self.error = error.localizedDescription }
    }
    func restoreDisplays() {
        if lockedUse.protected { disconnectClient(); return }
        if let reason = display.restorePhysicalDisplays() { error = reason; return }
        privacyActive = false; safety.restore()
        if displayAssertion != 0 { IOPMAssertionRelease(displayAssertion); displayAssertion = 0 }
        rtc?.send(.status("家中显示器已恢复。"))
    }
    func disconnectClient() { if let activePeer { peers[activePeer]?.wire.send(.end) }; endSession() }
    private func accept(_ wire: DesktopSignal) {
        guard peers.count < 8 else { wire.cancel(); return }
        let peer = HostPeer(wire); peers[wire.id] = peer

        wire.onMessage = { [weak self, weak peer] message in guard let peer else { return }; self?.receive(message, from: peer) }
        wire.onClose = { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            self.lockedUse.cancel(connectionID: peer.wire.id)
            if self.activePeer == peer.wire.id { self.rtc?.setSignalingAvailable(false); self.activePeer = nil }
            self.peers.removeValue(forKey: peer.wire.id)
        }
        refreshPermissions()
        var capabilities = HostCapabilities(hostName: Host.current().localizedName ?? "Mac", virtualDisplay: display.available, screenCapture: screenPermission, accessibility: inputPermission, audio: false, sessionResumption: true, compressionSelection: true)
        capabilities.updatePending = HostUpdateReadiness.updateRequest != nil
        capabilities.liveDisplayResize = display.available
        capabilities.simulatorWindowV1 = true
        capabilities.manualSimulatorWindowV1 = true
        capabilities.simulatorHomeButtonV1 = true
        capabilities.lockedUseV1 = true
        capabilities.codecs = (DesktopHEVC.encodingSupported ? ["H265"] : []) + ["H264", "VP9", "AV1"]
        capabilities.clipboardStreaming = true
        capabilities.opensMissionControl = true
        capabilities.directMediaOnly = true // Compatibility with direct-only clients.
        capabilities.remoteTerminalV1 = RemoteTerminal.available
        capabilities.clipboardFileByteLimit = ProtocolLimits.clipboardFileBytes
        capabilities.clipboardFiles = true; capabilities.interactiveChannelsV2 = true; capabilities.telemetry = true; capabilities.desktopExperience = true
        wire.send(.authenticated(capabilities))
    }
    private func receive(_ message: SignalMessage, from peer: HostPeer) {
        peer.lastSeen = Date()
        switch message {
        case .lockedUse(let control):
            if case .query = control { peer.lockedUseNegotiated = true }
            guard peer.lockedUseNegotiated else { return }
            if case .lock(let requestID) = control {
                guard activePeer == nil || activePeer == peer.wire.id else { peer.wire.send(.busy(activeDevice ?? "另一台设备")); return }
                endSession()
                Task {
                    do { try await lockedUse.lockRemote(); peer.wire.send(.lockedUse(.result(requestID, success: true, reason: nil))) }
                    catch { peer.wire.send(.lockedUse(.result(requestID, success: false, reason: error.localizedDescription))) }
                }
                return
            }
            guard let hostID = service?.transport.credentials.device.id else { return }
            Task {
                await lockedUse.handle(control, wire: peer.wire, hostID: hostID) { request in
                    guard self.peers[peer.wire.id] === peer else { return }
                    Task { await self.startSession(request, peer: peer) }
                }
            }
        case .resizeDisplay(let id, let width, let height):
            guard activePeer == peer.wire.id, currentSession == id, simulatorWindow == nil, sessionPlacement == .extend,
                  display.displayID != 0, display.displayID == sessionDisplayID else { return }
            guard !lockedUse.protected, !privacyActive else {
                peer.wire.send(.status("受保护的桌面暂时不能调整尺寸。")); return
            }
            guard (try? DisplayConfiguration(logicalWidth: width, logicalHeight: height).validate()) != nil else {
                peer.wire.send(.status("桌面尚未就绪或分辨率超出范围。")); return
            }
            if let reason = display.create(width: UInt32(width), height: UInt32(height), hiDPI: true) {
                peer.wire.send(.status(reason)); return
            }
            if let capturedDisplayMode { resizeRollbackMode = capturedDisplayMode }
            capturedDisplayMode = nil
            injector?.updateDisplay(sessionDisplayID)
            // Re-read the published display/filter dimensions, including HiDPI.
            // Only capture is rebound; WebRTC, input and the display ID survive.
            displayRevision = UUID()
            recoverCapture(displayChanged: true)
        case .ping: peer.wire.send(.pong)
        case .start(let request): Task { await startSession(request, peer: peer) }
        case .end: lockedUse.cancel(connectionID: peer.wire.id); if activePeer == peer.wire.id { endSession() }
        case .sdp(let type, let value): if activePeer == peer.wire.id { rtc?.receiveSDP(type: type, value: value) }
        case .ice(let sdp, let mid, let index): if activePeer == peer.wire.id { rtc?.addICE(sdp: sdp, mid: mid, index: index) }
        case .quality(_, _, let requestID, _):
            peer.wire.send(.quality(.balanced, frameRate: .standard, requestID: requestID))
        default: break
        }
    }
    private func startSession(_ request: SessionRequest, peer: HostPeer) async {
        guard request.directMediaOnly == true && request.transportMode == .direct else {
            peer.wire.send(.error("请更新客户端以协商桌面传输方式。")); return
        }
        guard LockedUseSystem.lockState == .unlocked, lockedUse.canStartDesktop else {
            peer.wire.send(.error("Mac 已锁定或正在恢复保护。请使用新版客户端的“解锁并连接”，或在 Mac 本地解锁。")); return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if lockedUse.protected {
            let continuing = request.resumeSessionID.flatMap { id in sessionLease.map { $0.mayResume(sessionID: id, deviceID: peer.wire.device.id, now: now) } } == true
            if !continuing {
                if currentSession != nil {
                    if request.takeover { endSession(); peer.wire.send(.error("原私密会话已结束。请重新连接并完成新的身份验证。")) }
                    else { peer.wire.send(.busy(activeDevice ?? "私密会话")) }
                    return
                }
                guard lockedUse.claimPrivateDesktop(connectionID: peer.wire.id, deviceID: peer.wire.device.id) else {
                    peer.wire.send(.error("此连接没有有效的一次性解锁许可。")); return
                }
            }
        }
        if let requested = request.resumeSessionID, let lease = sessionLease,
           lease.mayResume(sessionID: requested, deviceID: peer.wire.device.id, now: now), let rtc {
            activePeer = peer.wire.id; sessionLease?.activity(now: now); resumedSessions += 1
            peer.wire.send(.started(requested))
            if let captureSurface { rtc.send(.captureSurface(captureSurface)) }
            peer.wire.send(.quality(quality, frameRate: frameRate))
            rtc.setSignalingAvailable(true)
            if request.restartICE == true { rtc.updateICEServers((request.transportMode ?? .direct).iceServers(from: service?.ice ?? [])); rtc.makeOffer(iceRestart: true) }
            status = "已恢复与 \(activeDevice ?? "设备") 的控制服务"
            return
        }
        if currentSession != nil, sessionLease?.deviceID != peer.wire.device.id, !request.takeover { peer.wire.send(.busy(activeDevice ?? "另一台设备")); return }
        guard !starting else { peer.wire.send(.error("主机正在准备，请稍后重试。")); return }
        starting = true; defer { starting = false }
            if currentSession != nil { if let activePeer, activePeer != peer.wire.id { peers[activePeer]?.wire.send(.end) }; endSession() }
        do {
            let mode = request.transportMode ?? .direct
            sessionMode = mode.rawValue
            let servers = mode.iceServers(from: service?.ice ?? [])
            try request.display.validate(); refreshPermissions()
            guard screenPermission else { throw ConnectionFault.unavailable("请在 Mac 的系统设置 → 隐私与安全性 → 屏幕录制中允许 ForConnect。") }
            guard inputPermission else { throw ConnectionFault.unavailable("请在 Mac 的系统设置 → 隐私与安全性 → 辅助功能中允许 ForConnect。") }
            let placement = request.resolvedPlacement
            let changingDisplay = placement == .extend || display.displayID != 0
            sessionPlacement = placement
            if placement == .extend {
                if let reason = display.create(width: UInt32(request.display.logicalWidth), height: UInt32(request.display.logicalHeight), hiDPI: request.display.hiDPI) { throw ConnectionFault.unavailable(reason) }
                sessionDisplayID = display.displayID
            } else {
                if display.displayID != 0 { display.destroy() }
                sessionDisplayID = CGMainDisplayID()
            }
            let id = UUID(); currentSession = id; activePeer = peer.wire.id; activeDevice = peer.device?.name
            negotiatesSimulator = request.followIPhoneSimulator != nil && !lockedUse.protected
            startedSessions += 1
            sessionLease = DesktopSessionLease(sessionID: id, deviceID: peer.wire.device.id, now: ProcessInfo.processInfo.systemUptime)
            supportsInteractiveV2 = request.interactiveChannelsV2 == true
            supportsClipboardFiles = supportsInteractiveV2 && request.clipboardFiles == true
            explicitFileTransfer = request.explicitFileTransfer == true
            peerFileByteLimit = request.clipboardFileByteLimit ?? ProtocolLimits.legacyClipboardFileBytes
            logicalSessionID = request.logicalSessionID ?? id
            network.begin(logicalSessionID, service: URL(string: serviceAddress))
            streamCompression = request.compression == .compatible ? .compatible : .automatic
            recoveryAttempt = 0; hasCapturedFrame = false; captureFailure = nil; lastCursorImage = nil
            supportsExperience = request.experienceMode != nil
            injector = InputInjector(sessionID: id, displayID: sessionDisplayID, requiresFreshInput: request.freshInput == true, eventMarker: lockedUse.protected ? lockedUse.eventMarker : InputInjector.eventMarker,
                                     onCopy: { [weak self] previousChange in
                Task { @MainActor in
                    guard let self, self.currentSession == id else { return }
                    self.awaitCopiedSelection(previousChange)
                }
            })
            let session = RTCSession(host: true, iceServers: servers, transmitAudio: false, preferredCodec: streamCompression.preferredCodec, interactiveV2: supportsInteractiveV2); rtc = session
            fileStream = supportsClipboardFiles && request.clipboardStreaming == true ? MacClipboardStream(session) : nil
            fileStream?.acceptDownloads = { _, _ in true }
            startClipboardWatch()
            session.onVideoRefresh = { [weak self] in
                guard let self, self.currentSession == id else { return }
                self.capture?.refreshIfIdle()
            }
            session.onInput = { [weak injector = self.injector] packet in injector?.enqueue(packet) }
            session.onSignal = { [weak self] message in
                guard let self, self.currentSession == id, let activePeer = self.activePeer else { return }
                self.peers[activePeer]?.wire.send(message)
            }
            session.onMessage = { [weak self] message in guard self?.currentSession == id else { return }; self?.receiveControl(message) }
            session.onControlClosed = { [weak self] in
                guard let self, self.currentSession == id else { return }
                self.remoteTerminal.close()
                self.injector?.releaseAll()
                self.endSession()
            }
            session.onError = { [weak self] reason in
                guard let self, self.currentSession == id else { return }
                self.error = reason; self.endSession()
            }
            session.onState = { [weak self] state in
                guard let self, self.currentSession == id else { return }
                if state == .connected { self.status = "正在与 \(self.activeDevice ?? "设备") 连接"; self.error = nil }
                if state == .disconnected { self.injector?.releaseAll(); self.status = "连接中断，等待恢复" }
                if state == .failed { self.endSession() }
            }
            peer.wire.send(.started(id))
            status = "正在建立媒体连接"
            session.setQuality(quality, frameRate: frameRate, compression: streamCompression, experience: experienceMode)
            session.makeOffer()
            // Negotiate while capture starts. Only a changed display topology
            // needs the WindowServer publication delay.
            if changingDisplay { try await Task.sleep(for: .milliseconds(500)) }
            guard currentSession == id else { return }
            try await beginCapture(session: session)
            guard currentSession == id else { return }
            peer.wire.send(.quality(quality, frameRate: frameRate))
        } catch { peer.wire.send(.error(error.localizedDescription)); self.error = error.localizedDescription; endSession() }
    }
    private func returnToDesktop() {
        simulatorMonitor?.cancel()
        simulatorMonitor = nil
        if simulatorWindow != nil { switchCapture(to: nil) }
    }

    private func switchCapture(to window: SimulatorWindow?) {
        simulatorWindow = window
        displayRevision = UUID()
        recoveryAttempt = 0
        injector?.updateSurface(id: UUID(), simulator: nil)
        recoverCapture(displayChanged: true)
    }

    private func selectSimulatorWindow(preferredModel: String?) {
        guard negotiatesSimulator, let sessionID = currentSession, !lockedUse.protected, !privacyActive else {
            rtc?.send(.status("当前桌面会话无法切换到模拟器。"))
            return
        }
        guard simulatorMonitor == nil else { return }
        guard !starting, recoveryTask == nil else {
            rtc?.send(.status("桌面画面正在恢复，请稍后再点「模拟器」。"))
            return
        }
        simulatorMonitor = Task { [weak self] in
            var missing = 0
            while !Task.isCancelled {
                guard let self, self.currentSession == sessionID else { return }
                if self.lockedUse.protected || self.privacyActive { self.returnToDesktop(); return }
                if self.recoveryTask == nil && !self.starting {
                    let selected = self.simulatorWindow
                    let next = await self.simulatorDiscovery.find(preferredModel: preferredModel, selected: selected)
                    guard !Task.isCancelled, self.currentSession == sessionID else { return }
                    if self.lockedUse.protected || self.privacyActive { self.returnToDesktop(); return }
                    if let next {
                        missing = 0
                        if selected?.hasSameCaptureGeometry(as: next) != true || self.injector?.simulatorInputInterrupted == true {
                            self.switchCapture(to: next)
                        }
                    } else {
                        missing += 1
                        if selected == nil || missing >= 2 {
                            self.returnToDesktop()
                            if selected == nil { self.rtc?.send(.status("Mac 上没有可用的模拟器窗口。请先在 Xcode 中打开设备窗口，再点「模拟器」。")) }
                            return
                        }
                    }
                }
                do { try await Task.sleep(for: .milliseconds(750)) } catch { return }
            }
        }
    }
    private func beginCapture(session: RTCSession) async throws {
        if sessionPlacement == .extend, let reason = display.ensureRequestedMode() {
            throw ConnectionFault.unavailable(reason)
        }
        let id = currentSession
        let capture = ScreenCapture(); self.capture = capture
        capture.onVideo = { [weak session] buffer, time, metadata in session?.pushVideo(pixelBuffer: buffer, timestampNS: time, metadata: metadata) }
        let revision = displayRevision
        let displayID = sessionDisplayID == 0 ? CGMainDisplayID() : sessionDisplayID
        let mode = CGDisplayCopyDisplayMode(displayID).map {
            DisplayConfiguration(logicalWidth: $0.width, logicalHeight: $0.height, hiDPI: $0.pixelWidth > $0.width)
        }
        let target = simulatorWindow
        let surfaceID = UUID()
        if negotiatesSimulator {
            var digitizer: FCSimulatorDigitizer?
            if let target {
                digitizer = await Task.detached {
                    FCSimulatorDigitizer(deviceID: target.deviceID, developerDirectory: target.developerDirectory)
                }.value
                guard currentSession == id, self.capture === capture, !Task.isCancelled else { return }
                guard digitizer != nil else { throw ConnectionFault.unavailable("模拟器的触摸服务尚未就绪。") }
            }
            injector?.updateSurface(id: surfaceID, simulator: target, digitizer: digitizer)
        }
        capture.onFirstFrame = { [weak self, weak capture] in
            guard let self, self.currentSession == id, self.capture === capture, self.displayRevision == revision else { return }
            self.hasCapturedFrame = true; self.captureFailure = nil; self.recoveryAttempt = 0
            self.capturedDisplayMode = target == nil ? mode : nil; self.resizeRollbackMode = nil
            if self.negotiatesSimulator {
                let size = target?.frame.size ?? CGDisplayBounds(displayID).size
                let surface = CaptureSurface(id: surfaceID, simulator: target != nil,
                                             width: Int(size.width.rounded()), height: Int(size.height.rounded()),
                                             deviceScreen: target?.deviceScreen)
                self.captureSurface = surface
                session.send(.captureSurface(surface))
            }
        }
        capture.onFailure = { [weak self, weak capture] reason in guard self?.currentSession == id, self?.capture === capture else { return }; self?.captureFailure = .capture; self?.status = "正在恢复桌面采集"; self?.error = reason; self?.recoverCapture() }
        var activity: IOPMAssertionID = 0
        IOPMAssertionDeclareUserActivity("ForConnect remote session" as CFString, kIOPMUserActiveLocal, &activity)
        defer { if activity != 0 { IOPMAssertionRelease(activity) } }
        // Keep native window pixels up to the sharp profile's size limit. The encoder still uses the session's network budget.
        try await capture.start(displayID: displayID, quality: target == nil ? quality : .sharp, frameRate: frameRate,
                                captureAudio: false, excludingWindows: lockedUse.excludedWindows, simulator: target)
        if currentSession != id || self.capture !== capture || Task.isCancelled { await capture.stop() }
    }
    private func recoverCapture(displayChanged: Bool = false) {
        guard recoveryTask == nil, let id = currentSession, let session = rtc, recoveryAttempt < 4 else { return }
        if !displayChanged { recoveryAttempt += 1 }
        let delay: Duration = displayChanged ? .milliseconds(300) : .seconds(recoveryAttempt)
        let previous = capture
        recoveryTask = Task {
            await previous?.stop()
            try? await Task.sleep(for: delay)
            guard currentSession == id, !Task.isCancelled else { return }
            let revision = displayRevision
            do {
                try await beginCapture(session: session)
                guard currentSession == id, !Task.isCancelled else { return }
                recoveryTask = nil; error = nil
                if revision != displayRevision { recoverCapture(displayChanged: true) }
            }
            catch {
                guard currentSession == id, !Task.isCancelled else { return }
                recoveryTask = nil; self.error = error.localizedDescription
                if simulatorWindow != nil {
                    rtc?.send(.status("无法采集模拟器画面，正在返回 Mac 桌面。"))
                    returnToDesktop()
                    return
                }
                if revision == displayRevision, let previous = resizeRollbackMode, !lockedUse.protected, !privacyActive {
                    resizeRollbackMode = nil
                    if display.create(width: UInt32(previous.logicalWidth), height: UInt32(previous.logicalHeight), hiDPI: previous.hiDPI) == nil {
                        rtc?.send(.status("新尺寸的画面采集失败，正在恢复先前的桌面尺寸。"))
                        displayRevision = UUID()
                    }
                }
                if recoveryAttempt < 4 { recoverCapture() } else { disconnectClient(); status = "采集不可用，需要检查系统权限或锁屏状态" }
            }
        }
    }
    private func endSession() {
        simulatorMonitor?.cancel(); simulatorMonitor = nil
        simulatorWindow = nil; captureSurface = nil; negotiatesSimulator = false
        remoteTerminal.close()
        if lockedUse.protected { lockedUse.end() }
        network.pauseRates()
        recoveryTask?.cancel(); recoveryTask = nil
        capturedDisplayMode = nil; resizeRollbackMode = nil
        clientDecodedFrame = false
        currentSession = nil; sessionLease = nil; injector?.close(); injector = nil
        let oldCapture = capture; capture = nil; Task { await oldCapture?.stop() }
        fileStream?.close(); fileStream = nil
        stopClipboardWatch()
        explicitFileTransfer = false
        lastPublishedText = ""
        rtc?.close(); rtc = nil; activePeer = nil; activeDevice = nil
        pendingCopy?.cancel(); pendingCopy = nil
        clipboard.reset(); status = running ? "等待已配对设备连接" : "主机已停止"
        if !lockedUse.protected { finishDisplayTeardown() }
        // Resumption keeps the live session above; a full teardown releases
        // its virtual display and restores pending display safety changes.
    }
    private func finishDisplayTeardown() {
        guard currentSession == nil, !lockedUse.protected else { return }
        if sessionPlacement == .extend, display.displayID != 0 { display.destroy() }
        sessionDisplayID = 0; sessionPlacement = .mirror
        if privacyActive { restoreDisplays() }
        else if case .awaitingConfirmation = safety.phase { restoreDisplays() }
    }
    private let remoteTerminal = RemoteTerminal()
    private func receiveControl(_ message: SessionMessage) {
        sessionLease?.activity(now: ProcessInfo.processInfo.systemUptime)
        do {
            switch message {
            case .followIPhoneSimulator(let follow):
                if follow {
                    selectSimulatorWindow(preferredModel: activePeer.flatMap { peers[$0]?.device?.hardwareModel })
                } else { returnToDesktop() }
            case .selectSimulatorWindow(let model):
                selectSimulatorWindow(preferredModel: model)
            case .terminal(let id, let record):
                remoteTerminal.receiveHost(id, record: record, allowed: currentSession != nil && !lockedUse.protected) { [weak self] id, value in self?.rtc?.send(.terminal(id, value)) }
            case .input(let packet):
                if case .move = packet.event {} else { lastInputAt = Date() }
                try injector?.receive(packet); inputCount += 1
            case .downloadSelection(let id):
                guard let stream = fileStream, let injector else { throw ConnectionFault.unsupportedVersion }
                guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.finder" else {
                    rtc?.send(.fileStream(id, .cancel))
                    throw ConnectionFault.unavailable("请先在远端 Finder 选择文件。")
                }
                let change = NSPasteboard.general.changeCount
                injector.copySelection()
                Task { [weak self, weak session = rtc] in
                    for _ in 0..<60 {
                        guard self?.fileStream === stream else { return }
                        if NSPasteboard.general.changeCount != change {
                            let files = MacClipboardStream.files
                            if !files.isEmpty {
                                do { try await stream.send(files, downloadID: id) }
                                catch { session?.send(.status(error.localizedDescription)); session?.send(.fileStream(id, .cancel)) }
                                return
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(50))
                    }
                    session?.send(.fileStream(id, .cancel))
                    session?.send(.status("请先在远端 Finder 选择要取回的文件。"))
                }
            case .fileStream(let id, let frame): try fileStream?.receive(id, frame)
            case .fileReceipt(let id, let n, let ok): fileStream?.acknowledge(id, n, ok)
            case .clipboard(let chunk):
                guard chunk.files != true || supportsClipboardFiles else { throw ConnectionFault.unsupportedVersion }
                if let content = try clipboard.appendContent(chunk) {
                    try ClipboardBridge.install(content)
                    ownBoardChange = NSPasteboard.general.changeCount
                    observedBoard = ownBoardChange
                    if case .text(let text) = content { lastPublishedText = text }
                    pendingCopy?.cancel(); pendingCopy = nil
                    if supportsInteractiveV2 { rtc?.send(.clipboardAcknowledged(chunk.id)) }
                }
            case .decodedFrame: clientDecodedFrame = true
            case .openMissionControl(let id, _):
                guard currentSession == id else { throw ConnectionFault.staleSession }
                guard !lockedUse.protected else { throw ConnectionFault.unavailable("私密锁屏会话不支持调度中心。") }
                guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.exposelauncher") else {
                    throw ConnectionFault.unavailable("未找到系统调度中心。")
                }
                let configuration = NSWorkspace.OpenConfiguration()
                configuration.createsNewApplicationInstance = true
                NSWorkspace.shared.openApplication(at: url, configuration: configuration) { [weak session = rtc] _, error in
                    if error != nil { DispatchQueue.main.async { session?.send(.status("无法打开系统调度中心。")) } }
                }
            case .requestClipboard: sendClipboard()
            case .enablePrivacy:
                if sessionPlacement != .extend || ProcessInfo.processInfo.environment["FC_KEEP_DISPLAYS"] == "1" { return }
                guard hasCapturedFrame, simulatorWindow == nil, !privacyActive else { return }
                safety.prepare(); try safety.capturedFrame()
                if let reason = display.deactivatePhysicalDisplays() { safety.restore(); throw ConnectionFault.unavailable(reason) }
                privacyActive = true
                IOPMAssertionCreateWithName(kIOPMAssertionTypeNoDisplaySleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "ForConnect virtual desktop" as CFString, &displayAssertion)
                rtc?.send(.displayConfirmationRequired)
            case .confirmDisplay: try safety.confirm()
            case .restoreDisplay: restoreDisplays()
            case .heartbeat: lockedUse.mediaAlive(); rtc?.send(.heartbeat); if let activePeer { peers[activePeer]?.lastSeen = Date() }
            default: break
            }
        } catch { rtc?.send(.status(error.localizedDescription)) }
    }
    // Only fetch a payload after an accepted remote Copy/Cut changes the board.
    // Reading arbitrary global changes can pull Universal Clipboard from a
    // nearby iPhone, even when nobody requested a paste.
    private func awaitCopiedSelection(_ previousChange: Int) {
        pendingCopy?.cancel()
        let id = currentSession
        pendingCopy = Task { [weak self] in
            for _ in 0..<40 {
                guard !Task.isCancelled, let self, self.currentSession == id else { return }
                if NSPasteboard.general.changeCount != previousChange {
                    self.sendClipboard()
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    private func sendClipboard() {
        let session = rtc, change = NSPasteboard.general.changeCount
        Task { [weak self] in
            do {
                guard let self, self.rtc === session, NSPasteboard.general.changeCount == change else { return }
                if !MacClipboardStream.files.isEmpty {
                    if self.explicitFileTransfer {
                        session?.send(.status("请点击「传输文件」。快捷键不会传输文件。"))
                        return
                    }
                    if let stream = self.fileStream {
                        try await stream.send(MacClipboardStream.files)
                        return
                    }
                }
                guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty,
                      self.rtc === session, NSPasteboard.general.changeCount == change else { return }
                self.publishText(text)
            } catch { session?.send(.status(error.localizedDescription)) }
        }
    }
    private func publishText(_ text: String) {
        guard text != lastPublishedText, let session = rtc else { return }
        lastPublishedText = text
        do {
            let chunks = try ClipboardAssembler.splitContent(.text(text), chunkBytes: supportsInteractiveV2 ? 4096 : 24_576, peerFileByteLimit: peerFileByteLimit)
            chunks.forEach { session.send(.clipboard($0)) }
        } catch { session.send(.status(error.localizedDescription)) }
    }
    private func startClipboardWatch() {
        clipboardWatch?.invalidate()
        observedBoard = NSPasteboard.general.changeCount
        ownBoardChange = observedBoard
        clipboardWatch = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pullRemoteTextCopy() }
        }
    }
    private func stopClipboardWatch() {
        clipboardWatch?.invalidate(); clipboardWatch = nil
    }
    /// Remote menu Copy changes the host pasteboard without a client ⌘C.
    /// Only clicks and keys arm this, so pointer movement cannot import
    /// Universal Clipboard. File URLs are never forwarded.
    private func pullRemoteTextCopy() {
        let change = NSPasteboard.general.changeCount
        guard change != observedBoard else { return }
        observedBoard = change
        guard change != ownBoardChange else { return }
        guard Date().timeIntervalSince(lastInputAt) < 8 else { return }
        guard MacClipboardStream.files.isEmpty else { return }
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }
        publishText(text)
    }
    private func keepAwake() {
        if idleAssertion == 0 { IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "ForConnect unattended host" as CFString, &idleAssertion) }
    }
    private func startTimers() {
        timer?.invalidate(); cursorTimer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
            guard let self else { return }
            if self.currentSession != nil, LockedUseSystem.lockState != .unlocked { self.endSession() }
            if self.safety.shouldRestore() { self.restoreDisplays(); self.rtc?.send(.status("显示切换未确认，已恢复家中屏幕。")) }
            if self.sessionLease?.expired(now: ProcessInfo.processInfo.systemUptime) == true { self.endSession() }
            for peer in Array(self.peers.values) where self.activePeer != peer.wire.id && Date().timeIntervalSince(peer.lastSeen) > 30 {
                if self.activePeer == peer.wire.id { self.endSession() }
                peer.wire.cancel("客户端无响应")
                self.peers.removeValue(forKey: peer.wire.id)
            }
            if self.rtc != nil {
                let current = self.rtc
                current?.statistics { [weak self, weak current] value in
                    guard let self, let current, self.rtc === current else { return }
                    var stats = value
                    if let mode = self.capturedDisplayMode {
                        stats.logicalDisplaySize = DesktopLogicalSize(width: mode.logicalWidth, height: mode.logicalHeight)
                    }
                    if self.supportsExperience {
                        stats.health = self.capture?.health(sentFrames: stats.media?.frames ?? 0) ?? .init(failure: .capture)
                        stats.health?.failure = current.codecFailed ? .codec : self.captureFailure
                    }
                    self.statistics = stats
                    self.network.observe(stats, signaling: self.activePeer.flatMap { self.peers[$0]?.wire.traffic })
                    current.send(.statistics(stats))
                }
            }
            HostUpdateReadiness.write(screen: self.screenPermission, accessibility: self.inputPermission, signaling: self.running, decodedFrame: self.clientDecodedFrame)
            if let nonce = HostUpdateReadiness.updateRequest?["nonce"] as? String, self.announcedUpdate != nonce {
                self.announcedUpdate = nonce
                if self.supportsInteractiveV2 { self.rtc?.send(.updatingHost) }
            }
            self.permissionTick += 1
            if self.permissionTick >= 5 {
                self.permissionTick = 0; self.refreshPermissions()
                if self.currentSession != nil && (!self.screenPermission || !self.inputPermission) {
                    if let id = self.activePeer { self.peers[id]?.wire.send(.error(self.screenPermission ? "辅助功能权限已撤销，请在 Mac 上重新授权。" : "屏幕录制权限已撤销，请在 Mac 上重新授权。", failure: self.supportsExperience ? .permission : nil)) }
                    self.endSession(); self.error = "屏幕录制或辅助功能权限已撤销。"
                }
            }
            if self.desiredRunning, self.service?.keepsConnection != true, Date() >= self.nextNetworkAttempt { await self.restartSignaling() }
            }
        }
        cursorTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in Task { @MainActor in self?.sendCursor() } }
    }
    private func sendCursor() {
        guard let rtc, currentSession != nil else { return }
        let bounds = CGDisplayBounds(sessionDisplayID == 0 ? CGMainDisplayID() : sessionDisplayID), position = CGEvent(source: nil)?.location ?? .zero
        guard bounds.width > 0, bounds.height > 0 else { return }
        let point = NormalizedPoint(x: min(1, max(0, (position.x - bounds.minX) / bounds.width)), y: min(1, max(0, (position.y - bounds.minY) / bounds.height)))
        let cursor = NSCursor.currentSystem ?? .arrow
        var image: Data?
        if let tiff = cursor.image.tiffRepresentation, tiff != lastCursorImage {
            lastCursorImage = tiff; image = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            if (image?.count ?? 0) > 16_384 { image = nil }
        }
        rtc.send(.cursor(.init(point: point, imagePNG: image, hotX: cursor.hotSpot.x, hotY: cursor.hotSpot.y, width: cursor.image.size.width, height: cursor.image.size.height, pointerSequence: injector?.pointerSequence, hostTime: ProcessInfo.processInfo.systemUptime)))
    }
}
