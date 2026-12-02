import XCTest
@testable import ForConnectCore

final class HostCredentialStoreTests: XCTestCase {
    private struct Credential: Equatable { let hostID: String; let secret: String }
    private var entries: [String: Credential] = [:]
    private var store: HostCredentialStore<Credential> {
        HostCredentialStore(prefix: "desktop-", legacyAccount: "phone", hostID: { $0.hostID },
                            read: { self.entries[$0] }, write: { self.entries[$1] = $0 })
    }
    func testPairingAnotherHostPreservesFirstAndLegacyTunnel() throws {
        entries["phone"] = Credential(hostID: "first", secret: "old")
        XCTAssertEqual(try store.credentials(for: "first")?.secret, "old")
        try store.save(Credential(hostID: "second", secret: "new"))
        XCTAssertEqual(try store.credentials(for: "first")?.secret, "old")
        XCTAssertEqual(try store.credentials(for: "second")?.secret, "new")
        XCTAssertEqual(entries["phone"]?.secret, "old")
        XCTAssertEqual(entries["desktop-first"]?.secret, "old")
    }
    func testCredentialRefreshUpdatesOnlyItsOwnHost() throws {
        try store.save(Credential(hostID: "first", secret: "one"))
        try store.save(Credential(hostID: "second", secret: "two"))
        try store.save(Credential(hostID: "first", secret: "refreshed"))
        XCTAssertEqual(try store.credentials(for: "first")?.secret, "refreshed")
        XCTAssertEqual(try store.credentials(for: "second")?.secret, "two")
        XCTAssertNil(try store.credentials(for: "missing"))
    }
    func testMismatchedLegacyNeverConnectsAndCorruptScopedEntryFails() throws {
        entries["phone"] = Credential(hostID: "first", secret: "old")
        XCTAssertNil(try store.credentials(for: "second"))
        XCTAssertNil(entries["desktop-second"])
        entries["desktop-second"] = entries["phone"]
        XCTAssertThrowsError(try store.credentials(for: "second"))
    }
}
