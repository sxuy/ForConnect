import AppKit
import Darwin
import ForConnectCore

private struct StudioReply: Codable {
    var text: String
    var choices: [String]?
}

private struct StudioReceipt: Codable {
    let channel: String
    let date: Date
    var reply: StudioReply?
}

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

private struct StudioState: Codable {
    var projects: [StudioProject] = []
    var selected: UUID?
    var receipts: [String: StudioReceipt] = [:]
    var permittedChannels: Set<String> = []
    var weChatSelection: StudioProject?
    var weChatModel: String?
    var weChatEffort: String?
    var weChatBinding: String?
}

private final class StudioConversation {
    let project: StudioProject
    var thread: String?
    var pendingTitle: String?
    init(project: StudioProject, thread: String?, pendingTitle: String? = nil) { self.project = project; self.thread = thread; self.pendingTitle = pendingTitle }
}

private enum StudioWeChatMenu {
    case diff(StudioDiff, Int)
    case models([StudioCLIModel])
    case efforts(StudioCLIModel)
    case projects([StudioCatalogProject], Int)
    case threads(StudioCatalogProject, [StudioCatalogThread])
}

private struct StudioJob {
    let id, channel, text: String
    let project: UUID
    var conversation: StudioConversation? = nil
    var binding: String? = nil
    var imagePaths: [String] = []
    var pairedChatInput = false
}

@MainActor final class StudioMessages: ObservableObject {
    private var voiceKeyAccount: String? {
        guard let url = URL(string: voiceSettings.effectiveEndpointURL),
              let scheme = url.scheme?.lowercased(), ["wss", "https"].contains(scheme),
              let host = url.host?.lowercased(), url.user == nil, url.password == nil else { return nil }
        return "voice-provider:" + host + ":" + String(url.port ?? 443)
    }
    private static let voiceSettingsDefaultsKey = "studio.voice.settings.v1"

