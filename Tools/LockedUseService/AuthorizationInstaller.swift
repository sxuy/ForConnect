import Foundation
import Security
import Darwin
import ForConnectCore

final class AuthorizationInstaller {
    static let directory = URL(fileURLWithPath: "/Library/Application Support/org.forconnect.app/LockedUse", isDirectory: true)
    private let pluginName = "ForConnectAuthorization.bundle"
    private var pluginURL: URL { URL(fileURLWithPath: "/Library/Security/SecurityAgentPlugins").appendingPathComponent(pluginName) }
    private var backupURL: URL { Self.directory.appendingPathComponent("authorization-backup.plist") }
    private var installedURL: URL { Self.directory.appendingPathComponent("authorization-installed.plist") }
    private var fallbackURL: URL { Self.directory.appendingPathComponent("authorization-fallback.plist") }
    static func ensurePrivateDirectory() throws {
        for url in [directory.deletingLastPathComponent(), directory] {
            if !FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR, info.st_uid == 0, info.st_mode & 0o022 == 0 else {
                throw ConnectionFault.unavailable("锁屏服务存储目录的所有者或权限无效。")
            }
        }
    }
    func read(_ name: String) throws -> [String: Any] {
        var value: CFDictionary?
        guard AuthorizationRightGet(name, &value) == errAuthorizationSuccess, let value = value as? [String: Any] else {
            throw ConnectionFault.unavailable("无法读取系统认证规则：\(name)")
        }
        return value
    }
    @discardableResult private func set(_ name: String, _ value: [String: Any]) throws -> [String: Any] {
        var auth: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else { throw LockedUseFault.denied }
        defer { AuthorizationFree(auth, []) }
        guard AuthorizationRightSet(auth, name, value as CFDictionary, nil, nil, nil) == errAuthorizationSuccess else {
            throw ConnectionFault.unavailable("系统认证规则写入或校验失败。")
        }
        let actual = try read(name)
        guard LockedUseAuthorizationRules.matchesDefinition(actual, expected: value) else { throw ConnectionFault.unavailable("认证规则读回内容与写入内容不一致。") }
        return actual
    }
    private func remove(_ name: String) throws {
        var auth: AuthorizationRef?
        guard AuthorizationCreate(nil, nil, [], &auth) == errAuthorizationSuccess, let auth else { throw LockedUseFault.denied }
        defer { AuthorizationFree(auth, []) }
        let status = AuthorizationRightRemove(auth, name)
        guard status == errAuthorizationSuccess || (status == errAuthorizationDenied && (try? read(name)) == nil) else { throw LockedUseFault.denied }
    }
    var installed: Bool {
        guard let rule = try? read(LockedUseAuthorizationRules.right) else { return false }
        guard let snapshot = try? load(installedURL) else { return false }
        return LockedUseAuthorizationRules.canRestore(current: rule, installed: snapshot) && FileManager.default.fileExists(atPath: pluginURL.path)
    }
    private func save(_ value: [String: Any], to url: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func load(_ url: URL) throws -> [String: Any] {
        guard let value = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil) as? [String: Any] else { throw LockedUseFault.denied }; return value
    }
    func install(from source: URL) throws {
        if installed { return }
        // A previous interrupted transaction must be repaired instead of overwriting its backup.
        guard !FileManager.default.fileExists(atPath: backupURL.path) else { throw ConnectionFault.unavailable("检测到未完成的安装，请先移除锁屏组件并恢复认证规则。") }
        let baseline = try read(LockedUseAuthorizationRules.right)
        try LockedUseAuthorizationRules.validateOriginal(baseline)
        guard (try? read(LockedUseAuthorizationRules.remote)) == nil, (try? read(LockedUseAuthorizationRules.fallback)) == nil,
              !FileManager.default.fileExists(atPath: pluginURL.path) else { throw ConnectionFault.unavailable("发现同名认证组件，请先完成恢复。") }
        try Self.ensurePrivateDirectory()
        try save(baseline, to: backupURL)
        do {
            try FileManager.default.copyItem(at: source, to: pluginURL)
            try save(set(LockedUseAuthorizationRules.fallback, baseline), to: fallbackURL)
            try set(LockedUseAuthorizationRules.remote, LockedUseAuthorizationRules.pluginRule)
            guard LockedUseAuthorizationRules.canRestore(current: try read(LockedUseAuthorizationRules.right), installed: baseline) else {
                throw ConnectionFault.unavailable("安装期间系统认证策略已改变，已停止修改。")
            }
            try save(set(LockedUseAuthorizationRules.right, LockedUseAuthorizationRules.wrapper()), to: installedURL)
        } catch {
            // If the write committed, restore first. Never remove a referenced plugin on rollback.
            if let current = try? read(LockedUseAuthorizationRules.right),
               let installed = try? load(installedURL), LockedUseAuthorizationRules.canRestore(current: current, installed: installed) {
                _ = try? set(LockedUseAuthorizationRules.right, baseline)
            }
            if let current = try? read(LockedUseAuthorizationRules.right), !LockedUseAuthorizationRules.containsOwnRule(current) {
                try? remove(LockedUseAuthorizationRules.remote); try? remove(LockedUseAuthorizationRules.fallback)
                try? FileManager.default.removeItem(at: pluginURL); try? FileManager.default.removeItem(at: backupURL)
                try? FileManager.default.removeItem(at: installedURL); try? FileManager.default.removeItem(at: fallbackURL)
            }
            throw error
        }
    }
    func uninstall() throws {
        guard FileManager.default.fileExists(atPath: backupURL.path) else {
            guard !installed else { throw ConnectionFault.unavailable("认证规则备份缺失，需要人工恢复。") }; return
        }
        let original = try load(backupURL)
        let current = try read(LockedUseAuthorizationRules.right)
        if let installed = try? load(installedURL), LockedUseAuthorizationRules.canRestore(current: current, installed: installed) {
            // Preserve changes to the fallback made by another authorized policy manager.
            let fallback = try read(LockedUseAuthorizationRules.fallback)
            guard LockedUseAuthorizationRules.canRestore(current: fallback, installed: try load(fallbackURL)) else { throw ConnectionFault.unavailable("原有认证策略已被其他管理程序修改，需要人工合并；组件保留。") }
            try set(LockedUseAuthorizationRules.right, original)
        } else if !LockedUseAuthorizationRules.canRestore(current: current, installed: original) {
            throw ConnectionFault.unavailable("系统认证规则已改变，不能覆盖其他程序的设置；组件保留以便修复。")
        }
        try remove(LockedUseAuthorizationRules.remote); try remove(LockedUseAuthorizationRules.fallback)
        if FileManager.default.fileExists(atPath: pluginURL.path) { try FileManager.default.removeItem(at: pluginURL) }
        try FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.removeItem(at: installedURL); try? FileManager.default.removeItem(at: fallbackURL)
    }
}
