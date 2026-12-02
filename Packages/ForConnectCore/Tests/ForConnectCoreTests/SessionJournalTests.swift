import XCTest
@testable import ForConnectCore

final class SessionJournalTests: XCTestCase {
    func testOnlyTransitionsAreRecordedAndHistoryIsBounded() {
        var journal = SessionJournal(limit: 3)
        XCTAssertTrue(journal.record(["status": "connected", "frames": "1"]))
        XCTAssertFalse(journal.record(["status": "connected", "frames": "2"]))
        for index in 0..<10 { journal.record(["status": "recovering-\(index)"]) }
        XCTAssertEqual(journal.entries.count, 3)
        XCTAssertEqual(journal.entries.first?.state["status"], "recovering-7")
        XCTAssertEqual(journal.entries.last?.state["status"], "recovering-9")
    }
    func testPayloadsCredentialsAndUnboundedMessagesAreExcluded() throws {
        var journal = SessionJournal()
        journal.record(["clipboard": "private text", "token": "secret", "privateKey": "key", "sdp": "offer",
                        "status": String(repeating: "x", count: 2000)])
        XCTAssertEqual(journal.entries.first?.state.keys.sorted(), ["status"])
        XCTAssertEqual(journal.entries.first?.state["status"]?.count, 256)
        let data = try JSONEncoder().encode(journal.entries)
        XCTAssertEqual(try JSONDecoder().decode([SessionJournal.Entry].self, from: data), journal.entries)
    }
}
