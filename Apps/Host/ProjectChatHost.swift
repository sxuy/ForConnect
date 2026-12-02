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
    // A shared call transcript may have two readers. Its interactive shell and menus belong to the sending device.
    private struct CommandContext: Hashable { var room: UUID; var device: String }
    private var engines: [CommandContext: StudioMessages] = [:]
    private var desktopReplies: [CommandContext: (message: UUID, expires: Date)] = [:]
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

    private var modelConfigBusy = false
    private let shellHelper: URL

    init(shellHelper: URL? = nil) { self.shellHelper = shellHelper ?? RemoteTerminal.helper }
    weak var local: ProjectChatClient?
    weak var transport: RelayTransport?
    weak var files: FileTransferHost?

    func attachFileHost(_ host: FileTransferHost) {
        files = host
        host.sendFallbackSignal = { [weak self] device, raw in
            self?.send(ChatPacket(kind: "fileSignal", text: raw), to: device)
        }
        host.onChatAttachment = { [weak self] device, requestID, roomID, projectKey, thread, savedURLs, caption in
            self?.handleChatAttachment(device: device, requestID: requestID, roomID: roomID, projectKey: projectKey, thread: thread, savedURLs: savedURLs, caption: caption)
        }
    }
    func bind(_ client: ProjectChatClient, transport: RelayTransport) {
        local = client; self.transport = transport
        client.bindLocal(hostID: "local") { [weak self] p in self?.receive(p, from: "local") }
        refresh(); list("local")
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
        desktopReplies = desktopReplies.filter { $0.key.device != device }
        sessions.removeValue(forKey: device)?.reset()
        pendingDeliveries.removeValue(forKey: device)
        for key in Array(shells.keys) where key.device == device {
            shells.removeValue(forKey: key)?.close()
        }
        for call in Array(calls.values) where [call.phone,call.origin].contains(device) { finish(call.id, "配对已撤销") }
        for room in Array(rooms.values) where room.members.contains(device) {
            engines.removeValue(forKey: CommandContext(room: room.id, device: device))?.stop()
            rooms[room.id]?.members.remove(device)
            if rooms[room.id]?.members.isEmpty == true { rooms.removeValue(forKey: room.id) }
        }
    }
    func disconnected() {
        for call in Array(calls.values) { finish(call.id, "主机连接已断开") }
        local?.ready = false; local?.status = "主机离线"; local?.localSend = nil
        sessions.removeAll()
        pendingDeliveries.removeAll()
    }
    func stop() {
        disconnected()
        for shell in shells.values { shell.close() }
        shells.removeAll()
        for engine in engines.values { engine.stop() }
        engines.removeAll()
        rooms.removeAll()
        desktopReplies.removeAll()
        processedRequests.removeAll()
    }
    func detach(_ device: String) {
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
        if let data = try? JSONEncoder().encode(packet) { sessions[device]?.send(data) }
    }
    private func list(_ device: String) {
        send(ChatPacket(kind: "catalog", choices: orderedProjects, supportsTerminalWindows: true, supportsModelConfig: true), to: device)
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
    private func deliverThreadUpdate(for roomID: UUID, turnID: String? = nil, clientMessageID: UUID? = nil) {
        guard let room = rooms[roomID] else { return }
        for device in room.members {
            let packet = ChatPacket(kind: "thread", room: roomID, project: room.project, text: room.name, thread: room.thread,
                                    turnID: turnID, clientMessageID: clientMessageID)
            enqueueDelivery(packet, to: device)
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
    private func handleModelConfig(_ packet: ChatPacket, from device: String) {
        func reply(_ error: String) {
            send(ChatPacket(kind: "modelConfigResult", request: packet.request, text: error), to: device)
        }
        guard !modelConfigBusy else { return reply("Mac 正在处理模型配置，请稍后重试。") }
        guard let executable = StudioMessages(appSession: true).desktopChatExecutable else {
            return reply("Mac 上未找到 Codex。")
        }
        let helper = shellHelper
        modelConfigBusy = true
        Task {
            defer { modelConfigBusy = false }
            do {
                let config = try await Task.detached {
                    let rpc = try StudioCLI(executable, directory: FileManager.default.homeDirectoryForCurrentUser, helper: helper)
                    let timeout = DispatchWorkItem { rpc.close() }
                    DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
                    defer { timeout.cancel(); rpc.close() }
                    let state: StudioCLIConfigState
                    if packet.kind == "modelConfigSet" {
                        guard let id = packet.modelID else { throw StudioModelConfigError.emptyModel }
                        state = try rpc.writeModelConfig(model: id, effort: packet.reasoningEffort)
                    } else {
                        state = try rpc.readModelConfig()
                    }
                    return CodexModelConfigSummary(selectedModel: state.selectedModel, selectedEffort: state.selectedEffort,
                        availableModels: state.models.map {
                            CodexModelOption(id: $0.id, displayName: $0.displayName, description: $0.description,
                                             efforts: $0.efforts, defaultEffort: $0.defaultEffort, isDefault: $0.isDefault)
                        })
                }.value
                send(ChatPacket(kind: "modelConfigResult", request: packet.request, modelConfig: config), to: device)
            } catch {
                reply((error as? StudioModelConfigError)?.errorDescription ?? "Mac 无法确认 Codex 配置，请重新读取后重试。")
            }
        }
    }

    private func receive(_ p: ChatPacket, from device: String) {
        switch p.kind {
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
            if let id = p.room, let pending = desktopReplies[CommandContext(room: id, device: device)] {
                if pending.expires > Date() { hasUpdate = true }
                else { desktopReplies.removeValue(forKey: CommandContext(room: id, device: device)) }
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
            let shouldImportCodexThread = p.cursor == 0 && room.thread != nil && activeCall(in: id) == nil
            if shouldImportCodexThread, let thread = room.thread, let project = catalog[room.project] {
                importThreadAndOpen(roomID: id, thread: thread, directory: project.directory, request: p.request, device: device)
            } else {
                send(ChatPacket(kind: "opened", request: p.request, room: id, project: room.project, text: room.name, thread: room.thread), to: device)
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
            deliverLine(ChatLine(id: p.request, role: "user", text: text), to: id, excluding: device)
            let context = CommandContext(room: id, device: device)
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
            let engine = obtainEngine(for: context, room: room, project: project)

            if text.split(whereSeparator: { $0.isWhitespace }).first == "/project" {
                list(device); return
            }
            engine.updateAppThread(rooms[id]?.thread)
            engine.appInput(p.request, text: text)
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
            let engine = StudioMessages(appSession: true)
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
                    finish(id, "请先在 Mac 主机的「消息调度 → 项目电话」中完成第三方语音 API 配置")
                    return
                }
                let rpc: StudioCLI?
                do {
                    rpc = try engine.executable.map { try StudioCLI($0, directory: call.project.directory, helper: RemoteTerminal.helper) }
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
                guard let cli = engine.executable else { finish(id, StudioLaunchError.missingCLI.message); return }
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
            send(ChatPacket(kind: "ended", text: "请先在 Mac 主机的「消息调度 → 项目电话」中完成第三方语音 API 配置", call: id), to: origin)
            return
        }
        let phones = devices.filter { $0.hardwareModel?.hasPrefix("iPhone") == true }
        let voiceCapable = devices.filter { device in ["iPhone", "iPad"].contains { device.hardwareModel?.hasPrefix($0) == true } }
        let preferred = UserDefaults.standard.string(forKey: "chat.defaultPhone")
        let target = voiceCapable.first { $0.id == origin } ?? phones.first { $0.id == preferred } ?? (phones.count == 1 ? phones.first : nil)
        guard let phone = target else { send(ChatPacket(kind: "ended", text: "请在主机的消息调度中指定已配对的默认 iPhone", call: id), to: origin); return }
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
        Task { [weak self] in
            let nodes: [CatalogProjectNode] = await Task.detached(priority: .userInitiated) {
                let reader = StudioCodexCatalog()
                var built: [CatalogProjectNode] = []
                for entry in entries {
                    let sessions = (try? reader.sessionSummaries(entry.project, limit: 50)) ?? []
                    built.append(CatalogProjectNode(
                        projectID: entry.key,
                        name: entry.project.name,
                        sessions: sessions
                    ))
                }
                return built
            }.value
            guard let self else { return }
            self.send(
                ChatPacket(
                    kind: "syncCatalog",
                    choices: choices,
                    catalogNodes: nodes,
                    includeAll: includeAll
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
        guard let cli = StudioMessages(appSession: true).desktopChatExecutable else {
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
                    ? try? rpc.readChatPage(threadID, before: p.historyCursor, knownHead: p.historyHeadID, afterTurnID: afterTurnID)
                    : try? rpc.readChatThread(threadID, afterTurnID: afterTurnID, sinceMs: sinceMs)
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

            if let roomID = p.room {
                let context = CommandContext(room: roomID, device: device)
                if let pending = self.desktopReplies[context],
                   let turn = snapshot.turns.last(where: { $0.items.contains { $0.clientID == pending.message } }),
                   let status = turn.finishedStatus {
                    self.desktopReplies.removeValue(forKey: context)
                    if status != "completed" {
                        self.deliverLine(ChatLine(role: "system", text: status == "failed" ? "桌面 Codex 执行失败，请查看原会话。" : "桌面 Codex 已中断本轮。"), to: roomID)
                    }
                }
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
                    allDeltaLines.append(ChatLine(
                        id: lineID,
                        role: item.role,
                        text: text,
                        date: lineDate,
                        attachment: item.chatAttachment,
                        origin: .host,
                        codexTurnID: turn.id,
                        turnSequence: item.sequence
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
                let approxBytes = line.text.utf8.count + 200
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
        guard let cli = StudioMessages(appSession: true).desktopChatExecutable else {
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
                return try? rpc.readThread(thread)
            }.value
            guard let self, var room = rooms[roomID], room.members.contains(device) else { return }
            if let snapshot, room.thread == thread, activeCall(in: roomID) == nil {
                if let name = snapshot.title, !name.isEmpty, room.name != name {
                    room.name = String(name.prefix(60))
                    rooms[roomID] = room
                }
            }
            send(ChatPacket(kind: "opened", request: request, room: roomID, project: room.project, text: room.name, thread: room.thread), to: device)
            if let snapshot, room.thread == thread, activeCall(in: roomID) == nil {
                for turn in snapshot.turns.suffix(20) {
                    for entry in turn.items {
                        var attachment = entry.chatAttachment
                        var rest = entry.text.unicodeScalars[...]
                        repeat {
                            let part = rest.prefix(4000)
                            let packet = ChatPacket(
                                kind: "lines",
                                room: roomID,
                                project: room.project,
                                text: room.name,
                                lines: [ChatLine(role: entry.role, text: String(part), attachment: attachment)],
                                thread: room.thread
                            )
                            enqueueDelivery(packet, to: device)
                            attachment = nil
                            rest = rest.dropFirst(part.count)
                        } while !rest.isEmpty
                    }
                }
            }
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

    private func obtainEngine(for context: CommandContext, room: ActiveRoom, project: StudioCatalogProject) -> StudioMessages {
        if let existing = engines[context] { return existing }
        let engine = StudioMessages(appSession: true)
        let id = room.id
        let pairedDevice = context.device != "local" && (sessions[context.device] != nil || devices.contains { $0.id == context.device })
        engine.configureApp(project: StudioProject(id: id, directory: project.directory), thread: room.thread, pairedDevice: pairedDevice)
        if pairedDevice {
            engine.appDesktopNotice = { [weak self] message, text in
                // While a remote-started desktop turn is outstanding, a ping must
                // also catch a late final item when the catalog timestamp is unchanged.
                self?.desktopReplies[context] = (message, Date().addingTimeInterval(3600))
                self?.deliverLine(ChatLine(role: "system", text: text), to: id)
            }
        }
        engine.appTurnStarted = { [weak self] thread, turnID, messageID in
            self?.rooms[id]?.thread = thread
            self?.deliverThreadUpdate(for: id, turnID: turnID, clientMessageID: messageID)
        }
        engine.appReply = { [weak self] _, reply, thread, turnID, preview in
            guard let self else { return }
            if let thread, !thread.isEmpty, rooms[id]?.thread != thread {
                rooms[id]?.thread = thread
            }
            deliverText(reply, role: "assistant", to: id, turnID: turnID, replyPreview: preview)
        }
        engine.appTurnCompleted = { [weak self] thread, turnID in
            guard let self else { return }
            if !thread.isEmpty, rooms[id]?.thread != thread {
                rooms[id]?.thread = thread
            }
            deliverThreadUpdate(for: id, turnID: turnID)
        }
        engine.appRejected = { [weak self] request, reason in
            guard let self, let requestID = UUID(uuidString: request), let room = rooms[id] else { return }
            for device in room.members {
                send(ChatPacket(kind: "rejected", request: requestID, room: id, project: room.project, text: reason, thread: room.thread), to: device)
            }
        }
        engines[context] = engine
        return engine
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

    private func handleChatAttachment(device: String, requestID: UUID, roomID: UUID, projectKey: String?, thread: String?, savedURLs: [URL], caption: String?) {
        guard !savedURLs.isEmpty else { return }
        if !recordProcessed(requestID) {
            send(ChatPacket(kind: "ack", request: requestID, room: roomID), to: device)
            return
        }
        send(ChatPacket(kind: "ack", request: requestID, room: roomID), to: device)

        refresh()
        let resolvedKey = projectKey ?? rooms[roomID]?.project ?? catalog.keys.sorted().first
        guard let resolvedKey,
              let room = ensureActiveRoom(id: roomID, projectKey: resolvedKey, thread: thread, device: device),
              let project = catalog[room.project] else {
            return
        }

        let imageExts: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tiff"]
        var imagePaths: [String] = []
        var otherPaths: [String] = []
        for url in savedURLs {
            let ext = url.pathExtension.lowercased()
            if imageExts.contains(ext) {
                imagePaths.append(Self.normalizedImagePath(for: url))
            } else {
                otherPaths.append(url.path)
            }
        }

        let trimmedCaption = caption?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if imagePaths.isEmpty && trimmedCaption.isEmpty {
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
        }
        let finalPrompt = promptParts.joined(separator: "\n\n")
        let context = CommandContext(room: roomID, device: device)
        let engine = obtainEngine(for: context, room: room, project: project)
        engine.updateAppThread(rooms[roomID]?.thread)
        engine.appAttachmentInput(requestID, text: finalPrompt, imagePaths: imagePaths)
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
        let converted = url.deletingPathExtension().appendingPathExtension("jpg")
        if (try? jpeg.write(to: converted, options: .atomic)) != nil {
            return converted.path
        }
        return url.path
    }
}
