import AppKit
import Combine
import ServiceManagement
import LocalAuthentication
import ForConnectCore

@MainActor final class LockedUseController: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private(set) var reason = LockedUseCertification.unavailableReason
    @Published private(set) var registered: [String: Data] = [:]
    @Published private(set) var approved: [String: Data] = [:]
    @Published private(set) var lifecycle = LockedUseLifecycle()
    var onStopDesktop: (() -> Void)?
    var onLocked: (() -> Void)?
    private var connection: NSXPCConnection?
    private var pending: (wire: DesktopSignal, request: SessionRequest, binding: UnlockBinding)?
    private var activeBinding: UnlockBinding?
    private var guardProcess: Process?
    private var guardInput: FileHandle?
    private var guardReady = false
    private var timer: Timer?
    private var daemonInFlight = false
    private var permitConsumed = false
    private var protectorSeen: TimeInterval = 0
    private var operationGeneration = UUID()
    private var launchDesktop: ((SessionRequest) -> Void)?
    private var desktopClaimed = false
    private(set) var excludedWindows: [UInt32] = []
    private(set) var eventMarker: Int64 = 0
    var protected: Bool { guardProcess != nil || lifecycle.phase == .relocking }
    // Local takeover suspends remote unlock, not ordinary access after the user has
    // unlocked the Mac locally. HostModel separately requires the real unlocked state.
    var canStartDesktop: Bool { lifecycle.phase != .relocking }
    func claimPrivateDesktop(connectionID: UUID, deviceID: String) -> Bool {
        guard lifecycle.phase == .privateSession, !desktopClaimed,
              activeBinding?.connectionID == connectionID, activeBinding?.deviceID == deviceID else { return false }
        desktopClaimed = true; return true
    }
    var supported: Bool { LockedUseCertification.supported() && LockedUseSystem.canLock }
    var componentRegistered: Bool { SMAppService.daemon(plistName: LockedUseService.plist).status == .enabled }
    init() {
        if supported { reason = "在此 Mac 上开启后，再逐台批准解锁设备。" }
        if componentRegistered { Task { await refresh() } }
    }
    func status(deviceID: String) -> LockedUseStatus {
        .init(lock: LockedUseSystem.lockState, phase: protected ? lifecycle.phase : (lifecycle.localRecoveryRequired ? .localUnlockRequired : (enabled ? .locked : .unavailable)),
              enabled: enabled && supported, deviceAuthorized: approved[deviceID] != nil, reason: enabled ? nil : reason)
    }
    func refresh() async {
        do { apply(try await call(.init(operation: .status))) }
        catch { enabled = false; reason = error.localizedDescription }
    }
    func setEnabled(_ value: Bool) async {
        guard !busy else { return }; busy = true; defer { busy = false }
        do {
            if value {
                guard supported else { throw ConnectionFault.unavailable(LockedUseCertification.unavailableReason) }
                guard Bundle.main.bundleURL.deletingLastPathComponent().path == "/Applications", CGPreflightScreenCaptureAccess(), AXIsProcessTrusted() else {
                    throw ConnectionFault.unavailable("请将应用放入 /Applications，并先授予屏幕录制和辅助功能权限。")
                }
                let login = SMAppService.agent(plistName: "org.forconnect.app.host.agent.plist")
                if login.status != .enabled { try login.register() }
                let daemon = SMAppService.daemon(plistName: LockedUseService.plist)
                if daemon.status != .enabled { try daemon.register() }
                guard daemon.status == .enabled else { SMAppService.openSystemSettingsLoginItems(); throw ConnectionFault.unavailable("请在系统登录项设置中允许 ForConnect 锁屏服务，然后再次开启。") }
                apply(try await call(.init(operation: .install)))
            } else {
                end()
                guard !protected else { throw ConnectionFault.unavailable("正在确认 Mac 已锁定，请稍后移除组件。") }
                apply(try await call(.init(operation: .uninstall)))
                try await SMAppService.daemon(plistName: LockedUseService.plist).unregister()
                connection?.invalidate(); connection = nil; enabled = false
            }
        } catch { reason = error.localizedDescription }
    }
    func approve(_ device: String, allowed: Bool) async {
        do {
            guard !protected, LockedUseSystem.lockState == .unlocked else { throw LockedUseFault.localUnlockRequired }
            if allowed {
                guard let key = registered[device] else { throw ConnectionFault.unavailable("请先在该设备上连接一次，以登记解锁密钥。") }
                let context = LAContext(); context.touchIDAuthenticationAllowableReuseDuration = 0
                guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "允许此配对设备在身份验证后解锁这台 Mac") else { throw LockedUseFault.denied }
                apply(try await call(.init(operation: .approve, deviceID: device, key: key)))
            } else { apply(try await call(.init(operation: .revoke, deviceID: device))) }
        } catch { reason = error.localizedDescription }
    }
    func recoverLocally() async {
        do {
            guard !protected, LockedUseSystem.lockState == .unlocked else { throw LockedUseFault.localUnlockRequired }
            let context = LAContext(); context.touchIDAuthenticationAllowableReuseDuration = 0
            guard try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "恢复此 Mac 的远程解锁功能") else { throw LockedUseFault.denied }
            apply(try await call(.init(operation: .localRecovery))); lifecycle.confirmLocalRecovery()
        } catch { reason = error.localizedDescription }
    }
    func revoke(_ device: String) {
        approved.removeValue(forKey: device); registered.removeValue(forKey: device)
        if pending?.binding.deviceID == device || activeBinding?.deviceID == device { end() }
        if componentRegistered { Task { _ = try? await call(.init(operation: .revoke, deviceID: device)) } }
    }
    func cancel(connectionID: UUID) {
        if pending?.binding.connectionID == connectionID { end() }
        // Active media can survive a signaling outage; its own heartbeat still controls the lease.
    }
    func handle(_ message: LockedUseMessage, wire: DesktopSignal, hostID: String, start: @escaping (SessionRequest) -> Void) async {
        do {
            switch message {
            case .query: wire.send(.lockedUse(.status(status(deviceID: wire.device.id))))
            case .registerKey(let key):
                guard componentRegistered else { wire.send(.lockedUse(.status(status(deviceID: wire.device.id)))); return }
                apply(try await call(.init(operation: .registerKey, deviceID: wire.device.id, key: key)))
                wire.send(.lockedUse(.status(status(deviceID: wire.device.id))))
            case .prepare(let id, let request):
                guard enabled, supported, LockedUseSystem.lockState == .locked, !protected, pending == nil else { throw ConnectionFault.unavailable(reason) }
                try request.display.validate()
                let binding = UnlockBinding(hostID: hostID, deviceID: wire.device.id, userID: getuid(), loginSessionID: LockedUseSystem.auditSession, connectionID: wire.id, requestID: id)
                try lifecycle.begin(id); operationGeneration = UUID()
                pending = (wire, request, binding); launchDesktop = start
                let result = try await call(.init(operation: .challenge, binding: binding))
                guard pending?.binding == binding, wire.ready, let challenge = result.challenge else { throw LockedUseFault.stale }
                wire.send(.lockedUse(.challenge(challenge)))
                // Authentication itself has a bounded lifetime, even if the peer never replies.
                Task { try? await Task.sleep(for: .seconds(60)); if self.pending?.binding == binding, self.lifecycle.phase == .awaitingAuthentication { self.end() } }
            case .proof(let proof):
                guard let pending, pending.wire === wire, pending.binding == proof.challenge.binding else { throw LockedUseFault.stale }
                let binding = pending.binding
                _ = try await call(.init(operation: .verify, binding: binding, proof: proof))
                guard self.pending?.binding == binding, wire.ready, LockedUseSystem.lockState == .locked else { throw LockedUseFault.stale }
                try lifecycle.authenticated(binding.requestID)
                wire.send(.lockedUse(.status(status(deviceID: wire.device.id))))
                try startGuard(binding)
            case .cancel(let id): if pending?.binding.requestID == id, pending?.wire === wire { end() }
            default: break
            }
        } catch {
            let request = pending?.wire === wire ? pending?.binding.requestID : nil
            if pending?.wire === wire { end() }
            if let request { wire.send(.lockedUse(.result(request, success: false, reason: error.localizedDescription))) }
            else { wire.send(.error(error.localizedDescription)) }
        }
    }
    func mediaAlive() { if lifecycle.phase == .privateSession { lifecycle.mediaAlive(now: ProcessInfo.processInfo.systemUptime) } }
    func end(localInput: Bool = false) {
        operationGeneration = UUID(); pending = nil; activeBinding = nil; launchDesktop = nil; desktopClaimed = false; permitConsumed = false
        if guardProcess != nil {
            lifecycle.relock(localInput: localInput); sendGuard(.stop)
        } else { lifecycle.relock(localInput: localInput); lifecycle.observedLocked() }
        if componentRegistered { Task { _ = try? await call(.init(operation: .cancel)) } }
    }
    func lockRemote() async throws {
        end()
        try LockedUseSystem.lock()
        for _ in 0..<30 {
            if LockedUseSystem.lockState == .locked { return }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ConnectionFault.unavailable("尚未确认 Mac 锁定，请检查主机状态。")
    }
    private func startGuard(_ binding: UnlockBinding) throws {
        let process = Process(), input = Pipe(), output = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/ForConnectPrivacyGuard")
        process.standardInput = input; process.standardOutput = output; process.standardError = FileHandle.nullDevice
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        let writer = input.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw ConnectionFault.unavailable("无法建立屏幕保护进程的控制管道。")
        }
        let marker = Int64.random(in: 1...Int64.max)
        let config = PrivacyGuardConfiguration(binding: binding, hostPID: getpid(), eventMarker: marker)
        let configurationLine = try JSONEncoder().encode(config) + Data([10])
        let generation = operationGeneration
        process.terminationHandler = { _ in Task { @MainActor in
            guard self.guardProcess === process else { return }
            self.onStopDesktop?(); self.lifecycle.relock(localInput: true)
            try? LockedUseSystem.lock()
            // The daemon is independently responsible for relocking if this process also dies.
        } }
        try process.run()
        guardProcess = process; guardInput = writer
        eventMarker = marker; excludedWindows = []; guardReady = false
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            while let chunk = try? output.fileHandleForReading.read(upToCount: 4096), !chunk.isEmpty {
                buffer.append(chunk)
                while let index = buffer.firstIndex(of: 10) {
                    let line = Data(buffer[..<index]); buffer.removeSubrange(...index)
                    if let report = try? JSONDecoder().decode(PrivacyGuardReport.self, from: line) {
                        Task { @MainActor in self.receive(report, process: process, generation: generation) }
                    }
                }
                if buffer.count > 65_536 { break }
            }
        }
        protectorSeen = ProcessInfo.processInfo.systemUptime
        timer?.invalidate(); timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in Task { @MainActor in await self.tick() } }
        try writer.write(contentsOf: configurationLine)
    }
    private func receive(_ report: PrivacyGuardReport, process: Process, generation: UUID) {
        guard guardProcess === process else { return }
        if report.event == .locked {
            guard LockedUseSystem.lockState == .locked else { return }
            process.terminationHandler = nil; guardProcess = nil; guardInput?.closeFile(); guardInput = nil
            excludedWindows = []; lifecycle.observedLocked(); timer?.invalidate(); timer = nil; onLocked?(); return
        }
        protectorSeen = ProcessInfo.processInfo.systemUptime
        switch report.event {
        case .ready:
            guard generation == operationGeneration, let pending, !report.windows.isEmpty else { end(); return }
            excludedWindows = report.windows; guardReady = true
            Task {
                do {
                    _ = try await call(.init(operation: .arm, guardPID: process.processIdentifier))
                    guard generation == operationGeneration, self.pending?.binding == pending.binding else { throw LockedUseFault.stale }
                    try lifecycle.protected(pending.binding.requestID, now: ProcessInfo.processInfo.systemUptime)
                    pending.wire.send(.lockedUse(.status(status(deviceID: pending.wire.device.id)))); sendGuard(.unlock)
                } catch { reason = error.localizedDescription; onStopDesktop?(); end() }
            }
        case .failed, .localInput:
            reason = report.reason ?? "检测到本地操作，请先在 Mac 上正常解锁。"
            onStopDesktop?(); end(localInput: report.event == .localInput)
        case .alive: lifecycle.protectorAlive(now: protectorSeen)
        case .locked: break
        }
    }
    private func tick() async {
        let now = ProcessInfo.processInfo.systemUptime
        if lifecycle.phase == .relocking {
            if LockedUseSystem.lockState == .locked, guardProcess?.isRunning != true {
                guardProcess = nil; excludedWindows = []; lifecycle.observedLocked(); timer?.invalidate(); timer = nil; onLocked?()
            } else { try? LockedUseSystem.lock(); sendGuard(.stop) }
            return
        }
        guard guardProcess != nil else { return }
        if now - protectorSeen >= 5 || lifecycle.expired(now: now) { onStopDesktop?(); end(); return }
        sendGuard(.heartbeat)
        if guardReady, !daemonInFlight {
            daemonInFlight = true
            do { permitConsumed = try await call(.init(operation: .heartbeat)).permitConsumed }
            catch { onStopDesktop?(); end() }
            daemonInFlight = false
        }
        if lifecycle.phase == .unlocking, permitConsumed, LockedUseSystem.lockState == .unlocked, let pending {
            do {
                try lifecycle.unlocked(pending.binding.requestID, now: now); activeBinding = pending.binding
                pending.wire.send(.lockedUse(.result(pending.binding.requestID, success: true, reason: nil)))
                let launch = launchDesktop; self.pending = nil; launchDesktop = nil; launch?(pending.request)
            } catch { onStopDesktop?(); end() }
        }
    }
    private func sendGuard(_ action: PrivacyGuardCommand.Action) {
        if let data = try? JSONEncoder().encode(PrivacyGuardCommand(action: action)) { try? guardInput?.write(contentsOf: data + Data([10])) }
    }
    private func apply(_ response: LockedUseServiceReply) {
        enabled = response.enabled; approved = response.authorizedDevices; registered = response.registeredKeys
        if response.requiresLocalUnlock { lifecycle.relock(localInput: true); if guardProcess == nil { lifecycle.observedLocked() } }
        reason = enabled ? "已开启；仅批准的设备可在身份验证后解锁。" : (supported ? "锁屏使用尚未开启。" : LockedUseCertification.unavailableReason)
    }
    private func call(_ request: LockedUseServiceRequest) async throws -> LockedUseServiceReply {
        if connection == nil {
            guard componentRegistered else { throw ConnectionFault.unavailable("锁屏服务尚未获系统批准。") }
            let next = NSXPCConnection(machServiceName: LockedUseService.machService, options: .privileged)
            next.setCodeSigningRequirement(try HelperSigning.requirement(identifier: LockedUseService.daemonIdentifier))
            next.remoteObjectInterface = NSXPCInterface(with: UnlockServiceProtocol.self)
            next.invalidationHandler = { Task { @MainActor in self.connection = nil; self.enabled = false; if self.protected { self.onStopDesktop?(); self.end() } } }
            next.resume(); connection = next
        }
        guard let connection else { throw LockedUseFault.denied }
        let data = try JSONEncoder().encode(request)
        return try await withCheckedThrowingContinuation { continuation in
            let reply = LockedUseReplyOnce(continuation)
            let proxy = connection.remoteObjectProxyWithErrorHandler { reply.finish(.failure($0)) } as? UnlockServiceProtocol
            proxy?.request(data) { data, error in
                if let error { reply.finish(.failure(ConnectionFault.unavailable(error))) }
                else if let data, let value = try? JSONDecoder().decode(LockedUseServiceReply.self, from: data) { reply.finish(.success(value)) }
                else { reply.finish(.failure(ConnectionFault.invalidMessage)) }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + 5) { reply.finish(.failure(ConnectionFault.unavailable("锁屏服务响应超时。"))) }
        }
    }
}

private final class LockedUseReplyOnce: @unchecked Sendable {
    let lock = NSLock()
    var continuation: CheckedContinuation<LockedUseServiceReply, Error>?
    init(_ value: CheckedContinuation<LockedUseServiceReply, Error>) { continuation = value }
    func finish(_ result: Result<LockedUseServiceReply, Error>) {
        lock.lock(); let value = continuation; continuation = nil; lock.unlock(); value?.resume(with: result)
    }
}
