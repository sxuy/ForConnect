#if os(macOS)
import Foundation
import ForConnectCore

@objc(FCUnlockServiceProtocol) protocol UnlockServiceProtocol {
    func request(_ data: Data, withReply reply: @escaping (Data?, String?) -> Void)
}
@objc(FCUnlockPluginProtocol) protocol UnlockPluginProtocol {
    func consumePermit(forUser userID: UInt32, auditSession: UInt32, authorizationSession: UInt64, withReply reply: @escaping (Bool) -> Void)
}

enum LockedUseService {
    static let machService = "org.forconnect.app.locked-use"
    static let pluginService = "org.forconnect.app.locked-use.authorization"
    static let guardService = "org.forconnect.app.locked-use.guard"
    static let plist = "org.forconnect.app.locked-use.plist"
    static let hostIdentifier = "org.forconnect.app.host"
    static let daemonIdentifier = "org.forconnect.app.locked-use"
    static let guardIdentifier = "org.forconnect.app.privacy-guard"
}

struct LockedUseServiceRequest: Codable {
    enum Operation: String, Codable { case status, install, uninstall, registerKey, approve, revoke, challenge, verify, arm, heartbeat, cancel, localInput, localRecovery }
    var operation: Operation
    var deviceID: String?
    var key: Data?
    var binding: UnlockBinding?
    var proof: UnlockProof?
    var guardPID: Int32?
    var windowIDs: [UInt32]?
}
struct LockedUseServiceReply: Codable {
    var enabled = false
    var authorizedDevices: [String: Data] = [:]
    var registeredKeys: [String: Data] = [:]
    var challenge: UnlockChallenge?
    var requiresLocalUnlock = false
    var permitConsumed = false
}
#endif
