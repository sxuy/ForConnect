import XCTest
@testable import ForConnectClient

final class DesktopBackgroundTests: XCTestCase {
    func testOnlyEstablishedOrdinarySessionMayRemainAttached() {
        XCTAssertTrue(DesktopBackgroundPolicy.keepsSession(connected: true, privateSession: false))
        XCTAssertFalse(DesktopBackgroundPolicy.keepsSession(connected: true, privateSession: true))
        XCTAssertFalse(DesktopBackgroundPolicy.keepsSession(connected: false, privateSession: false))
        XCTAssertFalse(DesktopBackgroundPolicy.keepsSession(connected: false, privateSession: true))
    }
    func testActivityLinksAreOpaqueAndDoNotAcceptPairingOrArbitraryHosts() {
        let token = UUID()
        XCTAssertEqual(DesktopBackgroundPolicy.resumeToken(from: URL(string: "forconnection://desktop/\(token)")!), token)
        for url in ["https://desktop/\(token)", "forconnection://pair/\(token)", "forconnection://desktop/not-a-token", "forconnection://desktop/\(token)/extra", "forconnection://desktop/\(token)?host=untrusted"] {
            XCTAssertNil(DesktopBackgroundPolicy.resumeToken(from: URL(string: url)!))
        }
    }
}
