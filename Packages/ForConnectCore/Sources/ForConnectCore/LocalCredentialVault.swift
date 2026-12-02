import Foundation
import CryptoKit
import Darwin

/// Device-local encrypted storage. The master key is protected by the OS account
/// and file permissions, not a password or Keychain; this is not a defense against
/// another process already running with the same user's filesystem access.
public final class LocalCredentialVault {
    private let directory: URL
    private static let lock = NSLock()
    public init(directory: URL) { self.directory = directory }

    public func read(_ account: String) throws -> Data? {
        try transaction {
            let path = record(account)
            guard FileManager.default.fileExists(atPath: path.path) else { return nil }
            let key = try masterKey(create: false)
            return try AES.GCM.open(AES.GCM.SealedBox(combined: Data(contentsOf: path)), using: key, authenticating: Data(account.utf8))
        }
    }
    public func write(_ data: Data, account: String) throws {
        try transaction {
            let key = try masterKey(create: true)
            let sealed = try AES.GCM.seal(data, using: key, authenticating: Data(account.utf8))
            guard let combined = sealed.combined else { throw CocoaError(.fileWriteUnknown) }
            try writePrivate(combined, to: record(account))
        }
    }
    private func record(_ account: String) -> URL {
        let name = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name + ".sealed")
    }
    private func masterKey(create: Bool) throws -> SymmetricKey {
        let path = directory.appendingPathComponent("master.key")
        if FileManager.default.fileExists(atPath: path.path) {
            let bytes = try Data(contentsOf: path)
            guard bytes.count == 32 else { throw CocoaError(.fileReadCorruptFile) }
            return SymmetricKey(data: bytes)
        }
        // Never silently replace a missing key for an existing vault.
        guard create, !(try FileManager.default.contentsOfDirectory(atPath: directory.path)).contains(where: { $0.hasSuffix(".sealed") }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let key = SymmetricKey(size: .bits256)
        try writePrivate(key.withUnsafeBytes { Data($0) }, to: path)
        return key
    }
    private func transaction<T>(_ operation: () throws -> T) throws -> T {
        Self.lock.lock(); defer { Self.lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        var location = directory
        var resources = URLResourceValues(); resources.isExcludedFromBackup = true
        try location.setResourceValues(resources)
        let fd = open(directory.appendingPathComponent("vault.lock").path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw CocoaError(.fileLocking) }
        defer { flock(fd, LOCK_UN) }
        return try operation()
    }
    private func writePrivate(_ data: Data, to path: URL) throws {
        #if os(iOS)
        try data.write(to: path, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: path, options: .atomic)
        #endif
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
}
