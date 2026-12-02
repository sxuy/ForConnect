import Foundation
import CryptoKit

public struct ChannelHello: Codable {
    public var version = 2
    public var session: UUID
    public var sender: String
    public var receiver: String
    public var senderEndpoint: String
    public var receiverEndpoint: String
    public var publicKey: Data
    public var ephemeralKey: Data
    public var timestamp: Int64
    public var replyTo: Data?
    public var pairingProof: Data?
    public var signature: Data?

    public func transcript() throws -> Data {
        var copy = self; copy.signature = nil; copy.pairingProof = nil
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        return Data("ForConnection/channel/v2/".utf8) + (try encoder.encode(copy))
    }
    public func provesPairingInvitation(_ token: String?, now: Date = Date()) -> Bool {
        guard let token else { return false }
        do { try verify(expectedKey: nil, pairingToken: token, now: now); return true }
        catch { return false }
    }
    public func verify(expectedKey: Data?, pairingToken: String?, now: Date = Date()) throws {
        let allowedEndpoints = ["desktop", "chat", "files"]
        guard version == 2, sender == IdentityCrypto.deviceID(publicKey: publicKey),
              abs(now.timeIntervalSince1970 - Double(timestamp)) < 120,
              allowedEndpoints.contains(senderEndpoint), allowedEndpoints.contains(receiverEndpoint),
              let signature, let signing = try? P256.Signing.PublicKey(x963Representation: publicKey),
              let sig = try? P256.Signing.ECDSASignature(derRepresentation: signature),
              signing.isValidSignature(sig, for: try transcript()),
              (try? P256.KeyAgreement.PublicKey(x963Representation: ephemeralKey)) != nil else { throw ConnectionFault.untrustedDevice }
        if let expectedKey { guard expectedKey == publicKey else { throw ConnectionFault.untrustedDevice } }
        else {
            guard let pairingToken, let pairingProof,
                  HMAC<SHA256>.isValidAuthenticationCode(pairingProof, authenticating: try transcript(), using: SymmetricKey(data: Data(pairingToken.utf8))) else { throw ConnectionFault.untrustedDevice }
        }
    }
}

/// One ordered channel, one fresh ECDH exchange, separate keys for each direction.
/// Reconnection always creates a new instance; no ciphertext is replayed.
public final class SecureRelayChannel {
    public let localHello: ChannelHello
    private let ephemeral: P256.KeyAgreement.PrivateKey
    private var sendKey: SymmetricKey?
    private var receiveKey: SymmetricKey?
    private var binding = Data()
    private var sent: UInt64 = 0
    private var received: UInt64 = 0
    public var ready: Bool { sendKey != nil }

    public init(key: P256.Signing.PrivateKey, peer: String, endpoint: String, peerEndpoint: String,
                pairingToken: String? = nil, respondingTo request: ChannelHello? = nil) throws {
        ephemeral = P256.KeyAgreement.PrivateKey()
        var hello = ChannelHello(session: request?.session ?? UUID(), sender: IdentityCrypto.deviceID(publicKey: key.publicKey.x963Representation), receiver: peer,
                                 senderEndpoint: endpoint, receiverEndpoint: peerEndpoint, publicKey: key.publicKey.x963Representation,
                                 ephemeralKey: ephemeral.publicKey.x963Representation, timestamp: Int64(Date().timeIntervalSince1970))
        if let request {
            guard request.receiver == hello.sender, request.sender == peer, request.receiverEndpoint == endpoint,
                  request.senderEndpoint == peerEndpoint, request.replyTo == nil else { throw ConnectionFault.untrustedDevice }
            hello.replyTo = Data(SHA256.hash(data: try request.transcript()))
        }
        hello.signature = try key.signature(for: hello.transcript()).derRepresentation
        if let pairingToken { hello.pairingProof = Data(HMAC<SHA256>.authenticationCode(for: try hello.transcript(), using: SymmetricKey(data: Data(pairingToken.utf8)))) }
        localHello = hello
        if let request { try derive(peer: request, initiator: false) }
    }
    public func accept(_ response: ChannelHello, expectedKey: Data) throws {
        guard !ready, response.session == localHello.session, response.sender == localHello.receiver, response.receiver == localHello.sender,
              response.senderEndpoint == localHello.receiverEndpoint, response.receiverEndpoint == localHello.senderEndpoint,
              response.replyTo == Data(SHA256.hash(data: try localHello.transcript())) else { throw ConnectionFault.untrustedDevice }
        try response.verify(expectedKey: expectedKey, pairingToken: nil)
        try derive(peer: response, initiator: true)
    }
    private func derive(peer: ChannelHello, initiator: Bool) throws {
        let secret = try ephemeral.sharedSecretFromKeyAgreement(with: P256.KeyAgreement.PublicKey(x963Representation: peer.ephemeralKey))
        let first = initiator ? localHello : peer, second = initiator ? peer : localHello
        binding = Data(SHA256.hash(data: try first.transcript() + second.transcript()))
        let a = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: binding, sharedInfo: Data("initiator-to-responder".utf8), outputByteCount: 32)
        let b = secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: binding, sharedInfo: Data("responder-to-initiator".utf8), outputByteCount: 32)
        sendKey = initiator ? a : b; receiveKey = initiator ? b : a
    }
    private func nonce(_ sequence: UInt64) throws -> AES.GCM.Nonce {
        var value = sequence.bigEndian
        return try AES.GCM.Nonce(data: Data(repeating: 0, count: 4) + withUnsafeBytes(of: &value) { Data($0) })
    }
    public func seal(_ data: Data) throws -> RelayEnvelope {
        guard let sendKey, data.count <= 64 * 1024, sent < UInt64.max else { throw ConnectionFault.oversizedMessage }
        sent += 1
        let box = try AES.GCM.seal(data, using: sendKey, nonce: nonce(sent), authenticating: binding)
        var envelope = RelayEnvelope("sealed"); envelope.sequence = sent; envelope.ciphertext = box.ciphertext + box.tag
        return envelope
    }
    public func open(_ envelope: RelayEnvelope) throws -> Data {
        guard let receiveKey, envelope.type == "sealed", let sequence = envelope.sequence,
              received < UInt64.max, sequence == received + 1, let cipher = envelope.ciphertext,
              (16...(64*1024+16)).contains(cipher.count) else { throw ConnectionFault.staleSession }
        let box = try AES.GCM.SealedBox(nonce: nonce(sequence), ciphertext: cipher.dropLast(16), tag: cipher.suffix(16))
        let clear = try AES.GCM.open(box, using: receiveKey, authenticating: binding)
        received = sequence; return clear
    }
}
