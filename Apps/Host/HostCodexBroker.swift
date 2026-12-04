import Foundation
import OSLog

struct RPCValue: @unchecked Sendable {
    let value: Any
}

struct RPCObject: @unchecked Sendable {
    let value: [String: Any]
}

protocol CodexRPCTransport: AnyObject, Sendable {
    var isAlive: Bool { get }
    var onNotification: (@Sendable (_ method: String, _ params: RPCObject) -> Void)? { get set }
    var onServerRequest: (@Sendable (_ rawID: RPCValue, _ method: String, _ params: RPCObject) -> Void)? { get set }
    var onClose: (@Sendable () -> Void)? { get set }
    func call(method: String, params: [String: Any]) async throws -> [String: Any]
    func respond(rawID: RPCValue, result: [String: Any])
    func close()
}

/// Persistent line-delimited JSON-RPC 2.0 connection to a single `codex app-server`
/// (or shared `app-server-control.sock` proxy when available).
final class CodexRPCConnection: CodexRPCTransport, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let stateLock = NSLock()
    private let writeLock = NSLock()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<RPCObject, Error>] = [:]
    private var closed = false

    var onNotification: (@Sendable (_ method: String, _ params: RPCObject) -> Void)?
    var onServerRequest: (@Sendable (_ rawID: RPCValue, _ method: String, _ params: RPCObject) -> Void)?
    var onClose: (@Sendable () -> Void)?

    init(cli: String, helper: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        guard FileManager.default.isExecutableFile(atPath: cli) else { throw StudioLaunchError.missingCLI }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw StudioLaunchError.helper }

        process.executableURL = helper
        let controlSocket = StudioCodexCatalog.defaultHome
            .appendingPathComponent("app-server-control", isDirectory: true)
            .appendingPathComponent("app-server-control.sock")

        var arguments = ["--im-exec", cli, "app-server"]
        if FileManager.default.fileExists(atPath: controlSocket.path) {
            arguments += ["proxy", "--sock", controlSocket.path]
        } else {
            let features = StudioCLI.supportedFeatures(for: cli, helper: helper)
            for feature in ["default_mode_request_user_input", "respect_system_proxy"] where features.contains(feature) {
                arguments += ["--enable", feature]
            }
            arguments += ["--listen", "stdio://"]
        }
        process.arguments = arguments
        process.currentDirectoryURL = homeDirectory
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice

        var env = ProcessInfo.processInfo.environment
        let defaultPath = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        if let existingPath = env["PATH"], !existingPath.isEmpty {
            if !existingPath.contains("/opt/homebrew/bin") {
                env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + existingPath
            }
        } else {
            env["PATH"] = defaultPath
        }
        env["PATH"] = URL(fileURLWithPath: cli).deletingLastPathComponent().path + ":" + (env["PATH"] ?? defaultPath)
        process.environment = env

        do {
            try process.run()
        } catch {
            throw StudioLaunchError.launch
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        startReadLoop()
    }

    deinit {
        close()
    }

    var isAlive: Bool {
        stateLock.withLock { !closed } && process.isRunning
    }

    func initialize() async throws {
        _ = try await call(
            method: "initialize",
            params: [
                "clientInfo": [
                    "name": "forconnect_host",
                    "title": "ForConnect Host",
                    "version": "2.0"
                ],
                "capabilities": ["experimentalApi": true]
            ]
        )
        notify(method: "initialized", params: nil)
    }

    func call(method: String, params: [String: Any]) async throws -> [String: Any] {
        let requestID: Int = try stateLock.withLock {
            guard !closed else {
                throw StudioCLIError(code: -1, message: "Codex 常驻连接已关闭")
            }
            let id = nextID
            nextID += 1
            return id
        }

        let object: RPCObject = try await withCheckedThrowingContinuation { continuation in
            let alreadyClosed: Bool = stateLock.withLock {
                if closed { return true }
                pending[requestID] = continuation
                return false
            }
            if alreadyClosed {
                continuation.resume(throwing: StudioCLIError(code: -1, message: "Codex 常驻连接已关闭"))
                return
            }
            do {
                try writeFrame(["id": requestID, "method": method, "params": params])
            } catch {
                let removed = stateLock.withLock { pending.removeValue(forKey: requestID) }
                removed?.resume(throwing: error)
            }
        }
        return object.value
    }

    func notify(method: String, params: [String: Any]?) {
        var frame: [String: Any] = ["method": method]
        if let params { frame["params"] = params }
        try? writeFrame(frame)
    }

    func respond(rawID: RPCValue, result: [String: Any]) {
        try? writeFrame(["id": rawID.value, "result": result])
    }

    func close() {
        let dropped: [CheckedContinuation<RPCObject, Error>] = stateLock.withLock {
            if closed { return [] }
            closed = true
            let list = Array(pending.values)
            pending.removeAll()
            return list
        }
        for continuation in dropped {
            continuation.resume(throwing: StudioCLIError(code: -1, message: "Codex 常驻连接已断开"))
        }
        try? input.fileHandleForWriting.close()
        try? output.fileHandleForReading.close()
        if process.isRunning {
            process.terminate()
        }
    }

    private func writeFrame(_ object: [String: Any]) throws {
        var data = try JSONSerialization.data(withJSONObject: object)
        data.append(0x0A)
        try writeLock.withLock {
            try input.fileHandleForWriting.write(contentsOf: data)
        }
    }

    private func startReadLoop() {
        let handle = output.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 0x0A) {
                    let lineData = buffer[..<newline]
                    buffer.removeSubrange(...newline)
                    guard !lineData.isEmpty else { continue }
                    self?.dispatchLine(Data(lineData))
                }
            }
            if !buffer.isEmpty {
                self?.dispatchLine(buffer)
            }
            self?.handleDisconnect()
        }
    }

    private func dispatchLine(_ data: Data) {
        guard let raw = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
        let method = raw["method"] as? String
        let rawID = raw["id"]

        if let method, let rawID, !(rawID is NSNull) {
            let params = raw["params"] as? [String: Any] ?? [:]
            onServerRequest?(RPCValue(value: rawID), method, RPCObject(value: params))
            return
        }

        if let method {
            let params = raw["params"] as? [String: Any] ?? [:]
            onNotification?(method, RPCObject(value: params))
            return
        }

        if let rawID, let intID = (rawID as? Int) ?? (rawID as? NSNumber)?.intValue {
            let continuation = stateLock.withLock { pending.removeValue(forKey: intID) }
            guard let continuation else { return }
            if let error = raw["error"] as? [String: Any] {
                let code = (error["code"] as? Int) ?? (error["code"] as? NSNumber)?.intValue ?? -1
                let message = (error["message"] as? String) ?? "Codex RPC 调用失败"
                continuation.resume(throwing: StudioCLIError(code: code, message: message))
            } else {
                let result = raw["result"] as? [String: Any] ?? [:]
                continuation.resume(returning: RPCObject(value: result))
            }
        }
    }

    private func handleDisconnect() {
        let shouldNotify: Bool
        let dropped: [CheckedContinuation<RPCObject, Error>]
        (shouldNotify, dropped) = stateLock.withLock {
            if closed { return (false, []) }
            closed = true
            let list = Array(pending.values)
            pending.removeAll()
            return (true, list)
        }
        for continuation in dropped {
            continuation.resume(throwing: StudioCLIError(code: -1, message: "Codex 常驻连接已断开"))
        }
        if shouldNotify {
            onClose?()
        }
    }
}

/// Tails an externally locked Codex thread's `rollout-*.jsonl` via DispatchSource
/// to deliver near-real-time (<50ms) item updates when desktop Codex owns the writer lock.
final class RolloutTailWatcher: @unchecked Sendable {
    enum Event: Sendable {
        case taskStarted(turnID: String)
        case itemStarted(turnID: String, item: RPCObject, startedAtMs: Int64?)
        case itemCompleted(turnID: String, item: RPCObject, startedAtMs: Int64?, completedAtMs: Int64?)
        case taskComplete(turnID: String, status: String)
        case settingsApplied(settings: RPCObject)
    }

    let threadID: String
    private let path: String
    private let queue = DispatchQueue(label: "org.forconnect.rollout-tail", qos: .userInitiated)
    private var fd: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var offset: UInt64 = 0
    private var lineBuffer = Data()
    private var stopped = false
    private var currentTurnID: String?
    private var completedItemIDs: Set<String> = []
    private let onEvent: @Sendable (Event) -> Void
    private static let initialReplayTailBytes: UInt64 = 512 * 1024

    convenience init?(threadID: String, onEvent: @escaping @Sendable (Event) -> Void) {
        guard let path = StudioCodexCatalog().rolloutPath(for: threadID) else { return nil }
        self.init(threadID: threadID, filePath: path, onEvent: onEvent)
    }

    init(threadID: String, filePath: String, onEvent: @escaping @Sendable (Event) -> Void) {
        self.threadID = threadID
        self.path = filePath
        self.onEvent = onEvent
    }

    deinit {
        stop()
    }

    func start() {
        queue.async { [weak self] in
            self?.openAndWatch()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self, !self.stopped else { return }
            self.stopped = true
            self.source?.cancel()
            self.source = nil
            if self.fd >= 0 {
                close(self.fd)
                self.fd = -1
            }
        }
    }

