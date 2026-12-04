import Foundation
import CryptoKit
import SQLite3

enum VoiceProviderMode: String, Codable, CaseIterable, Equatable, Sendable {
    case codexSubscription
    case thirdPartyRealtime

    var title: String {
        switch self {
        case .codexSubscription: "Codex 订阅语音额度"
        case .thirdPartyRealtime: "第三方语音 API"
        }
    }
}

enum ThirdPartyVoicePreset: String, Codable, CaseIterable, Equatable, Sendable {
    case qwenOmni
    case openAI
    case custom

    var displayName: String {
        switch self {
        case .qwenOmni: "阿里云百炼 Qwen-Omni"
        case .openAI: "OpenAI Realtime"
        case .custom: "自定义兼容端点"
        }
    }

    var defaultEndpointURL: String {
        switch self {
        case .qwenOmni: "wss://dashscope.aliyuncs.com/api-ws/v1/realtime"
        case .openAI: "wss://api.openai.com/v1/realtime"
        case .custom: ""
        }
    }

    var defaultModel: String {
        switch self {
        case .qwenOmni: "qwen-omni-turbo-realtime"
        case .openAI: "gpt-4o-realtime-preview"
        case .custom: ""
        }
    }

    var defaultVoice: String {
        switch self {
        case .qwenOmni: "Chelsie"
        case .openAI: "marin"
        case .custom: "alloy"
        }
    }

    var transcriptionModel: String? {
        switch self {
        case .qwenOmni: "gummy-realtime-v1"
        case .openAI: "gpt-4o-mini-transcribe"
        case .custom: nil
        }
    }
}

struct VoiceConfigSummary: Codable, Equatable, Sendable {
    var mode: VoiceProviderMode = .codexSubscription
    var configured: Bool = true
    var providerName: String = "Codex 订阅语音额度"

    var needsHostSetup: Bool {
        mode == .thirdPartyRealtime && !configured
    }

    var statusTitle: String {
        switch mode {
        case .codexSubscription:
            return configured ? "Codex 订阅语音额度" : "Codex 订阅语音（主机未安装 CLI）"
        case .thirdPartyRealtime:
            let label = providerName.isEmpty ? "第三方语音 API" : providerName
            return configured ? "\(label) · 已就绪" : "\(label) · 待在 Mac 配置"
        }
    }
}

struct VoiceICECandidatePayload: Codable, Equatable, Sendable {
    var sdp: String
    var sdpMLineIndex: Int32
    var sdpMid: String?
}

struct CodexModelOption: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String
    var displayName: String
    var description: String = ""
    var efforts: [String]
    var defaultEffort: String
    var isDefault: Bool = false
    var inputModalities: [String]?

    var supportsImageInput: Bool {
        inputModalities?.contains("image") ?? true
    }

    var shortTitle: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return id }
        if let prefix = trimmed.components(separatedBy: " · ").first, !prefix.isEmpty {
            return prefix
        }
        return trimmed
    }
}

struct CodexAccessConfig: Codable, Equatable, Sendable {
    struct Profile: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let description: String?
        let allowed: Bool
    }
    var selected: String?
    var approval: String?
    var profiles: [Profile]
    var approvals: [String]
    var namedProfiles: Bool

    static let legacyModes = ["read-only", "workspace-write", "danger-full-access"]
    static let standardApprovals = ["on-request", "untrusted", "never"]

    static func title(_ value: String?) -> String {
        switch value {
        case "read-only", ":read-only": "只读"
        case "workspace-write", ":workspace": "工作区读写"
        case "danger-full-access", ":danger-full-access": "完全访问"
        case "on-request": "按需询问"
        case "untrusted": "不受信任的操作需审批"
        case "never": "不请求审批"
        case "granular": "主机自定义审批策略"
        default: value ?? "跟随 Codex 默认配置"
        }
    }
}

struct CodexConfigEdit: Codable, Equatable, Sendable {
    var model: String?
    var effort: String?
    var access: String?
    var approval: String?
    var collaborationMode: String?
    var threadScoped: Bool?
    var expectedVersion: String?
}

