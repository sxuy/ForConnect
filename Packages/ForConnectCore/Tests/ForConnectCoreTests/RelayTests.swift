import XCTest
import CryptoKit
@testable import ForConnectCore

final class RelayTests: XCTestCase {
    func testShortPairingCodeAndCompactQR() throws {
        XCTAssertEqual(ShortPairing.code(from: "1234 5678"), "12345678")
        XCTAssertEqual(ShortPairing.link("12345678"), "forconnect://p/12345678")
        XCTAssertEqual(ShortPairing.code(from: "forconnection://p/12345678"), "12345678")
        XCTAssertEqual(ShortPairing.qrMessage(for: "forconnection://p/12345678"), "12345678")
        XCTAssertEqual(ShortPairing.qrMessage(for: "1234 5678"), "12345678")
        XCTAssertNil(ShortPairing.qrMessage(for: "forconnection://v2/abc"))
        XCTAssertFalse(ShortPairing.isOfficialService(URL(string: "https://evil.example/forconnection")!))
        for invalid in ["1234567", "123456789", "１２３４５６７８", "forconnection://p/12345678?server=evil", "https://evil/12345678"] {
            XCTAssertNil(ShortPairing.code(from: invalid))
        }
    }

    func channelPair(_ source: String = "desktop", _ target: String = "desktop") throws -> (SecureRelayChannel, SecureRelayChannel) {
        let a = P256.Signing.PrivateKey(), b = P256.Signing.PrivateKey()
        let first = try SecureRelayChannel(key: a, peer: IdentityCrypto.deviceID(publicKey: b.publicKey.x963Representation), endpoint: source, peerEndpoint: target)
        try first.localHello.verify(expectedKey: a.publicKey.x963Representation, pairingToken: nil)
        let second = try SecureRelayChannel(key: b, peer: IdentityCrypto.deviceID(publicKey: a.publicKey.x963Representation), endpoint: target, peerEndpoint: source, respondingTo: first.localHello)
        try first.accept(second.localHello, expectedKey: b.publicKey.x963Representation)
        return (first, second)
    }
    func testChatHandshakeAndLegacyInvitation() throws {
        let (client, host) = try channelPair("chat", "desktop")
        XCTAssertEqual(try host.open(client.seal(Data("text".utf8))), Data("text".utf8))
        XCTAssertEqual(try client.open(host.seal(Data("reply".utf8))), Data("reply".utf8))
        let mac = RelayDevice(name: "Mac", publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        let offer = RelayPairing(service: URL(string: "https://example.com")!, host: mac, token: String(repeating: "x", count: 43), expiresAt: Date().addingTimeInterval(60))
        let old = try offer.encoded().replacingOccurrences(of: "forconnect:", with: "forconnection:")
        XCTAssertEqual(try RelayPairing.decode(old).host.id, mac.id)
        let (fileClient, fileHost) = try channelPair("files", "desktop")
        XCTAssertEqual(try fileHost.open(fileClient.seal(Data("file-meta".utf8))), Data("file-meta".utf8))
        XCTAssertEqual(try fileClient.open(fileHost.seal(Data("file-ack".utf8))), Data("file-ack".utf8))
    }
    func testBidirectionalAndReplay() throws {
        let (a, b) = try channelPair()
        let packet = try a.seal(Data("Apple handshake".utf8))
        XCTAssertEqual(try b.open(packet), Data("Apple handshake".utf8))
        XCTAssertThrowsError(try b.open(packet))
        XCTAssertEqual(try a.open(b.seal(Data("reply".utf8))), Data("reply".utf8))
        XCTAssertThrowsError(try a.open(a.seal(Data([1]))))
    }
    func testTamperingAndCrossSession() throws {
        let (a, b) = try channelPair(), (_, other) = try channelPair()
        let valid = try a.seal(Data([1,2,3]))
        var tampered = valid
        let index = tampered.ciphertext!.startIndex; tampered.ciphertext![index] ^= 1
        XCTAssertThrowsError(try b.open(tampered))
        XCTAssertThrowsError(try other.open(valid))
        XCTAssertEqual(try b.open(valid), Data([1,2,3]))
        XCTAssertThrowsError(try a.seal(Data(repeating: 0, count: 65537)))
    }
    func testPairingSecretCannotBeReplacedByServerCredential() throws {
        let key = P256.Signing.PrivateKey(), secret = "a-real-random-pairing-secret-at-least-32-bytes"
        let channel = try SecureRelayChannel(key: key, peer: "host", endpoint: "desktop", peerEndpoint: "desktop", pairingToken: secret)
        try channel.localHello.verify(expectedKey: nil, pairingToken: secret)
        XCTAssertThrowsError(try channel.localHello.verify(expectedKey: nil, pairingToken: RelayPairing.enrollmentToken(for: secret)))
        var changed = channel.localHello; changed.receiverEndpoint = "chat"
        XCTAssertThrowsError(try changed.verify(expectedKey: key.publicKey.x963Representation, pairingToken: nil))
        XCTAssertThrowsError(try channel.localHello.verify(expectedKey: key.publicKey.x963Representation, pairingToken: nil, now: Date().addingTimeInterval(121)))
    }
    func testInvitationProofDistinguishesRePairFromTrustedReconnect() throws {
        let key = P256.Signing.PrivateKey(), token = "fresh-invitation-at-least-32-characters"
        let paired = try SecureRelayChannel(key: key, peer: "host", endpoint: "desktop", peerEndpoint: "desktop", pairingToken: token)
        XCTAssertTrue(paired.localHello.provesPairingInvitation(token))
        XCTAssertFalse(paired.localHello.provesPairingInvitation(nil))
        XCTAssertFalse(paired.localHello.provesPairingInvitation("another-invitation"))
        XCTAssertFalse(paired.localHello.provesPairingInvitation(token, now: Date().addingTimeInterval(121)))
        let reconnect = try SecureRelayChannel(key: key, peer: "host", endpoint: "desktop", peerEndpoint: "desktop")
        try reconnect.localHello.verify(expectedKey: key.publicKey.x963Representation, pairingToken: nil)
        XCTAssertFalse(reconnect.localHello.provesPairingInvitation(token))
    }
    func testResponseBoundToInitiator() throws {
        let a = P256.Signing.PrivateKey(), b = P256.Signing.PrivateKey()
        let aid = IdentityCrypto.deviceID(publicKey: a.publicKey.x963Representation), bid = IdentityCrypto.deviceID(publicKey: b.publicKey.x963Representation)
        let original = try SecureRelayChannel(key: a, peer: bid, endpoint: "desktop", peerEndpoint: "desktop")
        let next = try SecureRelayChannel(key: a, peer: bid, endpoint: "desktop", peerEndpoint: "desktop")
        let reply = try SecureRelayChannel(key: b, peer: aid, endpoint: "desktop", peerEndpoint: "desktop", respondingTo: original.localHello)
        XCTAssertThrowsError(try next.accept(reply.localHello, expectedKey: b.publicKey.x963Representation))
        try original.accept(reply.localHello, expectedKey: b.publicKey.x963Representation)
        XCTAssertThrowsError(try original.accept(reply.localHello, expectedKey: b.publicKey.x963Representation))
    }
    func testPairingValidationAndLegacyRejection() throws {
        let host = RelayDevice(name: "Mac", publicKey: P256.Signing.PrivateKey().publicKey.x963Representation)
        var offer = RelayPairing(service: URL(string: "https://connect.example.com")!, host: host, token: String(repeating: "a", count: 43), expiresAt: Date().addingTimeInterval(120))
        XCTAssertEqual(try RelayPairing.decode(offer.encoded()).host, host)
        offer.version = 1; XCTAssertThrowsError(try offer.validate()); offer.version = 2
        offer.expiresAt = .distantPast; XCTAssertThrowsError(try offer.validate()); offer.expiresAt = .distantFuture
        offer.service = URL(string: "http://example.com")!; XCTAssertThrowsError(try offer.validate())
        XCTAssertThrowsError(try RelayPairing.decode("forconnection://v1/invalid"))
        XCTAssertThrowsError(try JSONDecoder().decode(RelayMessage.self, from: Data("{bad".utf8)))
    }
}