    private func openAndWatch() {
        guard !stopped else { return }
        let opened = open(path, O_RDONLY)
        guard opened >= 0 else { return }
        fd = opened
        replayInProgressTurnFromTail()
        let watcher = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: opened,
            eventMask: [.write, .extend, .rename],
            queue: queue
        )
        watcher.setEventHandler { [weak self] in
            self?.readAppendedBytes()
        }
        watcher.setCancelHandler { [weak self] in
            guard let self else { return }
            if self.fd >= 0 {
                close(self.fd)
                self.fd = -1
            }
        }
        source = watcher
        watcher.resume()
        readAppendedBytes()
    }

    private func replayInProgressTurnFromTail() {
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            offset = fileSize
            guard fileSize > 0 else { return }
            let startOffset = fileSize > Self.initialReplayTailBytes ? (fileSize - Self.initialReplayTailBytes) : 0
            try handle.seek(toOffset: startOffset)
            let tailData = try handle.readToEnd() ?? Data()
            guard !tailData.isEmpty else { return }
            var lines = tailData.split(separator: 0x0A, omittingEmptySubsequences: true).map { Data($0) }
            if startOffset > 0 && !lines.isEmpty {
                lines.removeFirst()
            }
            var openTurnID: String?
            var openTurnStartIndex: Int?
            var lastSettingsIndex: Int?
            for (idx, lineData) in lines.enumerated() {
                guard let root = (try? JSONSerialization.jsonObject(with: lineData)) as? [String: Any],
                      let rootType = root["type"] as? String,
                      let payload = root["payload"] as? [String: Any] else { continue }
                if rootType == "turn_context" {
                    lastSettingsIndex = idx
                    if let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String), !turnID.isEmpty, openTurnID == nil {
                        openTurnID = turnID
                        openTurnStartIndex = idx
                    }
                    continue
                }
                guard rootType == "event_msg",
                      let payloadType = (payload["type"] as? String)?.lowercased() else { continue }
                switch payloadType {
                case "task_started":
                    let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? ""
                    if !turnID.isEmpty {
                        openTurnID = turnID
                        openTurnStartIndex = idx
                    }
                case "task_complete", "task_completed", "turn_aborted", "turn_failed":
                    let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? ""
                    if openTurnID == nil || turnID.isEmpty || openTurnID == turnID {
                        openTurnID = nil
                        openTurnStartIndex = nil
                    }
                case "thread_settings_applied":
                    lastSettingsIndex = idx
                default:
                    break
                }
            }
            if let openTurnStartIndex {
                if let lastSettingsIndex, lastSettingsIndex < openTurnStartIndex {
                    parseLine(lines[lastSettingsIndex])
                }
                for idx in openTurnStartIndex..<lines.count {
                    parseLine(lines[idx])
                }
            } else if let lastSettingsIndex {
                parseLine(lines[lastSettingsIndex])
            }
        } catch {
            return
        }
    }

    private func readAppendedBytes() {
        guard !stopped else { return }
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        do {
            let fileSize = try handle.seekToEnd()
            if fileSize < offset {
                offset = 0
                lineBuffer.removeAll()
            }
            guard fileSize > offset else { return }
            try handle.seek(toOffset: offset)
            let chunk = try handle.readToEnd() ?? Data()
            guard !chunk.isEmpty else { return }
            offset += UInt64(chunk.count)
            lineBuffer.append(chunk)
            while let newline = lineBuffer.firstIndex(of: 0x0A) {
                let lineData = Data(lineBuffer[..<newline])
                lineBuffer.removeSubrange(...newline)
                if !lineData.isEmpty {
                    parseLine(lineData)
                }
            }
        } catch {
            return
        }
    }

    private func parseLine(_ data: Data) {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rootType = root["type"] as? String,
              let payload = root["payload"] as? [String: Any] else {
            return
        }
        switch rootType {
        case "event_msg":
            guard let payloadType = (payload["type"] as? String)?.lowercased() else { return }
            switch payloadType {
            case "task_started":
                let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? ""
                if !turnID.isEmpty {
                    currentTurnID = turnID
                    completedItemIDs.removeAll()
                    onEvent(.taskStarted(turnID: turnID))
                }
            case "item_completed":
                let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? currentTurnID ?? ""
                if !turnID.isEmpty, let item = payload["item"] as? [String: Any] {
                    if let completedID = (item["id"] as? String) ?? (item["call_id"] as? String), !completedID.isEmpty {
                        completedItemIDs.insert(completedID)
                    }
                    let started = Self.parseInt64(payload["started_at_ms"] ?? payload["startedAtMs"])
                    let completed = Self.parseInt64(payload["completed_at_ms"] ?? payload["completedAtMs"])
                    onEvent(.itemCompleted(turnID: turnID, item: RPCObject(value: item), startedAtMs: started, completedAtMs: completed))
                }
            case "task_complete", "task_completed", "turn_aborted", "turn_failed":
                let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? currentTurnID ?? ""
                if currentTurnID == turnID || turnID.isEmpty {
                    currentTurnID = nil
                }
                completedItemIDs.removeAll()
                let status: String
                if payloadType == "turn_aborted" { status = "interrupted" }
                else if payloadType == "turn_failed" { status = "failed" }
                else { status = (payload["status"] as? String) ?? "completed" }
                if !turnID.isEmpty {
                    onEvent(.taskComplete(turnID: turnID, status: status))
                }
            case "thread_settings_applied":
                if let settings = (payload["thread_settings"] as? [String: Any]) ?? (payload["threadSettings"] as? [String: Any]) {
                    onEvent(.settingsApplied(settings: RPCObject(value: settings)))
                }
            default:
                break
            }

        case "turn_context":
            let turnID = (payload["turn_id"] as? String) ?? (payload["turnId"] as? String) ?? ""
            if !turnID.isEmpty {
                currentTurnID = turnID
            }
            onEvent(.settingsApplied(settings: RPCObject(value: payload)))

        case "response_item":
            parseResponseItem(payload: payload, timestampRaw: root["timestamp"] as? String)

        default:
            break
        }
    }

    private func parseResponseItem(payload: [String: Any], timestampRaw: String?) {
        let meta = payload["internal_chat_message_metadata_passthrough"] as? [String: Any]
        let turnID = (meta?["turn_id"] as? String)
            ?? (payload["turn_id"] as? String)
            ?? (payload["turnId"] as? String)
            ?? currentTurnID
            ?? ""
        guard !turnID.isEmpty else { return }
        guard let payloadType = (payload["type"] as? String)?.lowercased() else { return }
        let startedMs = Self.parseTimestampMs(timestampRaw)
        let callID = (payload["call_id"] as? String) ?? (payload["id"] as? String) ?? UUID().uuidString
        if completedItemIDs.contains(callID) { return }

        switch payloadType {
        case "function_call":
            let name = (payload["name"] as? String) ?? ""
            guard !name.isEmpty else { return }
            let argsDict = Self.parseArgumentsObject(payload["arguments"])
            let loweredName = name.lowercased()
            if loweredName == "exec_command" || loweredName == "shell" || loweredName == "shell_command" || loweredName == "container.exec" {
                let command: Any = argsDict?["cmd"] ?? argsDict?["command"] ?? (payload["arguments"] as? String) ?? name
                var item: [String: Any] = [
                    "type": "commandExecution",
                    "id": callID,
                    "command": command,
                    "status": "inProgress"
                ]
                if let workdir = (argsDict?["workdir"] as? String) ?? (argsDict?["cwd"] as? String), !workdir.isEmpty {
                    item["cwd"] = workdir
                }
                onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))
            } else if loweredName == "apply_patch" {
                let patchText = (argsDict?["input"] as? String) ?? (argsDict?["patch"] as? String) ?? (payload["arguments"] as? String) ?? ""
                let paths = Self.extractPatchPaths(from: patchText)
                let item: [String: Any] = [
                    "type": "fileChange",
                    "id": callID,
                    "changes": paths.map { ["path": $0] },
                    "status": "inProgress"
                ]
                onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))
            } else {
                let item: [String: Any] = [
                    "type": "mcpToolCall",
                    "id": callID,
                    "server": "tool",
                    "tool": name,
                    "arguments": argsDict ?? (payload["arguments"] ?? ""),
                    "status": "inProgress"
                ]
                onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))
            }

        case "custom_tool_call":
            let name = (payload["name"] as? String) ?? ""
            guard !name.isEmpty else { return }
            let inputText = (payload["input"] as? String) ?? ""
            if name.lowercased() == "apply_patch" {
                let paths = Self.extractPatchPaths(from: inputText)
                let item: [String: Any] = [
                    "type": "fileChange",
                    "id": callID,
                    "changes": paths.map { ["path": $0] },
                    "status": "inProgress"
                ]
                onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))
            } else {
                let item: [String: Any] = [
                    "type": "mcpToolCall",
                    "id": callID,
                    "server": "tool",
                    "tool": name,
                    "arguments": inputText,
                    "status": "inProgress"
                ]
                onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))
            }

        case "web_search_call":
            let action = payload["action"] as? [String: Any]
            let query = (action?["query"] as? String) ?? (payload["query"] as? String) ?? ""
            let item: [String: Any] = [
                "type": "webSearch",
                "id": callID,
                "query": query,
                "status": "inProgress"
            ]
            onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))

        case "tool_search_call":
            let args = payload["arguments"] as? [String: Any]
            let query = (args?["query"] as? String) ?? (payload["query"] as? String) ?? ""
            let item: [String: Any] = [
                "type": "toolSearch",
                "id": callID,
                "query": query,
                "status": "inProgress"
            ]
            onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))

        case "reasoning":
            var item: [String: Any] = [
                "type": "reasoning",
                "id": callID,
                "status": "inProgress"
            ]
            if let summary = payload["summary"] { item["summary"] = summary }
            if let content = payload["content"] { item["content"] = content }
            onEvent(.itemStarted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs))

        case "message":
            let role = (payload["role"] as? String)?.lowercased() ?? ""
            let phase = (payload["phase"] as? String)?.lowercased() ?? ""
            guard role == "assistant", phase == "commentary" else { return }
            let text: String = {
                if let direct = payload["text"] as? String, !direct.isEmpty { return direct }
                if let parts = payload["content"] as? [[String: Any]] {
                    return parts.compactMap { ($0["text"] as? String) ?? ($0["output_text"] as? String) }.joined(separator: "\n")
                }
                return ""
            }()
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            completedItemIDs.insert(callID)
            let item: [String: Any] = [
                "type": "agentMessage",
                "id": callID,
                "phase": "commentary",
                "text": text
            ]
            onEvent(.itemCompleted(turnID: turnID, item: RPCObject(value: item), startedAtMs: startedMs, completedAtMs: startedMs))

        default:
            break
        }
    }

    private static func parseArgumentsObject(_ raw: Any?) -> [String: Any]? {
        if let dict = raw as? [String: Any] { return dict }
        if let str = raw as? String, let data = str.data(using: .utf8),
           let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            return obj
        }
        return nil
    }

    private static func extractPatchPaths(from patchText: String) -> [String] {
        var paths: [String] = []
        let prefixes = ["*** Update File: ", "*** Add File: ", "*** Delete File: "]
        for rawLine in patchText.components(separatedBy: .newlines) {
            for prefix in prefixes where rawLine.hasPrefix(prefix) {
                let path = rawLine.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
                if !path.isEmpty && !paths.contains(path) {
                    paths.append(path)
                }
            }
        }
        return paths
    }

    private static func parseTimestampMs(_ raw: String?) -> Int64? {
        guard let raw, !raw.isEmpty else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        formatter.formatOptions = [.withInternetDateTime]
        if let date = formatter.date(from: raw) {
            return Int64(date.timeIntervalSince1970 * 1000)
        }
        return nil
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        if let value = raw as? Int64 { return value }
        if let value = raw as? Int { return Int64(value) }
        if let value = raw as? Double { return Int64(value) }
        if let value = raw as? NSNumber { return value.int64Value }
        return nil
    }
}

@MainActor final class HostCodexBroker {
    enum Event {
        case turnStarted(threadID: String, turnID: String, clientMessageID: UUID?, settings: ChatThreadLiveSettings?)
        case userMessage(threadID: String, turnID: String, clientMessageID: UUID?, text: String, imageNames: [String])
        case streamDelta(threadID: String, payload: ChatStreamDeltaPayload)
        case traceUpdated(threadID: String, trace: ChatTurnTrace)
        case assistantFinal(threadID: String, turnID: String, itemID: String, text: String, turnSequence: Int, isCommentary: Bool)
        case turnCompleted(threadID: String, turnID: String, status: String, settings: ChatThreadLiveSettings?)
        case changes(threadID: String, turnID: String, patch: StudioTurnPatch)
        case queueUpdated(threadID: String, items: [ChatQueuedSubmissionItem])
        case settingsUpdated(threadID: String, settings: ChatThreadLiveSettings)
        case approvalRequested(threadID: String, approval: ChatApproval)
        case approvalClosed(threadID: String, approvalID: UUID)
        case threadBound(oldThreadID: String?, newThreadID: String, cwd: String?, notice: String?, settings: ChatThreadLiveSettings?)
        case sideReply(parentThreadID: String, reply: ChatSideChatReply)
        case notice(threadID: String, text: String)
    }

    struct SubmitOutcome {
        let threadID: String
        let turnID: String?
        let queued: Bool
        let forkedFrom: String?
        let settings: ChatThreadLiveSettings?
    }

    private struct DeltaKey: Hashable {
        let threadID: String
        let turnID: String
        let itemID: String
        let target: ChatStreamDeltaPayload.Target
    }

    private struct ItemMeta {
        var title: String?
        var cwd: String?
        var startedAtMs: Int64?
    }

    private struct StreamingAssistantEntry {
        let itemID: String
        var text: String
        let turnSequence: Int
        let isCommentary: Bool
    }

    private struct ThreadState {
        var subscribed = false
        var ownerKind = "ours"
        var cwd: String?
        var activeTurnID: String?
        var traces: [String: ChatTurnTrace] = [:]
        var archivedTraces: [String: [ChatTurnTrace]] = [:]
        var turnSegmentIndex: [String: Int] = [:]
        var turnNextSequence: [String: Int] = [:]
        var itemSequences: [String: Int] = [:]
        var streamingAssistants: [String: [StreamingAssistantEntry]] = [:]
        var itemTargets: [String: ChatStreamDeltaPayload.Target] = [:]
        var itemMeta: [String: ItemMeta] = [:]
        var turnDeltaSeq: [String: Int] = [:]
        var patchRevisions: [String: Int] = [:]
        var filePatches: [String: [String: String]] = [:]
        var settings: ChatThreadLiveSettings
        var queue: [ChatQueuedSubmissionItem] = []
        var bridgedClientMessageIDs: Set<String> = []
        var pendingClientMessageID: UUID?
        var submittedClientIDs: Set<UUID> = []
        var emittedUserMessageKeys: Set<String> = []
        var fallbackQueueStartTask: Task<Void, Never>?
        var bridgeTakeoverTask: Task<Void, Never>?
        var watcher: RolloutTailWatcher?

        init(threadID: String, cwd: String? = nil) {
            self.cwd = cwd
            self.settings = ChatThreadLiveSettings(threadID: threadID, cwd: cwd, ownerKind: "ours")
        }
    }

    private struct SideChatState {
        let parentThreadID: String
        let sideThreadID: String
        let question: String
        var answer = ""
        var trace: ChatTurnTrace?
        var activeTurnID: String?
        var isStreaming = true
    }

    private struct PendingApprovalRecord {
        let id: UUID
        let rpcRawID: RPCValue
        let rpcKey: String
        let threadID: String
        let method: String
        let decisionMap: [String: RPCValue]
        let requestedPermissions: RPCValue?
    }

