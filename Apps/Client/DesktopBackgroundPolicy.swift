import Foundation

/// Only an established ordinary desktop may remain attached when iOS backgrounds
/// the app. This is permission to retain resources, not a background execution grant.
enum DesktopBackgroundPolicy {
    static func keepsSession(connected: Bool, privateSession: Bool) -> Bool {
        connected && !privateSession
    }
    static func resumeToken(from url: URL) -> UUID? {
        guard (url.scheme == "forconnect" || url.scheme == "forconnection"), url.host == "desktop", url.query == nil,
              url.fragment == nil, url.pathComponents.count == 2 else { return nil }
        return UUID(uuidString: url.lastPathComponent)
    }
}
