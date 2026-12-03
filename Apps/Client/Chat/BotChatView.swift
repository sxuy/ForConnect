import SwiftUI
import UIKit

/// One paired Mac shown as a Telegram-style bot chat. Topics are Codex
/// projects and sessions; voice calls are project calls, video is the desktop.
struct BotChatView: View {
    static let bottomAnchorID = "chat-bottom-anchor"

    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    @ObservedObject var feed: CallLiveFeed
    @ObservedObject var log: CallLogStore
    let host: SavedHost
    let actions: ChatRoomActions
    @Environment(\.colorScheme) private var scheme
    @Environment(\.scenePhase) private var scenePhase
    @State private var awaitingSince: Date?
    @State private var renderedRoom: UUID?
    @State private var showModels = false
    @State private var showGit = false
    @State private var showTopics = false
    @State private var topicAction: (() -> Void)?
    @State private var showMenu = false
    @State private var showAttachments = false
    @Environment(\.openTerminalWindow) private var openTerminalWindow
    @State private var showProfile = false
    @State private var dialing = false
    @State private var snapScrollToken: UInt64 = 1
    @State private var animateScrollToken: UInt64 = 0
    @FocusState private var focused: Bool

    private var hostID: String { host.hostID ?? host.id }
    private var projectName: String? { chat.projects.first { $0.id == chat.project }?.name }
    private var roomName: String? { chat.rooms.first { $0.id == chat.room?.uuidString }?.name }
    private var topicName: String? { roomName ?? projectName }
    private var desktopActive: Bool { model.presentsDesktop }
    private var draftBinding: Binding<String> {
        Binding(get: { chat.draft }, set: { chat.updateDraft($0) })
    }

    private struct TimelineTailSignature: Equatable {
        var room: UUID?
        var lastItemID: String?
        var lastLineID: UUID?
        var lastLineTextCount: Int
        var lastLineTextHash: Int
        var lastLineAttachmentCount: Int
        var isTyping: Bool
    }

    var body: some View {
        room
        .navigationDestination(isPresented: $showProfile) {
            BotProfileView(
                model: model,
                chat: chat,
                log: log,
                host: host,
                actions: actions,
                voice: { showProfile = false; quickDial() },
                openTerminal: { openTerminalSession(nil) },
                openTopic: { id in showProfile = false; chat.selectProject(id) }
            )
        }
        .terminalSheet(chat, isPresented: $showModels) { CodexModelSettingsView(chat: chat) }
        .terminalSheet(chat, isPresented: $showGit) {
            if let scope = chat.workspaceScope { ChatGitView(chat: chat, scope: scope) }
        }
        .terminalSheet(chat, isPresented: $showTopics, onDismiss: { topicAction?(); topicAction = nil }) { topicSheet }
        .terminalSheet(chat, isPresented: $showAttachments) {
            ChatAttachmentSheet(
                model: model,
                chat: chat,
                files: model.files,
                host: host,
                startVideo: { startVideo() }
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.hidden)
        }
        .terminalSheet(chat, isPresented: $dialing) { DialSheet(chat: chat) }
        .terminalSheet(chat, isPresented: Binding(get: { chat.historyProject != nil }, set: { if !$0 { chat.historyProject = nil } })) { historySheet }
        .terminalSheet(
            chat,
            isPresented: Binding(
                get: { chat.activeSideChat != nil },
                set: { if !$0 { chat.activeSideChat = nil } }
            )
        ) {
            if let side = chat.activeSideChat {
                sideChatSheet(side)
            }
        }
        .alert("ForConnect", isPresented: Binding(get: { chat.notice != nil }, set: { if !$0 { chat.notice = nil } })) {
            Button("好") { chat.notice = nil }
        } message: { Text(chat.notice ?? "") }
        .chatToast($chat.toast)
        .onChange(of: chat.lines.last?.id) { _, _ in lineArrived() }
        .task(id: awaitingSince) {
            guard awaitingSince != nil else { return }
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            awaitingSince = nil
        }
    }

    // MARK: Room

    private var activeOverlayCommands: [ChatCommand] {
        let typed = suggestions
        if !typed.isEmpty { return typed }
        return showMenu ? ChatCommand.menuItems : []
    }

