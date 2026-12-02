import XCTest
@testable import ForConnectCore

final class LocalCredentialVaultTests: XCTestCase {
    func testEncryptedRoundTripAndAccountBinding() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = LocalCredentialVault(directory: root)
        XCTAssertNil(try vault.read("missing"))
        let secret = Data("pairing-secret-test-only".utf8)
        try vault.write(secret, account: "host-a")
        XCTAssertEqual(try LocalCredentialVault(directory: root).read("host-a"), secret)
        try vault.write(Data("other".utf8), account: "host-b")
        let records = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil).filter { $0.pathExtension == "sealed" }
        for file in records {
            XCTAssertNil(try Data(contentsOf: file).range(of: secret))
            let permissions = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(permissions?.intValue, 0o600)
        }
        let first = try Data(contentsOf: records[0])
        try first.write(to: records[1])
        // Copying a ciphertext to another account must fail authentication.
        XCTAssertThrowsError(try { _ = try vault.read("host-a"); _ = try vault.read("host-b") }())
    }
    func testMissingMasterKeyDoesNotReplaceExistingCredentials() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let vault = LocalCredentialVault(directory: root)
        try vault.write(Data([1, 2, 3]), account: "host")
        try FileManager.default.removeItem(at: root.appendingPathComponent("master.key"))
        XCTAssertThrowsError(try vault.read("host"))
        XCTAssertThrowsError(try vault.write(Data([4]), account: "new-host"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("master.key").path))
    }
}