struct ChatApproval: Codable, Equatable, Identifiable {
    struct DecisionOption: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var label: String
        var destructive: Bool = false
    }

    struct QuestionItem: Codable, Equatable, Identifiable, Sendable {
        var id: String
        var text: String
        var choices: [String]
    }

    var id = UUID()
    var room: UUID?
    let title: String
    let detail: String
    var decisions: [DecisionOption]? = nil
    var questions: [QuestionItem]? = nil

    init(
        id: UUID = UUID(),
        room: UUID? = nil,
        title: String,
        detail: String,
        decisions: [DecisionOption]? = nil,
        questions: [QuestionItem]? = nil
    ) {
        self.id = id
        self.room = room
        self.title = title
        self.detail = detail
        self.decisions = decisions
        self.questions = questions
    }
}

struct CodexModelConfigSummary: Codable, Equatable, Sendable {
    var selectedModel: String? = nil
    var selectedEffort: String? = nil
    var availableModels: [CodexModelOption] = []
    var access: CodexAccessConfig?
    var version: String?

    var effectiveModelOption: CodexModelOption? {
        if let selectedModel, !selectedModel.isEmpty {
            return availableModels.first { $0.id == selectedModel }
        }
        return availableModels.first(where: \.isDefault) ?? availableModels.first
    }

    var effectiveModelID: String? {
        if let selectedModel, !selectedModel.isEmpty { return selectedModel }
        return effectiveModelOption?.id
    }

    var effectiveEffort: String? {
        if let selectedEffort, !selectedEffort.isEmpty {
            if let option = effectiveModelOption, !option.efforts.isEmpty,
               !option.efforts.contains(where: { $0.caseInsensitiveCompare(selectedEffort) == .orderedSame }) {
                return option.defaultEffort.isEmpty ? option.efforts.first : option.defaultEffort
            }
            return selectedEffort
        }
        if let option = effectiveModelOption {
            return option.defaultEffort.isEmpty ? option.efforts.first : option.defaultEffort
        }
        return nil
    }

    var compactTitle: String {
        guard let modelID = effectiveModelID, !modelID.isEmpty else {
            return "主机默认模型"
        }
        let name = effectiveModelOption?.shortTitle ?? modelID
        if let effort = effectiveEffort, !effort.isEmpty {
            return "\(name) · \(Self.shortEffortLabel(effort))"
        }
        return name
    }

    var statusTitle: String {
        guard let modelID = effectiveModelID, !modelID.isEmpty else {
            return "跟随 Mac Codex 默认配置"
        }
        let name = effectiveModelOption?.shortTitle ?? modelID
        if let effort = effectiveEffort, !effort.isEmpty {
            return "\(name)（\(Self.effortLabel(effort))）"
        }
        return name
    }

    static func shortEffortLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "none": return "关闭"
        case "min", "minimal": return "极低"
        case "low": return "低"
        case "medium": return "中"
        case "high": return "高"
        case "xhigh": return "超高"
        case "max": return "最大"
        case "ultra": return "极高"
        default: return raw
        }
    }

    static func effortLabel(_ raw: String) -> String {
        switch raw.lowercased() {
        case "none": return "无 · None"
        case "min", "minimal": return "极低 · Minimal"
        case "low": return "低 · Low"
        case "medium": return "中 · Medium"
        case "high": return "高 · High"
        case "xhigh": return "超高 · XHigh"
        case "max": return "最大 · Max"
        case "ultra": return "极高 · Ultra"
        default: return raw
        }
    }
}

struct CatalogSessionSummary: Codable, Identifiable, Hashable, Sendable {
    var id: String { threadID }
    var threadID: String
    var title: String
    var updatedAtMs: Int64
    var preview: String = ""
    var isRunning: Bool = false

    init(
        threadID: String,
        title: String,
        updatedAtMs: Int64,
        preview: String = "",
        isRunning: Bool = false
    ) {
        self.threadID = threadID
        self.title = title
        self.updatedAtMs = updatedAtMs
        self.preview = preview
        self.isRunning = isRunning
    }

    private enum CodingKeys: String, CodingKey {
        case threadID, title, updatedAtMs, preview, isRunning
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        threadID = try c.decode(String.self, forKey: .threadID)
        title = try c.decode(String.self, forKey: .title)
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        preview = try c.decodeIfPresent(String.self, forKey: .preview) ?? ""
        isRunning = try c.decodeIfPresent(Bool.self, forKey: .isRunning) ?? false
    }

    var activityDate: Date {
        updatedAtMs > 0 ? Date(timeIntervalSince1970: Double(updatedAtMs) / 1000) : .distantPast
    }
}

struct CatalogProjectNode: Codable, Identifiable, Hashable, Sendable {
    var id: String { projectID }
    var projectID: String
    var name: String
    var sessions: [CatalogSessionSummary]
}