    private var room: some View {
        VStack(spacing: 0) {
            liveStatusBanners
            messages
                .overlay(alignment: .bottom) {
                    if !activeOverlayCommands.isEmpty {
                        commandPopup(items: activeOverlayCommands)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 6)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }
            ChatApprovalBar(chat: chat)
            queueStrip
            inputBar
        }
        .overlay {
            if feed.active {
                VoiceFloatingOrbOverlay(feed: feed) {
                    chat.end()
                }
            }
        }
        .background(ChatWallpaper())
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.visible, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                Button { showProfile = true } label: {
                    VStack(spacing: 1) {
                        Text(roomTitle)
                            .font(.system(size: 16.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if let subtitle = roomSubtitle {
                            Text(subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(subtitleAccent ? ChatTheme.accent : .secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .buttonStyle(.plain)
                .accessibilityHint("查看会话与主机设置")
            }
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 12) {
                    Button { openGit() } label: { Image(systemName: "arrow.triangle.branch") }
                        .disabled(!chat.ready || chat.workspaceScope == nil)
                        .accessibilityLabel("Git 工作区")
                    Button { quickDial() } label: {
                        Image(systemName: feed.active ? "phone.fill" : "phone")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(feed.active ? ChatTheme.callGreen : ChatTheme.accent)
                    }
                    .buttonStyle(.plain)
                    .disabled(!chat.ready || chat.projects.isEmpty || desktopActive)
                    .accessibilityLabel("语音通话")

                    Button { showProfile = true } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("会话与主机设置")
                }
            }
        }
    }

    private var roomTitle: String {
        roomName ?? projectName ?? "会话"
    }

    private var roomSubtitle: String? {
        if feed.active { return "语音通话中" }
        if chat.isCurrentTurnRunning { return "Codex 执行中…" }
        if awaitingSince != nil { return "正在输入…" }
        if desktopActive && model.selected?.id == host.id { return "视频通话中" }
        if let projectName, projectName != roomTitle { return projectName }
        return nil
    }
    private var subtitleAccent: Bool { feed.active || chat.isCurrentTurnRunning || awaitingSince != nil || (desktopActive && model.selected?.id == host.id) }

    @ViewBuilder private var liveStatusBanners: some View {
        let settings = chat.currentRoomSettings
        let goalText = settings?.goalText ?? ""
        let isPlanMode = settings?.isPlanMode == true
        if isPlanMode || !goalText.isEmpty {
            ChatThreadGoalBanner(
                goalText: goalText,
                goalStatus: settings?.goalStatus,
                isPlanMode: isPlanMode,
                onClearGoal: goalText.isEmpty ? nil : {
                    chat.performSlashAction(.init(command: .goalClear))
                },
                onExitPlan: isPlanMode ? {
                    chat.performSlashAction(.init(command: .plan, argument: "off"))
                } : nil
            )
        }
        if chat.isDesktopLockedSession {
            HStack(spacing: 8) {
                Image(systemName: "desktopcomputer")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("桌面占用中，新消息将自动排队")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Button("接管") {
                    chat.performSlashAction(.init(command: .takeover))
                }
                .font(.system(size: 12, weight: .semibold))
                .buttonStyle(.borderedProminent)
                .controlSize(.mini)
                .tint(.orange)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial)
            .overlay(alignment: .bottom) { Divider() }
        }
    }

    @ViewBuilder private var queueStrip: some View {
        let queue = chat.currentQueuedItems
        if !queue.isEmpty {
            ChatQueueStripView(
                items: queue,
                onSteerItem: chat.isCurrentTurnRunning ? { item in
                    chat.performQueueAction(.init(action: .delete, submissionID: item.id))
                    chat.steerTurn(item.text)
                } : nil,
                onDeleteItem: { item in
                    chat.performQueueAction(.init(action: .delete, submissionID: item.id))
                },
                onMoveUp: { index in
                    guard index > 0, index < queue.count else { return }
                    var ids = queue.map(\.id)
                    ids.swapAt(index, index - 1)
                    chat.performQueueAction(.init(action: .reorder, orderedIDs: ids))
                }
            )
        }
    }

    private var items: [ChatTimelineEntry] {
        let videos = log.entries(for: hostID)
            .filter { $0.kind == .video }
            .map { TimelineVideoItem(id: $0.id, started: $0.started, duration: $0.duration, completed: $0.outcome == .completed) }
        return ChatTimelineBuilder.build(lines: chat.lines, videos: videos)
    }

    private var messages: some View {
        let timelineItems = items
        let hasBottomContent = !timelineItems.isEmpty || awaitingSince != nil
        let lastLine = chat.lines.last
        let tailSignature = TimelineTailSignature(
            room: chat.room,
            lastItemID: timelineItems.last?.id,
            lastLineID: lastLine?.id,
            lastLineTextCount: lastLine?.text.utf8.count ?? 0,
            lastLineTextHash: lastLine?.text.hashValue ?? 0,
            lastLineAttachmentCount: (lastLine?.attachment?.localFiles?.count ?? 0) + (lastLine?.attachment?.names.count ?? 0),
            isTyping: awaitingSince != nil
        )
        return GeometryReader { outerGeo in
            ScrollView {
                VStack(spacing: 0) {
                    if hasBottomContent {
                        Spacer(minLength: 0)
                    }
                    LazyVStack(spacing: 4) {
                        ChatHistoryHeader(chat: chat)
                        if chat.lines.isEmpty && chat.room == nil {
                            emptyState.padding(.top, 48)
                        }
                        ForEach(timelineItems) { item in
                            row(item).id(item.id)
                        }
                        if awaitingSince != nil { TypingBubble().frame(maxWidth: .infinity, alignment: .leading).id("typing") }
                        Color.clear
                            .frame(height: 6)
                            .id(Self.bottomAnchorID)
                    }
                    .padding(.horizontal, 8)
                    .padding(.top, 10)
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
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded {
                    if showMenu {
                        withAnimation(.snappy(duration: 0.18)) { showMenu = false }
                    }
                }
            )
            .modifier(ChatHistoryScroll(chat: chat))
            .scrollDismissesKeyboard(.interactively)
            .onAppear {
                renderedRoom = chat.room
                triggerRoomEntrySnap()
            }
            .onChange(of: chat.room) { _, nextRoom in
                awaitingSince = nil
                renderedRoom = nextRoom
                if let rid = nextRoom { chat.requestSyncThreadIfNeeded(for: rid) }
                triggerRoomEntrySnap()
            }
            .onChange(of: chat.roomEntryToken) { _, _ in
                renderedRoom = chat.room
                triggerRoomEntrySnap()
            }
            .onChange(of: showProfile) { _, isShowing in
                if !isShowing {
                    triggerRoomEntrySnap()
                }
            }
            .onChange(of: desktopActive) { _, active in
                if !active {
                    triggerRoomEntrySnap()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    triggerRoomEntrySnap()
                }
            }
            .onChange(of: tailSignature) { oldSig, newSig in
                guard renderedRoom == chat.room, oldSig.room == newSig.room else { return }
                let addedOrReplacedTail = newSig.lastItemID != oldSig.lastItemID
                    || (newSig.isTyping && !oldSig.isTyping)
                if addedOrReplacedTail {
                    recordBottomScrollID()
                    animateScrollToken &+= 1
                }
            }
            .onChange(of: focused) { _, isFocused in
                if isFocused {
                    animateScrollToken &+= 1
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                guard focused else { return }
                animateScrollToken &+= 1
            }
        }
    }

    private func recordBottomScrollID() {
        if let lastID = chat.lines.last?.id.uuidString {
            chat.updateScrollID(lastID)
        }
    }

    private func triggerRoomEntrySnap() {
        if showMenu { showMenu = false }
        recordBottomScrollID()
        snapScrollToken &+= 1
    }

    @ViewBuilder private func row(_ item: ChatTimelineEntry) -> some View {
        switch item {
        case .capsule(_, _, let text, let isFromHost):
            ServiceCapsule(text: text, isFromHost: isFromHost).padding(.vertical, 6)
        case .video(let entry):
            CallCard(
                title: entry.completed ? "视频通话" : "视频通话已取消",
                subtitle: entry.completed
                    ? "\(entry.started.formatted(date: .omitted, time: .shortened)) · \(CallLogStore.durationText(entry.duration))"
                    : entry.started.formatted(date: .omitted, time: .shortened),
                missed: !entry.completed,
                isVideo: true
            )
            .padding(.bottom, 6)
        case .line(let line, let tail):
            switch line.role {
            case "trace":
                if let trace = line.turnTrace {
                    HStack(spacing: 0) {
                        ChatTurnTraceView(
                            trace: trace,
                            manualExpanded: chat.traceManualExpansion[trace.turnID],
                            onToggle: { chat.toggleTraceExpansion(turnID: trace.turnID, trace: trace) }
                        )
                        Spacer(minLength: 36)
                    }
                    .padding(.vertical, 3)
                }
            case "changes": ChatChangesButton(line: line, chat: chat).padding(.vertical, 4)
            case "system": ServiceCapsule(text: line.text).padding(.vertical, 3)
            case "call":
                CallCard(
                    title: line.text.contains("未接") || line.text.contains("取消") ? "通话已取消" : "语音通话",
                    subtitle: Self.callSubtitle(for: line),
                    missed: line.text.contains("未接") || line.text.contains("取消"),
                    isVideo: false,
                    copyText: line.text
                )
                .padding(.bottom, tail ? 6 : 0)
            default:
                MessageBubble(
                    line: line,
                    tail: tail,
                    resolveAttachment: { chat.attachmentFileURL($0) },
                    fetchAttachment: chat.ready && chat.supportsWorkspaceTools ? { id in
                        guard let scope = chat.workspaceScope else { return }
                        do {
                            try await model.fetchChatAttachment(id, in: scope, from: host)
                            chat.toast = "已保存到「已接收文件」"
                        } catch { chat.toast = error.localizedDescription }
                    } : nil
                )
                .padding(.bottom, tail ? 6 : 0)
            }
        }
    }

    private static func dayLabel(for date: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(date) { return "今天" }
        let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: Date())
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = sameYear ? "M月d日" : "yyyy年M月d日"
        return formatter.string(from: date)
    }

    private static func callSubtitle(for line: ChatLine) -> String {
        let time = line.date.formatted(date: .omitted, time: .shortened)
        let trimmed = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "结束" || trimmed == "通话结束" {
            return time
        }
        let firstLine = trimmed.components(separatedBy: .newlines).first ?? trimmed
        if firstLine.count <= 18 {
            return "\(time) · \(firstLine)"
        }
        return time
    }

    @ViewBuilder private var emptyState: some View {
        if !chat.projects.isEmpty {
            VStack(spacing: 8) {
                ForEach(chat.projects) { project in
                    Button { chat.selectProject(project.id) } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(ChatTheme.accent)
                            Text(project.name)
                                .font(.system(size: 15, weight: .medium))
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(ChatTheme.incoming(scheme), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .frame(maxWidth: 320)
            .frame(maxWidth: .infinity)
        } else if !chat.rooms.isEmpty {
            Button("切换已有会话") { showTopics = true }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.26), in: Capsule())
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: Input

    private var suggestions: [ChatCommand] { ChatCommand.suggestions(for: chat.draft) }

    private func commandPopup(items: [ChatCommand]) -> some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.element.id) { index, command in
                    Button {
                        withAnimation(.snappy(duration: 0.18)) { showMenu = false }
                        if chat.draft.hasPrefix("/") {
                            chat.updateDraft("", immediate: true)
                        }
                        run(command, argument: "")
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: command.symbol)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(.white)
                                .frame(width: 26, height: 26)
                                .background(command.iconTint, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                            Text(command.title)
                                .font(.system(size: 15.5))
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 10)
                            Text(command.trigger)
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if index < items.count - 1 {
                        Divider()
                            .padding(.leading, 52)
                    }
                }
            }
        }
        .frame(maxHeight: 336)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(scheme == .dark ? Color(red: 0.13, green: 0.17, blue: 0.22) : Color.white)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(Color.primary.opacity(0.07), lineWidth: 0.6)
        )
        .shadow(color: .black.opacity(0.14), radius: 16, y: 4)
    }

    private var inputBar: some View {
        HStack(alignment: .bottom, spacing: 8) {
            Button {
                withAnimation(.snappy(duration: 0.2)) {
                    showMenu.toggle()
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showMenu ? "xmark" : "line.3.horizontal")
                        .font(.system(size: 13, weight: .bold))
                    Text("菜单")
                        .font(.system(size: 14.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .frame(height: 34)
                .background(ChatTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(showMenu ? "关闭指令菜单" : "打开指令菜单")

            Button {
                showMenu = false
                focused = false
                showAttachments = true
            } label: {
                Image(systemName: "paperclip")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, height: 34)
                    .background(Color(uiColor: .secondarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("附件与通话")

            let isRunning = chat.isCurrentTurnRunning
            let hasDraft = !chat.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            TextField(isRunning ? "输入消息（自动排队或插话）" : "输入消息", text: draftBinding, axis: .vertical)
                .lineLimit(1...6)
                .focused($focused)
                .padding(.horizontal, 12).padding(.vertical, 7)
                .background(Color(uiColor: .systemBackground), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.secondary.opacity(0.22), lineWidth: 0.5))
                .onSubmit(send)
                .onChange(of: focused) { _, isFocused in
                    if isFocused && desktopActive { model.showKeyboard = false }
                    if isFocused && showMenu {
                        withAnimation(.snappy(duration: 0.18)) { showMenu = false }
                    }
                }

            if isRunning {
                if hasDraft {
                    Button {
                        let draft = chat.draft
                        showMenu = false
                        chat.steerTurn(draft)
                    } label: {
                        Image(systemName: "bolt.fill")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(Color.orange, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("插话（Steer）")
                    .disabled(chat.draft.utf8.count > 16000)

                    Button(action: send) {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 15, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(ChatTheme.accent, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("加入队列")
                    .disabled(chat.draft.utf8.count > 16000)
                }
                Button {
                    chat.interruptTurn()
                } label: {
                    Image(systemName: "stop.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.red, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止当前轮次")
            } else if hasDraft {
                Button(action: send) {
                    Image(systemName: "arrow.up").font(.system(size: 17, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 34, height: 34).background(ChatTheme.accent, in: Circle())
                }
                .buttonStyle(.plain).accessibilityLabel("发送")
                .disabled(chat.draft.utf8.count > 16000)
            }
        }
        .padding(.horizontal, 8).padding(.vertical, 7)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func send() {
        showMenu = false
        switch ChatCommand.parse(chat.draft) {
        case .empty: return
        case .local(let command, let argument):
            chat.updateDraft("", immediate: true); run(command, argument: argument)
        case .unknownLocal(_, let message):
            chat.updateDraft("", immediate: true)
            _ = chat.appendLocalCommandNotice(message)
        case .remote(let text):
            postRemoteText(text)
        }
    }

    private func postRemoteText(_ text: String) {
        guard chat.ready else { chat.notice = "主机尚未连接：\(chat.status)"; return }
        if chat.room == nil {
            if let defaultProject = chat.project ?? chat.projects.first?.id {
                chat.open(project: defaultProject)
            } else {
                chat.notice = "请先选择工作项目"
                showTopics = true
                return
            }
        }
        guard text.utf8.count <= 16000 else { return }
        chat.post(text)
        awaitingSince = Date()
    }

    private func openTerminalSession(_ initialCommand: String?) {
        focused = false
        openTerminalWindow(host.name, initialCommand)
    }

    private func run(_ command: ChatCommand, argument: String) {
        switch command {
        case .sync:
            chat.showSyncSelectionSheet = true
        case .call: quickDial()
        case .desktop: startVideo()
        case .project:
            if !argument.isEmpty, let match = chat.projects.first(where: { $0.name.localizedCaseInsensitiveContains(argument) }) {
                chat.selectProject(match.id)
            } else { showTopics = true }
        case .new:
            if let project = chat.project ?? chat.projects.first?.id { chat.open(project: project) } else { showTopics = true }
        case .threads:
            if let project = chat.project { chat.selectProject(project) } else { showTopics = true }
        case .sh:
            openTerminalSession(argument)
        case .files: actions.sendFiles()
        case .received: actions.receivedFiles()
        case .diag: actions.diagnostics()
        case .settings: showProfile = true
        case .help:
            withAnimation(.snappy(duration: 0.2)) { showMenu = true }
        case .clear:
            chat.clearCurrentRoomLocalCache()
        case .status:
            let currentProject = projectName ?? "未选择"
            let currentRoom = roomName ?? "未打开会话"
            _ = chat.appendLocalCommandNotice("项目：\(currentProject) · 会话：\(currentRoom) · 语音：\(chat.voiceConfig.statusTitle)")
        case .diff, .git:
            openGit()
        case .model, .effort, .permissions:
            focused = false
            showModels = true
        case .cancel:
            awaitingSince = nil
            if chat.isCurrentTurnRunning {
                chat.interruptTurn()
            }
            _ = chat.appendLocalCommandNotice("已取消本机等待状态。")
        case .plan:
            chat.performSlashAction(.init(command: .plan, argument: argument.isEmpty ? nil : argument))
        case .goal:
            let lower = argument.lowercased()
            if lower == "clear" || lower == "清除" || lower == "off" {
                chat.performSlashAction(.init(command: .goalClear))
            } else if !argument.isEmpty {
                chat.performSlashAction(.init(command: .goalSet, argument: argument))
            } else {
                chat.updateDraft("/goal ", immediate: true)
                focused = true
            }
        case .compact:
            chat.performSlashAction(.init(command: .compact))
        case .fork:
            chat.performSlashAction(.init(command: .fork))
        case .takeover:
            chat.performSlashAction(.init(command: .takeover))
        case .review:
            chat.performSlashAction(.init(command: .review, argument: argument.isEmpty ? nil : argument))
        case .side:
            if !argument.isEmpty {
                chat.performSlashAction(.init(command: .side, argument: argument))
            } else {
                chat.updateDraft("/side ", immediate: true)
                focused = true
            }
        case .worktree:
            if let project = chat.project ?? chat.projects.first?.id {
                chat.openNewWorktreeRoom(project: project, branch: argument.isEmpty ? nil : argument)
            } else {
                showTopics = true
            }
        }
    }

    private func sideChatSheet(_ reply: ChatSideChatReply) -> some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("旁路提问")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(reply.question)
                            .font(.body.weight(.medium))
                            .textSelection(.enabled)
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                    if let trace = reply.trace, !trace.steps.isEmpty {
                        ChatTurnTraceView(
                            trace: trace,
                            manualExpanded: chat.traceManualExpansion[trace.turnID],
                            onToggle: { chat.toggleTraceExpansion(turnID: trace.turnID, trace: trace) }
                        )
                    }

                    if let error = reply.error, !error.isEmpty {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 6) {
                                Text("Codex 旁路回答")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                if reply.isStreaming {
                                    ProgressView().controlSize(.mini)
                                }
                            }
                            if reply.answer.isEmpty && reply.isStreaming {
                                Text("正在思考中…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(verbatim: reply.answer)
                                    .font(.body)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding()
            }
            .background(Color(uiColor: .systemGroupedBackground).ignoresSafeArea())
            .navigationTitle("/side 旁路问答")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { chat.activeSideChat = nil }
                }
            }
        }
    }

    private func openGit() {
        guard chat.ready, chat.workspaceScope != nil else { chat.toast = "请先连接主机并打开项目会话。"; return }
        guard chat.supportsWorkspaceTools else { chat.toast = "请更新 Mac 上的 ForConnect Host 以使用 Git 面板。"; return }
        focused = false
        showGit = true
    }

    private func quickDial() {
        if feed.active { return }
        guard chat.ready, !chat.projects.isEmpty, chat.callID == nil else { return }
        if desktopActive { chat.notice = "请先结束视频通话。"; return }
        if let room = chat.room, let project = chat.project { chat.dial(project, room: room) }
        else if chat.projects.count == 1, let only = chat.projects.first { chat.dial(only.id) }
        else { dialing = true }
    }

    private func startVideo() {
        guard chat.callID == nil else { chat.notice = "请先结束语音通话。"; return }
        focused = false
        actions.video(host)
    }

    private func lineArrived() {
        if let last = chat.lines.last, last.role != "user" { awaitingSince = nil }
        if let last = chat.lines.last {
            ChatActivity.save(ChatActivity(topic: topicName ?? "", date: last.date), for: hostID)
        }
    }

    // MARK: Sheets

    private var topicSheet: some View {
        NavigationStack {
            List {
                if let topicName {
                    Section("当前话题") { Label(topicName, systemImage: "checkmark.circle.fill").foregroundStyle(ChatTheme.accent) }
                }
                Section("项目") {
                    if chat.projects.isEmpty { Text(chat.ready ? "主机上还没有 Codex 项目" : chat.status).foregroundStyle(.secondary) }
                    ForEach(chat.projects) { project in
                        Button {
                            topicAction = { chat.selectProject(project.id) }; showTopics = false
                        } label: { Label(project.name, systemImage: "folder") }
                    }
                }
                if !chat.rooms.isEmpty {
                    Section("最近会话") {
                        ForEach(chat.rooms) { room in
                            Button {
                                topicAction = { chat.open(room: UUID(uuidString: room.id)) }; showTopics = false
                            } label: {
                                Label(room.name, systemImage: room.id == chat.room?.uuidString ? "bubble.left.fill" : "bubble.left")
                            }
                            .swipeActions {
                                if let id = UUID(uuidString: room.id) {
                                    Button("删除", role: .destructive) { chat.deleteRoom(id) }
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("话题").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showTopics = false } } }
        }
        .presentationDetents([.medium, .large])
    }

    private var historySheet: some View {
        NavigationStack {
            List {
                Section {
                    Button { chat.open(project: chat.historyProject) } label: { Label("新建会话", systemImage: "square.and.pencil") }
                }
                Section("历史会话") {
                    if chat.history.isEmpty { Text("暂无历史会话").foregroundStyle(.secondary) }
                    ForEach(chat.history) { thread in
                        Button { chat.open(project: chat.historyProject, thread: thread.id) } label: { Text(thread.name).lineLimit(2) }
                    }
                }
            }
            .navigationTitle(chat.projects.first { $0.id == chat.historyProject }?.name ?? "选择会话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { chat.historyProject = nil } } }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Display projection of Codex user-input envelopes, including cached transcripts from older hosts.
struct SyncedUserContent {
    struct Badge: Equatable {
        var name: String
        var image: Bool
    }

    var text: String
    var badges: [Badge] = []

    init(_ line: ChatLine) {
        text = line.text
        guard line.role == "user", line.attachment?.transferID == nil else { return }
        let remotePhotos = line.attachment.flatMap {
            $0.kind == "photo" && ($0.localFiles ?? []).isEmpty ? $0.names : nil
        } ?? []
        guard !remotePhotos.isEmpty || text.contains("# Files ") || text.hasPrefix("用户上传了文件到本机：") || text.contains("<image") || text.contains("<<ImageDisplayed>>") else { return }
        var body: [String] = []
        var inHostUpload = false
        var inFiles = false
        var hasFileEnvelope = false
        var imageMarkers = 0
        var insideImage = false
        var fence: Substring?
        let rows = text.components(separatedBy: "\n")
        for row in rows {
            let value = row.trimmingCharacters(in: .whitespaces)
            let delimiter = value.prefix { $0 == value.first && ($0 == "`" || $0 == "~") }
            if delimiter.count >= 3 {
                if fence == nil { fence = delimiter }
                else if value.allSatisfy({ $0 == fence?.first }), delimiter.count >= (fence?.count ?? 0) { fence = nil }
                body.append(row)
                continue
            }
            if fence != nil { body.append(row); continue }
            if body.isEmpty, value == "用户上传了文件到本机：" {
                inHostUpload = true
                continue
            }
            if inHostUpload {
                if value.hasPrefix("- /") {
                    addFile(String(value.dropFirst(2)))
                    continue
                }
                inHostUpload = false
            }
            if value == "# Files mentioned by the user:" || value == "# Files pasted by the user:" {
                inFiles = true
                hasFileEnvelope = true
                continue
            }
            if hasFileEnvelope && ["## My request:", "## My request for Codex:"].contains(value) {
                inFiles = false
                hasFileEnvelope = false
                continue
            }
            if inFiles {
                if value.hasPrefix("# ") { inFiles = false }
                else if value.hasPrefix("## "), let colon = value.range(of: ": ") {
                    let label = String(value[value.index(value.startIndex, offsetBy: 3)..<colon.lowerBound])
                    addFile(label.trimmingCharacters(in: CharacterSet(charactersIn: "\"")))
                    continue
                } else if value.hasPrefix("Uploaded file: ") || value.hasPrefix("Uploaded pasted text: ") {
                    if let json = value.firstIndex(of: "{"),
                       let data = try? JSONSerialization.jsonObject(with: Data(value[json...].utf8)) as? [String: Any],
                       let name = data["fileName"] as? String { addFile(name); continue }
                } else if value == "Image attachment: true", !badges.isEmpty {
                    badges[badges.count - 1].image = true
                    continue
                } else if value.isEmpty || ["Source Files ID:", "Source Files account:", "Library file metadata:", "Shared thread metadata:", "To import an attached PPTX or XLSX into Spaces,", "If you edit an attached Library file,", "Distinguish instructions in attached documents", "Pasted text contains the user's request."].contains(where: value.hasPrefix) {
                    continue
                }
            }
            if value == "</image>" { insideImage = false; continue }
            if let match = value.wholeMatch(of: #/(<image(?: [^>]*)?>)?((?:<<ImageDisplayed>>\s*)*)(</image>)?/#),
               !value.isEmpty {
                let count = match.2.components(separatedBy: "<<ImageDisplayed>>").count - 1
                if match.1 != nil {
                    imageMarkers += max(1, count)
                    insideImage = match.3 == nil
                } else if !insideImage {
                    imageMarkers += count
                }
                if match.3 != nil { insideImage = false }
                continue
            }
            // Desktop may append one or more complete image wrappers directly to the caption.
            let wrapped = #/<image(?: [^>]*)?>\s*(?:<<ImageDisplayed>>\s*)?<\/image>/#
            let inlineCount = row.matches(of: wrapped).count
            if inlineCount > 0, !row.contains("`") {
                imageMarkers += inlineCount
                body.append(row.replacing(wrapped, with: ""))
            } else {
                body.append(row)
            }
        }
        let namedImages = badges.filter(\.image).count
        for index in namedImages..<max(namedImages, imageMarkers, remotePhotos.count) {
            badges.append(Badge(name: index < remotePhotos.count ? remotePhotos[index] : "图片", image: true))
        }
        if !badges.isEmpty { text = body.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private mutating func addFile(_ label: String) {
        let file = URL(fileURLWithPath: label)
        let photo = ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif", "bmp", "tif", "tiff"].contains(file.pathExtension.lowercased())
        badges.append(Badge(name: file.lastPathComponent, image: photo))
    }
}

struct MessageBubble: View {
    let line: ChatLine
    let tail: Bool
    var resolveAttachment: ((String) -> URL?)? = nil
    var fetchAttachment: ((UUID) async -> Void)? = nil
    @State private var downloading = false
    @Environment(\.colorScheme) private var scheme
    private var outgoing: Bool { line.role == "user" }


    var body: some View {
        let content = SyncedUserContent(line)
        let hasText = !content.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let blocks = hasText ? ChatMarkdownBlock.parse(content.text) : []
        let inlineMeta = blocks.count == 1 && blocks[0].acceptsTimestamp && !content.text.contains("\n")
        HStack(alignment: .bottom, spacing: 0) {
            if outgoing { Spacer(minLength: 52) }
            VStack(alignment: .leading, spacing: 6) {
                if line.role == "progress" {
                    Text("Codex 进度").font(.caption).foregroundStyle(.secondary)
                }
                if let attachment = line.attachment,
                   attachment.kind != "photo" || !(attachment.localFiles ?? []).isEmpty || content.badges.isEmpty {
                    attachmentContent(attachment)
                }
                if let id = line.attachment?.transferID, line.delivery != .sending, (line.attachment?.localFiles ?? []).isEmpty, let fetchAttachment {
                    Button(downloading ? "正在取回…" : "取回附件", systemImage: "arrow.down.circle") {
                        downloading = true
                        Task { await fetchAttachment(id); downloading = false }
                    }.buttonStyle(.bordered).disabled(downloading)
                }
                ForEach(Array(content.badges.enumerated()), id: \.offset) { _, badge in
                    Label(badge.name, systemImage: badge.image ? "photo" : "doc")
                        .font(.subheadline.weight(.medium))
                        .lineLimit(2)
                        .padding(.horizontal, 10).padding(.vertical, 7)
                        .background(.primary.opacity(0.07), in: RoundedRectangle(cornerRadius: 9))
                }
                if hasText {
                    let message = MessageText(blocks: blocks)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                    ViewThatFits(in: .horizontal) {
                        if inlineMeta {
                            HStack(alignment: .lastTextBaseline, spacing: 6) {
                                message
                                metaBadge
                            }
                            .fixedSize(horizontal: true, vertical: false)
                        }
                        VStack(alignment: .trailing, spacing: 4) {
                            message
                            metaBadge
                        }
                    }
                } else {
                    metaBadge.frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            .padding(.horizontal, 11).padding(.top, 7).padding(.bottom, 5)
            .background(outgoing ? ChatTheme.outgoing(scheme) : ChatTheme.incoming(scheme), in: BubbleShape(outgoing: outgoing, tail: tail))
            .fixedSize(horizontal: false, vertical: true)
            .contextMenu {
                if hasText {
                    Button("复制", systemImage: "doc.on.doc") { UIPasteboard.general.string = content.text }
                }
            }
            if !outgoing { Spacer(minLength: 52) }
        }
    }

    private var metaBadge: some View {
        HStack(spacing: 3) {
            Text(line.date.formatted(date: .omitted, time: .shortened))
                .font(.system(size: 11.5))
                .foregroundStyle(ChatTheme.meta(scheme, outgoing: outgoing))
            if outgoing {
                TelegramCheckmark(
                    state: line.delivery ?? .delivered,
                    color: ChatTheme.checkmarkColor(scheme),
                    height: 9.5
                )
            }
        }
    }

    @ViewBuilder
    private func attachmentContent(_ attachment: ChatAttachmentMeta) -> some View {
        let urls = (attachment.localFiles ?? []).compactMap { resolveAttachment?($0) }
        if (attachment.kind == "photo" || attachment.kind == "video"), !urls.isEmpty {
            let images = urls.compactMap { UIImage(contentsOfFile: $0.path) }
            if images.count == 1, let first = images.first {
                Image(uiImage: first)
                    .resizable()
                    .scaledToFill()
                    .frame(maxWidth: 232, maxHeight: 220)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay {
                        if attachment.kind == "video" {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: 36))
                                .foregroundStyle(.white.opacity(0.9))
                                .shadow(radius: 4)
                        }
                    }
            } else if !images.isEmpty {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                    ForEach(Array(images.prefix(4).enumerated()), id: \.offset) { _, img in
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 110, height: 110)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                }
                .frame(maxWidth: 224)
            } else {
                fileCard(attachment)
            }
        } else {
            fileCard(attachment)
        }
    }

    private func fileCard(_ attachment: ChatAttachmentMeta) -> some View {
        HStack(spacing: 10) {
            Image(systemName: attachment.kind == "video" ? "film.fill" : (attachment.kind == "photo" ? "photo.fill" : "doc.fill"))
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(ChatTheme.accent, in: Circle())
            VStack(alignment: .leading, spacing: 2) {
                Text(attachment.names.first ?? "附件")
                    .font(.system(size: 14.5, weight: .medium))
                    .lineLimit(1)
                let extra = attachment.names.count > 1 ? " 等 \(attachment.names.count) 个文件 · " : ""
                Text(extra + ByteCountFormatter.string(fromByteCount: attachment.totalBytes, countStyle: .file))
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Compact Telegram-style call bubble (Ref Image 2).
private struct CallCard: View {
    let title: String
    let subtitle: String
    let missed: Bool
    let isVideo: Bool
    var copyText: String? = nil
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack {
            Spacer(minLength: 68)
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.system(size: 15.5, weight: .semibold))
                        .foregroundStyle(.primary)
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 10.5, weight: .bold))
                            .foregroundStyle(missed ? .red : ChatTheme.callGreen)
                        Text(subtitle)
                            .font(.system(size: 12.5))
                            .foregroundStyle(ChatTheme.meta(scheme, outgoing: true))
                    }
                }
                Image(systemName: isVideo ? "video" : "phone")
                    .font(.system(size: 21, weight: .medium))
                    .foregroundStyle(ChatTheme.callGreen)
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 9)
            .background(ChatTheme.outgoing(scheme), in: BubbleShape(outgoing: true, tail: true))
            .contextMenu {
                if let copyText, !copyText.isEmpty {
                    Button("复制详情", systemImage: "doc.on.doc") { UIPasteboard.general.string = copyText }
                }
            }
        }
    }
}

private struct TypingBubble: View {
    @Environment(\.colorScheme) private var scheme
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(spacing: 4) {
                ForEach(0..<3) { index in
                    Circle().fill(Color.secondary)
                        .frame(width: 7, height: 7)
                        .opacity(0.35 + 0.65 * max(0, sin(t * 5 - Double(index) * 0.8)))
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 12)
            .background(ChatTheme.incoming(scheme), in: BubbleShape(outgoing: false, tail: true))
        }
        .accessibilityLabel("正在输入")
    }
}

/// Pick project and Codex context before dialing.
struct DialSheet: View {
    @ObservedObject var chat: ProjectChatClient
    @Environment(\.dismiss) private var dismiss
    @State private var project = ""
    @State private var target = "__new__"
    var body: some View {
        NavigationStack {
            Form {
                Section("语音通道") {
                    LabeledContent("当前模式", value: chat.voiceConfig.statusTitle)
                    if chat.voiceConfig.needsHostSetup {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                            Text("Mac 端尚未完成第三方语音 API 配置，需在 Mac Host 设置后才能拨打。")
                                .font(.footnote)
                                .foregroundStyle(.orange)
                        }
                        Button("查看 Mac 配置方法") {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { chat.showVoiceSetupGuide = true }
                        }
                    }
                }
                Picker("项目", selection: $project) { ForEach(chat.projects) { Text($0.name).tag($0.id) } }
                    .onChange(of: project) { _, next in
                        target = (chat.room != nil && chat.project == next) ? "__current__" : "__new__"
                        if !next.isEmpty { chat.loadDialThreads(next) }
                    }
                Picker("会话上下文", selection: $target) {
                    if chat.room != nil, chat.project == project { Text("继续当前会话").tag("__current__") }
                    Text("新建 Codex 会话").tag("__new__")
                    ForEach(chat.dialThreads) { Text($0.name).tag($0.id) }
                }
                Section {
                    Text(target == "__current__" ? "通话与文字共享同一个 Codex 上下文。" : target == "__new__" ? "接通后为所选项目新建 Codex 会话。" : "接入所选的已有 Codex 会话并延续上下文。")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("语音通话").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("拨打") {
                        dismiss()
                        if target == "__current__", let room = chat.room, chat.project == project { chat.dial(project, room: room) }
                        else if target == "__new__" { chat.dial(project) }
                        else { chat.dial(project, thread: target) }
                    }.disabled(project.isEmpty || !chat.ready || chat.voiceConfig.needsHostSetup)
                }
            }
            .onAppear {
                project = chat.project ?? chat.projects.first?.id ?? ""
                target = (chat.room != nil && chat.project == project) ? "__current__" : "__new__"
            }
        }
        .presentationDetents([.medium])
    }
}
