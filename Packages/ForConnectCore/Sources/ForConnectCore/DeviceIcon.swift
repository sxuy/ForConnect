import Foundation
import Darwin
#if os(macOS)
import IOKit
#endif

public enum DeviceIcon {
    /// Hardware information only; never inferred from the user-editable device name.
    public static let localModel: String? = {
        #if os(macOS)
        // Process.run/waitUntilExit can pump the main run loop. During this
        // static initializer that can reenter localModel from Host startup,
        // trapping in dispatch_once. Read hardware directly, without a child
        // process or event-loop dispatch, including when called from SwiftUI.
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/product")
        if entry != 0 {
            defer { IOObjectRelease(entry) }
            if let value = IORegistryEntryCreateCFProperty(entry, "product-name" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
               let data = value as? Data, let model = decodeHardwareModel(data) {
                return model
            }
        }
        let key = "hw.model"
        #else
        let key = "hw.machine"
        #endif
        var size = 0
        guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0, size <= 256 else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctlbyname(key, &bytes, &size, nil, 0) == 0 else { return nil }
        return decodeHardwareModel(Data(bytes.prefix(size)))
    }()

    static func decodeHardwareModel(_ data: Data) -> String? {
        guard !data.isEmpty, data.count <= 256,
              let value = String(data: data.prefix { $0 != 0 }, encoding: .utf8), !value.isEmpty else { return nil }
        return value
    }

    public static func symbol(for model: String?) -> String {
        let value = (model ?? "").lowercased().filter { $0.isLetter || $0.isNumber }
        if value.hasPrefix("iphone") { return "iphone" }
        if value.hasPrefix("ipad") { return "ipad" }
        if value.hasPrefix("macbook") { return "macbook" }
        if value.hasPrefix("macstudio") { return "macstudio" }
        if value.hasPrefix("macmini") { return "macmini" }
        if value.hasPrefix("macpro") { return "macpro.gen3" }
        if value.hasPrefix("imac") { return "desktopcomputer" }
        return "laptopcomputer.and.iphone"
    }
}