enum MessageOrigin: String, Codable, Equatable, Sendable {
    case client
    case host
    case localOnly
}

struct CachedChatRoom: Codable, Equatable {
    var id: UUID
    var project: String?
    var title: String
    var thread: String?
    var lines: [ChatLine]
    var draft = ""
    var scrollID: String?
    var updatedAt = Date()
    var lastSyncedTurnID: String? = nil
    var lastSyncedTimestampMs: Int64? = nil
    var remoteUpdatedAtMs: Int64? = nil
    var historyCursor: ChatHistoryCursor?
    var historyBoundaryID: UUID?
    var latestPageID: UUID?
    // Computed by the local page query, never written into room metadata.
    var hasOlderLocalLines = false
    var clientInitiatedTurnIDs: Set<String> = []

    var codexThreadID: String? {
        get { thread }
        set { thread = newValue }
    }

    init(
        id: UUID,
        project: String?,
        title: String,
        thread: String?,
        lines: [ChatLine],
        draft: String = "",
        scrollID: String? = nil,
        updatedAt: Date = Date(),
        lastSyncedTurnID: String? = nil,
        lastSyncedTimestampMs: Int64? = nil,
        remoteUpdatedAtMs: Int64? = nil,
        clientInitiatedTurnIDs: Set<String> = []
    ) {
        self.id = id
        self.project = project
        self.title = title
        self.thread = thread
        self.lines = lines
        self.draft = draft
        self.scrollID = scrollID
        self.updatedAt = updatedAt
        self.lastSyncedTurnID = lastSyncedTurnID
        self.lastSyncedTimestampMs = lastSyncedTimestampMs
        self.remoteUpdatedAtMs = remoteUpdatedAtMs
        self.clientInitiatedTurnIDs = clientInitiatedTurnIDs
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, title, thread, lines, draft, scrollID, updatedAt
        case lastSyncedTurnID, lastSyncedTimestampMs, remoteUpdatedAtMs, clientInitiatedTurnIDs
        case historyCursor, historyBoundaryID, latestPageID
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        title = try c.decode(String.self, forKey: .title)
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
        lines = try c.decodeIfPresent([ChatLine].self, forKey: .lines) ?? []
        draft = try c.decodeIfPresent(String.self, forKey: .draft) ?? ""
        scrollID = try c.decodeIfPresent(String.self, forKey: .scrollID)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        lastSyncedTurnID = try c.decodeIfPresent(String.self, forKey: .lastSyncedTurnID)
        lastSyncedTimestampMs = try c.decodeIfPresent(Int64.self, forKey: .lastSyncedTimestampMs)
        remoteUpdatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .remoteUpdatedAtMs)
        historyCursor = try c.decodeIfPresent(ChatHistoryCursor.self, forKey: .historyCursor)
        historyBoundaryID = try c.decodeIfPresent(UUID.self, forKey: .historyBoundaryID)
        latestPageID = try c.decodeIfPresent(UUID.self, forKey: .latestPageID)
        clientInitiatedTurnIDs = try c.decodeIfPresent(Set<String>.self, forKey: .clientInitiatedTurnIDs) ?? []
    }
}

struct CachedRoomSummary: Codable, Identifiable, Equatable {
    var id: UUID
    var project: String?
    var title: String
    var thread: String?
    var updatedAt: Date
    var lastText: String? = nil
    var lastRole: String? = nil
    var lastDelivery: ChatDeliveryState? = nil
    var draftPreview: String? = nil
    var remoteUpdatedAtMs: Int64? = nil

    init(
        id: UUID,
        project: String?,
        title: String,
        thread: String?,
        updatedAt: Date,
        lastText: String? = nil,
        lastRole: String? = nil,
        lastDelivery: ChatDeliveryState? = nil,
        draftPreview: String? = nil,
        remoteUpdatedAtMs: Int64? = nil
    ) {
        self.id = id
        self.project = project
        self.title = title
        self.thread = thread
        self.updatedAt = updatedAt
        self.lastText = lastText
        self.lastRole = lastRole
        self.lastDelivery = lastDelivery
        self.draftPreview = draftPreview
        self.remoteUpdatedAtMs = remoteUpdatedAtMs
    }

