import XCTest
@testable import ForConnectCore

final class DesktopICEPolicyTests: XCTestCase {
    func testOnlyDirectUDP() throws {
        let prefix = "candidate:1 1 udp 123 192.0.2.1 5000 typ "
        for kind in ["host", "srflx", "prflx"] {
            XCTAssertTrue(DesktopUDPPolicy.allowsCandidate(prefix + kind))
        }
        XCTAssertFalse(DesktopUDPPolicy.allowsCandidate(prefix + "relay"))
        XCTAssertFalse(DesktopUDPPolicy.allowsCandidate(prefix.replacingOccurrences(of: "udp", with: "tcp") + "host"))
        let sdp = ["v=0", "a=" + prefix + "host", "a=" + prefix + "relay", ""].joined(separator: "\r\n")
        let filtered = DesktopUDPPolicy.filteringSDP(sdp)
        XCTAssertTrue(filtered.contains("typ host\r\n"))
        XCTAssertFalse(filtered.contains("typ relay"))
        let mixed = RelayICE(urls: ["stun:example.org:3478", "turn:example.org:3478"])
        XCTAssertEqual(DesktopTransportMode.direct.iceServers(from: [mixed]).flatMap(\.urls), ["stun:example.org:3478"])
    }
}
