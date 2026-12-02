import XCTest
@testable import ForConnectCore

final class DeviceIconTests: XCTestCase {
    func testHardwareRegistryDataIsBoundedAndNullTerminated() {
        XCTAssertEqual(DeviceIcon.decodeHardwareModel(Data("Mac Studio\0ignored".utf8)), "Mac Studio")
        XCTAssertEqual(DeviceIcon.decodeHardwareModel(Data("MacBook Air (13-inch, M4, 2025)".utf8)), "MacBook Air (13-inch, M4, 2025)")
        XCTAssertNil(DeviceIcon.decodeHardwareModel(Data()))
        XCTAssertNil(DeviceIcon.decodeHardwareModel(Data([0, 1])))
        XCTAssertNil(DeviceIcon.decodeHardwareModel(Data([0xff])))
        XCTAssertNil(DeviceIcon.decodeHardwareModel(Data(repeating: 65, count: 257)))
    }
    func testHardwareFamiliesAndUnknownModels() {
        for (model, symbol) in [("iPhone17,1", "iphone"), ("iPad16,3", "ipad"),
                                ("Mac Studio", "macstudio"), ("Mac mini", "macmini"),
                                ("Mac Pro", "macpro.gen3"), ("MacBook Air", "macbook"),
                                ("MacBook Pro", "macbook")] {
            XCTAssertEqual(DeviceIcon.symbol(for: model), symbol)
        }
        XCTAssertEqual(DeviceIcon.symbol(for: nil), "laptopcomputer.and.iphone")
        XCTAssertEqual(DeviceIcon.symbol(for: "办公室电脑"), "laptopcomputer.and.iphone")
        XCTAssertEqual(DeviceIcon.symbol(for: "Mac99,99"), "laptopcomputer.and.iphone")
    }
    func testLegacyIdentityDecodesWithoutModel() throws {
        let data = Data(#"{"id":"test","name":"Mac Studio","publicKey":""}"#.utf8)
        let identity = try JSONDecoder().decode(DeviceIdentity.self, from: data)
        XCTAssertNil(identity.hardwareModel)
        XCTAssertEqual(DeviceIcon.symbol(for: identity.hardwareModel), "laptopcomputer.and.iphone")
    }
}