    private enum CodingKeys: String, CodingKey {
        case id, project, title, thread, updatedAt, lastText, lastRole, lastDelivery, draftPreview, remoteUpdatedAtMs
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        project = try c.decodeIfPresent(String.self, forKey: .project)
        title = try c.decode(String.self, forKey: .title)
        thread = try c.decodeIfPresent(String.self, forKey: .thread)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
        lastText = try c.decodeIfPresent(String.self, forKey: .lastText)
        lastRole = try c.decodeIfPresent(String.self, forKey: .lastRole)
        lastDelivery = try c.decodeIfPresent(ChatDeliveryState.self, forKey: .lastDelivery)
        draftPreview = try c.decodeIfPresent(String.self, forKey: .draftPreview)
        remoteUpdatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .remoteUpdatedAtMs)
    }
}

struct CachedChatHost: Codable, Equatable {
    var projects: [ChatChoice] = []
    var catalogNodes: [CatalogProjectNode] = []
    var rooms: [CachedRoomSummary] = []
    var selected: UUID?
    var hasCompletedInitialSync: Bool = false
    var hasSavedSyncSelection = false
    var syncedProjectIDs: Set<String> = []
    var excludedThreadIDs: Set<String> = []
    var pinnedProjectIDs: Set<String> = []
    var pinnedRoomIDs: Set<UUID> = []
    var collapsedProjectIDs: Set<String> = []
    var allProjectsCollapsed: Bool = false
    var voiceConfig: VoiceConfigSummary = VoiceConfigSummary()
    var modelConfig: CodexModelConfigSummary = CodexModelConfigSummary()

    init(
        projects: [ChatChoice] = [],
        catalogNodes: [CatalogProjectNode] = [],
        rooms: [CachedRoomSummary] = [],
        selected: UUID? = nil,
        hasCompletedInitialSync: Bool = false,
        syncedProjectIDs: Set<String> = [],
        excludedThreadIDs: Set<String> = [],
        collapsedProjectIDs: Set<String> = [],
        allProjectsCollapsed: Bool = false,
        voiceConfig: VoiceConfigSummary = VoiceConfigSummary(),
        modelConfig: CodexModelConfigSummary = CodexModelConfigSummary()
    ) {
        self.projects = projects
        self.catalogNodes = catalogNodes
        self.rooms = rooms
        self.selected = selected
        self.hasCompletedInitialSync = hasCompletedInitialSync
        self.syncedProjectIDs = syncedProjectIDs
        self.excludedThreadIDs = excludedThreadIDs
        self.collapsedProjectIDs = collapsedProjectIDs
        self.allProjectsCollapsed = allProjectsCollapsed
        self.voiceConfig = voiceConfig
        self.modelConfig = modelConfig
    }

    private enum CodingKeys: String, CodingKey {
        case projects, catalogNodes, rooms, selected
        case hasCompletedInitialSync, hasSavedSyncSelection, syncedProjectIDs, excludedThreadIDs
        case pinnedProjectIDs, pinnedRoomIDs, collapsedProjectIDs, allProjectsCollapsed, voiceConfig, modelConfig
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        projects = try c.decodeIfPresent([ChatChoice].self, forKey: .projects) ?? []
        catalogNodes = try c.decodeIfPresent([CatalogProjectNode].self, forKey: .catalogNodes) ?? []
        rooms = try c.decodeIfPresent([CachedRoomSummary].self, forKey: .rooms) ?? []
        selected = try c.decodeIfPresent(UUID.self, forKey: .selected)
        let completed = try c.decodeIfPresent(Bool.self, forKey: .hasCompletedInitialSync) ?? false
        let saved = try c.decodeIfPresent(Bool.self, forKey: .hasSavedSyncSelection)
        hasSavedSyncSelection = saved ?? completed
        hasCompletedInitialSync = saved != nil && completed
        syncedProjectIDs = try c.decodeIfPresent(Set<String>.self, forKey: .syncedProjectIDs) ?? []
        excludedThreadIDs = try c.decodeIfPresent(Set<String>.self, forKey: .excludedThreadIDs) ?? []
        pinnedProjectIDs = try c.decodeIfPresent(Set<String>.self, forKey: .pinnedProjectIDs) ?? []
        pinnedRoomIDs = try c.decodeIfPresent(Set<UUID>.self, forKey: .pinnedRoomIDs) ?? []
        collapsedProjectIDs = try c.decodeIfPresent(Set<String>.self, forKey: .collapsedProjectIDs) ?? []
        allProjectsCollapsed = try c.decodeIfPresent(Bool.self, forKey: .allProjectsCollapsed) ?? false
        voiceConfig = try c.decodeIfPresent(VoiceConfigSummary.self, forKey: .voiceConfig) ?? VoiceConfigSummary()
        modelConfig = try c.decodeIfPresent(CodexModelConfigSummary.self, forKey: .modelConfig) ?? CodexModelConfigSummary()
    }
}

