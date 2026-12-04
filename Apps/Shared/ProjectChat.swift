import Foundation
import CryptoKit
import SwiftUI

struct ChatChoice: Codable, Identifiable, Hashable {
    var id: String
    var name: String
}

enum ChatDeliveryState: String, Codable, Equatable {
    case sending
    case delivered
}

struct ChatAttachmentMeta: Codable, Equatable {
    var kind: String
    var names: [String]
    var totalBytes: Int64
    var localFiles: [String]? = nil
    var transferID: UUID? = nil
}

struct ChatLine: Codable, Identifiable, Equatable {
    var id = UUID()
    var role: String
    var text: String
    var date = Date()
    var delivery: ChatDeliveryState? = nil
    var attachment: ChatAttachmentMeta? = nil
    var origin: MessageOrigin = .client
    var codexTurnID: String? = nil
    var turnSequence: Int = 0
    var isReplyPreview: Bool? = nil
    var changeRevision: Int?
    var codexItemID: String? = nil
    var isStreaming: Bool? = nil
    var turnTrace: ChatTurnTrace? = nil

    var localOnly: Bool {
        get { origin == .localOnly }
        set { origin = newValue ? .localOnly : .client }
    }

    init(
        id: UUID = UUID(),
        role: String,
        text: String,
        date: Date = Date(),
        delivery: ChatDeliveryState? = nil,
        attachment: ChatAttachmentMeta? = nil,
        origin: MessageOrigin = .client,
        codexTurnID: String? = nil,
        turnSequence: Int = 0,
        changeRevision: Int? = nil,
        codexItemID: String? = nil,
        isStreaming: Bool? = nil,
        turnTrace: ChatTurnTrace? = nil
    ) {
        self.id = id
        self.role = role
        self.text = text
        self.date = date
        self.delivery = delivery
        self.attachment = attachment
        self.origin = origin
        self.codexTurnID = codexTurnID
        self.turnSequence = turnSequence
        self.changeRevision = changeRevision
        self.codexItemID = codexItemID
        self.isStreaming = isStreaming
        self.turnTrace = turnTrace
    }

    private enum CodingKeys: String, CodingKey {
        case id, role, text, date, delivery, attachment, origin, codexTurnID, turnSequence, isReplyPreview, changeRevision
        case codexItemID, isStreaming, turnTrace
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        role = try c.decode(String.self, forKey: .role)
        text = try c.decode(String.self, forKey: .text)
        date = try c.decodeIfPresent(Date.self, forKey: .date) ?? Date()
        delivery = try c.decodeIfPresent(ChatDeliveryState.self, forKey: .delivery)
        attachment = try c.decodeIfPresent(ChatAttachmentMeta.self, forKey: .attachment)
        origin = try c.decodeIfPresent(MessageOrigin.self, forKey: .origin) ?? .client
        codexTurnID = try c.decodeIfPresent(String.self, forKey: .codexTurnID)
        turnSequence = try c.decodeIfPresent(Int.self, forKey: .turnSequence) ?? 0
        isReplyPreview = try c.decodeIfPresent(Bool.self, forKey: .isReplyPreview)
        changeRevision = try c.decodeIfPresent(Int.self, forKey: .changeRevision)
        codexItemID = try c.decodeIfPresent(String.self, forKey: .codexItemID)
        isStreaming = try c.decodeIfPresent(Bool.self, forKey: .isStreaming)
        turnTrace = try c.decodeIfPresent(ChatTurnTrace.self, forKey: .turnTrace)
    }

    static func deterministicID(threadID: String, turnID: String, sequence: Int, role: String) -> UUID {
        let seed = "forconnect.turnline.v1:\(threadID):\(turnID):\(sequence):\(role)"
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x50
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }
}

struct SessionRowItem: Identifiable, Equatable {
    var id: UUID { roomID }
    var roomID: UUID
    var projectID: String
    var threadID: String?
    var title: String
    var previewText: String?
    var isDraft: Bool
    var isOutgoing: Bool
    var delivery: ChatDeliveryState?
    var updatedAt: Date
    var isPinned = false
    var isRunning = false
    var runningStatusText: String? = nil
}

struct ProjectSessionGroup: Identifiable, Equatable {
    var id: String { projectID }
    var projectID: String
    var projectName: String
    var isCollapsed: Bool
    var sessions: [SessionRowItem]
    var isPinned = false
}

struct TimelineVideoItem: Equatable {
    var id: UUID
    var started: Date
    var duration: TimeInterval
    var completed: Bool
}

enum ChatTimelineEntry: Identifiable, Equatable {
    case capsule(id: String, date: Date, text: String, isFromHost: Bool)
    case line(ChatLine, tail: Bool)
    case video(TimelineVideoItem)

    var id: String {
        switch self {
        case .capsule(let id, _, _, _): id
        case .line(let line, _): line.id.uuidString
        case .video(let entry): "video-\(entry.id.uuidString)"
        }
    }

    var date: Date {
        switch self {
        case .capsule(_, let date, _, _): date
        case .line(let line, _): line.date
        case .video(let entry): entry.started
        }
    }
}

enum ChatTimelineBuilder {
    private enum RawItem {
        case line(ChatLine)
        case video(TimelineVideoItem)

        var date: Date {
            switch self {
            case .line(let line): line.date
            case .video(let v): v.started
            }
        }
    }

    static func timeText(for date: Date, calendar: Calendar = .current) -> String {
        let components = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", components.hour ?? 0, components.minute ?? 0)
    }

    static func dayText(for date: Date, calendar: Calendar = .current, now: Date = Date()) -> String {
        if calendar.isDate(date, inSameDayAs: now) {
            return "今天"
        }
        return date.formatted(.dateTime.month().day().weekday())
    }

    static func build(
        lines: [ChatLine],
        videos: [TimelineVideoItem] = [],
        calendar: Calendar = .current,
        now: Date = Date()
    ) -> [ChatTimelineEntry] {
        let firstDate = lines.first?.date ?? .distantFuture
        let matchingVideos = videos.filter { $0.started >= firstDate }
        var raw: [RawItem] = lines.map { .line($0) } + matchingVideos.map { .video($0) }
        // Preserve stable relative order for identical timestamps.
        let indexed = raw.enumerated().map { ($0.offset, $0.element) }
        raw = indexed.sorted { lhs, rhs in
            if lhs.1.date != rhs.1.date { return lhs.1.date < rhs.1.date }
            return lhs.0 < rhs.0
        }.map(\.1)

        var result: [ChatTimelineEntry] = []
        var currentDay: Date?
        var activeHostTurnKey: String?

        for (index, item) in raw.enumerated() {
            let dayStart = calendar.startOfDay(for: item.date)
            let isNewDay = currentDay.map { !calendar.isDate($0, inSameDayAs: dayStart) } ?? true

            if case .line(let line) = item, line.origin == .host {
                let turnKey = line.codexTurnID ?? line.id.uuidString
                let hhmm = timeText(for: line.date, calendar: calendar)
                if isNewDay {
                    let dayLabel = dayText(for: line.date, calendar: calendar, now: now)
                    result.append(.capsule(
                        id: "host-day-\(Int64(dayStart.timeIntervalSince1970))-\(turnKey)",
                        date: line.date,
                        text: "\(dayLabel) \(hhmm) · 来自 host",
                        isFromHost: true
                    ))
                    currentDay = dayStart
                    activeHostTurnKey = turnKey
                } else if activeHostTurnKey != turnKey {
                    result.append(.capsule(
                        id: "host-turn-\(turnKey)",
                        date: line.date,
                        text: "\(hhmm) · 来自 host",
                        isFromHost: true
                    ))
                    activeHostTurnKey = turnKey
                }
            } else {
                activeHostTurnKey = nil
                if isNewDay {
                    let dayLabel = dayText(for: item.date, calendar: calendar, now: now)
                    result.append(.capsule(
                        id: "day-\(Int64(dayStart.timeIntervalSince1970))",
                        date: dayStart,
                        text: dayLabel,
                        isFromHost: false
                    ))
                    currentDay = dayStart
                }
            }

            switch item {
            case .video(let video):
                result.append(.video(video))
            case .line(let line):
                var tail = true
                if index + 1 < raw.count, case .line(let following) = raw[index + 1],
                   calendar.isDate(line.date, inSameDayAs: following.date),
                   following.role == line.role,
                   following.origin == line.origin,
                   following.date.timeIntervalSince(line.date) < 300 {
                    if line.origin == .host {
                        let k1 = line.codexTurnID ?? line.id.uuidString
                        let k2 = following.codexTurnID ?? following.id.uuidString
                        if k1 == k2 { tail = false }
                    } else {
                        tail = false
                    }
                }
                result.append(.line(line, tail: tail))
            }
        }
        return result
    }
}

struct HostChatPreview: Equatable {
    var text: String
    var isDraft: Bool
    var isOutgoing: Bool
    var delivery: ChatDeliveryState?
    var date: Date?
}

struct TerminalEntry: Identifiable, Equatable {
    var id: UUID
    var command: String
    var cwd: String
    var output: String = ""
    var exitCode: Int? = nil
    var running: Bool = true
    var date = Date()
}

@MainActor final class TerminalSessionState: ObservableObject, Identifiable {
    let id = UUID()
    let hostID: String
    let project: String?
    let openedAt = Date()
    let number: Int
    @Published var hostLabel: String
    @Published var cwd = "~"
    @Published var entries: [TerminalEntry] = []
    @Published var draft = ""
    var history: [String] = []
    var historyCursor: Int?

    init(number: Int, hostID: String, hostLabel: String, project: String?) {
        self.number = number
        self.hostID = hostID
        self.hostLabel = hostLabel
        self.project = project
    }

    var running: Bool { entries.contains(where: \.running) }

    static func stripANSI(_ raw: String) -> String {
        let pattern = "\u{001B}\\[[0-9;?]*[ -/]*[@-~]|\u{001B}\\][^\u{0007}\u{001B}]*(\u{0007}|\u{001B}\\\\)"
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return raw }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        return regex.stringByReplacingMatches(in: raw, range: range, withTemplate: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
    }
}

/// Points at the first unread message, including when a single turn spans pages.
struct ChatHistoryCursor: Codable, Hashable, Sendable {
    static let pageSize = 20
    var batch: String?
    var turn: String
    var role: String
    var sequence: Int
}

/// Carried inside the signed, encrypted pairing channel.
struct ChatPacket: Codable {
    struct TextPart: Codable {
        let byteOffset: Int
        let totalBytes: Int
    }
    var kind: String
    var request = UUID()
    var room: UUID?
    var project: String?
    var text: String?
    var choices: [ChatChoice]?
    var rooms: [ChatChoice]?
    var lines: [ChatLine]?
    var cursor: Int?
    var call: UUID?
    var thread: String?
    var exitCode: Int? = nil
    var cwd: String? = nil
    var voiceConfig: VoiceConfigSummary? = nil
    var iceCandidate: VoiceICECandidatePayload? = nil
    var catalogNodes: [CatalogProjectNode]? = nil
    var syncedProjects: [String]? = nil
    var includeAll: Bool? = nil
    var completeSessionCatalog: Bool?
    var afterTurnID: String? = nil
    var sinceTimestampMs: Int64? = nil
    var turnID: String? = nil
    var clientMessageID: UUID? = nil
    var lastTurnID: String? = nil
    var remoteUpdatedAtMs: Int64? = nil
    var hasMoreHistory: Bool? = nil
    var hasThreadUpdate: Bool? = nil
    var syncRequestID: UUID? = nil
    var needsTurnRefresh: Bool? = nil
    var supportsSyncTextParts: Bool? = nil
    var syncTextPart: TextPart? = nil
    var pagedHistory: Bool?
    var historyHeadID: UUID?
    var historyCursor: ChatHistoryCursor?
    var terminalID: UUID?
    var terminalIDs: [UUID]?
    var supportsTerminalWindows: Bool?
    var supportsModelConfig: Bool?
    var modelConfig: CodexModelConfigSummary?
    var modelID: String?
    var reasoningEffort: String?
    var workspaceTools: Bool?
    var configEdit: CodexConfigEdit?
    var configRevision: Int?
    var gitOperation: GitOperationRequest?
    var gitResult: GitOperationResult?
    var approval: ChatApproval?
    var accepted: Bool?
    var fragment: ChatPacketFragment?
    var streamDelta: ChatStreamDeltaPayload? = nil
    var turnTrace: ChatTurnTrace? = nil
    var queueItems: [ChatQueuedSubmissionItem]? = nil
    var queueAction: ChatQueueActionRequest? = nil
    var threadSettings: ChatThreadLiveSettings? = nil
    var slashAction: ChatSlashActionRequest? = nil
    var sideChat: ChatSideChatReply? = nil
    var approvalDecision: String? = nil
    var questionAnswers: [String: String]? = nil
    var supportsLiveStream: Bool? = nil
    var worktreeBranch: String? = nil

    func splittingLongSyncLine() -> [ChatPacket] {
        guard let lines, lines.count == 1, var line = lines.first, line.text.utf8.count > 8000 else { return [self] }
        let total = line.text.utf8.count
        var remaining = line.text.unicodeScalars[...]
        var packets: [ChatPacket] = []
        var offset = 0
        while !remaining.isEmpty {
            let part = remaining.prefix(2000)
            line.text = String(part)
            remaining = remaining.dropFirst(part.count)
            var packet = self
            packet.lines = [line]
            packet.syncTextPart = TextPart(byteOffset: offset, totalBytes: total)
            if !remaining.isEmpty { packet.hasMoreHistory = true }
            packets.append(packet)
            offset += line.text.utf8.count
        }
        return packets
    }
}