    @Published private var state = StudioState()
    @Published private(set) var online = false
    @Published private(set) var channelStatus: [String: String] = [:]
    @Published private(set) var binding: [String: String] = [:]
    @Published private(set) var recent = "还没有任务"
    @Published private(set) var voiceSettings = HostVoiceSettings()
    @Published private(set) var hasVoiceAPIKey = false
    var onVoiceConfigChanged: ((VoiceConfigSummary) -> Void)?
    private var generation: [String: String] = [:]
    private weak var transport: RelayTransport?
    private var queue: [StudioJob] = []
    private var running: [UUID: (StudioJob, Process)] = [:]
    private var desktopObservers: [String: (StudioJob, Process)] = [:]
    private var cancelled: Set<String> = []
    private var remaining: [String: [UUID: String]] = [:]
    private var liveWeChatBinding: String?
    private var vaultAvailable = true
    private var retries: Task<Void, Never>?
    private let appSession: Bool
    private var pairedDeviceRoom = false
    var appReply: ((String, String, String?, String?, Bool) -> Void)?
    var appTurnStarted: ((String, String, UUID) -> Void)?
    var appTurnCompleted: ((String, String) -> Void)?
    var appRejected: ((String, String) -> Void)?
    var appDesktopNotice: ((UUID, String) -> Void)?
    var executable: String? { codexLocations.first { FileManager.default.isExecutableFile(atPath: $0) } }
    var desktopChatExecutable: String? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleURL?.path })
        let bundled = codexLocations.filter {
            ($0.hasPrefix("/Applications/Codex.app/") || $0.hasPrefix("/Applications/ChatGPT.app/"))
                && FileManager.default.isExecutableFile(atPath: $0)
        }
        return bundled.first { path in running.contains { path.hasPrefix($0 + "/Contents/") } } ?? bundled.first ?? executable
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
        guard let account = voiceKeyAccount else { recent = "请先设置安全的语音服务地址"; return false }
        let trimmed = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            if trimmed.isEmpty {
                try KeychainStore.delete(account)
                hasVoiceAPIKey = false
            } else {
                try KeychainStore.write(Data(trimmed.utf8), account: account)
                hasVoiceAPIKey = true
            }
            onVoiceConfigChanged?(voiceConfigSummary)
            return true
        } catch {
            recent = "语音 API 密钥无法写入钥匙串"
            return false
        }
    }

    func clearVoiceAPIKey() {
        _ = saveVoiceAPIKey("")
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

    func configureApp(project: StudioProject, thread: String?, title: String? = nil, pairedDevice: Bool = false) {
        pairedDeviceRoom = pairedDevice
        state.projects = [project]; state.selected = project.id
        conversation = StudioConversation(project: project, thread: thread, pendingTitle: title)
        liveWeChatBinding = project.id.uuidString
        generation["weixin"] = liveWeChatBinding
    }
    func updateAppThread(_ thread: String?) { conversation?.thread = thread }
    func setAppThreadTitle(_ title: String?) { conversation?.pendingTitle = title }
    func appUtterance(_ id: UUID, text: String) {
        guard let conversation, queue.count < 24 else { finish(id.uuidString, "已有较多任务，请稍后再说。"); return }
        if answerMode, !questions.isEmpty { appInput(id, text: text); return }
        queue.append(StudioJob(id: id.uuidString, channel: "weixin", text: "用户在电话中说：" + text, project: conversation.project.id, conversation: conversation, binding: liveWeChatBinding))
        launchNext(conversation.project)
    }
    func appInput(_ id: UUID, text: String) {
        accept(id.uuidString, channel: "weixin", text: text)
    }
    func appAttachmentInput(_ id: UUID, text: String, imagePaths: [String]) {
        guard let conversation, queue.count < 24 else {
            finish(id.uuidString, "已有较多任务，请稍后再试。")
            return
        }
        queue.append(StudioJob(id: id.uuidString, channel: "weixin", text: text, project: conversation.project.id, conversation: conversation, binding: liveWeChatBinding, imagePaths: imagePaths, pairedChatInput: pairedDeviceRoom))
        launchNext(conversation.project)
    }
    private let catalog: StudioCodexCatalog
    private let codexLocations: [String]
    private var weChatMenu: StudioWeChatMenu?
    private var conversation: StudioConversation?
    private var weChatProjects: [URL: UUID] = [:]
    private var shell: StudioChatShell?
    private struct Question {
        let job: String
        let prompt: StudioCLIQuestion
        let reply: (String?) -> Void
    }
    private var questions: [Question] = []
    private var answerMode = false
    private var replyTargets: [String: String] = [:]
    private var menuGeneration = UUID()
    private var shellPending = 0
    private var shellRemainder = ""
    var projects: [StudioProject] { state.projects }
    var selected: UUID? { state.selected }

    init(appSession: Bool = false, catalog: StudioCodexCatalog = StudioCodexCatalog(), codexLocations: [String]? = nil) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        self.codexLocations = codexLocations ?? (["/opt/homebrew/bin/codex", "/usr/local/bin/codex",
            home.appendingPathComponent(".local/bin/codex").path, "/Applications/Codex.app/Contents/Resources/codex",
            "/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            home.appendingPathComponent(".bun/bin/codex").path, home.appendingPathComponent(".local/node/bin/codex").path]
            + path.split(separator: ":").filter { $0.hasPrefix("/") }.map { String($0) + "/codex" })
        self.appSession = appSession
        self.catalog = catalog
        if appSession { return }
        loadVoiceSettings()
        do {
            if let saved = try PairingStore.read("studio-im-v1", as: StudioState.self) { state = saved }
            for id in state.receipts.keys where state.receipts[id]?.reply == nil {
                state.receipts[id]?.reply = StudioReply(text: "Studio 已重启，原任务的执行结果待核对。")
            }
            if !state.receipts.isEmpty { try persist() }
        } catch { vaultAvailable = false; recent = "无法读取本机任务记录" }
    }
    private func persist() throws { try PairingStore.write(state, account: "studio-im-v1") }
    private func save() -> Bool {
        if appSession { return true }
        do { try persist(); return true }
        catch { vaultAvailable = false; recent = "本机任务记录无法保存"; return false }
    }
    func connect(_ relay: RelayTransport) {
        disconnected()
        guard relay.supportsIM, vaultAvailable else { recent = vaultAvailable ? "连接服务需要更新" : "本机任务记录不可用"; return }
        transport = relay; online = true
        send("imReady")
        retryResults()
        retries = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(12)) } catch { return }
                self?.retryResults()
            }
        }
    }
    func disconnected() { online = false; retries?.cancel(); retries = nil; transport = nil; binding.removeAll(); generation.removeAll() }
    func stop() {
        clearWeChat(); liveWeChatBinding = nil
        disconnected()
        let waiting = queue; queue.removeAll()
        for job in waiting { finish(job.id, "主机已停止，排队任务已取消。") }
        for (job, child) in running.values { cancel(job, child) }
        for (job, child) in desktopObservers.values { cancel(job, child) }
    }
    func addProject(_ url: URL) {
        let path = url.standardizedFileURL.resolvingSymlinksInPath()
        guard path.hasDirectoryPath, !state.projects.contains(where: { $0.directory.path == path.path }), projects.count < 16 else { return }
        let project = StudioProject(id: UUID(), directory: path)
        state.projects.append(project)
        if selected == nil { state.selected = project.id }
        _ = save()
    }
    func select(_ id: UUID) { if projects.contains(where: { $0.id == id }) { state.selected = id; _ = save() } }
    func remove(_ id: UUID) {
        guard running[id] == nil, !queue.contains(where: { $0.project == id }) else { recent = "请先取消这个项目的任务"; return }
        state.projects.removeAll { $0.id == id }
        for channel in Array(remaining.keys) { remaining[channel]?[id] = nil }
        if selected == id { state.selected = projects.first?.id }; _ = save()
    }
    func setup(_ channel: String, token: String = "") {
        guard online else { return }
        state.permittedChannels.insert(channel); guard save() else { return }
        channelStatus[channel] = "正在绑定"; binding[channel] = nil
        send("imSetup", channel: channel, token: token)
    }
    func revoke(_ channel: String) {
        if channel == "weixin" { clearWeChat(); liveWeChatBinding = nil; state.weChatSelection = nil; state.weChatBinding = nil }
        state.permittedChannels.remove(channel); generation[channel] = nil; binding[channel] = nil
        let removed = queue.filter { $0.channel == channel }; queue.removeAll { $0.channel == channel }
        for job in removed { finish(job.id, "渠道已解除绑定。") }
        for (job, child) in running.values where job.channel == channel { cancel(job, child) }
        _ = save(); send("imRevoke", channel: channel)
    }
    func verify(_ value: String) { send("imPin", channel: "weixin", token: value) }
    func receive(_ m: RelayMessage) {
        switch m.type {
        case "imStatus":
            guard let c = m.stage else { return }
            if !state.permittedChannels.contains(c), m.runID != nil { send("imRevoke", channel: c); return }
            channelStatus[c] = m.detail; binding[c] = m.token
            let next = m.detail == "已绑定" ? m.runID : nil
            if c == "weixin", liveWeChatBinding != next {
                clearWeChat(); liveWeChatBinding = next
                if let next, next == state.weChatBinding, let saved = state.weChatSelection {
                    conversation = StudioConversation(project: saved, thread: saved.thread)
                    weChatProjects[saved.directory] = saved.id
                }
            }
            generation[c] = next
        case "imAck":
            if let id = m.eventID, state.receipts[id]?.reply != nil { state.receipts[id] = nil; _ = save() }
        case "imTask":
            guard vaultAvailable, let c = m.stage, state.permittedChannels.contains(c),
                  let gen = m.token, gen == generation[c], let id = m.eventID, id.count == 64,
                  let text = m.detail, !text.isEmpty, text.utf8.count <= 16000 else { return }
            if state.receipts[id] != nil { retryResults(); return }
            state.receipts[id] = StudioReceipt(channel: c, date: Date())
            guard save() else { return }
            accept(id, channel: c, text: text)
        default: break
        }
    }
    private func send(_ type: String, channel: String? = nil, token: String? = nil, id: String? = nil, reply: StudioReply? = nil) {
        guard let transport, transport.ready else { return }
        var m = RelayMessage(type); m.stage = channel; m.token = token; m.eventID = id
        if let reply { m.payload = try? JSONEncoder().encode(reply) }
        transport.send(m)
    }
    private func retryResults() {
        for (id, item) in state.receipts where item.reply != nil { send("imReply", id: id, reply: item.reply) }
    }
    private func finish(_ id: String, _ text: String, choices: [String]? = nil, turnID: String? = nil, replyPreview: Bool = false) {
        if appSession {
            appReply?(id, text, conversation?.thread, turnID, replyPreview)
            return
        }
        state.receipts[id]?.reply = StudioReply(text: String(text.prefix(3400)), choices: choices)
        if save() { send("imReply", id: id, reply: state.receipts[id]?.reply) }
    }
    private func closeShell() {
        shell?.close(); shell = nil; shellPending = 0; shellRemainder = ""
    }
    private func clearWeChat() {
        menuGeneration = UUID()
        let waiting = questions; questions.removeAll(); waiting.forEach { $0.reply(nil) }
        answerMode = false
        closeShell(); weChatMenu = nil; conversation = nil; weChatProjects.removeAll()
    }
    private func projectMenu(_ id: String, _ items: [StudioCatalogProject], page: Int) {
        let start = page * 15
        weChatMenu = .projects(items, page)
        let names = items.indices.dropFirst(start).prefix(15).map { i in
            let p = items[i]
            let label = items.contains { $0.name == p.name && $0.directory != p.directory } ? p.directory.path : p.name
            return "\(i + 1). " + String(label.prefix(130))
        }
        var lines = ["选择 Host Mac 上的项目，回复编号。"] + names
        if start > 0 { lines.append("发送「上页」查看上一页。") }
        if start + 15 < items.count { lines.append("发送「下页」查看更多。") }
        finish(id, lines.joined(separator: "\n"))
    }

    private func weChatCommand(_ id: String, text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        menuGeneration = UUID()
        let revision = menuGeneration
        let project = conversation?.project ?? projects.first { $0.id == selected }
        if value == "/ask" {
            if let first = questions.first {
                weChatMenu = nil; answerMode = true; finish(id, questionText(first))
            } else { finish(id, "当前没有等待回答的问题。") }
            return true
        }
        if answerMode, let first = questions.first, !value.hasPrefix("/") {
            if !first.prompt.choices.isEmpty {
                guard let n = Int(value), n > 0, n <= first.prompt.choices.count else { finish(id, "请回复有效的选项编号。"); return true }
                resolve(first, value: first.prompt.choices[n-1], event: id)
            } else { resolve(first, value: value, event: id) }
            return true
        }
        if value.hasPrefix("/") { answerMode = false }
        if value == "/exit" {
            let active = shell != nil
            closeShell(); weChatMenu = nil
            finish(id, active ? "已退出命令行，后续消息交给 Codex。" : "当前未处于命令行模式。")
            return true
        }
        if value == "/sh" {
            if shell == nil {
                let directory: URL
                if case .threads(let project, _) = weChatMenu { directory = project.directory }
                else { directory = conversation?.project.directory ?? projects.first(where: { $0.id == selected })?.directory ?? FileManager.default.homeDirectoryForCurrentUser }
                do { shell = try StudioChatShell(directory: directory, helper: RemoteTerminal.helper) }
                catch { finish(id, "无法在 Host Mac 启动命令行，请检查目录与终端组件。"); return true }
                weChatMenu = nil
                finish(id, "已进入 Host Mac 命令行 · " + directory.path + "\n直接发送命令，发送 /exit 退出。")
            } else { finish(id, "已在命令行模式。发送 /exit 退出。") }
            return true
        }
        if let shell {
            if value == "/more", !shellRemainder.isEmpty {
                finish(id, shellPage()); return true
            }
            guard shellPending < 24 else { finish(id, "已有命令排队，请稍后再发。"); return true }
            shellPending += 1
            shell.execute(text) { [weak self, weak shell] output, alive in
                Task { @MainActor in
                    guard let self else { return }
                    guard let shell, self.shell === shell else { self.finish(id, "原命令行已关闭。"); return }
                    self.shellPending -= 1
                    if !alive { self.closeShell() }
                    self.shellRemainder = output
                    self.finish(id, self.shellPage())
                }
            }
            return true
        }
        if value == "/more", !shellRemainder.isEmpty { finish(id, shellPage()); return true }
        if value == "/diff" || value == "/model" || value == "/effort" {
            weChatMenu = nil
            let directory = project?.directory ?? FileManager.default.homeDirectoryForCurrentUser
            let cli = codexLocations.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
            Task {
                do {
                    if value == "/diff" {
                        guard project != nil else { finish(id, "请先发送 /project 选择项目。"); return }
                        let diff = try await Task.detached { try StudioDiff(directory: directory) }.value
                        guard menuGeneration == revision else { finish(id, "菜单已切换。"); return }
                        showDiff(id, diff, 0)
                    } else {
                        guard let cli else { throw CocoaError(.fileNoSuchFile) }
                        let helper = RemoteTerminal.helper
                        let models = try await Task.detached {
                            let rpc = try StudioCLI(cli,directory:directory,helper:helper); defer { rpc.close() }; return try rpc.models()
                        }.value
                        guard menuGeneration == revision else { finish(id, "菜单已切换。"); return }
                        guard let current = models.first(where: { $0.id == state.weChatModel }) ?? models.first(where: { $0.isDefault }) ?? models.first else { throw CocoaError(.featureUnsupported) }
                        if value == "/model" {
                            weChatMenu = .models(models)
                            finish(id, "选择模型（当前 " + current.id + "）\n" + numbered(models.map(\.id)))
                        } else if current.efforts.isEmpty { finish(id, "该模型没有可切换的思考等级。") }
                        else { weChatMenu = .efforts(current); finish(id, current.id + " · 当前 " + (state.weChatEffort ?? current.defaultEffort) + "\n" + numbered(current.efforts)) }
                    }
                } catch { finish(id, value == "/diff" ? "无法读取项目的 Git 差异。" : "无法读取本机 Codex CLI 的模型列表。") }
            }
            return true
        }
        if value == "/project" {
            var items = (try? catalog.projects()) ?? []
            for project in projects where !items.contains(where: { $0.directory.path == project.directory.path }) {
                items.append(.init(name: project.name, directory: project.directory, catalogID: nil))
            }
            if items.isEmpty { weChatMenu = nil; finish(id, "未找到可用的本机 Codex 项目。可在 Codex 打开项目，或在 Host 的「消息调度」添加目录。") }
            else { projectMenu(id, items, page: 0) }
            return true
        }
        guard let menu = weChatMenu else { return false }
        if value.hasPrefix("/") { weChatMenu = nil; return false }
        let number = Int(value) ?? 0
        switch menu {
        case .models(let items):
            guard number > 0, number <= items.count else { finish(id, "请回复模型编号。"); return true }
            let model = items[number-1]; state.weChatModel = model.id
            if !model.efforts.contains(state.weChatEffort ?? "") { state.weChatEffort = model.defaultEffort.isEmpty ? nil : model.defaultEffort }
            weChatMenu = nil; finish(id, "后续任务使用 " + model.id)
        case .efforts(let model):
            guard number > 0, number <= model.efforts.count else { finish(id, "请回复思考等级编号。"); return true }
            state.weChatModel = model.id; state.weChatEffort = model.efforts[number-1]; weChatMenu = nil
            finish(id, "后续任务使用 " + model.id + " · " + model.efforts[number-1])
        case .diff(let diff, let page):
            if value == "下页", (page+1)*15 < diff.entries.count { showDiff(id,diff,page+1); return true }
            if value == "上页", page > 0 { showDiff(id,diff,page-1); return true }
            guard number > 0, number <= diff.entries.count else { finish(id, "请回复文件编号。"); return true }
            Task {
                do {
                    let detail = try await Task.detached { try diff.detail(diff.entries[number-1]) }.value
                    guard menuGeneration == revision else { finish(id, "菜单已切换。"); return }
                    shellRemainder = detail; finish(id, shellPage())
                } catch { finish(id, "文件已变化或无法读取，请重新发送 /diff。") }
            }
        case .projects(let items, let page):
            if value == "下页", (page + 1) * 15 < items.count { projectMenu(id, items, page: page + 1); return true }
            if value == "上页", page > 0 { projectMenu(id, items, page: page - 1); return true }
            guard number > 0, number <= items.count else { finish(id, "请回复列表中的项目编号。"); return true }
            let item = items[number - 1], history = try? catalog.threads(item)
            let threads = history ?? []
            weChatMenu = .threads(item, threads)
            let entries = threads.enumerated().map { "\($0.offset + 2). " + $0.element.title }
            var lines = [item.name + " · 回复编号选择会话", "1. 新建会话"] + entries
            if history == nil { lines.append("暂时无法读取历史会话。") }
            finish(id, lines.joined(separator: "\n"))
        case .threads(let item, let history):
            guard number >= 1, number <= history.count + 1 else { finish(id, "请回复列表中的会话编号。"); return true }
            let key = item.directory.standardizedFileURL
            let pid = projects.first { $0.directory.path == key.path }?.id ?? weChatProjects[key] ?? UUID()
            weChatProjects[key] = pid
            conversation = StudioConversation(project: StudioProject(id: pid, directory: key), thread: number == 1 ? nil : history[number - 2].id)
            rememberSelection()
            weChatMenu = nil
            finish(id, item.name + " · " + (number == 1 ? "已选择新会话，发送第一条任务即可创建。" : "已选择「" + history[number - 2].title + "」。"))
        }
        return true
    }
    private func numbered(_ items: [String]) -> String {
        items.enumerated().map { "\($0.offset+1). " + $0.element }.joined(separator: "\n")
    }
    private func showDiff(_ id: String, _ diff: StudioDiff, _ page: Int) {
        guard !diff.entries.isEmpty else { weChatMenu = nil; finish(id, "工作区干净。"); return }
        weChatMenu = .diff(diff,page)
        let items = diff.entries.indices.dropFirst(page*15).prefix(15).map { i in
            "\(i+1). [\(diff.entries[i].status)] " + String(diff.entries[i].path.prefix(150))
        }
        finish(id, "回复编号查看文件差异" + (diff.entries.count > 15 ? "，发送上页或下页翻页" : "") + "。\n" + items.joined(separator:"\n"))
    }
    private func questionText(_ q: Question) -> String {
        String(q.prompt.text.prefix(700)) + "\n" + (q.prompt.choices.isEmpty ? "请回复答案。" : numbered(q.prompt.choices.map { String($0.prefix(180)) }) + "\n回复选项编号。")
    }
    private func showQuestion() {
        guard let q = questions.first else { return }
        let target = replyTargets[q.job] ?? q.job
        answerMode = shell == nil && weChatMenu == nil
        finish(target, questionText(q) + (answerMode ? "" : "\n请先发 /ask，再回答。"))
    }
    private func resolve(_ q: Question, value: String, event: String) {
        questions.removeFirst(); replyTargets[q.job] = event
        answerMode = false; q.reply(value); showQuestion()
    }
    private func rememberSelection() {
        state.weChatBinding = liveWeChatBinding
        state.weChatSelection = conversation?.project
        state.weChatSelection?.thread = conversation?.thread
    }
    private func shellPage() -> String {
        let page = String(shellRemainder.prefix(1600))
        shellRemainder = String(shellRemainder.dropFirst(page.count))
        return page + (shellRemainder.isEmpty ? "" : "\n发送 /more 继续查看。")
    }
    private func accept(_ id: String, channel: String, text: String) {
        let words = text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        let command = words.first.map(String.init) ?? ""
        if command == "/call" { finish(id, "请在 ForConnect 聊天窗口点电话按钮，选择项目后拨打。"); return }
        if channel == "weixin", weChatCommand(id, text: text) { return }
        let context = channel == "weixin" ? conversation : nil
        if command == "/project" || (context == nil && Int(command) != nil && words.count == 1) {
            let raw = command == "/project" ? words.last.map(String.init) : command
            if let raw, let n = Int(raw), n > 0, n <= projects.count {
                if channel == "weixin" { conversation = nil; rememberSelection() }
                select(projects[n - 1].id); finish(id, "当前项目 · " + projects[n - 1].name)
            } else if projects.isEmpty { finish(id, "请先在 Studio 的「消息调度」添加项目。") }
            else {
                let names = projects.enumerated().map { "\($0.offset + 1). \($0.element.name)" }
                finish(id, "选择项目\n" + names.joined(separator: "\n") + "\n回复编号即可切换。", choices: projects.indices.map { "/project \($0 + 1)" })
            }
            return
        }
        if command == "/help" || command == "/start" {
            finish(id, (channel == "weixin" ? "/diff  查看项目差异\n/ask  回答待处理问题\n/model  选择模型\n/effort  选择思考等级\n/sh  进入命令行\n/exit  退出命令行\n" : "") + "直接描述任务交给 Codex。\n/project  选择项目\n/sh 命令  在项目中运行终端命令\n/status  进度\n/cancel  取消当前项目任务\n/more  继续查看输出"); return
        }
        guard let project = context?.project ?? projects.first(where: { $0.id == selected }) else { finish(id, "请先在 Studio 的「消息调度」添加项目。"); return }
        switch command {
        case "/status":
            let active = running[project.id]?.0.channel == channel ? "执行中" : "空闲"
            finish(id, "\(project.name) · \(active)\n排队 \(queue.filter { $0.project == project.id && $0.channel == channel }.count) 项")
        case "/cancel":
            let pending = queue.filter { $0.project == project.id && $0.channel == channel }; queue.removeAll { $0.project == project.id && $0.channel == channel }
            for job in pending { finish(job.id, "已取消 · " + project.name) }
            if let (job, child) = running[project.id], job.channel == channel { cancel(job, child); finish(id, "正在终止 · " + project.name) }
            else if let (job, child) = desktopObservers.values.first(where: { $0.0.project == project.id && $0.0.channel == channel }) {
                cancel(job, child)
                finish(id, "Host 已停止接续处理。已交给桌面 Codex 的消息可在原会话中查看或取消。")
            }
            else { finish(id, pending.isEmpty ? "当前项目没有运行中的任务。" : "已清空当前项目的排队任务。") }
        case "/more":
            finish(id, takePage(project.id, channel: channel))
        default:
            if command.hasPrefix("/") && command != "/sh" { finish(id, "未知指令。发送 /help 查看用法。"); return }
            if command == "/sh" && words.count < 2 { finish(id, "用法：/sh git status --short"); return }
            guard queue.count < 24, state.receipts.count < 128 else { finish(id, "任务较多，请稍后重试。"); return }
            queue.append(StudioJob(id: id, channel: channel, text: text, project: project.id, conversation: context, binding: generation[channel], pairedChatInput: pairedDeviceRoom))
            if channel != "weixin" { send("imProgress", id: id, reply: StudioReply(text: "已收到 · \(project.name)")) }
            launchNext(project)
        }
    }
    private func takePage(_ id: UUID, channel: String) -> String {
        guard let text = remaining[channel]?[id], !text.isEmpty else { return "没有更多输出。" }
        let scalars = text.unicodeScalars
        let page = String(scalars.prefix(1600)); let rest = String(scalars.dropFirst(1600))
        remaining[channel]?[id] = rest.isEmpty ? nil : rest
        return String(page) + (rest.isEmpty ? "" : "\n\n发送 /more 继续查看。")
    }
    private func cancel(_ job: StudioJob, _ child: Process) {
        cancelled.insert(job.id)
        let waiting = questions.filter { $0.job == job.id }
        questions.removeAll { $0.job == job.id }; waiting.forEach { $0.reply(nil) }
        if !waiting.isEmpty { answerMode = false; showQuestion() }
        guard child.isRunning else { return }
        let pid = child.processIdentifier
        if kill(-pid, SIGTERM) != 0 { child.terminate() }
        Task {
            try? await Task.sleep(for: .seconds(2))
            // A child process can keep stdout open after its shell exits.
            if running[job.project]?.0.id == job.id || desktopObservers[job.id]?.1 === child { kill(-pid, SIGKILL) }
        }
    }
    private func launchWeChatCLI(_ job: StudioJob, project: StudioProject) {
        let rpc: StudioCLI
        do {
            guard let executable = job.pairedChatInput ? desktopChatExecutable : executable else { throw StudioLaunchError.missingCLI }
            rpc = try StudioCLI(executable, directory: project.directory, helper: RemoteTerminal.helper)
        } catch {
            finish(job.id, (error as? StudioLaunchError)?.message ?? StudioLaunchError.launch.message)
            launchNext(project); return
        }
        running[project.id] = (job,rpc.process)
        let binding = job.binding
        let thread = job.conversation.map { $0.thread } ?? project.thread
        let threadTitle = job.conversation?.pendingTitle
        let model = state.weChatModel, effort = state.weChatEffort
        recent = project.name + " · 执行中"
        let channelName = appSession ? "ForConnect" : "微信"
        let desktop = job.pairedChatInput ? UUID(uuidString: job.id).map {
            StudioDesktopContinuation(messageID: $0)
        } : nil
        let worker = Task.detached {
            defer { rpc.close() }
            return await rpc.turn(directory:project.directory,thread:thread,prompt:job.text,model:model,effort:effort,channel:channelName,title:threadTitle,imagePaths:job.imagePaths,desktop:desktop, onDesktopSubmitted: { notice in
                await MainActor.run {
                    guard let desktop, self.running[project.id]?.0.id == job.id else { return }
                    self.running[project.id] = nil
                    self.desktopObservers[job.id] = (job, rpc.process)
                    self.recent = project.name + " · 已提交给原会话"
                    self.appDesktopNotice?(desktop.messageID, notice)
                    self.launchNext(project)
                }
            }, onTurnStarted: { threadID, turnID in
                guard let desktop else { return }
                await self.appTurnStarted?(threadID, turnID, desktop.messageID)
            }) { batch in
                var answers = [String:String]()
                for question in batch {
                    guard let value = await self.requestChoice(job: job, question: question, binding: binding) else { return nil }
                    answers[question.id] = value
                }
                return answers
            }
        }
        Task {
            let result = await worker.value
            if running[project.id]?.0.id == job.id { running[project.id] = nil }
            let announced = desktopObservers.removeValue(forKey: job.id) != nil
            let target = replyTargets.removeValue(forKey:job.id) ?? job.id
            let stopped = cancelled.remove(job.id) != nil
            if let notice = result.desktopNotice, let desktop {
                if !announced {
                    recent = project.name + " · 投递待核对"
                    appDesktopNotice?(desktop.messageID, notice)
                }
                launchNext(projects.first(where: { $0.id == project.id }) ?? project)
                return
            }
            if result.desktopBusy, !stopped {
                recent = project.name + " · 桌面占用"
                if appSession { appRejected?(job.id, result.text) } else { finish(target, result.text + " 本条未发送。") }
                launchNext(projects.first(where: { $0.id == project.id }) ?? project)
                return
            }
            if let thread = result.thread, binding == liveWeChatBinding {
                if let context = job.conversation {
                    context.thread = thread
                    context.pendingTitle = nil
                    if context === conversation { rememberSelection() }
                }
                else if let i = projects.firstIndex(where: { $0.id == project.id }) { state.projects[i].thread = thread }
                if appSession, let turnID = result.turnID { appTurnCompleted?(thread, turnID) }
            }
            recent = project.name + (stopped ? " · 已取消" : result.success ? " · 已完成" : " · 执行失败")
            remaining[job.channel,default:[:]][project.id] = result.text
            finish(target, stopped || result.text.isEmpty ? recent : takePage(project.id,channel:job.channel),
                   turnID: result.turnID, replyPreview: desktop != nil && result.success && !result.text.isEmpty && !stopped)
            launchNext(projects.first(where: { $0.id == project.id }) ?? project)
        }
    }
    private func requestChoice(job: StudioJob, question: StudioCLIQuestion, binding: String?) async -> String? {
        guard binding != nil, binding == liveWeChatBinding, !cancelled.contains(job.id) else { return nil }
        return await withCheckedContinuation { continuation in
            questions.append(.init(job:job.id,prompt:question,reply:{ continuation.resume(returning:$0) }))
            if questions.count == 1 { showQuestion() }
        }
    }
    private func launchNext(_ project: StudioProject) {
        guard running[project.id] == nil, let at = queue.firstIndex(where: { $0.project == project.id }) else { return }
        let job = queue.remove(at: at)
        if job.channel == "weixin", job.binding != liveWeChatBinding {
            finish(job.id, "原微信绑定已结束。"); launchNext(project); return
        }
        let words = job.text.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        let shell = words.first == "/sh"
        if job.channel == "weixin" && (!shell || !job.imagePaths.isEmpty) {
            launchWeChatCLI(job, project: project); return
        }
        let child = Process(), input = Pipe(), output = Pipe()
        let executable: String
        var args: [String]
        if shell { executable = "/bin/zsh"; args = ["-f", "-s"] }
        else {

            guard let cli = codexLocations.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { finish(job.id, "未找到本机 Codex CLI，请在 Studio 上安装并登录。"); launchNext(project); return }
            executable = cli; args = ["exec", "--sandbox", "workspace-write"]
            let thread: String?
            if let context = job.conversation { thread = context.thread }
            else { thread = projects.first(where: { $0.id == project.id })?.thread ?? project.thread }
            if let thread { args += ["resume", thread] }
            args += ["--json", "--skip-git-repo-check", "-"]
        }
        child.executableURL = RemoteTerminal.helper
        child.arguments = ["--im-exec", executable] + args; child.currentDirectoryURL = project.directory
        child.standardInput = input; child.standardOutput = output; child.standardError = output
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG":"en_US.UTF-8"]
        do { try child.run() } catch { finish(job.id, "启动失败，请检查项目目录和主机组件。"); launchNext(project); return }
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
        running[project.id] = (job, child); recent = project.name + " · 执行中"
        let prompt = shell ? String(words[1]) : job.text
        let reader = Task.detached(priority: .utility) {
            StudioOutput.read(output.fileHandleForReading, shell: shell)
        }
        Task.detached(priority: .utility) {
            try? input.fileHandleForWriting.write(contentsOf: Data((prompt + "\n").utf8))
            try? input.fileHandleForWriting.close()
        }
        Task {
            let result = await reader.value
            await Task.detached { child.waitUntilExit() }.value
            running[project.id] = nil
            if let thread = result.thread {
                if let context = job.conversation {
                    context.thread = thread
                    if context === conversation { rememberSelection() }
                }
                else if let i = projects.firstIndex(where: { $0.id == project.id }) { state.projects[i].thread = thread }
            }
            let stopped = cancelled.remove(job.id) != nil
            let label = stopped ? "已取消" : (child.terminationStatus == 0 ? "已完成" : "执行失败")
            recent = project.name + " · " + label
            remaining[job.channel, default: [:]][project.id] = result.text
            let page = result.text.isEmpty ? "" : takePage(project.id, channel: job.channel)
            if job.channel == "weixin", !shell, !stopped, child.terminationStatus == 0, !page.isEmpty {
                finish(job.id, page)
            } else {
                finish(job.id, "\(recent) · 退出码 \(child.terminationStatus)" + (page.isEmpty ? "" : "\n" + page))
            }
            launchNext(projects.first(where: { $0.id == project.id }) ?? project)
        }
    }
}

