import ForConnectCore
import SwiftUI
import UniformTypeIdentifiers

struct StudioMessagesView: View {
    @ObservedObject var model: StudioMessages
    var phones: [DeviceIdentity] = []
    @AppStorage("chat.defaultPhone") private var defaultPhone = ""
    @State private var addingProject = false
    @State private var telegramToken = ""
    @State private var verification = ""
    @State private var editingChannel: String?
    @State private var revoking: String?
    @State private var editingVoiceKey = false
    @State private var voiceAPIKeyDraft = ""
    @State private var endpointDraft = ""
    @State private var modelDraft = ""
    @State private var voiceNameDraft = ""

    var body: some View {
        Form {
            Section {
                LabeledContent("主机状态") {
                    Label(model.online ? "在线" : "离线", systemImage: model.online ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(model.online ? Color.green : .secondary)
                }
                LabeledContent("最近任务", value: model.recent)
            } header: { Text(Host.current().localizedName ?? "这台 Mac") }
              footer: { if !model.online { Text("在「概览」中开启远程访问，连接服务器后即可绑定微信。") } }

            Section {
                Picker("默认 iPhone", selection: $defaultPhone) {
                    Text(phones.count == 1 ? "自动 · " + phones[0].name : "选择接听设备").tag("")
                    ForEach(phones) { phone in Text(phone.name).tag(phone.id) }
                }

                Picker("语音通道", selection: Binding(
                    get: { model.voiceSettings.mode },
                    set: { model.setVoiceMode($0) }
                )) {
                    ForEach(VoiceProviderMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }

                if model.voiceSettings.mode == .codexSubscription {
                    LabeledContent("当前状态") {
                        Label(
                            model.executable != nil ? "已就绪 · 使用 Codex 订阅语音" : "未找到本机 Codex CLI",
                            systemImage: model.executable != nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(model.executable != nil ? Color.green : .orange)
                    }
                } else {
                    Picker("服务预设", selection: Binding(
                        get: { model.voiceSettings.preset },
                        set: { next in
                            model.selectVoicePreset(next)
                            syncVoiceDraftsFromModel()
                        }
                    )) {
                        ForEach(ThirdPartyVoicePreset.allCases, id: \.self) { preset in
                            Text(preset.displayName).tag(preset)
                        }
                    }

                    LabeledContent("WebSocket 端点") {
                        TextField("wss://...", text: $endpointDraft)
                            .multilineTextAlignment(.trailing)
                            .onSubmit { commitVoiceDrafts() }
                            .onChange(of: endpointDraft) { _, val in model.updateVoiceSettings(endpointURL: val) }
                    }

                    LabeledContent("语音模型") {
                        TextField("模型 ID", text: $modelDraft)
                            .multilineTextAlignment(.trailing)
                            .onSubmit { commitVoiceDrafts() }
                            .onChange(of: modelDraft) { _, val in model.updateVoiceSettings(model: val) }
                    }

                    LabeledContent("音色 (Voice)") {
                        TextField("例如 Chelsie / marin", text: $voiceNameDraft)
                            .multilineTextAlignment(.trailing)
                            .onSubmit { commitVoiceDrafts() }
                            .onChange(of: voiceNameDraft) { _, val in model.updateVoiceSettings(voice: val) }
                    }

                    LabeledContent("API 密钥") {
                        HStack(spacing: 8) {
                            Label(
                                model.hasVoiceAPIKey ? "已保存在钥匙串" : "未配置",
                                systemImage: model.hasVoiceAPIKey ? "key.fill" : "exclamationmark.circle"
                            )
                            .font(.caption)
                            .foregroundStyle(model.hasVoiceAPIKey ? Color.green : .orange)

                            Button(model.hasVoiceAPIKey ? "更换" : "配置密钥") {
                                voiceAPIKeyDraft = ""
                                editingVoiceKey = true
                            }
                            if model.hasVoiceAPIKey {
                                Button("清除", role: .destructive) {
                                    model.clearVoiceAPIKey()
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("项目电话")
            } footer: {
                if model.voiceSettings.mode == .codexSubscription {
                    Text("默认使用本机 Codex 官方订阅中的实时语音额度。若 Codex 未登录官方账号（如使用第三方代理 API），可切换为「第三方语音 API」。")
                } else {
                    Text("使用第三方 Realtime 语音流负责低延迟听说，项目读写与命令执行继续委派给本机 Codex。密钥仅保存在这台 Mac 的系统钥匙串中，通道状态会自动同步至手机端。")
                }
            }
            Section {
                channelRow("weixin", title: "个人微信")
                channelRow("telegram", title: "Telegram Bot")
            } header: { Text("消息渠道") }
            Section {
                if model.projects.isEmpty {
                    Text("添加一个项目文件夹，作为 Codex 和终端的工作目录。")
                        .foregroundStyle(.secondary)
                }
                ForEach(model.projects) { project in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name)
                            Text(project.directory.path).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        }
                        Spacer()
                        if model.selected == project.id { Text("当前项目").font(.caption).foregroundStyle(.secondary) }
                        Menu {
                            Button("设为当前项目") { model.select(project.id) }
                            Button("从列表移除", role: .destructive) { model.remove(project.id) }
                        } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("管理" + project.name)
                    }
                }
                Button { addingProject = true } label: { Label("添加项目", systemImage: "folder.badge.plus") }
            } header: { Text("项目") } footer: { Text("微信发送 /project 选择本机 Codex 项目和会话，发送 /sh 进入 Host 命令行，/exit 退出。手动添加的目录也会出现在项目列表中。") }
        }
        .formStyle(.grouped)
        .navigationTitle("消息调度")
        .onAppear { syncVoiceDraftsFromModel() }
        .fileImporter(isPresented: $addingProject, allowedContentTypes: [.folder]) { result in
            if case .success(let url) = result { model.addProject(url) }
        }
        .sheet(isPresented: $editingVoiceKey) {
            VStack(alignment: .leading, spacing: 16) {
                Text("配置第三方语音 API 密钥").font(.title2.bold())
                Text("密钥保存在此 Mac 的钥匙串中，仅用于所选语音服务。")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("粘贴 API Key (Bearer Token)", text: $voiceAPIKeyDraft)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { editingVoiceKey = false }.keyboardShortcut(.cancelAction)
                    Button("保存") {
                        let trimmed = voiceAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if model.saveVoiceAPIKey(trimmed) { editingVoiceKey = false }
                    }
                    .disabled(voiceAPIKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(24)
            .frame(width: 420)
            .onDisappear { voiceAPIKeyDraft = "" }
        }
        .sheet(isPresented: Binding(get: { editingChannel != nil }, set: { if !$0 { editingChannel = nil } })) {
            VStack(alignment: .leading, spacing: 16) {
                Text("连接 Telegram Bot").font(.title2.bold())
                Text("输入 BotFather 提供的 Bot Token，随后在机器人私聊中完成绑定。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                SecureField("Bot Token", text: $telegramToken).textFieldStyle(.roundedBorder)
                HStack {
                    Spacer()
                    Button("取消") { editingChannel = nil }.keyboardShortcut(.cancelAction)
                    Button("连接") { model.setup("telegram", token: telegramToken.trimmingCharacters(in: .whitespacesAndNewlines)); editingChannel = nil }
                        .disabled(telegramToken.isEmpty || !model.online).keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 400).onDisappear { telegramToken = "" }
        }
        .confirmationDialog("解除渠道绑定？", isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } })) {
            Button("解除绑定", role: .destructive) { if let c = revoking { model.revoke(c) }; revoking = nil }
        } message: { Text("此渠道将停止接收任务。") }
    }

    @ViewBuilder private func channelRow(_ channel: String, title: String) -> some View {
        let state = model.channelStatus[channel] ?? "未绑定"
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Image(systemName: channel == "weixin" ? "bubble.left.and.bubble.right" : "paperplane")
                    .frame(width: 26).foregroundStyle(.tint).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(state).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                Spacer()
                if state == "未绑定" || state == "Bot Token 格式无效" {
                    Button("绑定") { if channel == "telegram" { editingChannel = channel } else { model.setup(channel) } }.disabled(!model.online)
                } else {
                    Menu { Button("解除绑定", role: .destructive) { revoking = channel } } label: { Image(systemName: "ellipsis.circle") }
                        .menuStyle(.borderlessButton).fixedSize().accessibilityLabel("管理" + title)
                }
            }
            if let info = model.binding[channel], !info.isEmpty {
                if channel == "weixin", let qr = pairingQRImage(info, scale: 6) {
                    Image(nsImage: qr).interpolation(.none).resizable().scaledToFit().frame(width: 156, height: 156)
                        .padding(8).background(.white).accessibilityLabel("微信绑定二维码")
                } else { Text(info).font(.body.monospaced()).textSelection(.enabled) }
            }
            if channel == "weixin", state.contains("手机端显示的配对码") {
                HStack {
                    SecureField("手机配对码", text: $verification)
                    Button("验证") { model.verify(verification); verification = "" }.disabled(verification.isEmpty)
                }
            }
        }.padding(.vertical, 3)
    }

    private func syncVoiceDraftsFromModel() {
        endpointDraft = model.voiceSettings.endpointURL
        modelDraft = model.voiceSettings.model
        voiceNameDraft = model.voiceSettings.voice
    }

    private func commitVoiceDrafts() {
        model.updateVoiceSettings(
            endpointURL: endpointDraft,
            model: modelDraft,
            voice: voiceNameDraft
        )
    }
}
