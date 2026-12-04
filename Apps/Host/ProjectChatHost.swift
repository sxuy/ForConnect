import AppKit
import Foundation
import CryptoKit
import OSLog
import ForConnectCore

private extension StudioCLIThreadSnapshot.LineItem {
    var chatAttachment: ChatAttachmentMeta? {
        imageNames.isEmpty ? nil : ChatAttachmentMeta(kind: "photo", names: imageNames, totalBytes: 0)
    }
}

@MainActor final class ProjectChatHost {
    private let voiceLog = Logger(subsystem: "org.forconnect.app.host", category: "project-phone")
    private struct ActiveRoom {
        var id: UUID
        var project: String
        var name: String
        var members: Set<String>
        var thread: String?
        var cwdOverride: URL? = nil
    }
    private struct Call {
        var id: UUID
        var room: UUID
        var origin: String
        var phone: String
        var project: StudioCatalogProject
        var recentMessages: [(role: String, text: String)] = []
        var accepted = false
        var connected: Date?
        var realtimeReady = false
        var mediaReady = false
        var temporaryThread = false
        var rpc: StudioCLI?
        var bridge: HostRealtimeVoiceBridge?
        var voiceConfig: VoiceConfigSummary
        var earlyICE: [VoiceICECandidatePayload] = []
    }
    var manualProjects: () -> [StudioProject] = { [] }
    var voiceConfigProvider: () -> VoiceConfigSummary = { VoiceConfigSummary() }
    var thirdPartyVoiceRuntimeProvider: () -> HostThirdPartyVoiceRuntimeConfig? = { nil }
    private var sessions: [String: RelaySession] = [:]
    private var devices: [RelayDevice] = []
    private struct ShellKey: Hashable {
        let device: String
        let window: UUID? // nil is the original single-window protocol.
    }
    private var shells: [ShellKey: StudioChatShell] = [:]
    private var calls: [UUID: Call] = [:]
    private var rooms: [UUID: ActiveRoom] = [:]
    private var processedRequests: [UUID] = []
    private var pendingDeliveries: [String: [ChatPacket]] = [:]
    private var orderedProjects: [ChatChoice] = []
    private var catalog: [String: StudioCatalogProject] = [:]
    private var deadlines: [UUID: Task<Void, Never>] = [:]
    private var voiceChecks: [UUID: Task<Void, Never>] = [:]
    private static let processedRequestLimit = 256
    private static let pendingDeliveryLimit = 64

    private func activeCall(in roomID: UUID) -> Call? {
        calls.values.first { $0.room == roomID }
    }

    private var workspaceDevices = Set<String>()
    private var configCache: CodexModelConfigSummary?
    private var configRevision = 0
    private var configFile: String?
    private var configMonitor: Task<Void, Never>?
    private var runningStateMonitor: Task<Void, Never>?
    private var lockDirSource: DispatchSourceFileSystemObject?
    private var lockDirFD: Int32 = -1
    private var runningCheckDebounce: Task<Void, Never>?
    private var knownRunningThreads = Set<String>()
    private var configWork: (id: UUID, task: Task<CodexModelConfigSummary, Error>)?
    private var configWaiters = 0
    private var gitBusy = Set<String>()
    private let attachments = StudioChatAttachments()
    private let shellHelper: URL
    private let broker: HostCodexBroker

    init(shellHelper: URL? = nil) {
        let resolvedHelper = shellHelper ?? RemoteTerminal.helper
        self.shellHelper = resolvedHelper
        self.broker = HostCodexBroker(shellHelper: resolvedHelper)
        self.broker.onEvent = { [weak self] event in self?.handleBrokerEvent(event) }
    }
    weak var local: ProjectChatClient?
    weak var transport: RelayTransport?
    weak var files: FileTransferHost?

