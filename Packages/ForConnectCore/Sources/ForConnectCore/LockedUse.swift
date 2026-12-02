import Foundation
import CryptoKit

public enum DesktopLockState: String, Codable { case locked, unlocked, unknown }
public enum LockedUsePhase: String, Codable {
    case locked, awaitingAuthentication, preparingProtection, unlocking, privateSession, relocking, localUnlockRequired, unavailable
}

public struct LockedUseStatus: Codable, Equatable {
    public var lock: DesktopLockState
    public var phase: LockedUsePhase
    public var enabled: Bool
    public var deviceAuthorized: Bool
    public var reason: String?
    public init(lock: DesktopLockState, phase: LockedUsePhase, enabled: Bool = false, deviceAuthorized: Bool = false, reason: String? = nil) {
        self.lock = lock; self.phase = phase; self.enabled = enabled; self.deviceAuthorized = deviceAuthorized; self.reason = reason
    }
}

public struct UnlockBinding: Codable, Equatable {
    public let hostID: String
    public let deviceID: String
    public let userID: UInt32
    public let loginSessionID: UInt32
    public let connectionID: UUID
    public let requestID: UUID
    public init(hostID: String, deviceID: String, userID: UInt32, loginSessionID: UInt32, connectionID: UUID, requestID: UUID) {
        self.hostID = hostID; self.deviceID = deviceID; self.userID = userID; self.loginSessionID = loginSessionID
        self.connectionID = connectionID; self.requestID = requestID
    }
}

public struct UnlockChallenge: Codable, Equatable {
    public let binding: UnlockBinding
    public let nonce: Data
    public let expiresAt: Date
    public init(binding: UnlockBinding, nonce: Data = IdentityCrypto.randomBytes(count: 32), expiresAt: Date) {
        self.binding = binding; self.nonce = nonce; self.expiresAt = expiresAt
    }
    public func signingData() throws -> Data {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return Data("ForConnection/locked-use/v1\u{0}".utf8) + (try encoder.encode(self))
    }
}

public struct UnlockProof: Codable {
    public let challenge: UnlockChallenge
    public let signature: Data
    public init(challenge: UnlockChallenge, signature: Data) { self.challenge = challenge; self.signature = signature }
}

/// Negotiated explicitly after HostCapabilities.lockedUseV1. Never sent to a legacy decoder.
public enum LockedUseMessage: Codable {
    case query
    case status(LockedUseStatus)
    case registerKey(Data)
    case prepare(UUID, SessionRequest)
    case challenge(UnlockChallenge)
    case proof(UnlockProof)
    case cancel(UUID)
    case lock(UUID)
    case result(UUID, success: Bool, reason: String?)
}

public enum LockedUseFault: Error, LocalizedError {
    case denied, expired, stale, busy, invalidKey, protectionMissing, localUnlockRequired
    public var errorDescription: String? {
        switch self {
        case .denied: return "设备未获得锁屏解锁授权，或身份验证无效。"
        case .expired: return "解锁请求已过期，请重新连接。"
        case .stale: return "解锁请求所属的连接或用户会话已失效。"
        case .busy: return "另一项锁屏操作正在进行。"
        case .invalidKey: return "解锁密钥无效，请重新登记并在 Mac 上批准。"
        case .protectionMissing: return "本地屏幕保护尚未就绪，Mac 保持锁定。"
        case .localUnlockRequired: return "检测到本地操作，请先在 Mac 上正常解锁。"
        }
    }
}