    private let logger = Logger(subsystem: "org.forconnect.app.host", category: "codex-broker")
    private let shellHelper: URL
    private let transportFactory: (() async throws -> CodexRPCTransport)?
    private let rolloutPathResolver: (String) -> String?
    private let writerLockChecker: (String) -> Bool
    private var connection: CodexRPCTransport?
    private var connectingTask: Task<CodexRPCTransport, Error>?

    private var threads: [String: ThreadState] = [:]
    private var sideChats: [String: SideChatState] = [:]
    private var pendingApprovals: [UUID: PendingApprovalRecord] = [:]

    private var deltaOrder: [DeltaKey] = []
    private var deltaBuffer: [DeltaKey: String] = [:]
    private var pendingDeltaBytes = 0
    private var deltaFlushTask: Task<Void, Never>?

    private static let deltaBatchIntervalNs: UInt64 = 60_000_000
    private static let deltaBatchByteLimit = 1536

    var onEvent: ((Event) -> Void)?

    init(
        shellHelper: URL? = nil,
        transportFactory: (() async throws -> CodexRPCTransport)? = nil,
        rolloutPathResolver: ((String) -> String?)? = nil,
        writerLockChecker: ((String) -> Bool)? = nil
    ) {
        self.shellHelper = shellHelper ?? RemoteTerminal.helper
        self.transportFactory = transportFactory
        self.rolloutPathResolver = rolloutPathResolver ?? { StudioCodexCatalog().rolloutPath(for: $0) }
        self.writerLockChecker = writerLockChecker ?? { StudioCodexCatalog().isThreadWriterFileLocked($0) }
    }

    func stop() {
        deltaFlushTask?.cancel()
        deltaFlushTask = nil
        deltaOrder.removeAll()
        deltaBuffer.removeAll()
        pendingDeltaBytes = 0
        for tid in Array(threads.keys) {
            threads[tid]?.fallbackQueueStartTask?.cancel()
            threads[tid]?.bridgeTakeoverTask?.cancel()
            threads[tid]?.watcher?.stop()
        }
        threads.removeAll()
        sideChats.removeAll()
        pendingApprovals.removeAll()
        connectingTask?.cancel()
        connectingTask = nil
        connection?.close()
        connection = nil
    }

    var activeThreadIDs: Set<String> {
        Set(threads.compactMap { tid, state in
            (state.activeTurnID?.isEmpty == false) ? tid : nil
        })
    }

    func cachedSettings(for threadID: String) -> ChatThreadLiveSettings? {
        threads[threadID]?.settings
    }

    func cachedQueue(for threadID: String) -> [ChatQueuedSubmissionItem] {
        visibleQueueItems(for: threadID)
    }

    func cachedActiveSnapshot(for threadID: String) -> (turnID: String, traces: [ChatTurnTrace], streamingAssistants: [(itemID: String, text: String, turnSequence: Int)])? {
        guard let state = threads[threadID],
              let activeTurnID = state.activeTurnID,
              !activeTurnID.isEmpty else { return nil }
        var allTraces = state.archivedTraces[activeTurnID] ?? []
        if let current = state.traces[activeTurnID] {
            allTraces.append(current)
        }
        let assistants = (state.streamingAssistants[activeTurnID] ?? []).map {
            (itemID: $0.itemID, text: $0.text, turnSequence: $0.turnSequence)
        }
        return (activeTurnID, allTraces, assistants)
    }

    func pendingApprovalsSnapshot(for threadID: String) -> [UUID] {
        pendingApprovals.values.filter { $0.threadID == threadID }.map(\.id)
    }

    // MARK: - Connection Lifecycle

    private func ensureConnected() async throws -> CodexRPCTransport {
        if let connection, connection.isAlive {
            return connection
        }
        if let connectingTask {
            return try await connectingTask.value
        }
        if let transportFactory {
            let task = Task<CodexRPCTransport, Error> { [weak self] in
                let conn = try await transportFactory()
                conn.onNotification = { [weak self] method, params in
                    Task { @MainActor [weak self] in
                        self?.handleNotification(method: method, params: params.value)
                    }
                }
                conn.onServerRequest = { [weak self] rawID, method, params in
                    Task { @MainActor [weak self] in
                        self?.handleServerRequest(rawID: rawID, method: method, params: params.value)
                    }
                }
                conn.onClose = { [weak self] in
                    Task { @MainActor [weak self] in
                        self?.handleConnectionClosed(conn)
                    }
                }
                return conn
            }
            connectingTask = task
            defer { connectingTask = nil }
            let ready = try await task.value
            connection = ready
            return ready
        }
        guard let cli = StudioMessages.findDesktopChatExecutable() ?? StudioMessages.findExecutable() else {
            throw StudioLaunchError.missingCLI
        }
        let helper = shellHelper
        let task = Task<CodexRPCTransport, Error> { [weak self] in
            let conn = try CodexRPCConnection(cli: cli, helper: helper)
            conn.onNotification = { [weak self] method, params in
                Task { @MainActor [weak self] in
                    self?.handleNotification(method: method, params: params.value)
                }
            }
            conn.onServerRequest = { [weak self] rawID, method, params in
                Task { @MainActor [weak self] in
                    self?.handleServerRequest(rawID: rawID, method: method, params: params.value)
                }
            }
            conn.onClose = { [weak self] in
                Task { @MainActor [weak self] in
                    self?.handleConnectionClosed(conn)
                }
            }
            try await conn.initialize()
            return conn
        }
        connectingTask = task
        defer { connectingTask = nil }
        let ready = try await task.value
        connection = ready
        return ready
    }

    private func handleConnectionClosed(_ closedConn: CodexRPCTransport) {
        guard connection === closedConn else { return }
        logger.warning("persistent codex app-server disconnected")
        connection = nil
        flushDeltas(for: nil)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)

        for (tid, var state) in threads {
            state.subscribed = false
            state.fallbackQueueStartTask?.cancel()
            state.fallbackQueueStartTask = nil
            if let runningTurn = state.activeTurnID {
                state.activeTurnID = nil
                state.settings.activeTurnID = nil
                if var trace = state.traces[runningTurn], trace.turnStatus == .running {
                    trace.markCompleted(status: .interrupted, completedAtMs: nowMs)
                    state.traces[runningTurn] = trace
                    threads[tid] = state
                    onEvent?(.traceUpdated(threadID: tid, trace: trace))
                } else {
                    threads[tid] = state
                }
                onEvent?(.turnCompleted(threadID: tid, turnID: runningTurn, status: "interrupted", settings: state.settings))
                onEvent?(.notice(threadID: tid, text: "Codex 常驻连接已断开，下条消息将自动重连。"))
            } else {
                threads[tid] = state
            }
        }

        for (sideID, var side) in sideChats where side.isStreaming {
            side.isStreaming = false
            sideChats.removeValue(forKey: sideID)
            onEvent?(.sideReply(
                parentThreadID: side.parentThreadID,
                reply: ChatSideChatReply(
                    parentThreadID: side.parentThreadID,
                    sideThreadID: sideID,
                    question: side.question,
                    answer: side.answer,
                    trace: side.trace,
                    isStreaming: false,
                    error: "Codex 常驻连接已断开"
                )
            ))
        }

