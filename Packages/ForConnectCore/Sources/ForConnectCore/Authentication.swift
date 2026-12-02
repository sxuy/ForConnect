import Foundation
import CryptoKit

public enum IdentityCrypto {
    public static func fingerprint(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
    public static func deviceID(publicKey: Data) -> String { fingerprint(publicKey) }
    public static func randomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }
    public static func verify(_ auth: Authentication, challenge: Challenge, fingerprint: String) -> Bool {
        guard challenge.version == ProtocolLimits.version, challenge.nonce.count == 32,
              auth.device.id == deviceID(publicKey: auth.device.publicKey),
              auth.device.name.utf8.count <= 128,
              let key = try? P256.Signing.PublicKey(x963Representation: auth.device.publicKey),
              let signature = try? P256.Signing.ECDSASignature(derRepresentation: auth.signature) else { return false }
        return key.isValidSignature(signature, for: challenge.transcript(fingerprint: fingerprint, deviceID: auth.device.id))
    }
    public static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        // Hash both variable-length inputs first; compare a fixed-size authentication code.
        let key = SymmetricKey(data: Data("ForConnection/pairing-token-comparison".utf8))
        let code = HMAC<SHA256>.authenticationCode(for: Data(lhs.utf8), using: key)
        return HMAC<SHA256>.isValidAuthenticationCode(code, authenticating: Data(rhs.utf8), using: key)
    }
}

public struct AuthorizationGate {
    public private(set) var devices: [DeviceIdentity]
    private var pairingToken: String?
    private var expiresAt = Date.distantPast
    public init(devices: [DeviceIdentity] = []) { self.devices = devices }
    public mutating func openPairing(token: String, expiresAt: Date) { self.pairingToken = token; self.expiresAt = expiresAt }
    public mutating func closePairing() { pairingToken = nil; expiresAt = .distantPast }
    public mutating func revoke(_ id: String) { devices.removeAll { $0.id == id } }
    public mutating func authorize(_ auth: Authentication, challenge: Challenge, fingerprint: String, now: Date = Date()) throws -> Bool {
        guard IdentityCrypto.verify(auth, challenge: challenge, fingerprint: fingerprint) else { throw ConnectionFault.untrustedDevice }
        if devices.contains(where: { $0.id == auth.device.id && $0.publicKey == auth.device.publicKey }) { return false }
        guard let token = pairingToken, expiresAt > now, let supplied = auth.pairingToken,
              IdentityCrypto.constantTimeEqual(token, supplied) else { throw ConnectionFault.untrustedDevice }
        devices.append(auth.device)
        closePairing()
        return true
    }
}

/// Minimal DER writer for a pinned, self-signed TLS server certificate. Signing and
/// key generation are performed by CryptoKit; no cryptographic primitive is implemented here.
public enum HostCertificate {
    public static func make(key: P256.Signing.PrivateKey, now: Date = Date()) throws -> Data {
        let algorithm = sequence(oid([1, 2, 840, 10045, 4, 3, 2]))
        let name = sequence(tag(0x31, sequence(oid([2, 5, 4, 3]) + tag(0x0c, Data("ForConnection Host".utf8)))))
        let publicKey = sequence(sequence(oid([1, 2, 840, 10045, 2, 1]) + oid([1, 2, 840, 10045, 3, 1, 7])) + bitString(key.publicKey.x963Representation))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss'Z'"
        let validity = sequence(tag(0x18, Data(formatter.string(from: now.addingTimeInterval(-300)).utf8)) + tag(0x18, Data(formatter.string(from: now.addingTimeInterval(365 * 24 * 3600)).utf8)))
        let basicConstraints = sequence(oid([2, 5, 29, 19]) + tag(0x01, Data([0xff])) + tag(0x04, sequence(Data())))
        let usage = sequence(oid([2, 5, 29, 15]) + tag(0x01, Data([0xff])) + tag(0x04, tag(0x03, Data([7, 0x80]))))
        let extendedUsage = sequence(oid([2, 5, 29, 37]) + tag(0x04, sequence(oid([1, 3, 6, 1, 5, 5, 7, 3, 1]))))
        let extensions = tag(0xa3, sequence(basicConstraints + usage + extendedUsage))
        let serial = tag(0x02, Data([0]) + IdentityCrypto.randomBytes(count: 16))
        let tbs = sequence(tag(0xa0, tag(0x02, Data([2]))) + serial + algorithm + name + validity + name + publicKey + extensions)
        return sequence(tbs + algorithm + bitString(try key.signature(for: tbs).derRepresentation))
    }
    private static func tag(_ byte: UInt8, _ value: Data) -> Data {
        var length = value.count, bytes = [UInt8]()
        repeat { bytes.insert(UInt8(length & 255), at: 0); length >>= 8 } while length > 0
        let prefix = value.count < 128 ? Data([UInt8(value.count)]) : Data([0x80 | UInt8(bytes.count)] + bytes)
        return Data([byte]) + prefix + value
    }
    private static func sequence(_ value: Data) -> Data { tag(0x30, value) }
    private static func bitString(_ value: Data) -> Data { tag(0x03, Data([0]) + value) }
    private static func oid(_ values: [Int]) -> Data {
        var bytes = [UInt8(values[0] * 40 + values[1])]
        for value in values.dropFirst(2) {
            var remaining = value, encoded = [UInt8(value & 127)]
            remaining >>= 7
            while remaining > 0 { encoded.insert(UInt8(remaining & 127) | 128, at: 0); remaining >>= 7 }
            bytes += encoded
        }
        return tag(0x06, Data(bytes))
    }
}
