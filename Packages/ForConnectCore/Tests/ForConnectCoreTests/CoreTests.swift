import XCTest
import CryptoKit
import Security
@testable import ForConnectCore

final class CoreTests: XCTestCase {
    func testDesktopDragEndsOutsideAndFocusReset() {
        var pointer = DesktopPointerState()
        XCTAssertNil(pointer.button(0, down: true, x: -0.1, y: 0.5, clicks: 1))
        XCTAssertNotNil(pointer.button(0, down: true, x: 0.5, y: 0.5, clicks: 1))
        XCTAssertEqual(pointer.point(x: 1.3, y: -0.1, dragging: true), .init(x: 1, y: 0))
        XCTAssertEqual(pointer.button(0, down: false, x: 1.3, y: -0.1, clicks: 8), .button(index: 0, down: false, point: .init(x: 1, y: 0), clicks: 3))
        XCTAssertTrue(pointer.buttons.isEmpty)
        XCTAssertNil(pointer.point(x: 1.3, y: 0.5, dragging: true))
        _ = pointer.button(1, down: true, x: 0.5, y: 0.5, clicks: 1)
        pointer.reset()
        XCTAssertNil(pointer.button(1, down: false, x: 0.5, y: 0.5, clicks: 1))
    }
    func testCompressionBudgetFollowsIndependentFrameRate() {
        XCTAssertEqual(Quality.balanced.bitrate(frameRate: .standard), 3_000_000)
        XCTAssertEqual(Quality.retina.bitrate(frameRate: .high), 8_000_000)
        for quality in Quality.resolutions {
            XCTAssertLessThan(quality.bitrate(frameRate: .low), quality.bitrate(frameRate: .standard))
            XCTAssertLessThan(quality.bitrate(frameRate: .standard), quality.bitrate(frameRate: .high))
        }
    }
    func testQualityFrameRateAndAcknowledgementCompatibility() throws {
        let decoder = JSONDecoder()
        let legacy = Data(#"{"quality":{"_0":"balanced"}}"#.utf8)
        guard case .quality(let quality, let fps, let id, let mode) = try decoder.decode(SignalMessage.self, from: legacy) else { return XCTFail("Wrong message") }
        XCTAssertEqual(quality, .balanced); XCTAssertNil(fps); XCTAssertNil(id); XCTAssertNil(mode)
        let requestID = UUID()
        let data = try JSONEncoder().encode(SignalMessage.quality(.retina, frameRate: .low, requestID: requestID))
        guard case .quality(let restored, let restoredFPS, let restoredID, _) = try decoder.decode(SignalMessage.self, from: data) else { return XCTFail("Wrong message") }
        XCTAssertEqual(restored, .retina); XCTAssertEqual(restoredFPS, .low); XCTAssertEqual(restoredID, requestID)
        enum LegacySignal: Decodable { case quality(Quality) }
        guard case .quality(let oldQuality) = try decoder.decode(LegacySignal.self, from: data) else { return XCTFail("Old host cannot decode") }
        XCTAssertEqual(oldQuality, .retina)
        let oldDisplay = Data(#"{"logicalWidth":1366,"logicalHeight":768,"hiDPI":true,"quality":"retina"}"#.utf8)
        XCTAssertNil(try decoder.decode(DisplayConfiguration.self, from: oldDisplay).frameRate)
        XCTAssertThrowsError(try decoder.decode(SignalMessage.self, from: Data(#"{"quality":{"_0":"balanced","frameRate":999}}"#.utf8)))
    }
    func testFramesCanBeSplitAtEveryByte() throws {
        let framed = try FrameDecoder.encode(SignalMessage.ping)
        var decoder = FrameDecoder(), messages: [Data] = []
        for byte in framed { messages += try decoder.append(Data([byte])) }
        XCTAssertEqual(messages.count, 1)
        if case .ping = try JSONDecoder().decode(SignalMessage.self, from: messages[0]) {} else { XCTFail("Wrong message") }
    }
    func testMultipleFramesInOneRead() throws {
        var decoder = FrameDecoder()
        let frames = try decoder.append(FrameDecoder.encode(SignalMessage.ping) + FrameDecoder.encode(SignalMessage.pong))
        XCTAssertEqual(frames.count, 2)
    }
    func testOversizedAndEmptyFrameHeadersAreRejected() {
        for header in [Data([0xff, 0xff, 0xff, 0xff]), Data([0, 0, 0, 0])] {
            var decoder = FrameDecoder(); XCTAssertThrowsError(try decoder.append(header))
        }
    }
    func testMalformedMessageRejected() {
        XCTAssertThrowsError(try JSONDecoder().decode(SignalMessage.self, from: Data("{\"unrecognized\":{}}".utf8)))
    }
    private func authentication(key: P256.Signing.PrivateKey, challenge: Challenge, fingerprint: String, token: String? = nil) throws -> Authentication {
        let device = DeviceIdentity(id: IdentityCrypto.deviceID(publicKey: key.publicKey.x963Representation), name: "iPad", publicKey: key.publicKey.x963Representation)
        return Authentication(device: device, signature: try key.signature(for: challenge.transcript(fingerprint: fingerprint, deviceID: device.id)).derRepresentation, pairingToken: token)
    }
    func testPairingAuthorizesOneDeviceOnlyAndPersistsIdentity() throws {
        let key = P256.Signing.PrivateKey(), challenge = Challenge(nonce: IdentityCrypto.randomBytes(count: 32))
        var gate = AuthorizationGate(); gate.openPairing(token: "token", expiresAt: Date().addingTimeInterval(120))
        let auth = try authentication(key: key, challenge: challenge, fingerprint: "host", token: "token")
        XCTAssertTrue(try gate.authorize(auth, challenge: challenge, fingerprint: "host"))
        XCTAssertFalse(try gate.authorize(auth, challenge: challenge, fingerprint: "host"))
        let other = try authentication(key: P256.Signing.PrivateKey(), challenge: challenge, fingerprint: "host", token: "token")
        XCTAssertThrowsError(try gate.authorize(other, challenge: challenge, fingerprint: "host"))
    }
    func testRevokedDeviceAndChallengeReplayRejected() throws {
        let key = P256.Signing.PrivateKey(), challenge = Challenge(nonce: IdentityCrypto.randomBytes(count: 32))
        var gate = AuthorizationGate(); gate.openPairing(token: "token", expiresAt: Date().addingTimeInterval(120))
        let auth = try authentication(key: key, challenge: challenge, fingerprint: "host", token: "token")
        _ = try gate.authorize(auth, challenge: challenge, fingerprint: "host")
        XCTAssertThrowsError(try gate.authorize(auth, challenge: Challenge(nonce: IdentityCrypto.randomBytes(count: 32)), fingerprint: "host"))
        gate.revoke(auth.device.id); XCTAssertThrowsError(try gate.authorize(auth, challenge: challenge, fingerprint: "host"))
    }
    func testExpiredPairingAndDifferentHostRejected() throws {
        let key = P256.Signing.PrivateKey(), challenge = Challenge(nonce: IdentityCrypto.randomBytes(count: 32))
        var gate = AuthorizationGate(); gate.openPairing(token: "token", expiresAt: .distantPast)
        let auth = try authentication(key: key, challenge: challenge, fingerprint: "host", token: "token")
        XCTAssertThrowsError(try gate.authorize(auth, challenge: challenge, fingerprint: "host"))
        XCTAssertFalse(IdentityCrypto.verify(auth, challenge: challenge, fingerprint: "another-host"))
    }
    func testSelfSignedCertificateContainsMatchingPublicKey() throws {
        let key = P256.Signing.PrivateKey(), data = try HostCertificate.make(key: key)
        let certificate = try XCTUnwrap(SecCertificateCreateWithData(nil, data as CFData))
        let publicKey = try XCTUnwrap(SecCertificateCopyKey(certificate))
        var error: Unmanaged<CFError>?
        let exported = try XCTUnwrap(SecKeyCopyExternalRepresentation(publicKey, &error)) as Data
        XCTAssertEqual(exported, key.publicKey.x963Representation)
        XCTAssertEqual(IdentityCrypto.fingerprint(data).count, 64)
    }
    func testInputSequenceAndSessionValidation() throws {
        let id = UUID(); var ledger = InputLedger(sessionID: id)
        let key = InputPacket(sessionID: id, sequence: 1, event: .key(hid: 4, down: true, modifiers: .command, isRepeat: false))
        XCTAssertTrue(try ledger.accept(key)); XCTAssertFalse(try ledger.accept(key))
        XCTAssertThrowsError(try ledger.accept(.init(sessionID: UUID(), sequence: 2, event: .releaseAll)))
        XCTAssertEqual(ledger.release().keys, [4]); XCTAssertTrue(ledger.pressedKeys.isEmpty)
    }
    func testPointerSequenceDoesNotDiscardReliableKey() throws {
        let id = UUID(); var ledger = InputLedger(sessionID: id)
        XCTAssertTrue(try ledger.accept(.init(sessionID: id, sequence: 100, event: .move(.init(x: 0.2, y: 0.8)))))
        XCTAssertTrue(try ledger.accept(.init(sessionID: id, sequence: 1, event: .key(hid: 4, down: true, modifiers: [], isRepeat: false))))
        XCTAssertFalse(try ledger.accept(.init(sessionID: id, sequence: 99, event: .move(.init(x: 0.3, y: 0.8)))))
    }
    func testInvalidInputAndNonfiniteValues() {
        XCTAssertThrowsError(try InputEvent.move(.init(x: .nan, y: 0)).validate())
        XCTAssertThrowsError(try InputEvent.scroll(dx: .infinity, dy: 0, phase: 0).validate())
        XCTAssertThrowsError(try InputEvent.button(index: 99, down: true, point: .init(x: 0, y: 0), clicks: 1).validate())
        XCTAssertThrowsError(try InputEvent.text(String(repeating: "中", count: 20_000)).validate())
    }
    func testViewportMappingWithLetterbox() {
        XCTAssertEqual(ViewportMapping.normalized(x: 500, y: 500, viewWidth: 1000, viewHeight: 1000, desktopWidth: 1600, desktopHeight: 900), .init(x: 0.5, y: 0.5))
        XCTAssertNil(ViewportMapping.normalized(x: 500, y: 10, viewWidth: 1000, viewHeight: 1000, desktopWidth: 1600, desktopHeight: 900))
        XCTAssertNil(ViewportMapping.normalized(x: 0, y: 0, viewWidth: 0, viewHeight: 0, desktopWidth: 1600, desktopHeight: 900))
    }
    func testClipboardUnicodeFragmentationAndDuplicates() throws {
        let text = String(repeating: "中文😀\n", count: 8000), chunks = try ClipboardAssembler.split(text)
        XCTAssertGreaterThan(chunks.count, 1)
        var assembler = ClipboardAssembler()
        XCTAssertNil(try assembler.append(chunks[0])); XCTAssertNil(try assembler.append(chunks[0]))
        var result: String?
        for chunk in chunks.dropFirst().reversed() { result = try assembler.append(chunk) }
        XCTAssertEqual(result, text)
    }
    func testClipboardSizeAndMalformedChunkRejected() {
        XCTAssertThrowsError(try ClipboardAssembler.split(String(repeating: "x", count: ProtocolLimits.clipboardBytes + 1)))
        var assembler = ClipboardAssembler()
        XCTAssertThrowsError(try assembler.append(.init(id: UUID(), index: 2, count: 1, data: Data())))
    }
    func testDisplayRollbackDeadlineAndConfirmation() throws {
        let now = Date(); var state = DisplaySafetyState()
        XCTAssertThrowsError(try state.confirm(now: now))
        state.prepare(); try state.capturedFrame(now: now)
        XCTAssertTrue(state.shouldRestore(now: now.addingTimeInterval(16)))
        XCTAssertThrowsError(try state.confirm(now: now.addingTimeInterval(16)))
        try state.confirm(now: now.addingTimeInterval(5)); XCTAssertFalse(state.shouldRestore(now: now.addingTimeInterval(20)))
        state.restore(); XCTAssertEqual(state.phase, .local)
    }
    func testReconnectBackoffIsBoundedAndResets() {
        var policy = ReconnectPolicy()
        XCTAssertEqual((0..<8).map { _ in policy.nextDelay() }, [1,2,4,8,16,30,30,30])
        policy.reset(); XCTAssertEqual(policy.nextDelay(), 1)
    }
}
