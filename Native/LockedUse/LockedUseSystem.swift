import AppKit
import Security
import IOKit
import Darwin
import ForConnectCore

enum LockedUseSystem {
    static var userID: UInt32 { getuid() }
    static var auditSession: UInt32 {
        var id: SecuritySessionId = 0
        guard SessionGetInfo(callerSecuritySession, &id, nil) == errSecSuccess else { return 0 }
        return id
    }
    static var lockState: DesktopLockState {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionUserIDKey as String] as? UInt32 == userID,
              session[kCGSessionLoginDoneKey as String] as? Bool == true else { return .unknown }
        if session["CGSSessionScreenIsLocked"] as? Bool == true { return .locked }
        guard session[kCGSessionOnConsoleKey as String] as? Bool == true else { return .unknown }
        return .unlocked
    }
    private static let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY | RTLD_LOCAL)
    static var canLock: Bool { login.flatMap { dlsym($0, "SACLockScreenImmediate") } != nil }
    static func lock() throws {
        guard let symbol = login.flatMap({ dlsym($0, "SACLockScreenImmediate") }) else { throw ConnectionFault.unavailable("当前系统锁屏接口不可用。") }
        typealias Lock = @convention(c) () -> Void
        unsafeBitCast(symbol, to: Lock.self)()
    }
    /// Only invokes the existing loginwindow authentication flow. The authorization plug-in
    /// still has to consume a live permit. This is deliberately gated by real-device acceptance.
    static func requestUnlock(marker: Int64) {
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 36, keyDown: down)
            event?.setIntegerValueField(.eventSourceUserData, value: marker)
            event?.post(tap: .cghidEventTap)
        }
    }
    static var osBuild: String {
        var size = 0; sysctlbyname("kern.osversion", nil, &size, nil, 0)
        var bytes = [CChar](repeating: 0, count: max(1, size)); sysctlbyname("kern.osversion", &bytes, &size, nil, 0)
        return String(cString: bytes)
    }
    static var displayProfile: String {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success else { return "unknown" }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return "unknown" }
        return ids.prefix(Int(count)).map { id in
            "\(CGDisplayVendorNumber(id)):\(CGDisplayModelNumber(id)):\(CGDisplayPixelsWide(id))x\(CGDisplayPixelsHigh(id)):\(CGDisplayIsBuiltin(id)):\(CGDisplayIsInMirrorSet(id))"
        }.sorted().joined(separator: ",")
    }
}

struct LockedUseCertification: Codable {
    let osBuild: String
    let displayProfile: String
    let componentVersion: Int
    let evidence: String
    static let componentVersion = 1
    static func supported(bundle: Bundle = .main) -> Bool {
        guard let url = bundle.url(forResource: "LockedUseCompatibility", withExtension: "json"),
              let data = try? Data(contentsOf: url), let entries = try? JSONDecoder().decode([Self].self, from: data) else { return false }
        return entries.contains { $0.osBuild == LockedUseSystem.osBuild && $0.displayProfile == LockedUseSystem.displayProfile && $0.componentVersion == componentVersion && !$0.evidence.isEmpty }
    }
    static let unavailableReason = "此 Mac 暂不支持远程解锁。"
}