@MainActor final class ProjectChatClient: ObservableObject {
    @Published var status = "请选择已配对的主机"
    @Published var ready = false {
        didSet {
            guard !ready else { return }
            if initialSyncProgress != nil {
                stopInitialSync("与 Mac 的连接已中断，重连后请重新同步。")
            }
            receivedFullCatalog = false
            receivedVoiceConfig = false
            catalogRequest = nil
            resetModelRequest()
            resetWorkspaceRequests()
            if !runningThreadIDs.isEmpty || roomSettings.values.contains(where: { !($0.activeTurnID?.isEmpty ?? true) }) {
                runningThreadIDs.removeAll()
                for rid in Array(roomSettings.keys) {
                    roomSettings[rid]?.activeTurnID = nil
                }
                refreshProjectGroups()
            }
        }
    }
    @Published var projects: [ChatChoice] = []
    @Published private(set) var projectGroups: [ProjectSessionGroup] = []
    @Published var rooms: [ChatChoice] = []
    @Published var room: UUID?
    @Published var project: String?
    @Published private(set) var thread: String?
    @Published var lines: [ChatLine] = []
    @Published var draft = ""
    @Published var scrollID: String?
    @Published private(set) var roomEntryToken: UInt64 = 0
    @Published var historyProject: String?
    @Published var history: [ChatChoice] = []
    @Published var dialThreadsProject: String?
    @Published var dialThreads: [ChatChoice] = []
    @Published var callID: UUID?
    @Published var callState = ""
    @Published var notice: String?
    @Published var toast: String?
    private var postedTexts: [UUID: String] = [:]
    @Published private(set) var terminalWindows: [TerminalSessionState] = []
    private var supportsTerminalWindows = false
    private var pendingTerminalCloses: [String: Set<UUID>] = [:]
    @Published private(set) var modelConfig = CodexModelConfigSummary()
    private var supportsModelConfig: Bool?
    private var modelRequest: (id: UUID, reply: CheckedContinuation<CodexModelConfigSummary, Error>)?
    @Published private(set) var supportsWorkspaceTools = false
    @Published private(set) var supportsLiveStream = false
    @Published private(set) var roomSettings: [UUID: ChatThreadLiveSettings] = [:]
    @Published private(set) var queuedItems: [UUID: [ChatQueuedSubmissionItem]] = [:]
    @Published private(set) var runningThreadIDs: Set<String> = []
    @Published var traceManualExpansion: [String: Bool] = [:]
    @Published var activeSideChat: ChatSideChatReply?
    @Published private(set) var approvals: [ChatApproval] = []
    @Published private(set) var gitUpdates: [String: Int] = [:]
    private var gitRequests: [UUID: (ChatWorkspaceScope, CheckedContinuation<GitOperationResult, Error>)] = [:]
    private var configRevision = -1
    private var assembler = ChatPacketAssembler()
    var workspaceScope: ChatWorkspaceScope? {
        guard let hostID, let project, let room else { return nil }
        return .init(host: hostID, project: project, room: room)
    }
    var currentRoomSettings: ChatThreadLiveSettings? {
        guard let room else { return nil }
        return roomSettings[room]
    }
    var currentQueuedItems: [ChatQueuedSubmissionItem] {
        guard let room else { return [] }
        return queuedItems[room] ?? []
    }
    var isCurrentTurnRunning: Bool {
        if let active = currentRoomSettings?.activeTurnID, !active.isEmpty {
            return true
        }
        return lines.contains {
            $0.isStreaming == true || ($0.role == "trace" && $0.turnTrace?.turnStatus == .running)
        }
    }
    struct ModelRequestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }
    @Published private(set) var voiceConfig = VoiceConfigSummary()
    @Published var showVoiceSetupGuide = false
    @Published private(set) var syncCandidateNodes: [CatalogProjectNode] = []
    @Published var showSyncSelectionSheet = false
    @Published private(set) var isInitialSyncSelection = false
    @Published private(set) var initialSyncProgress: String?
    @Published private(set) var initialSyncError: String?
    @Published private(set) var receivedFullCatalog = false
    private var receivedVoiceConfig = false
    private var catalogRequest: UUID?
    private var possiblyTruncatedProjects = Set<String>()
    private var initialRooms: [CachedRoomSummary] = []
    private var initialRoomIndex = 0
    private var initialRequest: UUID?
    private var initialTimeout: Task<Void, Never>?
    private var initialCursors = Set<ChatHistoryCursor>()
    var hasSavedSyncSelection: Bool { hostCache.hasSavedSyncSelection }
    private struct ThreadRequest {
        var id: UUID
        var started = Date()
        var room: UUID
        var older: Bool
        var page: [ChatLine] = []
    }
    private var threadSyncRequests: [String: ThreadRequest] = [:]
    private var deferredOlderRoom: UUID?
    private var historyViews: Set<UUID> = []
    private var visibleLimit = ChatHistoryCursor.pageSize
    @Published private(set) var hasOlderHistory = false
    private(set) var historyAnchorID: UUID?
    private var threadRefreshAfter: [String: Date] = [:]
    private var partialSyncText: [String: (line: UUID, bytes: Data)] = [:]
    private let store: ChatHistoryStore
    private var storageHostID: String?
    private var hostCache = CachedChatHost()
    private var loadedRooms: [UUID: CachedChatRoom] = [:]
    // Keep the last disk baseline if a transaction fails so a later save retries every change.
    private var unsavedBaselines: [UUID: CachedChatRoom] = [:]
    private var externalHostSummaries: [String: CachedRoomSummary] = [:]
    private var loadedExternalHosts: Set<String> = []
    private var pendingPersistTask: Task<Void, Never>?
    private var dirtyRoomID: UUID?
    private(set) var link: RelaySession?
    private var retry: Task<Void, Never>?
    private var outbox: [ChatPacket] = []
    private var dialTimeout: Task<Void, Never>?
    private var lastResponse = Date()
    private var nextCatalogRefresh = Date().addingTimeInterval(60)
    private var pending: UUID?
    private var switching = false
    var localHangup: ((UUID) -> Void)?
    var phoneEvent: ((ChatPacket) -> Void)?
    var didConnect: (() -> Void)?
    var onFileSignal: ((String) -> Void)?
    var hostID: String? { link?.peerID ?? storageHostID }
    var localSend: ((ChatPacket) -> Void)?
    var sendChatFiles: (([URL], String, ChatWorkspaceScope) async throws -> Void)?
    var openChatAttachment: ((UUID, ChatWorkspaceScope) async throws -> Void)?

    var hasCompletedInitialSync: Bool { hostCache.hasCompletedInitialSync }
    var syncedProjectIDs: Set<String> { hostCache.syncedProjectIDs }
    var excludedThreadIDs: Set<String> { hostCache.excludedThreadIDs }
    var areAllProjectsCollapsed: Bool {
        let activeIDs = projectGroups.map(\.projectID)
        guard !activeIDs.isEmpty else { return hostCache.allProjectsCollapsed }
        return hostCache.allProjectsCollapsed || activeIDs.allSatisfy { hostCache.collapsedProjectIDs.contains($0) }
    }

    init(store: ChatHistoryStore = ChatHistoryStore()) {
        self.store = store
    }

    func bindLocal(hostID: String = "local", send: @escaping (ChatPacket) -> Void) {
        flushPendingRoomPersist()
        localSend = send
        if storageHostID != hostID {
            resetWorkspaceRequests()
            resetModelRequest()
            storageHostID = hostID
            supportsTerminalWindows = false
            loadLocalHost(hostID)
        }
        ready = true
        status = "已连接"
        retry?.cancel()
        retry = Task { [weak self] in
            while !Task.isCancelled {
                let interval = self?.supportsLiveStream == true ? 25 : 10
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
                guard let self, localSend != nil, ready else { return }
                pingVisibleRoom()
            }
        }
    }

    func activateLocalStorage(hostID: String) {
        flushPendingRoomPersist()
        if storageHostID != hostID { resetWorkspaceRequests() }
        storageHostID = hostID
        loadLocalHost(hostID)
    }

    func connect(_ credentials: RelayCredentials?) {
        if callID != nil && credentials != nil && credentials?.device.hostID != link?.peerID { notice = "请先结束当前通话再切换主机"; return }
        if let link, credentials?.device.hostID == link.peerID, link.transport.keepsConnection { return }
        flushPendingRoomPersist()
        dialTimeout?.cancel(); retry?.cancel(); link?.transport.stop(); link = nil; outbox.removeAll()
        ready = false
        callID = nil; callState = ""; pending = nil; switching = false
        guard let credentials, let key = credentials.hostPublicKey else {
            modelConfig = CodexModelConfigSummary()
            storageHostID = nil; hostCache = CachedChatHost(); loadedRooms.removeAll()
            projects = []; rooms = []; room = nil; project = nil; thread = nil; lines = []; draft = ""; scrollID = nil
            projectGroups = []; syncCandidateNodes = []; showSyncSelectionSheet = false; voiceConfig = VoiceConfigSummary()
            status = "请选择已配对的主机"
            return
        }
        let nextHostID = credentials.device.hostID
        supportsTerminalWindows = false
        storageHostID = nextHostID
        loadLocalHost(nextHostID)
        let transport = RelayTransport(credentials: credentials, endpoint: "chat")
        let session = RelaySession(transport: transport, peerID: nextHostID, peerEndpoint: "desktop", peerKey: key, pairingToken: credentials.pairingSecret)
        link = session
        transport.onState = { [weak self, weak session] value in
            guard let self, let session, link === session else { return }
            status = value
        }
        transport.onPermanentError = { [weak self, weak session] value in
            guard let self, let session, link === session else { return }
            notice = value
        }
        transport.onReady = { [weak session] in session?.begin() }
        transport.onDisconnect = { [weak self, weak session] in
            guard let self, let session, link === session else { return }
            session.reset(); ready = false; pending = nil; switching = false
        }
        transport.onMessage = { [weak self, weak session] packet in
            guard let self, let session, link === session else { return }
            if packet.type == "offline" || packet.type == "chatPeerOffline" {
                ready = false; status = "主机离线"; session.reset()
            }
            else { session.receive(packet) }
        }
        session.onError = { [weak self, weak session] reason in
            guard let self, let session, link === session else { return }
            status = reason; ready = false
        }
        session.onReady = { [weak self, weak session] in
            guard let self, let session, self.link === session else { return }
            threadSyncRequests.removeAll()
            partialSyncText.removeAll()
            ready = true; status = "已连接"; lastResponse = Date()
            // Deliver offline closes before any new command can reach a legacy single-shell host.
            if let pending = pendingTerminalCloses.removeValue(forKey: nextHostID) {
                for id in pending { send(ChatPacket(kind: "shellClose", terminalID: id)) }
            }
            for p in outbox { send(p) }
            if let callID { send(ChatPacket(kind: "callStatus", call: callID)) }
            send(ChatPacket(kind: "catalog", terminalIDs: terminalWindows.filter { $0.hostID == nextHostID }.map(\.id), workspaceTools: true))
            didConnect?()
            requestSyncCatalog(includeAll: !hostCache.hasCompletedInitialSync)
            if !historyViews.isEmpty, let currentRoom = room {
                requestSyncThreadIfNeeded(for: currentRoom, force: true)
            }
        }
        session.onData = { [weak self, weak session] data in
            guard let self, let session, self.link === session else { return }
            if let p = try? JSONDecoder().decode(ChatPacket.self, from: data) { self.receive(p) }
        }
        transport.start()
        retry = Task { [weak self, weak session] in
            while !Task.isCancelled {
                let live = self?.supportsLiveStream == true
                do { try await Task.sleep(for: .seconds(live ? 25 : 10)) } catch { return }
                guard let self else { return }
                let timeout: TimeInterval = supportsLiveStream ? 65 : 25
                if ready, Date().timeIntervalSince(lastResponse) > timeout { session?.reset(); ready = false; status = "正在重新连接主机" }
                if ready {
                    pingVisibleRoom()
                } else {
                    session?.begin()
                }
            }
        }
    }
    private func pingVisibleRoom() {
        let visible = historyViews.isEmpty ? nil : room
        let cached = visible.flatMap { cachedRoom($0) }
        send(ChatPacket(kind: "ping", room: visible, project: cached?.project, thread: cached?.thread, remoteUpdatedAtMs: cached?.remoteUpdatedAtMs))
        if !supportsLiveStream, supportsWorkspaceTools, hostCache.hasCompletedInitialSync, !syncedProjectIDs.isEmpty, Date() >= nextCatalogRefresh {
            requestSyncCatalog()
        }
    }

    func send(_ p: ChatPacket) {
        if ready, let localSend { localSend(p); return }
        guard ready, let data = try? JSONEncoder().encode(p) else { return }
        link?.send(data)
    }
    private func resetModelRequest() {
        supportsModelConfig = nil
        modelRequest?.reply.resume(throwing: ModelRequestError(message: "主机连接已改变，请重新打开模型设置。"))
        modelRequest = nil
    }

    private func resetWorkspaceRequests() {
        supportsWorkspaceTools = false
        supportsLiveStream = false
        roomSettings = [:]
        queuedItems = [:]
        activeSideChat = nil
        approvals = []
        gitUpdates = [:]
        configRevision = -1
        assembler = ChatPacketAssembler()
        let pending = gitRequests
        gitRequests.removeAll()
        for (_, reply) in pending.values { reply.resume(throwing: ModelRequestError(message: "主机连接已断开，请重连后刷新 Git 状态。")) }
    }

    func requestGit(_ operation: GitOperationRequest, in scope: ChatWorkspaceScope) async throws -> GitOperationResult {
        guard ready, workspaceScope == scope else { throw ModelRequestError(message: "请连接此聊天室的 Mac 主机。") }
        guard supportsWorkspaceTools else { throw ModelRequestError(message: "请更新 Mac 上的 ForConnect Host 以使用 Git 面板。") }
        let packet = ChatPacket(kind: "gitOperation", room: scope.room, project: scope.project, gitOperation: operation)
        return try await withCheckedThrowingContinuation { reply in
            gitRequests[packet.request] = (scope, reply)
            send(packet)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(60))
                self?.gitRequests.removeValue(forKey: packet.request)?.1.resume(throwing: ModelRequestError(message: "尚未收到 Git 结果，请刷新状态后再操作。"))
            }
        }
    }

    func answerApproval(_ prompt: ChatApproval, accepted: Bool) {
        answerApproval(prompt, decision: accepted ? "accept" : "decline", accepted: accepted, answers: nil)
    }

    func answerApproval(
        _ prompt: ChatApproval,
        decision: String? = nil,
        accepted: Bool? = nil,
        answers: [String: String]? = nil
    ) {
        guard ready, approvals.contains(where: { $0.id == prompt.id }) else { return }
        let resolvedAccepted = accepted ?? (decision == "accept" || decision == "acceptForSession" || answers != nil)
        approvals.removeAll { $0.id == prompt.id }
        send(
            ChatPacket(
                kind: "approvalAnswer",
                request: prompt.id,
                room: prompt.room ?? room,
                accepted: resolvedAccepted,
                approvalDecision: decision,
                questionAnswers: answers
            )
        )
    }

    func toggleTraceExpansion(turnID: String, trace: ChatTurnTrace) {
        let current = traceManualExpansion[turnID] ?? !trace.collapsedByDefault
        traceManualExpansion[turnID] = !current
    }

    func isRoomRunning(roomID: UUID?, threadID: String?) -> Bool {
        if let roomID, let active = roomSettings[roomID]?.activeTurnID, !active.isEmpty {
            return true
        }
        let resolvedThread = threadID ?? roomID.flatMap { id in
            loadedRooms[id]?.thread ?? hostCache.rooms.first(where: { $0.id == id })?.thread
        }
        if let tid = resolvedThread, !tid.isEmpty, runningThreadIDs.contains(tid) {
            return true
        }
        return false
    }

    func runningStatusText(for roomID: UUID, threadID: String?) -> String? {
        guard isRoomRunning(roomID: roomID, threadID: threadID) else { return nil }
        if let cached = loadedRooms[roomID] {
            let activeTurnID = roomSettings[roomID]?.activeTurnID
            if let trace = cached.lines.reversed().first(where: { line in
                line.role == "trace" &&
                line.turnTrace != nil &&
                (activeTurnID == nil || line.codexTurnID == activeTurnID) &&
                line.turnTrace?.turnStatus == .running
            })?.turnTrace {
                return trace.runningStatusText
            }
            if let streaming = cached.lines.reversed().first(where: { line in
                line.role == "assistant" &&
                line.isStreaming == true &&
                (activeTurnID == nil || line.codexTurnID == activeTurnID)
            }), !streaming.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "正在回复…"
            }
        }
        return "正在运行…"
    }

    func steerTurn(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 16_000, let room, ready else { return }
        flushPendingRoomPersist()
        let messageID = UUID()
        let line = ChatLine(
            id: messageID,
            role: "user",
            text: trimmed,
            date: Date(),
            delivery: localSend != nil ? .delivered : .sending,
            origin: .client,
            codexTurnID: currentRoomSettings?.activeTurnID
        )
        appendLines([line], to: room, project: project, thread: thread, title: nil)
        updateDraft("", immediate: true)
        send(
            ChatPacket(
                kind: "steerTurn",
                request: messageID,
                room: room,
                project: project,
                text: trimmed,
                thread: thread,
                turnID: currentRoomSettings?.activeTurnID,
                clientMessageID: messageID
            )
        )
    }

    func interruptTurn() {
        guard let room, ready else { return }
        send(
            ChatPacket(
                kind: "interruptTurn",
                room: room,
                project: project,
                thread: thread,
                turnID: currentRoomSettings?.activeTurnID
            )
        )
    }

    func performQueueAction(_ action: ChatQueueActionRequest) {
        guard let room, ready else { return }
        send(
            ChatPacket(
                kind: "queueAction",
                room: room,
                project: project,
                thread: thread,
                queueAction: action
            )
        )
    }

    func performSlashAction(_ action: ChatSlashActionRequest, targetRoom: UUID? = nil, targetProject: String? = nil) {
        let resolvedRoom = targetRoom ?? room ?? ensureDefaultRoomIfNeeded()
        guard let resolvedRoom, ready else {
            notice = "请先连接 Mac 主机并选择项目"
            return
        }
        let resolvedProject = targetProject ?? project ?? cachedRoom(resolvedRoom)?.project
        let resolvedThread = cachedRoom(resolvedRoom)?.thread ?? thread
        if action.command == .side, let question = action.argument, !question.isEmpty {
            activeSideChat = ChatSideChatReply(
                parentThreadID: resolvedThread ?? "",
                sideThreadID: "",
                question: question,
                answer: "",
                trace: nil,
                isStreaming: true
            )
        }
        send(
            ChatPacket(
                kind: "slashAction",
                room: resolvedRoom,
                project: resolvedProject,
                thread: resolvedThread,
                slashAction: action
            )
        )
    }

    func updateThreadSettings(_ edit: CodexConfigEdit) {
        guard let room, ready else { return }
        var scoped = edit
        scoped.threadScoped = true
        send(
            ChatPacket(
                kind: "modelConfigSet",
                room: room,
                project: project,
                thread: thread,
                configEdit: scoped
            )
        )
    }

    func openNewWorktreeRoom(project projectID: String, branch: String? = nil) {
        if hostCache.hasCompletedInitialSync && !hostCache.syncedProjectIDs.contains(projectID) {
            hostCache.syncedProjectIDs.insert(projectID)
            persistHostCache()
        }
        let newID = UUID()
        let baseName = projects.first(where: { $0.id == projectID })?.name ?? "新会话"
        let suffix = (branch?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? "Worktree"
        let created = CachedChatRoom(
            id: newID,
            project: projectID,
            title: "\(baseName) · \(suffix)",
            thread: nil,
            lines: [],
            updatedAt: Date()
        )
        switching = false
        pending = nil
        saveRoom(created)
        activateRoom(created)
        if ready {
            send(ChatPacket(kind: "open", room: newID, project: projectID, worktreeBranch: branch ?? ""))
        }
    }

    func requestModelConfig(model: String? = nil, effort: String? = nil, edit: CodexConfigEdit? = nil) async throws -> CodexModelConfigSummary {
        guard ready else { throw ModelRequestError(message: "请先连接 Mac 主机。") }
        guard supportsModelConfig != false else { throw ModelRequestError(message: "请更新 Mac 上的 ForConnection Host。") }
        guard modelRequest == nil else { throw ModelRequestError(message: "正在等待 Mac 确认，请稍后重试。") }
        if edit != nil && !supportsWorkspaceTools { throw ModelRequestError(message: "请更新 Mac 上的 ForConnect Host。") }
        let packet = ChatPacket(kind: model == nil && edit == nil ? "modelConfigRead" : "modelConfigSet",
                                room: edit?.threadScoped == true ? room : nil,
                                project: edit?.threadScoped == true ? project : nil,
                                thread: edit?.threadScoped == true ? thread : nil,
                                modelID: model, reasoningEffort: effort, configEdit: edit)
        return try await withCheckedThrowingContinuation { reply in
            modelRequest = (packet.request, reply)
            send(packet)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard let self, let pending = modelRequest, pending.id == packet.request else { return }
                modelRequest = nil
                pending.reply.resume(throwing: ModelRequestError(message: "Mac 未返回确认，请重新读取配置。"))
            }
        }
    }

    func selectProject(_ id: String) {
        guard ready else {
            notice = "主机离线，无法拉取新的项目会话列表"
            return
        }
        history = []; historyProject = id; send(ChatPacket(kind: "threads", project: id))
    }
    func loadDialThreads(_ id: String) {
        guard ready else { dialThreads = []; return }
        dialThreads = []; dialThreadsProject = id; send(ChatPacket(kind: "threads", project: id))
    }

    // MARK: Catalog & Incremental Session Sync

    func requestSyncCatalog(includeAll: Bool = false) {
        guard ready else { return }
        nextCatalogRefresh = Date().addingTimeInterval(60)
        if includeAll || !hostCache.hasCompletedInitialSync {
            let packet = ChatPacket(kind: "syncCatalog", includeAll: true)
            catalogRequest = packet.request
            send(packet)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(45))
                guard let self, catalogRequest == packet.request, !hasCompletedInitialSync, ready else { return }
                receive(ChatPacket(kind: "error", request: packet.request, text: "获取项目目录超时，请重新获取。"))
            }
        } else {
            send(ChatPacket(kind: "syncCatalog", syncedProjects: Array(hostCache.syncedProjectIDs), includeAll: false))
        }
    }

    func openSyncManagement(initial: Bool = false) {
        isInitialSyncSelection = initial
        if syncCandidateNodes.isEmpty {
            syncCandidateNodes = hostCache.catalogNodes
        }
        showSyncSelectionSheet = true
        if ready {
            requestSyncCatalog(includeAll: true)
        }
    }

    func applySyncSelection(projectIDs: Set<String>, excludedThreadIDs: Set<String>) {
        guard initialSyncProgress == nil else { return }
        let initial = !hostCache.hasCompletedInitialSync
        if initial {
            guard ready, receivedFullCatalog,
                  projectIDs.isSubset(of: Set(syncCandidateNodes.map(\.projectID))) else {
                initialSyncError = "请连接 Mac 并重新读取完整目录。"
                return
            }
            guard possiblyTruncatedProjects.isDisjoint(with: projectIDs) else {
                initialSyncError = "当前 Host 最多返回每个项目的 50 个会话。请更新 Mac 上的 Host 后重新获取目录。"
                return
            }
        }
        hostCache.hasSavedSyncSelection = true
        hostCache.syncedProjectIDs = projectIDs
        hostCache.excludedThreadIDs = excludedThreadIDs
        hostCache.pinnedProjectIDs.formIntersection(projectIDs)
        hostCache.collapsedProjectIDs.formIntersection(projectIDs)
        if projectIDs.isEmpty {
            hostCache.allProjectsCollapsed = false
        }

        // Prune remote-synced rooms belonging to deselected projects or excluded threads.
        let toRemove = hostCache.rooms.filter { summary in
            if let pid = summary.project, !projectIDs.contains(pid) {
                return true
            }
            if let tid = summary.thread, excludedThreadIDs.contains(tid) {
                return true
            }
            return false
        }.map(\.id)
        for rid in toRemove {
            hostCache.pinnedRoomIDs.remove(rid)
            if let thread = hostCache.rooms.first(where: { $0.id == rid })?.thread {
                threadSyncRequests.removeValue(forKey: thread)
                partialSyncText.removeValue(forKey: thread)
            }
            loadedRooms.removeValue(forKey: rid)
            unsavedBaselines.removeValue(forKey: rid)
            hostCache.rooms.removeAll { $0.id == rid }
            if let storageHostID {
                try? store.removeRoom(rid, host: storageHostID)
            }
            if room == rid {
                room = nil; project = nil; thread = nil; lines = []; draft = ""; scrollID = nil
            }
        }

        let sourceNodes = syncCandidateNodes.isEmpty ? hostCache.catalogNodes : syncCandidateNodes
        reconcileCatalogNodes(sourceNodes, isFullCatalog: true)
        if initial {
            initialRooms = hostCache.catalogNodes.flatMap { node in
                node.sessions.compactMap { session in
                    hostCache.rooms.first { $0.project == node.projectID && $0.thread == session.threadID }
                }
            }
            initialRoomIndex = 0
            initialSyncError = nil
            isInitialSyncSelection = true
            showSyncSelectionSheet = true
            persistHostCache()
            initialSyncProgress = "正在同步主机配置…"
            let packet = ChatPacket(kind: "modelConfigRead")
            watchInitialRequest(packet.request)
            send(packet)
            return
        }
        showSyncSelectionSheet = false
        isInitialSyncSelection = false
        persistHostCache()
        refreshPublishedRooms()
        if ready {
            requestSyncCatalog(includeAll: false)
        }
    }

    private func watchInitialRequest(_ id: UUID) {
        initialRequest = id
        initialTimeout?.cancel()
        initialTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(45)) } catch { return }
            guard let self, initialRequest == id else { return }
            stopInitialSync("等待 Mac 返回数据超时，请检查连接后重试。")
        }
    }

    private func stopInitialSync(_ error: String?) {
        initialTimeout?.cancel()
        if let thread = initialRooms.dropFirst(initialRoomIndex).first?.thread,
           let request = threadSyncRequests[thread], request.id == initialRequest {
            threadSyncRequests.removeValue(forKey: thread)
            partialSyncText.removeValue(forKey: thread)
        }
        initialRequest = nil
        initialCursors.removeAll()
        initialRooms.removeAll()
        initialRoomIndex = 0
        initialSyncProgress = nil
        initialSyncError = error
    }

    private func advanceInitialSync(before cursor: ChatHistoryCursor? = nil) {
        guard initialSyncProgress != nil, let storageHostID else { return }
        guard initialRoomIndex < initialRooms.count else {
            var completed = hostCache
            completed.hasCompletedInitialSync = true
            do { try store.save(completed, host: storageHostID) }
            catch { stopInitialSync("同步索引保存失败，请检查可用空间后重试。"); return }
            hostCache = completed
            stopInitialSync(nil)
            isInitialSyncSelection = false
            showSyncSelectionSheet = false
            refreshPublishedRooms()
            return
        }
        let item = initialRooms[initialRoomIndex]
        guard let thread = item.thread, let project = item.project else {
            stopInitialSync("会话目录不完整，请重新获取。"); return
        }
        if let cursor, !initialCursors.insert(cursor).inserted {
            stopInitialSync("Mac 返回了重复的历史分页，请重试。"); return
        }
        initialSyncProgress = "正在同步会话 \(initialRoomIndex + 1)/\(initialRooms.count) · \(item.title)"
        let packet = ChatPacket(kind: "syncThread", room: item.id, project: project, thread: thread,
                                supportsSyncTextParts: true, pagedHistory: true, historyCursor: cursor)
        threadSyncRequests[thread] = ThreadRequest(id: packet.request, room: item.id, older: cursor != nil)
        partialSyncText.removeValue(forKey: thread)
        watchInitialRequest(packet.request)
        send(packet)
    }

    func unsyncProject(_ projectID: String) {
        var nextProjects = hostCache.syncedProjectIDs
        nextProjects.remove(projectID)
        applySyncSelection(projectIDs: nextProjects, excludedThreadIDs: hostCache.excludedThreadIDs)
    }

    func excludeAndDeleteRoom(_ roomID: UUID) {
        if let summary = hostCache.rooms.first(where: { $0.id == roomID }) ?? loadedRooms[roomID].map(makeSummary(from:)),
           let tid = summary.thread, !tid.isEmpty {
            hostCache.excludedThreadIDs.insert(tid)
        }
        deleteRoom(roomID)
    }

    func toggleProjectPin(_ id: String) {
        if !hostCache.pinnedProjectIDs.insert(id).inserted { hostCache.pinnedProjectIDs.remove(id) }
        persistHostCache()
        refreshProjectGroups()
    }

    func toggleRoomPin(_ id: UUID) {
        if !hostCache.pinnedRoomIDs.insert(id).inserted { hostCache.pinnedRoomIDs.remove(id) }
        persistHostCache()
        refreshProjectGroups()
    }

    func toggleProjectCollapsed(_ projectID: String) {
        let activeIDs = Set(projectGroups.map(\.projectID))
        if hostCache.allProjectsCollapsed {
            hostCache.allProjectsCollapsed = false
            var next = activeIDs
            next.remove(projectID)
            hostCache.collapsedProjectIDs = next
        } else if hostCache.collapsedProjectIDs.contains(projectID) {
            hostCache.collapsedProjectIDs.remove(projectID)
        } else {
            hostCache.collapsedProjectIDs.insert(projectID)
        }
        persistHostCache()
        refreshProjectGroups()
    }

    func toggleAllProjectsCollapsed() {
        if areAllProjectsCollapsed {
            hostCache.allProjectsCollapsed = false
            hostCache.collapsedProjectIDs.removeAll()
        } else {
            hostCache.allProjectsCollapsed = true
            hostCache.collapsedProjectIDs = Set(projectGroups.map(\.projectID))
        }
        persistHostCache()
        refreshProjectGroups()
    }

    func requestSyncThreadIfNeeded(for roomID: UUID, force: Bool = false) {
        guard ready, let target = cachedRoom(roomID),
              let projectID = target.project,
              let threadID = target.thread, !threadID.isEmpty else { return }
        if !force {
            let summaryRemoteMs = hostCache.rooms.first(where: { $0.id == roomID })?.remoteUpdatedAtMs ?? 0
            let roomRemoteMs = target.remoteUpdatedAtMs ?? 0
            if target.lastSyncedTurnID != nil && summaryRemoteMs <= roomRemoteMs {
                return
            }
        }
        requestHistory(target, project: projectID, thread: threadID, before: nil)
    }

    private func requestHistory(_ target: CachedChatRoom, project: String, thread: String, before cursor: ChatHistoryCursor?) {
        guard initialSyncProgress == nil else { return }
        if let pending = threadSyncRequests[thread], Date().timeIntervalSince(pending.started) < 20 {
            if cursor != nil && !pending.older { deferredOlderRoom = target.id }
            return
        }
        let request = ChatPacket(kind: "syncThread", room: target.id, project: project, thread: thread,
                                 afterTurnID: target.lastSyncedTurnID, sinceTimestampMs: target.lastSyncedTimestampMs,
                                 supportsSyncTextParts: true, pagedHistory: true, historyHeadID: target.latestPageID, historyCursor: cursor)
        threadSyncRequests[thread] = ThreadRequest(id: request.request, room: target.id, older: cursor != nil)
        partialSyncText.removeValue(forKey: thread)
        send(request)
    }

    func showHistory(_ view: UUID) {
        if historyViews.insert(view).inserted, let room, let cached = cachedRoom(room) {
            resetHistoryWindow(cached)
            requestSyncThreadIfNeeded(for: room)
        }
    }

    func hideHistory(_ view: UUID) {
        historyViews.remove(view)
    }

    private func resetHistoryWindow(_ target: CachedChatRoom) {
        if let tid = target.thread, threadSyncRequests[tid]?.older == true {
            threadSyncRequests.removeValue(forKey: tid)
            partialSyncText.removeValue(forKey: tid)
        }
        deferredOlderRoom = nil
        historyAnchorID = nil
        visibleLimit = ChatHistoryCursor.pageSize
        var recent = target
        if storageHostID != nil, unsavedBaselines[target.id] == nil, recent.lines.count > visibleLimit {
            recent.lines = Array(recent.lines.suffix(visibleLimit))
            recent.hasOlderLocalLines = true
            loadedRooms[target.id] = recent
        }
        publishHistory(recent)
    }

    private func publishHistory(_ target: CachedChatRoom) {
        let visible = target.lines.suffix(visibleLimit)
        if !lines.elementsEqual(visible) { lines = Array(visible) }
        let more = target.hasOlderLocalLines || target.lines.count > visible.count || target.historyCursor != nil
        if hasOlderHistory != more { hasOlderHistory = more }
    }

    func loadOlderHistory() {
        guard let room, var target = cachedRoom(room), hasOlderHistory else { return }
        historyAnchorID = lines.first?.id
        let desired = lines.count + ChatHistoryCursor.pageSize
        if target.hasOlderLocalLines, let first = lines.first, let storageHostID {
            do {
                let page = try store.olderLines(in: room, host: storageHostID, before: first.id)
                let known = Set(target.lines.map(\.id))
                let missing = page.lines.filter { !known.contains($0.id) }
                if !missing.isEmpty { target.lines = (missing + target.lines).sorted { $0.date < $1.date } }
                target.hasOlderLocalLines = page.hasMore
                loadedRooms[room] = target
            } catch {
                toast = "无法读取本地聊天记录，请重试"
                return
            }
        }
        // Only cross a gap in the local cache after the Host supplies its page.
        if ready, let cursor = target.historyCursor, let project = target.project, let thread = target.thread {
            let boundary = target.lines.firstIndex { $0.id == target.historyBoundaryID }
            if target.lines.count < desired || boundary.map({ target.lines.count - $0 < desired }) == true {
                requestHistory(target, project: project, thread: thread, before: cursor)
                return
            }
        }
        if !ready && target.lines.count == lines.count && target.historyCursor != nil {
            toast = "连接主机后可载入更早的消息"
        }
        visibleLimit = min(desired, target.lines.count)
        publishHistory(target)
    }

    // MARK: Pure Client-Local Command Helpers

    @discardableResult
    func appendLocalCommandNotice(_ text: String, in targetRoomID: UUID? = nil) -> UUID? {
        let resolvedRoom = targetRoomID ?? room ?? ensureDefaultRoomIfNeeded()
        guard let resolvedRoom else { return nil }
        let line = ChatLine(
            role: "system",
            text: text,
            date: Date(),
            origin: .localOnly
        )
        appendLines([line], to: resolvedRoom, project: project, thread: thread, title: nil)
        return resolvedRoom
    }

    func clearCurrentRoomLocalCache() {
        guard let roomID = room, var current = cachedRoom(roomID) else { return }
        if let storageHostID {
            do { try store.removeRoom(roomID, host: storageHostID) }
            catch { toast = "无法清除本地聊天记录"; return }
        }
        if let thread = current.thread { threadSyncRequests.removeValue(forKey: thread) }
        current.historyCursor = nil
        current.historyBoundaryID = nil
        current.latestPageID = nil
        current.hasOlderLocalLines = false
        current.lines.removeAll()
        current.lastSyncedTurnID = nil
        current.lastSyncedTimestampMs = nil
        current.remoteUpdatedAtMs = nil
        current.scrollID = nil
        current.updatedAt = Date()
        saveRoom(current)
        resetHistoryWindow(current)
        scrollID = nil
    }

    func open(project: String? = nil, room: UUID? = nil, thread: String? = nil) {
        flushPendingRoomPersist()
        historyProject = nil; history = []

        if let roomID = room {
            if let cached = cachedRoom(roomID) {
                switching = false; pending = nil
                activateRoom(cached)
                if ready {
                    send(ChatPacket(kind: "open", room: roomID, project: cached.project, thread: cached.thread))
                    if cached.thread != nil {
                        requestSyncThreadIfNeeded(for: roomID, force: true)
                    }
                }
                return
            }
            guard ready else { return }
            switching = true; pending = nil
            let packet = ChatPacket(kind: "open", room: roomID, project: project, thread: thread)
            pending = packet.request; send(packet)
            return
        }

        if let project, let thread, !thread.isEmpty {
            if hostCache.excludedThreadIDs.contains(thread) {
                hostCache.excludedThreadIDs.remove(thread)
                persistHostCache()
            }
            if let existing = hostCache.rooms.first(where: { $0.project == project && $0.thread == thread }),
               let cached = cachedRoom(existing.id) {
                switching = false; pending = nil
                activateRoom(cached)
                if ready {
                    send(ChatPacket(kind: "open", room: cached.id, project: cached.project, thread: cached.thread))
                    requestSyncThreadIfNeeded(for: cached.id, force: true)
                }
                return
            }
            guard ready else {
                notice = "主机离线，无法载入远程历史会话"
                return
            }
            let roomID = deterministicRoomID(projectID: project, threadID: thread)
            let catalogSession = syncCandidateNodes
                .first(where: { $0.projectID == project })?
                .sessions.first(where: { $0.threadID == thread })
            let sessionTitle = catalogSession?.title
                ?? history.first(where: { $0.id == thread })?.name
                ?? defaultRoomTitle(for: project)
            let created = CachedChatRoom(id: roomID, project: project, title: sessionTitle, thread: thread, lines: [],
                                         updatedAt: catalogSession?.activityDate ?? .distantPast)
            switching = false; pending = nil
            saveRoom(created)
            activateRoom(created)
            send(ChatPacket(kind: "open", room: roomID, project: project, thread: thread))
            requestSyncThreadIfNeeded(for: roomID, force: true)
            return
        }

        if let project {
            if hostCache.hasCompletedInitialSync && !hostCache.syncedProjectIDs.contains(project) {
                hostCache.syncedProjectIDs.insert(project)
                persistHostCache()
            }
            let newID = UUID()
            let title = projects.first(where: { $0.id == project })?.name ?? "新会话"
            let created = CachedChatRoom(id: newID, project: project, title: title, thread: nil, lines: [], updatedAt: Date())
            switching = false; pending = nil
            saveRoom(created)
            activateRoom(created)
            if ready {
                send(ChatPacket(kind: "open", room: newID, project: project))
            }
            return
        }
    }
    func post(_ text: String) {
        guard !switching, let room, ready else { return }
        guard outbox.count < 32 else { notice = "等待主机确认之前的消息"; return }
        flushPendingRoomPersist()
        let messageID = UUID()
        let initialDelivery: ChatDeliveryState = localSend != nil ? .delivered : .sending
        let line = ChatLine(id: messageID, role: "user", text: text, date: Date(), delivery: initialDelivery, origin: .client)
        appendLines([line], to: room, project: project, thread: thread, title: nil)
        updateDraft("", immediate: true)
        let packet = ChatPacket(kind: "text", request: messageID, room: room, project: project, text: text, thread: thread)
        if localSend == nil { outbox.append(packet) }
        postedTexts[messageID] = text
        if postedTexts.count > 32, let oldest = postedTexts.keys.first(where: { $0 != messageID }) { postedTexts.removeValue(forKey: oldest) }
        send(packet)
    }
    func cacheAttachment(_ urls: [URL], message: UUID, in scope: ChatWorkspaceScope) async {
        guard hostID == scope.host, cachedRoom(scope.room)?.project == scope.project else { return }
        let copies = await Task.detached(priority: .utility) { [store] in
            urls.compactMap { try? store.saveAttachmentCopy(from: $0, host: scope.host) }
        }.value
        guard hostID == scope.host, !copies.isEmpty, var target = cachedRoom(scope.room), target.project == scope.project,
              let index = target.lines.firstIndex(where: { $0.attachment != nil && ($0.id == message || $0.attachment?.transferID == message) }) else { return }
        target.lines[index].attachment?.localFiles = copies
        saveRoom(target)
        if room == target.id { publishHistory(target) }
    }
    func attachmentFileURL(_ relativeName: String) -> URL? {
        guard let storageHostID else { return nil }
        return store.attachmentURL(named: relativeName, host: storageHostID)
    }
    func ensureDefaultRoomIfNeeded() -> UUID? {
        if let room { return room }
        if let firstProject = project ?? projects.first?.id {
            open(project: firstProject)
            return room
        }
        let fallbackID = UUID()
        let created = CachedChatRoom(id: fallbackID, project: nil, title: "默认会话", thread: nil, lines: [], updatedAt: Date())
        saveRoom(created)
        activateRoom(created)
        return fallbackID
    }
    func appendLocalAttachmentMessage(id: UUID = UUID(), text: String, attachment: ChatAttachmentMeta, delivered: Bool = false) -> UUID? {
        guard let targetRoom = ensureDefaultRoomIfNeeded() else { return nil }
        let line = ChatLine(
            id: id,
            role: "user",
            text: text,
            date: Date(),
            delivery: delivered ? .delivered : .sending,
            attachment: attachment
        )
        appendLines([line], to: targetRoom, project: project, thread: thread, title: nil)
        return targetRoom
    }
    func markDelivered(_ messageID: UUID, in roomID: UUID? = nil) {
        let candidates: [UUID]
        if let roomID { candidates = [roomID] }
        else if let room { candidates = [room] + Array(loadedRooms.keys.filter { $0 != room }) }
        else { candidates = Array(loadedRooms.keys) }

        for rid in candidates {
            guard var target = cachedRoom(rid),
                  let index = target.lines.firstIndex(where: { $0.id == messageID }) else { continue }
            guard target.lines[index].delivery != .delivered else { return }
            target.lines[index].delivery = .delivered
            saveRoom(target)
            if room == rid { publishHistory(target) }
            return
        }
    }
    private func withdrawRejected(_ messageID: UUID, in roomID: UUID?) {
        let candidates = roomID.map { [$0] } ?? Array(loadedRooms.keys)
        let posted = postedTexts.removeValue(forKey: messageID)
        for rid in candidates {
            guard var target = cachedRoom(rid), let line = target.lines.first(where: { $0.id == messageID }) else { continue }
            target.lines.removeAll { $0.id == messageID }
            let ownText = posted ?? (line.role == "user" && line.attachment == nil && line.delivery != nil ? line.text : nil)
            if let ownText, target.draft.isEmpty { target.draft = ownText }
            saveRoom(target)
            if room == rid { publishHistory(target); draft = target.draft }
            break
        }
    }
    func sendFileSignal(_ raw: String) -> Bool {
        guard ready else { return false }
        send(ChatPacket(kind: "fileSignal", text: raw))
        return true
    }

    // MARK: Standalone Terminal Session

    @discardableResult
    func openTerminal(hostName: String, initialCommand: String? = nil) -> TerminalSessionState? {
        guard ready, let hostID else {
            notice = "主机离线，无法打开终端"
            return nil
        }
        let window: TerminalSessionState
        if !supportsTerminalWindows, let existing = terminalWindows.last(where: { $0.hostID == hostID }) {
            // Older hosts have one shell per paired device.
            window = existing
        } else {
            let number = (terminalWindows.map(\.number).max() ?? 0) + 1
            window = TerminalSessionState(number: number, hostID: hostID, hostLabel: hostName, project: project)
            terminalWindows.append(window)
            send(ChatPacket(kind: "shellOpen", project: window.project, terminalID: window.id))
        }
        if let initialCommand { runTerminalCommand(initialCommand, in: window) }
        return window
    }

    func runTerminalCommand(_ raw: String, in window: TerminalSessionState) {
        let command = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !command.isEmpty, command.utf8.count <= 16_000,
              window.hostID == hostID, ready, terminalWindows.contains(where: { $0 === window }) else { return }
        if window.history.last != command {
            window.history.append(command)
            if window.history.count > 100 { window.history.removeFirst() }
        }
        if command == "clear" || command == "cls" {
            window.entries.removeAll()
            return
        }
        let request = UUID()
        window.entries.append(TerminalEntry(id: request, command: command, cwd: window.cwd))
        if window.entries.count > 200 { window.entries.removeFirst() }
        send(ChatPacket(kind: "shellExec", request: request, project: window.project, text: command, terminalID: window.id))
    }

    func interruptTerminal(_ window: TerminalSessionState) {
        guard ready, window.hostID == hostID else { return }
        for idx in window.entries.indices where window.entries[idx].running {
            window.entries[idx].running = false
            window.entries[idx].exitCode = 130
            window.entries[idx].output += (window.entries[idx].output.isEmpty ? "" : "\n") + "^C"
        }
        send(ChatPacket(kind: "shellReset", project: window.project, terminalID: window.id))
    }

    func bringTerminalToFront(_ window: TerminalSessionState) {
        guard terminalWindows.last !== window,
              let index = terminalWindows.firstIndex(where: { $0 === window }) else { return }
        var ordered = terminalWindows
        ordered.append(ordered.remove(at: index))
        terminalWindows = ordered
    }

    func closeTerminal(_ window: TerminalSessionState) {
        guard terminalWindows.contains(where: { $0 === window }) else { return }
        terminalWindows.removeAll { $0 === window }
        pendingTerminalCloses[window.hostID, default: []].insert(window.id)
        if ready, window.hostID == hostID {
            send(ChatPacket(kind: "shellClose", terminalID: window.id))
            if !supportsTerminalWindows { pendingTerminalCloses[window.hostID]?.remove(window.id) }
        }
    }

    private func terminalWindow(for packet: ChatPacket) -> TerminalSessionState? {
        if let id = packet.terminalID {
            return terminalWindows.first { $0.id == id && $0.hostID == hostID }
        }
        guard !supportsTerminalWindows else { return nil }
        return terminalWindows.first { $0.hostID == hostID }
    }

    func hostPreview(for targetHostID: String) -> HostChatPreview? {
        let summary: CachedRoomSummary?
        if storageHostID == targetHostID {
            if let roomID = room, let active = loadedRooms[roomID] {
                summary = makeSummary(from: active)
            } else {
                summary = hostCache.rooms.first
            }
        } else {
            if !loadedExternalHosts.contains(targetHostID) {
                loadedExternalHosts.insert(targetHostID)
                if let diskHost = try? store.host(targetHostID),
                   let top = diskHost.rooms.sorted(by: { $0.updatedAt > $1.updatedAt }).first {
                    externalHostSummaries[targetHostID] = top
                }
            }
            summary = externalHostSummaries[targetHostID]
        }
        guard let summary else { return nil }
        if let draftText = summary.draftPreview?.trimmingCharacters(in: .whitespacesAndNewlines), !draftText.isEmpty {
            return HostChatPreview(text: draftText, isDraft: true, isOutgoing: false, delivery: nil, date: summary.updatedAt)
        }
        if let lastText = summary.lastText?.trimmingCharacters(in: .whitespacesAndNewlines), !lastText.isEmpty {
            let outgoing = summary.lastRole == "user"
            return HostChatPreview(
                text: lastText.replacingOccurrences(of: "\n", with: " "),
                isDraft: false,
                isOutgoing: outgoing,
                delivery: outgoing ? (summary.lastDelivery ?? .delivered) : nil,
                date: summary.updatedAt
            )
        }
        return nil
    }
    func dial(_ project: String, room: UUID? = nil, thread: String? = nil) {
        guard callID == nil, ready else { return }
        if voiceConfig.needsHostSetup {
            showVoiceSetupGuide = true
            return
        }
        let id = UUID(); callID = id; callState = "正在拨号"
        let cached = room.flatMap { cachedRoom($0) }
        let resolvedThread = thread ?? cached?.thread
        let contextLines = room.flatMap { recentContextLines(for: $0) }
        send(ChatPacket(kind: "dial", room: room, project: project, lines: contextLines, call: id, thread: resolvedThread))
        dialTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(65)) } catch { return }
            guard let self, callID == id else { return }
            end(); receive(ChatPacket(kind: "ended", text: "拨号超时", call: id))
        }
    }
    func end() {
        if let callID {
            send(ChatPacket(kind: "end", call: callID))
            localHangup?(callID)
        }
    }
    func updateDraft(_ value: String, immediate: Bool = false) {
        guard draft != value else { return }
        draft = value
        guard let roomID = room else { return }
        var current = cachedRoom(roomID) ?? CachedChatRoom(id: roomID, project: project, title: defaultRoomTitle(for: project), thread: thread, lines: lines)
        current.draft = value
        loadedRooms[roomID] = current
        upsertRoomSummary(current)
        if immediate {
            persistRoomImmediately(current, previous: current)
            persistHostCache()
        } else {
            scheduleRoomPersist(roomID)
        }
    }
    func updateScrollID(_ value: String?) {
        guard scrollID != value else { return }
        scrollID = value
        guard let roomID = room else { return }
        var current = cachedRoom(roomID) ?? CachedChatRoom(id: roomID, project: project, title: defaultRoomTitle(for: project), thread: thread, lines: lines)
        current.scrollID = value
        loadedRooms[roomID] = current
        scheduleRoomPersist(roomID)
    }
    func markRoomEntered() {
        if let room, let target = cachedRoom(room) { resetHistoryWindow(target) }
        roomEntryToken &+= 1
    }
    func deleteRoom(_ id: UUID) {
        if dirtyRoomID == id {
            pendingPersistTask?.cancel()
            pendingPersistTask = nil
            dirtyRoomID = nil
        }
        hostCache.pinnedRoomIDs.remove(id)
        if let thread = hostCache.rooms.first(where: { $0.id == id })?.thread {
            threadSyncRequests.removeValue(forKey: thread)
            partialSyncText.removeValue(forKey: thread)
        }
        loadedRooms.removeValue(forKey: id)
        unsavedBaselines.removeValue(forKey: id)
        hostCache.rooms.removeAll { $0.id == id }
        if let storageHostID {
            try? store.removeRoom(id, host: storageHostID)
        }
        refreshPublishedRooms()
        if room == id {
            if let next = hostCache.rooms.first, let cached = cachedRoom(next.id) {
                activateRoom(cached)
            } else {
                room = nil; project = nil; thread = nil; lines = []; draft = ""; scrollID = nil
                hostCache.selected = nil
                persistHostCache()
            }
        } else {
            persistHostCache()
        }
    }
    func clearHistory(for targetHostID: String) {
        for window in terminalWindows where window.hostID == targetHostID { closeTerminal(window) }
        try? store.removeHost(targetHostID)
        externalHostSummaries.removeValue(forKey: targetHostID)
        loadedExternalHosts.remove(targetHostID)
        if storageHostID == targetHostID {
            pendingPersistTask?.cancel()
            pendingPersistTask = nil
            dirtyRoomID = nil
            hostCache = CachedChatHost()
            threadSyncRequests.removeAll()
            partialSyncText.removeAll()
            loadedRooms.removeAll()
            unsavedBaselines.removeAll()
            rooms = []; projectGroups = []; syncCandidateNodes = []
            room = nil; project = nil; thread = nil; lines = []; draft = ""; scrollID = nil
        }
    }
    func flushPendingRoomPersist() {
        pendingPersistTask?.cancel()
        pendingPersistTask = nil
        guard let dirtyID = dirtyRoomID else { return }
        dirtyRoomID = nil
        if let room = loadedRooms[dirtyID] {
            persistRoomImmediately(room, previous: room)
            persistHostCache()
        }
    }
    func receive(_ p: ChatPacket) {
        lastResponse = Date()
        switch p.kind {
        case "pong":
            if !historyViews.isEmpty, let currentRoom = room, let threadID = cachedRoom(currentRoom)?.thread,
               p.room == nil || p.room == currentRoom, p.thread == nil || p.thread == threadID,
               p.hasThreadUpdate == true || (!supportsLiveStream && Date() >= (threadRefreshAfter[threadID] ?? .distantPast)) {
                requestSyncThreadIfNeeded(for: currentRoom, force: true)
                if p.hasThreadUpdate == true, p.remoteUpdatedAtMs == nil ||
                    (p.remoteUpdatedAtMs ?? 0) > (hostCache.rooms.first { $0.id == currentRoom }?.remoteUpdatedAtMs ?? 0) {
                    requestSyncCatalog(includeAll: false)
                }
            }
        case "workspacePart":
            if let packet = assembler.accept(p) { receive(packet) }
        case "approvalRequest":
            if let prompt = p.approval, prompt.room != nil, !approvals.contains(where: { $0.id == prompt.id }) {
                approvals.append(prompt)
            }
        case "approvalClosed":
            approvals.removeAll { $0.id == p.request }
        case "streamDelta":
            applyStreamDelta(p)
        case "traceUpdated":
            applyTraceUpdate(p)
        case "turnStateChanged":
            applyTurnStateChange(p)
        case "queueUpdated":
            if let targetID = resolveTargetRoomID(for: p) {
                queuedItems[targetID] = p.queueItems ?? []
            }
        case "threadSettingsChanged":
            if let targetID = resolveTargetRoomID(for: p), let settings = p.threadSettings {
                roomSettings[targetID] = settings
                if let tid = settings.threadID ?? p.thread ?? loadedRooms[targetID]?.thread ?? hostCache.rooms.first(where: { $0.id == targetID })?.thread,
                   !tid.isEmpty {
                    if let active = settings.activeTurnID, !active.isEmpty {
                        runningThreadIDs.insert(tid)
                    } else {
                        runningThreadIDs.remove(tid)
                    }
                }
                refreshProjectGroups()
            }
        case "threadForked":
            applyThreadForked(p)
        case "sideChatReply":
            if let reply = p.sideChat {
                activeSideChat = reply
            }
        case "turnChanges":
            guard let id = p.room, let target = cachedRoom(id), let thread = p.thread, target.project == p.project,
                  target.thread == nil || target.thread == thread,
                  let line = p.lines?.first, line.role == "changes", let turn = line.codexTurnID,
                  line.id == ChatLine.deterministicID(threadID: thread, turnID: turn, sequence: 0, role: "changes") else { return }
            appendLines([line], to: id, project: p.project, thread: p.thread, title: nil)
        case "threadUpdated":
            if let id = p.room, room == id, !historyViews.isEmpty, p.project == project, p.thread == thread {
                requestSyncThreadIfNeeded(for: id, force: true)
            }
        case "catalogChanged":
            guard let key = p.project else { return }
            if historyProject == key || dialThreadsProject == key { send(ChatPacket(kind: "threads", project: key)) }
            if hostCache.hasCompletedInitialSync, syncedProjectIDs.contains(key) { requestSyncCatalog() }
        case "gitChanged":
            if let key = p.project { gitUpdates[key, default: 0] &+= 1 }
        case "gitResult":
            guard let (scope, reply) = gitRequests.removeValue(forKey: p.request) else { return }
            guard scope == workspaceScope, p.project == scope.project, p.room == scope.room, let result = p.gitResult else {
                reply.resume(throwing: ModelRequestError(message: "聊天室已切换，请重新打开 Git 面板。"))
                return
            }
            if let error = result.error { reply.resume(throwing: ModelRequestError(message: error)) }
            else { reply.resume(returning: result) }
        case "modelConfigChanged":
            if let config = p.modelConfig, let revision = p.configRevision { applyConfig(config, revision: revision) }
        case "modelConfigResult":
            if p.request == initialRequest {
                guard let config = p.modelConfig, p.voiceConfig != nil || receivedVoiceConfig else {
                    stopInitialSync(p.text ?? "主机配置不完整，请重试。"); return
                }
                if let voice = p.voiceConfig { voiceConfig = voice; hostCache.voiceConfig = voice }
                applyConfig(config, revision: p.configRevision)
                advanceInitialSync()
                return
            }
            guard let pending = modelRequest, pending.id == p.request else { return }
            modelRequest = nil
            if let config = p.modelConfig {
                applyConfig(config, revision: p.configRevision)
                pending.reply.resume(returning: modelConfig)
            } else {
                pending.reply.resume(throwing: ModelRequestError(message: p.text ?? "Mac 未能确认模型配置。"))
            }
        case "voiceConfig":
            if p.voiceConfig != nil { receivedVoiceConfig = true }
            if let config = p.voiceConfig, config != voiceConfig {
                voiceConfig = config
                hostCache.voiceConfig = config
                persistHostCache()
            }
        case "voiceICE":
            guard let id = p.call, callID == id else { return }
            phoneEvent?(p)
        case "ack":
            outbox.removeAll { $0.request == p.request }
            markDelivered(p.request, in: p.room)
        case "rejected":
            outbox.removeAll { $0.request == p.request }
            withdrawRejected(p.request, in: p.room)
            toast = p.text ?? "消息发送失败"
        case "fileSignal":
            if let raw = p.text { onFileSignal?(raw) }
        case "shellClosed":
            if let id = p.terminalID, let hostID { pendingTerminalCloses[hostID]?.remove(id) }
        case "shellState":
            guard let window = terminalWindow(for: p) else { return }
            if let cwd = p.cwd, !cwd.isEmpty { window.cwd = cwd }
            if let label = p.text, !label.isEmpty { window.hostLabel = label }
            if let code = p.exitCode, code != 0 {
                window.entries.append(TerminalEntry(id: p.request, command: "", cwd: window.cwd,
                                                    output: "无法启动 zsh，请检查主机上的终端组件。", exitCode: code, running: false))
            }
        case "shellOutput":
            if p.terminalID != nil { send(ChatPacket(kind: "lineAck", request: p.request)) }
            guard let window = terminalWindow(for: p),
                  let idx = window.entries.firstIndex(where: { $0.id == p.request && $0.running }) else { return }
            if let cwd = p.cwd, !cwd.isEmpty { window.cwd = cwd }
            window.entries[idx].output = TerminalSessionState.stripANSI(p.text ?? "")
            window.entries[idx].exitCode = p.exitCode
            window.entries[idx].running = false
        case "threads":
            if historyProject == p.project { history = p.choices ?? [] }
            if dialThreadsProject == p.project { dialThreads = p.choices ?? [] }
        case "catalog":
            supportsModelConfig = p.supportsModelConfig == true
            supportsWorkspaceTools = p.workspaceTools == true
            supportsTerminalWindows = p.supportsTerminalWindows == true
            supportsLiveStream = p.supportsLiveStream == true
            if let hostID, let pending = pendingTerminalCloses[hostID] {
                for id in pending { send(ChatPacket(kind: "shellClose", terminalID: id)) }
                if !supportsTerminalWindows { pendingTerminalCloses.removeValue(forKey: hostID) }
            }
            let nextProjects = p.choices ?? []
            projects = nextProjects
            hostCache.projects = nextProjects
            persistHostCache()
            refreshProjectGroups()
        case "syncCatalog":
            let nodes = p.catalogNodes ?? []
            let isFull = p.includeAll == true
            if let choices = p.choices {
                projects = choices
                hostCache.projects = choices
            } else if isFull && !nodes.isEmpty {
                projects = nodes.map { ChatChoice(id: $0.projectID, name: $0.name) }
                hostCache.projects = projects
            }
            if isFull {
                catalogRequest = nil
                receivedFullCatalog = p.catalogNodes != nil
                possiblyTruncatedProjects = p.completeSessionCatalog == true ? [] : Set(nodes.filter { $0.sessions.count >= 50 }.map(\.projectID))
                if initialSyncProgress == nil { initialSyncError = nil }
                syncCandidateNodes = nodes
                if !hostCache.hasCompletedInitialSync {
                    isInitialSyncSelection = true
                    showSyncSelectionSheet = true
                }
            }
            if hostCache.hasCompletedInitialSync {
                reconcileCatalogNodes(nodes, isFullCatalog: isFull)
            }
            persistHostCache()
            refreshPublishedRooms()
        case "threadDelta":
            var p = p
            let initialPage = initialRequest != nil && p.syncRequestID == initialRequest
            if initialPage {
                guard p.pagedHistory == true, let id = p.syncRequestID,
                      initialRooms.indices.contains(initialRoomIndex),
                      initialRooms[initialRoomIndex].id == p.room, initialRooms[initialRoomIndex].thread == p.thread else {
                    stopInitialSync("主机未返回完整分页，请更新 Host 后重试。"); return
                }
                watchInitialRequest(id)
            }
            var older = false
            if let tid = p.thread {
                if let request = threadSyncRequests[tid] {
                    older = request.older
                    if let room = p.room, request.room != room, p.syncRequestID != nil { return }
                }
                if let id = p.syncRequestID, threadSyncRequests[tid]?.id != id { return }
                if p.syncTextPart == nil, partialSyncText.removeValue(forKey: tid) != nil {
                    threadSyncRequests.removeValue(forKey: tid)
                    threadRefreshAfter[tid] = .distantPast
                    return
                }
                if let part = p.syncTextPart {
                    guard p.syncRequestID != nil, var line = p.lines?.first else { return }
                    let previous = partialSyncText.removeValue(forKey: tid)
                    var bytes = previous?.bytes ?? Data()
                    guard (previous?.line ?? line.id) == line.id, bytes.count == part.byteOffset,
                          (bytes.count...16_000_000).contains(part.totalBytes), line.text.utf8.count <= part.totalBytes - bytes.count else {
                        threadSyncRequests.removeValue(forKey: tid)
                        threadRefreshAfter[tid] = .distantPast
                        return
                    }
                    bytes.append(contentsOf: line.text.utf8)
                    if bytes.count < part.totalBytes {
                        partialSyncText[tid] = (line.id, bytes)
                        threadSyncRequests[tid]?.started = Date()
                        return
                    }
                    line.text = String(decoding: bytes, as: UTF8.self)
                    p.lines = [line]
                }
                if p.pagedHistory == true {
                    guard p.syncRequestID != nil, var request = threadSyncRequests[tid] else { return }
                    request.started = Date()
                    request.page.append(contentsOf: p.lines ?? [])
                    guard request.page.count <= ChatHistoryCursor.pageSize else { return }
                    threadSyncRequests[tid] = request
                    if p.hasMoreHistory == true { return }
                    p.lines = request.page
                }
                if p.hasMoreHistory != true {
                    threadSyncRequests.removeValue(forKey: tid)
                    // Active turns are reread on the next heartbeat. Recheck idle rooms
                    // occasionally even if a catalog timestamp did not advance.
                    if !older {
                        let idleInterval: TimeInterval = supportsLiveStream ? 600 : 60
                        threadRefreshAfter[tid] = p.needsTurnRefresh == true ? .distantPast : Date().addingTimeInterval(idleInterval)
                    }
                }
            }
            let resolvedRoomID: UUID? = p.room ?? p.thread.flatMap { tid in
                hostCache.rooms.first(where: { $0.thread == tid })?.id
            }
            guard let targetID = resolvedRoomID else { return }
            mergeThreadDelta(p, into: targetID, older: older)
            if initialPage, p.hasMoreHistory != true {
                guard unsavedBaselines[targetID] == nil else { stopInitialSync("历史记录写入失败，请检查可用空间后重试。"); return }
                if room != targetID { loadedRooms.removeValue(forKey: targetID) }
                if p.historyCursor == nil {
                    initialRoomIndex += 1
                    initialCursors.removeAll()
                }
                advanceInitialSync(before: p.historyCursor)
                return
            }
            if deferredOlderRoom == targetID && p.hasMoreHistory != true {
                deferredOlderRoom = nil
                if room == targetID { loadOlderHistory() }
            }
        case "opened":
            let matchesPending = pending == p.request
            let matchesCall = p.call != nil && p.call == callID
            let matchesCurrent = p.room != nil && p.room == room
            guard matchesPending || matchesCall || matchesCurrent, let targetID = p.room else { return }
            if matchesPending { pending = nil; switching = false }
            if let settings = p.threadSettings {
                roomSettings[targetID] = settings
                if let tid = settings.threadID ?? p.thread, !tid.isEmpty {
                    if let active = settings.activeTurnID, !active.isEmpty {
                        runningThreadIDs.insert(tid)
                    } else {
                        runningThreadIDs.remove(tid)
                    }
                }
            }
            if let queue = p.queueItems { queuedItems[targetID] = queue }
            var target = cachedRoom(targetID) ?? CachedChatRoom(
                id: targetID,
                project: p.project,
                title: nonEmptyTitle(p.text) ?? defaultRoomTitle(for: p.project),
                thread: p.thread,
                lines: [],
                updatedAt: Date()
            )
            if let nextProject = p.project { target.project = nextProject }
            if let nextThread = p.thread, !nextThread.isEmpty { target.thread = nextThread }
            if let nextTitle = nonEmptyTitle(p.text) { target.title = nextTitle }
            if let turnID = p.turnID, !turnID.isEmpty {
                recordClientTurn(turnID, on: &target)
            }
            saveRoom(target)
            if matchesPending || room != targetID {
                activateRoom(target)
                requestSyncThreadIfNeeded(for: targetID)
            } else {
                project = target.project
                thread = target.thread
                publishHistory(target)
            }
        case "thread":
            guard let targetID = p.room else { return }
            send(ChatPacket(kind: "lineAck", request: p.request, room: targetID))
            if let settings = p.threadSettings { roomSettings[targetID] = settings }
            if let queue = p.queueItems { queuedItems[targetID] = queue }
            var target = cachedRoom(targetID) ?? CachedChatRoom(
                id: targetID,
                project: p.project,
                title: nonEmptyTitle(p.text) ?? defaultRoomTitle(for: p.project),
                thread: p.thread,
                lines: [],
                updatedAt: Date()
            )
            if let nextProject = p.project { target.project = nextProject }
            if let nextThread = p.thread, !nextThread.isEmpty { target.thread = nextThread }
            if let nextTitle = nonEmptyTitle(p.text) { target.title = nextTitle }
            if let turnID = p.turnID, !turnID.isEmpty {
                recordClientTurn(turnID, on: &target, clientMessageID: p.clientMessageID)
            }
            saveRoom(target)
            if room == targetID {
                project = target.project
                thread = target.thread
                publishHistory(target)
                if p.clientMessageID != nil { requestSyncThreadIfNeeded(for: targetID, force: true) }
            }
        case "lines":
            guard let targetID = p.room, let batch = p.lines, !batch.isEmpty else { return }
            appendLines(batch, to: targetID, project: p.project, thread: p.thread, title: nonEmptyTitle(p.text), clientTurnID: p.turnID)
            send(ChatPacket(kind: "lineAck", request: p.request, room: targetID))
        case "error":
            if p.request == catalogRequest && !hostCache.hasCompletedInitialSync {
                catalogRequest = nil
                receivedFullCatalog = false
                isInitialSyncSelection = true
                showSyncSelectionSheet = true
                initialSyncError = p.text ?? "获取 Mac 会话目录失败，请重试。"
                return
            }
            if p.request == initialRequest || (initialRequest != nil && p.syncRequestID == initialRequest) {
                stopInitialSync(p.text ?? "读取会话失败，请重试。"); return
            }
            if let tid = p.thread {
                if let id = p.syncRequestID, threadSyncRequests[tid]?.id != id { return }
                threadSyncRequests.removeValue(forKey: tid)
                partialSyncText.removeValue(forKey: tid)
                deferredOlderRoom = nil
                if p.syncRequestID != nil {
                    threadRefreshAfter[tid] = Date().addingTimeInterval(20)
                    if room == p.room { toast = p.text }
                    return
                }
            }
            notice = p.text; if pending == p.request { switching = false; pending = nil }
        case "incoming", "outgoing", "answerSDP", "deviceVoice", "speak", "ended", "state":
            guard let id = p.call, callID == nil || callID == id else { return }
            if p.kind != "ended" { callID = id }
            if ["incoming", "outgoing", "deviceVoice", "state"].contains(p.kind) { callState = p.text ?? callState }
            phoneEvent?(p)
            if p.kind == "ended" || (p.kind == "state" && p.text == "通话中") { dialTimeout?.cancel() }
            if p.kind == "ended" { callID = nil; notice = p.text; callState = "" }
        default: break
        }
    }

    // MARK: Local persistence

    private func loadLocalHost(_ hostID: String) {
        stopInitialSync(nil)
        catalogRequest = nil
        receivedFullCatalog = false
        receivedVoiceConfig = false
        loadedRooms.removeAll()
        unsavedBaselines.removeAll()
        threadSyncRequests.removeAll()
        threadRefreshAfter.removeAll()
        partialSyncText.removeAll()
        showSyncSelectionSheet = false
        isInitialSyncSelection = false
        hostCache = (try? store.host(hostID)) ?? CachedChatHost()
        hostCache.rooms.sort { $0.updatedAt > $1.updatedAt }
        projects = hostCache.projects
        syncCandidateNodes = hostCache.catalogNodes
        resetModelRequest()
        modelConfig = hostCache.modelConfig
        voiceConfig = hostCache.voiceConfig
        refreshPublishedRooms()
        if let selectedID = hostCache.selected, let cached = cachedRoom(selectedID) {
            activateRoom(cached, persistSelection: false)
        } else if let firstID = hostCache.rooms.first?.id, let cached = cachedRoom(firstID) {
            activateRoom(cached, persistSelection: false)
        } else {
            room = nil; project = nil; thread = nil; lines = []; draft = ""; scrollID = nil
        }
    }

    private func cachedRoom(_ id: UUID) -> CachedChatRoom? {
        if let inMemory = loadedRooms[id] { return inMemory }
        if let storageHostID, let loaded = try? store.room(id, host: storageHostID) {
            loadedRooms[id] = loaded
            return loaded
        }
        if let summary = hostCache.rooms.first(where: { $0.id == id }) {
            let stub = CachedChatRoom(
                id: summary.id,
                project: summary.project,
                title: summary.title,
                thread: summary.thread,
                lines: [],
                updatedAt: summary.updatedAt,
                remoteUpdatedAtMs: summary.remoteUpdatedAtMs
            )
            loadedRooms[id] = stub
            return stub
        }
        return nil
    }

    private func activateRoom(_ target: CachedChatRoom, persistSelection: Bool = true) {
        if let old = room, old != target.id, storageHostID != nil, old != dirtyRoomID, unsavedBaselines[old] == nil {
            loadedRooms.removeValue(forKey: old)
        }
        loadedRooms[target.id] = target
        room = target.id
        project = target.project
        thread = target.thread
        resetHistoryWindow(target)
        draft = target.draft
        scrollID = target.scrollID
        roomEntryToken &+= 1
        if persistSelection {
            hostCache.selected = target.id
            upsertRoomSummary(target)
            persistHostCache()
        }
    }

    private func recordClientTurn(_ turnID: String, on target: inout CachedChatRoom, clientMessageID: UUID? = nil) {
        let firstNotice = target.clientInitiatedTurnIDs.insert(turnID).inserted
        guard firstNotice || clientMessageID != nil else { return }
        if let userIndex = target.lines.lastIndex(where: { line in
            line.origin == .client && line.role == "user" && (clientMessageID.map { $0 == line.id } ?? (line.codexTurnID == nil))
        }) {
            target.lines[userIndex].codexTurnID = turnID
            target.lines[userIndex].delivery = .delivered
        }
    }

    private func appendLines(_ batch: [ChatLine], to targetID: UUID, project: String?, thread: String?, title: String?, clientTurnID: String? = nil) {
        var target = cachedRoom(targetID) ?? CachedChatRoom(
            id: targetID,
            project: project,
            title: title ?? defaultRoomTitle(for: project),
            thread: thread,
            lines: [],
            updatedAt: .distantPast
        )
        var metadataChanged = false
        if let clientTurnID, !clientTurnID.isEmpty {
            recordClientTurn(clientTurnID, on: &target)
            metadataChanged = true
        }
        var existingIDs = Set(target.lines.map(\.id))
        var added = 0
        var addedInWindow = 0
        let firstDate = target.lines.first?.date
        let lastDate = target.lines.last?.date
        var needsSort = false
        for var line in batch {
            if !existingIDs.insert(line.id).inserted {
                if var attachment = line.attachment, attachment.transferID != nil,
                   let index = target.lines.firstIndex(where: { $0.id == line.id }) {
                    attachment.localFiles = target.lines[index].attachment?.localFiles
                    if target.lines[index].attachment != attachment {
                        target.lines[index].attachment = attachment
                        metadataChanged = true
                    }
                }
                if line.role == "changes", let index = target.lines.firstIndex(where: { $0.id == line.id }),
                   (line.changeRevision ?? 0) >= (target.lines[index].changeRevision ?? 0),
                   target.lines[index].changeRevision != line.changeRevision || target.lines[index].text != line.text {
                    target.lines[index].text = line.text
                    target.lines[index].changeRevision = line.changeRevision
                    metadataChanged = true
                }
                if line.role == "trace", let incomingTrace = line.turnTrace,
                   let index = target.lines.firstIndex(where: { $0.id == line.id }) {
                    var merged = incomingTrace
                    if target.lines[index].turnTrace?.hasFinalAnswer == true { merged.hasFinalAnswer = true }
                    if target.lines[index].turnTrace != merged {
                        target.lines[index].turnTrace = merged
                        target.lines[index].text = merged.summaryTitle
                        metadataChanged = true
                    }
                }
                if line.role == "assistant", let index = target.lines.firstIndex(where: { $0.id == line.id }) {
                    if target.lines[index].text != line.text || target.lines[index].isStreaming != line.isStreaming {
                        target.lines[index].text = line.text
                        target.lines[index].isStreaming = line.isStreaming
                        metadataChanged = true
                    }
                    if line.isReplyPreview != true, let tid = line.codexTurnID {
                        for traceIdx in target.lines.indices where target.lines[traceIdx].codexTurnID == tid && target.lines[traceIdx].role == "trace" {
                            let traceSeq = target.lines[traceIdx].turnSequence
                            if (line.turnSequence == 0 || traceSeq <= line.turnSequence),
                               target.lines[traceIdx].turnTrace?.hasFinalAnswer != true {
                                target.lines[traceIdx].turnTrace?.hasFinalAnswer = true
                                if target.lines[traceIdx].turnTrace?.turnStatus == .running {
                                    target.lines[traceIdx].turnTrace?.markCompleted(status: .completed)
                                }
                                target.lines[traceIdx].text = target.lines[traceIdx].turnTrace?.summaryTitle ?? target.lines[traceIdx].text
                                metadataChanged = true
                            }
                        }
                    }
                }
                continue
            }
            // A reconnect may redeliver an acknowledged line outside the loaded page.
            if target.hasOlderLocalLines, let firstDate, line.date <= firstDate, let storageHostID,
               (try? store.containsLine(line.id, room: targetID, host: storageHostID)) == true { continue }

            if line.role == "progress", let tid = line.codexTurnID,
               target.lines.contains(where: { $0.codexTurnID == tid && $0.role == "trace" }) { continue }
            if line.isReplyPreview == true, let tid = line.codexTurnID,
               target.lines.contains(where: { $0.codexTurnID == tid && $0.role == "assistant" && $0.isReplyPreview != true }) { continue }
            if line.role == "assistant", line.isReplyPreview != true, let tid = line.codexTurnID {
                for traceIdx in target.lines.indices where target.lines[traceIdx].codexTurnID == tid && target.lines[traceIdx].role == "trace" {
                    let traceSeq = target.lines[traceIdx].turnSequence
                    if (line.turnSequence == 0 || traceSeq <= line.turnSequence),
                       target.lines[traceIdx].turnTrace?.hasFinalAnswer != true {
                        target.lines[traceIdx].turnTrace?.hasFinalAnswer = true
                        if target.lines[traceIdx].turnTrace?.turnStatus == .running {
                            target.lines[traceIdx].turnTrace?.markCompleted(status: .completed)
                        }
                        target.lines[traceIdx].text = target.lines[traceIdx].turnTrace?.summaryTitle ?? target.lines[traceIdx].text
                        metadataChanged = true
                    }
                }
                if let streamingIdx = target.lines.firstIndex(where: {
                    $0.codexTurnID == tid && $0.role == "assistant" &&
                    (($0.codexItemID != nil && line.codexItemID != nil && $0.codexItemID == line.codexItemID) ||
                     ($0.isStreaming == true && ($0.codexItemID == nil || line.codexItemID == nil || $0.codexItemID == line.codexItemID)))
                }) {
                    target.lines[streamingIdx].text = line.text
                    target.lines[streamingIdx].isStreaming = line.isStreaming ?? false
                    if let itemID = line.codexItemID { target.lines[streamingIdx].codexItemID = itemID }
                    if line.turnSequence > 0 && target.lines[streamingIdx].turnSequence != line.turnSequence {
                        target.lines[streamingIdx].turnSequence = line.turnSequence
                        needsSort = true
                    }
                    metadataChanged = true
                    continue
                }
            }
            if let clientTurnID, !clientTurnID.isEmpty, line.codexTurnID == nil, line.origin != .localOnly {
                line.codexTurnID = clientTurnID
            }
            if let lastDate, line.date < lastDate { needsSort = true }
            if line.date >= (lines.first?.date ?? .distantPast) { addedInWindow += 1 }
            target.lines.append(line)
            added += 1
        }
        if needsSort || batch.contains(where: { $0.role == "trace" || $0.codexTurnID != nil }) {
            sortTimelineLines(&target.lines)
        }
        if let project, target.project != project { target.project = project; metadataChanged = true }
        if let thread, !thread.isEmpty, target.thread != thread { target.thread = thread; metadataChanged = true }
        if let title, target.title != title { target.title = title; metadataChanged = true }
        guard added > 0 || metadataChanged else { return }
        if added > 0, let lastDate = batch.map(\.date).max() {
            target.updatedAt = max(target.updatedAt, lastDate)
            let ms = Int64(lastDate.timeIntervalSince1970 * 1000)
            if lineBatchHasRemoteTurn(batch, fallbackTurnID: clientTurnID) {
                target.lastSyncedTimestampMs = max(target.lastSyncedTimestampMs ?? 0, ms)
            }
        }
        saveRoom(target)
        if room == targetID {
            visibleLimit = max(visibleLimit, lines.count + addedInWindow)
            publishHistory(target)
            self.project = target.project
            self.thread = target.thread
        }
    }

    private func lineBatchHasRemoteTurn(_ batch: [ChatLine], fallbackTurnID: String?) -> Bool {
        if let fallbackTurnID, !fallbackTurnID.isEmpty { return true }
        return batch.contains { $0.codexTurnID != nil }
    }

    private func mergeThreadDelta(_ packet: ChatPacket, into targetID: UUID, older: Bool) {
        var target = cachedRoom(targetID) ?? CachedChatRoom(
            id: targetID,
            project: packet.project,
            title: nonEmptyTitle(packet.text) ?? defaultRoomTitle(for: packet.project),
            thread: packet.thread,
            lines: [],
            updatedAt: .distantPast
        )
        if let nextProject = packet.project { target.project = nextProject }
        if let nextThread = packet.thread, !nextThread.isEmpty { target.thread = nextThread }
        if let nextTitle = nonEmptyTitle(packet.text) { target.title = nextTitle }

        let incoming = packet.lines ?? []
        let previousIDs = older ? Set(target.lines.map(\.id)) : []
        var turnOrder: [String] = []
        var grouped: [String: [ChatLine]] = [:]
        var ungrouped: [ChatLine] = []
        for line in incoming {
            if let tid = line.codexTurnID, !tid.isEmpty {
                if grouped[tid] == nil { turnOrder.append(tid) }
                grouped[tid, default: []].append(line)
            } else {
                ungrouped.append(line)
            }
        }

        for tid in turnOrder {
            guard let turnLines = grouped[tid] else { continue }
            var isClientTurn = target.clientInitiatedTurnIDs.contains(tid)
            if !isClientTurn, let remoteUser = turnLines.first(where: { $0.role == "user" }) {
                let remoteTrimmed = remoteUser.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let exact = target.lines.firstIndex { $0.id == remoteUser.id && $0.origin == .client && $0.role == "user" }
                if let matchIdx = exact ?? target.lines.firstIndex(where: {
                    $0.origin == .client &&
                    $0.role == "user" &&
                    $0.codexTurnID == nil &&
                    $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == remoteTrimmed &&
                    abs($0.date.timeIntervalSince(remoteUser.date)) < 600
                }) {
                    target.lines[matchIdx].codexTurnID = tid
                    target.lines[matchIdx].delivery = .delivered
                    target.clientInitiatedTurnIDs.insert(tid)
                    isClientTurn = true
                }
            }

            let resolvedOrigin: MessageOrigin = isClientTurn ? .client : .host
            let turnHasTrace = turnLines.contains(where: { $0.role == "trace" }) ||
                target.lines.contains(where: { $0.codexTurnID == tid && $0.role == "trace" })
            if turnHasTrace {
                target.lines.removeAll { $0.codexTurnID == tid && $0.role == "progress" }
            }
            if turnLines.contains(where: { $0.role == "assistant" }) {
                target.lines.removeAll { $0.codexTurnID == tid && $0.isReplyPreview == true }
                let maxAssistantSeq = turnLines
                    .filter { $0.role == "assistant" && !$0.text.isEmpty }
                    .map(\.turnSequence)
                    .max() ?? Int.max
                for traceIdx in target.lines.indices where target.lines[traceIdx].codexTurnID == tid && target.lines[traceIdx].role == "trace" {
                    if target.lines[traceIdx].turnSequence < maxAssistantSeq {
                        target.lines[traceIdx].turnTrace?.hasFinalAnswer = true
                        target.lines[traceIdx].text = target.lines[traceIdx].turnTrace?.summaryTitle ?? target.lines[traceIdx].text
                    }
                }
            }
            for var remoteLine in turnLines {
                if remoteLine.role == "progress" && turnHasTrace { continue }
                remoteLine.origin = resolvedOrigin
                let existing = target.lines.firstIndex(where: {
                    $0.id == remoteLine.id ||
                    (remoteLine.codexItemID != nil && $0.codexItemID == remoteLine.codexItemID && $0.role == remoteLine.role)
                })
                let fallbackMatch = target.lines.firstIndex(where: {
                    guard $0.codexTurnID == tid && $0.role == remoteLine.role else { return false }
                    if remoteLine.role == "trace" {
                        return ($0.turnTrace?.segmentIndex ?? 0) == (remoteLine.turnTrace?.segmentIndex ?? 0)
                    }
                    if remoteLine.role == "assistant" {
                        if $0.turnSequence == remoteLine.turnSequence { return true }
                        return $0.isStreaming == true && ($0.codexItemID == nil || remoteLine.codexItemID == nil || $0.codexItemID == remoteLine.codexItemID)
                    }
                    return $0.turnSequence == remoteLine.turnSequence
                })
                if let index = existing ?? fallbackMatch {
                    target.lines[index].codexTurnID = tid
                    target.lines[index].date = remoteLine.date
                    if remoteLine.turnSequence > 0 {
                        target.lines[index].turnSequence = remoteLine.turnSequence
                    }
                    if let itemID = remoteLine.codexItemID {
                        target.lines[index].codexItemID = itemID
                    }
                    if resolvedOrigin == .client { target.lines[index].origin = .client }
                    if var attachment = remoteLine.attachment, target.lines[index].attachment == nil || attachment.transferID != nil {
                        attachment.localFiles = target.lines[index].attachment?.localFiles
                        target.lines[index].attachment = attachment
                    }
                    if remoteLine.role == "changes", (remoteLine.changeRevision ?? 0) >= (target.lines[index].changeRevision ?? 0) {
                        target.lines[index].text = remoteLine.text
                        target.lines[index].changeRevision = remoteLine.changeRevision
                    } else if remoteLine.role == "trace", var incomingTrace = remoteLine.turnTrace {
                        let followedByAssistant = turnLines.contains(where: {
                            $0.role == "assistant" && !$0.text.isEmpty && $0.turnSequence > remoteLine.turnSequence
                        })
                        if target.lines[index].turnTrace?.hasFinalAnswer == true || followedByAssistant {
                            incomingTrace.hasFinalAnswer = true
                        }
                        target.lines[index].turnTrace = incomingTrace
                        target.lines[index].text = incomingTrace.summaryTitle
                    } else if ["assistant", "progress"].contains(remoteLine.role) {
                        target.lines[index].text = remoteLine.text
                        target.lines[index].isStreaming = false
                    }
                    continue
                }
                if isClientTurn {
                    let trimmed = remoteLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let unboundIdx = target.lines.firstIndex(where: {
                        $0.origin == .client &&
                        $0.codexTurnID == nil &&
                        $0.role == remoteLine.role &&
                        $0.text.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed &&
                        abs($0.date.timeIntervalSince(remoteLine.date)) < 600
                    }) {
                        target.lines[unboundIdx].codexTurnID = tid
                        target.lines[unboundIdx].turnSequence = remoteLine.turnSequence
                        if remoteLine.role == "user" { target.lines[unboundIdx].delivery = .delivered }
                        continue
                    }
                }
                target.lines.append(remoteLine)
            }
        }

        var existingIDs = Set(target.lines.map(\.id))
        for var extra in ungrouped where existingIDs.insert(extra.id).inserted {
            if extra.origin != .localOnly { extra.origin = .host }
            target.lines.append(extra)
        }

        // Stable chronological merge across client messages, local-only slash commands, and host turns.
        sortTimelineLines(&target.lines, older: older, previousIDs: previousIDs)

        if packet.pagedHistory == true {
            // Preserve the older continuation across overlapping head refreshes.
            // A missed interval starts a fresh chain from the new head page.
            if initialSyncProgress != nil || older || target.latestPageID == nil || !incoming.contains(where: { $0.id == target.latestPageID }) {
                target.historyCursor = packet.historyCursor
                let first = incoming.first
                target.historyBoundaryID = first.flatMap { item in
                    target.lines.first { $0.id == item.id || ($0.codexTurnID == item.codexTurnID && $0.role == item.role && $0.turnSequence == item.turnSequence) }?.id
                }
            }
            if !older { target.latestPageID = incoming.last?.id }
        }
        if !older, let lastTurnID = packet.lastTurnID, !lastTurnID.isEmpty {
            target.lastSyncedTurnID = lastTurnID
        } else if !older, let fallbackTurn = incoming.last(where: { $0.codexTurnID != nil })?.codexTurnID {
            target.lastSyncedTurnID = fallbackTurn
        }
        let maxSyncedMs = target.lines
            .filter { $0.codexTurnID != nil }
            .map { Int64($0.date.timeIntervalSince1970 * 1000) }
            .max()
        if let maxSyncedMs {
            target.lastSyncedTimestampMs = max(target.lastSyncedTimestampMs ?? 0, maxSyncedMs)
        }
        if !older, let remoteMs = packet.remoteUpdatedAtMs, remoteMs > 0 {
            target.remoteUpdatedAtMs = max(target.remoteUpdatedAtMs ?? 0, remoteMs)
            target.updatedAt = max(target.updatedAt, Date(timeIntervalSince1970: Double(remoteMs) / 1000))
        }
        if let newestDate = target.lines.last?.date {
            target.updatedAt = max(target.updatedAt, newestDate)
        }

        if loadedRooms[targetID] != target || unsavedBaselines[targetID] != nil || initialSyncProgress != nil {
            saveRoom(target, prepending: older)
        }
        if room == targetID {
            if older { visibleLimit = lines.count + ChatHistoryCursor.pageSize }
            publishHistory(target)
            project = target.project
            thread = target.thread
        }
    }

    private func reconcileCatalogNodes(_ nodes: [CatalogProjectNode], isFullCatalog: Bool) {
        let filteredNodes = nodes.compactMap { node -> CatalogProjectNode? in
            guard hostCache.syncedProjectIDs.contains(node.projectID) else { return nil }
            let allowedSessions = node.sessions.filter { !hostCache.excludedThreadIDs.contains($0.threadID) }
            return CatalogProjectNode(projectID: node.projectID, name: node.name, sessions: allowedSessions)
        }
        if isFullCatalog {
            hostCache.catalogNodes = filteredNodes
        } else {
            let incomingIDs = Set(filteredNodes.map(\.projectID))
            hostCache.catalogNodes = filteredNodes + hostCache.catalogNodes.filter {
                !incomingIDs.contains($0.projectID) && hostCache.syncedProjectIDs.contains($0.projectID)
            }
        }
        let incomingSessions = nodes.flatMap(\.sessions)
        if isFullCatalog {
            runningThreadIDs = Set(incomingSessions.filter(\.isRunning).map(\.threadID))
        } else {
            for session in incomingSessions {
                if session.isRunning {
                    runningThreadIDs.insert(session.threadID)
                } else {
                    runningThreadIDs.remove(session.threadID)
                }
            }
        }

        var roomsToSync: [UUID] = []
        for node in filteredNodes {
            if !projects.contains(where: { $0.id == node.projectID }) {
                projects.append(ChatChoice(id: node.projectID, name: node.name))
            }
            for session in node.sessions {
                let remoteDate = session.activityDate
                if let idx = hostCache.rooms.firstIndex(where: { $0.thread == session.threadID && ($0.project == node.projectID || $0.project == nil) }) {
                    var existing = hostCache.rooms[idx]
                    let prevRemoteMs = existing.remoteUpdatedAtMs ?? 0
                    existing.project = node.projectID
                    if !session.title.isEmpty { existing.title = session.title }
                    if var inMem = loadedRooms[existing.id] {
                        inMem.project = node.projectID
                        if !session.title.isEmpty { inMem.title = session.title }
                        loadedRooms[existing.id] = inMem
                    }
                    if session.updatedAtMs > prevRemoteMs {
                        existing.updatedAt = max(existing.updatedAt, remoteDate)
                        existing.remoteUpdatedAtMs = session.updatedAtMs
                        if !session.preview.isEmpty { existing.lastText = session.preview }
                        if room == existing.id && !historyViews.isEmpty { roomsToSync.append(existing.id) }
                    }
                    hostCache.rooms[idx] = existing
                } else {
                    let rid = deterministicRoomID(projectID: node.projectID, threadID: session.threadID)
                    let summary = CachedRoomSummary(
                        id: rid,
                        project: node.projectID,
                        title: session.title.isEmpty ? node.name : session.title,
                        thread: session.threadID,
                        updatedAt: remoteDate,
                        lastText: session.preview.isEmpty ? nil : session.preview,
                        lastRole: nil,
                        lastDelivery: nil,
                        draftPreview: nil,
                        remoteUpdatedAtMs: session.updatedAtMs
                    )
                    hostCache.rooms.append(summary)
                }
            }
        }
        hostCache.projects = projects
        hostCache.rooms.sort { $0.updatedAt > $1.updatedAt }
        for rid in roomsToSync {
            requestSyncThreadIfNeeded(for: rid, force: true)
        }
    }

    private func deterministicRoomID(projectID: String, threadID: String) -> UUID {
        let seed = "forconnect.room.v1:\(storageHostID ?? "local"):\(projectID):\(threadID)"
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes: uuid_t = (
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5], digest[6], digest[7],
            digest[8], digest[9], digest[10], digest[11],
            digest[12], digest[13], digest[14], digest[15]
        )
        bytes.6 = (bytes.6 & 0x0F) | 0x50
        bytes.8 = (bytes.8 & 0x3F) | 0x80
        return UUID(uuid: bytes)
    }

    private func saveRoom(_ value: CachedChatRoom, prepending: Bool = false) {
        let previous = loadedRooms[value.id]
        loadedRooms[value.id] = value
        upsertRoomSummary(value)
        persistRoomImmediately(value, previous: previous, prepending: prepending)
        persistHostCache()
    }

    private func upsertRoomSummary(_ value: CachedChatRoom) {
        var summary = makeSummary(from: value)
        if let storageHostID {
            externalHostSummaries[storageHostID] = summary
            loadedExternalHosts.insert(storageHostID)
        }
        if let index = hostCache.rooms.firstIndex(where: { $0.id == value.id }) {
            if let remote = hostCache.rooms[index].remoteUpdatedAtMs {
                summary.remoteUpdatedAtMs = max(summary.remoteUpdatedAtMs ?? 0, remote)
            }
            summary.updatedAt = max(summary.updatedAt, hostCache.rooms[index].updatedAt)
            hostCache.rooms[index] = summary
        } else {
            hostCache.rooms.append(summary)
        }
        hostCache.rooms.sort { $0.updatedAt > $1.updatedAt }
        refreshPublishedRooms()
    }

    private func makeSummary(from value: CachedChatRoom) -> CachedRoomSummary {
        let lastLine = value.lines.last(where: { $0.origin != .localOnly }) ?? value.lines.last
        let trimmedDraft = value.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let previewLineText: String? = {
            guard let lastLine else { return nil }
            if lastLine.role == "changes" { return "本轮 Codex Changes" }
            if let att = lastLine.attachment {
                let prefix = att.kind == "photo" ? "[图片]" : att.kind == "video" ? "[视频]" : "[文件]"
                let body = lastLine.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return body.isEmpty ? "\(prefix) \(att.names.first ?? "")" : "\(prefix) \(body)"
            }
            return String(lastLine.text.prefix(120))
        }()
        return CachedRoomSummary(
            id: value.id,
            project: value.project,
            title: value.title,
            thread: value.thread,
            updatedAt: value.updatedAt,
            lastText: previewLineText,
            lastRole: lastLine?.role,
            lastDelivery: lastLine?.role == "user" ? (lastLine?.delivery ?? .delivered) : nil,
            draftPreview: trimmedDraft.isEmpty ? nil : String(trimmedDraft.prefix(80)),
            remoteUpdatedAtMs: value.remoteUpdatedAtMs
        )
    }

    private func refreshPublishedRooms() {
        rooms = hostCache.rooms.map { ChatChoice(id: $0.id.uuidString, name: $0.title) }
        refreshProjectGroups()
    }

    private func refreshProjectGroups() {
        var projectNameMap: [String: String] = [:]
        for choice in projects { projectNameMap[choice.id] = choice.name }
        for node in hostCache.catalogNodes { projectNameMap[node.projectID] = node.name }

        let visible = hostCache.hasCompletedInitialSync
            ? hostCache.syncedProjectIDs : Set(hostCache.rooms.compactMap(\.project))
        let ordered = projects.map(\.id).filter(visible.contains)
        let baseline = ordered + visible.subtracting(ordered).sorted()
        let pinned = hostCache.pinnedProjectIDs
        let visibleProjectIDs = baseline.filter(pinned.contains) + baseline.filter { !pinned.contains($0) }

        var groups: [ProjectSessionGroup] = []
        for pid in visibleProjectIDs {
            let pName = projectNameMap[pid] ?? "项目"
            let collapsed = hostCache.allProjectsCollapsed || hostCache.collapsedProjectIDs.contains(pid)
            let matchingRooms = hostCache.rooms
                .filter { summary in
                    guard summary.project == pid else { return false }
                    if let tid = summary.thread, hostCache.excludedThreadIDs.contains(tid) {
                        return false
                    }
                    return true
                }
                .sorted { lhs, rhs in
                    let leftPinned = hostCache.pinnedRoomIDs.contains(lhs.id)
                    if leftPinned != hostCache.pinnedRoomIDs.contains(rhs.id) { return leftPinned }
                    if lhs.updatedAt != rhs.updatedAt { return lhs.updatedAt > rhs.updatedAt }
                    return lhs.id.uuidString < rhs.id.uuidString
                }
                .map { summary -> SessionRowItem in
                    let hasDraft = !(summary.draftPreview?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                    let preview = hasDraft ? summary.draftPreview : summary.lastText
                    let outgoing = !hasDraft && summary.lastRole == "user"
                    let running = isRoomRunning(roomID: summary.id, threadID: summary.thread)
                    let runningText = running ? runningStatusText(for: summary.id, threadID: summary.thread) : nil
                    return SessionRowItem(
                        roomID: summary.id,
                        projectID: pid,
                        threadID: summary.thread,
                        title: summary.title,
                        previewText: preview?.replacingOccurrences(of: "\n", with: " "),
                        isDraft: hasDraft,
                        isOutgoing: outgoing,
                        delivery: outgoing ? (summary.lastDelivery ?? .delivered) : nil,
                        updatedAt: summary.updatedAt,
                        isPinned: hostCache.pinnedRoomIDs.contains(summary.id),
                        isRunning: running,
                        runningStatusText: runningText
                    )
                }
            groups.append(ProjectSessionGroup(
                projectID: pid,
                projectName: pName,
                isCollapsed: collapsed,
                sessions: matchingRooms,
                isPinned: pinned.contains(pid)
            ))
        }
        projectGroups = groups
    }

    private func persistRoomImmediately(_ value: CachedChatRoom, previous: CachedChatRoom?, prepending: Bool = false) {
        if dirtyRoomID == value.id {
            pendingPersistTask?.cancel()
            pendingPersistTask = nil
            dirtyRoomID = nil
        }
        guard let storageHostID else { return }
        let baseline = unsavedBaselines[value.id] ?? previous
        do {
            try store.save(value, host: storageHostID, previous: baseline, prepending: prepending)
            unsavedBaselines.removeValue(forKey: value.id)
        } catch {
            if unsavedBaselines[value.id] == nil {
                unsavedBaselines[value.id] = baseline ?? CachedChatRoom(id: value.id, project: value.project, title: value.title, thread: value.thread, lines: [])
            }
            toast = "本地聊天记录暂时无法保存"
        }
    }

    private func scheduleRoomPersist(_ roomID: UUID) {
        if let previous = dirtyRoomID, previous != roomID {
            flushPendingRoomPersist()
        }
        dirtyRoomID = roomID
        pendingPersistTask?.cancel()
        pendingPersistTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            self?.flushPendingRoomPersist()
        }
    }

    private func applyConfig(_ config: CodexModelConfigSummary, revision: Int?) {
        if let revision {
            guard revision >= configRevision else { return }
            configRevision = revision
        }
        guard config != modelConfig else { return }
        modelConfig = config
        hostCache.modelConfig = config
        persistHostCache()
    }

    private func persistHostCache() {
        guard let storageHostID else { return }
        try? store.save(hostCache, host: storageHostID)
    }

    private func defaultRoomTitle(for projectID: String?) -> String {
        if let projectID, let name = projects.first(where: { $0.id == projectID })?.name {
            return name
        }
        return "会话"
    }

    private func nonEmptyTitle(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return String(trimmed.prefix(60))
    }

    private func recentContextLines(for roomID: UUID) -> [ChatLine]? {
        guard let cached = cachedRoom(roomID) else { return nil }
        func context(_ lines: [ChatLine]) -> [ChatLine] {
            lines.filter { $0.origin != .localOnly && ($0.role == "user" || $0.role == "assistant") }
        }
        var recent = context(cached.lines)
        var first = cached.lines.first?.id
        var more = cached.hasOlderLocalLines
        while recent.count < 12, more, let id = first, let storageHostID,
              let page = try? store.olderLines(in: roomID, host: storageHostID, before: id) {
            recent.insert(contentsOf: context(page.lines), at: 0)
            first = page.lines.first?.id
            more = page.hasMore
        }
        let filtered = recent.suffix(12)
            .map { line -> ChatLine in
                let clipped = String(line.text.unicodeScalars.prefix(1200))
                return ChatLine(id: line.id, role: line.role, text: clipped, date: line.date)
            }
        return filtered.isEmpty ? nil : filtered
    }

    // MARK: Live Stream, Turn Trace & Takeover Synthesis

    private static func roleSortRank(_ role: String) -> Int {
        switch role {
        case "user": return 0
        case "trace", "progress", "assistant": return 1
        case "changes": return 2
        default: return 3
        }
    }

    private static func middleRoleTieRank(_ role: String) -> Int {
        switch role {
        case "trace": return 0
        case "progress": return 1
        case "assistant": return 2
        default: return 3
        }
    }

    private func sortTimelineLines(_ lines: inout [ChatLine], older: Bool = false, previousIDs: Set<UUID> = []) {
        let enumerated = lines.enumerated().map { ($0.offset, $0.element) }
        lines = enumerated.sorted { lhs, rhs in
            if let t1 = lhs.1.codexTurnID, let t2 = rhs.1.codexTurnID, !t1.isEmpty, t1 == t2 {
                let r1 = Self.roleSortRank(lhs.1.role)
                let r2 = Self.roleSortRank(rhs.1.role)
                if r1 != r2 { return r1 < r2 }
                if lhs.1.turnSequence != rhs.1.turnSequence { return lhs.1.turnSequence < rhs.1.turnSequence }
                if lhs.1.role != rhs.1.role {
                    let tRank1 = Self.middleRoleTieRank(lhs.1.role)
                    let tRank2 = Self.middleRoleTieRank(rhs.1.role)
                    if tRank1 != tRank2 { return tRank1 < tRank2 }
                }
                if lhs.1.date != rhs.1.date { return lhs.1.date < rhs.1.date }
                return lhs.0 < rhs.0
            }
            if lhs.1.date != rhs.1.date { return lhs.1.date < rhs.1.date }
            if older && previousIDs.contains(lhs.1.id) != previousIDs.contains(rhs.1.id) {
                return !previousIDs.contains(lhs.1.id)
            }
            return lhs.0 < rhs.0
        }.map(\.1)
    }

    private func resolveTargetRoomID(for p: ChatPacket) -> UUID? {
        if let roomID = p.room { return roomID }
        if let tid = p.thread, !tid.isEmpty {
            if let current = room, cachedRoom(current)?.thread == tid { return current }
            return hostCache.rooms.first(where: { $0.thread == tid })?.id
        }
        return nil
    }

    private func applyStreamDelta(_ p: ChatPacket) {
        guard let payload = p.streamDelta, let targetID = resolveTargetRoomID(for: p) else { return }
        var target = cachedRoom(targetID) ?? CachedChatRoom(
            id: targetID,
            project: p.project,
            title: nonEmptyTitle(p.text) ?? defaultRoomTitle(for: p.project),
            thread: p.thread,
            lines: [],
            updatedAt: Date()
        )
        if let nextProject = p.project { target.project = nextProject }
        if let nextThread = p.thread, !nextThread.isEmpty { target.thread = nextThread }
        let resolvedThread = target.thread ?? p.thread ?? targetID.uuidString
        let isClientTurn = target.clientInitiatedTurnIDs.contains(payload.turnID)
        let origin: MessageOrigin = isClientTurn ? .client : .host
        let anchorDate: Date = {
            if let existing = target.lines.last(where: { $0.codexTurnID == payload.turnID })?.date {
                return existing
            }
            if let ms = payload.startedAtMs {
                return Date(timeIntervalSince1970: Double(ms) / 1_000.0)
            }
            return Date()
        }()

        if roomSettings[targetID]?.activeTurnID != payload.turnID {
            var settings = roomSettings[targetID] ?? ChatThreadLiveSettings(threadID: target.thread)
            settings.activeTurnID = payload.turnID
            roomSettings[targetID] = settings
        }
        if !resolvedThread.isEmpty {
            runningThreadIDs.insert(resolvedThread)
        }

        switch payload.target {
        case .finalMessage, .commentary:
            for traceIdx in target.lines.indices where target.lines[traceIdx].codexTurnID == payload.turnID && target.lines[traceIdx].role == "trace" {
                let traceSeq = target.lines[traceIdx].turnSequence
                if payload.turnSequence == nil || traceSeq < payload.turnSequence! {
                    var trace = target.lines[traceIdx].turnTrace ?? ChatTurnTrace(turnID: payload.turnID)
                    trace.hasFinalAnswer = true
                    if trace.turnStatus == .running {
                        trace.markCompleted(status: .completed, completedAtMs: payload.startedAtMs)
                    }
                    target.lines[traceIdx].turnTrace = trace
                    target.lines[traceIdx].text = trace.summaryTitle
                }
            }
            target.lines.removeAll { $0.codexTurnID == payload.turnID && $0.isReplyPreview == true }
            if let msgIdx = target.lines.firstIndex(where: {
                $0.codexTurnID == payload.turnID && $0.role == "assistant" &&
                ($0.codexItemID == payload.itemID || ($0.codexItemID == nil && $0.isStreaming == true))
            }) {
                target.lines[msgIdx].codexItemID = payload.itemID
                target.lines[msgIdx].text += payload.delta
                target.lines[msgIdx].isStreaming = true
                if let explicitSeq = payload.turnSequence, target.lines[msgIdx].turnSequence != explicitSeq {
                    target.lines[msgIdx].turnSequence = explicitSeq
                    sortTimelineLines(&target.lines)
                }
            } else {
                let maxSeq = target.lines
                    .filter { $0.codexTurnID == payload.turnID && ($0.role == "assistant" || $0.role == "trace") }
                    .map(\.turnSequence)
                    .max() ?? 0
                let seq = payload.turnSequence ?? max(1, maxSeq + 1)
                let lineID = ChatLine.deterministicID(threadID: resolvedThread, turnID: payload.turnID, sequence: seq, role: "assistant")
                let created = ChatLine(
                    id: lineID,
                    role: "assistant",
                    text: payload.delta,
                    date: anchorDate.addingTimeInterval(0.002),
                    origin: origin,
                    codexTurnID: payload.turnID,
                    turnSequence: seq,
                    codexItemID: payload.itemID,
                    isStreaming: true
                )
                target.lines.append(created)
                sortTimelineLines(&target.lines)
            }

        default:
            target.lines.removeAll { $0.codexTurnID == payload.turnID && $0.role == "progress" }
            let segIdx = payload.segmentIndex ?? 0
            let traceID = ChatLine.deterministicID(threadID: resolvedThread, turnID: payload.turnID, sequence: segIdx, role: "trace")
            if let traceIdx = target.lines.firstIndex(where: {
                $0.id == traceID ||
                ($0.codexTurnID == payload.turnID && $0.role == "trace" && ($0.turnTrace?.segmentIndex ?? 0) == segIdx)
            }) {
                var trace = target.lines[traceIdx].turnTrace ?? ChatTurnTrace(
                    turnID: payload.turnID,
                    segmentIndex: segIdx,
                    turnSequence: payload.turnSequence ?? target.lines[traceIdx].turnSequence,
                    startedAtMs: payload.startedAtMs
                )
                trace.applyDelta(payload)
                target.lines[traceIdx].turnTrace = trace
                target.lines[traceIdx].text = trace.summaryTitle
                if let explicitSeq = payload.turnSequence, target.lines[traceIdx].turnSequence != explicitSeq {
                    target.lines[traceIdx].turnSequence = explicitSeq
                    sortTimelineLines(&target.lines)
                }
            } else {
                let maxSeq = target.lines
                    .filter { $0.codexTurnID == payload.turnID && ($0.role == "assistant" || $0.role == "trace") }
                    .map(\.turnSequence)
                    .max() ?? 0
                let seq = payload.turnSequence ?? max(1, maxSeq + 1)
                var trace = ChatTurnTrace(turnID: payload.turnID, segmentIndex: segIdx, turnSequence: seq, startedAtMs: payload.startedAtMs)
                trace.applyDelta(payload)
                let created = ChatLine(
                    id: traceID,
                    role: "trace",
                    text: trace.summaryTitle,
                    date: anchorDate.addingTimeInterval(0.001),
                    origin: origin,
                    codexTurnID: payload.turnID,
                    turnSequence: seq,
                    turnTrace: trace
                )
                target.lines.append(created)
                sortTimelineLines(&target.lines)
            }
        }

        target.updatedAt = Date()
        loadedRooms[targetID] = target
        upsertRoomSummary(target)
        scheduleRoomPersist(targetID)
        if room == targetID {
            visibleLimit = max(visibleLimit, min(target.lines.count, lines.count + 2))
            publishHistory(target)
            self.project = target.project
            self.thread = target.thread
        }
    }

    private func applyTraceUpdate(_ p: ChatPacket) {
        guard var incoming = p.turnTrace, !incoming.steps.isEmpty, let targetID = resolveTargetRoomID(for: p) else { return }
        var target = cachedRoom(targetID) ?? CachedChatRoom(
            id: targetID,
            project: p.project,
            title: nonEmptyTitle(p.text) ?? defaultRoomTitle(for: p.project),
            thread: p.thread,
            lines: [],
            updatedAt: Date()
        )
        if let nextProject = p.project { target.project = nextProject }
        if let nextThread = p.thread, !nextThread.isEmpty { target.thread = nextThread }
        let resolvedThread = target.thread ?? p.thread ?? targetID.uuidString
        let isClientTurn = target.clientInitiatedTurnIDs.contains(incoming.turnID)
        let origin: MessageOrigin = isClientTurn ? .client : .host
        if incoming.turnStatus == .running {
            if roomSettings[targetID]?.activeTurnID != incoming.turnID {
                var settings = roomSettings[targetID] ?? ChatThreadLiveSettings(threadID: target.thread)
                settings.activeTurnID = incoming.turnID
                roomSettings[targetID] = settings
            }
            if !resolvedThread.isEmpty {
                runningThreadIDs.insert(resolvedThread)
            }
        }
        let resolvedSeq: Int = {
            if incoming.turnSequence > 0 { return incoming.turnSequence }
            let maxSeq = target.lines
                .filter { $0.codexTurnID == incoming.turnID && ($0.role == "assistant" || $0.role == "trace") }
                .map(\.turnSequence)
                .max() ?? 0
            return max(1, maxSeq + 1)
        }()
        incoming.turnSequence = resolvedSeq
        if target.lines.contains(where: { $0.codexTurnID == incoming.turnID && $0.role == "assistant" && !$0.text.isEmpty && $0.turnSequence > resolvedSeq }) {
            incoming.hasFinalAnswer = true
        }
        if incoming.segmentIndex > 0 {
            for prevIdx in target.lines.indices where target.lines[prevIdx].codexTurnID == incoming.turnID && target.lines[prevIdx].role == "trace" {
                if let prevTrace = target.lines[prevIdx].turnTrace, prevTrace.segmentIndex < incoming.segmentIndex {
                    var closed = prevTrace
                    closed.hasFinalAnswer = true
                    if closed.turnStatus == .running {
                        closed.markCompleted(status: .completed, completedAtMs: incoming.startedAtMs)
                    }
                    target.lines[prevIdx].turnTrace = closed
                    target.lines[prevIdx].text = closed.summaryTitle
                }
            }
        }
        target.lines.removeAll { $0.codexTurnID == incoming.turnID && $0.role == "progress" }
        let traceID = ChatLine.deterministicID(threadID: resolvedThread, turnID: incoming.turnID, sequence: incoming.segmentIndex, role: "trace")
        if let idx = target.lines.firstIndex(where: {
            $0.id == traceID ||
            ($0.codexTurnID == incoming.turnID && $0.role == "trace" && ($0.turnTrace?.segmentIndex ?? 0) == incoming.segmentIndex)
        }) {
            if target.lines[idx].turnTrace?.hasFinalAnswer == true { incoming.hasFinalAnswer = true }
            target.lines[idx].id = traceID
            target.lines[idx].turnSequence = resolvedSeq
            target.lines[idx].turnTrace = incoming
            target.lines[idx].text = incoming.summaryTitle
            sortTimelineLines(&target.lines)
        } else {
            let baseDate: Date = {
                if let userDate = target.lines.first(where: { $0.codexTurnID == incoming.turnID && $0.role == "user" })?.date {
                    return userDate.addingTimeInterval(0.001)
                }
                if let ms = incoming.startedAtMs {
                    return Date(timeIntervalSince1970: Double(ms) / 1_000.0)
                }
                return Date()
            }()
            let line = ChatLine(
                id: traceID,
                role: "trace",
                text: incoming.summaryTitle,
                date: baseDate,
                origin: origin,
                codexTurnID: incoming.turnID,
                turnSequence: resolvedSeq,
                turnTrace: incoming
            )
            target.lines.append(line)
            sortTimelineLines(&target.lines)
        }
        target.updatedAt = Date()
        loadedRooms[targetID] = target
        upsertRoomSummary(target)
        scheduleRoomPersist(targetID)
        if room == targetID {
            visibleLimit = max(visibleLimit, min(target.lines.count, lines.count + 2))
            publishHistory(target)
            self.project = target.project
            self.thread = target.thread
        }
    }

    private func applyTurnStateChange(_ p: ChatPacket) {
        let targetID = resolveTargetRoomID(for: p)
        let resolvedThreadID = p.thread
            ?? p.threadSettings?.threadID
            ?? targetID.flatMap { id in loadedRooms[id]?.thread ?? hostCache.rooms.first(where: { $0.id == id })?.thread }
        let incomingActiveTurn = p.threadSettings?.activeTurnID ?? p.turnID
        let isRunning = !(incomingActiveTurn?.isEmpty ?? true)
        if let tid = resolvedThreadID, !tid.isEmpty {
            if isRunning {
                runningThreadIDs.insert(tid)
            } else {
                runningThreadIDs.remove(tid)
            }
        }
        if let targetID {
            if let settings = p.threadSettings {
                roomSettings[targetID] = settings
            } else {
                var current = roomSettings[targetID] ?? ChatThreadLiveSettings(threadID: resolvedThreadID)
                current.activeTurnID = p.turnID
                roomSettings[targetID] = current
            }
        }
        refreshProjectGroups()
        guard let targetID else { return }
        let activeTurn = roomSettings[targetID]?.activeTurnID
        guard activeTurn == nil || activeTurn?.isEmpty == true, var target = cachedRoom(targetID) else { return }
        var changed = false
        let finishedStatus: ChatTraceStepStatus = {
            switch p.text?.lowercased() {
            case "failed", "error": return .failed
            case "interrupted", "cancelled", "canceled": return .interrupted
            default: return .completed
            }
        }()
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        for idx in target.lines.indices {
            if target.lines[idx].isStreaming == true {
                target.lines[idx].isStreaming = false
                changed = true
            }
            if target.lines[idx].role == "trace", target.lines[idx].turnTrace?.turnStatus == .running {
                target.lines[idx].turnTrace?.markCompleted(status: finishedStatus, completedAtMs: nowMs)
                target.lines[idx].text = target.lines[idx].turnTrace?.summaryTitle ?? target.lines[idx].text
                changed = true
            }
        }
        if changed {
            saveRoom(target)
            if room == targetID { publishHistory(target) }
        }
    }

    private func applyThreadForked(_ p: ChatPacket) {
        guard let targetID = p.room ?? room, let newThread = p.thread, !newThread.isEmpty else { return }
        if var target = cachedRoom(targetID) {
            if let oldThread = target.thread {
                threadSyncRequests.removeValue(forKey: oldThread)
                partialSyncText.removeValue(forKey: oldThread)
            }
            target.thread = newThread
            if let nextProject = p.project { target.project = nextProject }
            if let settings = p.threadSettings { roomSettings[targetID] = settings }
            target.updatedAt = Date()
            saveRoom(target)
            if room == targetID {
                self.thread = newThread
                self.project = target.project
                publishHistory(target)
                requestSyncThreadIfNeeded(for: targetID, force: true)
            }
        }
        if let message = p.text, !message.isEmpty {
            toast = message
        }
    }
}

