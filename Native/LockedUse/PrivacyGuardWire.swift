import Foundation
import ForConnectCore

struct PrivacyGuardConfiguration: Codable {
    var binding: UnlockBinding
    var hostPID: Int32
    var eventMarker: Int64
}
struct PrivacyGuardCommand: Codable {
    enum Action: String, Codable { case heartbeat, unlock, stop }
    var action: Action
}
struct PrivacyGuardReport: Codable {
    enum Event: String, Codable { case ready, alive, locked, failed, localInput }
    var event: Event
    var windows: [UInt32] = []
    var reason: String?
}
