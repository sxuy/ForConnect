import Foundation
import Security
import Darwin
import SystemConfiguration
import ForConnectCore

private final class ServiceState {
    let queue = DispatchQueue(label: "org.forconnect.app.locked-use.state")
    let installer = AuthorizationInstaller()
    var authority = UnlockAuthority()
    var keys: [String: Data] = [:]
    var owner: uid_t?
    var connection: UUID?
    var guardPID: Int32?
    var guardSeen: TimeInterval = 0
    var hostSeen: TimeInterval = 0
    var seenAuthorizationSessions = Set<UInt64>()
    let app: URL
    init() {
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(getpid(), &path, UInt32(path.count))
        app = URL(fileURLWithPath: String(cString: path)).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if let data = try? Data(contentsOf: Self.policyURL), let saved = try? JSONDecoder().decode(Policy.self, from: data) {
            authority = UnlockAuthority(approvedKeys: saved.approved); keys = saved.registered; owner = saved.owner
            if saved.blocked { authority.localInput() }
        }
    }
    struct Policy: Codable { var owner: uid_t?; var approved: [String: Data]; var registered: [String: Data]; var blocked: Bool }
    static var policyURL: URL { AuthorizationInstaller.directory.appendingPathComponent("devices.json") }
    func save() throws {
        try AuthorizationInstaller.ensurePrivateDirectory()
        try JSONEncoder().encode(Policy(owner: owner, approved: authority.approvedKeys, registered: keys, blocked: authority.requiresLocalUnlock)).write(to: Self.policyURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.policyURL.path)
    }
    func consoleUser() -> uid_t? {
        var uid: uid_t = 0
        guard let user = SCDynamicStoreCopyConsoleUser(nil, &uid, nil) as String?, user != "loginwindow", uid != 0 else { return nil }
        return uid
    }
    func stop(block: Bool = false) {
        if authority.authorized != nil { try? LockedUseSystem.lock() }
        if block { authority.localInput() } else { authority.cancel() }
        connection = nil; guardPID = nil; seenAuthorizationSessions.removeAll()
        try? save()
    }
    func certified() -> Bool {
        // An empty, signed compatibility manifest is intentional until real-device tests pass.
        LockedUseCertification.supported(bundle: Bundle(url: app) ?? .main)
    }
    func response() -> LockedUseServiceReply {
        .init(enabled: installer.installed && certified(), authorizedDevices: authority.approvedKeys, registeredKeys: keys, requiresLocalUnlock: authority.requiresLocalUnlock, permitConsumed: authority.permitConsumed)
    }
}