        let orphaned = Array(pendingApprovals.values)
        pendingApprovals.removeAll()
        for record in orphaned {
            onEvent?(.approvalClosed(threadID: record.threadID, approvalID: record.id))
        }
    }

    // MARK: - Core Operations

    func submit(
        threadID: String?,
        cwd: URL,
        input: [[String: Any]],
        clientMessageID: UUID
    ) async throws -> SubmitOutcome {
        let conn = try await ensureConnected()

        if threadID == nil || threadID?.isEmpty == true {
            let started = try await conn.call(
                method: "thread/start",
                params: ["cwd": cwd.path, "threadSource": "user"]
            )
            guard let newThreadID = ((started["thread"] as? [String: Any])?["id"] as? String), !newThreadID.isEmpty else {
                throw StudioCLIError(code: -1, message: "未能创建新的 Codex 会话")
            }
            var state = ensureThreadState(newThreadID, cwd: cwd.path)
            state.subscribed = true
            state.ownerKind = "ours"
            state.settings = parseThreadSettings(from: started, fallback: state.settings, cwd: cwd.path, ownerKind: "ours")
            state.pendingClientMessageID = clientMessageID
            state.submittedClientIDs.insert(clientMessageID)
            threads[newThreadID] = state
            onEvent?(.settingsUpdated(threadID: newThreadID, settings: state.settings))

            let turnRes = try await conn.call(
                method: "turn/start",
                params: [
                    "threadId": newThreadID,
                    "input": input,
                    "clientUserMessageId": clientMessageID.uuidString
                ]
            )
            let turnID = (turnRes["turn"] as? [String: Any])?["id"] as? String
            if let turnID, !turnID.isEmpty {
                markTurnStarted(threadID: newThreadID, turnID: turnID, clientMessageID: clientMessageID)
            }
            return SubmitOutcome(threadID: newThreadID, turnID: turnID, queued: false, forkedFrom: nil, settings: threads[newThreadID]?.settings)
        }

        let tid = threadID!
        var state = ensureThreadState(tid, cwd: cwd.path)
        state.submittedClientIDs.insert(clientMessageID)
        threads[tid] = state

        if state.subscribed, let activeTurnID = state.activeTurnID, !activeTurnID.isEmpty {
            do {
                _ = try await conn.call(
                    method: "turn/steer",
                    params: [
                        "threadId": tid,
                        "expectedTurnId": activeTurnID,
                        "input": input,
                        "clientUserMessageId": clientMessageID.uuidString
                    ]
                )
                return SubmitOutcome(threadID: tid, turnID: activeTurnID, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
            } catch let error as StudioCLIError where error.isExpectedTurnMismatch {
                if let refreshedTurnID = await fetchActiveTurnID(conn: conn, threadID: tid) {
                    state = ensureThreadState(tid, cwd: cwd.path)
                    state.activeTurnID = refreshedTurnID
                    state.settings.activeTurnID = refreshedTurnID
                    threads[tid] = state
                    do {
                        _ = try await conn.call(
                            method: "turn/steer",
                            params: [
                                "threadId": tid,
                                "expectedTurnId": refreshedTurnID,
                                "input": input,
                                "clientUserMessageId": clientMessageID.uuidString
                            ]
                        )
                        return SubmitOutcome(threadID: tid, turnID: refreshedTurnID, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
                    } catch let retryError as StudioCLIError where retryError.isActiveTurnNotSteerable {
                        return try await enqueueSubmission(
                            conn: conn,
                            threadID: tid,
                            cwd: cwd,
                            input: input,
                            clientMessageID: clientMessageID,
                            ownerKind: "ours"
                        )
                    } catch let retryError as StudioCLIError where retryError.hasActiveWriter {
                        threads[tid]?.subscribed = false
                        return try await handleWriterConflict(
                            conn: conn,
                            threadID: tid,
                            cwd: cwd,
                            input: input,
                            clientMessageID: clientMessageID
                        )
                    } catch {
                        state = ensureThreadState(tid, cwd: cwd.path)
                        if state.activeTurnID == refreshedTurnID {
                            state.activeTurnID = nil
                            state.settings.activeTurnID = nil
                        }
                        threads[tid] = state
                    }
                } else {
                    state = ensureThreadState(tid, cwd: cwd.path)
                    if state.activeTurnID == activeTurnID {
                        state.activeTurnID = nil
                        state.settings.activeTurnID = nil
                    }
                    threads[tid] = state
                }
            } catch let error as StudioCLIError where error.isNoActiveTurn {
                state = ensureThreadState(tid, cwd: cwd.path)
                if state.activeTurnID == activeTurnID {
                    state.activeTurnID = nil
                    state.settings.activeTurnID = nil
                }
                threads[tid] = state
            } catch let error as StudioCLIError where error.isActiveTurnNotSteerable {
                return try await enqueueSubmission(
                    conn: conn,
                    threadID: tid,
                    cwd: cwd,
                    input: input,
                    clientMessageID: clientMessageID,
                    ownerKind: "ours"
                )
            } catch let error as StudioCLIError where error.hasActiveWriter {
                threads[tid]?.subscribed = false
                return try await handleWriterConflict(
                    conn: conn,
                    threadID: tid,
                    cwd: cwd,
                    input: input,
                    clientMessageID: clientMessageID
                )
            }
        }

        if !state.subscribed {
            do {
                let resumed = try await conn.call(
                    method: "thread/resume",
                    params: ["threadId": tid, "excludeTurns": true]
                )
                state = ensureThreadState(tid, cwd: cwd.path)
                state.subscribed = true
                state.ownerKind = "ours"
                stopWatcher(for: tid)
                state.settings = parseThreadSettings(from: resumed, fallback: state.settings, cwd: cwd.path, ownerKind: "ours")
                state.pendingClientMessageID = clientMessageID
                state.submittedClientIDs.insert(clientMessageID)
                threads[tid] = state
                onEvent?(.settingsUpdated(threadID: tid, settings: state.settings))
                if let liveTurnID = await fetchActiveTurnID(conn: conn, threadID: tid) {
                    state = ensureThreadState(tid, cwd: cwd.path)
                    state.activeTurnID = liveTurnID
                    state.settings.activeTurnID = liveTurnID
                    threads[tid] = state
                    do {
                        _ = try await conn.call(
                            method: "turn/steer",
                            params: [
                                "threadId": tid,
                                "expectedTurnId": liveTurnID,
                                "input": input,
                                "clientUserMessageId": clientMessageID.uuidString
                            ]
                        )
                        return SubmitOutcome(threadID: tid, turnID: liveTurnID, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
                    } catch let steerErr as StudioCLIError where steerErr.isActiveTurnNotSteerable {
                        return try await enqueueSubmission(
                            conn: conn,
                            threadID: tid,
                            cwd: cwd,
                            input: input,
                            clientMessageID: clientMessageID,
                            ownerKind: "ours"
                        )
                    } catch {
                        state = ensureThreadState(tid, cwd: cwd.path)
                        if state.activeTurnID == liveTurnID {
                            state.activeTurnID = nil
                            state.settings.activeTurnID = nil
                        }
                        threads[tid] = state
                    }
                }
            } catch let error as StudioCLIError where error.hasActiveWriter {
                return try await handleWriterConflict(
                    conn: conn,
                    threadID: tid,
                    cwd: cwd,
                    input: input,
                    clientMessageID: clientMessageID
                )
            }
        } else {
            state.pendingClientMessageID = clientMessageID
            state.submittedClientIDs.insert(clientMessageID)
            threads[tid] = state
        }

        do {
            let turnRes = try await conn.call(
                method: "turn/start",
                params: [
                    "threadId": tid,
                    "input": input,
                    "clientUserMessageId": clientMessageID.uuidString
                ]
            )
            let turnID = (turnRes["turn"] as? [String: Any])?["id"] as? String
            if let turnID, !turnID.isEmpty {
                markTurnStarted(threadID: tid, turnID: turnID, clientMessageID: clientMessageID)
            }
            return SubmitOutcome(threadID: tid, turnID: turnID, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
        } catch let error as StudioCLIError where error.isAlreadyRunningTurn {
            var candidateTurnID = threads[tid]?.activeTurnID
            if candidateTurnID == nil || candidateTurnID?.isEmpty == true {
                candidateTurnID = await fetchActiveTurnID(conn: conn, threadID: tid)
            }
            if let runningTurn = candidateTurnID, !runningTurn.isEmpty {
                var updated = ensureThreadState(tid, cwd: cwd.path)
                updated.activeTurnID = runningTurn
                updated.settings.activeTurnID = runningTurn
                threads[tid] = updated
                do {
                    _ = try await conn.call(
                        method: "turn/steer",
                        params: [
                            "threadId": tid,
                            "expectedTurnId": runningTurn,
                            "input": input,
                            "clientUserMessageId": clientMessageID.uuidString
                        ]
                    )
                    return SubmitOutcome(threadID: tid, turnID: runningTurn, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
                } catch let steerErr as StudioCLIError where steerErr.isExpectedTurnMismatch {
                    if let refreshed = await fetchActiveTurnID(conn: conn, threadID: tid), refreshed != runningTurn {
                        var refreshedState = ensureThreadState(tid, cwd: cwd.path)
                        refreshedState.activeTurnID = refreshed
                        refreshedState.settings.activeTurnID = refreshed
                        threads[tid] = refreshedState
                        if (try? await conn.call(
                            method: "turn/steer",
                            params: [
                                "threadId": tid,
                                "expectedTurnId": refreshed,
                                "input": input,
                                "clientUserMessageId": clientMessageID.uuidString
                            ]
                        )) != nil {
                            return SubmitOutcome(threadID: tid, turnID: refreshed, queued: false, forkedFrom: nil, settings: threads[tid]?.settings)
                        }
                    }
                } catch {
                    // Fall back to same-thread queue below.
                }
            }
            return try await enqueueSubmission(
                conn: conn,
                threadID: tid,
                cwd: cwd,
                input: input,
                clientMessageID: clientMessageID,
                ownerKind: threads[tid]?.ownerKind ?? "ours"
            )
        } catch let error as StudioCLIError where error.hasActiveWriter {
            threads[tid]?.subscribed = false
            return try await handleWriterConflict(
                conn: conn,
                threadID: tid,
                cwd: cwd,
                input: input,
                clientMessageID: clientMessageID
            )
        }
    }

    private func fetchActiveTurnID(conn: CodexRPCTransport, threadID: String) async -> String? {
        guard let res = try? await conn.call(
            method: "thread/turns/list",
            params: [
                "threadId": threadID,
                "limit": 1,
                "sortDirection": "desc",
                "itemsView": "notLoaded"
            ]
        ) else { return nil }
        let rows = (res["data"] as? [[String: Any]]) ?? (res["turns"] as? [[String: Any]]) ?? []
        for turn in rows {
            let status = (turn["status"] as? String)?.lowercased() ?? ""
            if status == "inprogress" || status == "in_progress" || status == "running",
               let id = turn["id"] as? String, !id.isEmpty {
                return id
            }
        }
        return nil
    }

    private func handleWriterConflict(
        conn: CodexRPCTransport,
        threadID: String,
        cwd: URL,
        input: [[String: Any]],
        clientMessageID: UUID
    ) async throws -> SubmitOutcome {
        return try await enqueueSubmission(
            conn: conn,
            threadID: threadID,
            cwd: cwd,
            input: input,
            clientMessageID: clientMessageID,
            ownerKind: "desktop",
            transparentBridge: true
        )
    }

    private func enqueueSubmission(
        conn: CodexRPCTransport,
        threadID: String,
        cwd: URL,
        input: [[String: Any]],
        clientMessageID: UUID,
        ownerKind: String,
        transparentBridge: Bool = false
    ) async throws -> SubmitOutcome {
        _ = try await conn.call(
            method: "thread/queue/add",
            params: [
                "threadId": threadID,
                "input": input,
                "clientUserMessageId": clientMessageID.uuidString
            ]
        )
        var state = ensureThreadState(threadID, cwd: cwd.path)
        if ownerKind == "desktop" {
            state.subscribed = false
        }
        if transparentBridge {
            state.bridgedClientMessageIDs.insert(clientMessageID.uuidString.lowercased())
        }
        state.ownerKind = ownerKind
        state.settings.ownerKind = ownerKind
        state.submittedClientIDs.insert(clientMessageID)
        threads[threadID] = state
        onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))
        await refreshQueue(threadID: threadID)
        if !state.subscribed {
            startWatcherIfNeeded(for: threadID)
            if transparentBridge {
                scheduleBridgeTakeoverCheck(threadID: threadID)
            }
        }
        return SubmitOutcome(threadID: threadID, turnID: nil, queued: !transparentBridge, forkedFrom: nil, settings: threads[threadID]?.settings)
    }

    private func visibleQueueItems(for threadID: String) -> [ChatQueuedSubmissionItem] {
        guard let state = threads[threadID] else { return [] }
        guard !state.bridgedClientMessageIDs.isEmpty else { return state.queue }
        return state.queue.filter { item in
            let cid = item.clientMessageID.lowercased()
            return cid.isEmpty || !state.bridgedClientMessageIDs.contains(cid)
        }
    }

    private func scheduleBridgeTakeoverCheck(threadID: String) {
        threads[threadID]?.bridgeTakeoverTask?.cancel()
        threads[threadID]?.bridgeTakeoverTask = Task { @MainActor [weak self] in
            let delaysNs: [UInt64] = [600_000_000, 1_000_000_000, 1_500_000_000]
            for delay in delaysNs {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let self else { return }
                guard let current = self.threads[threadID], !current.subscribed else { return }
                await self.refreshQueue(threadID: threadID)
                guard let latest = self.threads[threadID], !latest.queue.isEmpty else { return }
                if !self.writerLockChecker(threadID) {
                    await self.tryTakeoverQueuedAfterDesktopTurn(threadID: threadID, initialDelayNs: 0)
                    return
                }
            }
        }
    }

    func steer(threadID: String, expectedTurnID: String?, text: String, clientMessageID: UUID) async throws {
        let input: [[String: Any]] = [["type": "text", "text": text, "text_elements": []]]
        if let expectedTurnID, !expectedTurnID.isEmpty,
           var state = threads[threadID], state.subscribed, state.activeTurnID == nil {
            state.activeTurnID = expectedTurnID
            threads[threadID] = state
        }
        let fallbackCwd = URL(fileURLWithPath: threads[threadID]?.cwd ?? FileManager.default.homeDirectoryForCurrentUser.path)
        _ = try await submit(
            threadID: threadID,
            cwd: fallbackCwd,
            input: input,
            clientMessageID: clientMessageID
        )
    }

    func interrupt(threadID: String, turnID: String?) async throws {
        let conn = try await ensureConnected()
        let resolvedTurnID = turnID ?? threads[threadID]?.activeTurnID
        var params: [String: Any] = ["threadId": threadID]
        if let resolvedTurnID, !resolvedTurnID.isEmpty {
            params["turnId"] = resolvedTurnID
        }
        _ = try await conn.call(method: "turn/interrupt", params: params)
    }

    func performQueueAction(threadID: String, action: ChatQueueActionRequest) async throws {
        let conn = try await ensureConnected()
        switch action.action {
        case .list:
            await refreshQueue(threadID: threadID)
        case .add:
            guard let text = action.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            let msgID = action.clientMessageID ?? UUID().uuidString
            _ = try await conn.call(
                method: "thread/queue/add",
                params: [
                    "threadId": threadID,
                    "input": [["type": "text", "text": text, "text_elements": []]],
                    "clientUserMessageId": msgID
                ]
            )
            await refreshQueue(threadID: threadID)
        case .update:
            guard let id = action.submissionID, let text = action.text else { return }
            _ = try await conn.call(
                method: "thread/queue/update",
                params: [
                    "threadId": threadID,
                    "queuedSubmissionId": id,
                    "input": [["type": "text", "text": text, "text_elements": []]]
                ]
            )
            await refreshQueue(threadID: threadID)
        case .delete:
            guard let id = action.submissionID else { return }
            _ = try await conn.call(
                method: "thread/queue/delete",
                params: [
                    "threadId": threadID,
                    "queuedSubmissionId": id
                ]
            )
            await refreshQueue(threadID: threadID)
        case .reorder:
            guard let ordered = action.orderedIDs, !ordered.isEmpty else { return }
            _ = try await conn.call(
                method: "thread/queue/reorder",
                params: [
                    "threadId": threadID,
                    "queuedSubmissionIds": ordered
                ]
            )
            await refreshQueue(threadID: threadID)
        }
    }

    func refreshQueue(threadID: String) async {
        guard let conn = try? await ensureConnected() else { return }
        guard let res = try? await conn.call(
            method: "thread/queue/list",
            params: ["threadId": threadID, "limit": 50]
        ) else { return }
        let rawList = (res["data"] as? [[String: Any]]) ?? []
        let items: [ChatQueuedSubmissionItem] = rawList.compactMap { entry in
            guard let id = entry["id"] as? String else { return nil }
            let clientID = (entry["clientUserMessageId"] as? String) ?? ""
            let text = Self.extractInputPreview(entry["input"])
            return ChatQueuedSubmissionItem(id: id, clientMessageID: clientID, text: text)
        }
        var state = ensureThreadState(threadID)
        state.queue = items
        if !state.bridgedClientMessageIDs.isEmpty {
            let presentClientIDs = Set(items.map { $0.clientMessageID.lowercased() })
            state.bridgedClientMessageIDs = state.bridgedClientMessageIDs.intersection(presentClientIDs)
        }
        threads[threadID] = state
        onEvent?(.queueUpdated(threadID: threadID, items: visibleQueueItems(for: threadID)))
    }

    func syncThreadMetadata(threadID: String, cwd: URL) async -> (settings: ChatThreadLiveSettings?, queue: [ChatQueuedSubmissionItem]) {
        await refreshQueue(threadID: threadID)
        var state = ensureThreadState(threadID, cwd: cwd.path)
        if !state.subscribed {
            let owner = writerLockChecker(threadID) ? "desktop" : "ours"
            state.ownerKind = owner
            state.settings.ownerKind = owner
            threads[threadID] = state
            startWatcherIfNeeded(for: threadID)
        }
        if state.settings.goalText == nil,
           let conn = try? await ensureConnected(),
           let goalRes = try? await conn.call(method: "thread/goal/get", params: ["threadId": threadID]),
           let goal = goalRes["goal"] as? [String: Any] {
            state = ensureThreadState(threadID, cwd: cwd.path)
            state.settings.goalText = goal["objective"] as? String
            state.settings.goalStatus = goal["status"] as? String
            threads[threadID] = state
        }
        return (threads[threadID]?.settings, visibleQueueItems(for: threadID))
    }

    func updateThreadSettings(
        threadID: String,
        cwd: URL,
        edit: CodexConfigEdit,
        defaultModel: String?
    ) async throws -> ChatThreadLiveSettings {
        let conn = try await ensureConnected()
        let wasSubscribed = threads[threadID]?.subscribed == true
        var temporarilySubscribed = false
        if !wasSubscribed {
            if let resumed = try? await conn.call(method: "thread/resume", params: ["threadId": threadID, "excludeTurns": true]) {
                var state = ensureThreadState(threadID, cwd: cwd.path)
                state.subscribed = true
                state.settings = parseThreadSettings(from: resumed, fallback: state.settings, cwd: cwd.path, ownerKind: "ours")
                threads[threadID] = state
                temporarilySubscribed = true
            }
        }
        defer {
            if temporarilySubscribed, threads[threadID]?.activeTurnID == nil {
                Task { @MainActor [weak self] in
                    await self?.unsubscribeIfIdle(threadID: threadID)
                }
            }
        }

        var params: [String: Any] = ["threadId": threadID]
        if let model = edit.model, !model.isEmpty {
            params["model"] = model
        }
        if let effort = edit.effort, !effort.isEmpty {
            params["effort"] = effort
        }
        if let approval = edit.approval, !approval.isEmpty, approval != "granular" {
            params["approvalPolicy"] = approval
        }
        if let access = edit.access, !access.isEmpty {
            switch access {
            case "read-only":
                params["sandboxPolicy"] = ["type": "readOnly", "networkAccess": false]
            case "workspace-write":
                params["sandboxPolicy"] = [
                    "type": "workspaceWrite",
                    "writableRoots": [cwd.path],
                    "networkAccess": false,
                    "excludeTmpdirEnvVar": false,
                    "excludeSlashTmp": false
                ]
            case "danger-full-access":
                params["sandboxPolicy"] = ["type": "dangerFullAccess"]
            default:
                params["permissions"] = access
            }
        }
        if let mode = edit.collaborationMode, !mode.isEmpty {
            let resolvedMode = mode.lowercased() == "plan" ? "plan" : "default"
            let currentSettings = threads[threadID]?.settings
            let resolvedModel = edit.model ?? currentSettings?.model ?? defaultModel ?? ""
            let resolvedEffort: Any = (edit.effort ?? currentSettings?.effort).flatMap { $0.isEmpty ? nil : $0 } ?? NSNull()
            if !resolvedModel.isEmpty {
                params["collaborationMode"] = [
                    "mode": resolvedMode,
                    "settings": [
                        "model": resolvedModel,
                        "reasoning_effort": resolvedEffort,
                        "developer_instructions": NSNull()
                    ]
                ]
            }
        }

        let response = try await conn.call(method: "thread/settings/update", params: params)
        var state = ensureThreadState(threadID, cwd: cwd.path)
        let rawSettings = (response["threadSettings"] as? [String: Any]) ?? response
        state.settings = parseThreadSettings(from: rawSettings, fallback: state.settings, cwd: cwd.path, ownerKind: state.ownerKind)
        if let mode = edit.collaborationMode, !mode.isEmpty {
            state.settings.collaborationMode = mode.lowercased() == "plan" ? "plan" : "default"
        }
        threads[threadID] = state
        onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))
        return state.settings
    }

    func performSlashAction(
        threadID: String?,
        cwd: URL,
        action: ChatSlashActionRequest,
        defaultModel: String?
    ) async throws {
        let conn = try await ensureConnected()
        switch action.command {
        case .plan:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "请先发送一条消息创建会话后再切换 Plan 模式。")
            }
            let arg = action.argument?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let currentlyPlan = threads[tid]?.settings.isPlanMode == true
            let nextMode: String
            if ["off", "exit", "default", "false", "0"].contains(arg) { nextMode = "default" }
            else if ["on", "plan", "true", "1"].contains(arg) { nextMode = "plan" }
            else { nextMode = currentlyPlan ? "default" : "plan" }
            _ = try await updateThreadSettings(
                threadID: tid,
                cwd: cwd,
                edit: CodexConfigEdit(collaborationMode: nextMode, threadScoped: true),
                defaultModel: defaultModel
            )
            onEvent?(.notice(threadID: tid, text: nextMode == "plan" ? "已切换为 Plan 模式。" : "已退出 Plan 模式，恢复默认执行模式。"))

        case .goalSet:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "请先打开或创建会话后再设定 Goal。")
            }
            let objective = action.argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !objective.isEmpty else {
                throw StudioCLIError(code: -1, message: "请输入目标内容，例如：/goal 修复同步延迟")
            }
            _ = try await conn.call(
                method: "thread/goal/set",
                params: [
                    "threadId": tid,
                    "origin": "user",
                    "objective": objective,
                    "status": "active"
                ]
            )
            var state = ensureThreadState(tid, cwd: cwd.path)
            state.settings.goalText = objective
            state.settings.goalStatus = "active"
            threads[tid] = state
            onEvent?(.settingsUpdated(threadID: tid, settings: state.settings))

        case .goalClear:
            guard let tid = threadID, !tid.isEmpty else { return }
            _ = try await conn.call(
                method: "thread/goal/clear",
                params: ["threadId": tid, "origin": "user"]
            )
            var state = ensureThreadState(tid, cwd: cwd.path)
            state.settings.goalText = nil
            state.settings.goalStatus = nil
            threads[tid] = state
            onEvent?(.settingsUpdated(threadID: tid, settings: state.settings))

        case .compact:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "当前没有可压缩的会话。")
            }
            try await ensureTemporarilySubscribed(conn: conn, threadID: tid, cwd: cwd) {
                _ = try await conn.call(method: "thread/compact/start", params: ["threadId": tid])
            }
            onEvent?(.notice(threadID: tid, text: "已发起上下文压缩。"))

        case .fork, .takeover:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "当前没有可分叉的会话。")
            }
            let forked = try await conn.call(
                method: "thread/fork",
                params: ["threadId": tid, "excludeTurns": true]
            )
            guard let newThreadID = ((forked["thread"] as? [String: Any])?["id"] as? String), !newThreadID.isEmpty else {
                throw StudioCLIError(code: -1, message: "分叉会话失败。")
            }
            stopWatcher(for: tid)
            var newState = ensureThreadState(newThreadID, cwd: cwd.path)
            newState.subscribed = false
            newState.ownerKind = "ours"
            newState.settings = parseThreadSettings(from: forked, fallback: newState.settings, cwd: cwd.path, ownerKind: "ours")
            threads[newThreadID] = newState
            // Fork may leave the new thread subscribed on server; release writer lock until a turn starts.
            _ = try? await conn.call(method: "thread/unsubscribe", params: ["threadId": newThreadID])
            startWatcherIfNeeded(for: newThreadID)
            let notice = "已从当前会话分叉出新会话。"
            onEvent?(.threadBound(oldThreadID: tid, newThreadID: newThreadID, cwd: cwd.path, notice: notice, settings: newState.settings))

        case .side:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "请先进入一个已有会话后再使用 /side 旁路提问。")
            }
            let question = action.argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !question.isEmpty else {
                throw StudioCLIError(code: -1, message: "请输入旁路提问内容，例如：/side 解释这个模块的作用")
            }
            try await startSideChat(conn: conn, parentThreadID: tid, question: question)

        case .review:
            guard let tid = threadID, !tid.isEmpty else {
                throw StudioCLIError(code: -1, message: "请先打开或创建会话后再发起代码审查。")
            }
            let target: [String: Any]
            let arg = action.argument?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let base = action.baseBranch, !base.isEmpty {
                target = ["type": "baseBranch", "branch": base]
            } else if arg.lowercased().hasPrefix("base:") {
                let branch = arg.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                target = branch.isEmpty ? ["type": "uncommittedChanges"] : ["type": "baseBranch", "branch": branch]
            } else if !arg.isEmpty {
                target = ["type": "custom", "instructions": arg]
            } else {
                target = ["type": "uncommittedChanges"]
            }
            let resumed = try await conn.call(method: "thread/resume", params: ["threadId": tid, "excludeTurns": true])
            var state = ensureThreadState(tid, cwd: cwd.path)
            state.subscribed = true
            state.ownerKind = "ours"
            state.settings = parseThreadSettings(from: resumed, fallback: state.settings, cwd: cwd.path, ownerKind: "ours")
            threads[tid] = state
            _ = try await conn.call(method: "review/start", params: ["threadId": tid, "target": target])

        case .createWorktree:
            break
        }
    }

    private func startSideChat(conn: CodexRPCTransport, parentThreadID: String, question: String) async throws {
        let forked = try await conn.call(
            method: "thread/fork",
            params: [
                "threadId": parentThreadID,
                "excludeTurns": true,
                "attachToSource": true
            ]
        )
        guard let sideThreadID = ((forked["thread"] as? [String: Any])?["id"] as? String), !sideThreadID.isEmpty else {
            throw StudioCLIError(code: -1, message: "无法创建旁路问答会话。")
        }
        let side = SideChatState(parentThreadID: parentThreadID, sideThreadID: sideThreadID, question: question)
        sideChats[sideThreadID] = side
        onEvent?(.sideReply(
            parentThreadID: parentThreadID,
            reply: ChatSideChatReply(
                parentThreadID: parentThreadID,
                sideThreadID: sideThreadID,
                question: question,
                answer: "",
                trace: nil,
                isStreaming: true
            )
        ))
        do {
            let turnRes = try await conn.call(
                method: "turn/start",
                params: [
                    "threadId": sideThreadID,
                    "input": [["type": "text", "text": question, "text_elements": []]],
                    "clientUserMessageId": UUID().uuidString
                ]
            )
            if let turnID = (turnRes["turn"] as? [String: Any])?["id"] as? String {
                sideChats[sideThreadID]?.activeTurnID = turnID
            }
        } catch {
            sideChats.removeValue(forKey: sideThreadID)
            _ = try? await conn.call(method: "thread/unsubscribe", params: ["threadId": sideThreadID])
            let message = (error as? StudioCLIError)?.message ?? error.localizedDescription
            onEvent?(.sideReply(
                parentThreadID: parentThreadID,
                reply: ChatSideChatReply(
                    parentThreadID: parentThreadID,
                    sideThreadID: sideThreadID,
                    question: question,
                    answer: "",
                    trace: nil,
                    isStreaming: false,
                    error: message
                )
            ))
        }
    }

    private func ensureTemporarilySubscribed(
        conn: CodexRPCTransport,
        threadID: String,
        cwd: URL,
        work: () async throws -> Void
    ) async throws {
        let wasSubscribed = threads[threadID]?.subscribed == true
        var temp = false
        if !wasSubscribed {
            let resumed = try await conn.call(method: "thread/resume", params: ["threadId": threadID, "excludeTurns": true])
            var state = ensureThreadState(threadID, cwd: cwd.path)
            state.subscribed = true
            state.settings = parseThreadSettings(from: resumed, fallback: state.settings, cwd: cwd.path, ownerKind: "ours")
            threads[threadID] = state
            temp = true
        }
        do {
            try await work()
        } catch {
            if temp { await unsubscribeIfIdle(threadID: threadID) }
            throw error
        }
        if temp, threads[threadID]?.activeTurnID == nil {
            await unsubscribeIfIdle(threadID: threadID)
        }
    }

    // MARK: - Approvals

    func answerApproval(
        id: UUID,
        decision: String?,
        accepted: Bool,
        answers: [String: String]?
    ) -> String? {
        guard let record = pendingApprovals.removeValue(forKey: id) else { return nil }
        guard let conn = connection, conn.isAlive else {
            onEvent?(.approvalClosed(threadID: record.threadID, approvalID: id))
            return record.threadID
        }
        switch record.method {
        case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
            let chosen: Any
            if let decision, let mapped = record.decisionMap[decision] {
                chosen = mapped.value
            } else if let decision, !decision.isEmpty {
                chosen = decision
            } else {
                chosen = accepted ? "accept" : "decline"
            }
            conn.respond(rawID: record.rpcRawID, result: ["decision": chosen])

        case "item/permissions/requestApproval":
            let allow = (decision == "turn" || decision == "session" || decision == "accept" || decision == "acceptForSession") || (decision == nil && accepted)
            let scope = (decision == "session" || decision == "acceptForSession") ? "session" : "turn"
            let granted = allow ? (record.requestedPermissions?.value ?? [:]) : [:]
            conn.respond(rawID: record.rpcRawID, result: ["permissions": granted, "scope": scope])

        case "item/tool/requestUserInput":
            var payloadAnswers: [String: Any] = [:]
            for (qid, text) in answers ?? [:] {
                payloadAnswers[qid] = ["answers": [text]]
            }
            conn.respond(rawID: record.rpcRawID, result: ["answers": payloadAnswers])

        default:
            conn.respond(rawID: record.rpcRawID, result: ["decision": accepted ? "accept" : "decline"])
        }
        onEvent?(.approvalClosed(threadID: record.threadID, approvalID: id))
        return record.threadID
    }

    private func handleServerRequest(rawID: RPCValue, method: String, params: [String: Any]) {
        let threadID = (params["threadId"] as? String) ?? ""
        let rpcKey = Self.stringifyRawID(rawID.value)
        let approvalID = UUID()

        switch method {
        case "item/commandExecution/requestApproval":
            let command = (params["command"] as? String) ?? ""
            let cwd = (params["cwd"] as? String) ?? ""
            let reason = (params["reason"] as? String) ?? ""
            var detailLines: [String] = []
            if !reason.isEmpty { detailLines.append(reason) }
            if !command.isEmpty { detailLines.append("$ \(command)") }
            if !cwd.isEmpty { detailLines.append("目录：\(cwd)") }
            let (options, map) = Self.buildDecisionOptions(from: params["availableDecisions"])
            let prompt = ChatApproval(
                id: approvalID,
                title: "执行命令审批",
                detail: detailLines.isEmpty ? "Codex 请求执行一条终端命令。" : detailLines.joined(separator: "\n"),
                decisions: options
            )
            pendingApprovals[approvalID] = PendingApprovalRecord(
                id: approvalID,
                rpcRawID: rawID,
                rpcKey: rpcKey,
                threadID: threadID,
                method: method,
                decisionMap: map,
                requestedPermissions: nil
            )
            onEvent?(.approvalRequested(threadID: threadID, approval: prompt))

        case "item/fileChange/requestApproval":
            let reason = (params["reason"] as? String) ?? ""
            let grantRoot = (params["grantRoot"] as? String) ?? ""
            var detailLines: [String] = []
            if !reason.isEmpty { detailLines.append(reason) }
            if !grantRoot.isEmpty { detailLines.append("授权目录：\(grantRoot)") }
            let (options, map) = Self.buildDecisionOptions(from: params["availableDecisions"])
            let prompt = ChatApproval(
                id: approvalID,
                title: "文件修改审批",
                detail: detailLines.isEmpty ? "Codex 请求修改工作区文件。" : detailLines.joined(separator: "\n"),
                decisions: options
            )
            pendingApprovals[approvalID] = PendingApprovalRecord(
                id: approvalID,
                rpcRawID: rawID,
                rpcKey: rpcKey,
                threadID: threadID,
                method: method,
                decisionMap: map,
                requestedPermissions: nil
            )
            onEvent?(.approvalRequested(threadID: threadID, approval: prompt))

        case "item/permissions/requestApproval":
            let reason = (params["reason"] as? String) ?? ""
            let cwd = (params["cwd"] as? String) ?? ""
            var detailLines: [String] = []
            if !reason.isEmpty { detailLines.append(reason) }
            if !cwd.isEmpty { detailLines.append("目录：\(cwd)") }
            let options: [ChatApproval.DecisionOption] = [
                .init(id: "turn", label: "本轮允许"),
                .init(id: "session", label: "本会话允许"),
                .init(id: "decline", label: "拒绝", destructive: true)
            ]
            let prompt = ChatApproval(
                id: approvalID,
                title: "权限申请",
                detail: detailLines.isEmpty ? "Codex 请求扩展执行权限。" : detailLines.joined(separator: "\n"),
                decisions: options
            )
            pendingApprovals[approvalID] = PendingApprovalRecord(
                id: approvalID,
                rpcRawID: rawID,
                rpcKey: rpcKey,
                threadID: threadID,
                method: method,
                decisionMap: [:],
                requestedPermissions: params["permissions"].map { RPCValue(value: $0) }
            )
            onEvent?(.approvalRequested(threadID: threadID, approval: prompt))

        case "item/tool/requestUserInput":
            let rawQuestions = (params["questions"] as? [[String: Any]]) ?? []
            let questions: [ChatApproval.QuestionItem] = rawQuestions.compactMap { q in
                guard let qid = q["id"] as? String else { return nil }
                let header = (q["header"] as? String) ?? ""
                let body = (q["question"] as? String) ?? ""
                let text = header.isEmpty ? body : "\(header)：\(body)"
                let opts = (q["options"] as? [[String: Any]])?.compactMap { $0["label"] as? String } ?? []
                return ChatApproval.QuestionItem(id: qid, text: text, choices: opts)
            }
            let detail = questions.map(\.text).joined(separator: "\n")
            let prompt = ChatApproval(
                id: approvalID,
                title: "需要你的补充输入",
                detail: detail.isEmpty ? "Codex 请求额外信息以继续执行。" : detail,
                questions: questions
            )
            pendingApprovals[approvalID] = PendingApprovalRecord(
                id: approvalID,
                rpcRawID: rawID,
                rpcKey: rpcKey,
                threadID: threadID,
                method: method,
                decisionMap: [:],
                requestedPermissions: nil
            )
            onEvent?(.approvalRequested(threadID: threadID, approval: prompt))

        default:
            connection?.respond(rawID: rawID, result: [:])
        }
    }

    // MARK: - Notification Dispatch

    private func handleNotification(method: String, params: [String: Any]) {
        let threadID = (params["threadId"] as? String) ?? ""

        switch method {
        case "turn/started":
            guard !threadID.isEmpty, let turn = params["turn"] as? [String: Any], let turnID = turn["id"] as? String else { return }
            if sideChats[threadID] != nil {
                sideChats[threadID]?.activeTurnID = turnID
                return
            }
            let clientMsg = threads[threadID]?.pendingClientMessageID
            threads[threadID]?.pendingClientMessageID = nil
            markTurnStarted(threadID: threadID, turnID: turnID, clientMessageID: clientMsg)

        case "turn/completed":
            guard !threadID.isEmpty, let turn = params["turn"] as? [String: Any], let turnID = turn["id"] as? String else { return }
            flushDeltas(for: threadID)
            let status = ((turn["status"] as? String) ?? "completed").lowercased()
            if var side = sideChats.removeValue(forKey: threadID) {
                side.isStreaming = false
                if var trace = side.trace {
                    trace.markCompleted(status: Self.stepStatus(for: status), completedAtMs: Int64(Date().timeIntervalSince1970 * 1000))
                    side.trace = trace
                }
                let errorText = status == "failed" ? ((turn["error"] as? [String: Any])?["message"] as? String ?? "旁路问答执行失败") : nil
                onEvent?(.sideReply(
                    parentThreadID: side.parentThreadID,
                    reply: ChatSideChatReply(
                        parentThreadID: side.parentThreadID,
                        sideThreadID: threadID,
                        question: side.question,
                        answer: side.answer,
                        trace: side.trace,
                        isStreaming: false,
                        error: errorText
                    )
                ))
                Task { @MainActor [weak self] in
                    _ = try? await self?.connection?.call(method: "thread/unsubscribe", params: ["threadId": threadID])
                }
                return
            }

            var state = ensureThreadState(threadID)
            let completedMs = Self.parseInt64(turn["completedAt"]) ?? Int64(Date().timeIntervalSince1970 * 1000)
            if var trace = state.traces[turnID] {
                trace.markCompleted(status: Self.stepStatus(for: status), completedAtMs: completedMs)
                state.traces[turnID] = trace
                threads[threadID] = state
                onEvent?(.traceUpdated(threadID: threadID, trace: trace))
            }
            if state.activeTurnID == turnID {
                state.activeTurnID = nil
                state.settings.activeTurnID = nil
            }
            state.streamingAssistants.removeValue(forKey: turnID)
            state.archivedTraces.removeValue(forKey: turnID)
            threads[threadID] = state
            onEvent?(.turnCompleted(threadID: threadID, turnID: turnID, status: status, settings: state.settings))

            if state.subscribed {
                Task { @MainActor [weak self] in
                    await self?.afterOurTurnCompleted(threadID: threadID)
                }
            }

        case "item/started":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let item = params["item"] as? [String: Any] else { return }
            let startedMs = Self.parseInt64(params["startedAtMs"]) ?? Int64(Date().timeIntervalSince1970 * 1000)
            handleItemStarted(threadID: threadID, turnID: turnID, item: item, startedAtMs: startedMs)

        case "item/completed":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let item = params["item"] as? [String: Any] else { return }
            flushDeltas(for: threadID)
            let completedMs = Self.parseInt64(params["completedAtMs"]) ?? Int64(Date().timeIntervalSince1970 * 1000)
            handleItemCompleted(threadID: threadID, turnID: turnID, item: item, startedAtMs: nil, completedAtMs: completedMs)

        case "item/agentMessage/delta":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            let target = threads[threadID]?.itemTargets[itemID] ?? .finalMessage
            enqueueDelta(threadID: threadID, turnID: turnID, itemID: itemID, target: target, delta: delta)

        case "item/reasoning/summaryTextDelta":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            enqueueDelta(threadID: threadID, turnID: turnID, itemID: itemID, target: .reasoningSummary, delta: delta)

        case "item/reasoning/textDelta":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            enqueueDelta(threadID: threadID, turnID: turnID, itemID: itemID, target: .reasoningText, delta: delta)

        case "item/plan/delta":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            enqueueDelta(threadID: threadID, turnID: turnID, itemID: itemID, target: .plan, delta: delta)

        case "item/commandExecution/outputDelta":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let itemID = params["itemId"] as? String,
                  let delta = params["delta"] as? String, !delta.isEmpty else { return }
            enqueueDelta(threadID: threadID, turnID: turnID, itemID: itemID, target: .commandOutput, delta: delta)

        case "item/fileChange/patchUpdated":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let changes = params["changes"] as? [[String: Any]], !changes.isEmpty else { return }
            var state = ensureThreadState(threadID)
            var map = state.filePatches[turnID] ?? [:]
            for change in changes {
                let path = (change["path"] as? String) ?? ""
                let diff = (change["diff"] as? String) ?? ""
                if !path.isEmpty, !diff.isEmpty {
                    map[path] = diff
                }
            }
            state.filePatches[turnID] = map
            let combined = map.keys.sorted().compactMap { map[$0] }.joined(separator: "\n")
            guard !combined.isEmpty else {
                threads[threadID] = state
                return
            }
            let rev = (state.patchRevisions[turnID] ?? 0) + 1
            state.patchRevisions[turnID] = rev
            threads[threadID] = state
            let patch = StudioTurnPatch(text: combined, revision: rev)
            try? patch.save(thread: threadID, turn: turnID)
            onEvent?(.changes(threadID: threadID, turnID: turnID, patch: patch))

        case "turn/diff/updated":
            guard !threadID.isEmpty,
                  let turnID = params["turnId"] as? String,
                  let diff = params["diff"] as? String, !diff.isEmpty else { return }
            var state = ensureThreadState(threadID)
            let rev = (state.patchRevisions[turnID] ?? 0) + 1
            state.patchRevisions[turnID] = rev
            threads[threadID] = state
            let patch = StudioTurnPatch(text: diff, revision: rev)
            try? patch.save(thread: threadID, turn: turnID)
            onEvent?(.changes(threadID: threadID, turnID: turnID, patch: patch))

        case "thread/queue/changed":
            guard !threadID.isEmpty else { return }
            Task { @MainActor [weak self] in
                await self?.refreshQueue(threadID: threadID)
            }

        case "thread/settings/updated":
            guard !threadID.isEmpty, let rawSettings = params["threadSettings"] as? [String: Any] else { return }
            var state = ensureThreadState(threadID)
            state.settings = parseThreadSettings(from: rawSettings, fallback: state.settings, cwd: state.cwd, ownerKind: state.ownerKind)
            threads[threadID] = state
            onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))

        case "thread/goal/updated":
            guard !threadID.isEmpty, let goal = params["goal"] as? [String: Any] else { return }
            var state = ensureThreadState(threadID)
            state.settings.goalText = goal["objective"] as? String
            state.settings.goalStatus = goal["status"] as? String
            threads[threadID] = state
            onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))

        case "thread/goal/cleared":
            guard !threadID.isEmpty else { return }
            var state = ensureThreadState(threadID)
            state.settings.goalText = nil
            state.settings.goalStatus = nil
            threads[threadID] = state
            onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))

        case "serverRequest/resolved":
            if let rawReqID = params["requestId"] {
                let key = Self.stringifyRawID(rawReqID)
                if let match = pendingApprovals.values.first(where: { $0.rpcKey == key }) {
                    pendingApprovals.removeValue(forKey: match.id)
                    onEvent?(.approvalClosed(threadID: match.threadID, approvalID: match.id))
                }
            }

        case "error":
            guard !threadID.isEmpty else { return }
            let willRetry = (params["willRetry"] as? Bool) ?? false
            if !willRetry, let err = params["error"] as? [String: Any], let msg = err["message"] as? String, !msg.isEmpty {
                onEvent?(.notice(threadID: threadID, text: "Codex 执行异常：\(msg)"))
            }

        default:
            break
        }
    }

    // MARK: - Item & Stream Handling

    private func handleItemStarted(threadID: String, turnID: String, item: [String: Any], startedAtMs: Int64) {
        let rawType = (item["type"] as? String ?? "").lowercased()
        let itemID = (item["id"] as? String) ?? (item["call_id"] as? String) ?? UUID().uuidString

        if rawType == "agentmessage" || rawType == "agent_message" {
            let phase = (item["phase"] as? String)?.lowercased()
            let target: ChatStreamDeltaPayload.Target = (phase == "commentary") ? .commentary : .finalMessage
            var state = ensureThreadState(threadID)
            state.itemTargets[itemID] = target
            state.itemMeta[itemID] = ItemMeta(title: nil, cwd: nil, startedAtMs: startedAtMs)
            let closedTrace = closeActiveTraceSegmentIfNeeded(threadID: threadID, turnID: turnID, state: &state, completedAtMs: startedAtMs)
            _ = sequenceForAssistantItem(state: &state, turnID: turnID, itemID: itemID)
            threads[threadID] = state
            if let closedTrace {
                onEvent?(.traceUpdated(threadID: threadID, trace: closedTrace))
            }
        }

        let normalized = CodexItemNormalizer.normalize(item, defaultStatus: .running, fallbackStartedAtMs: startedAtMs)
        switch normalized.kind {
        case .traceStep(let step):
            if var side = sideChats[threadID] {
                var trace = side.trace ?? ChatTurnTrace(turnID: turnID, startedAtMs: startedAtMs)
                trace.upsertStep(step)
                side.trace = trace
                sideChats[threadID] = side
                emitSideReply(side)
                return
            }
            var state = ensureThreadState(threadID)
            state.itemMeta[step.id] = ItemMeta(title: step.title, cwd: step.cwd, startedAtMs: step.startedAtMs ?? startedAtMs)
            var trace = ensureActiveTrace(state: &state, turnID: turnID, startedAtMs: startedAtMs)
            trace.upsertStep(step)
            state.traces[turnID] = trace
            threads[threadID] = state
            onEvent?(.traceUpdated(threadID: threadID, trace: trace))
        default:
            break
        }
    }

    private func handleItemCompleted(
        threadID: String,
        turnID: String,
        item: [String: Any],
        startedAtMs: Int64?,
        completedAtMs: Int64
    ) {
        let normalized = CodexItemNormalizer.normalize(
            item,
            defaultStatus: .completed,
            fallbackStartedAtMs: startedAtMs,
            fallbackCompletedAtMs: completedAtMs
        )
        switch normalized.kind {
        case .commentaryMessage(let itemID, let text):
            if sideChats[threadID] != nil { return }
            var state = ensureThreadState(threadID)
            let closedTrace = closeActiveTraceSegmentIfNeeded(threadID: threadID, turnID: turnID, state: &state, completedAtMs: completedAtMs)
            let seq = sequenceForAssistantItem(state: &state, turnID: turnID, itemID: itemID)
            state.streamingAssistants[turnID]?.removeAll { $0.itemID == itemID }
            threads[threadID] = state
            if let closedTrace {
                onEvent?(.traceUpdated(threadID: threadID, trace: closedTrace))
            }
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onEvent?(.assistantFinal(threadID: threadID, turnID: turnID, itemID: itemID, text: text, turnSequence: seq, isCommentary: true))
            }

        case .finalAssistantMessage(let itemID, let text):
            if var side = sideChats[threadID] {
                if !text.isEmpty { side.answer = text }
                side.trace?.hasFinalAnswer = true
                sideChats[threadID] = side
                emitSideReply(side)
                return
            }
            var state = ensureThreadState(threadID)
            let closedTrace = closeActiveTraceSegmentIfNeeded(threadID: threadID, turnID: turnID, state: &state, completedAtMs: completedAtMs)
            let seq = sequenceForAssistantItem(state: &state, turnID: turnID, itemID: itemID)
            state.streamingAssistants[turnID]?.removeAll { $0.itemID == itemID }
            threads[threadID] = state
            if let closedTrace {
                onEvent?(.traceUpdated(threadID: threadID, trace: closedTrace))
            }
            if !text.isEmpty {
                onEvent?(.assistantFinal(threadID: threadID, turnID: turnID, itemID: itemID, text: text, turnSequence: seq, isCommentary: false))
            }

        case .traceStep(let step):
            if var side = sideChats[threadID] {
                var trace = side.trace ?? ChatTurnTrace(turnID: turnID, startedAtMs: step.startedAtMs ?? completedAtMs)
                trace.upsertStep(step)
                side.trace = trace
                sideChats[threadID] = side
                emitSideReply(side)
                return
            }
            var state = ensureThreadState(threadID)
            var trace = ensureActiveTrace(state: &state, turnID: turnID, startedAtMs: step.startedAtMs ?? completedAtMs)
            trace.upsertStep(step)
            state.traces[turnID] = trace
            threads[threadID] = state
            onEvent?(.traceUpdated(threadID: threadID, trace: trace))

        case .userMessage(let text, let clientID, let imageNames):
            guard sideChats[threadID] == nil else { return }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty || !imageNames.isEmpty else { return }
            var state = ensureThreadState(threadID)
            if let clientID, state.submittedClientIDs.contains(clientID) {
                return
            }
            let dedupKey = clientID?.uuidString ?? "\(turnID):\(trimmed):\(imageNames.joined(separator: ","))"
            guard state.emittedUserMessageKeys.insert(dedupKey).inserted else { return }
            threads[threadID] = state
            onEvent?(.userMessage(threadID: threadID, turnID: turnID, clientMessageID: clientID, text: text, imageNames: imageNames))

        case .ignored:
            break
        }
    }

    private func enqueueDelta(
        threadID: String,
        turnID: String,
        itemID: String,
        target: ChatStreamDeltaPayload.Target,
        delta: String
    ) {
        let key = DeltaKey(threadID: threadID, turnID: turnID, itemID: itemID, target: target)
        if deltaBuffer[key] == nil {
            deltaOrder.append(key)
            deltaBuffer[key] = delta
        } else {
            deltaBuffer[key, default: ""] += delta
        }
        pendingDeltaBytes += delta.utf8.count
        if pendingDeltaBytes >= Self.deltaBatchByteLimit {
            flushDeltas(for: nil)
        } else if deltaFlushTask == nil {
            deltaFlushTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: Self.deltaBatchIntervalNs)
                self?.flushDeltas(for: nil)
            }
        }
    }

    private func flushDeltas(for onlyThreadID: String?) {
        if onlyThreadID == nil {
            deltaFlushTask?.cancel()
            deltaFlushTask = nil
        }
        let keysToFlush: [DeltaKey]
        if let onlyThreadID {
            keysToFlush = deltaOrder.filter { $0.threadID == onlyThreadID }
            deltaOrder.removeAll { $0.threadID == onlyThreadID }
        } else {
            keysToFlush = deltaOrder
            deltaOrder.removeAll()
            pendingDeltaBytes = 0
        }

        for key in keysToFlush {
            guard let chunk = deltaBuffer.removeValue(forKey: key), !chunk.isEmpty else { continue }
            if onlyThreadID != nil {
                pendingDeltaBytes = max(0, pendingDeltaBytes - chunk.utf8.count)
            }
            if var side = sideChats[key.threadID] {
                if key.target == .finalMessage {
                    side.answer += chunk
                    side.trace?.hasFinalAnswer = true
                } else {
                    var trace = side.trace ?? ChatTurnTrace(turnID: key.turnID, startedAtMs: Int64(Date().timeIntervalSince1970 * 1000))
                    let payload = ChatStreamDeltaPayload(
                        turnID: key.turnID,
                        itemID: key.itemID,
                        seq: trace.revision + 1,
                        target: key.target,
                        delta: chunk
                    )
                    trace.applyDelta(payload)
                    side.trace = trace
                }
                sideChats[key.threadID] = side
                emitSideReply(side)
                continue
            }

            var state = ensureThreadState(key.threadID)
            let seq = (state.turnDeltaSeq[key.turnID] ?? 0) + 1
            state.turnDeltaSeq[key.turnID] = seq
            let meta = state.itemMeta[key.itemID]
            let nowMs = meta?.startedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000)
            var payload = ChatStreamDeltaPayload(
                turnID: key.turnID,
                itemID: key.itemID,
                seq: seq,
                target: key.target,
                delta: chunk,
                title: meta?.title,
                cwd: meta?.cwd,
                startedAtMs: nowMs
            )
            if key.target == .finalMessage || key.target == .commentary {
                let closedTrace = closeActiveTraceSegmentIfNeeded(threadID: key.threadID, turnID: key.turnID, state: &state, completedAtMs: nowMs)
                let turnSeq = sequenceForAssistantItem(state: &state, turnID: key.turnID, itemID: key.itemID)
                payload.turnSequence = turnSeq
                var list = state.streamingAssistants[key.turnID] ?? []
                if let idx = list.firstIndex(where: { $0.itemID == key.itemID }) {
                    list[idx].text += chunk
                } else {
                    list.append(StreamingAssistantEntry(
                        itemID: key.itemID,
                        text: chunk,
                        turnSequence: turnSeq,
                        isCommentary: key.target == .commentary
                    ))
                }
                state.streamingAssistants[key.turnID] = list
                threads[key.threadID] = state
                if let closedTrace {
                    onEvent?(.traceUpdated(threadID: key.threadID, trace: closedTrace))
                }
                onEvent?(.streamDelta(threadID: key.threadID, payload: payload))
            } else {
                var trace = ensureActiveTrace(state: &state, turnID: key.turnID, startedAtMs: payload.startedAtMs)
                trace.applyDelta(payload)
                payload.segmentIndex = trace.segmentIndex
                payload.turnSequence = trace.turnSequence
                state.traces[key.turnID] = trace
                threads[key.threadID] = state
                onEvent?(.streamDelta(threadID: key.threadID, payload: payload))
            }
        }
    }

    // MARK: - Lock-Free Release & External Watcher

    private func afterOurTurnCompleted(threadID: String) async {
        await refreshQueue(threadID: threadID)
        guard let state = threads[threadID], state.subscribed else { return }
        if state.queue.isEmpty {
            await unsubscribeIfIdle(threadID: threadID)
            return
        }
        threads[threadID]?.fallbackQueueStartTask?.cancel()
        threads[threadID]?.fallbackQueueStartTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self,
                  let current = self.threads[threadID],
                  current.subscribed,
                  current.activeTurnID == nil,
                  let next = current.queue.first else { return }
            _ = try? await self.connection?.call(
                method: "thread/queue/start",
                params: [
                    "threadId": threadID,
                    "queuedSubmissionId": next.id
                ]
            )
        }
    }

    private func unsubscribeIfIdle(threadID: String) async {
        guard let state = threads[threadID], state.subscribed, state.activeTurnID == nil else { return }
        threads[threadID]?.subscribed = false
        _ = try? await connection?.call(method: "thread/unsubscribe", params: ["threadId": threadID])
        startWatcherIfNeeded(for: threadID)
    }

    private func startWatcherIfNeeded(for threadID: String) {
        if threads[threadID]?.watcher != nil { return }
        guard let path = rolloutPathResolver(threadID) else { return }
        let watcher = RolloutTailWatcher(threadID: threadID, filePath: path, onEvent: { [weak self] event in
            Task { @MainActor [weak self] in
                self?.handleWatcherEvent(threadID: threadID, event: event)
            }
        })
        var state = ensureThreadState(threadID)
        state.watcher = watcher
        threads[threadID] = state
        watcher.start()
    }

    private func stopWatcher(for threadID: String) {
        threads[threadID]?.watcher?.stop()
        threads[threadID]?.watcher = nil
    }

    private func handleWatcherEvent(threadID: String, event: RolloutTailWatcher.Event) {
        guard threads[threadID]?.subscribed != true else { return }
        switch event {
        case .taskStarted(let turnID):
            markTurnStarted(threadID: threadID, turnID: turnID, clientMessageID: nil)
        case .itemStarted(let turnID, let item, let startedAtMs):
            handleItemStarted(
                threadID: threadID,
                turnID: turnID,
                item: item.value,
                startedAtMs: startedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000)
            )
        case .itemCompleted(let turnID, let item, let startedAtMs, let completedAtMs):
            handleItemCompleted(
                threadID: threadID,
                turnID: turnID,
                item: item.value,
                startedAtMs: startedAtMs,
                completedAtMs: completedAtMs ?? Int64(Date().timeIntervalSince1970 * 1000)
            )
        case .taskComplete(let turnID, let status):
            var state = ensureThreadState(threadID)
            let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
            if var trace = state.traces[turnID] {
                trace.markCompleted(status: Self.stepStatus(for: status), completedAtMs: nowMs)
                state.traces[turnID] = trace
                threads[threadID] = state
                onEvent?(.traceUpdated(threadID: threadID, trace: trace))
            }
            state.activeTurnID = nil
            state.settings.activeTurnID = nil
            state.streamingAssistants.removeValue(forKey: turnID)
            state.archivedTraces.removeValue(forKey: turnID)
            threads[threadID] = state
            onEvent?(.turnCompleted(threadID: threadID, turnID: turnID, status: status, settings: state.settings))
            Task { @MainActor [weak self] in
                await self?.tryTakeoverQueuedAfterDesktopTurn(threadID: threadID)
            }
        case .settingsApplied(let settingsObj):
            var state = ensureThreadState(threadID)
            state.settings = parseThreadSettings(from: settingsObj.value, fallback: state.settings, cwd: state.cwd, ownerKind: state.ownerKind)
            threads[threadID] = state
            onEvent?(.settingsUpdated(threadID: threadID, settings: state.settings))
        }
    }

    private func tryTakeoverQueuedAfterDesktopTurn(threadID: String, initialDelayNs: UInt64 = 1_200_000_000) async {
        await refreshQueue(threadID: threadID)
        guard let state = threads[threadID], !state.subscribed, !state.queue.isEmpty else { return }
        if initialDelayNs > 0 {
            try? await Task.sleep(nanoseconds: initialDelayNs)
        }
        guard let current = threads[threadID], !current.subscribed, !current.queue.isEmpty else { return }
        guard !writerLockChecker(threadID) else { return }
        guard let conn = try? await ensureConnected(),
              let resumed = try? await conn.call(method: "thread/resume", params: ["threadId": threadID, "excludeTurns": true]) else {
            return
        }
        stopWatcher(for: threadID)
        var updated = ensureThreadState(threadID)
        updated.subscribed = true
        updated.ownerKind = "ours"
        updated.settings = parseThreadSettings(from: resumed, fallback: updated.settings, cwd: updated.cwd, ownerKind: "ours")
        threads[threadID] = updated
        onEvent?(.settingsUpdated(threadID: threadID, settings: updated.settings))
        if let first = updated.queue.first {
            _ = try? await conn.call(
                method: "thread/queue/start",
                params: [
                    "threadId": threadID,
                    "queuedSubmissionId": first.id
                ]
            )
        }
    }

    // MARK: - Helpers

    private func ensureThreadState(_ threadID: String, cwd: String? = nil) -> ThreadState {
        if var existing = threads[threadID] {
            if let cwd, existing.cwd == nil {
                existing.cwd = cwd
                existing.settings.cwd = cwd
                threads[threadID] = existing
            }
            return existing
        }
        let created = ThreadState(threadID: threadID, cwd: cwd)
        threads[threadID] = created
        return created
    }

    private func markTurnStarted(threadID: String, turnID: String, clientMessageID: UUID?) {
        var state = ensureThreadState(threadID)
        state.fallbackQueueStartTask?.cancel()
        state.fallbackQueueStartTask = nil
        state.activeTurnID = turnID
        state.settings.activeTurnID = turnID
        if state.turnNextSequence[turnID] == nil {
            state.turnNextSequence[turnID] = 1
        }
        if state.turnSegmentIndex[turnID] == nil {
            state.turnSegmentIndex[turnID] = 0
        }
        threads[threadID] = state
        onEvent?(.turnStarted(threadID: threadID, turnID: turnID, clientMessageID: clientMessageID, settings: state.settings))
    }

    private func allocateTurnSequence(state: inout ThreadState, turnID: String) -> Int {
        let seq = state.turnNextSequence[turnID] ?? 1
        state.turnNextSequence[turnID] = seq + 1
        return seq
    }

    private func sequenceForAssistantItem(state: inout ThreadState, turnID: String, itemID: String) -> Int {
        if let existing = state.itemSequences[itemID] {
            return existing
        }
        let seq = allocateTurnSequence(state: &state, turnID: turnID)
        state.itemSequences[itemID] = seq
        return seq
    }

    private func ensureActiveTrace(state: inout ThreadState, turnID: String, startedAtMs: Int64?) -> ChatTurnTrace {
        if let existing = state.traces[turnID] {
            return existing
        }
        let segIdx = state.turnSegmentIndex[turnID] ?? 0
        let seq = allocateTurnSequence(state: &state, turnID: turnID)
        let created = ChatTurnTrace(turnID: turnID, segmentIndex: segIdx, turnSequence: seq, startedAtMs: startedAtMs)
        state.traces[turnID] = created
        return created
    }

    private func closeActiveTraceSegmentIfNeeded(threadID: String, turnID: String, state: inout ThreadState, completedAtMs: Int64) -> ChatTurnTrace? {
        guard var trace = state.traces.removeValue(forKey: turnID), !trace.steps.isEmpty else {
            return nil
        }
        trace.hasFinalAnswer = true
        trace.markCompleted(status: .completed, completedAtMs: completedAtMs)
        state.archivedTraces[turnID, default: []].append(trace)
        state.turnSegmentIndex[turnID] = trace.segmentIndex + 1
        return trace
    }

    private func emitSideReply(_ side: SideChatState) {
        onEvent?(.sideReply(
            parentThreadID: side.parentThreadID,
            reply: ChatSideChatReply(
                parentThreadID: side.parentThreadID,
                sideThreadID: side.sideThreadID,
                question: side.question,
                answer: side.answer,
                trace: side.trace,
                isStreaming: side.isStreaming
            )
        ))
    }

    private func parseThreadSettings(
        from raw: [String: Any],
        fallback: ChatThreadLiveSettings,
        cwd: String?,
        ownerKind: String
    ) -> ChatThreadLiveSettings {
        var result = fallback
        result.ownerKind = ownerKind
        if let resolvedCwd = (raw["cwd"] as? String) ?? cwd {
            result.cwd = resolvedCwd
        }
        if let model = raw["model"] as? String, !model.isEmpty {
            result.model = model
        }
        if let effort = (raw["effort"] as? String) ?? (raw["reasoningEffort"] as? String) ?? (raw["reasoning_effort"] as? String), !effort.isEmpty {
            result.effort = effort
        }
        if let approval = (raw["approvalPolicy"] as? String) ?? (raw["approval_policy"] as? String) {
            result.approvalPolicy = approval
        } else if raw["approvalPolicy"] is [String: Any] || raw["approval_policy"] is [String: Any] {
            result.approvalPolicy = "granular"
        }
        if let activeProfile = raw["activePermissionProfile"] as? [String: Any], let id = activeProfile["id"] as? String {
            result.permissionsProfile = id
        }
        if let sandbox = (raw["sandboxPolicy"] as? [String: Any]) ?? (raw["sandbox_policy"] as? [String: Any]) ?? (raw["sandbox"] as? [String: Any]),
           let kind = sandbox["type"] as? String {
            switch kind {
            case "readOnly": result.sandboxMode = "read-only"
            case "workspaceWrite": result.sandboxMode = "workspace-write"
            case "dangerFullAccess": result.sandboxMode = "danger-full-access"
            default: result.sandboxMode = kind
            }
        }
        if let collab = (raw["collaborationMode"] as? [String: Any]) ?? (raw["collaboration_mode"] as? [String: Any]),
           let mode = collab["mode"] as? String {
            result.collaborationMode = mode
            if let nested = collab["settings"] as? [String: Any] {
                if let m = nested["model"] as? String, !m.isEmpty { result.model = m }
                if let e = (nested["reasoning_effort"] as? String) ?? (nested["reasoningEffort"] as? String), !e.isEmpty { result.effort = e }
            }
        }
        return result
    }

    private static func buildDecisionOptions(from raw: Any?) -> ([ChatApproval.DecisionOption], [String: RPCValue]) {
        guard let list = raw as? [Any], !list.isEmpty else {
            return (
                [
                    .init(id: "accept", label: "本次允许"),
                    .init(id: "acceptForSession", label: "本会话允许"),
                    .init(id: "decline", label: "拒绝", destructive: true)
                ],
                [
                    "accept": RPCValue(value: "accept"),
                    "acceptForSession": RPCValue(value: "acceptForSession"),
                    "decline": RPCValue(value: "decline")
                ]
            )
        }
        var options: [ChatApproval.DecisionOption] = []
        var map: [String: RPCValue] = [:]
        for (index, item) in list.enumerated() {
            if let str = item as? String {
                let label: String
                let destructive: Bool
                switch str {
                case "accept":
                    label = "本次允许"; destructive = false
                case "acceptForSession":
                    label = "本会话允许"; destructive = false
                case "decline":
                    label = "拒绝"; destructive = true
                case "cancel":
                    label = "取消"; destructive = true
                default:
                    label = str; destructive = false
                }
                options.append(.init(id: str, label: label, destructive: destructive))
                map[str] = RPCValue(value: str)
            } else if let dict = item as? [String: Any] {
                let key = dict.keys.first ?? "custom_\(index)"
                let optionID = "\(key)_\(index)"
                let label: String
                switch key {
                case "acceptWithExecpolicyAmendment": label = "始终允许此类命令"
                case "applyNetworkPolicyAmendment": label = "允许并更新网络策略"
                default: label = "允许（高级规则）"
                }
                options.append(.init(id: optionID, label: label, destructive: false))
                map[optionID] = RPCValue(value: dict)
            }
        }
        return (options, map)
    }

    private static func extractInputPreview(_ raw: Any?) -> String {
        guard let items = raw as? [[String: Any]] else { return "" }
        let texts = items.compactMap { entry -> String? in
            let type = (entry["type"] as? String)?.lowercased() ?? ""
            if type == "text" { return entry["text"] as? String }
            if type == "localimage" || type == "image" { return "[图片]" }
            if type == "localaudio" || type == "audio" { return "[音频]" }
            return nil
        }
        let joined = texts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? "待发消息" : joined
    }

    private static func stepStatus(for turnStatus: String) -> ChatTraceStepStatus {
        switch turnStatus.lowercased() {
        case "failed", "error": return .failed
        case "interrupted", "cancelled", "canceled": return .interrupted
        default: return .completed
        }
    }

    private static func parseInt64(_ raw: Any?) -> Int64? {
        if let v = raw as? Int64 { return v }
        if let v = raw as? Int { return Int64(v) }
        if let v = raw as? Double { return Int64(v) }
        if let v = raw as? NSNumber { return v.int64Value }
        return nil
    }

    private static func stringifyRawID(_ raw: Any) -> String {
        if let i = raw as? Int { return String(i) }
        if let n = raw as? NSNumber { return n.stringValue }
        if let s = raw as? String { return s }
        return String(describing: raw)
    }
}
