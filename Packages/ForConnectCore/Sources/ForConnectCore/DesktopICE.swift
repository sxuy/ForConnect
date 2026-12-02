import Darwin
import Foundation

/// Enforced at configuration, refresh and trickled/embedded candidate boundaries.
/// HTTPS/WSS signaling and DTLS-SRTP encryption are independent of this policy.
public enum DesktopUDPPolicy {
    public static func allowsServerURL(_ raw: String) -> Bool {
        guard raw.lowercased().hasPrefix("stun:") else { return false }
        let address = raw.dropFirst(5)
        guard !address.isEmpty, !address.contains("/"),
              let parts = URLComponents(string: "stun://" + address),
              let host = parts.host, !host.isEmpty, parts.user == nil, parts.password == nil,
              parts.fragment == nil, parts.query == nil || parts.query?.lowercased() == "transport=udp" else { return false }
        if let port = parts.port { return (1...65535).contains(port) }
        return true
    }
    public static func allowsCandidate(_ raw: String) -> Bool {
        let fields = raw.split(whereSeparator: { $0.isWhitespace })
        guard fields.count >= 8, fields[0].hasPrefix("candidate:") || fields[0].hasPrefix("a=candidate:") else { return false }
        guard fields[2].lowercased() == "udp", fields[6] == "typ" else { return false }
        switch fields[7].lowercased() {
        case "host", "srflx", "prflx": return true
        default: return false
        }
    }
    public static func filteringSDP(_ sdp: String) -> String {
        let separator = sdp.contains("\r\n") ? "\r\n" : "\n"
        return sdp.components(separatedBy: separator).filter {
            !$0.hasPrefix("a=candidate:") || allowsCandidate($0)
        }.joined(separator: separator)
    }
}
