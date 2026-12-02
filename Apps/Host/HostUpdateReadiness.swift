import AppKit
import Foundation

enum HostUpdateReadiness {
    static let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("org.forconnect.app", isDirectory: true)
    static let launchTime = Date().timeIntervalSince1970
    static var updateRequest: [String: Any]? {
        let path = folder.appendingPathComponent("update-request.json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              (attributes[.ownerAccountID] as? NSNumber)?.uint32Value == getuid(),
              let data = try? Data(contentsOf: path), data.count < 16_384,
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              value["target"] as? String == Bundle.main.bundleURL.resolvingSymlinksInPath().path else { return nil }
        return value
    }
    static func cancelUpdate() {
        guard let nonce = updateRequest?["nonce"] as? String,
              let data = try? JSONSerialization.data(withJSONObject: ["nonce": nonce]) else { return }
        let path = folder.appendingPathComponent("update-cancel.json")
        try? data.write(to: path, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
    static func write(screen: Bool, accessibility: Bool, signaling: Bool, decodedFrame: Bool) {
        let value: [String: Any] = [
            "time": Date().timeIntervalSince1970, "launchTime": launchTime,
            "pid": ProcessInfo.processInfo.processIdentifier,
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
            "bundlePath": Bundle.main.bundleURL.resolvingSymlinksInPath().path,
            "nonce": updateRequest?["nonce"] as? String ?? "",
            "screen": screen, "accessibility": accessibility, "signaling": signaling, "clientDecodedFrame": decodedFrame
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: value) else { return }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        let path = folder.appendingPathComponent("update-readiness.json")
        try? data.write(to: path, options: [.atomic])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
    }
}
