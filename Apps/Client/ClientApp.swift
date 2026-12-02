import SwiftUI
import UIKit
import UniformTypeIdentifiers
import ForConnectCore

@MainActor private final class ClientApplicationDelegate: NSObject, UIApplicationDelegate {
    lazy var model = ClientModel()
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // PushKit must be registered even when iOS launches directly into the background.
        _ = model
        return true
    }
}

@main struct ForConnectClientApp: App {
    @UIApplicationDelegateAdaptor(ClientApplicationDelegate.self) private var delegate
    private var model: ClientModel { delegate.model }
    @Environment(\.scenePhase) private var scenePhase
    init() { RTCSession.configureDesktopPlayback() }
    var body: some Scene {
        WindowGroup {
            ClientRoot(model: model)
                .onChange(of: scenePhase) { _, phase in model.sceneChanged(phase) }
                .onOpenURL { url in if !model.resumeDesktop(from: url) { _ = model.pair(url.absoluteString) } }
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.willTerminateNotification)) { _ in model.disconnect() }
        }
    }
}

struct ClientRoot: View {
    @ObservedObject var model: ClientModel
    @ObservedObject private var chat: ProjectChatClient
    @ObservedObject private var feed: CallLiveFeed
    @State private var showFilePicker = false
    @State private var showFileExport = false
    @State private var showScanner = false
    @State private var pendingPairing: String?
    @State private var pairingText = ""
    @State private var showPairingLink = false
    @State private var showNetworkDiagnostics = false
    @State private var showVideoSettings = false
    @State private var showTrackpad = false
    @State private var showSimulatorControls = false
    @State private var showOperations = false
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @State private var selection: String?
    @State private var compactColumn: NavigationSplitViewColumn
    @State private var showCalls = false
    @State private var showPadTrackpad = false
    @State private var showDesktopChat = false
    @State private var hasUnreadDesktopChat = false
    @State private var pendingVoiceHostID: String?
    @State private var desktopCallID: UUID?
    @State private var desktopConnectedAt: Date?
    init(model: ClientModel, trackpadExpanded: Bool = false, settingsPresented: Bool = false) {
        self.model = model
        _chat = ObservedObject(wrappedValue: model.chat)
        _feed = ObservedObject(wrappedValue: model.live)
        _showTrackpad = State(initialValue: trackpadExpanded)
        _showVideoSettings = State(initialValue: settingsPresented)
        _selection = State(initialValue: model.chatHost ?? model.hosts.first(where: { $0.hostID != nil })?.hostID)
        _compactColumn = State(initialValue: .sidebar)
    }
    var body: some View {
        ZStack {
            if model.presentsDesktop {
                desktopCall
                    .transition(.move(edge: .bottom))
                    .zIndex(1)
            } else {
                chatShell
            }
        }
        .terminalWorkspace(chat)
        .animation(.snappy(duration: 0.3), value: model.presentsDesktop)
        .onAppear {
            if model.presentsDesktop { desktopCallChanged(true) }
            if selection == nil, let firstID = model.chatHost ?? model.hosts.first(where: { $0.hostID != nil })?.hostID {
                selection = firstID
                if model.chatHost != firstID { _ = model.openChat(firstID) }
            }
        }
        .onChange(of: model.presentsDesktop) { _, presented in desktopCallChanged(presented) }
        .onChange(of: model.connected) { _, connected in
            if connected, model.presentsDesktop, desktopConnectedAt == nil { desktopConnectedAt = Date() }
        }
        .onChange(of: model.chat.lines.last?.id) { _, _ in
            if model.presentsDesktop, !showDesktopChat, model.chat.lines.last?.role != "user" {
                hasUnreadDesktopChat = true
            }
        }
        .onChange(of: model.chat.ready) { _, ready in
            guard ready, let pendingID = pendingVoiceHostID, model.chat.hostID == pendingID else { return }
            pendingVoiceHostID = nil
            dialCurrentOrDefaultProject()
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                if model.presentsDesktop && model.connected {
                    model.pasteFiles(urls)
                } else {
                    model.sendFilesToHost(urls, host: currentHost, purpose: .downloads)
                }
            case .failure(let error): model.notice = error.localizedDescription
            }
        }
        .modifier(GamepadSessionModifier(active: model.connected && model.connectionState.acceptsInput, point: { model.cursor.point }, send: model.sendInput))
        .sheet(isPresented: $showFileExport) { ClipboardFileExporter(urls: model.receivedFiles) }
        .background(RemoteUnlockPrompt(access: model.desktopAccess))
        .sheet(isPresented: $showScanner, onDismiss: {
            guard let code = pendingPairing else { return }
            pendingPairing = nil
            model.pair(code)
        }) { PairingScanner { code in pendingPairing = code; showScanner = false } }
        .terminalSheet(chat, isPresented: $showVideoSettings) { videoSettings }
        .terminalSheet(chat, isPresented: $showPairingLink) { pairingLinkSheet }
        .terminalSheet(chat, isPresented: $showNetworkDiagnostics) { networkDiagnostics }
        .terminalSheet(chat, isPresented: $showTrackpad) { trackpadSheet }
        .terminalSheet(chat, isPresented: $showCalls) { CallLogView(log: model.callLog, redial: redial) }
        .terminalSheet(chat, isPresented: $chat.showSyncSelectionSheet) {
            SyncSelectionSheet(chat: chat)
        }
        .terminalSheet(chat, isPresented: $chat.showVoiceSetupGuide) {
            VoiceSetupGuideSheet(chat: chat, hostName: currentHost?.name ?? "Mac")
        }
        .terminalSheet(chat, isPresented: $showDesktopChat) {
            DesktopQuickChatSheet(
                model: model,
                chat: model.chat,
                hostName: model.selected?.name ?? currentHost?.name ?? "Mac",
                hardwareModel: model.selected?.hardwareModel ?? currentHost?.hardwareModel
            )
            .presentationDetents([.fraction(0.45), .large])
            .presentationBackgroundInteraction(.enabled(upThrough: .fraction(0.45)))
            .presentationDragIndicator(.visible)
        }
        .alert("确认远程桌面", isPresented: $model.showDisplayConfirmation) {
            Button("画面正常，保持关闭家中屏幕") { model.confirmDisplay() }
            Button("恢复家中屏幕", role: .cancel) { model.restoreDisplays() }
        } message: { Text("实体显示器已尝试关闭。如果你仍能正常看到桌面，请在 15 秒内确认；超时会自动恢复。首次设置请同时观察家中屏幕。") }
        .alert("接管控制", isPresented: Binding(get: { model.busyDevice != nil }, set: { if !$0 { model.busyDevice = nil } })) {
            Button("接管") { model.requestTakeover() }; Button("取消", role: .cancel) { model.disconnect(); model.busyDevice = nil }
        } message: { Text("Mac 正由 \(model.busyDevice ?? "另一台设备") 控制。接管将结束原来的会话。") }
        .alert("连接提示", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("好") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
        .environment(\.activateTerminalHost) { id in model.openChat(id) }
    }