private struct StudioOutput {
    var thread: String?
    var text = ""
    static func read(_ file: FileHandle, shell: Bool) -> Self {
        defer { try? file.close() }
        var result = Self(), bytes = Data(), line = Data(), oversized = false, clipped = false
        let limit = 64000
        while let part = try? file.read(upToCount: 8192), !part.isEmpty {
            if shell {
                let room = max(0, limit - bytes.count); bytes.append(part.prefix(room)); clipped = clipped || part.count > room
            } else {
                for byte in part {
                    if byte == 10 {
                        if !oversized, let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] {
                            if obj["type"] as? String == "thread.started", let id = obj["thread_id"] as? String, UUID(uuidString: id) != nil { result.thread = id }
                            if obj["type"] as? String == "item.completed", let item = obj["item"] as? [String: Any], item["type"] as? String == "agent_message", let text = item["text"] as? String { result.text = String(text.prefix(32000)) }
                            if obj["type"] as? String == "error" { result.text = "Codex 报告错误，请检查 Studio 的登录状态和项目授权。" }
                        }
                        line.removeAll(keepingCapacity: true); oversized = false
                    } else if line.count < 512000 { line.append(byte) } else { oversized = true }
                }
            }
        }
        if shell { result.text = String(decoding: bytes, as: UTF8.self) + (clipped ? "\n输出已截断。" : "") }
        return result
    }
}
