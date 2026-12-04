import SwiftUI
import UniformTypeIdentifiers
import ForConnectCore

/// Home chat list: displays the active Host's live connection status at the top
/// (with secondary Host switcher sheet) and flattens synced `Project > Session`
/// conversations below with per-project and global collapse controls.
struct HostListView: View {
    @Environment(\.openTerminalWindow) private var openTerminalWindow
    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    @ObservedObject var log: CallLogStore
    @Binding var selection: String?
    var actions: ChatRoomActions
    var openSession: () -> Void
    var pairingCode: () -> Void
    var recentCalls: () -> Void

    @State private var searchText = ""
    @State private var showHostSwitcher = false
    @State private var showHostProfile = false
    @State private var pendingDeleteHost: SavedHost?

    private var activeHost: SavedHost? {
        if let selection, let matched = model.hosts.first(where: { $0.hostID == selection }) {
            return matched
        }
        if let currentID = model.chatHost, let matched = model.hosts.first(where: { $0.hostID == currentID }) {
            return matched
        }
        return model.hosts.first(where: { $0.hostID != nil }) ?? model.hosts.first
    }

    private var isHostOnline: Bool {
        guard let hid = activeHost?.hostID else { return false }
        return chat.hostID == hid && chat.ready
    }

    private var hostStatusSubtitle: String {
        guard activeHost != nil else { return "点击配对 Mac" }
        if isHostOnline { return "在线" }
        let trimmed = chat.status.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "离线" : trimmed
    }

