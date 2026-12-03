import AppKit
import Foundation
import ForConnectCore

struct StudioProject: Codable, Identifiable {
    let id: UUID
    let directory: URL
    var thread: String?
    var name: String { directory.lastPathComponent }
}

struct HostVoiceSettings: Codable, Equatable, Sendable {
    var mode: VoiceProviderMode = .codexSubscription
    var preset: ThirdPartyVoicePreset = .qwenOmni
    var endpointURL: String = ThirdPartyVoicePreset.qwenOmni.defaultEndpointURL
    var model: String = ThirdPartyVoicePreset.qwenOmni.defaultModel
    var voice: String = ThirdPartyVoicePreset.qwenOmni.defaultVoice

    var effectiveEndpointURL: String {
        let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? preset.defaultEndpointURL : trimmed
    }

    var effectiveModel: String {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? preset.defaultModel : trimmed
    }

    var effectiveVoice: String {
        let trimmed = voice.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? preset.defaultVoice : trimmed
    }
}

private struct StudioWorkspaceState: Codable {
    var projects: [StudioProject] = []
    var selected: UUID?
}

@MainActor final class StudioMessages: ObservableObject {
    private static let voiceSettingsDefaultsKey = "studio.voice.settings.v1"
    private static let workspaceStoreAccount = "studio-im-v1"

