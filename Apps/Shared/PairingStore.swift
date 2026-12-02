import Foundation
import CryptoKit
import ForConnectCore

enum PairingStore {
    private static let vault = LocalCredentialVault(directory:
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("org.forconnect.app/Credentials")
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "desktop"))

    static func readData(_ account: String) throws -> Data? {
        let name = "v1:" + account
        if let saved = try vault.read(name) { return saved }
        guard let legacy = try KeychainStore.read(account) else { return nil }
        try vault.write(legacy, account: name)
        return legacy
    }
    static func writeData(_ data: Data, account: String) throws { try vault.write(data, account: "v1:" + account) }
    static func read<T: Codable>(_ account: String, as type: T.Type) throws -> T? {
        let name = "v2:" + account
        guard let saved = try vault.read(name) else { return nil }
        return try JSONDecoder().decode(type, from: saved)
    }
    static func write<T: Encodable>(_ value: T, account: String) throws {
        try vault.write(JSONEncoder().encode(value), account: "v2:" + account)
    }
    static func signingKey(account: String) throws -> P256.Signing.PrivateKey {
        if let data = try readData(account) { return try .init(rawRepresentation: data) }
        let key = P256.Signing.PrivateKey()
        try writeData(key.rawRepresentation, account: account)
        return key
    }
}
