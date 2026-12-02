import Foundation
import Security
import CryptoKit
import ForConnectCore

enum KeychainStore {
    static let service = "org.forconnect.app.v1"
    static func read(_ account: String) throws -> Data? {
        var result: CFTypeRef?
        let status = SecItemCopyMatching([kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account, kSecReturnData: true, kSecMatchLimit: kSecMatchLimitOne] as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw error(status) }
        return result as? Data
    }
    static func write(_ data: Data, account: String) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound {
            var attributes = query; attributes[kSecValueData] = data
            attributes[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            let added = SecItemAdd(attributes as CFDictionary, nil)
            guard added == errSecSuccess else { throw error(added) }
        } else if status != errSecSuccess { throw error(status) }
    }
    static func delete(_ account: String) throws {
        let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: account]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw error(status) }
    }
    static func signingKey(account: String) throws -> P256.Signing.PrivateKey {
        if let data = try read(account) { return try .init(rawRepresentation: data) }
        let key = P256.Signing.PrivateKey()
        try write(key.rawRepresentation, account: account)
        return key
    }
    private static func error(_ code: OSStatus) -> Error {
        ConnectionFault.unavailable("钥匙串错误：\(SecCopyErrorMessageString(code, nil) as String? ?? String(code))")
    }
}

#if os(macOS)
struct ServerIdentity {
    let identity: SecIdentity
    let certificate: Data
    var fingerprint: String { IdentityCrypto.fingerprint(certificate) }
    static func load() throws -> Self {
        let key = try KeychainStore.signingKey(account: "host-tls-key")
        let certificateData: Data
        if let saved = try KeychainStore.read("host-tls-certificate") { certificateData = saved }
        else { certificateData = try HostCertificate.make(key: key); try KeychainStore.write(certificateData, account: "host-tls-certificate") }
        var error: Unmanaged<CFError>?
        guard let privateKey = SecKeyCreateWithData(key.x963Representation as CFData, [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass: kSecAttrKeyClassPrivate, kSecAttrKeySizeInBits: 256] as CFDictionary, &error),
              let certificate = SecCertificateCreateWithData(nil, certificateData as CFData) else { throw ConnectionFault.unavailable("无法创建主机 TLS 身份。") }
        guard let identity = SecIdentityCreate(nil, certificate, privateKey) else { throw ConnectionFault.unavailable("TLS 证书与主机密钥不匹配。") }
        return Self(identity: identity, certificate: certificateData)
    }
}
#endif
