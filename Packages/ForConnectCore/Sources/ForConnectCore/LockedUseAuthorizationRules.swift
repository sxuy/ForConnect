import Foundation

/// Pure transformations only. Installation performs read/compare/write and readback separately.
public enum LockedUseAuthorizationRules {
    public static let right = "system.login.screensaver"
    public static let remote = "org.forconnect.app.locked-use.remote"
    public static let fallback = "org.forconnect.app.locked-use.original"
    public static var pluginRule: [String: Any] {
        ["class": "evaluate-mechanisms", "mechanisms": ["ForConnectAuthorization:remote,privileged"],
         "shared": false, "timeout": 0, "tries": 1]
    }
    public static func normalized(_ rule: [String: Any]) -> NSDictionary {
        var result = rule; result.removeValue(forKey: "created"); result.removeValue(forKey: "modified")
        return result as NSDictionary
    }
    public static func wrapper() -> [String: Any] {
        ["class": "rule", "k-of-n": 1, "rule": [remote, fallback]]
    }
    /// authd adds ownership metadata/version and omits default false/zero properties.
    /// Use this only for readback of a write, never for the concurrent-modification guard.
    public static func matchesDefinition(_ actual: [String: Any], expected: [String: Any]) -> Bool {
        for (key, value) in expected where !["created", "modified", "identifier", "requirement", "version"].contains(key) {
            if let found = actual[key] {
                if !(found as AnyObject).isEqual(value) { return false }
            } else if (key == "shared" && (value as? Bool) == false) || (key == "timeout" && (value as? Int) == 0) { continue }
            else { return false }
        }
        return true
    }
    public static func containsOwnRule(_ rule: [String: Any]) -> Bool {
        let rules = (rule["rule"] as? [String]) ?? (rule["rule"] as? String).map { [$0] } ?? []
        return rules.contains(remote) || rules.contains(fallback)
    }
    public static func validateOriginal(_ rule: [String: Any]) throws {
        guard !containsOwnRule(rule), let kind = rule["class"] as? String,
              ["rule", "user", "evaluate-mechanisms"].contains(kind) else { throw ConnectionFault.unavailable("现有解锁策略无法安全合并，请先检查系统认证配置。") }
    }
    /// Refuse to restore a stale backup over another installer/MDM's changes.
    public static func canRestore(current: [String: Any], installed: [String: Any]) -> Bool {
        normalized(current).isEqual(normalized(installed))
    }
}