    // MARK: Chat shell

    private var chatShell: some View {
        NavigationSplitView(preferredCompactColumn: $compactColumn) {
            HostListView(
                model: model,
                chat: model.chat,
                log: model.callLog,
                selection: $selection,
                actions: roomActions,
                startVoice: { host in startVoiceFromList(host) },
                openSession: {
                    model.chat.markRoomEntered()
                    compactColumn = .detail
                },
                pairingCode: { showPairingLink = true },
                recentCalls: { showCalls = true }
            )
        } detail: {
            NavigationStack {
                if let host = currentHost, model.chat.room != nil {
                    BotChatView(model: model, chat: model.chat, feed: feed, log: model.callLog, host: host, actions: roomActions)
                        .id("\(host.id)-\(model.chat.room?.uuidString ?? "none")")
                } else if currentHost != nil {
                    ContentUnavailableView {
                        Label("选择一个会话", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("从左侧按项目展开的列表中点选会话，或管理同步的项目。")
                    } actions: {
                        Button("管理同步项目") { model.chat.showSyncSelectionSheet = true }
                        if let firstProject = model.chat.projects.first {
                            Button("在 \(firstProject.name) 新建会话") {
                                model.chat.open(project: firstProject.id)
                                compactColumn = .detail
                            }
                        }
                    }
                } else {
                    ContentUnavailableView {
                        Label("选择聊天主机", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("从左侧列表选择一台已配对的 Mac，或扫描二维码添加。")
                    } actions: {
                        Button("扫描配对二维码") { showScanner = true }
                        Button("输入配对码") { showPairingLink = true }
                    }
                }
            }
        }
        .onChange(of: selection) { previous, id in selectHost(id, previous: previous) }
        .onChange(of: compactColumn) { _, col in
            if col == .detail {
                model.chat.markRoomEntered()
            }
        }
        .onChange(of: model.chatHost) { _, id in if let id, selection != nil, selection != id { selection = id } }
        .onChange(of: feed.active) { _, active in if active { showCallHost() } }
        .onChange(of: model.hosts.map(\.id)) { _, _ in
            if model.chatHost == nil, let id = model.hosts.first(where: { $0.hostID != nil })?.hostID {
                selection = id
                _ = model.openChat(id)
            }
        }
    }

    private var currentHost: SavedHost? {
        guard let selection else { return nil }
        return model.hosts.first { $0.hostID == selection }
    }

    private var roomActions: ChatRoomActions {
        ChatRoomActions(
            video: { host in startVideo(host) },
            sendFiles: {
                showFilePicker = true
            },
            receivedFiles: {
                if model.receivedFiles.isEmpty { model.notice = "暂未收到来自 Mac 的文件。" }
                else { showFileExport = true }
            },
            diagnostics: { showNetworkDiagnostics = true },
            settings: { showVideoSettings = true },
            scan: { showScanner = true },
            forget: { host in
                if host.hostID != nil, host.hostID == selection { selection = nil }
                model.forget(host)
            })
    }


    private func selectHost(_ id: String?, previous: String?) {
        guard let id, id != model.chatHost else { return }
        if !model.openChat(id) {
            model.notice = model.chat.callID != nil ? "请先结束当前通话再切换主机。" : "无法打开这台主机的聊天，请重新扫码配对。"
            selection = previous ?? model.chatHost
        }
    }

    private func showCallHost() {
        guard let id = model.chat.hostID else { return }
        if selection != id { selection = id }
        compactColumn = .detail
    }

    private func startVideo(_ host: SavedHost) {
        guard model.chat.callID == nil else { model.notice = "请先结束语音通话。"; return }
        if let hid = host.hostID, model.chatHost != hid {
            _ = model.openChat(hid)
            selection = hid
        }
        model.connect(host)
    }

    private func startVoiceFromList(_ host: SavedHost) {
        guard let hid = host.hostID else {
            model.notice = "该配对记录为旧版本，请重新扫描二维码配对。"
            return
        }
        guard !model.presentsDesktop else {
            model.notice = "请先结束视频通话。"
            return
        }
        selection = hid
        compactColumn = .detail
        if model.chatHost != hid {
            guard model.openChat(hid) else { return }
        }
        if model.chat.hostID == hid && model.chat.ready {
            dialCurrentOrDefaultProject()
        } else {
            pendingVoiceHostID = hid
        }
    }

    private func dialCurrentOrDefaultProject() {
        let chat = model.chat
        guard chat.ready, chat.callID == nil else { return }
        if let room = chat.room, let project = chat.project {
            chat.dial(project, room: room)
        } else if let first = chat.project ?? chat.projects.first?.id {
            chat.dial(first)
        } else {
            model.notice = "主机上暂未配置可拨打的工作项目。"
        }
    }

    private func redial(_ entry: CallLogEntry) {
        guard let host = model.hosts.first(where: { $0.hostID == entry.hostID }) else { model.notice = "这台主机已移除。"; return }
        switch entry.kind {
        case .video: startVideo(host)
        case .voice:
            startVoiceFromList(host)
        }
    }

    private func desktopCallChanged(_ presented: Bool) {
        if presented {
            guard desktopCallID == nil else { return }
            let id = UUID(); desktopCallID = id
            desktopConnectedAt = model.connected ? Date() : nil
            hasUnreadDesktopChat = false
            let host = model.selected
            if let hid = host?.hostID, model.chatHost != hid {
                _ = model.openChat(hid)
                selection = hid
            }
            model.callLog.begin(call: id, kind: .video, hostID: host?.hostID ?? host?.id ?? "", hostName: host?.name ?? "Mac")
        } else if let id = desktopCallID {
            model.callLog.finish(call: id, connectedAt: desktopConnectedAt)
            desktopCallID = nil; desktopConnectedAt = nil; showPadTrackpad = false; showDesktopChat = false; hasUnreadDesktopChat = false
        }
    }

    // MARK: Video call (remote desktop)

    @ViewBuilder private var desktopCall: some View {
        if UIDevice.current.userInterfaceIdiom == .pad {
            NavigationStack { tabletSession }
                .overlay(alignment: .bottomLeading) {
                    if showPadTrackpad, model.video != nil, !model.showKeyboard {
                        virtualTrackpad(height: 200).frame(maxWidth: 340).padding(16)
                    }
                }
        } else {
            NavigationStack { phoneSession }
        }
    }

    private var desktopCallStatus: some View {
        HStack(spacing: 6) {
            Circle().fill(model.connected ? ChatTheme.callGreen : Color.orange).frame(width: 7, height: 7)
            Text(model.selected?.name ?? "Mac").fontWeight(.semibold).lineLimit(1)
            if model.connected, let start = desktopConnectedAt {
                Text(start, style: .timer).monospacedDigit().fixedSize()
            } else {
                Text(model.recovering ? "正在恢复" : model.connectionState.phase == .needsAttention ? "需要处理" : (desktopConnectedAt == nil ? "正在呼叫…" : "正在重新连接…"))
            }
        }
    }
    private var pairingLinkSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("8 位配对码或配对链接", text: $pairingText).textInputAutocapitalization(.never).autocorrectionDisabled()
                    PasteButton(payloadType: String.self) { if let value = $0.first { pairingText = value } }
                } footer: {
                    Text("输入另一台 Mac 上的 8 位配对码。")
                }
            }
            .navigationTitle("输入配对码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showPairingLink = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("配对") {
                        if model.pair(pairingText) { pairingText = ""; showPairingLink = false }
                    }.disabled(pairingText.isEmpty)
                }
            }
        }
    }
    private var networkDiagnostics: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("当前路径", value: model.stats.connection)
                } footer: {
                    Text("优先使用服务器中转。画面就绪后，设备会自动尝试直连。")
                }
                Section { NetworkStatusBar(model: model.network) }
            }
            .navigationTitle("网络诊断")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showNetworkDiagnostics = false } } }
        }
    }
    private var phoneSession: some View {
        let landscape = verticalSizeClass == .compact
        let layout = landscape ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return layout {
            desktop
                .overlay(alignment: .topLeading) { if !model.showingSimulator { sessionNetworkBadge.padding(6) } }
                .overlay(alignment: landscape ? .trailing : .bottom) {
                    if showOperations && !model.showingSimulator {
                        GeometryReader { geometry in
                            ZStack(alignment: landscape ? .trailing : .bottom) {
                                Color.black.opacity(0.22)
                                    .onTapGesture { showOperations = false }
                                    .accessibilityHidden(true)
                                operationsPanel
                                    .frame(width: landscape ? min(310, geometry.size.width) : geometry.size.width,
                                           height: landscape ? geometry.size.height : min(330, geometry.size.height))
                            }
                        }
                    }
                }
            if !model.showingSimulator { phoneControls(landscape: landscape) }
        }
        .ignoresSafeArea(.container, edges: model.showingSimulator ? .all : [])
        .overlay(alignment: .topTrailing) {
            if model.showingSimulator && showSimulatorControls {
                Menu {
                    Button("隐藏控制") { showSimulatorControls = false }
                    Button("返回 Mac 桌面") { model.setFollowsSimulator(false) }
                    Button("断开连接", role: .destructive) { model.disconnect() }
                } label: {
                    Image(systemName: "ellipsis.circle.fill")
                        .symbolRenderingMode(.palette).foregroundStyle(.white, .black.opacity(0.55))
                        .font(.title3).frame(width: 44, height: 44)
                }.accessibilityLabel("模拟器控制").accessibilityHint("三指轻点画面可显示或隐藏控制")
            }
        }
        .task(id: model.showingSimulator) {
            showSimulatorControls = model.showingSimulator
            guard model.showingSimulator else { return }
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            showSimulatorControls = false
        }
        .onChange(of: model.showingSimulator) { _, active in
            if active { showOperations = false; showTrackpad = false; showVideoSettings = false; showDesktopChat = false }
        }
        .background(.black)
        .toolbar(.hidden, for: .navigationBar)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .preferredColorScheme(.dark)
        .onDisappear { showOperations = false }
    }

    private var sessionNetworkBadge: some View {
        desktopCallStatus
        .font(.caption.monospacedDigit().weight(.medium))
        .padding(.horizontal, 10).padding(.vertical, 5)
        .foregroundStyle(.white)
        .background(Color(red: 0.09, green: 0.12, blue: 0.16).opacity(0.84), in: Capsule())
        .overlay(Capsule().stroke(Color.white.opacity(0.12), lineWidth: 0.6))
        .accessibilityElement(children: .combine)
        .allowsHitTesting(false)
    }

    private func phoneControls(landscape: Bool) -> some View {
        let layout = landscape ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
        let buttons = layout {
            controlButton("聊天", icon: "bubble.left.and.bubble.right", active: showDesktopChat, badge: hasUnreadDesktopChat) {
                showOperations = false
                model.showKeyboard = false
                hasUnreadDesktopChat = false
                showDesktopChat.toggle()
            }
            controlButton("触控板", icon: "rectangle.and.hand.point.up.left") {
                showOperations = false
                model.showKeyboard = false
                showDesktopChat = false
                showTrackpad = true
            }
            controlButton("键盘", icon: "keyboard", active: model.showKeyboard) {
                showOperations = false
                showDesktopChat = false
                model.showKeyboard.toggle()
            }
            controlButton("操作", icon: "ellipsis.circle", active: showOperations) {
                model.showKeyboard = false
                showDesktopChat = false
                showOperations.toggle()
            }
            controlButton("结束", icon: "phone.down.fill", tint: .red) {
                showOperations = false
                showDesktopChat = false
                model.disconnect()
            }
        }
        return ViewThatFits(in: .vertical) {
            buttons
            ScrollView(.vertical) { buttons }
        }
        .frame(width: landscape ? 60 : nil, height: landscape ? nil : 52)
        .background(Color(red: 0.08, green: 0.10, blue: 0.14))
    }

    private func controlButton(_ title: LocalizedStringKey, icon: String, active: Bool = false, badge: Bool = false, tint: Color? = nil,
                               action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 18, weight: .medium))
                    .overlay(alignment: .topTrailing) {
                        if badge {
                            Circle()
                                .fill(ChatTheme.accent)
                                .frame(width: 7, height: 7)
                                .offset(x: 4, y: -2)
                        }
                    }
                Text(title).font(.caption2).lineLimit(1)
            }
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(tint ?? (active ? ChatTheme.accent : .white.opacity(0.85)))
        .accessibilityLabel(Text(title))
        .accessibilityAddTraits(active ? .isSelected : [])
        .accessibilityShowsLargeContentViewer()
    }

    private var operationsPanel: some View {
        VStack(spacing: 0) {
            HStack {
                Text("操作").font(.headline)
                Spacer()
                Button("退出远控", role: .destructive) {
                    showOperations = false
                    model.disconnect()
                }.font(.subheadline).frame(minHeight: 44)
                Button { showOperations = false } label: {
                    Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                }.accessibilityLabel("收起操作")
            }.padding(.leading, 16)
            Divider()
            Form {
                Section {
                    Picker("桌面手势", selection: $model.trackpadMode) {
                        Text("直接触控").tag(false)
                        Text("触控板").tag(true)
                    }.pickerStyle(.segmented)
                }
                Section {
                    if model.supportsSimulator && !model.privateDesktop {
                        Toggle("自动全屏显示 iPhone 模拟器", isOn: Binding(get: { model.followsSimulator }, set: model.setFollowsSimulator))
                        Text("全屏时三指轻点可显示控制菜单。").font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        showOperations = false
                        showVideoSettings = true
                    } label: {
                        Label("桌面设置", systemImage: "gearshape")
                    }
                    clipboardActions
                    Menu("快捷键", systemImage: "command") { shortcutActions }
                    RemoteLockButton(access: model.desktopAccess)
                    Button("恢复家中显示器") { model.restoreDisplays() }
                }
            }.scrollContentBackground(.hidden)
        }
        .background(Color(uiColor: .secondarySystemBackground))
    }

    private var tabletSession: some View {
        desktop
            .navigationTitle(model.selected?.name ?? "Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(role: .destructive) { model.disconnect() } label: { Label("结束", systemImage: "phone.down.fill") }
                        .labelStyle(.titleAndIcon).tint(.red)
                }
                ToolbarItem(placement: .principal) {
                    desktopCallStatus.font(.subheadline)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button {
                        hasUnreadDesktopChat = false
                        showDesktopChat.toggle()
                    } label: {
                        Label("聊天", systemImage: "bubble.left.and.bubble.right")
                    }
                    keyboardButton
                    Button { showPadTrackpad.toggle() } label: { Label("触控板", systemImage: "rectangle.and.hand.point.up.left") }
                    settingsButton.labelStyle(.iconOnly)
                    sessionMenu
                }
            }
            .background(.black).preferredColorScheme(.dark).persistentSystemOverlays(.hidden)
    }
    private var trackpadSheet: some View {
        NavigationStack {
            virtualTrackpad().padding()
                .navigationTitle("虚拟触控板")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showTrackpad = false } } }
        }
        .presentationDetents([.medium, .large])
    }
    private var desktop: some View {
        ZStack {
            Color.black
            RemoteDesktopView(model: model, onSimulatorControls: { showSimulatorControls.toggle() }).allowsHitTesting(model.connected)
            if !model.connected {
                if model.connectionState.phase == .needsAttention {
                    VStack {
                        Text(model.error ?? model.status)
                        Button("重试") { if let host = model.selected { model.connect(host) } }
                    }.padding().background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                } else {
                    ProgressView(model.status)
                        .tint(.white).padding().background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }.clipped()
    }
    private var keyboardButton: some View {
        Button { model.showKeyboard.toggle() } label: {
            Image(systemName: model.showKeyboard ? "keyboard.chevron.compact.down" : "keyboard")
        }.accessibilityLabel("键盘")
    }
    private var settingsButton: some View {
        Button { showVideoSettings = true } label: { Label("设置", systemImage: "gearshape") }
    }
    private var sessionMenu: some View {
        Menu {
            clipboardActions
            Divider()
            shortcutActions
            Divider()
            RemoteLockButton(access: model.desktopAccess)
            Button("恢复家中显示器") { model.restoreDisplays() }
        } label: {
            Label("更多", systemImage: "ellipsis.circle")
        }
    }
    @ViewBuilder private var clipboardActions: some View {
        Button { model.copyRemote() } label: { Label("复制", systemImage: "doc.on.doc") }
        Button { model.pasteFromKeyboard() } label: { Label("粘贴", systemImage: "doc.on.clipboard") }
        Menu {
            Button("选择文件粘贴到远端") { showFilePicker = true }
            Button("保存收到的文件（\(model.receivedFiles.count)）") { showFileExport = true }.disabled(model.receivedFiles.isEmpty)
        } label: { Label("文件", systemImage: "folder") }
    }
    @ViewBuilder private var shortcutActions: some View {
        keyButton("Esc", 41); keyButton("Tab", 43); keyButton("⌘Tab", 43, .command)
        keyButton("切换输入法", 44, .control)
        keyButton("⌘Space", 44, .command); keyButton("⌘Z", 29, .command)
        keyButton("←", 80); keyButton("↑", 82); keyButton("↓", 81); keyButton("→", 79)
    }
    private func virtualTrackpad(height: CGFloat? = nil) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: 14).fill(.white.opacity(0.07))
            ViewThatFits(in: .vertical) {
                VStack(spacing: 5) {
                    Image(systemName: "hand.draw").font(.title2)
                    Text("单指移动 · 轻点点击").font(.caption2)
                    Text("双指滚动 / 右键 · 双击按住拖拽").font(.caption2)
                }
                Text("虚拟触控板").font(.caption)
            }.padding(8).foregroundStyle(.secondary).allowsHitTesting(false)
            VirtualTrackpad(model: model).allowsHitTesting(model.connected)
        }.frame(maxWidth: .infinity).frame(height: height)
            .clipShape(RoundedRectangle(cornerRadius: 14))
    }
    private var videoSettings: some View {
        NavigationStack {
            Form {
                Section("体验") {
                    Text("请求上限：\(model.qualitySummary)").font(.footnote)
                    Text("实际输出：\(model.stats.media?.width ?? 0)×\(model.stats.media?.height ?? 0) · \(Int(model.stats.framesPerSecond)) fps")
                        .font(.footnote.monospaced()).foregroundStyle(.secondary)
                    Text(model.qualityStatus).font(.footnote).accessibilityIdentifier("qualityStatus")
                    Text(model.compressionStatus).font(.caption).foregroundStyle(.secondary)
                }
                Section("触控板") {
                    Picker("桌面手势", selection: $model.trackpadMode) {
                        Text("直接触控").tag(false)
                        Text("触控板").tag(true)
                    }.pickerStyle(.segmented)
                    Text(model.trackpadMode ? "相对移动：像笔记本触控板一样滑动手指控制光标；轻点点击，双指滚动或右键。" : "绝对定位：手指点哪里，光标就到哪里；按住移动即可拖拽。")
                        .font(.caption).foregroundStyle(.secondary)
                    HStack { Text("跟踪速度"); Slider(value: $model.pointerSensitivity, in: 0.4...2.5).accessibilityLabel("跟踪速度") }
                    Toggle("自然滚动", isOn: $model.naturalScrolling)
                    Toggle("轻点来点按", isOn: $model.tapToClick)
                }
                Section {
                    ShareLink("导出连接诊断", item: model.diagnosticJSON())
                    NetworkStatusBar(model: model.network)
                } header: {
                    Text("诊断")
                } footer: {
                    Text("仅包含版本、连接阶段、路径和性能计时，不包含画面、剪贴板、按键或配对凭据。")
                }
            }.navigationTitle("设置").navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showVideoSettings = false } } }
        }.presentationDetents([.medium, .large])
    }
    private func keyButton(_ title: String, _ hid: UInt16, _ modifiers: KeyModifiers = []) -> some View {
        Button(title) { model.shortcut(hid: hid, modifiers: modifiers) }
    }
}

