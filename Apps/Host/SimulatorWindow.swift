import AppKit
import ForConnectCore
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

    func hasSameCaptureGeometry(as other: SimulatorWindow) -> Bool {
        id == other.id && pid == other.pid && deviceID == other.deviceID && orientation == other.orientation
            && frame.size == other.frame.size
            && screen.offsetBy(dx: -frame.minX, dy: -frame.minY) == other.screen.offsetBy(dx: -other.frame.minX, dy: -other.frame.minY)
    }

    var deviceScreen: CGRect {
        let local = screen.intersection(frame).offsetBy(dx: -frame.minX, dy: -frame.minY)
        return CGRect(x: local.minX / frame.width, y: local.minY / frame.height,
                      width: local.width / frame.width, height: local.height / frame.height)
    }

    func screenPoint(fromWindow point: NormalizedPoint, clamp: Bool) -> NormalizedPoint? {
        let rect = deviceScreen
        let x = (point.x - rect.minX) / rect.width, y = (point.y - rect.minY) / rect.height
        if clamp { return NormalizedPoint(x: min(1, max(0, x)), y: min(1, max(0, y))) }
        let position = NormalizedPoint(x: x, y: y)
        return position.isValid ? position : nil
    }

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
    private struct BootedDevice {
        let id: UUID
        let aspect: CGFloat
        let model: String
    }
    private var devices: [String: BootedDevice] = [:]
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

    func find(preferredModel: String?, selected: SimulatorWindow?) -> SimulatorWindow? {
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
        if selected == nil || now - catalogTime >= 5 {
            catalogTime = now
            // A window owner never supplies a path to executable developer tools.
            let selection = Self.command("/usr/bin/xcode-select", ["--print-path"])
            developerDirectory = selection.flatMap { String(data: $0, encoding: .utf8) }?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            devices = developerDirectory.isEmpty ? [:] : Self.bootedDevices(developer: developerDirectory)
        }
        let names = devices.keys.sorted { $0.count > $1.count }
        let family = preferredModel?.hasPrefix("iPad") == true ? "iPad" : "iPhone"
        let identified = candidates.compactMap { info -> ([String: Any], String, BootedDevice)? in
            guard let id = info[kCGWindowNumber as String] as? CGWindowID,
                  let title = info[kCGWindowName as String] as? String,
                  let name = names.first(where: { Self.matchesTitle(title, name: $0) }),
                  let device = devices[name] else { return nil }
            if let selected, id != selected.id || device.id != selected.deviceID { return nil }
            return (info, name, device)
        }
        // Quartz provides front-to-back order within each preference.
        let exact = identified.filter { $0.2.model == preferredModel }
        let others = identified.filter { $0.2.model != preferredModel }
        let ordered = exact + others.filter { $0.2.model.hasPrefix(family) } + others.filter { !$0.2.model.hasPrefix(family) }
        for (info, name, device) in ordered {
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32 else { continue }
            if !verifiedOwners.contains(pid) {
                var code: SecCode?, requirement: SecRequirement?
                guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid: pid] as CFDictionary, [], &code) == errSecSuccess,
                      let code, SecRequirementCreateWithString("anchor apple" as CFString, [], &requirement) == errSecSuccess,
                      SecCodeCheckValidity(code, [], requirement) == errSecSuccess else { continue }
                verifiedOwners.insert(pid)
            }
            guard let id = info[kCGWindowNumber as String] as? UInt32,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.2)
            for window in Self.attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? [] {
                guard Self.rect(window) == frame,
                      let axTitle = Self.attribute(window, kAXTitleAttribute) as? String, Self.matchesTitle(axTitle, name: name),
                      let screen = Self.screenRect(in: window, frame: frame, aspect: device.aspect) else { continue }
                let landscape = screen.width > screen.height
                let pose: String
                if let lastPose, lastPose.device == device.id, lastPose.landscape == landscape, now - lastPose.observed < 2 {
                    pose = lastPose.orientation
                } else {
                    let args = ["device", "info", "displays", "--device", device.id.uuidString, "--timeout", "5", "-j", "-"]
                    let result = Self.runDeveloperTool("devicectl", args, developer: developerDirectory)?["result"] as? [String: Any]
                    let legacy = (UserDefaults(suiteName: "com.apple.iphonesimulator")?.dictionary(forKey: "DevicePreferences")?[device.id.uuidString] as? [String: Any])?["SimulatorWindowOrientation"] as? String
                    let primary = (result?["displays"] as? [[String: Any]])?.first { $0["primary"] as? Bool == true }
                    let rotations = ["rot0": "portrait", "rot90": "landscapeRight", "rot180": "portraitUpsideDown", "rot270": "landscapeLeft"]
                    let value = (primary?["currentOrientation"] as? String).flatMap { rotations[$0] } ?? legacy ?? "portrait"
                    pose = value.prefix(1).lowercased() + value.dropFirst()
                    lastPose = DisplayPose(device: device.id, landscape: landscape, orientation: pose, observed: now)
                }
                guard landscape == (pose == "landscapeLeft" || pose == "landscapeRight") else { continue }
                return SimulatorWindow(id: id, pid: pid, frame: frame, screen: screen, deviceID: device.id,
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
        for _ in 0..<8 {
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

    private static func bootedDevices(developer: String) -> [String: BootedDevice] {
        guard let catalog = runDeveloperTool("simctl", ["list", "-j"], developer: developer),
              let types = catalog["devicetypes"] as? [[String: Any]],
              let devices = catalog["devices"] as? [String: [[String: Any]]] else { return [:] }
        var result: [String: BootedDevice] = [:]
        var ambiguous: Set<String> = []
        for device in devices.values.joined() where device["state"] as? String == "Booted" {
            guard let typeID = device["deviceTypeIdentifier"] as? String,
                  let name = device["name"] as? String, let udid = device["udid"] as? String, let id = UUID(uuidString: udid),
                  let type = types.first(where: { $0["identifier"] as? String == typeID }),
                  let model = type["modelIdentifier"] as? String, model.hasPrefix("iPhone") || model.hasPrefix("iPad"),
                  let path = type["bundlePath"] as? String,
                  let plist = NSDictionary(contentsOfFile: path + "/Contents/Resources/capabilities.plist"),
                  let caps = plist["capabilities"] as? [String: Any],
                  let dimensions = caps["ScreenDimensionsCapability"] as? [String: Any],
                  let width = dimensions["main-screen-width"] as? Double,
                  let height = dimensions["main-screen-height"] as? Double, width > 0, height > width else { continue }
            if result[name] != nil { ambiguous.insert(name) }
            result[name] = BootedDevice(id: id, aspect: width / height, model: model)
        }
        return result.filter { !ambiguous.contains($0.key) }
    }
}