final class ChatHistoryStore: Sendable {
    private let directory: URL
    private let attachmentsRoot: URL

    init(
        directory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("org.forconnect.app/ClientChats"),
        attachmentsRoot: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("org.forconnect.app/ClientAttachments")
    ) {
        self.directory = directory
        self.attachmentsRoot = attachmentsRoot
    }

    private func folder(_ host: String) -> URL {
        let name = SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(name, isDirectory: true)
    }

    private func attachmentFolder(_ host: String) -> URL {
        let name = SHA256.hash(data: Data(host.utf8)).map { String(format: "%02x", $0) }.joined()
        return attachmentsRoot.appendingPathComponent(name, isDirectory: true)
    }

    func saveAttachmentCopy(from source: URL, host: String) throws -> String {
        let targetDir = attachmentFolder(host)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let ext = source.pathExtension
        let storedName = UUID().uuidString + (ext.isEmpty ? "" : "." + ext)
        let dest = targetDir.appendingPathComponent(storedName)
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        try FileManager.default.copyItem(at: source, to: dest)
        return storedName
    }

    func attachmentURL(named relativeName: String, host: String) -> URL {
        attachmentFolder(host).appendingPathComponent(relativeName)
    }

    func host(_ host: String) throws -> CachedChatHost? {
        try read(folder(host).appendingPathComponent("index.json"))
    }

    func room(_ room: UUID, host: String) throws -> CachedChatRoom? {
        let base = folder(host).appendingPathComponent(room.uuidString)
        let database = base.appendingPathExtension("sqlite")
        let legacy = base.appendingPathExtension("json")
        if FileManager.default.fileExists(atPath: database.path),
           let cached = try RoomDatabase(database).readRoom() { return cached }
        guard let old: CachedChatRoom = try read(legacy) else { return nil }
        let db = try RoomDatabase(database, writable: true)
        try db.save(old, previous: nil)
        // The transaction contains every legacy line before retiring the old file.
        try? FileManager.default.removeItem(at: legacy)
        return try db.readRoom()
    }

    func containsLine(_ id: UUID, room: UUID, host: String) throws -> Bool {
        let file = folder(host).appendingPathComponent(room.uuidString + ".sqlite")
        return try RoomDatabase(file).containsLine(id)
    }

    func olderLines(in room: UUID, host: String, before line: UUID) throws -> (lines: [ChatLine], hasMore: Bool) {
        let file = folder(host).appendingPathComponent(room.uuidString + ".sqlite")
        return try RoomDatabase(file).page(before: line)
    }

    func save(_ value: CachedChatHost, host: String) throws {
        try write(value, to: folder(host).appendingPathComponent("index.json"))
    }

    func save(_ value: CachedChatRoom, host: String, previous: CachedChatRoom? = nil, prepending: Bool = false) throws {
        let dir = folder(host)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try RoomDatabase(dir.appendingPathComponent(value.id.uuidString + ".sqlite"), writable: true).save(value, previous: previous, prepending: prepending)
    }

    func removeRoom(_ room: UUID, host: String) throws {
        for ext in ["json", "sqlite"] {
            let file = folder(host).appendingPathComponent(room.uuidString + "." + ext)
            if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
        }
    }

    func removeHost(_ host: String) throws {
        let url = folder(host)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
        let att = attachmentFolder(host)
        if FileManager.default.fileExists(atPath: att.path) {
            try? FileManager.default.removeItem(at: att)
        }
    }

