import SwiftUI
import ForConnectCore

/// Shared by iOS and macOS so authentication cancellation and negotiation behave identically.
@MainActor final class DesktopAccessClient: ObservableObject {
    @Published var showUnlockPrompt = false
    @Published private(set) var supportsLock = false
    private(set) var privateSession = false
    private let signer = LockedUseClient()
    private weak var wire: DesktopSignal?
    private var hostID = ""
    private var deviceID = ""
    private var request: SessionRequest?
    private var pendingID: UUID?
    private var lockID: UUID?
    private var waiting = false
    private var registered = false
    private var onStatus: ((String) -> Void)?
    private var onStart: (() -> Void)?
    private var onFailure: ((String) -> Void)?
    private var onDisconnect: (() -> Void)?
    private var generation = UUID()
    func negotiate(capabilities: HostCapabilities, wire: DesktopSignal, hostID: String, deviceID: String, request: SessionRequest,
                   status: @escaping (String) -> Void, start: @escaping () -> Void,
                   failure: @escaping (String) -> Void, disconnect: @escaping () -> Void) -> Bool {
        cancel()
        supportsLock = capabilities.lockedUseV1 == true
        guard supportsLock else { return false }
        self.wire = wire; self.hostID = hostID; self.deviceID = deviceID; self.request = request
        onStatus = status; onStart = start; onFailure = failure; onDisconnect = disconnect
        waiting = true; wire.send(.lockedUse(.query)); status("正在检查 Mac 锁屏状态")
        let generation = self.generation
        Task {
            try? await Task.sleep(for: .seconds(8))
            if generation == self.generation, self.waiting { self.onFailure?("主机未返回锁屏状态，请重新连接。") }
        }
        return true
    }
    func receive(_ message: LockedUseMessage) {
        guard let wire else { return }
        switch message {
        case .status(let value):
            if pendingID != nil {
                switch value.phase {
                case .preparingProtection: onStatus?("正在准备本地屏幕保护")
                case .unlocking: onStatus?("正在解锁 Mac")
                default: break
                }
                return
            }
            guard waiting else { return }
            if value.enabled, !registered {
                registered = true
                do {
                    wire.send(.lockedUse(.registerKey(try signer.publicKey(hostID: hostID))))
                    // An unlocked desktop does not depend on unlock-key approval.
                    // Host startSession rechecks lock/protection before capture.
                    if value.lock != .unlocked { return }
                }
                catch { if value.lock != .unlocked { onFailure?(error.localizedDescription); return } }
            }
            waiting = false
            switch value.lock {
            case .unlocked:
                guard let request else { return }; onStart?(); wire.send(.start(request))
            case .locked:
                guard value.enabled, value.deviceAuthorized, value.phase != .localUnlockRequired else {
                    onFailure?(value.phase == .localUnlockRequired ? "请先在 Mac 本地解锁并恢复远程解锁。" : (value.enabled ? "解锁密钥已登记，请在 Mac 的锁屏使用设置中批准此设备后重新连接。" : (value.reason ?? "请先在 Mac 上开启锁屏使用。"))); return
                }
                showUnlockPrompt = true; onStatus?("Mac 已锁定，等待解锁确认")
            case .unknown: onFailure?("无法确认 Mac 登录会话，请在主机上检查锁屏状态。")
            }
        case .challenge(let challenge):
            guard challenge.binding.requestID == pendingID else { return }
            onStatus?("等待系统身份验证")
            let generation = self.generation
            Task {
                do {
                    let proof = try await signer.sign(challenge)
                    guard generation == self.generation, self.wire === wire, wire.ready else { return }
                    wire.send(.lockedUse(.proof(proof))); onStatus?("正在准备本地屏幕保护")
                } catch {
                    guard generation == self.generation else { return }
                    wire.send(.lockedUse(.cancel(challenge.binding.requestID)))
                    onFailure?("未完成身份验证，Mac 保持锁定。" )
                }
            }
        case .result(let id, let success, let reason):
            if id == lockID {
                lockID = nil
                if success { onDisconnect?() } else { onFailure?(reason ?? "无法确认 Mac 已锁定。") }
            } else if id == pendingID {
                pendingID = nil; signer.cancel()
                if success { privateSession = true; onStatus?("正在连接桌面"); onStart?() }
                else { onFailure?(reason ?? "Mac 未能解锁。") }
            }
        default: break
        }
    }
    func unlockAndConnect() {
        guard let wire, wire.ready, let request else { return }
        showUnlockPrompt = false
        let id = UUID(); pendingID = id
        signer.prepare(requestID: id, hostID: hostID, deviceID: deviceID)
        wire.send(.lockedUse(.prepare(id, request))); onStatus?("正在请求解锁")
        let generation = self.generation
        Task {
            try? await Task.sleep(for: .seconds(75))
            if generation == self.generation, self.pendingID == id {
                wire.send(.lockedUse(.cancel(id))); self.onFailure?("解锁等待超时，Mac 保持锁定。")
            }
        }
    }
    func lockMac() {
        guard supportsLock, let wire, wire.ready, lockID == nil else { return }
        let id = UUID(); lockID = id; wire.send(.lockedUse(.lock(id))); onStatus?("正在锁定 Mac")
    }
    func cancelPrompt() { onDisconnect?() }
    func cancel() {
        privateSession = false
        if let pendingID { wire?.send(.lockedUse(.cancel(pendingID))) }
        signer.cancel(); generation = UUID(); wire = nil; request = nil; pendingID = nil; lockID = nil
        waiting = false; registered = false; showUnlockPrompt = false; supportsLock = false
        onStatus = nil; onStart = nil; onFailure = nil; onDisconnect = nil
    }
}

struct RemoteUnlockPrompt: View {
    @ObservedObject var access: DesktopAccessClient
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .alert("Mac 已锁定", isPresented: $access.showUnlockPrompt) {
                Button("解锁并连接") { access.unlockAndConnect() }
                Button("取消", role: .cancel) { access.cancelPrompt() }
            } message: { Text("通过此设备的系统身份验证后启动私密远程桌面。本地有人操作或连接结束时，Mac 会重新锁屏。") }
    }
}
struct RemoteLockButton: View {
    @ObservedObject var access: DesktopAccessClient
    var body: some View { if access.supportsLock { Button("锁定 Mac", systemImage: "lock") { access.lockMac() } } }
}
