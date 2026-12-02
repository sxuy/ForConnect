import XCTest
@testable import ForConnectClient
import ForConnectCore

@MainActor final class LockedUseAuthenticationTests: XCTestCase {
    private func challenge(id: UUID = UUID(), host: String = "host", device: String = "phone", nonce: Data = Data(repeating: 7, count: 32), expires: Date = Date().addingTimeInterval(60)) -> UnlockChallenge {
        .init(binding: .init(hostID: host, deviceID: device, userID: 501, loginSessionID: 42, connectionID: UUID(), requestID: id), nonce: nonce, expiresAt: expires)
    }
    private func rejects(_ value: UnlockChallenge, client: LockedUseClient) async {
        do { _ = try await client.sign(value); XCTFail("A stale/mismatched request must not reach system authentication") }
        catch { XCTAssertTrue(error is LockedUseFault) }
    }
    func testCancellationAndUnsolicitedChallengeNeverPromptForBiometry() async {
        let client = LockedUseClient(), id = UUID()
        await rejects(challenge(id: id), client: client)
        client.prepare(requestID: id, hostID: "host", deviceID: "phone")
        client.cancel()
        await rejects(challenge(id: id), client: client)
    }
    func testMismatchedHostDeviceRequestAndExpiryRejectedBeforeKeyAccess() async {
        let client = LockedUseClient(), id = UUID()
        client.prepare(requestID: id, hostID: "host", deviceID: "phone")
        await rejects(challenge(id: id, host: "other"), client: client)
        await rejects(challenge(id: id, device: "other"), client: client)
        await rejects(challenge(), client: client)
        await rejects(challenge(id: id, nonce: Data()), client: client)
        await rejects(challenge(id: id, expires: .distantPast), client: client)
    }
}