    private var filteredGroups: [ProjectSessionGroup] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return chat.projectGroups }
        return chat.projectGroups.compactMap { group in
            var result = group
            result.isCollapsed = false
            if !group.projectName.localizedCaseInsensitiveContains(query) {
                result.sessions = group.sessions.filter { session in
                    session.title.localizedCaseInsensitiveContains(query)
                        || session.previewText?.localizedCaseInsensitiveContains(query) == true
                }
                if result.sessions.isEmpty { return nil }
            }
            return result
        }
    }

    var body: some View {
        Group {
            if model.hosts.isEmpty {
                noPairedHostView
            } else {
                sessionListBody
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                hostHeaderButton
            }
            if activeHost != nil {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if !chat.projectGroups.isEmpty {
                        Button {
                            withAnimation(.snappy(duration: 0.2)) {
                                chat.toggleAllProjectsCollapsed()
                            }
                        } label: {
                            Image(systemName: chat.areAllProjectsCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
                                .font(.system(size: 15, weight: .medium))
                        }
                        .accessibilityLabel(chat.areAllProjectsCollapsed ? "展开全部会话" : "折叠为仅显示项目")
                    }

                    Menu {
                        Button("同步项目与会话…", systemImage: "arrow.triangle.2.circlepath") {
                            chat.openSyncManagement(initial: false)
                        }
                        if let firstProject = chat.project ?? chat.projectGroups.first?.projectID ?? chat.projects.first?.id {
                            Button("新建会话", systemImage: "square.and.pencil") {
                                chat.open(project: firstProject)
                                openSession()
                            }
                        }
                        Divider()
                        Button("主机设置与语音说明", systemImage: "slider.horizontal.3") {
                            showHostProfile = true
                        }
                        Divider()
                        Button("切换或添加主机…", systemImage: "desktopcomputer") {
                            showHostSwitcher = true
                        }
                        Button("最近通话", systemImage: "clock.arrow.circlepath", action: recentCalls)
                        Button("已接收的文件", systemImage: "tray.and.arrow.down") { actions.receivedFiles() }
                        Button("网络诊断", systemImage: "network") { actions.diagnostics() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 17, weight: .medium))
                    }
                    .accessibilityLabel("更多操作")
                }
            }
        }
        .navigationDestination(isPresented: $showHostProfile) {
            if let host = activeHost {
                BotProfileView(
                    model: model,
                    chat: chat,
                    log: log,
                    host: host,
                    actions: actions,
                    openTerminal: { openTerminalWindow(host.name, nil) },
                    openTopic: { pid in
                        showHostProfile = false
                        chat.open(project: pid)
                        openSession()
                    },
                    openRoomSession: { rid in
                        showHostProfile = false
                        chat.open(room: rid)
                        openSession()
                    }
                )
            }
        }
        .terminalSheet(chat, isPresented: $showHostSwitcher) {
            HostSwitcherSheet(
                model: model,
                chat: chat,
                selection: $selection,
                actions: actions,
                pairingCode: {
                    showHostSwitcher = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        pairingCode()
                    }
                },
                openHostProfile: {
                    showHostSwitcher = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                        showHostProfile = true
                    }
                }
            )
        }
        .alert(
            "删除配对主机？",
            isPresented: Binding(
                get: { pendingDeleteHost != nil },
                set: { if !$0 { pendingDeleteHost = nil } }
            ),
            presenting: pendingDeleteHost
        ) { target in
            Button("删除配对", role: .destructive) {
                pendingDeleteHost = nil
                actions.forget(target)
            }
            Button("取消", role: .cancel) {
                pendingDeleteHost = nil
            }
        } message: { target in
            Text("将删除与「\(target.name)」的配对凭据和本机缓存，再次连接需重新扫码配对。")
        }
    }

    private var hostHeaderButton: some View {
        Button {
            showHostSwitcher = true
        } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(isHostOnline ? ChatTheme.online : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 0.5) {
                    HStack(spacing: 4) {
                        Text(activeHost?.name ?? "未配对主机")
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    Text(hostStatusSubtitle)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(isHostOnline ? ChatTheme.online : .secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color(uiColor: .secondarySystemFill), in: Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("当前主机 \(activeHost?.name ?? "未选择")，状态 \(hostStatusSubtitle)，点击切换主机")
    }

    private var noPairedHostView: some View {
        ContentUnavailableView {
            Label("配对你的 Mac", systemImage: "laptopcomputer.and.iphone")
        } description: {
            Text("扫码或输入配对码连接 Mac 后，即可按项目与会话同步 Codex 聊天并拨打项目电话。")
        } actions: {
            Button("扫描配对二维码") { actions.scan() }
            Button("输入配对码", action: pairingCode)
        }
    }

    private var sessionListBody: some View {
        List {
            Section {
                searchBar
                    .listRowInsets(EdgeInsets(top: 4, leading: 14, bottom: 8, trailing: 14))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)

                if let error = model.error {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.circle.fill")
                        Text(error)
                        Spacer()
                    }
                    .font(.footnote)
                    .foregroundStyle(.orange)
                    .listRowSeparator(.hidden)
                }
            }

            if chat.projectGroups.isEmpty {
                Section {
                    emptySessionsCard
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            } else if filteredGroups.isEmpty {
                Section {
                    ContentUnavailableView.search(text: searchText)
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                }
            } else {
                ForEach(filteredGroups) { group in
                    projectHeaderRow(group)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 10))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color(uiColor: .secondarySystemBackground))
                        .swipeActions(edge: .leading) {
                            pinButton(group.isPinned, noun: "项目") { chat.toggleProjectPin(group.id) }
                        }

                    if !group.isCollapsed {
                        if group.sessions.isEmpty {
                            Button {
                                chat.open(project: group.projectID)
                                openSession()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: "plus.bubble")
                                        .font(.system(size: 15))
                                        .foregroundStyle(ChatTheme.accent)
                                    Text("在 \(group.projectName) 中新建第一个会话")
                                        .font(.system(size: 14.5))
                                        .foregroundStyle(.secondary)
                                    Spacer()
                                }
                                .padding(.leading, 18)
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                        } else {
                            ForEach(group.sessions) { item in
                                sessionRow(item)
                                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                                    .alignmentGuide(.listRowSeparatorLeading) { _ in 62 }
                                    .swipeActions(edge: .leading) {
                                        pinButton(item.isPinned, noun: "会话") { chat.toggleRoomPin(item.id) }
                                    }
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            chat.excludeAndDeleteRoom(item.roomID)
                                        } label: {
                                            Label("移除", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable {
            chat.requestSyncCatalog(includeAll: !chat.hasCompletedInitialSync)
        }
    }

    private var emptySessionsCard: some View {
        VStack(spacing: 14) {
            Image(systemName: chat.hasCompletedInitialSync ? "folder.badge.plus" : "arrow.triangle.2.circlepath.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(ChatTheme.accent)
            Text(chat.hasCompletedInitialSync ? "尚未同步任何项目会话" : (isHostOnline ? "选择要同步的 Mac 项目与会话" : "正在连接主机同步会话目录…"))
                .font(.system(size: 17, weight: .semibold))
            Text("你可以从 Mac 主机勾选需要同步过来的 Project 与历史 Session，列表将按 Project > Session 两级扁平化展开。")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)
            Button {
                chat.openSyncManagement(initial: !chat.hasCompletedInitialSync)
            } label: {
                Text("选择同步项目与会话")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 9)
                    .background(ChatTheme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!isHostOnline && chat.syncCandidateNodes.isEmpty && chat.projects.isEmpty)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
    }

    private func pinButton(_ pinned: Bool, noun: String, action: @escaping () -> Void) -> some View {
        Button(pinned ? "取消置顶" : "置顶" + noun, systemImage: pinned ? "pin.slash" : "pin", action: action)
            .tint(ChatTheme.accent)
    }

    private func projectHeaderRow(_ group: ProjectSessionGroup) -> some View {
        HStack(spacing: 10) {
            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    chat.toggleProjectCollapsed(group.projectID)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .foregroundStyle(ChatTheme.accent)
                    Text(group.projectName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if group.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.caption2)
                            .accessibilityLabel("已置顶")
                    }
                    Text(group.sessions.count.formatted())
                        .font(.caption.monospacedDigit())
                    Image(systemName: group.isCollapsed ? "chevron.right" : "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                    Spacer(minLength: 4)
                }
                .foregroundStyle(.secondary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                chat.open(project: group.projectID)
                openSession()
            } label: {
                Image(systemName: "square.and.pencil")
                    .font(.body)
                    .frame(width: 44, height: 44)
                    .foregroundStyle(ChatTheme.accent)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("在 \(group.projectName) 中新建会话")
        }
        .contextMenu {
            pinButton(group.isPinned, noun: "项目") { chat.toggleProjectPin(group.id) }
            Button("新建会话", systemImage: "square.and.pencil") {
                chat.open(project: group.projectID)
                openSession()
            }
            Button(group.isCollapsed ? "展开项目会话" : "折叠项目会话", systemImage: group.isCollapsed ? "chevron.down" : "chevron.up") {
                chat.toggleProjectCollapsed(group.projectID)
            }
            Divider()
            Button("取消同步此项目", systemImage: "folder.badge.minus", role: .destructive) {
                chat.unsyncProject(group.projectID)
            }
        }
    }

    private func sessionRow(_ item: SessionRowItem) -> some View {
        let isSelected = chat.room == item.roomID
        return Button {
            chat.open(room: item.roomID)
            openSession()
        } label: {
            HStack(spacing: 12) {
                Circle()
                    .fill(LinearGradient(colors: ChatTheme.avatarColors(item.id.uuidString),
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    .frame(width: 50, height: 50)
                    .overlay {
                        Text(verbatim: String(item.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased())
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: item.title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        if item.updatedAt != .distantPast {
                            Text(ChatActivity.timeText(item.updatedAt))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .fixedSize()
                        }
                    }

                    HStack(alignment: item.isRunning ? .center : .top, spacing: 5) {
                        if item.isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(ChatTheme.accent)
                            Text(verbatim: item.runningStatusText.flatMap { $0.isEmpty ? nil : $0 } ?? "正在运行…")
                                .foregroundStyle(ChatTheme.accent)
                                .lineLimit(1)
                        } else {
                            if item.isDraft {
                                Text("草稿").foregroundStyle(.red)
                            } else if item.isOutgoing {
                                TelegramCheckmark(state: item.delivery ?? .delivered, color: ChatTheme.accent, height: 10)
                                    .padding(.top, 4)
                            }
                            Text(verbatim: item.previewText.flatMap { $0.isEmpty ? nil : $0 }
                                 ?? (item.threadID == nil ? "发送第一条消息" : "打开历史会话"))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        Spacer(minLength: 0)
                        if item.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("已置顶")
                        }
                    }
                    .font(.subheadline)
                }
            }
            .padding(.vertical, 8)
            .frame(minHeight: 78)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(isSelected ? ChatTheme.accent.opacity(0.055) : Color(uiColor: .systemBackground))
        .contextMenu {
            pinButton(item.isPinned, noun: "会话") { chat.toggleRoomPin(item.id) }
        }
    }

    private var searchBar: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
            TextField("搜索项目或会话", text: $searchText)
                .font(.system(size: 15.5))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 42)
        .background(Color(uiColor: .secondarySystemFill), in: RoundedRectangle(cornerRadius: 14))
    }
}

// MARK: - Secondary Host Switcher Sheet

struct HostSwitcherSheet: View {
    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    @Binding var selection: String?
    var actions: ChatRoomActions
    var pairingCode: () -> Void
    var openHostProfile: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var pendingDeleteHost: SavedHost?

    var body: some View {
        NavigationStack {
            List {
                Section("已配对主机") {
                    ForEach(model.hosts) { host in
                        let isCurrent = host.hostID != nil && (host.hostID == selection || host.hostID == model.chatHost)
                        let online = isCurrent && chat.ready
                        Button {
                            if let hid = host.hostID {
                                selection = hid
                                _ = model.openChat(hid)
                            }
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                BotAvatar(name: host.name, hardwareModel: host.hardwareModel, size: 42, online: online)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(host.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(.primary)
                                    Text(isCurrent ? (online ? "当前主机 · 在线" : "当前主机 · \(chat.status)") : "点击切换到这台主机")
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(online ? ChatTheme.online : .secondary)
                                }
                                Spacer()
                                if isCurrent {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(ChatTheme.accent)
                                }
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                pendingDeleteHost = host
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }

                if model.hosts.contains(where: { $0.hostID == selection || $0.hostID == model.chatHost }) {
                    Section("当前主机") {
                        Button {
                            openHostProfile()
                        } label: {
                            Label("主机详情与设置", systemImage: "slider.horizontal.3")
                        }
                        Button {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                chat.openSyncManagement(initial: false)
                            }
                        } label: {
                            Label("管理同步的 Project 与 Session", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                }

                Section("添加新主机") {
                    Button {
                        dismiss()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                            actions.scan()
                        }
                    } label: {
                        Label("扫描 Mac 配对二维码", systemImage: "qrcode.viewfinder")
                    }
                    Button {
                        pairingCode()
                    } label: {
                        Label("手动输入配对码", systemImage: "link.badge.plus")
                    }
                }
            }
            .navigationTitle("切换与管理主机")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .alert(
                "删除配对主机？",
                isPresented: Binding(
                    get: { pendingDeleteHost != nil },
                    set: { if !$0 { pendingDeleteHost = nil } }
                ),
                presenting: pendingDeleteHost
            ) { target in
                Button("删除配对", role: .destructive) {
                    pendingDeleteHost = nil
                    actions.forget(target)
                }
                Button("取消", role: .cancel) { pendingDeleteHost = nil }
            } message: { target in
                Text("将删除与「\(target.name)」的配对凭据与本机会话缓存。")
            }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: - Initial & Manual Sync Selection Sheet

struct SyncSelectionSheet: View {
    @ObservedObject var chat: ProjectChatClient
    @Environment(\.dismiss) private var dismiss
    @State private var selectedProjects: Set<String> = []
    @State private var excludedThreads: Set<String> = []
    @State private var expandedProjects: Set<String> = []
    @State private var didSeedSelection = false

    private var nodes: [CatalogProjectNode] {
        if !chat.syncCandidateNodes.isEmpty {
            return chat.syncCandidateNodes
        }
        return chat.projects.map {
            CatalogProjectNode(projectID: $0.id, name: $0.name, sessions: [])
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Text(chat.isInitialSyncSelection
                             ? "首次配对成功！请选择需要同步到本机的项目与历史会话。"
                             : "勾选要展示在主页聊天列表中的项目与历史会话。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Spacer(minLength: 8)
                    }
                    if !nodes.isEmpty {
                        HStack(spacing: 16) {
                            Button("全选") {
                                selectedProjects = Set(nodes.map(\.projectID))
                                excludedThreads.removeAll()
                            }
                            .font(.subheadline.weight(.medium))
                            Button("全不选") {
                                selectedProjects.removeAll()
                                excludedThreads.removeAll()
                            }
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            Spacer()
                            Text("已选 \(selectedProjects.count)/\(nodes.count) 个项目")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }

                if nodes.isEmpty {
                    Section {
                        HStack(spacing: 10) {
                            if chat.receivedFullCatalog {
                                Text("Mac 上暂无可同步的项目。").foregroundStyle(.secondary)
                            } else if chat.ready {
                                ProgressView()
                                Text("正在从 Mac 读取 Codex 项目与会话目录…")
                                    .foregroundStyle(.secondary)
                            } else {
                                Image(systemName: "wifi.slash")
                                    .foregroundStyle(.secondary)
                                Text("主机当前离线，连接后可拉取完整项目列表。")
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 8)
                    }
                } else {
                    ForEach(nodes) { node in
                        Section {
                            projectSelectionHeader(node)
                            if expandedProjects.contains(node.projectID) {
                                if node.sessions.isEmpty {
                                    Text("该项目暂无历史会话，勾选后可直接在主页新建会话")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .padding(.leading, 28)
                                } else {
                                    ForEach(node.sessions) { session in
                                        sessionSelectionRow(projectID: node.projectID, session: session)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .disabled(chat.initialSyncProgress != nil)
            .overlay {
                if let progress = chat.initialSyncProgress {
                    VStack(spacing: 16) {
                        ProgressView()
                        Text(progress).font(.headline)
                        Text("请保持当前页面打开，所选会话的历史和配置将保存到本机。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(uiColor: .systemGroupedBackground))
                }
            }
            .navigationTitle(chat.isInitialSyncSelection ? "选择同步项目与会话" : "管理同步范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !chat.isInitialSyncSelection {
                        Button("取消") { dismiss() }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(chat.isInitialSyncSelection ? "开始同步" : "保存") {
                        chat.applySyncSelection(
                            projectIDs: selectedProjects,
                            excludedThreadIDs: excludedThreads
                        )
                    }
                    .fontWeight(.semibold)
                    .disabled(chat.initialSyncProgress != nil || (!chat.hasCompletedInitialSync && (!chat.ready || !chat.receivedFullCatalog)))
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let error = chat.initialSyncError {
                    VStack {
                        Text(error).foregroundStyle(.red)
                        Button("重新获取目录") { chat.requestSyncCatalog(includeAll: true) }
                            .disabled(!chat.ready)
                    }.padding()
                } else if chat.initialSyncProgress == nil {
                    Text("已勾选项目后续在 Mac 新建的会话会自动追新；新项目需在此手动勾选。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(.bar)
                }
            }
            .onAppear { seedSelectionIfNeeded() }
            .onChange(of: nodes.map(\.projectID)) { _, _ in seedSelectionIfNeeded() }
            .onChange(of: chat.receivedFullCatalog) { _, _ in seedSelectionIfNeeded() }
        }
        .interactiveDismissDisabled(chat.initialSyncProgress != nil || (chat.isInitialSyncSelection && chat.initialSyncError == nil && !nodes.isEmpty))
    }

    private func seedSelectionIfNeeded() {
        guard !nodes.isEmpty, !didSeedSelection else { return }
        guard chat.hasCompletedInitialSync || chat.receivedFullCatalog else { return }
        didSeedSelection = true
        if chat.hasSavedSyncSelection {
            selectedProjects = chat.syncedProjectIDs.intersection(nodes.map(\.projectID))
            excludedThreads = chat.excludedThreadIDs
        } else {
            selectedProjects = Set(nodes.map(\.projectID))
            excludedThreads = []
        }
        if let first = nodes.first?.projectID {
            expandedProjects.insert(first)
        }
    }

    private func projectSelectionHeader(_ node: CatalogProjectNode) -> some View {
        let isProjectChecked = selectedProjects.contains(node.projectID)
        let activeCount = isProjectChecked
            ? node.sessions.filter { !excludedThreads.contains($0.threadID) }.count
            : 0
        let isExpanded = expandedProjects.contains(node.projectID)

        return HStack(spacing: 10) {
            Button {
                if isProjectChecked {
                    selectedProjects.remove(node.projectID)
                } else {
                    selectedProjects.insert(node.projectID)
                    for session in node.sessions {
                        excludedThreads.remove(session.threadID)
                    }
                }
            } label: {
                Image(systemName: isProjectChecked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 21))
                    .foregroundStyle(isProjectChecked ? ChatTheme.accent : .secondary)
            }
            .buttonStyle(.plain)

            Button {
                withAnimation(.snappy(duration: 0.18)) {
                    if isExpanded { expandedProjects.remove(node.projectID) }
                    else { expandedProjects.insert(node.projectID) }
                }
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(node.name)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Text(node.sessions.isEmpty
                             ? "无历史会话"
                             : (isProjectChecked ? "已选 \(activeCount)/\(node.sessions.count) 个会话" : "共 \(node.sessions.count) 个会话"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private func sessionSelectionRow(projectID: String, session: CatalogSessionSummary) -> some View {
        let isChecked = selectedProjects.contains(projectID) && !excludedThreads.contains(session.threadID)
        return Button {
            if isChecked {
                excludedThreads.insert(session.threadID)
                let allSessions = nodes.first(where: { $0.projectID == projectID })?.sessions ?? []
                if !allSessions.isEmpty && allSessions.allSatisfy({ excludedThreads.contains($0.threadID) }) {
                    selectedProjects.remove(projectID)
                }
            } else {
                selectedProjects.insert(projectID)
                excludedThreads.remove(session.threadID)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isChecked ? "checkmark.square.fill" : "square")
                    .font(.system(size: 18))
                    .foregroundStyle(isChecked ? ChatTheme.accent : .secondary)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !session.preview.isEmpty && session.preview != session.title {
                        Text(session.preview)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if session.updatedAtMs > 0 {
                    Text(ChatActivity.timeText(Date(timeIntervalSince1970: Double(session.updatedAtMs) / 1000.0)))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.leading, 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Host Voice Setup Guide Sheet

struct VoiceSetupGuideSheet: View {
    @ObservedObject var chat: ProjectChatClient
    var hostName: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("当前主机语音通道") {
                    LabeledContent("所属主机", value: hostName)
                    LabeledContent("语音方案", value: chat.voiceConfig.mode.title)
                    LabeledContent("就绪状态") {
                        Label(
                            chat.voiceConfig.configured ? "已就绪" : "待在 Mac 配置",
                            systemImage: chat.voiceConfig.configured ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(chat.voiceConfig.configured ? ChatTheme.online : .orange)
                    }
                    if chat.voiceConfig.mode == .thirdPartyRealtime {
                        LabeledContent("第三方服务", value: chat.voiceConfig.providerName)
                    }
                }

                Section("两种语音通道说明") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("1. Codex 订阅语音额度（默认）")
                            .font(.subheadline.weight(.semibold))
                        Text("直接调用 Mac 上已登录官方账号的 Codex CLI 原生实时语音。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)

                    VStack(alignment: .leading, spacing: 6) {
                        Text("2. 第三方语音 API（免官方登录 / 代理兼容）")
                            .font(.subheadline.weight(.semibold))
                        Text("当 Mac 上的 Codex 使用第三方代理 API 或希望节省额度时，在 Mac 端配置阿里云百炼 Qwen-Omni、OpenAI 或兼容 Realtime API。语音听说低延迟直连，查改代码自动委派给本机 Codex。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                Section("如何在 Mac 上修改配置") {
                    Label("第 1 步：在「\(hostName)」打开 ForConnection Host 应用", systemImage: "1.circle.fill")
                    Label("第 2 步：进入左侧「项目与语音」→「项目电话」分区", systemImage: "2.circle.fill")
                    Label("第 3 步：选择「Codex 订阅语音额度」或「第三方语音 API」并保存密钥，手机端会自动同步最新状态", systemImage: "3.circle.fill")
                }

                if chat.ready {
                    Section {
                        Button {
                            chat.send(ChatPacket(kind: "catalog"))
                        } label: {
                            Label("重新同步主机语音状态", systemImage: "arrow.clockwise")
                        }
                    }
                }
            }
            .navigationTitle("项目电话语音配置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("知道了") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

/// Unified Host Profile + Settings view modeled after Telegram Contact Info (Ref Image 3).
struct BotProfileView: View {
    @ObservedObject var model: ClientModel
    @ObservedObject var chat: ProjectChatClient
    @ObservedObject var log: CallLogStore
    let host: SavedHost
    let actions: ChatRoomActions
    var voice: (() -> Void)? = nil
    var openTerminal: () -> Void = {}
    var openTopic: (String) -> Void
    var openRoomSession: ((UUID) -> Void)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var confirmForget = false
    @State private var showSendFileImporter = false

    private var isCurrentHost: Bool { host.hostID != nil && chat.hostID == host.hostID }
    private var currentProjectName: String? {
        chat.projects.first { $0.id == chat.project }?.name
    }
    private var statusLine: String {
        if isCurrentHost, chat.ready {
            if let currentProjectName {
                return "在线 · \(currentProjectName)"
            }
            return "在线"
        }
        return isCurrentHost ? chat.status : "离线"
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 8) {
                    BotAvatar(
                        name: host.name,
                        hardwareModel: host.hardwareModel,
                        size: 92,
                        online: isCurrentHost ? chat.ready : false
                    )
                    Text(host.name)
                        .font(.system(size: 24, weight: .semibold))
                        .multilineTextAlignment(.center)
                    Text(statusLine)
                        .font(.system(size: 14.5))
                        .foregroundStyle(isCurrentHost && chat.ready ? ChatTheme.accent : .secondary)

                    HStack(spacing: 10) {
                        if let voice {
                            action("呼叫", "phone.fill", disabled: model.presentsDesktop || !chat.ready || chat.projects.isEmpty) {
                                voice()
                            }
                            action("视频", "video.fill", disabled: model.presentsDesktop || chat.callID != nil) {
                                actions.video(host)
                            }
                        }
                        action("终端", "terminal.fill", disabled: !isCurrentHost || !chat.ready, perform: openTerminal)
                        action("同步", "arrow.triangle.2.circlepath", disabled: false) {
                            dismiss()
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                                chat.openSyncManagement(initial: false)
                            }
                        }
                        action("新会话", "square.and.pencil", disabled: chat.projects.isEmpty) {
                            if let pid = chat.project ?? chat.projects.first?.id {
                                chat.open(project: pid)
                                dismiss()
                            }
                        }
                    }
                    .padding(.top, 10)
                }
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                .listRowBackground(Color.clear)
            }

            Section("项目电话与同步") {
                Button {
                    chat.showVoiceSetupGuide = true
                } label: {
                    HStack {
                        Label("语音通道", systemImage: "waveform.and.mic")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(chat.voiceConfig.statusTitle)
                            .font(.subheadline)
                            .foregroundStyle(chat.voiceConfig.needsHostSetup ? .orange : .secondary)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                Button {
                    chat.openSyncManagement(initial: false)
                } label: {
                    HStack {
                        Label("管理同步的 Project 与 Session", systemImage: "folder.badge.gearshape")
                            .foregroundStyle(.primary)
                        Spacer()
                        Text("已选 \(chat.syncedProjectIDs.count) 个项目")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("主机信息") {
                if let hardware = host.hardwareModel, !hardware.isEmpty {
                    LabeledContent("设备型号", value: hardware)
                }
                if let hid = host.hostID {
                    LabeledContent("主机标识", value: String(hid.prefix(12)))
                }
            }

            Section("工作项目") {
                if chat.projects.isEmpty {
                    Text(chat.ready ? "主机上暂未配置项目" : "连接主机后加载项目列表")
                        .foregroundStyle(.secondary)
                }
                ForEach(chat.projects) { project in
                    Button { openTopic(project.id) } label: {
                        HStack {
                            Label(project.name, systemImage: "folder")
                            Spacer()
                            if project.id == chat.project {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(ChatTheme.accent)
                            }
                        }
                    }
                    .foregroundStyle(.primary)
                }
                if !chat.rooms.isEmpty {
                    ForEach(chat.rooms.prefix(8)) { roomItem in
                        Button {
                            if let rid = UUID(uuidString: roomItem.id) {
                                if let openRoomSession {
                                    openRoomSession(rid)
                                } else {
                                    chat.open(room: rid)
                                    dismiss()
                                }
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Label(roomItem.name, systemImage: roomItem.id == chat.room?.uuidString ? "bubble.left.fill" : "bubble.left")
                                    .lineLimit(1)
                                Spacer()
                                if chat.isRoomRunning(roomID: UUID(uuidString: roomItem.id), threadID: nil) {
                                    ProgressView()
                                        .controlSize(.mini)
                                        .tint(ChatTheme.accent)
                                }
                                if roomItem.id == chat.room?.uuidString {
                                    Text("当前").font(.caption).foregroundStyle(ChatTheme.accent)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }

            Section("文件传输") {
                Button {
                    showSendFileImporter = true
                } label: {
                    Label("发送文件到 Mac（Downloads）", systemImage: "arrow.up.doc")
                }
                Button {
                    model.pullRemoteFiles(from: host)
                } label: {
                    Label("拉取 Mac Finder 当前选中文件", systemImage: "arrow.down.doc")
                }
                Button {
                    actions.receivedFiles()
                } label: {
                    HStack {
                        Label("已接收的文件", systemImage: "tray.and.arrow.down")
                        Spacer()
                        Text("\(model.receivedFiles.count)")
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("远程桌面") {
                if let size = model.hostStats.logicalDisplaySize {
                    LabeledContent("主机逻辑尺寸", value: "\(size.width) × \(size.height)")
                }
                LabeledContent("请求上限", value: model.qualitySummary)
                Text(model.qualityStatus)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("qualityStatus")
            }

            Section("触控与手势") {
                Picker("操作模式", selection: $model.trackpadMode) {
                    Text("直接触控").tag(false)
                    Text("虚拟触控板").tag(true)
                }
                .pickerStyle(.segmented)
                HStack {
                    Text("跟踪速度")
                    Slider(value: $model.pointerSensitivity, in: 0.4...2.5)
                        .accessibilityLabel("跟踪速度")
                }
                Toggle("自然滚动", isOn: $model.naturalScrolling)
                Toggle("轻点来点按", isOn: $model.tapToClick)
            }

            Section("网络与诊断") {
                NetworkStatusBar(model: model.network)
                ShareLink("导出连接诊断", item: model.diagnosticJSON())
            }

            let calls = host.hostID.map(log.entries(for:)) ?? []
            if !calls.isEmpty {
                Section("最近通话") {
                    ForEach(calls.prefix(6)) { CallLogRow(entry: $0, showHost: false) }
                }
            }

            Section {
                Button("删除配对主机", role: .destructive) { confirmForget = true }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $showSendFileImporter, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls) where !urls.isEmpty:
                model.sendFilesToHost(urls, host: host, purpose: .downloads)
            case .failure(let error):
                model.notice = error.localizedDescription
            default:
                break
            }
        }
        .alert("删除配对主机？", isPresented: $confirmForget) {
            Button("删除配对", role: .destructive) {
                dismiss()
                actions.forget(host)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除与「\(host.name)」的配对凭据和本机记录，再次连接需重新扫码配对。")
        }
    }

    private func action(_ title: String, _ symbol: String, disabled: Bool = false, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { actionLabel(title, symbol) }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.4 : 1)
    }
    private func actionLabel(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 19, weight: .medium))
            Text(title).font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(ChatTheme.accent)
        .frame(maxWidth: .infinity).frame(height: 60)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

struct CallLogRow: View {
    let entry: CallLogEntry
    var showHost = true
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.kind == .voice ? "phone.fill" : "video.fill")
                .foregroundStyle(entry.outcome == .completed ? ChatTheme.callGreen : .red)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(showHost ? entry.hostName : (entry.kind == .voice ? "语音通话" : "视频通话（远程桌面）"))
                    .foregroundStyle(entry.outcome == .completed ? Color.primary : Color.red)
                Text([entry.project.isEmpty ? nil : entry.project,
                      entry.outcome == .completed ? CallLogStore.durationText(entry.duration) : "未接通"].compactMap { $0 }.joined(separator: " · "))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Spacer()
            Text(ChatActivity.timeText(entry.started)).font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

struct CallLogView: View {
    @ObservedObject var log: CallLogStore
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                ForEach(log.entries) { entry in
                    CallLogRow(entry: entry)
                }
                .onDelete { offsets in log.remove(Set(offsets.map { log.entries[$0].id })) }
            }
            .overlay {
                if log.entries.isEmpty {
                    ContentUnavailableView("暂无通话", systemImage: "phone", description: Text("语音通话与远程桌面连接记录会显示在这里。"))
                }
            }
            .navigationTitle("最近通话").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("清空", role: .destructive) { log.clear() }.disabled(log.entries.isEmpty) }
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }
}
