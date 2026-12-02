import XCTest
@testable import ForConnectCore

final class ClipboardTests: XCTestCase {
    func testMultipleBinaryFilesRoundTripOutOfOrder() throws {
        let content = ClipboardContent.files([
            .init(name: "中文文档.txt", data: Data("拼音与 emoji 👩🏽‍💻".utf8)),
            .init(name: "binary.dat", data: Data((0..<120_000).map { UInt8($0 % 256) })),
            .init(name: "empty.txt", data: Data())
        ])
        let chunks = try ClipboardAssembler.splitContent(content)
        var assembler = ClipboardAssembler(), result: ClipboardContent?
        for chunk in chunks.reversed() {
            let decoded = try JSONDecoder().decode(ClipboardChunk.self, from: JSONEncoder().encode(chunk))
            result = try assembler.appendContent(decoded) ?? result
        }
        XCTAssertEqual(result, content)
    }
    func testInstallerAboveLegacyFileLimit() throws {
        let content = ClipboardContent.files([.init(name: "installer.dmg", data: Data(repeating: 0x5a, count: 18_400_000))])
        XCTAssertThrowsError(try ClipboardAssembler.splitContent(content, peerFileByteLimit: ProtocolLimits.legacyClipboardFileBytes))
        var assembler = ClipboardAssembler(), restored: ClipboardContent?
        for chunk in try ClipboardAssembler.splitContent(content) {
            restored = try assembler.appendContent(chunk) ?? restored
        }
        XCTAssertEqual(restored, content)
    }
    func testOldTextWireFormatIsPreserved() throws {
        let chunks = try ClipboardAssembler.split("中文测试")
        XCTAssertNil(chunks[0].files)
        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(chunks[0])) as! [String: Any]
        XCTAssertNil(json["files"])
        var assembler = ClipboardAssembler()
        XCTAssertEqual(try assembler.append(chunks[0]), "中文测试")
    }
    func testRejectsUnsafeOrCollidingNamesAndExcessSize() throws {
        for name in ["../secret", "/absolute", "..", ".", "a/b", "a\\b", "a:b", "a\0b"] {
            XCTAssertThrowsError(try ClipboardContent.files([.init(name: name, data: Data())]).validate(), name)
        }
        XCTAssertThrowsError(try ClipboardContent.files([.init(name: "A.txt", data: Data()), .init(name: "a.txt", data: Data())]).validate())
        XCTAssertThrowsError(try ClipboardContent.files([.init(name: "large", data: Data(count: ProtocolLimits.clipboardFileBytes + 1))]).validate())
        XCTAssertThrowsError(try ClipboardContent.files([]).validate())
        XCTAssertThrowsError(try ClipboardContent.files((0..<65).map { .init(name: "\($0)", data: Data()) }).validate())
    }
    func testRejectsMetadataMutationAndConflictingDuplicate() throws {
        let chunks = try ClipboardAssembler.splitContent(.files([.init(name: "test.bin", data: Data(count: 10_000))]))
        var assembler = ClipboardAssembler()
        XCTAssertNil(try assembler.appendContent(chunks[0]))
        XCTAssertNil(try assembler.appendContent(chunks[0]))
        var altered = chunks[0]; altered.data = Data([42])
        XCTAssertThrowsError(try assembler.appendContent(altered))
        XCTAssertNil(try assembler.appendContent(chunks[0]))
        altered = chunks[1]; altered.files = nil
        XCTAssertThrowsError(try assembler.appendContent(altered))
    }
    func testIncompleteAndExpiredTransfersNeverProduceFiles() throws {
        let chunks = try ClipboardAssembler.splitContent(.files([.init(name: "test.bin", data: Data(count: 10_000))]))
        var assembler = ClipboardAssembler()
        let start = Date(timeIntervalSince1970: 1000)
        XCTAssertNil(try assembler.appendContent(chunks[0], now: start))
        for chunk in chunks.dropFirst() { XCTAssertNil(try assembler.appendContent(chunk, now: start.addingTimeInterval(121))) }
        assembler.reset()
        for chunk in chunks.dropLast() { XCTAssertNil(try assembler.appendContent(chunk)) }
    }
}
