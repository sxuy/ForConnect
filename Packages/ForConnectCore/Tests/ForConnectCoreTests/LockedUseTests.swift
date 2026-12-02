import XCTest
import CryptoKit
@testable import ForConnectCore

final class LockedUseTests: XCTestCase {
    private func binding(device: String = "phone", connection: UUID = UUID(), session: UInt32 = 42) -> UnlockBinding {
        .init(hostID: "mac", deviceID: device, userID: 501, loginSessionID: session, connectionID: connection, requestID: UUID())
    }
    private func proof(_ challenge: UnlockChallenge, key: P256.Signing.PrivateKey) throws -> UnlockProof {
        .init(challenge: challenge, signature: try key.signature(for: challenge.signingData()).derRepresentation)
    }
    func testSingleUseAndProtectionRequired() throws {
        var authority = UnlockAuthority(); let key = P256.Signing.PrivateKey(), binding = binding()
        try authority.approve(deviceID: "phone", publicKey: key.publicKey.x963Representation)
        let challenge = try authority.begin(binding, now: 10)
        let proof = try proof(challenge, key: key)
        try authority.verify(proof, binding: binding, now: 11)
        XCTAssertThrowsError(try authority.verify(proof, binding: binding, now: 12))
        XCTAssertFalse(authority.consume(userID: 501, loginSessionID: 42, now: 12))
        XCTAssertThrowsError(try authority.arm(protectionReady: false, now: 12))
        try authority.arm(protectionReady: true, now: 12)
        XCTAssertFalse(authority.consume(userID: 502, loginSessionID: 42, now: 13))
        XCTAssertFalse(authority.consume(userID: 501, loginSessionID: 43, now: 13))
        XCTAssertTrue(authority.consume(userID: 501, loginSessionID: 42, now: 13))
        XCTAssertFalse(authority.consume(userID: 501, loginSessionID: 42, now: 13))
        XCTAssertThrowsError(try authority.arm(protectionReady: true, now: 13))
    }
    func testExpiryUsesMonotonicClockAndConsumesFailedSignature() throws {
        var authority = UnlockAuthority(); let key = P256.Signing.PrivateKey(), binding = binding()
        try authority.approve(deviceID: "phone", publicKey: key.publicKey.x963Representation)
        var challenge = try authority.begin(binding, now: 10, wallTime: .distantFuture)
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: key), binding: binding, now: 70))
        challenge = try authority.begin(binding, now: 71)
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: P256.Signing.PrivateKey()), binding: binding, now: 72))
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: key), binding: binding, now: 73))
        challenge = try authority.begin(binding, now: 74)
        try authority.verify(proof(challenge, key: key), binding: binding, now: 75)
        try authority.arm(protectionReady: true, now: 76)
        XCTAssertFalse(authority.consume(userID: 501, loginSessionID: 42, now: 86))
    }
    func testBindingCancellationReplacementRevocationAndConcurrency() throws {
        var authority = UnlockAuthority(); let key = P256.Signing.PrivateKey(), binding = binding()
        try authority.approve(deviceID: "phone", publicKey: key.publicKey.x963Representation)
        let challenge = try authority.begin(binding, now: 1)
        XCTAssertThrowsError(try authority.begin(self.binding(), now: 2))
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: key), binding: self.binding(), now: 2))
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: key), binding: self.binding(device: "other"), now: 2))
        try authority.approve(deviceID: "phone", publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        XCTAssertThrowsError(try authority.verify(proof(challenge, key: key), binding: binding, now: 2))
        authority.revoke(deviceID: "phone")
        XCTAssertThrowsError(try authority.begin(binding, now: 3))
        try authority.approve(deviceID: "phone", publicKey: key.publicKey.x963Representation)
        _ = try authority.begin(binding, now: 4); authority.cancel()
        XCTAssertNil(authority.pending)
    }
    func testLocalTakeoverPersistsUntilExplicitRecovery() throws {
        var authority = UnlockAuthority(); let key = P256.Signing.PrivateKey()
        try authority.approve(deviceID: "phone", publicKey: key.publicKey.x963Representation)
        authority.localInput(); authority.cancel()
        XCTAssertThrowsError(try authority.begin(binding(), now: 0))
        authority.confirmLocalRecovery()
        XCTAssertNoThrow(try authority.begin(binding(), now: 1))
    }
    func testLifecycleLateCallbacksAndDeadlines() throws {
        var life = LockedUseLifecycle(); let id = UUID()
        try life.begin(id); try life.authenticated(id); try life.protected(id, now: 10)
        XCTAssertTrue(life.expired(now: 15))
        life.protectorAlive(now: 14)
        XCTAssertFalse(life.expired(now: 15))
        try life.unlocked(id, now: 15)
        life.protectorAlive(now: 39)
        XCTAssertTrue(life.expired(now: 40)) // 25 seconds to establish media
        life.mediaAlive(now: 40); life.protectorAlive(now: 44)
        XCTAssertTrue(life.expired(now: 45))
        life.relock(localInput: true)
        XCTAssertThrowsError(try life.unlocked(id, now: 46))
        XCTAssertEqual(life.phase, .relocking)
        life.observedLocked(); XCTAssertEqual(life.phase, .localUnlockRequired)
        XCTAssertThrowsError(try life.begin(UUID()))
        life.confirmLocalRecovery(); XCTAssertNoThrow(try life.begin(UUID()))
    }
    func testRulesPreserveThirdPartyFallbackAndRefuseConcurrentOverwrite() throws {
        let original: [String: Any] = ["class": "rule", "k-of-n": 1, "rule": ["com.openai.example.remote", "use-login-window-ui"], "comment": "preserve"]
        try LockedUseAuthorizationRules.validateOriginal(original)
        let copy = try PropertyListSerialization.propertyList(from: PropertyListSerialization.data(fromPropertyList: original, format: .xml, options: 0), format: nil) as! [String: Any]
        XCTAssertTrue(LockedUseAuthorizationRules.normalized(copy).isEqual(LockedUseAuthorizationRules.normalized(original)))
        var installed = LockedUseAuthorizationRules.wrapper(); installed["modified"] = 100
        XCTAssertTrue(LockedUseAuthorizationRules.canRestore(current: installed, installed: LockedUseAuthorizationRules.wrapper()))
        installed["rule"] = ["third-party", LockedUseAuthorizationRules.remote]
        XCTAssertFalse(LockedUseAuthorizationRules.canRestore(current: installed, installed: LockedUseAuthorizationRules.wrapper()))
        XCTAssertThrowsError(try LockedUseAuthorizationRules.validateOriginal(installed))
        XCTAssertThrowsError(try LockedUseAuthorizationRules.validateOriginal(["class": "allow"]))
    }
    func testWireRoundTripAndAbsentCapability() throws {
        let old = Data(#"{"hostName":"Mac","virtualDisplay":true,"screenCapture":true,"accessibility":true,"audio":false}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(HostCapabilities.self, from: old).lockedUseV1)
        let challenge = UnlockChallenge(binding: binding(), expiresAt: Date(timeIntervalSince1970: 1000))
        let message = SignalMessage.lockedUse(.challenge(challenge))
        let decoded = try JSONDecoder().decode(SignalMessage.self, from: JSONEncoder().encode(message))
        guard case .lockedUse(.challenge(let value)) = decoded else { return XCTFail("wrong message") }
        XCTAssertEqual(try challenge.signingData(), try value.signingData())
    }
    func testAuthdMetadataReadbackDoesNotWeakenConflictCheck() {
        let definition = LockedUseAuthorizationRules.wrapper()
        var stored = definition
        stored["identifier"] = "installer"; stored["requirement"] = "signed installer"; stored["version"] = 0; stored["created"] = 100
        XCTAssertTrue(LockedUseAuthorizationRules.matchesDefinition(stored, expected: definition))
        var concurrent = stored; concurrent["requirement"] = "other installer"
        XCTAssertFalse(LockedUseAuthorizationRules.canRestore(current: concurrent, installed: stored))
        concurrent = stored; concurrent["rule"] = ["allow"]
        XCTAssertFalse(LockedUseAuthorizationRules.matchesDefinition(concurrent, expected: definition))
    }
}
