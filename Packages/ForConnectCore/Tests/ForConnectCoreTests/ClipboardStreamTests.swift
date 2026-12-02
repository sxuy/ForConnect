import XCTest
@testable import ForConnectCore

final class ClipboardStreamTests: XCTestCase {
    func testIncompleteOrInvalidFilesNeverPublish() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let sink = try ClipboardFileSink(count: 1, root: root)
            for unsafe in ["/tmp/file", "../file", ".", "..", "line\nbreak"] {
                XCTAssertThrowsError(try sink.begin(name: unsafe, size: 1))
            }
            // Declaring a multi-terabyte file does not allocate its advertised size.
            try sink.begin(name: "large.bin", size: 1 << 42)
            try sink.append(Data([1, 2]))
            XCTAssertThrowsError(try sink.publish { _ in XCTFail("premature publication") })
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
    func testExcessBytesAndFailedPublicationCleanUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        do {
            let sink = try ClipboardFileSink(count: 1, root: root)
            try sink.begin(name: "empty", size: 0)
            XCTAssertThrowsError(try sink.append(Data([1])))
            XCTAssertThrowsError(try sink.publish { _ in throw CocoaError(.fileWriteOutOfSpace) })
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}
