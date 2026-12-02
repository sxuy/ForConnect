import AppKit
import ForConnectCore
import VideoToolbox
import Security

/// All rectangles use Quartz points, with the origin at the top left.
struct SimulatorWindow: Equatable {
    let id: CGWindowID
    let pid: pid_t
    let frame: CGRect
    let screen: CGRect

    let deviceID: UUID
    let developerDirectory: String
    let orientation: String

    var stillPresented: Bool {
        guard let window = (CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]])?.first,
              window[kCGWindowOwnerPID as String] as? Int32 == pid,
              window[kCGWindowIsOnscreen as String] as? Bool == true,
              let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return false }
        return CGRect(dictionaryRepresentation: bounds)?.size == frame.size
    }
    func digitizerPoint(_ point: NormalizedPoint) -> CGPoint {
        switch orientation {
        case "landscapeLeft": return CGPoint(x: 1 - point.y, y: point.x)
        case "landscapeRight": return CGPoint(x: point.y, y: 1 - point.x)
        case "portraitUpsideDown": return CGPoint(x: 1 - point.x, y: 1 - point.y)
        default: return CGPoint(x: point.x, y: point.y)
        }
    }
}

actor SimulatorWindowDiscovery {
    private struct Phone {
        let id: UUID
        let aspect: CGFloat
    }
    private var phones: [String: Phone] = [:]
    private var catalogTime = -Double.infinity
    private var developerDirectory = ""
    private var verifiedOwners: Set<pid_t> = []
    private struct DisplayPose {
        let device: UUID
        let landscape: Bool
        let orientation: String
        let observed: TimeInterval
    }
    private var lastPose: DisplayPose?

    func find(keeping previous: CGWindowID?) -> SimulatorWindow? {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]] else { return nil }
        let candidates = windows.filter {
            guard $0[kCGWindowLayer as String] as? Int == 0,
                  let pid = $0[kCGWindowOwnerPID as String] as? Int32,
                  let bundle = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
            return bundle == "com.apple.iphonesimulator" || bundle == "com.apple.dt.Devices"
        }
        verifiedOwners.formIntersection(candidates.compactMap { $0[kCGWindowOwnerPID as String] as? Int32 })
        guard !candidates.isEmpty else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if now - catalogTime >= 5 {
            catalogTime = now
            // A window owner never supplies a path to executable developer tools.
            let selection = Self.command("/usr/bin/xcode-select", ["--print-path"])
            developerDirectory = selection.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            phones = developerDirectory.isEmpty ? [:] : Self.bootedPhones(developer: developerDirectory)
        }
        // Preserve the chosen device while it exists, otherwise use front-to-back order.
        let ordered = candidates.filter { $0[kCGWindowNumber as String] as? UInt32 == previous }
                    + candidates.filter { $0[kCGWindowNumber as String] as? UInt32 != previous }
        for info in ordered {
            guard let owner = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            if !verifiedOwners.contains(owner) {
                var code: SecCode?, requirement: SecRequirement?
                guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: owner] as CFDictionary, [], &code) == errSecSuccess,
                      let code, SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
                      SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { continue }
                verifiedOwners.insert(owner)
            }
            guard let title = info[kCGWindowName as String] as? String,
                  let name = phones.keys.sorted(by: { $0.count > $1.count }).first(where: {
                      Self.matchesTitle(title, name: $0)
                  }), let phone = phones[name],
                  let pid = info[kCGWindowOwnerPID as String] as? Int32,
                  let id = info[kCGWindowNumber as String] as? UInt32,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            for window in Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                guard Self.rect(window) == frame,
                      let axTitle = Self.attribute(window, kAXTitleAttribute) as? String, Self.matchesTitle(axTitle, name: name),
                      let screen = Self.screenRect(in: window, frame: frame, aspect: phone.aspect) else { continue }
                let landscape = screen.width > screen.height
                let pose: String
                if let lastPose, lastPose.device == phone.id, lastPose.landscape == landscape, now - lastPose.observed < 2 {
                    pose = lastPose.orientation
                } else {
                    let args = ["device", "info", "displays", "--device", phone.id.uuidString, "--timeout", "5", "-j", "-"]
                    let result = Self.runDeveloperTool("devicectl", args, developer: developerDirectory)?["result"] as? [String: Any]
                    let legacy = (UserDefaults(suiteName: "com.apple.iphonesimulator")?.dictionary(forKey: "DevicePreferences")?[phone.id.uuidString] as? [String: Any])?["SimulatorWindowOrientation"] as? String
                    let primary = (result?["displays"] as? [[String: Any]])?.first { $0["primary"] as? Bool == true }
                    let rotations = ["rot0": "portrait", "rot90": "landscapeRight", "rot180": "portraitUpsideDown", "rot270": "landscapeLeft"]
                    let value = (primary?["currentOrientation"] as? String).flatMap { rotations[$0] } ?? legacy ?? "portrait"
                    pose = value.prefix(1).lowercased() + value.dropFirst()
                    lastPose = DisplayPose(device: phone.id, landscape: landscape, orientation: pose, observed: now)
                }
                guard landscape == (pose == "landscapeLeft" || pose == "landscapeRight") else { continue }
                return SimulatorWindow(id: id, pid: pid, frame: frame, screen: screen, deviceID: phone.id,
                                       developerDirectory: developerDirectory, orientation: pose)
            }
        }
        return nil
    }

    static func matchesTitle(_ title: String, name: String) -> Bool {
        title == name || [" – ", " - ", " — "].contains { title.hasPrefix(name + $0) }
    }
    private static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var result: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, name as CFString, &result) == .success ? result : nil
    }
    private static func rect(_ element: AXUIElement) -> CGRect? {
        guard let p = attribute(element, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attribute(element, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
    private static func screenRect(in window: AXUIElement, frame: CGRect, aspect: CGFloat) -> CGRect? {
        // Device Hub exposes its display as an AXGroup, older Simulator versions
        // also use AXUnknown. Stop at the screen, without inspecting the guest UI.
        var level = [window]
        for _ in 0..<5 {
            var next: [AXUIElement] = []
            var matches: [CGRect] = []
            for parent in level {
                for child in (attribute(parent, kAXChildrenAttribute) as? [AXUIElement] ?? []).prefix(24) {
                    guard let bounds = rect(child), bounds.width >= 80, bounds.height >= 80,
                          frame.insetBy(dx: -1, dy: -1).contains(bounds) else { continue }
                    let role = attribute(child, kAXRoleAttribute) as? String
                    guard ["AXGroup", "AXUnknown", "AXImage", "AXSplitGroup", "AXScrollArea"].contains(role) else { continue }
                    let ratio = min(bounds.width, bounds.height) / max(bounds.width, bounds.height)
                    if bounds != frame, abs(ratio / aspect - 1) < 0.004 {
                        matches.append(bounds)
                    } else { next.append(child) }
                }
            }
            if !matches.isEmpty { return matches.max { $0.width * $0.height < $1.width * $1.height } }
            level = Array(next.prefix(16))
        }
        return nil
    }

    private static func runDeveloperTool(_ name: String, _ arguments: [String], developer: String) -> [String: Any]? {
        var environment = ProcessInfo.processInfo.environment
        environment["DEVELOPER_DIR"] = developer
        guard let data = command("/usr/bin/xcrun", [name] + arguments, environment: environment) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
    private static func command(_ path: String, _ arguments: [String], environment: [String: String]? = nil) -> Data? {
        let process = Process(), output = Pipe()
        process.executableURL = URL(fileURLWithPath: path); process.arguments = arguments
        if let environment { process.environment = environment }
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 6, execute: timeout)
        defer { timeout.cancel() }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    private static func bootedPhones(developer: String) -> [String: Phone] {
        guard let catalog = runDeveloperTool("simctl", ["list", "-j"], developer: developer),
              let types = catalog["devicetypes"] as? [[String: Any]],
              let devices = catalog["devices"] as? [String: [[String: Any]]] else { return [:] }
        var result: [String: Phone] = [:]
        var ambiguous: Set<String> = []
        for device in devices.values.joined() where device["state"] as? String == "Booted" {
            guard let typeID = device["deviceTypeIdentifier"] as? String,
                  typeID.hasPrefix("com.apple.CoreSimulator.SimDeviceType.iPhone-"),
                  let name = device["name"] as? String, let udid = device["udid"] as? String, let id = UUID(uuidString: udid),
                  let path = types.first(where: { $0["identifier"] as? String == typeID })?["bundlePath"] as? String,
                  let plist = NSDictionary(contentsOfFile: path + "/Contents/Resources/capabilities.plist"),
                  let caps = plist["capabilities"] as? [String: Any],
                  let dimensions = caps["ScreenDimensionsCapability"] as? [String: Any],
                  let width = dimensions["main-screen-width"] as? Double,
                  let height = dimensions["main-screen-height"] as? Double, width > 0, height > width else { continue }
            if result[name] != nil { ambiguous.insert(name) }
            result[name] = Phone(id: id, aspect: width / height)
        }
        return result.filter { !ambiguous.contains($0.key) }
    }
}

/// ScreenCaptureKit ignores sourceRect for desktop-independent windows. Crop
/// the isolated window in hardware before any frame reaches WebRTC.
final class SimulatorFrameCrop {
    private let window: SimulatorWindow
    private let transfer: VTPixelTransferSession
    private var pool: CVPixelBufferPool?
    private var outputSize = CGSize.zero

    init?(_ window: SimulatorWindow) {
        var session: VTPixelTransferSession?
        guard VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session) == noErr,
              let session, VTSessionSetProperty(session, key: kVTPixelTransferPropertyKey_ScalingMode,
                                                value: kVTScalingMode_CropSourceToCleanAperture) == noErr else { return nil }
        self.window = window; transfer = session
    }

    func crop(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        let sx = CGFloat(width) / window.frame.width, sy = CGFloat(height) / window.frame.height
        let screen = window.screen.offsetBy(dx: -window.frame.minX, dy: -window.frame.minY)
        let w = max(2, Int((screen.width * sx / 2).rounded()) * 2)
        let h = max(2, Int((screen.height * sy / 2).rounded()) * 2)
        let size = CGSize(width: w, height: h)
        if size != outputSize || pool == nil {
            let format: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(source),
                                           kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:] as NSDictionary]
            guard CVPixelBufferPoolCreate(nil, nil, format as CFDictionary, &pool) == kCVReturnSuccess else { return nil }
            outputSize = size
        }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return nil }
        let aperture: [CFString: CGFloat] = [
            kCVImageBufferCleanApertureWidthKey: screen.width * sx,
            kCVImageBufferCleanApertureHeightKey: screen.height * sy,
            kCVImageBufferCleanApertureHorizontalOffsetKey: screen.midX * sx - CGFloat(width) / 2,
            kCVImageBufferCleanApertureVerticalOffsetKey: screen.midY * sy - CGFloat(height) / 2
        ]
        var mode = CVAttachmentMode.shouldNotPropagate
        let original = CVBufferCopyAttachment(source, kCVImageBufferCleanApertureKey, &mode)
        CVBufferSetAttachment(source, kCVImageBufferCleanApertureKey, aperture as CFDictionary, .shouldNotPropagate)
        defer {
            if let original { CVBufferSetAttachment(source, kCVImageBufferCleanApertureKey, original, mode) }
            else { CVBufferRemoveAttachment(source, kCVImageBufferCleanApertureKey) }
        }
        guard VTPixelTransferSessionTransferImage(transfer, from: source, to: output) == noErr else { return nil }
        return output
    }
}