private final class HostEndpoint: NSObject, UnlockServiceProtocol {
    let state: ServiceState; let uid: uid_t; let connectionID = UUID()
    init(_ state: ServiceState, uid: uid_t) { self.state = state; self.uid = uid }
    func request(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        state.queue.async {
            do {
                guard data.count <= 65_536, self.state.consoleUser() == self.uid,
                      self.state.owner == nil || self.state.owner == self.uid else { throw LockedUseFault.denied }
                let request = try JSONDecoder().decode(LockedUseServiceRequest.self, from: data)
                let now = ProcessInfo.processInfo.systemUptime
                var result: LockedUseServiceReply?
                switch request.operation {
                case .status: break
                case .install:
                    guard self.state.certified() else { throw ConnectionFault.unavailable(LockedUseCertification.unavailableReason) }
                    let plugin = self.state.app.appendingPathComponent("Contents/PlugIns/ForConnectAuthorization.bundle")
                    try Self.validateCode(plugin, identifier: "org.forconnect.app.authorization")
                    try self.state.installer.install(from: plugin); self.state.owner = self.uid; try self.state.save()
                case .uninstall:
                    guard self.state.authority.authorized == nil else { throw LockedUseFault.busy }
                    self.state.stop(); try self.state.installer.uninstall()
                case .registerKey:
                    guard let device = request.deviceID, device.count <= 128, let key = request.key else { throw LockedUseFault.invalidKey }
                    var validator = UnlockAuthority(); try validator.approve(deviceID: device, publicKey: key)
                    if self.state.keys[device] != key {
                        self.state.authority.revoke(deviceID: device); self.state.keys[device] = key; try self.state.save()
                    }
                case .approve:
                    guard let device = request.deviceID, let key = request.key, self.state.keys[device] == key else { throw LockedUseFault.invalidKey }
                    self.state.owner = self.uid
                    try self.state.authority.approve(deviceID: device, publicKey: key); try self.state.save()
                case .revoke:
                    guard let device = request.deviceID else { throw LockedUseFault.denied }
                    self.state.authority.revoke(deviceID: device); self.state.keys.removeValue(forKey: device); try self.state.save()
                case .challenge:
                    guard self.state.installer.installed, self.state.certified(), let binding = request.binding, binding.userID == self.uid, binding.loginSessionID != 0 else { throw LockedUseFault.denied }
                    let challenge = try self.state.authority.begin(binding, now: now)
                    self.state.connection = self.connectionID
                    var value = self.state.response(); value.challenge = challenge; result = value
                case .verify:
                    guard self.state.connection == self.connectionID, let proof = request.proof, let binding = request.binding else { throw LockedUseFault.stale }
                    try self.state.authority.verify(proof, binding: binding, now: now)
                    // The guard can register before the host has received its ready report.
                    self.state.hostSeen = now
                case .arm:
                    guard self.state.connection == self.connectionID, let pid = self.state.guardPID,
                          pid == request.guardPID, now - self.state.guardSeen < 2 else { throw LockedUseFault.protectionMissing }
                    try self.state.authority.arm(protectionReady: true, now: now); self.state.hostSeen = now
                case .heartbeat:
                    guard self.state.connection == self.connectionID else { throw LockedUseFault.stale }; self.state.hostSeen = now
                case .cancel:
                    if self.state.connection == self.connectionID { self.state.stop() }
                case .localRecovery:
                    guard self.state.authority.authorized == nil else { throw LockedUseFault.busy }
                    self.state.authority.confirmLocalRecovery(); try self.state.save()
                case .localInput: throw LockedUseFault.denied
                }
                reply(try JSONEncoder().encode(result ?? self.state.response()), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }
    static func validateCode(_ url: URL, identifier: String) throws {
        var code: SecStaticCode?, requirement: SecRequirement?
        let rule = try HelperSigning.requirement(identifier: identifier)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              let code, let requirement, SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSCheckAllArchitectures), requirement) == errSecSuccess else { throw LockedUseFault.denied }
    }
    func invalidated() { state.queue.async { if self.state.connection == self.connectionID { self.state.stop() } } }
}

private final class GuardEndpoint: NSObject, UnlockServiceProtocol {
    let state: ServiceState; let uid: uid_t; let pid: pid_t
    init(_ state: ServiceState, uid: uid_t, pid: pid_t) { self.state = state; self.uid = uid; self.pid = pid }
    func request(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void) {
        state.queue.async {
            do {
                guard data.count < 65_536, let binding = self.state.authority.authorized, binding.userID == self.uid,
                      self.state.consoleUser() == self.uid else { throw LockedUseFault.stale }
                let request = try JSONDecoder().decode(LockedUseServiceRequest.self, from: data)
                guard request.binding == binding else { throw LockedUseFault.stale }
                switch request.operation {
                case .heartbeat:
                    guard let windows = request.windowIDs, !windows.isEmpty else { throw LockedUseFault.protectionMissing }
                    self.state.guardPID = self.pid; self.state.guardSeen = ProcessInfo.processInfo.systemUptime
                case .localInput: self.state.stop(block: true)
                default: throw LockedUseFault.denied
                }
                reply(try JSONEncoder().encode(self.state.response()), nil)
            } catch { reply(nil, error.localizedDescription) }
        }
    }
    func invalidated() { state.queue.async { if self.state.guardPID == self.pid { self.state.stop(block: true) } } }
}

private final class PluginEndpoint: NSObject, UnlockPluginProtocol {
    let state: ServiceState
    init(_ state: ServiceState) { self.state = state }
    func consumePermit(forUser userID: UInt32, auditSession: UInt32, authorizationSession: UInt64, withReply reply: @escaping (Bool) -> Void) {
        state.queue.async {
            let now = ProcessInfo.processInfo.systemUptime
            guard authorizationSession != 0, self.state.consoleUser() == userID,
                  !self.state.seenAuthorizationSessions.contains(authorizationSession),
                  self.state.guardPID != nil, now - self.state.guardSeen < 2, now - self.state.hostSeen < 2 else { reply(false); return }
            self.state.seenAuthorizationSessions.insert(authorizationSession)
            reply(self.state.authority.consume(userID: userID, loginSessionID: auditSession, now: now))
        }
    }
}

private final class ListenerDelegate: NSObject, NSXPCListenerDelegate {
    enum Role { case host, protector, plugin }
    let role: Role; let state: ServiceState
    init(_ role: Role, state: ServiceState) { self.role = role; self.state = state }
    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        do {
            switch role {
            case .host:
                guard connection.effectiveUserIdentifier != 0 else { return false }
                connection.setCodeSigningRequirement(try HelperSigning.requirement(identifier: LockedUseService.hostIdentifier))
                let endpoint = HostEndpoint(state, uid: connection.effectiveUserIdentifier)
                connection.exportedInterface = NSXPCInterface(with: UnlockServiceProtocol.self); connection.exportedObject = endpoint
                connection.invalidationHandler = { endpoint.invalidated() }; connection.interruptionHandler = { endpoint.invalidated() }
            case .protector:
                guard connection.effectiveUserIdentifier != 0 else { return false }
                connection.setCodeSigningRequirement(try HelperSigning.requirement(identifier: LockedUseService.guardIdentifier))
                let endpoint = GuardEndpoint(state, uid: connection.effectiveUserIdentifier, pid: connection.processIdentifier)
                connection.exportedInterface = NSXPCInterface(with: UnlockServiceProtocol.self); connection.exportedObject = endpoint
                connection.invalidationHandler = { endpoint.invalidated() }; connection.interruptionHandler = { endpoint.invalidated() }
            case .plugin:
                guard connection.effectiveUserIdentifier == 0 else { return false }
                connection.setCodeSigningRequirement("anchor apple and (identifier \"com.apple.authorizationhost\" or identifier \"com.apple.authorizationhosthelper.arm64\")")
                connection.exportedInterface = NSXPCInterface(with: UnlockPluginProtocol.self); connection.exportedObject = PluginEndpoint(state)
            }
            connection.resume(); return true
        } catch { return false }
    }
}

guard geteuid() == 0 else { exit(1) }
private let state = ServiceState()
private let roles: [(String, ListenerDelegate.Role)] = [(LockedUseService.machService, .host), (LockedUseService.guardService, .protector), (LockedUseService.pluginService, .plugin)]
private let delegates = roles.map { ListenerDelegate($0.1, state: state) }
private let listeners = roles.enumerated().map { index, role -> NSXPCListener in
    let listener = NSXPCListener(machServiceName: role.0); listener.delegate = delegates[index]; listener.resume(); return listener
}
private let watchdog = DispatchSource.makeTimerSource(queue: state.queue)
watchdog.schedule(deadline: .now() + 1, repeating: 1)
watchdog.setEventHandler {
    guard state.authority.authorized != nil, state.guardPID != nil else { return }
    let now = ProcessInfo.processInfo.systemUptime
    if now - state.guardSeen >= 5 || now - state.hostSeen >= 5 {
        // Independent best-effort fallback; the surviving user-session guard retains its covers.
        try? LockedUseSystem.lock(); state.stop(block: true)
    }
}
watchdog.resume(); RunLoop.main.run()