/// Lives in the privileged service. Wall time is wire metadata; security deadlines use uptime.
public struct UnlockAuthority {
    public private(set) var approvedKeys: [String: Data]
    public private(set) var pending: UnlockChallenge?
    public private(set) var authorized: UnlockBinding?
    public private(set) var requiresLocalUnlock = false
    private var deadline: TimeInterval = 0
    private var permitDeadline: TimeInterval?
    public private(set) var permitConsumed = false
    public init(approvedKeys: [String: Data] = [:]) { self.approvedKeys = approvedKeys }
    public mutating func approve(deviceID: String, publicKey: Data) throws {
        guard publicKey.count == 65, (try? P256.Signing.PublicKey(x963Representation: publicKey)) != nil else { throw LockedUseFault.invalidKey }
        if approvedKeys[deviceID] != publicKey { cancel(deviceID: deviceID) }
        approvedKeys[deviceID] = publicKey
    }
    public mutating func revoke(deviceID: String) { approvedKeys.removeValue(forKey: deviceID); cancel(deviceID: deviceID) }
    public mutating func begin(_ binding: UnlockBinding, now: TimeInterval, wallTime: Date = Date()) throws -> UnlockChallenge {
        guard !requiresLocalUnlock else { throw LockedUseFault.localUnlockRequired }
        guard approvedKeys[binding.deviceID] != nil else { throw LockedUseFault.denied }
        if pending != nil, now >= deadline { cancel() }
        guard pending == nil, authorized == nil else { throw LockedUseFault.busy }
        let challenge = UnlockChallenge(binding: binding, expiresAt: wallTime.addingTimeInterval(60))
        pending = challenge; deadline = now + 60; return challenge
    }
    public mutating func verify(_ proof: UnlockProof, binding: UnlockBinding, now: TimeInterval) throws {
        guard let challenge = pending, challenge == proof.challenge, challenge.binding == binding else { throw LockedUseFault.stale }
        // A matched attempt consumes the challenge even when the signature is invalid.
        pending = nil
        guard now < deadline else { throw LockedUseFault.expired }
        guard let data = approvedKeys[binding.deviceID],
              let key = try? P256.Signing.PublicKey(x963Representation: data),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: proof.signature),
              key.isValidSignature(signature, for: try challenge.signingData()) else { throw LockedUseFault.denied }
        authorized = binding; permitConsumed = false; permitDeadline = nil
    }
    public mutating func arm(protectionReady: Bool, now: TimeInterval) throws {
        guard authorized != nil, !requiresLocalUnlock, !permitConsumed, permitDeadline == nil else { throw LockedUseFault.stale }
        guard protectionReady else { throw LockedUseFault.protectionMissing }
        permitDeadline = now + 10
    }
    public mutating func consume(userID: UInt32, loginSessionID: UInt32, now: TimeInterval) -> Bool {
        guard let binding = authorized, binding.userID == userID, binding.loginSessionID == loginSessionID,
              !requiresLocalUnlock, !permitConsumed, let expiry = permitDeadline, now < expiry else { return false }
        permitConsumed = true; permitDeadline = nil; return true
    }
    public mutating func cancel(deviceID: String? = nil) {
        if let deviceID, pending?.binding.deviceID != deviceID, authorized?.deviceID != deviceID { return }
        pending = nil; authorized = nil; permitDeadline = nil; permitConsumed = false
    }
    public mutating func localInput() { cancel(); requiresLocalUnlock = true }
    /// Call only after a locally authenticated recovery, never a distributed notification alone.
    public mutating func confirmLocalRecovery() { cancel(); requiresLocalUnlock = false }
}

/// The protector remains in place until the system's lock state is positively observed.
public struct LockedUseLifecycle {
    public private(set) var phase: LockedUsePhase = .locked
    public private(set) var requestID: UUID?
    public private(set) var localRecoveryRequired = false
    private var protectorHeartbeat: TimeInterval = 0
    private var mediaHeartbeat: TimeInterval = 0
    private var mediaDeadline: TimeInterval = 0
    public init() {}
    public mutating func begin(_ id: UUID) throws {
        guard !localRecoveryRequired else { throw LockedUseFault.localUnlockRequired }
        guard requestID == nil else { throw LockedUseFault.busy }
        requestID = id; phase = .awaitingAuthentication
    }
    public mutating func authenticated(_ id: UUID) throws { try require(id, .awaitingAuthentication); phase = .preparingProtection }
    public mutating func protected(_ id: UUID, now: TimeInterval) throws { try require(id, .preparingProtection); protectorHeartbeat = now; phase = .unlocking; mediaDeadline = now + 10 }
    public mutating func unlocked(_ id: UUID, now: TimeInterval) throws { try require(id, .unlocking); phase = .privateSession; mediaHeartbeat = now; mediaDeadline = now + 25 }
    public mutating func protectorAlive(now: TimeInterval) { protectorHeartbeat = now }
    public mutating func mediaAlive(now: TimeInterval) { mediaHeartbeat = now; mediaDeadline = now + 5 }
    public func expired(now: TimeInterval) -> Bool {
        guard phase == .unlocking || phase == .privateSession else { return false }
        return now - protectorHeartbeat >= 5 || now >= mediaDeadline
    }
    public mutating func relock(localInput: Bool = false) { localRecoveryRequired = localRecoveryRequired || localInput; phase = .relocking }
    public mutating func observedLocked() { requestID = nil; phase = localRecoveryRequired ? .localUnlockRequired : .locked }
    public mutating func confirmLocalRecovery() { requestID = nil; localRecoveryRequired = false; phase = .locked }
    private func require(_ id: UUID, _ expected: LockedUsePhase) throws { guard requestID == id, phase == expected else { throw LockedUseFault.stale } }
}