    func attachFileHost(_ host: FileTransferHost) {
        files = host
        host.sendFallbackSignal = { [weak self] device, raw in
            self?.send(ChatPacket(kind: "fileSignal", text: raw), to: device)
        }
        host.onChatAttachment = { [weak self] device, requestID, roomID, projectKey, thread, savedURLs, names, caption in
            guard let self else { throw CocoaError(.userCancelled) }
            try handleChatAttachment(device: device, requestID: requestID, roomID: roomID, projectKey: projectKey, thread: thread, savedURLs: savedURLs, names: names, caption: caption)
        }
        host.resolveChatAttachment = { [weak self] device, reference in
            guard let self, workspaceDevices.contains(device), let room = rooms[reference.room], room.members.contains(device) else { throw CocoaError(.fileReadNoPermission) }
            return try attachments.files(reference.message, room: room.id, project: room.project, thread: room.thread)
        }
    }
    func bind(_ client: ProjectChatClient, transport: RelayTransport) {
        local = client; self.transport = transport
        client.bindLocal(hostID: "local") { [weak self] p in self?.receive(p, from: "local") }
        client.sendChatFiles = { [weak self] urls, caption, scope in
            guard let self, let room = rooms[scope.room], room.project == scope.project, room.members.contains("local"), (1...64).contains(urls.count) else {
                throw StudioGitService.Failure("请先打开项目聊天室，单次最多选择 64 个文件。")
            }
            let folder = attachments.downloads
            let saved = try await Task.detached(priority: .userInitiated) {
                let scoped = urls.filter { $0.startAccessingSecurityScopedResource() }
                defer { scoped.forEach { $0.stopAccessingSecurityScopedResource() } }
                for url in urls {
                    let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard info.isRegularFile == true, info.isSymbolicLink != true else { throw CocoaError(.fileReadUnsupportedScheme) }
                }
                return try FileChannelWire.saveUniqueFiles(urls, in: folder, copying: true)
            }.value
            try handleChatAttachment(device: "local", requestID: UUID(), roomID: room.id, projectKey: room.project,
                                     thread: room.thread, savedURLs: saved, names: urls.map(\.lastPathComponent), caption: caption)
        }
        client.openChatAttachment = { [weak self] id, scope in
            guard let self, let room = rooms[scope.room], room.project == scope.project,
                  room.members.contains("local") else { throw CocoaError(.fileReadNoPermission) }
            let urls = try attachments.files(id, room: room.id, project: room.project, thread: room.thread)
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
        refresh(); list("local"); subscribeWorkspace("local")
    }
    func broadcastVoiceConfig(_ summary: VoiceConfigSummary? = nil) {
        let resolved = summary ?? voiceConfigProvider()
        let packet = ChatPacket(kind: "voiceConfig", voiceConfig: resolved)
        if local != nil {
            send(packet, to: "local")
        }
        for device in sessions.keys {
            send(packet, to: device)
        }
    }
    func updateDevices(_ next: [RelayDevice]) {
        for removed in devices where !next.contains(where: { $0.id == removed.id }) { revoke(removed.id) }
        devices = next
    }
    func revoke(_ device: String) {
        leaveWorkspace(device)
        sessions.removeValue(forKey: device)?.reset()
        pendingDeliveries.removeValue(forKey: device)
        for key in Array(shells.keys) where key.device == device {
            shells.removeValue(forKey: key)?.close()
        }
        for call in Array(calls.values) where [call.phone,call.origin].contains(device) { finish(call.id, "配对已撤销") }
        for room in Array(rooms.values) where room.members.contains(device) {
            rooms[room.id]?.members.remove(device)
            if rooms[room.id]?.members.isEmpty == true { rooms.removeValue(forKey: room.id) }
        }
    }
    func disconnected() {
        for device in Array(workspaceDevices) { leaveWorkspace(device) }
        configMonitor?.cancel(); configMonitor = nil
        for call in Array(calls.values) { finish(call.id, "主机连接已断开") }
        local?.ready = false; local?.status = "主机离线"; local?.localSend = nil
        sessions.removeAll()
        pendingDeliveries.removeAll()
    }
    func stop() {
        disconnected()
        stopRunningStateMonitor()
        for shell in shells.values { shell.close() }
        shells.removeAll()
        broker.stop()
        rooms.removeAll()
        processedRequests.removeAll()
    }
    func detach(_ device: String) {
        leaveWorkspace(device)
        sessions.removeValue(forKey: device)
        for call in Array(calls.values) where call.phone == device && call.connected != nil {
            let id = call.id
            deadlines[id]?.cancel()
            deadlines[id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(18)) } catch { return }
                guard let self, sessions[device] == nil else { return }
                finish(id, "iPhone 连接已中断")
            }
        }
    }
    func attach(_ device: String, session: RelaySession) {
        sessions[device] = session
        for call in calls.values where call.phone == device && call.connected != nil {
            deadlines.removeValue(forKey: call.id)?.cancel()
        }
        session.onData = { [weak self, weak session] data in
            guard let self, sessions[device] === session, let p = try? JSONDecoder().decode(ChatPacket.self, from: data) else { return }
            receive(p, from: device)
        }
        send(ChatPacket(kind: "voiceConfig", voiceConfig: voiceConfigProvider()), to: device)
        flushPendingDeliveries(for: device)
    }
    private func refresh() {
        let registered = manualProjects().map { StudioCatalogProject(name: $0.name, directory: $0.directory, catalogID: nil) }
        let all = ((try? StudioCodexCatalog().projects()) ?? []) + registered
        catalog.removeAll()
        orderedProjects.removeAll()
        for item in all {
            let key = Data(SHA256.hash(data: Data(item.directory.standardizedFileURL.path.utf8))).base64EncodedString()
            guard catalog[key] == nil else { continue }
            catalog[key] = item
            orderedProjects.append(ChatChoice(id: key, name: item.name))
        }
    }
    private func send(_ packet: ChatPacket, to device: String) {
        if device == "local" {
            Task { @MainActor [weak self] in self?.local?.receive(packet) }
            return
        }
        guard let session = sessions[device], let data = try? JSONEncoder().encode(packet) else { return }
        guard data.count > 48 * 1024, workspaceDevices.contains(device), ChatPacketFragment.kinds.contains(packet.kind) else {
            session.send(data)
            return
        }
        guard data.count <= ChatPacketFragment.limit else {
            if packet.kind == "syncCatalog" {
                send(ChatPacket(kind: "error", request: packet.request, text: "项目目录超过传输上限，无法完整同步。"), to: device)
            }
            return
        }
        Task {
            for part in ChatPacketFragment.packets(for: data) {
                guard sessions[device] === session, session.ready, await session.transport.waitForHistoryCapacity(),
                      sessions[device] === session, session.ready else { return }
                if let encoded = try? JSONEncoder().encode(part) { session.send(encoded) }
            }
        }
    }
    private func list(_ device: String) {
        send(ChatPacket(
            kind: "catalog",
            choices: orderedProjects,
            supportsTerminalWindows: true,
            supportsModelConfig: true,
            workspaceTools: true,
            supportsLiveStream: true
        ), to: device)
        send(ChatPacket(kind: "voiceConfig", voiceConfig: voiceConfigProvider()), to: device)
        flushPendingDeliveries(for: device)
    }
    private func enqueueDelivery(_ packet: ChatPacket, to device: String) {
        if device == "local" {
            send(packet, to: device)
            return
        }
        var queue = pendingDeliveries[device] ?? []
        if !queue.contains(where: { $0.request == packet.request }) {
            queue.append(packet)
            if queue.count > Self.pendingDeliveryLimit {
                queue.removeFirst(queue.count - Self.pendingDeliveryLimit)
            }
            pendingDeliveries[device] = queue
        }
        if sessions[device]?.ready == true {
            send(packet, to: device)
        }
    }
    private func flushPendingDeliveries(for device: String) {
        guard device != "local", sessions[device]?.ready == true, let queue = pendingDeliveries[device], !queue.isEmpty else { return }
        for packet in queue {
            send(packet, to: device)
        }
    }
    private func deliverLine(_ line: ChatLine, to roomID: UUID, excluding excludedDevice: String? = nil, turnID: String? = nil) {
        guard let room = rooms[roomID] else { return }
        for device in room.members where device != excludedDevice {
            let packet = ChatPacket(
                kind: "lines",
                room: roomID,
                project: room.project,
                text: room.name,
                lines: [line],
                thread: room.thread,
                turnID: turnID
            )
            enqueueDelivery(packet, to: device)
        }
    }
    private func deliverUserLineAcrossThread(_ line: ChatLine, sourceRoomID: UUID, excluding excludedDevice: String? = nil, turnID: String? = nil) {
        deliverLine(line, to: sourceRoomID, excluding: excludedDevice, turnID: turnID)
        guard let sourceRoom = rooms[sourceRoomID], let thread = sourceRoom.thread, !thread.isEmpty else { return }
        for target in rooms.values where target.id != sourceRoomID && target.thread == thread && target.project == sourceRoom.project {
            deliverLine(line, to: target.id, excluding: excludedDevice, turnID: turnID)
        }
    }
    private func deliverThreadUpdate(for roomID: UUID, turnID: String? = nil, clientMessageID: UUID? = nil) {
        guard let room = rooms[roomID] else { return }
        for device in room.members {
            let packet = ChatPacket(kind: "thread", room: roomID, project: room.project, text: room.name, thread: room.thread,
                                    turnID: turnID, clientMessageID: clientMessageID)
            enqueueDelivery(packet, to: device)
        }
        if let thread = room.thread {
            for target in rooms.values where target.id != roomID && target.thread == thread && target.project == room.project {
                for device in target.members {
                    send(ChatPacket(kind: "threadUpdated", room: target.id, project: room.project, thread: thread), to: device)
                }
            }
        }
    }
    private func recordProcessed(_ requestID: UUID) -> Bool {
        if processedRequests.contains(requestID) { return false }
        processedRequests.append(requestID)
        if processedRequests.count > Self.processedRequestLimit {
            processedRequests.removeFirst(processedRequests.count - Self.processedRequestLimit)
        }
        return true
    }
    private func ensureActiveRoom(id: UUID, projectKey: String?, thread: String?, device: String, title: String? = nil) -> ActiveRoom? {
        if var existing = rooms[id] {
            guard projectKey == nil || existing.project == projectKey,
                  thread == nil || thread == "" || existing.thread == nil || existing.thread == thread else { return nil }
            existing.members.insert(device)
            if existing.thread == nil, let thread, !thread.isEmpty { existing.thread = thread }
            if let title, !title.isEmpty { existing.name = title }
            rooms[id] = existing
            return existing
        }
        guard let projectKey, let project = catalog[projectKey] else { return nil }
        let created = ActiveRoom(
            id: id,
            project: projectKey,
            name: (title?.isEmpty == false ? title! : project.name),
            members: [device],
            thread: (thread?.isEmpty == false ? thread : nil)
        )
        rooms[id] = created
        return created
    }
    private func subscribeWorkspace(_ device: String) {
        workspaceDevices.insert(device)
        if let configCache {
            send(ChatPacket(kind: "modelConfigChanged", modelConfig: configCache, configRevision: configRevision), to: device)
        }
        startRunningStateMonitorIfNeeded()
        guard configMonitor == nil else { return }
        configMonitor = Task { [weak self] in
            var previous: [String: String] = [:]
            var nextRead = Date.distantPast
            while !Task.isCancelled {
                guard let self, !workspaceDevices.isEmpty else { return }
                let stamp = configStamp()
                if configWork == nil, stamp != previous || Date() >= nextRead {
                    previous = stamp
                    let success = (try? await synchronizedConfig(nil)) != nil
                    nextRead = Date().addingTimeInterval(success ? 60 : 10)
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    private func configStamp() -> [String: String] {
        let files = FileManager.default
        let home = StudioCodexCatalog.defaultHome
        var paths = Set(["config.toml", "models_cache.json"].map { home.appendingPathComponent($0).path })
        if let configFile { paths.insert(configFile) }
        return Dictionary(uniqueKeysWithValues: paths.map { path in
            let attributes = try? files.attributesOfItem(atPath: path)
            let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            let inode = attributes?[.systemFileNumber] as? NSNumber
            return (path, "\(modified)/\(inode?.uint64Value ?? 0)")
        })
    }

    private func synchronizedConfig(_ edit: CodexConfigEdit?) async throws -> CodexModelConfigSummary {
        if edit == nil, let configWork { return try await configWork.task.value }
        guard configWaiters < 4 else { throw ProjectChatClient.ModelRequestError(message: "配置正在保存，请稍后重试。") }
        guard let cli = StudioMessages.findDesktopChatExecutable() else { throw StudioLaunchError.missingCLI }
        let previous = configWork?.task
        let helper = shellHelper
        let token = UUID()
        let task = Task {
            if let previous { _ = try? await previous.value }
            let result = try await Task.detached {
                let rpc = try StudioCLI(cli, directory: FileManager.default.homeDirectoryForCurrentUser, helper: helper)
                let timeout = DispatchWorkItem { rpc.close() }
                DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
                defer { timeout.cancel(); rpc.close() }
                return try rpc.modelConfig(edit: edit)
            }.value
            configFile = result.file
            if configCache != result.summary {
                configCache = result.summary
                configRevision += 1
                let update = ChatPacket(kind: "modelConfigChanged", modelConfig: result.summary, configRevision: configRevision)
                for device in workspaceDevices { send(update, to: device) }
            }
            return result.summary
        }
        configWork = (token, task)
        configWaiters += 1
        defer {
            configWaiters -= 1
            if configWork?.id == token { configWork = nil }
        }
        return try await task.value
    }

    private func handleModelConfig(_ packet: ChatPacket, from device: String) {
        Task {
            do {
                var edit = packet.configEdit
                if packet.kind == "modelConfigSet", edit == nil {
                    guard let model = packet.modelID else { throw StudioModelConfigError.emptyModel }
                    edit = CodexConfigEdit(model: model, effort: packet.reasoningEffort)
                }
                if packet.kind == "modelConfigSet", let scopedEdit = edit, scopedEdit.threadScoped == true {
                    guard let roomID = packet.room, let room = rooms[roomID], let project = catalog[room.project] else {
                        throw ProjectChatClient.ModelRequestError(message: "请先打开一个项目会话。")
                    }
                    let targetThread = packet.thread ?? room.thread
                    guard let tid = targetThread, !tid.isEmpty else {
                        throw ProjectChatClient.ModelRequestError(message: "请先发送一条消息创建会话后再修改当前会话配置。")
                    }
                    let cwd = room.cwdOverride ?? project.directory
                    let updated = try await broker.updateThreadSettings(
                        threadID: tid,
                        cwd: cwd,
                        edit: scopedEdit,
                        defaultModel: configCache?.effectiveModelID
                    )
                    send(
                        ChatPacket(
                            kind: "modelConfigResult",
                            request: packet.request,
                            voiceConfig: voiceConfigProvider(),
                            modelConfig: configCache ?? CodexModelConfigSummary(),
                            configRevision: configRevision,
                            threadSettings: updated
                        ),
                        to: device
                    )
                    return
                }
                _ = try await synchronizedConfig(packet.kind == "modelConfigSet" ? edit : nil)
                send(ChatPacket(kind: "modelConfigResult", request: packet.request, voiceConfig: voiceConfigProvider(), modelConfig: configCache, configRevision: configRevision), to: device)
            } catch {
                let reason = (error as? StudioCLIError)?.message ?? (error as? StudioLaunchError)?.message ?? error.localizedDescription
                send(ChatPacket(kind: "modelConfigResult", request: packet.request, text: "Mac 未能确认配置。\(reason.prefix(300))"), to: device)
            }
        }
    }

    private func leaveWorkspace(_ device: String) {
        workspaceDevices.remove(device)
        if workspaceDevices.isEmpty {
            configMonitor?.cancel(); configMonitor = nil
            stopRunningStateMonitor()
        }
    }

    private func startRunningStateMonitorIfNeeded() {
        if lockDirSource == nil {
            let locksDir = StudioCodexCatalog.defaultHome.appendingPathComponent("thread-writer-locks").path
            let fd = open(locksDir, O_EVTONLY)
            if fd >= 0 {
                lockDirFD = fd
                let source = DispatchSource.makeFileSystemObjectSource(
                    fileDescriptor: fd,
                    eventMask: [.write, .delete, .rename, .extend],
                    queue: DispatchQueue.global(qos: .utility)
                )
                source.setEventHandler { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.scheduleRunningStatePoll(delayMs: 220)
                    }
                }
                source.setCancelHandler { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.lockDirFD >= 0 else { return }
                        close(self.lockDirFD)
                        self.lockDirFD = -1
                    }
                }
                lockDirSource = source
                source.resume()
            }
        }
        guard runningStateMonitor == nil else { return }
        runningStateMonitor = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !workspaceDevices.isEmpty else { return }
                await self.pollExternalRunningThreads()
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    private func stopRunningStateMonitor() {
        runningStateMonitor?.cancel()
        runningStateMonitor = nil
        runningCheckDebounce?.cancel()
        runningCheckDebounce = nil
        lockDirSource?.cancel()
        lockDirSource = nil
        if lockDirFD >= 0 {
            close(lockDirFD)
            lockDirFD = -1
        }
    }

    private func scheduleRunningStatePoll(delayMs: Int) {
        runningCheckDebounce?.cancel()
        runningCheckDebounce = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(delayMs))
            guard !Task.isCancelled, let self, !self.workspaceDevices.isEmpty else { return }
            await self.pollExternalRunningThreads()
        }
    }

    private func pollExternalRunningThreads() async {
        let inMemoryActive = broker.activeThreadIDs
        let current = await Task.detached(priority: .utility) {
            StudioCodexCatalog().runningThreadIDs(inMemoryActive: inMemoryActive)
        }.value
        guard !workspaceDevices.isEmpty else { return }
        let started = current.subtracting(knownRunningThreads)
        let finished = knownRunningThreads.subtracting(current)
        knownRunningThreads = current
        for tid in started {
            let packet = ChatPacket(kind: "turnStateChanged", thread: tid, turnID: "external-running")
            for device in workspaceDevices {
                send(packet, to: device)
            }
        }
        for tid in finished {
            let packet = ChatPacket(kind: "turnStateChanged", text: "completed", thread: tid, turnID: nil)
            for device in workspaceDevices {
                send(packet, to: device)
            }
        }
    }

    private func handleGit(_ packet: ChatPacket, from device: String) {
        func reply(_ result: GitOperationResult) {
            send(ChatPacket(kind: "gitResult", request: packet.request, room: packet.room, project: packet.project, gitResult: result), to: device)
        }
        guard workspaceDevices.contains(device), let key = packet.project, let id = packet.room, let operation = packet.gitOperation else {
            return reply(.init(error: "请重新连接并打开项目聊天室。"))
        }
        if operation.action.writes || catalog[key] == nil { refresh() }
        guard let project = catalog[key],
              let room = rooms[id] ?? ensureActiveRoom(id: id, projectKey: key, thread: nil, device: device),
              room.project == key, room.members.contains(device) else { return reply(.init(error: "此聊天室的项目已不可用。")) }
        if operation.action.writes {
            guard !gitBusy.contains(key) else { return reply(.init(error: "另一项 Git 操作正在执行，请稍后刷新。")) }
            guard recordProcessed(packet.request) else { return reply(.init(error: "此请求已经处理，请刷新仓库状态。")) }
            gitBusy.insert(key)
        }
        let service = StudioGitService(directory: room.cwdOverride ?? project.directory, helper: shellHelper)
        let recipient = sessions[device]
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                do { return try service.execute(operation) }
                catch { return GitOperationResult(error: error.localizedDescription) }
            }.value
            if operation.action.writes {
                gitBusy.remove(key)
                let update = ChatPacket(kind: "gitChanged", project: key)
                let readers = Set(rooms.values.filter { $0.project == key }.flatMap(\.members))
                for member in readers.intersection(workspaceDevices) { send(update, to: member) }
            }
            guard device == "local" || (recipient != nil && sessions[device] === recipient) else { return }
            if let bytes = try? JSONEncoder().encode(result), bytes.count > ChatPacketFragment.limit - 4096 {
                reply(.init(error: "仓库状态过大，请在 Mac 上打开更小的项目目录。"))
            } else { reply(result) }
        }
    }

    private func receive(_ p: ChatPacket, from device: String) {
        switch p.kind {
        case "approvalAnswer":
            _ = broker.answerApproval(
                id: p.request,
                decision: p.approvalDecision,
                accepted: p.accepted == true,
                answers: p.questionAnswers
            )
        case "gitOperation":
            handleGit(p, from: device)
        case "modelConfigRead", "modelConfigSet":
            handleModelConfig(p, from: device)
        case "ping":
            var hasUpdate = false
            var catalogTimestamp: Int64?
            if let tid = p.thread, !tid.isEmpty {
                if let hostMs = StudioCodexCatalog().threadUpdatedAtMs(tid) {
                    catalogTimestamp = hostMs
                    if let clientMs = p.remoteUpdatedAtMs {
                        hasUpdate = hostMs > clientMs
                    } else {
                        hasUpdate = true
                    }
                }
            }
            send(
                ChatPacket(
                    kind: "pong",
                    room: p.room,
                    thread: p.thread,
                    remoteUpdatedAtMs: catalogTimestamp,
                    hasThreadUpdate: hasUpdate ? true : nil
                ),
                to: device
            )
        case "fileSignal":
            if let raw = p.text { files?.receiveFallbackSignal(raw, from: device) }
        case "shellOpen":
            handleShellOpen(projectKey: p.project, key: ShellKey(device: device, window: p.terminalID))
        case "shellExec":
            handleShellExec(request: p.request, projectKey: p.project, command: p.text ?? "", key: ShellKey(device: device, window: p.terminalID))
        case "shellReset":
            let key = ShellKey(device: device, window: p.terminalID)
            let directory = shells[key]?.lastDirectory
            shells.removeValue(forKey: key)?.close()
            handleShellOpen(projectKey: p.project, key: key, directory: directory)
        case "shellClose":
            shells.removeValue(forKey: ShellKey(device: device, window: p.terminalID))?.close()
            if let id = p.terminalID {
                pendingDeliveries[device]?.removeAll { $0.terminalID == id }
                send(ChatPacket(kind: "shellClosed", terminalID: id), to: device)
            }
        case "lineAck":
            pendingDeliveries[device]?.removeAll { $0.request == p.request }
            if pendingDeliveries[device]?.isEmpty == true { pendingDeliveries.removeValue(forKey: device) }
        case "callStatus":
            guard let id = p.call else { return }
            if let call = calls[id], [call.phone, call.origin].contains(device) {
                send(ChatPacket(kind: "state", text: call.connected == nil ? "正在接通" : "通话中", call: id), to: device)
            } else { send(ChatPacket(kind: "ended", text: "通话已结束", call: id), to: device) }
        case "catalog":
            // A fresh client process has no windows. Reap its abandoned shells at handshake.
            if let liveIDs = p.terminalIDs {
                let live = Set(liveIDs)
                for key in Array(shells.keys) where key.device == device {
                    if let id = key.window, live.contains(id) { continue }
                    shells.removeValue(forKey: key)?.close()
                }
                pendingDeliveries[device]?.removeAll { $0.terminalID.map { !live.contains($0) } == true }
            }
            refresh(); list(device)
            if p.workspaceTools == true { subscribeWorkspace(device) }
        case "syncCatalog":
            handleSyncCatalog(p, from: device)
        case "syncThread":
            handleSyncThread(p, from: device)
        case "threads":
            guard let key = p.project, let project = catalog[key] else { return }
            let threads = (try? StudioCodexCatalog().threads(project, limit: 20)) ?? []
            send(ChatPacket(kind: "threads", project: key, choices: threads.map { ChatChoice(id: $0.id, name: $0.title) }), to: device)
        case "open":
            var id = p.room ?? p.request
            if let thread = p.thread, let existing = rooms.values.first(where: { $0.thread == thread && $0.project == p.project && $0.members.contains(device) }) { id = existing.id }
            var resolvedTitle: String? = nil
            if rooms[id] == nil, p.room == nil, let key = p.project, let project = catalog[key], let thread = p.thread, !thread.isEmpty {
                guard let choice = (try? StudioCodexCatalog().threads(project, limit: 50))?.first(where: { $0.id == thread }) else {
                    send(ChatPacket(kind: "error", request: p.request, text: "会话列表已变化，请重新选择。"), to: device); return
                }
                resolvedTitle = choice.title
            }
            guard let room = ensureActiveRoom(id: id, projectKey: p.project, thread: p.thread, device: device, title: resolvedTitle) else { return }
            if let branch = p.worktreeBranch, let project = catalog[room.project] {
                let helper = shellHelper
                let reqID = p.request
                let roomID = id
                Task { [weak self] in
                    let created = await Task.detached(priority: .userInitiated) {
                        Result { try StudioGitService(directory: project.directory, helper: helper).createIsolatedWorktree(branch: branch) }
                    }.value
                    guard let self, var current = self.rooms[roomID] else { return }
                    switch created {
                    case .success(let worktreeURL):
                        current.cwdOverride = worktreeURL
                        self.rooms[roomID] = current
                        var settings = ChatThreadLiveSettings(threadID: current.thread, cwd: worktreeURL.path, ownerKind: "ours")
                        settings.isWorktree = true
                        self.send(
                            ChatPacket(
                                kind: "opened",
                                request: reqID,
                                room: roomID,
                                project: current.project,
                                text: current.name,
                                thread: current.thread,
                                threadSettings: settings
                            ),
                            to: device
                        )
                        self.deliverLine(ChatLine(role: "system", text: "已创建隔离 Worktree：\(worktreeURL.path)"), to: roomID)
                    case .failure(let error):
                        self.send(ChatPacket(kind: "error", request: reqID, room: roomID, text: "创建 Worktree 失败：\(error.localizedDescription)"), to: device)
                    }
                }
                return
            }
            let shouldImportCodexThread = p.cursor == 0 && room.thread != nil && activeCall(in: id) == nil
            if shouldImportCodexThread, let thread = room.thread, let project = catalog[room.project] {
                importThreadAndOpen(roomID: id, thread: thread, directory: room.cwdOverride ?? project.directory, request: p.request, device: device)
            } else {
                let liveSettings = room.thread.flatMap { broker.cachedSettings(for: $0) }
                let liveQueue = room.thread.map { broker.cachedQueue(for: $0) }
                send(
                    ChatPacket(
                        kind: "opened",
                        request: p.request,
                        room: id,
                        project: room.project,
                        text: room.name,
                        thread: room.thread,
                        queueItems: liveQueue?.isEmpty == false ? liveQueue : nil,
                        threadSettings: liveSettings
                    ),
                    to: device
                )
                if let thread = room.thread, let project = catalog[room.project] {
                    let cwd = room.cwdOverride ?? project.directory
                    Task { [weak self] in
                        guard let self else { return }
                        let (settings, queue) = await self.broker.syncThreadMetadata(threadID: thread, cwd: cwd)
                        if let settings {
                            self.send(ChatPacket(kind: "threadSettingsChanged", room: id, project: room.project, thread: thread, threadSettings: settings), to: device)
                        }
                        self.send(ChatPacket(kind: "queueUpdated", room: id, project: room.project, thread: thread, queueItems: queue), to: device)
                        self.pushActiveSnapshot(for: id, thread: thread, to: device)
                    }
                }
            }
        case "text":
            guard let id = p.room else { return }
            if !recordProcessed(p.request) {
                send(ChatPacket(kind: "ack", request: p.request), to: device); return
            }
            guard let room = ensureActiveRoom(id: id, projectKey: p.project, thread: p.thread, device: device),
                  let text = p.text, !text.isEmpty, text.utf8.count <= 16000,
                  let project = catalog[room.project] else { return }
            send(ChatPacket(kind: "ack", request: p.request), to: device)
            deliverUserLineAcrossThread(ChatLine(id: p.request, role: "user", text: text), sourceRoomID: id, excluding: device)
            if let active = activeCall(in: id) {
                if active.realtimeReady {
                    if active.bridge?.sendUserText(text) == true {
                        return
                    }
                    if active.rpc?.sendVoiceText(text) == true {
                        return
                    }
                }
                deliverLine(ChatLine(role: "system", text: "电话正在接通中，请稍候或在挂断后继续文字对话。"), to: id)
                return
            }
            if text.split(whereSeparator: { $0.isWhitespace }).first == "/project" {
                list(device); return
            }
            let cwd = room.cwdOverride ?? project.directory
            submitToBroker(roomID: id, projectKey: room.project, cwd: cwd, text: text, imagePaths: [], audioPaths: [], requestID: p.request, fromDevice: device)
        case "steerTurn":
            guard let id = p.room,
                  let room = ensureActiveRoom(id: id, projectKey: p.project, thread: p.thread, device: device),
                  let text = p.text, !text.isEmpty, text.utf8.count <= 16000,
                  let project = catalog[room.project] else { return }
            let msgID = p.clientMessageID ?? p.request
            send(ChatPacket(kind: "ack", request: msgID, room: id), to: device)
            deliverUserLineAcrossThread(ChatLine(id: msgID, role: "user", text: text, codexTurnID: p.turnID), sourceRoomID: id, excluding: device)
            guard let thread = room.thread, !thread.isEmpty else {
                submitToBroker(roomID: id, projectKey: room.project, cwd: room.cwdOverride ?? project.directory, text: text, imagePaths: [], audioPaths: [], requestID: msgID, fromDevice: device)
                return
            }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.broker.steer(threadID: thread, expectedTurnID: p.turnID, text: text, clientMessageID: msgID)
                } catch {
                    let reason = (error as? StudioCLIError)?.message ?? error.localizedDescription
                    self.deliverLine(ChatLine(role: "system", text: "发送失败：\(reason)"), to: id)
                }
            }
        case "interruptTurn":
            guard let id = p.room, let room = rooms[id], let thread = p.thread ?? room.thread, !thread.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.broker.interrupt(threadID: thread, turnID: p.turnID)
                } catch {
                    let reason = (error as? StudioCLIError)?.message ?? error.localizedDescription
                    self.deliverLine(ChatLine(role: "system", text: "中断本轮失败：\(reason)"), to: id)
                }
            }
        case "queueAction":
            guard let id = p.room, let room = rooms[id], let action = p.queueAction,
                  let thread = p.thread ?? room.thread, !thread.isEmpty else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    try await self.broker.performQueueAction(threadID: thread, action: action)
                } catch {
                    let reason = (error as? StudioCLIError)?.message ?? error.localizedDescription
                    self.deliverLine(ChatLine(role: "system", text: "队列操作失败：\(reason)"), to: id)
                }
            }
        case "slashAction":
            guard let id = p.room,
                  let room = ensureActiveRoom(id: id, projectKey: p.project, thread: p.thread, device: device),
                  let action = p.slashAction,
                  let project = catalog[room.project] else { return }
            handleSlashAction(action, roomID: id, room: room, project: project, from: device)
        case "dial": dial(p, from: device)
        case "lookup":
            guard let id = p.call else { return }
            if let call = calls[id], call.phone == device {
                send(ChatPacket(kind: "incoming", room: call.room, text: call.project.name, call: id, voiceConfig: call.voiceConfig), to: device)
                send(ChatPacket(kind: "opened", room: call.room, project: rooms[call.room]?.project, text: rooms[call.room]?.name, call: id, thread: rooms[call.room]?.thread), to: device)
                list(device)
            } else { send(ChatPacket(kind: "ended", text: "来电已结束", call: id), to: device) }
        case "offer":
            guard let id = p.call, var call = calls[id], call.phone == device, !call.accepted, let sdp = p.text, sdp.utf8.count < 48000 else { return }
            call.accepted = true; calls[id] = call
            let voiceSummary = call.voiceConfig
            let cliExecutable = StudioMessages.findExecutable()
            let existingThread = rooms[call.room]?.thread
            let roomID = call.room
            let options = StudioVoiceOptions(
                projectName: call.project.name,
                directory: call.project.directory,
                thread: existingThread,
                title: existingThread == nil ? (call.project.name + " · 电话") : nil,
                effort: "low",
                recentMessages: call.recentMessages
            )
            if voiceSummary.mode == .thirdPartyRealtime {
                guard let runtimeConfig = thirdPartyVoiceRuntimeProvider() else {
                    send(ChatPacket(kind: "voiceConfig", voiceConfig: voiceSummary), to: device)
                    finish(id, "请先在 Mac 主机的「项目与语音 → 项目电话」中完成第三方语音 API 配置")
                    return
                }
                let rpc: StudioCLI?
                do {
                    rpc = try cliExecutable.map { try StudioCLI($0, directory: call.project.directory, helper: RemoteTerminal.helper) }
                } catch {
                    finish(id, (error as? StudioLaunchError)?.message ?? StudioLaunchError.launch.message)
                    return
                }
                let bridge = HostRealtimeVoiceBridge()
                let preferredICE = files?.iceProvider() ?? []
                let iceServers = preferredICE.isEmpty ? transport?.ice ?? [] : preferredICE
                calls[id]?.bridge = bridge
                call.earlyICE.forEach(bridge.addRemoteCandidate)
                calls[id]?.earlyICE.removeAll()
                Task.detached { [weak self] in
                    do {
                        try await bridge.start(
                            offerSDP: sdp,
                            iceServers: iceServers,
                            config: runtimeConfig,
                            options: options,
                            rpc: rpc
                        ) { [weak self] event in
                            await self?.voiceEvent(event, id: id, roomID: roomID)
                        }
                    } catch {
                        await self?.finish(id, (error as? StudioVoiceError)?.message ?? (error as? StudioLaunchError)?.message ?? "第三方实时语音启动失败，请在 Mac 检查项目会话、语音端点和模型。")
                    }
                }
            } else {
                guard let cli = cliExecutable else { finish(id, StudioLaunchError.missingCLI.message); return }
                let rpc: StudioCLI
                do {
                    rpc = try StudioCLI(cli, directory: call.project.directory, helper: RemoteTerminal.helper, enableVoiceLogs: true, subscriptionVoice: true)
                } catch {
                    finish(id, (error as? StudioLaunchError)?.message ?? StudioLaunchError.launch.message); return
                }
                calls[id]?.rpc = rpc
                Task.detached { [weak self] in
                    defer { rpc.close() }
                    do {
                        try await rpc.voice(options: options, sdp: sdp) { event in
                            await self?.voiceEvent(event, id: id, roomID: roomID)
                        }
                    } catch {
                        await self?.finish(id, (error as? StudioVoiceError)?.message ?? "Mac 未能建立 Codex 实时会话，请检查项目会话和 CLI 配置。")
                    }
                }
            }
        case "voiceICE":
            guard let id = p.call, let call = calls[id], call.phone == device, let cand = p.iceCandidate else { return }
            guard call.voiceConfig.mode == .thirdPartyRealtime, cand.sdp.utf8.count <= 2048 else { return }
            if let bridge = call.bridge { bridge.addRemoteCandidate(cand) }
            else if !call.accepted, call.earlyICE.count < 128 { calls[id]?.earlyICE.append(cand) }
        case "connected":
            guard let id = p.call, let call = calls[id], call.phone == device, call.accepted else { return }
            calls[id]?.mediaReady = true; markConnected(id)
        case "end":
            guard let id = p.call, let call = calls[id], [call.phone,call.origin].contains(device) else { return }
            finish(id, p.text ?? (call.connected == nil ? "通话已取消" : "通话结束"))
        default: break
        }
    }
    private func dial(_ p: ChatPacket, from origin: String) {
        guard let id = p.call else { send(ChatPacket(kind: "ended", text: "请选择可用项目", call: p.call), to: origin); return }
        guard calls[id] == nil else { return }
        let voiceSummary = voiceConfigProvider()
        if voiceSummary.needsHostSetup {
            send(ChatPacket(kind: "voiceConfig", voiceConfig: voiceSummary), to: origin)
            send(ChatPacket(kind: "ended", text: "请先在 Mac 主机的「项目与语音 → 项目电话」中完成第三方语音 API 配置", call: id), to: origin)
            return
        }
        let phones = devices.filter { $0.hardwareModel?.hasPrefix("iPhone") == true }
        let voiceCapable = devices.filter { device in ["iPhone", "iPad"].contains { device.hardwareModel?.hasPrefix($0) == true } }
        let preferred = UserDefaults.standard.string(forKey: "chat.defaultPhone")
        let target = voiceCapable.first { $0.id == origin } ?? phones.first { $0.id == preferred } ?? (phones.count == 1 ? phones.first : nil)
        guard let phone = target else { send(ChatPacket(kind: "ended", text: "请在主机的「项目与语音」中指定已配对的默认 iPhone", call: id), to: origin); return }
        guard !calls.values.contains(where: { $0.phone == phone.id || $0.origin == origin }) else { send(ChatPacket(kind: "ended", text: "设备正在通话", call: id), to: origin); return }

        let resolvedRoomID: UUID
        let resolvedKey: String
        let resolvedProject: StudioCatalogProject

        if let requestedRoomID = p.room, let projectKey = rooms[requestedRoomID]?.project ?? p.project {
            guard let project = catalog[projectKey] else {
                send(ChatPacket(kind: "ended", text: "请选择可用项目", call: id), to: origin); return
            }
            guard activeCall(in: requestedRoomID) == nil else {
                send(ChatPacket(kind: "ended", text: "当前会话正在通话", call: id), to: origin); return
            }
            guard var active = ensureActiveRoom(id: requestedRoomID, projectKey: projectKey, thread: p.thread, device: origin) else {
                send(ChatPacket(kind: "ended", text: "请选择可用项目", call: id), to: origin); return
            }
            active.members.insert(phone.id)
            rooms[requestedRoomID] = active
            resolvedRoomID = requestedRoomID
            resolvedKey = active.project
            resolvedProject = project
        } else if let key = p.project, let project = catalog[key] {
            let members = Set([origin, phone.id])
            if let thread = p.thread, !thread.isEmpty {
                if var existingRoom = rooms.values.first(where: { $0.thread == thread && $0.project == key && $0.members.contains(origin) }) {
                    guard activeCall(in: existingRoom.id) == nil else {
                        send(ChatPacket(kind: "ended", text: "当前会话正在通话", call: id), to: origin); return
                    }
                    existingRoom.members.insert(phone.id)
                    rooms[existingRoom.id] = existingRoom
                    resolvedRoomID = existingRoom.id
                } else {
                    guard rooms[id] == nil else { return }
                    guard let choice = (try? StudioCodexCatalog().threads(project, limit: 50))?.first(where: { $0.id == thread }) else {
                        send(ChatPacket(kind: "ended", text: "会话列表已变化，请重新选择。", call: id), to: origin); return
                    }
                    rooms[id] = ActiveRoom(id: id, project: key, name: choice.title, members: members, thread: thread)
                    resolvedRoomID = id
                }
            } else {
                guard rooms[id] == nil else { return }
                rooms[id] = ActiveRoom(id: id, project: key, name: project.name + " · 电话", members: members, thread: nil)
                resolvedRoomID = id
            }
            resolvedKey = key
            resolvedProject = project
        } else {
            send(ChatPacket(kind: "ended", text: "请选择可用项目", call: id), to: origin); return
        }

        let contextLines: [(role: String, text: String)] = (p.lines ?? [])
            .filter { $0.role == "user" || $0.role == "assistant" }
            .suffix(12)
            .map { ($0.role, String($0.text.unicodeScalars.prefix(1200))) }
        calls[id] = Call(id: id, room: resolvedRoomID, origin: origin, phone: phone.id, project: resolvedProject, recentMessages: contextLines, voiceConfig: voiceSummary)
        send(ChatPacket(kind: "state", text: origin == phone.id ? "正在接通" : "等待 iPhone 接听", call: id), to: origin)
        send(ChatPacket(kind: "opened", room: resolvedRoomID, project: resolvedKey, text: rooms[resolvedRoomID]?.name, call: id, thread: rooms[resolvedRoomID]?.thread), to: origin)
        if origin == phone.id { send(ChatPacket(kind: "outgoing", text: resolvedProject.name, call: id, voiceConfig: voiceSummary), to: phone.id) }
        else {
            var push = RelayMessage("voipCall"); push.to = phone.id; push.eventID = id.uuidString
            transport?.send(push)
        }
        deadlines[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(55)) } catch { return }
            self?.finish(id, "通话未接通")
        }
    }
    func pushFailed(_ raw: String) {
        guard let id = UUID(uuidString: raw), let call = calls[id], !call.accepted else { return }
        if sessions[call.phone]?.ready == true {
            send(ChatPacket(kind: "incoming", text: call.project.name, call: id, voiceConfig: call.voiceConfig), to: call.phone)
            send(ChatPacket(kind: "opened", room: call.room, project: rooms[call.room]?.project, text: rooms[call.room]?.name, call: id, thread: rooms[call.room]?.thread), to: call.phone)
        } else { finish(id, "iPhone 离线或来电推送未配置") }
    }
    private func voiceEvent(_ event: StudioVoiceEvent, id: UUID, roomID: UUID) {
        guard let call = calls[id], call.room == roomID else { return }
        switch event {
        case .temporaryThread:
            calls[id]?.temporaryThread = true
            voiceLog.info("using temporary Codex voice thread for busy desktop chat")
        case .result(let text, let turnID):
            deliverText(text, role: "assistant", to: roomID, turnID: call.temporaryThread ? nil : turnID)
        case .thread(let thread):
            if !thread.isEmpty, rooms[roomID]?.thread != thread {
                rooms[roomID]?.thread = thread
                deliverThreadUpdate(for: roomID)
            }
        case .existingThread(let snapshot):
            guard var room = rooms[roomID] else { return }
            if let name = snapshot.title, !name.isEmpty, room.name != name {
                room.name = String(name.prefix(60))
                rooms[roomID] = room
                deliverThreadUpdate(for: roomID)
            }
        case .answer(let sdp):
            voiceLog.info("received voice SDP answer mode=\(call.voiceConfig.mode.rawValue, privacy: .public)")
            send(ChatPacket(kind: "answerSDP", text: sdp, call: id), to: call.phone)
            voiceChecks[id] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let pending = self?.calls[id], pending.connected == nil else { return }
                self?.finish(id, pending.mediaReady ? "实时语音服务响应超时，请检查 Mac 的语音配置。" : "iPhone 实时音频线路连接超时，请检查网络后重拨。")
            }
        case .iceCandidate(let cand):
            send(ChatPacket(kind: "voiceICE", call: id, iceCandidate: cand), to: call.phone)
        case .ready:
            voiceLog.info("voice provider ready mode=\(call.voiceConfig.mode.rawValue, privacy: .public)")
            calls[id]?.realtimeReady = true; markConnected(id)
        case .failed(let reason): finish(id, reason)
        case .line(let role, let text): deliverText(text, role: role, to: roomID)
        case .turnStarted(let turnID):
            if !call.temporaryThread { deliverThreadUpdate(for: roomID, turnID: turnID) }
        case .turnCompleted(let turnID):
            if !call.temporaryThread { deliverThreadUpdate(for: roomID, turnID: turnID) }
        case .closed:
            finish(id, call.connected == nil ? "实时语音连接已关闭，请在 Mac 检查所选语音服务和网络。" : "实时语音连接已结束")
        }
    }
    private func markConnected(_ id: UUID) {
        guard let call = calls[id], call.mediaReady, call.realtimeReady else { return }
        if call.connected == nil { calls[id]?.connected = Date() }
        deadlines.removeValue(forKey: id)?.cancel(); voiceChecks.removeValue(forKey: id)?.cancel()
        for device in Set([call.phone,call.origin]) { send(ChatPacket(kind: "state", text: "通话中", call: id), to: device) }
    }

    // MARK: - Stateless Catalog & Incremental Session Sync

    private func handleSyncCatalog(_ p: ChatPacket, from device: String) {
        refresh()
        let includeAll = p.includeAll == true
        let requestedIDs = Set(p.syncedProjects ?? [])
        let choices = orderedProjects
        let entries: [(key: String, project: StudioCatalogProject)] = choices.compactMap { choice in
            guard includeAll || requestedIDs.contains(choice.id), let project = catalog[choice.id] else { return nil }
            return (choice.id, project)
        }
        let inMemoryActive = broker.activeThreadIDs
        Task { [weak self] in
            let result = await Task.detached(priority: .userInitiated) {
                let reader = StudioCodexCatalog()
                let runningSet = reader.runningThreadIDs(inMemoryActive: inMemoryActive)
                var built: [CatalogProjectNode] = []
                for entry in entries {
                    let sessions = try reader.sessionSummaries(entry.project, limit: Int.max, runningThreadIDs: runningSet)
                    built.append(CatalogProjectNode(
                        projectID: entry.key,
                        name: entry.project.name,
                        sessions: sessions
                    ))
                }
                return (built, runningSet)
            }.result
            guard let self else { return }
            guard case let .success((nodes, runningSet)) = result else {
                self.send(ChatPacket(kind: "error", request: p.request, text: "无法读取 Mac 会话目录，请重新获取。"), to: device)
                return
            }
            self.knownRunningThreads = runningSet
            self.send(
                ChatPacket(
                    kind: "syncCatalog",
                    request: p.request,
                    choices: choices,
                    catalogNodes: nodes,
                    includeAll: includeAll, completeSessionCatalog: true
                ),
                to: device
            )
        }
    }

    private func handleSyncThread(_ p: ChatPacket, from device: String) {
        guard let threadID = p.thread, !threadID.isEmpty else { return }
        let resolvedProjectKey = p.project ?? p.room.flatMap { rooms[$0]?.project }
        if let resolvedProjectKey, catalog[resolvedProjectKey] == nil { refresh() }
        if let roomID = p.room, let resolvedProjectKey {
            _ = ensureActiveRoom(id: roomID, projectKey: resolvedProjectKey, thread: threadID, device: device)
        }
        let directory = resolvedProjectKey.flatMap { catalog[$0]?.directory } ?? FileManager.default.homeDirectoryForCurrentUser
        guard let cli = StudioMessages.findDesktopChatExecutable() else {
            if p.pagedHistory == true {
                send(ChatPacket(kind: "error", request: p.request, room: p.room, text: "主机暂时无法读取聊天历史", thread: threadID, syncRequestID: p.request), to: device)
                return
            }
            send(
                ChatPacket(
                    kind: "threadDelta",
                    room: p.room,
                    project: resolvedProjectKey,
                    lines: [],
                    thread: threadID,
                    hasMoreHistory: false,
                    syncRequestID: p.request, needsTurnRefresh: true
                ),
                to: device
            )
            return
        }
        let afterTurnID = p.afterTurnID
        let sinceMs = p.sinceTimestampMs
        let helper = RemoteTerminal.helper
        let recipient = sessions[device]
        let includeChanges = workspaceDevices.contains(device)
        Task { [weak self] in
            let result: (snapshot: StudioCLIThreadSnapshot?, catalogMs: Int64?) = await Task.detached(priority: .userInitiated) {
                let catalogMs = StudioCodexCatalog().threadUpdatedAtMs(threadID)
                guard let rpc = try? StudioCLI(cli, directory: directory, helper: helper) else {
                    return (nil, catalogMs)
                }
                let watchdog = Task {
                    try? await Task.sleep(for: .seconds(5))
                    rpc.close()
                }
                defer { watchdog.cancel(); rpc.close() }
                let snap = p.pagedHistory == true
                    ? try? rpc.readChatPage(threadID, before: p.historyCursor, knownHead: p.historyHeadID, afterTurnID: afterTurnID, includeChanges: includeChanges)
                    : try? rpc.readChatThread(threadID, afterTurnID: afterTurnID, sinceMs: sinceMs, includeChanges: includeChanges)
                return (snap, catalogMs)
            }.value
            guard let self, device == "local" || (recipient != nil && self.sessions[device] === recipient) else { return }
            guard let snapshot = result.snapshot else {
                if p.pagedHistory == true {
                    self.send(ChatPacket(kind: "error", request: p.request, room: p.room, text: "历史读取失败，请重试", thread: threadID, syncRequestID: p.request), to: device)
                    return
                }
                self.send(
                    ChatPacket(
                        kind: "threadDelta",
                        room: p.room,
                        project: resolvedProjectKey,
                        lines: [],
                        thread: threadID,
                        hasMoreHistory: false,
                        syncRequestID: p.request, needsTurnRefresh: true
                    ),
                    to: device
                )
                return
            }

            if let roomID = p.room, var room = self.rooms[roomID],
               let title = snapshot.title, !title.isEmpty, room.name != title {
                room.name = String(title.prefix(60))
                self.rooms[roomID] = room
            }

            let deltaTurns: [StudioCLIThreadSnapshot.Turn]
            if p.pagedHistory == true {
                deltaTurns = snapshot.turns
            } else if let afterTurnID, !afterTurnID.isEmpty,
               let matchIndex = snapshot.turns.lastIndex(where: { $0.id == afterTurnID }) {
                // A previous sync may have seen only the user item of this turn.
                // Keep the anchor so a later desktop reply can fill the same turn.
                deltaTurns = Array(snapshot.turns[matchIndex...])
            } else if let sinceMs, sinceMs > 0 {
                deltaTurns = snapshot.turns.filter { $0.completedAtMs > sinceMs || $0.startedAtMs > sinceMs }
            } else {
                deltaTurns = Array(snapshot.turns.suffix(40))
            }

            // Ping compares the catalog clock. Synthesized line dates may run ahead of it.
            let resolvedUpdatedMs = result.catalogMs ?? snapshot.updatedAtMs ?? 0
            let finalUpdatedMs: Int64? = resolvedUpdatedMs > 0 ? resolvedUpdatedMs : nil
            let finalTurnID = snapshot.turns.last?.id
            let needsTurnRefresh = snapshot.turns.last.map { $0.finishedStatus == nil } ?? false
            let resolvedTitle = snapshot.title ?? p.room.flatMap { self.rooms[$0]?.name }

            var allDeltaLines: [ChatLine] = []
            for turn in deltaTurns {
                for item in turn.items {
                    let text = p.supportsSyncTextParts == true ? item.text : String(item.text.prefix(8000))
                    let lineID = item.messageID(thread: threadID, turn: turn.id)
                    let lineDate = Date(timeIntervalSince1970: Double(item.timestampMs) / 1000.0)
                    let attached = item.clientID.flatMap { self.attachments.entry($0) }.flatMap { entry in
                        entry.project == resolvedProjectKey && (entry.thread == threadID || entry.room == p.room) ? entry : nil
                    }
                    allDeltaLines.append(ChatLine(
                        id: lineID,
                        role: item.role,
                        text: attached?.caption ?? text,
                        date: lineDate,
                        attachment: attached?.metadata ?? item.chatAttachment,
                        origin: .host,
                        codexTurnID: turn.id,
                        turnSequence: item.sequence,
                        changeRevision: item.changeRevision,
                        codexItemID: item.codexItemID,
                        turnTrace: item.turnTrace
                    ))
                }
            }

            if allDeltaLines.isEmpty {
                self.send(
                    ChatPacket(
                        kind: "threadDelta",
                        room: p.room,
                        project: resolvedProjectKey,
                        text: resolvedTitle,
                        lines: [],
                        thread: threadID,
                        lastTurnID: finalTurnID,
                        remoteUpdatedAtMs: finalUpdatedMs,
                        hasMoreHistory: false,
                        syncRequestID: p.request, needsTurnRefresh: needsTurnRefresh, pagedHistory: p.pagedHistory, historyCursor: snapshot.historyCursor
                    ),
                    to: device
                )
                return
            }

            // Chunk delta lines so each encrypted packet fits comfortably below relay envelope limits.
            var batches: [[ChatLine]] = []
            var currentBatch: [ChatLine] = []
            var currentBytes = 0
            for line in allDeltaLines {
                let traceBytes: Int = {
                    guard let trace = line.turnTrace else { return 0 }
                    return (try? JSONEncoder().encode(trace).count) ?? 1500
                }()
                let approxBytes = line.text.utf8.count + traceBytes + 200
                if !currentBatch.isEmpty && (currentBytes + approxBytes > 9_500 || currentBatch.count >= 12) {
                    batches.append(currentBatch)
                    currentBatch = []
                    currentBytes = 0
                }
                currentBatch.append(line)
                currentBytes += approxBytes
            }
            if !currentBatch.isEmpty {
                batches.append(currentBatch)
            }

            for (idx, batch) in batches.enumerated() {
                let isLast = idx == batches.count - 1
                let batchTurnID = isLast ? finalTurnID : batch.last?.codexTurnID
                let packet = ChatPacket(
                    kind: "threadDelta", room: p.room, project: resolvedProjectKey, text: resolvedTitle, lines: batch,
                    thread: threadID, lastTurnID: batchTurnID, remoteUpdatedAtMs: isLast ? finalUpdatedMs : nil,
                    hasMoreHistory: !isLast, syncRequestID: p.request, needsTurnRefresh: isLast ? needsTurnRefresh : nil,
                    pagedHistory: p.pagedHistory, historyCursor: isLast ? snapshot.historyCursor : nil
                )
                // A long snapshot can exceed the relay's outbound queue in one MainActor turn.
                for part in p.supportsSyncTextParts == true ? packet.splittingLongSyncLine() : [packet] {
                    if let recipient {
                        guard await recipient.transport.waitForHistoryCapacity(),
                              self.sessions[device] === recipient, recipient.ready else { return }
                    }
                    self.send(part, to: device)
                }
            }
        }
    }

    /// One-time read of an existing Codex thread when a client opens it for the first time.
    private func importThreadAndOpen(roomID: UUID, thread: String, directory: URL, request: UUID, device: String) {
        guard let cli = StudioMessages.findDesktopChatExecutable() else {
            if let room = rooms[roomID], room.members.contains(device) {
                send(ChatPacket(kind: "opened", request: request, room: roomID, project: room.project, text: room.name, thread: room.thread), to: device)
            }
            return
        }
        Task { [weak self] in
            let helper = RemoteTerminal.helper
            let snapshot: StudioCLIThreadSnapshot? = await Task.detached {
                guard let rpc = try? StudioCLI(cli, directory: directory, helper: helper) else { return nil }
                let watchdog = Task {
                    try? await Task.sleep(for: .seconds(3))
                    rpc.close()
                }
                defer { watchdog.cancel(); rpc.close() }
                return try? rpc.readThread(thread, chatSync: true)
            }.value
            guard let self, var room = rooms[roomID], room.members.contains(device) else { return }
            if let snapshot, room.thread == thread, activeCall(in: roomID) == nil {
                if let name = snapshot.title, !name.isEmpty, room.name != name {
                    room.name = String(name.prefix(60))
                    rooms[roomID] = room
                }
            }
            let (liveSettings, liveQueue) = await broker.syncThreadMetadata(threadID: thread, cwd: directory)
            send(
                ChatPacket(
                    kind: "opened",
                    request: request,
                    room: roomID,
                    project: room.project,
                    text: room.name,
                    thread: room.thread,
                    queueItems: liveQueue.isEmpty ? nil : liveQueue,
                    threadSettings: liveSettings
                ),
                to: device
            )
            if let snapshot, room.thread == thread, activeCall(in: roomID) == nil {
                for turn in snapshot.turns.suffix(20) {
                    for entry in turn.items {
                        if entry.role == "trace", let trace = entry.turnTrace {
                            let traceLine = ChatLine(
                                id: entry.messageID(thread: thread, turn: turn.id),
                                role: "trace",
                                text: entry.text,
                                origin: .host,
                                codexTurnID: turn.id,
                                turnSequence: 0,
                                turnTrace: trace
                            )
                            enqueueDelivery(
                                ChatPacket(kind: "lines", room: roomID, project: room.project, text: room.name, lines: [traceLine], thread: room.thread, turnID: turn.id),
                                to: device
                            )
                            continue
                        }
                        var attachment = entry.chatAttachment
                        var rest = entry.text.unicodeScalars[...]
                        repeat {
                            let part = rest.prefix(4000)
                            let packet = ChatPacket(
                                kind: "lines",
                                room: roomID,
                                project: room.project,
                                text: room.name,
                                lines: [ChatLine(
                                    role: entry.role,
                                    text: String(part),
                                    attachment: attachment,
                                    origin: .host,
                                    codexTurnID: turn.id,
                                    turnSequence: entry.sequence,
                                    codexItemID: entry.codexItemID
                                )],
                                thread: room.thread,
                                turnID: turn.id
                            )
                            enqueueDelivery(packet, to: device)
                            attachment = nil
                            rest = rest.dropFirst(part.count)
                        } while !rest.isEmpty
                    }
                }
            }
            self.pushActiveSnapshot(for: roomID, thread: thread, to: device)
        }
    }
    private func pushActiveSnapshot(for roomID: UUID, thread: String, to device: String) {
        guard let room = rooms[roomID], room.members.contains(device),
              let active = broker.cachedActiveSnapshot(for: thread) else { return }
        let settings = broker.cachedSettings(for: thread)
        send(
            ChatPacket(
                kind: "turnStateChanged",
                room: roomID,
                project: room.project,
                thread: thread,
                turnID: active.turnID,
                threadSettings: settings
            ),
            to: device
        )
        for trace in active.traces {
            send(
                ChatPacket(
                    kind: "traceUpdated",
                    room: roomID,
                    project: room.project,
                    text: room.name,
                    thread: thread,
                    turnID: trace.turnID,
                    turnTrace: trace
                ),
                to: device
            )
        }
        for assistant in active.streamingAssistants where !assistant.text.isEmpty {
            let line = ChatLine(
                id: ChatLine.deterministicID(threadID: thread, turnID: active.turnID, sequence: assistant.turnSequence, role: "assistant"),
                role: "assistant",
                text: assistant.text,
                origin: .host,
                codexTurnID: active.turnID,
                turnSequence: assistant.turnSequence,
                codexItemID: assistant.itemID,
                isStreaming: true
            )
            enqueueDelivery(
                ChatPacket(kind: "lines", room: roomID, project: room.project, text: room.name, lines: [line], thread: thread, turnID: active.turnID),
                to: device
            )
        }
    }
    private func deliverText(_ text: String, role: String, to room: UUID, turnID: String? = nil, replyPreview: Bool = false) {
        // Keep every encrypted packet below the relay envelope limit, including JSON escaping.
        var rest = text.unicodeScalars[...]
        while !rest.isEmpty {
            let part = rest.prefix(4000)
            var line = ChatLine(role: role, text: String(part), codexTurnID: turnID)
            if replyPreview { line.isReplyPreview = true }
            deliverLine(line, to: room, turnID: turnID)
            rest = rest.dropFirst(part.count)
        }
    }
    private func finish(_ id: UUID, _ reason: String) {
        guard let call = calls.removeValue(forKey: id) else { return }
        voiceLog.info("ended mode=\(call.voiceConfig.mode.rawValue, privacy: .public) offer=\(call.accepted) media=\(call.mediaReady) provider=\(call.realtimeReady)")
        deadlines.removeValue(forKey: id)?.cancel()
        voiceChecks.removeValue(forKey: id)?.cancel()
        call.bridge?.stop()
        call.rpc?.stopVoice()
        let summary = reason + (call.connected.map { " · \(max(0, Int(Date().timeIntervalSince($0)))) 秒" } ?? "")
        deliverLine(ChatLine(role: "call", text: summary), to: call.room)
        for device in Set([call.phone,call.origin]) {
            send(ChatPacket(kind: "ended", text: summary, call: id), to: device)
        }
    }

    private func submitToBroker(
        roomID: UUID,
        projectKey: String,
        cwd: URL,
        text: String,
        imagePaths: [String],
        audioPaths: [String],
        requestID: UUID,
        fromDevice: String
    ) {
        var input: [[String: Any]] = []
        if !text.isEmpty {
            input.append(["type": "text", "text": text, "text_elements": []])
        }
        for path in imagePaths {
            input.append(["type": "localImage", "path": path])
        }
        for path in audioPaths {
            input.append(["type": "localAudio", "path": path])
        }
        let existingThread = rooms[roomID]?.thread
        Task { [weak self] in
            guard let self else { return }
            do {
                let outcome = try await self.broker.submit(
                    threadID: existingThread,
                    cwd: cwd,
                    input: input,
                    clientMessageID: requestID
                )
                let isNewThread = self.rooms[roomID]?.thread == nil
                if self.rooms[roomID]?.thread != outcome.threadID {
                    self.rooms[roomID]?.thread = outcome.threadID
                }
                self.attachments.bind(requestID, room: roomID, thread: outcome.threadID)
                if isNewThread {
                    self.deliverThreadUpdate(for: roomID, turnID: outcome.turnID, clientMessageID: requestID)
                    for device in self.workspaceDevices {
                        self.send(ChatPacket(kind: "catalogChanged", project: projectKey), to: device)
                    }
                } else if let turnID = outcome.turnID {
                    self.deliverThreadUpdate(for: roomID, turnID: turnID, clientMessageID: requestID)
                }
            } catch {
                let reason = (error as? StudioCLIError)?.message ?? (error as? StudioLaunchError)?.message ?? error.localizedDescription
                if let room = self.rooms[roomID] {
                    for member in room.members {
                        self.send(
                            ChatPacket(kind: "rejected", request: requestID, room: roomID, project: room.project, text: reason, thread: room.thread),
                            to: member
                        )
                    }
                } else {
                    self.send(ChatPacket(kind: "rejected", request: requestID, room: roomID, project: projectKey, text: reason), to: fromDevice)
                }
            }
        }
    }

    private func handleSlashAction(
        _ action: ChatSlashActionRequest,
        roomID: UUID,
        room: ActiveRoom,
        project: StudioCatalogProject,
        from device: String
    ) {
        let cwd = room.cwdOverride ?? project.directory
        if action.command == .createWorktree {
            let helper = shellHelper
            Task { [weak self] in
                let created = await Task.detached(priority: .userInitiated) {
                    Result { try StudioGitService(directory: project.directory, helper: helper).createIsolatedWorktree(branch: action.argument) }
                }.value
                guard let self, var current = self.rooms[roomID] else { return }
                switch created {
                case .success(let worktreeURL):
                    current.cwdOverride = worktreeURL
                    self.rooms[roomID] = current
                    var settings = current.thread.flatMap { self.broker.cachedSettings(for: $0) }
                        ?? ChatThreadLiveSettings(threadID: current.thread, cwd: worktreeURL.path, ownerKind: "ours")
                    settings.cwd = worktreeURL.path
                    settings.isWorktree = true
                    for member in current.members {
                        self.send(
                            ChatPacket(kind: "threadSettingsChanged", room: roomID, project: current.project, thread: current.thread, threadSettings: settings),
                            to: member
                        )
                    }
                    self.deliverLine(ChatLine(role: "system", text: "已切换至隔离 Worktree：\(worktreeURL.path)"), to: roomID)
                case .failure(let error):
                    self.deliverLine(ChatLine(role: "system", text: "创建 Worktree 失败：\(error.localizedDescription)"), to: roomID)
                }
            }
            return
        }
        let defaultModel = configCache?.effectiveModelID
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.broker.performSlashAction(
                    threadID: self.rooms[roomID]?.thread,
                    cwd: cwd,
                    action: action,
                    defaultModel: defaultModel
                )
            } catch {
                let reason = (error as? StudioCLIError)?.message ?? (error as? StudioLaunchError)?.message ?? error.localizedDescription
                if action.command == .side {
                    let reply = ChatSideChatReply(
                        parentThreadID: self.rooms[roomID]?.thread ?? "",
                        sideThreadID: "",
                        question: action.argument ?? "",
                        answer: "",
                        trace: nil,
                        isStreaming: false,
                        error: reason
                    )
                    self.send(ChatPacket(kind: "sideChatReply", room: roomID, project: room.project, thread: room.thread, sideChat: reply), to: device)
                } else {
                    self.deliverLine(ChatLine(role: "system", text: reason), to: roomID)
                }
            }
        }
    }

    private func roomsMatching(threadID: String) -> [ActiveRoom] {
        rooms.values.filter { $0.thread == threadID }
    }

    private func handleBrokerEvent(_ event: HostCodexBroker.Event) {
        switch event {
        case .turnStarted(let threadID, let turnID, let clientMessageID, let settings):
            knownRunningThreads.insert(threadID)
            var notifiedDevices = Set<String>()
            for target in roomsMatching(threadID: threadID) {
                if let clientMessageID {
                    attachments.bind(clientMessageID, room: target.id, thread: threadID)
                }
                deliverThreadUpdate(for: target.id, turnID: turnID, clientMessageID: clientMessageID)
                let statePacket = ChatPacket(
                    kind: "turnStateChanged",
                    room: target.id,
                    project: target.project,
                    thread: threadID,
                    turnID: turnID,
                    threadSettings: settings
                )
                for member in target.members {
                    send(statePacket, to: member)
                    notifiedDevices.insert(member)
                }
                if let settings {
                    let settingsPacket = ChatPacket(
                        kind: "threadSettingsChanged",
                        room: target.id,
                        project: target.project,
                        thread: threadID,
                        threadSettings: settings
                    )
                    for member in target.members {
                        send(settingsPacket, to: member)
                    }
                }
            }
            let globalStart = ChatPacket(kind: "turnStateChanged", thread: threadID, turnID: turnID)
            for device in workspaceDevices where !notifiedDevices.contains(device) {
                send(globalStart, to: device)
            }

        case .userMessage(let threadID, let turnID, let clientMessageID, let text, let imageNames):
            let attachment: ChatAttachmentMeta? = imageNames.isEmpty
                ? nil
                : ChatAttachmentMeta(kind: "photo", names: imageNames, totalBytes: 0)
            let lineID = clientMessageID ?? ChatLine.deterministicID(threadID: threadID, turnID: turnID, sequence: 0, role: "user")
            let line = ChatLine(
                id: lineID,
                role: "user",
                text: text,
                attachment: attachment,
                origin: .host,
                codexTurnID: turnID,
                turnSequence: 0
            )
            for target in roomsMatching(threadID: threadID) {
                deliverLine(line, to: target.id, turnID: turnID)
            }

        case .streamDelta(let threadID, let payload):
            for target in roomsMatching(threadID: threadID) {
                let packet = ChatPacket(
                    kind: "streamDelta",
                    room: target.id,
                    project: target.project,
                    text: target.name,
                    thread: threadID,
                    turnID: payload.turnID,
                    streamDelta: payload
                )
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .traceUpdated(let threadID, let trace):
            for target in roomsMatching(threadID: threadID) {
                let packet = ChatPacket(
                    kind: "traceUpdated",
                    room: target.id,
                    project: target.project,
                    text: target.name,
                    thread: threadID,
                    turnID: trace.turnID,
                    turnTrace: trace
                )
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .assistantFinal(let threadID, let turnID, let itemID, let text, let turnSequence, _):
            for target in roomsMatching(threadID: threadID) {
                deliverAssistantFinal(text, threadID: threadID, turnID: turnID, itemID: itemID, turnSequence: turnSequence, to: target.id)
            }

        case .turnCompleted(let threadID, let turnID, let status, let settings):
            knownRunningThreads.remove(threadID)
            var notifiedDevices = Set<String>()
            for target in roomsMatching(threadID: threadID) {
                let statePacket = ChatPacket(
                    kind: "turnStateChanged",
                    room: target.id,
                    project: target.project,
                    text: status,
                    thread: threadID,
                    turnID: nil,
                    threadSettings: settings
                )
                for member in target.members {
                    send(statePacket, to: member)
                    notifiedDevices.insert(member)
                }
                deliverThreadUpdate(for: target.id, turnID: turnID)
            }
            let globalStop = ChatPacket(kind: "turnStateChanged", text: status, thread: threadID, turnID: nil)
            for device in workspaceDevices where !notifiedDevices.contains(device) {
                send(globalStop, to: device)
            }

        case .changes(let threadID, let turnID, let patch):
            let line = ChatLine(
                id: ChatLine.deterministicID(threadID: threadID, turnID: turnID, sequence: 0, role: "changes"),
                role: "changes",
                text: patch.text,
                origin: .host,
                codexTurnID: turnID,
                changeRevision: patch.revision
            )
            for target in roomsMatching(threadID: threadID) {
                let update = ChatPacket(kind: "turnChanges", room: target.id, project: target.project, lines: [line], thread: threadID)
                for member in target.members {
                    send(update, to: member)
                }
            }

        case .queueUpdated(let threadID, let items):
            for target in roomsMatching(threadID: threadID) {
                let packet = ChatPacket(kind: "queueUpdated", room: target.id, project: target.project, thread: threadID, queueItems: items)
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .settingsUpdated(let threadID, let settings):
            for target in roomsMatching(threadID: threadID) {
                var resolved = settings
                if target.cwdOverride != nil { resolved.isWorktree = true }
                let packet = ChatPacket(kind: "threadSettingsChanged", room: target.id, project: target.project, thread: threadID, threadSettings: resolved)
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .approvalRequested(let threadID, let approval):
            let targets = threadID.isEmpty ? Array(rooms.values) : roomsMatching(threadID: threadID)
            for target in targets {
                var prompt = approval
                prompt.room = target.id
                let packet = ChatPacket(kind: "approvalRequest", room: target.id, project: target.project, thread: target.thread, approval: prompt)
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .approvalClosed(let threadID, let approvalID):
            let targets = threadID.isEmpty ? Array(rooms.values) : roomsMatching(threadID: threadID)
            var recipients = Set<String>()
            for target in targets {
                recipients.formUnion(target.members)
            }
            if recipients.isEmpty {
                recipients = Set(sessions.keys)
                if local != nil { recipients.insert("local") }
            }
            for member in recipients {
                send(ChatPacket(kind: "approvalClosed", request: approvalID), to: member)
            }

        case .threadBound(let oldThreadID, let newThreadID, _, let notice, let settings):
            var affectedProjects = Set<String>()
            for room in Array(rooms.values) where oldThreadID != nil && room.thread == oldThreadID {
                var updated = room
                updated.thread = newThreadID
                rooms[room.id] = updated
                affectedProjects.insert(room.project)
                let packet = ChatPacket(
                    kind: "threadForked",
                    room: room.id,
                    project: room.project,
                    text: notice,
                    thread: newThreadID,
                    threadSettings: settings
                )
                for member in room.members {
                    send(packet, to: member)
                }
            }
            for projectKey in affectedProjects {
                for device in workspaceDevices {
                    send(ChatPacket(kind: "catalogChanged", project: projectKey), to: device)
                }
            }

        case .sideReply(let parentThreadID, let reply):
            for target in roomsMatching(threadID: parentThreadID) {
                let packet = ChatPacket(kind: "sideChatReply", room: target.id, project: target.project, thread: parentThreadID, sideChat: reply)
                for member in target.members {
                    send(packet, to: member)
                }
            }

        case .notice(let threadID, let text):
            for target in roomsMatching(threadID: threadID) {
                deliverLine(ChatLine(role: "system", text: text), to: target.id)
            }
        }
    }

    private func deliverAssistantFinal(_ text: String, threadID: String, turnID: String, itemID: String, turnSequence: Int, to roomID: UUID) {
        var rest = text.unicodeScalars[...]
        var chunkIndex = 0
        while !rest.isEmpty {
            let part = rest.prefix(4000)
            let lineID = chunkIndex == 0
                ? ChatLine.deterministicID(threadID: threadID, turnID: turnID, sequence: turnSequence, role: "assistant")
                : UUID()
            let line = ChatLine(
                id: lineID,
                role: "assistant",
                text: String(part),
                origin: .host,
                codexTurnID: turnID,
                turnSequence: turnSequence,
                codexItemID: chunkIndex == 0 ? itemID : "\(itemID)#\(chunkIndex)",
                isStreaming: false
            )
            deliverLine(line, to: roomID, turnID: turnID)
            rest = rest.dropFirst(part.count)
            chunkIndex += 1
        }
    }

    private func resolveShellDirectory(for projectKey: String?) -> URL {
        refresh()
        if let key = projectKey, let project = catalog[key] {
            return project.directory
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    private func abbreviateHome(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }

    private func ensureShell(for key: ShellKey, projectKey: String?, directory: URL? = nil) throws -> StudioChatShell {
        if let shell = shells[key] { return shell }
        let shell = try StudioChatShell(directory: directory ?? resolveShellDirectory(for: projectKey), helper: shellHelper)
        shells[key] = shell
        return shell
    }

    private func handleShellOpen(projectKey: String?, key: ShellKey, directory: URL? = nil) {
        let hostLabel = Host.current().localizedName ?? "Mac"
        do {
            let shell = try ensureShell(for: key, projectKey: projectKey, directory: directory)
            send(ChatPacket(kind: "shellState", text: hostLabel, cwd: abbreviateHome(shell.lastDirectory.path), terminalID: key.window), to: key.device)
        } catch {
            send(ChatPacket(kind: "shellState", text: hostLabel, exitCode: 1, terminalID: key.window), to: key.device)
        }
    }

    private func handleShellExec(request: UUID, projectKey: String?, command: String, key: ShellKey) {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 16_000 else { return }
        do {
            let shell = try ensureShell(for: key, projectKey: projectKey)
            shell.executeDetailed(trimmed) { [weak self, weak shell] output, exitCode, cwd, alive in
                Task { @MainActor [weak self, weak shell] in
                    guard let self, let shell, self.shells[key] === shell else { return }
                    if !alive { self.shells.removeValue(forKey: key) }
                    let packet = ChatPacket(kind: "shellOutput", request: request, text: output, exitCode: exitCode,
                                            cwd: self.abbreviateHome(cwd), terminalID: key.window)
                    if key.window == nil { self.send(packet, to: key.device) }
                    else { self.enqueueDelivery(packet, to: key.device) }
                }
            }
        } catch {
            send(ChatPacket(kind: "shellOutput", request: request, text: "无法启动本地终端：\(error.localizedDescription)", exitCode: 1, terminalID: key.window), to: key.device)
        }
    }

    private func handleChatAttachment(device: String, requestID: UUID, roomID: UUID, projectKey: String?, thread: String?,
                                      savedURLs: [URL], names: [String], caption: String?) throws {
        refresh()
        guard let resolvedKey = projectKey ?? rooms[roomID]?.project,
              let room = ensureActiveRoom(id: roomID, projectKey: resolvedKey, thread: thread, device: device),
              room.project == resolvedKey, let project = catalog[room.project] else {
            throw StudioGitService.Failure("文件已保存到 Mac。请重新选择聊天室后发送给 Codex。")
        }
        if let existing = attachments.entry(requestID) {
            guard existing.project == room.project, existing.room == roomID else { throw CocoaError(.fileReadNoPermission) }
            send(ChatPacket(kind: "ack", request: requestID, room: roomID), to: device)
            return
        }
        guard !processedRequests.contains(requestID) else { throw CocoaError(.fileWriteFileExists) }
        let metadata = try attachments.save(savedURLs, names: names, id: requestID, room: roomID, project: room.project, thread: room.thread, caption: caption ?? "")
        _ = recordProcessed(requestID)
        send(ChatPacket(kind: "ack", request: requestID, room: roomID), to: device)
        let line = ChatLine(id: requestID, role: "user", text: caption ?? "", attachment: metadata, origin: .host)
        for target in rooms.values where target.id == roomID || (room.thread != nil && target.thread == room.thread && target.project == room.project) {
            deliverLine(line, to: target.id)
        }

        var imagePaths: [String] = []
        var audioPaths: [String] = []
        var otherPaths: [String] = []
        for url in savedURLs {
            let ext = url.pathExtension.lowercased()
            if StudioChatAttachments.images.contains(ext) {
                imagePaths.append(Self.normalizedImagePath(for: url))
            } else if ["wav", "mp3", "m4a", "aac", "flac", "ogg"].contains(ext) {
                audioPaths.append(url.path)
            } else {
                otherPaths.append(url.path)
            }
        }

        let trimmedCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if imagePaths.isEmpty && trimmedCaption.isEmpty && !workspaceDevices.contains(device) {
            let names = savedURLs.map(\.lastPathComponent).joined(separator: "、")
            deliverLine(ChatLine(role: "system", text: "已保存到本机 ~/Downloads/ForConnect：\(names)"), to: roomID)
            return
        }

        var promptParts: [String] = []
        if !otherPaths.isEmpty {
            promptParts.append("用户上传了文件到本机：\n" + otherPaths.map { "- \($0)" }.joined(separator: "\n"))
        }
        if !trimmedCaption.isEmpty {
            promptParts.append(trimmedCaption)
        } else if !imagePaths.isEmpty {
            promptParts.append("请查看我发送的图片并协助处理。")
        } else {
            promptParts.append("请查看我发送的附件。")
        }
        let finalPrompt = promptParts.joined(separator: "\n\n")
        let cwd = room.cwdOverride ?? project.directory
        submitToBroker(roomID: roomID, projectKey: room.project, cwd: cwd, text: finalPrompt, imagePaths: imagePaths, audioPaths: audioPaths, requestID: requestID, fromDevice: device)
    }

    private static func normalizedImagePath(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        guard ext == "heic" || ext == "heif" else { return url.path }
        guard let image = NSImage(contentsOf: url),
              let tiff = image.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.88]) else {
            return url.path
        }
        let converted = url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".jpg")
        if (try? jpeg.write(to: converted, options: .atomic)) != nil {
            return converted.path
        }
        return url.path
    }
}