private struct ClipboardFileExporter: UIViewControllerRepresentable {
    let urls: [URL]
    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        UIDocumentPickerViewController(forExporting: urls, asCopy: true)
    }
    func updateUIViewController(_ controller: UIDocumentPickerViewController, context: Context) {}
}

/// Compact Telegram-styled chat bottom sheet inside Remote Desktop so users can watch/operate the Mac and chat simultaneously.
private struct DesktopQuickChatSheet: View {
    private static let bottomAnchorID = "quick-chat-bottom-anchor"

    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    let hostName: String
    let hardwareModel: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @State private var awaitingSince: Date?
    @State private var showMenu = false
    @State private var snapScrollToken: UInt64 = 1
    @State private var animateScrollToken: UInt64 = 0
    @Environment(\.openTerminalWindow) private var openTerminalWindow
    @FocusState private var inputFocused: Bool

    private var projectName: String? {
        chat.projects.first { $0.id == chat.project }?.name
    }

    private var draftBinding: Binding<String> {
        Binding(get: { chat.draft }, set: { chat.updateDraft($0) })
    }

    private var activeCommands: [ChatCommand] {
        let typed = ChatCommand.suggestions(for: chat.draft)
        if !typed.isEmpty { return typed }
        return showMenu ? ChatCommand.menuItems : []
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            messageStream
                .overlay(alignment: .bottom) {
                    if !activeCommands.isEmpty {
                        quickCommandPopup(items: activeCommands)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                    }
                }
            compactInputBar
        }
        .background(ChatWallpaper())
        .onChange(of: chat.lines.last?.id) { _, _ in
            if chat.lines.last?.role != "user" {
                awaitingSince = nil
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            BotAvatar(name: hostName, hardwareModel: hardwareModel, size: 30, online: chat.ready)
            Menu {
                if !chat.projects.isEmpty {
                    Section("切换项目（新建会话）") {
                        ForEach(chat.projects) { proj in
                            Button {
                                chat.open(project: proj.id)
                            } label: {
                                HStack {
                                    Text(proj.name)
                                    if proj.id == chat.project { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                }
                if !chat.rooms.isEmpty {
                    Section("最近会话") {
                        ForEach(chat.rooms.prefix(8)) { roomItem in
                            Button {
                                if let rid = UUID(uuidString: roomItem.id) {
                                    chat.open(room: rid)
                                }
                            } label: {
                                Text(roomItem.name)
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(hostName)
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(projectName.map { "在线 · \($0)" } ?? (chat.ready ? "选择项目" : "离线"))
                            .font(.system(size: 11.5))
                            .foregroundStyle(chat.ready ? ChatTheme.accent : .secondary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                openTerminalWindow(hostName, nil)
            } label: {
                Image(systemName: "terminal")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 30, height: 30)
                    .background(Color(uiColor: .secondarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开独立终端")

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 30, height: 30)
                    .background(Color(uiColor: .secondarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起聊天")
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
        .background(.bar)
    }

    private var messageStream: some View {
        let hasBottomContent = !chat.lines.isEmpty || awaitingSince != nil
        return GeometryReader { outerGeo in
            ScrollView {
                VStack(spacing: 0) {
                    if hasBottomContent {
                        Spacer(minLength: 0)
                    }
                    LazyVStack(spacing: 6) {
                        ChatHistoryHeader(chat: chat)
                        if chat.room == nil && !chat.projects.isEmpty {
                            VStack(spacing: 6) {
                                ForEach(chat.projects) { project in
                                    Button { chat.open(project: project.id) } label: {
                                        HStack {
                                            Image(systemName: "folder.fill").foregroundStyle(ChatTheme.accent)
                                            Text(project.name).font(.system(size: 14.5, weight: .medium))
                                            Spacer()
                                        }
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 9)
                                        .background(ChatTheme.incoming(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.top, 12)
                        }

                        ForEach(chat.lines) { line in
                            Group {
                                if line.role == "system" {
                                    ServiceCapsule(text: line.text)
                                } else {
                                    MessageBubble(
                                        line: line,
                                        tail: true,
                                        resolveAttachment: { chat.attachmentFileURL($0) }
                                    )
                                }
                            }
                            .id(line.id.uuidString)
                        }

                        if awaitingSince != nil {
                            HStack {
                                Text("正在输入…")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 7)
                                    .background(ChatTheme.incoming(scheme), in: Capsule())
                                Spacer()
                            }
                            .id("quick-typing")
                        }

                        Color.clear
                            .frame(height: 6)
                            .id(Self.bottomAnchorID)
                    }
                    .padding(.horizontal, 10)
                    .padding(.top, 8)
                }
                .frame(minHeight: hasBottomContent ? outerGeo.size.height : 0)
                .background(
                    ChatScrollKeeper(
                        snapToken: snapScrollToken,
                        animateToken: animateScrollToken,
                        viewportHeight: outerGeo.size.height
                    )
                )
            }
            .modifier(ChatHistoryScroll(chat: chat))
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                snapScrollToken &+= 1
            }
            .onChange(of: chat.room) { _, _ in
                snapScrollToken &+= 1
            }
            .onChange(of: chat.lines.last?.id) { _, _ in
                animateScrollToken &+= 1
            }
            .onChange(of: awaitingSince) { _, val in
                if val != nil {
                    animateScrollToken &+= 1
                }
            }
            .onChange(of: inputFocused) { _, isFocused in
                if isFocused {
                    animateScrollToken &+= 1
                }
            }
        }
    }

    private func quickCommandPopup(items: [ChatCommand]) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { idx, cmd in
                    Button {
                        showMenu = false
                        if chat.draft.hasPrefix("/") {
                            chat.updateDraft("", immediate: true)
                        }
                        executeCommand(cmd, argument: "")
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: cmd.symbol)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 24, height: 24)
                                .background(cmd.iconTint, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            Text(cmd.title)
                                .font(.system(size: 14.5))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text(cmd.trigger)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if idx < items.count - 1 {
                        Divider().padding(.leading, 46)
                    }
                }
            }
        }
        .frame(maxHeight: 220)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(scheme == .dark ? Color(red: 0.13, green: 0.17, blue: 0.22) : Color.white)
        )
        .shadow(color: .black.opacity(0.16), radius: 12, y: 3)
    }

    private var compactInputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.18)) { showMenu.toggle() }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: showMenu ? "xmark" : "line.3.horizontal")
                        .font(.system(size: 12, weight: .bold))
                    Text("菜单")
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(ChatTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)

            TextField("输入消息…", text: draftBinding, axis: .vertical)
                .lineLimit(1...4)
                .focused($inputFocused)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(Color.secondary.opacity(0.22), lineWidth: 0.5))
                .onSubmit(sendDraft)

            Button(action: sendDraft) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(
                        chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            ? Color.secondary.opacity(0.35)
                            : ChatTheme.accent,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .disabled(chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func sendDraft() {
        showMenu = false
        switch ChatCommand.parse(chat.draft) {
        case .empty:
            return
        case .local(let command, let argument):
            chat.updateDraft("", immediate: true)
            executeCommand(command, argument: argument)
        case .unknownLocal(_, let message):
            chat.updateDraft("", immediate: true)
            _ = chat.appendLocalCommandNotice(message)
        case .remote(let text):
            postText(text)
        }
    }

    private func executeCommand(_ command: ChatCommand, argument: String) {
        switch command {
        case .sync:
            chat.showSyncSelectionSheet = true
        case .sh:
            openTerminalWindow(hostName, argument)
        case .new:
            if let pid = chat.project ?? chat.projects.first?.id {
                chat.open(project: pid)
            }
        case .project:
            if !argument.isEmpty, let match = chat.projects.first(where: { $0.name.localizedCaseInsensitiveContains(argument) }) {
                chat.open(project: match.id)
            }
        case .clear:
            chat.clearCurrentRoomLocalCache()
        case .status:
            let projectTitle = chat.projects.first(where: { $0.id == chat.project })?.name ?? "未选择"
            let roomTitle = chat.rooms.first(where: { $0.id == chat.room?.uuidString })?.name ?? "未打开会话"
            _ = chat.appendLocalCommandNotice("项目：\(projectTitle) · 会话：\(roomTitle) · 语音：\(chat.voiceConfig.statusTitle)")
        case .diff:
            openTerminalWindow(hostName, "git status -s && git diff --stat")
        case .model:
            _ = chat.appendLocalCommandNotice("模型由 Mac 端 Codex 默认配置决定，无需在此发送指令。")
        case .effort:
            _ = chat.appendLocalCommandNotice("推理档位由 Mac 端 Codex 默认配置决定。")
        case .cancel:
            awaitingSince = nil
            _ = chat.appendLocalCommandNotice("已取消本机等待状态。")
        case .help:
            withAnimation(.snappy(duration: 0.18)) { showMenu = true }
        default:
            break
        }
    }

    private func postText(_ text: String) {
        guard chat.ready else { return }
        if chat.room == nil, let defaultProject = chat.project ?? chat.projects.first?.id {
            chat.open(project: defaultProject)
        }
        guard chat.room != nil, text.utf8.count <= 16000 else { return }
        chat.post(text)
        awaitingSince = Date()
    }
}