    nonisolated static func defaultCodexLocations() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        return [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            home.appendingPathComponent(".local/bin/codex").path,
            "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            home.appendingPathComponent(".bun/bin/codex").path,
            home.appendingPathComponent(".local/node/bin/codex").path
        ] + path.split(separator: ":").filter { $0.hasPrefix("/") }.map { String($0) + "/codex" }
    }

    static func findExecutable(in locations: [String] = defaultCodexLocations()) -> String? {
        locations.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func findDesktopChatExecutable(in locations: [String] = defaultCodexLocations()) -> String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
        let bundled = locations.filter {
            ($0.hasPrefix("/Applications/Codex.app/") || $0.hasPrefix("/Applications/ChatGPT.app/"))
                && FileManager.default.isExecutableFile(atPath: $0)
        }
        return bundled.first { path in running.contains { path.hasPrefix($0 + "/Contents/") } }
            ?? bundled.first
            ?? findExecutable(in: locations)
    }

    private var voiceKeyAccount: String? {
        guard let url = URL(string: voiceSettings.effectiveEndpointURL),
              let scheme = url.scheme?.lowercased(), ["wss", "https"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        return "voice-provider:" + host + ":" + String(url.port ?? 443)
    }

    @Published private var state = StudioWorkspaceState()
    @Published private(set) var voiceSettings = HostVoiceSettings()
    @Published private(set) var hasVoiceAPIKey = false
    @Published private(set) var statusNote: String?
    var onVoiceConfigChanged: ((VoiceConfigSummary) -> Void)?

    private let codexLocations: [String]
    var projects: [StudioProject] { state.projects }
    var selected: UUID? { state.selected }

    var executable: String? {
        Self.findExecutable(in: codexLocations)
    }

    var desktopChatExecutable: String? {
        Self.findDesktopChatExecutable(in: codexLocations)
    }

    var voiceConfigSummary: VoiceConfigSummary {
        switch voiceSettings.mode {
        case .codexSubscription:
            return VoiceConfigSummary(
                mode: .codexSubscription,
                configured: executable != nil,
                providerName: "Codex 订阅语音额度"
            )
        case .thirdPartyRealtime:
            let ready = hasVoiceAPIKey
                && !voiceSettings.effectiveEndpointURL.isEmpty
                && !voiceSettings.effectiveModel.isEmpty
            return VoiceConfigSummary(
                mode: .thirdPartyRealtime,
                configured: ready,
                providerName: voiceSettings.preset.displayName
            )
        }
    }

    init(codexLocations: [String]? = nil) {
        self.codexLocations = codexLocations ?? Self.defaultCodexLocations()
        loadVoiceSettings()
        if let saved = try? PairingStore.read(Self.workspaceStoreAccount, as: StudioWorkspaceState.self) {
            state = saved
        }
    }

    func thirdPartyRuntimeConfig() -> HostThirdPartyVoiceRuntimeConfig? {
        guard let account = voiceKeyAccount, let keyData = try? KeychainStore.read(account) else { return nil }
        let key = String(decoding: keyData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let endpoint = voiceSettings.effectiveEndpointURL
        let modelName = voiceSettings.effectiveModel
        guard !key.isEmpty, !endpoint.isEmpty, !modelName.isEmpty else { return nil }
        return HostThirdPartyVoiceRuntimeConfig(
            preset: voiceSettings.preset,
            endpointURL: endpoint,
            model: modelName,
            voice: voiceSettings.effectiveVoice,
            apiKey: key
        )
    }

    func setVoiceMode(_ mode: VoiceProviderMode) {
        guard voiceSettings.mode != mode else { return }
        voiceSettings.mode = mode
        persistVoiceSettingsAndNotify()
    }

    func selectVoicePreset(_ preset: ThirdPartyVoicePreset) {
        voiceSettings.preset = preset
        if preset != .custom {
            voiceSettings.endpointURL = preset.defaultEndpointURL
            voiceSettings.model = preset.defaultModel
            voiceSettings.voice = preset.defaultVoice
        }
        persistVoiceSettingsAndNotify()
    }

    func updateVoiceSettings(endpointURL: String? = nil, model: String? = nil, voice: String? = nil) {
        var changed = false
        if let endpointURL, voiceSettings.endpointURL != endpointURL {
            voiceSettings.endpointURL = endpointURL
            changed = true
        }
        if let model, voiceSettings.model != model {
            voiceSettings.model = model
            changed = true
        }
        if let voice, voiceSettings.voice != voice {
            voiceSettings.voice = voice
            changed = true
        }
        if changed {
            persistVoiceSettingsAndNotify()
        }
    }

    @discardableResult
    func saveVoiceAPIKey(_ rawKey: String) -> Bool {
        guard let account = voiceKeyAccount else {
            statusNote = "请先设置安全的语音服务地址"
            return false
        }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try KeychainStore.delete(account)
                hasVoiceAPIKey = false
            } else {
                try KeychainStore.write(Data(trimmed.utf8), account: account)
                hasVoiceAPIKey = true
            }
            statusNote = nil
            onVoiceConfigChanged?(voiceConfigSummary)
            return true
        } catch {
            statusNote = "语音 API 密钥无法写入钥匙串"
            return false
        }
    }

    func clearVoiceAPIKey() {
        _ = saveVoiceAPIKey("")
    }

    func addProject(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        guard path.hasDirectoryPath,
              !state.projects.contains(where: { $0.directory.path == path.path }),
              projects.count < 16 else { return }
        let project = StudioProject(id: UUID(), directory: path)
        state.projects.append(project)
        if selected == nil { state.selected = project.id }
        saveWorkspace()
    }

    func select(_ id: UUID) {
        guard projects.contains(where: { $0.id == id }) else { return }
        state.selected = id
        saveWorkspace()
    }

    func remove(_ id: UUID) {
        state.projects.removeAll { $0.id == id }
        if selected == id { state.selected = projects.first?.id }
        saveWorkspace()
    }

    private func saveWorkspace() {
        try? PairingStore.write(state, account: Self.workspaceStoreAccount)
    }

    private func loadVoiceSettings() {
        if let data = UserDefaults.standard.data(forKey: Self.voiceSettingsDefaultsKey),
           let decoded = try? JSONDecoder().decode(HostVoiceSettings.self, from: data) {
            voiceSettings = decoded
        }
        if let account = voiceKeyAccount, let keyData = try? KeychainStore.read(account) {
            let key = String(decoding: keyData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            hasVoiceAPIKey = !key.isEmpty
        } else {
            hasVoiceAPIKey = false
        }
    }

    private func persistVoiceSettingsAndNotify() {
        hasVoiceAPIKey = voiceKeyAccount.flatMap { try? KeychainStore.read($0) }?.isEmpty == false
        if let data = try? JSONEncoder().encode(voiceSettings) {
            UserDefaults.standard.set(data, forKey: Self.voiceSettingsDefaultsKey)
        }
        onVoiceConfigChanged?(voiceConfigSummary)
    }
}
