import ActivityKit
import Foundation

struct DesktopActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var paused: Bool
    }
    let token: UUID
    let hostFingerprint: String
    var resumeURL: URL { URL(string: "forconnect://desktop/\(token.uuidString)")! }
}