    private func read<Value: Decodable>(_ url: URL) throws -> Value? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(Value.self, from: Data(contentsOf: url))
    }

    private func write<Value: Encodable>(_ value: Value, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// One transaction updates the metadata and changed rows together. Unloaded
/// history stays on disk and is addressed by the oldest displayed row.
private final class RoomDatabase {
    private let db: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(_ file: URL, writable: Bool = false) throws {
        let isNew = !FileManager.default.fileExists(atPath: file.path)
        let flags = writable ? SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE : SQLITE_OPEN_READONLY
        var connection: OpaquePointer?
        guard sqlite3_open_v2(file.path, &connection, flags, nil) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw CocoaError(.fileReadUnknown)
        }
        db = connection
        sqlite3_busy_timeout(db, 1000)
        guard writable else { return }
        if isNew { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path) }
        try execute("""
            CREATE TABLE IF NOT EXISTS room (id INTEGER PRIMARY KEY, metadata BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS line (seq INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, date REAL NOT NULL, body BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS timeline ON line(date,seq);
            """)
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw CocoaError(.fileReadUnknown) }
        defer { sqlite3_finalize(stmt) }
        return try body(stmt)
    }

    private func bind<T: Encodable>(_ value: T, to stmt: OpaquePointer, at index: Int32) throws {
        let data = try JSONEncoder().encode(value)
        let result = data.withUnsafeBytes { sqlite3_bind_blob(stmt, index, $0.baseAddress, Int32($0.count), transient) }
        guard result == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }

    private func row<T: Decodable>(_ stmt: OpaquePointer) throws -> T {
        guard let bytes = sqlite3_column_blob(stmt, 0) else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(T.self, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 0))))
    }

    func readRoom() throws -> CachedChatRoom? {
        try statement("SELECT metadata FROM room WHERE id=1") { stmt in
            let status = sqlite3_step(stmt)
            if status == SQLITE_DONE { return nil }
            guard status == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            var cached: CachedChatRoom = try row(stmt)
            (cached.lines, cached.hasOlderLocalLines) = try page(before: nil)
            return cached
        }
    }

    func containsLine(_ id: UUID) throws -> Bool {
        try statement("SELECT 1 FROM line WHERE id=?") { stmt in
            sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient)
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw CocoaError(.fileReadUnknown)
            }
        }
    }

    func page(before id: UUID?) throws -> (lines: [ChatLine], hasMore: Bool) {
        let boundary = id == nil ? "" : "WHERE (date,seq) < (SELECT date,seq FROM line WHERE id=?)"
        return try statement("SELECT body FROM line " + boundary + " ORDER BY date DESC,seq DESC LIMIT \(ChatHistoryCursor.pageSize + 1)") { stmt in
            if let id { sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient) }
            var lines: [ChatLine] = []
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW:
                    if lines.count == ChatHistoryCursor.pageSize { return (lines.reversed(), true) }
                    lines.append(try row(stmt))
                case SQLITE_DONE: return (lines.reversed(), false)
                default: throw CocoaError(.fileReadUnknown)
                }
            }
        }
    }

    func save(_ room: CachedChatRoom, previous: CachedChatRoom?, prepending: Bool = false) throws {
        var metadata = room
        metadata.lines = []
        try execute("BEGIN IMMEDIATE")
        do {
            try statement("INSERT OR REPLACE INTO room VALUES(1,?)") { stmt in
                try bind(metadata, to: stmt, at: 1)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
            if room.lines != previous?.lines {
                try writeLines(room.lines, previous: previous?.lines ?? [], prepending: prepending)
            }
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func writeLines(_ lines: [ChatLine], previous: [ChatLine], prepending: Bool) throws {
        let prior = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, last in last })
        let removed = Set(prior.keys).subtracting(lines.map(\.id))
        try statement("DELETE FROM line WHERE id=?") { stmt in
            for id in removed {
                sqlite3_bind_text(stmt, 1, id.uuidString, -1, transient)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                sqlite3_reset(stmt)
            }
        }
        // Earlier pages can share a timestamp with the first visible row. Keep
        // that ordering in the on-disk index as well as the in-memory timeline.
        var nextSequence: Int64? = try prepending ? statement("SELECT COALESCE(MIN(seq),0) FROM line") { stmt in
            guard sqlite3_step(stmt) == SQLITE_ROW else { throw CocoaError(.fileReadUnknown) }
            return sqlite3_column_int64(stmt, 0) - Int64(lines.count)
        } : nil
        try statement("INSERT INTO line(id,date,body,seq) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET date=excluded.date,body=excluded.body") { stmt in
            for line in lines where prior[line.id] != line {
                sqlite3_bind_text(stmt, 1, line.id.uuidString, -1, transient)
                sqlite3_bind_double(stmt, 2, line.date.timeIntervalSinceReferenceDate)
                try bind(line, to: stmt, at: 3)
                if let seq = nextSequence {
                    sqlite3_bind_int64(stmt, 4, seq)
                    nextSequence = seq + 1
                }
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
                sqlite3_reset(stmt)
            }
        }
    }
}