struct CodexModelSettingsView: View {
    @ObservedObject var chat: ProjectChatClient
    @Environment(\.dismiss) private var dismiss
    @State private var config: CodexModelConfigSummary?
    @State private var scopeToThread = true
    @State private var model = ""
    @State private var effort = ""
    @State private var access = ""
    @State private var approval = ""
    @State private var planMode = false
    @State private var confirmFullAccess = false
    @State private var conflict = false
    @State private var errorMessage: String?
    @State private var busy = true

    private var canScopeToThread: Bool { chat.room != nil && chat.supportsLiveStream }
    private var liveThreadSettings: ChatThreadLiveSettings? { chat.currentRoomSettings }
    private var option: CodexModelOption? { config?.availableModels.first { $0.id == model } }
    private var selectedEffort: String? { option?.efforts.contains(effort) == true ? effort : nil }
    private var dirty: Bool {
        guard let config else { return false }
        if scopeToThread && canScopeToThread {
            let baseModel = liveThreadSettings?.model ?? config.effectiveModelID ?? ""
            let baseEffort = liveThreadSettings?.effort ?? config.effectiveEffort ?? ""
            let baseApproval = liveThreadSettings?.approvalPolicy ?? config.access?.approval ?? ""
            let baseAccess = liveThreadSettings?.permissionsProfile ?? liveThreadSettings?.sandboxMode ?? config.access?.selected ?? ""
            let basePlan = liveThreadSettings?.isPlanMode ?? false
            return model != baseModel || effort != baseEffort || approval != baseApproval || access != baseAccess || planMode != basePlan
        }
        return model != (config.effectiveModelID ?? "") || effort != (config.effectiveEffort ?? "") ||
            access != (config.access?.selected ?? "") || approval != (config.access?.approval ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if !chat.ready { Label("主机离线，显示此 Mac 上次同步的配置。", systemImage: "wifi.slash") }
                if canScopeToThread {
                    Section {
                        Picker("生效范围", selection: $scopeToThread) {
                            Text("当前会话（双端实时同步）").tag(true)
                            Text("Mac 全局默认").tag(false)
                        }
                        .pickerStyle(.segmented)
                        .onChange(of: scopeToThread) { _, _ in
                            if let config { apply(config) }
                        }
                    }
                }
                if let config {
                    Section(scopeToThread && canScopeToThread ? "当前会话生效状态" : "Mac 当前配置") {
                        if scopeToThread && canScopeToThread, let live = liveThreadSettings, let liveModel = live.model, !liveModel.isEmpty {
                            Text("\(liveModel) · \(live.effort.map(CodexModelConfigSummary.shortEffortLabel) ?? "默认推理")")
                            if let cwd = live.cwd, !cwd.isEmpty {
                                Text(cwd).font(.caption).foregroundStyle(.secondary)
                            }
                        } else {
                            Text(chat.modelConfig.statusTitle)
                        }
                        if let rights = chat.modelConfig.access {
                            Text([rights.selected, rights.approval].map(CodexAccessConfig.title).joined(separator: " · ")).foregroundStyle(.secondary)
                        }
                    }
                    Section {
                        Picker("模型", selection: $model) {
                            if option == nil { Text(model.isEmpty ? "请选择模型" : model).tag(model) }
                            ForEach(config.availableModels) { item in Text(item.displayName).tag(item.id) }
                        }
                        .onChange(of: model) { _, _ in
                            guard let option, !option.efforts.contains(effort) else { return }
                            effort = option.defaultEffort.isEmpty ? (option.efforts.first ?? "") : option.defaultEffort
                        }
                        if let option, !option.efforts.isEmpty {
                            Picker("推理档位", selection: $effort) {
                                ForEach(option.efforts, id: \.self) { Text(CodexModelConfigSummary.effortLabel($0)).tag($0) }
                            }
                        }
                        if scopeToThread && canScopeToThread {
                            Toggle("Plan 规划模式（先出方案再执行）", isOn: $planMode)
                        }
                    } footer: {
                        Text(scopeToThread && canScopeToThread
                             ? "即时同步至当前 Codex 会话，手机端与 Mac 端后续轮次共享此模型、推理强度与 Plan 模式。"
                             : "保存为 Mac 的用户默认配置。项目级设置仍然生效。")
                    }
                    if let rights = config.access, chat.supportsWorkspaceTools {
                        Section("访问权限") {
                            Picker("权限配置", selection: $access) {
                                if !rights.profiles.contains(where: { $0.id == access }) {
                                    Text(CodexAccessConfig.title(rights.selected)).tag(rights.selected ?? "")
                                }
                                ForEach(rights.profiles) { profile in
                                    Text(CodexAccessConfig.title(profile.id)).tag(profile.id).disabled(!profile.allowed)
                                }
                            }
                            if let description = rights.profiles.first(where: { $0.id == access })?.description {
                                Text(description).font(.footnote).foregroundStyle(.secondary)
                            }
                            Picker("审批策略", selection: $approval) {
                                if !rights.approvals.contains(approval) {
                                    Text(CodexAccessConfig.title(rights.approval)).tag(rights.approval ?? "")
                                }
                                ForEach(rights.approvals, id: \.self) { Text(CodexAccessConfig.title($0)).tag($0) }
                            }
                        }
                    }
                    if conflict {
                        Text("另一端已修改配置。你的选择仍在此处，请载入最新配置后再编辑。")
                        Button("载入最新配置") { apply(chat.modelConfig) }
                    }
                }
                if busy { ProgressView("正在等待 Mac 确认…") }
                if let errorMessage {
                    Text(errorMessage)
                    Button("重新读取") { Task { await load() } }
                }
            }
            .disabled(busy)
            .formStyle(.grouped)
            .navigationTitle("Codex 配置")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if access.hasSuffix("danger-full-access"), access != config?.access?.selected { confirmFullAccess = true }
                        else { Task { await save() } }
                    }
                    .disabled(!chat.ready || busy || !dirty || conflict || (option?.efforts.isEmpty == false && selectedEffort == nil))
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 450)
        #endif
        .task(id: chat.hostID) { await load() }
        .onChange(of: chat.modelConfig) { _, next in
            guard !busy, config != next else { return }
            if dirty { conflict = true } else { apply(next) }
        }
        .confirmationDialog("允许 Codex 完全访问这台 Mac？", isPresented: $confirmFullAccess) {
            Button("保存完全访问", role: .destructive) { Task { await save() } }
        } message: { Text("此配置允许 Codex 访问工作区以外的文件和网络。") }
    }

    private func apply(_ result: CodexModelConfigSummary) {
        config = result
        if scopeToThread && canScopeToThread, let live = liveThreadSettings {
            model = live.model ?? result.effectiveModelID ?? ""
            effort = live.effort ?? result.effectiveEffort ?? ""
            access = live.permissionsProfile ?? live.sandboxMode ?? result.access?.selected ?? ""
            approval = live.approvalPolicy ?? result.access?.approval ?? ""
            planMode = live.isPlanMode
        } else {
            model = result.effectiveModelID ?? ""
            effort = result.effectiveEffort ?? ""
            access = result.access?.selected ?? ""
            approval = result.access?.approval ?? ""
            planMode = false
        }
        conflict = false
        errorMessage = nil
    }

    private func load() async {
        scopeToThread = canScopeToThread
        busy = true
        apply(chat.modelConfig)
        defer { if !Task.isCancelled { busy = false } }
        guard chat.ready else { return }
        do {
            let result = try await chat.requestModelConfig()
            guard !Task.isCancelled else { return }
            apply(result)
            if result.availableModels.isEmpty { errorMessage = "Mac 当前没有可选模型。" }
        } catch {
            if !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func save() async {
        guard let config else { return }
        busy = true
        errorMessage = nil
        defer { busy = false }
        do {
            let result: CodexModelConfigSummary
            if scopeToThread && canScopeToThread {
                let edit = CodexConfigEdit(
                    model: option != nil ? model : nil,
                    effort: selectedEffort,
                    access: access.isEmpty ? nil : access,
                    approval: approval.isEmpty ? nil : approval,
                    collaborationMode: planMode ? "plan" : "default",
                    threadScoped: true,
                    expectedVersion: config.version
                )
                result = try await chat.requestModelConfig(edit: edit)
                chat.toast = "当前会话设置已实时同步"
                dismiss()
                return
            } else if chat.supportsWorkspaceTools {
                let changeModel = model != config.effectiveModelID
                let edit = CodexConfigEdit(model: changeModel && option != nil ? model : nil,
                                           effort: changeModel || effort != config.effectiveEffort ? selectedEffort : nil,
                                           access: access != (config.access?.selected ?? "") ? access : nil,
                                           approval: approval != (config.access?.approval ?? "") ? approval : nil,
                                           expectedVersion: config.version)
                result = try await chat.requestModelConfig(edit: edit)
            } else {
                result = try await chat.requestModelConfig(model: model, effort: selectedEffort)
            }
            chat.toast = "Mac 已保存 · " + result.compactTitle
            dismiss()
        } catch {
            if config != chat.modelConfig { conflict = true }
            errorMessage = error.localizedDescription
        }
    }
}

struct ChatHistoryHeader: View {
    @ObservedObject var chat: ProjectChatClient

    var body: some View {
        if chat.room != nil && chat.hasOlderHistory {
            Button("载入更早的消息") { chat.loadOlderHistory() }
                .font(.caption)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
    }
}

struct ChatHistoryScroll: ViewModifier {
    @ObservedObject var chat: ProjectChatClient
    var bottomAnchor: String?
    @State private var viewID = UUID()
    @State private var userScrolling = false
    @State private var requested = false
    @State private var nearTop = false
    @State private var followingTail = true

    private struct Edges: Equatable {
        let top: Int
        let nearBottom: Bool
    }

    func body(content: Content) -> some View {
        ScrollViewReader { reader in
            content
                .scrollBounceBehavior(.always, axes: .vertical)
                .onScrollPhaseChange { _, phase in
                    userScrolling = phase == .interacting || phase == .decelerating
                    if phase == .interacting { requested = false }
                }
                .onScrollGeometryChange(for: Edges.self) { geometry in
                    Edges(top: Int(min(64, max(-64, geometry.contentOffset.y + geometry.contentInsets.top))),
                          nearBottom: geometry.contentSize.height - geometry.visibleRect.maxY <= 44)
                } action: { old, new in
                    nearTop = new.top < 64
                    if userScrolling { followingTail = new.nearBottom }
                    guard userScrolling, new.top < old.top, new.top < 36, !requested, chat.hasOlderHistory else { return }
                    requested = true
                    chat.loadOlderHistory()
                }
                .onChange(of: chat.lines.first?.id) { old, new in
                    guard nearTop, let old, old == chat.historyAnchorID, new != old,
                          chat.lines.contains(where: { $0.id == old }) else { return }
                    reader.scrollTo(old.uuidString, anchor: .top)
                }
                .onAppear {
                    chat.showHistory(viewID)
                    if let bottomAnchor { reader.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                .onDisappear { chat.hideHistory(viewID) }
                .onChange(of: chat.roomEntryToken) { _, _ in
                    followingTail = true
                    if let bottomAnchor { reader.scrollTo(bottomAnchor, anchor: .bottom) }
                }
                .onChange(of: chat.lines.last) { _, _ in
                    if followingTail, let bottomAnchor { reader.scrollTo(bottomAnchor, anchor: .bottom) }
                }
        }
    }
}

struct ProjectChatView: View {
    @ObservedObject var chat: ProjectChatClient
    let hostName: String
    var desktop: () -> Void
    @State private var draft = ""
    @State private var dialing = false
    @State private var showModels = false
    @State private var showGit = false
    @State private var chooseFiles = false
    @State private var importing = false
    @State private var dialProject = ""
    @State private var dialTarget = "__new__"
    private var title: String {
        chat.projects.first { $0.id == chat.project }?.name ?? hostName
    }
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Menu {
                    Section("新建项目会话") {
                        ForEach(chat.projects) { p in Button(p.name) { chat.selectProject(p.id) } }
                    }
                    Section("最近会话") {
                        ForEach(chat.rooms) { r in
                            let running = chat.isRoomRunning(roomID: UUID(uuidString: r.id), threadID: nil)
                            Button(running ? "\(r.name) · 运行中" : r.name) {
                                chat.open(room: UUID(uuidString: r.id))
                            }
                        }
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(title).font(.headline)
                        Text(chat.status).font(.caption).foregroundStyle(.secondary)
                    }
                }.menuStyle(.button).buttonStyle(.plain)
                Spacer()
                Button { showGit = true } label: { Image(systemName: "arrow.triangle.branch") }
                    .disabled(!chat.ready || chat.workspaceScope == nil).accessibilityLabel("Git 工作区")
                Button { showModels = true } label: { Image(systemName: "slider.horizontal.3") }.accessibilityLabel("Codex 配置")
                Button(action: desktop) { Image(systemName: "desktopcomputer") }.accessibilityLabel("远程桌面和设备")
                Button {
                    prepareDial()
                } label: { Image(systemName: "phone") }.accessibilityLabel("拨打项目电话").disabled(!chat.ready || chat.projects.isEmpty || chat.callID != nil)
            }.padding()
            Divider()
            if chat.callID != nil {
                HStack { Text(chat.callState); Spacer(); Button("挂断", role: .destructive) { chat.end() } }.padding()
            }
            if let settings = chat.currentRoomSettings, settings.isPlanMode || (settings.goalText?.isEmpty == false) {
                ChatThreadGoalBanner(
                    goalText: settings.goalText ?? "",
                    goalStatus: settings.goalStatus,
                    isPlanMode: settings.isPlanMode,
                    onClearGoal: settings.goalText?.isEmpty == false ? {
                        chat.performSlashAction(.init(command: .goalClear))
                    } : nil,
                    onExitPlan: settings.isPlanMode ? {
                        chat.updateThreadSettings(CodexConfigEdit(collaborationMode: "default", threadScoped: true))
                    } : nil
                )
            }
            ScrollView {
                LazyVStack(spacing: 9) {
                    ChatHistoryHeader(chat: chat)
                    if chat.lines.isEmpty {
                        if chat.projects.isEmpty {
                            Text(chat.ready ? "请在主机上添加 Codex 项目" : chat.status).foregroundStyle(.secondary).padding()
                        } else if chat.room == nil {
                            ForEach(chat.projects) { p in Button(p.name) { chat.selectProject(p.id) }.buttonStyle(.bordered) }
                        }
                    }
                    ForEach(chat.lines) { line in
                        let own = line.role == "user"
                        HStack { if own { Spacer(minLength: 40) }
                            if line.role == "changes" {
                                ChatChangesButton(line: line, chat: chat)
                            } else if line.role == "trace", let trace = line.turnTrace {
                                ChatTurnTraceView(
                                    trace: trace,
                                    manualExpanded: chat.traceManualExpansion[trace.expansionKey],
                                    onToggle: { chat.toggleTraceExpansion(turnID: trace.expansionKey, trace: trace) }
                                )
                            } else {
                            VStack(alignment: .leading) {
                                if let attachment = line.attachment {
                                    Label(attachment.names.joined(separator: "、"), systemImage: "paperclip")
                                        .font(.callout)
                                    if let id = attachment.transferID, let scope = chat.workspaceScope, let open = chat.openChatAttachment {
                                        Button(chat.localSend == nil ? "取回附件" : "在访达中显示") {
                                            Task {
                                                do { try await open(id, scope) }
                                                catch { chat.toast = error.localizedDescription }
                                            }
                                        }.font(.caption).disabled(!chat.ready)
                                    }
                                }
                                if !line.text.isEmpty { Text(line.text).textSelection(.enabled) }
                            }.padding(10)
                                .background(own ? Color.accentColor.opacity(0.17) : Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 15))
                            }
                            if !own { Spacer(minLength: 40) }
                        }.id(line.id.uuidString)
                    }
                    Color.clear.frame(height: 1).id("project-chat-bottom")
                }.padding()
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .modifier(ChatHistoryScroll(chat: chat, bottomAnchor: "project-chat-bottom"))
            Divider()
            ChatApprovalBar(chat: chat)
            ChatQueueStripView(
                items: chat.currentQueuedItems,
                onDeleteItem: { item in
                    chat.performQueueAction(.init(action: .delete, submissionID: item.id))
                },
                onMoveUp: { idx in
                    var ids = chat.currentQueuedItems.map(\.id)
                    guard idx > 0, idx < ids.count else { return }
                    ids.swapAt(idx, idx - 1)
                    chat.performQueueAction(.init(action: .reorder, orderedIDs: ids))
                }
            )
            HStack {
                if chat.sendChatFiles != nil {
                    Button { chooseFiles = true } label: { Image(systemName: "paperclip") }
                        .accessibilityLabel("添加附件").disabled(importing || !chat.ready || chat.workspaceScope == nil)
                }
                TextField("消息", text: $draft, axis: .vertical).textFieldStyle(.roundedBorder).lineLimit(1...5)
                if chat.isCurrentTurnRunning {
                    Button {
                        chat.interruptTurn()
                    } label: {
                        Image(systemName: "stop.circle.fill").font(.title2).foregroundStyle(.red)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("停止当前轮次")
                }
                Button {
                    let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if ["/model", "/effort", "/permissions"].contains(text) { showModels = true }
                    else if text == "/git" || text == "/diff" { showGit = true }
                    else if text == "/call" { prepareDial() }
                    else if text == "/project" { chat.send(ChatPacket(kind: "catalog")); selecting = true }
                    else if text == "/plan" {
                        let next = (chat.currentRoomSettings?.isPlanMode == true) ? "default" : "plan"
                        chat.performSlashAction(.init(command: .plan, argument: next))
                    } else if text.hasPrefix("/goal") {
                        let arg = String(text.dropFirst(5)).trimmingCharacters(in: .whitespacesAndNewlines)
                        chat.performSlashAction(.init(command: arg.isEmpty || arg == "clear" ? .goalClear : .goalSet, argument: arg))
                    } else if text == "/compact" {
                        chat.performSlashAction(.init(command: .compact))
                    } else if text == "/fork" {
                        chat.performSlashAction(.init(command: .fork))
                    } else if text.hasPrefix("/side ") {
                        let q = String(text.dropFirst(6)).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !q.isEmpty { chat.performSlashAction(.init(command: .side, argument: q)) }
                    } else if text.hasPrefix("/review") {
                        let arg = String(text.dropFirst(7)).trimmingCharacters(in: .whitespacesAndNewlines)
                        chat.performSlashAction(.init(command: .review, argument: arg.isEmpty ? nil : arg))
                    }
                    else { chat.post(text) }
                    draft = ""
                } label: { Image(systemName: "arrow.up.circle.fill").font(.title2) }
                .accessibilityLabel("发送").disabled(!chat.ready || chat.room == nil || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || draft.utf8.count > 16000)
            }.padding()
        }
        .sheet(isPresented: $showModels) { CodexModelSettingsView(chat: chat) }
        .sheet(isPresented: $showGit) {
            if let scope = chat.workspaceScope { ChatGitView(chat: chat, scope: scope) }
        }
        .fileImporter(isPresented: $chooseFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            guard let scope = chat.workspaceScope, let send = chat.sendChatFiles, case .success(let urls) = result else { return }
            let caption = draft
            importing = true
            Task {
                defer { importing = false }
                do {
                    try await send(urls, caption, scope)
                    if chat.workspaceScope == scope, draft == caption { draft = "" }
                } catch { chat.toast = error.localizedDescription }
            }
        }
        .confirmationDialog("选择项目", isPresented: $selecting) {
            ForEach(chat.projects) { p in Button(p.name) { chat.selectProject(p.id) } }
        }
        .sheet(isPresented: Binding(get: { chat.historyProject != nil }, set: { if !$0 { chat.historyProject = nil } })) {
            VStack(alignment: .leading, spacing: 14) {
                Text("选择项目会话").font(.headline)
                Button("新建会话") { chat.open(project: chat.historyProject) }.buttonStyle(.borderedProminent)
                ForEach(chat.history) { thread in
                    Button(thread.name) { chat.open(project: chat.historyProject, thread: thread.id) }
                }
                Button("取消") { chat.historyProject = nil }
            }.padding(24).frame(minWidth: 280).presentationDetents([.medium])
        }
        .sheet(isPresented: $dialing) {
            VStack(alignment: .leading, spacing: 18) {
                Text("拨打项目电话").font(.headline)
                Picker("项目", selection: $dialProject) { ForEach(chat.projects) { Text($0.name).tag($0.id) } }
                    .onChange(of: dialProject, initial: true) { _, next in
                        dialTarget = (chat.room != nil && chat.project == next) ? "__current__" : "__new__"
                        if !next.isEmpty { chat.loadDialThreads(next) }
                    }
                Picker("会话上下文", selection: $dialTarget) {
                    if chat.room != nil, chat.project == dialProject {
                        Text("继续当前会话").tag("__current__")
                    }
                    Text("新建 Codex 会话").tag("__new__")
                    ForEach(chat.dialThreads) { thread in
                        Text(thread.name).tag(thread.id)
                    }
                }
                Text(dialDescription).font(.callout).foregroundStyle(.secondary)
                HStack { Button("取消") { dialing = false }; Spacer()
                    Button("拨打") {
                        dialing = false
                        if dialTarget == "__current__", let currentRoom = chat.room, chat.project == dialProject {
                            chat.dial(dialProject, room: currentRoom)
                        } else if dialTarget == "__new__" {
                            chat.dial(dialProject)
                        } else {
                            chat.dial(dialProject, thread: dialTarget)
                        }
                    }.buttonStyle(.borderedProminent).disabled(dialProject.isEmpty || !chat.ready)
                }
            }.padding(24).frame(minWidth: 300).presentationDetents([.height(280)])
        }
        .alert("ForConnect", isPresented: Binding(get: { chat.notice != nil }, set: { if !$0 { chat.notice = nil } })) {
            Button("好") { chat.notice = nil }
        } message: { Text(chat.notice ?? "") }
        .chatToast($chat.toast)
    }
    @State private var selecting = false
    private var dialDescription: String {
        if dialTarget == "__current__" {
            return "将接入当前会话，通话与文字共享同一个 Codex 上下文。"
        }
        if dialTarget == "__new__" {
            return "接通后将为所选项目新建 Codex 会话。"
        }
        return "将接入所选的已有 Codex 会话并延续上下文。"
    }
    private func prepareDial() {
        let projectID = chat.project ?? chat.projects.first?.id ?? ""
        dialProject = projectID
        dialTarget = (chat.room != nil && chat.project == projectID) ? "__current__" : "__new__"
        dialing = true
    }
}

struct ChatToastModifier: ViewModifier {
    @Binding var message: String?

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) {
            if let message {
                Text(message)
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(radius: 4, y: 2)
                    .padding(.top, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .task(id: message) {
                        try? await Task.sleep(nanoseconds: 2_500_000_000)
                        guard !Task.isCancelled else { return }
                        withAnimation { self.message = nil }
                    }
                    .onTapGesture { withAnimation { self.message = nil } }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: message)
    }
}

extension View {
    func chatToast(_ message: Binding<String?>) -> some View {
        modifier(ChatToastModifier(message: message))
    }
}
