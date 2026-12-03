import Foundation
import SwiftUI

enum ChatTraceStepKind: String, Codable, Equatable, Hashable, Sendable {
    case reasoning
    case commentary
    case plan
    case commandExecution
    case fileChange
    case mcpToolCall
    case dynamicToolCall
    case webSearch
    case collabAgent
    case review
    case compaction

    var symbolName: String {
        switch self {
        case .reasoning: return "brain"
        case .commentary: return "text.bubble"
        case .plan: return "checklist"
        case .commandExecution: return "terminal"
        case .fileChange: return "doc.badge.gearshape"
        case .mcpToolCall, .dynamicToolCall: return "puzzlepiece.extension"
        case .webSearch: return "globe"
        case .collabAgent: return "person.2.wave.2"
        case .review: return "eye"
        case .compaction: return "arrow.down.right.and.arrow.up.left"
        }
    }

    var defaultLabel: String {
        switch self {
        case .reasoning: return "思考过程"
        case .commentary: return "阶段播报"
        case .plan: return "执行计划"
        case .commandExecution: return "执行命令"
        case .fileChange: return "修改文件"
        case .mcpToolCall: return "MCP 工具"
        case .dynamicToolCall: return "工具调用"
        case .webSearch: return "网页检索"
        case .collabAgent: return "协作子代理"
        case .review: return "代码审查"
        case .compaction: return "压缩上下文"
        }
    }

    var isToolStep: Bool {
        switch self {
        case .commandExecution, .fileChange, .mcpToolCall, .dynamicToolCall, .webSearch, .collabAgent, .review, .compaction:
            return true
        case .reasoning, .commentary, .plan:
            return false
        }
    }
}

enum ChatTraceStepStatus: String, Codable, Equatable, Hashable, Sendable {
    case running
    case completed
    case failed
    case interrupted
}

struct ChatTraceStep: Codable, Identifiable, Equatable, Sendable {
    static let maxOutputUTF8Bytes = 24 * 1024

    var id: String
    var kind: ChatTraceStepKind
    var status: ChatTraceStepStatus
    var title: String
    var detail: String
    var cwd: String?
    var exitCode: Int?
    var durationMs: Int64?
    var startedAtMs: Int64?
    var completedAtMs: Int64?

    init(
        id: String,
        kind: ChatTraceStepKind,
        status: ChatTraceStepStatus = .running,
        title: String = "",
        detail: String = "",
        cwd: String? = nil,
        exitCode: Int? = nil,
        durationMs: Int64? = nil,
        startedAtMs: Int64? = nil,
        completedAtMs: Int64? = nil
    ) {
        self.id = id
        self.kind = kind
        self.status = status
        self.title = title
        self.detail = Self.trimOutput(detail)
        self.cwd = cwd
        self.exitCode = exitCode
        self.durationMs = durationMs
        self.startedAtMs = startedAtMs
        self.completedAtMs = completedAtMs
    }

    static func trimOutput(_ text: String) -> String {
        guard text.utf8.count > maxOutputUTF8Bytes else { return text }
        let suffixBytes = text.utf8.suffix(maxOutputUTF8Bytes)
        let tail = String(decoding: suffixBytes, as: UTF8.self)
        return "…（已省略较早输出）\n" + tail
    }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        let firstDetailLine = detail
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !firstDetailLine.isEmpty {
            return String(firstDetailLine.replacingOccurrences(of: "**", with: "").prefix(72))
        }
        return kind.defaultLabel
    }

    var durationText: String? {
        let resolvedMs: Int64? = {
            if let durationMs, durationMs > 0 { return durationMs }
            if let start = startedAtMs, let end = completedAtMs, end > start { return end - start }
            return nil
        }()
        guard let ms = resolvedMs else { return nil }
        if ms < 1_000 { return "\(ms)ms" }
        let seconds = Double(ms) / 1_000.0
        if seconds < 60 { return String(format: "%.1fs", seconds) }
        let mins = Int(seconds) / 60
        let secs = Int(seconds) % 60
        return "\(mins)m \(secs)s"
    }
}

struct ChatTurnTrace: Codable, Equatable, Sendable {
    var turnID: String
    var steps: [ChatTraceStep]
    var startedAtMs: Int64?
    var completedAtMs: Int64?
    var turnStatus: ChatTraceStepStatus
    var hasFinalAnswer: Bool
    var revision: Int

    init(
        turnID: String,
        steps: [ChatTraceStep] = [],
        startedAtMs: Int64? = nil,
        completedAtMs: Int64? = nil,
        turnStatus: ChatTraceStepStatus = .running,
        hasFinalAnswer: Bool = false,
        revision: Int = 0
    ) {
        self.turnID = turnID
        self.steps = steps
        self.startedAtMs = startedAtMs
        self.completedAtMs = completedAtMs
        self.turnStatus = turnStatus
        self.hasFinalAnswer = hasFinalAnswer
        self.revision = revision
    }

    var collapsedByDefault: Bool {
        hasFinalAnswer || turnStatus != .running
    }

    var toolStepCount: Int {
        steps.filter(\.kind.isToolStep).count
    }

    var reasoningCount: Int {
        steps.filter { $0.kind == .reasoning }.count
    }

    var totalDurationText: String? {
        if let start = startedAtMs, let end = completedAtMs, end >= start {
            let sec = max(1, Int(round(Double(end - start) / 1_000.0)))
            return sec < 60 ? "\(sec)s" : "\(sec / 60)m \(sec % 60)s"
        }
        let summed = steps.compactMap(\.durationMs).reduce(0, +)
        if summed >= 500 {
            let sec = max(1, Int(round(Double(summed) / 1_000.0)))
            return sec < 60 ? "\(sec)s" : "\(sec / 60)m \(sec % 60)s"
        }
        return nil
    }

    var summaryTitle: String {
        let total = steps.count
        let tools = toolStepCount
        if !collapsedByDefault {
            if let running = steps.last(where: { $0.status == .running }) ?? steps.last {
                return "\(running.kind.defaultLabel)中 · \(max(1, total)) 步"
            }
            return "正在思考…"
        }
        let prefix: String
        switch turnStatus {
        case .interrupted:
            prefix = "已中断"
        case .failed:
            prefix = "执行未完成"
        case .running, .completed:
            if tools > 0 && reasoningCount > 0 {
                prefix = "已思考并执行 \(total) 步"
            } else if tools > 0 {
                prefix = "已执行 \(tools) 项工具操作"
            } else if total > 0 {
                prefix = "已完成思考（\(total) 步）"
            } else {
                prefix = "已完成处理"
            }
        }
        if turnStatus == .interrupted || turnStatus == .failed {
            let stepNote = total > 0 ? " · \(total) 步" : ""
            if let dur = totalDurationText { return "\(prefix)\(stepNote) · \(dur)" }
            return "\(prefix)\(stepNote)"
        }
        if let dur = totalDurationText {
            return "\(prefix) · 耗时 \(dur)"
        }
        return prefix
    }

    mutating func upsertStep(_ step: ChatTraceStep) {
        if startedAtMs == nil, let s = step.startedAtMs { startedAtMs = s }
        if let idx = steps.firstIndex(where: { $0.id == step.id }) {
            var merged = step
            if merged.startedAtMs == nil { merged.startedAtMs = steps[idx].startedAtMs }
            if merged.title.isEmpty { merged.title = steps[idx].title }
            if merged.detail.isEmpty && !steps[idx].detail.isEmpty { merged.detail = steps[idx].detail }
            if merged.cwd == nil { merged.cwd = steps[idx].cwd }
            steps[idx] = merged
        } else {
            steps.append(step)
        }
        revision &+= 1
    }

    mutating func applyDelta(_ payload: ChatStreamDeltaPayload) {
        if startedAtMs == nil, let s = payload.startedAtMs { startedAtMs = s }
        let kind: ChatTraceStepKind? = {
            switch payload.target {
            case .finalMessage: return nil
            case .reasoningSummary, .reasoningText: return .reasoning
            case .commentary: return .commentary
            case .plan: return .plan
            case .commandOutput: return .commandExecution
            case .filePatch: return .fileChange
            }
        }()
        guard let stepKind = kind else {
            if !payload.delta.isEmpty {
                hasFinalAnswer = true
                revision &+= 1
            }
            return
        }
        if let idx = steps.firstIndex(where: { $0.id == payload.itemID }) {
            var item = steps[idx]
            if let title = payload.title, !title.isEmpty, item.title.isEmpty {
                item.title = title
            }
            if let cwd = payload.cwd, item.cwd == nil {
                item.cwd = cwd
            }
            item.detail = ChatTraceStep.trimOutput(item.detail + payload.delta)
            steps[idx] = item
        } else {
            let created = ChatTraceStep(
                id: payload.itemID,
                kind: stepKind,
                status: .running,
                title: payload.title ?? "",
                detail: payload.delta,
                cwd: payload.cwd,
                startedAtMs: payload.startedAtMs
            )
            steps.append(created)
        }
        revision &+= 1
    }

    mutating func markCompleted(status: ChatTraceStepStatus, completedAtMs: Int64? = nil) {
        turnStatus = status
        if let completedAtMs { self.completedAtMs = completedAtMs }
        for idx in steps.indices where steps[idx].status == .running {
            steps[idx].status = status == .completed ? .completed : status
            if steps[idx].completedAtMs == nil { steps[idx].completedAtMs = completedAtMs }
        }
        revision &+= 1
    }
}

struct ChatStreamDeltaPayload: Codable, Equatable, Sendable {
    enum Target: String, Codable, Equatable, Sendable {
        case finalMessage
        case commentary
        case reasoningSummary
        case reasoningText
        case plan
        case commandOutput
        case filePatch
    }

    var turnID: String
    var itemID: String
    var seq: Int
    var target: Target
    var delta: String
    var title: String?
    var cwd: String?
    var startedAtMs: Int64?
}

struct ChatQueuedSubmissionItem: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var clientMessageID: String
    var text: String
}

struct ChatQueueActionRequest: Codable, Equatable, Sendable {
    enum Action: String, Codable, Equatable, Sendable {
        case list
        case add
        case update
        case delete
        case reorder
    }

    var action: Action
    var submissionID: String?
    var text: String?
    var orderedIDs: [String]?
    var clientMessageID: String?
}

struct ChatThreadLiveSettings: Codable, Equatable, Sendable {
    var threadID: String?
    var model: String?
    var effort: String?
    var approvalPolicy: String?
    var sandboxMode: String?
    var permissionsProfile: String?
    var collaborationMode: String?
    var cwd: String?
    var isWorktree: Bool = false
    var goalText: String?
    var goalStatus: String?
    var activeTurnID: String?
    var ownerKind: String?

    var isPlanMode: Bool {
        collaborationMode?.lowercased() == "plan"
    }
}

struct ChatSlashActionRequest: Codable, Equatable, Sendable {
    enum Command: String, Codable, Equatable, Sendable {
        case plan
        case goalSet
        case goalClear
        case compact
        case fork
        case side
        case review
        case takeover
        case createWorktree
    }

    var command: Command
    var argument: String?
    var baseBranch: String?
}

struct ChatSideChatReply: Codable, Equatable, Identifiable, Sendable {
    var id: String { sideThreadID.isEmpty ? question : sideThreadID }
    var parentThreadID: String
    var sideThreadID: String
    var question: String
    var answer: String
    var trace: ChatTurnTrace?
    var isStreaming: Bool
    var error: String?
}

struct ChatInlineReviewComment: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var filePath: String
    var startLine: Int
    var endLine: Int
    var snippet: String
    var comment: String

    static func buildReviewPrompt(_ comments: [ChatInlineReviewComment]) -> String {
        guard !comments.isEmpty else { return "" }
        var sections: [String] = ["请根据以下行级代码评审意见修改工作区对应实现："]
        for (idx, item) in comments.enumerated() {
            let lineRange = item.startLine == item.endLine ? "L\(item.startLine)" : "L\(item.startLine)-L\(item.endLine)"
            var block = "\(idx + 1). `\(item.filePath)` (\(lineRange))\n意见：\(item.comment)"
            let trimmedSnippet = item.snippet.trimmingCharacters(in: .newlines)
            if !trimmedSnippet.isEmpty {
                block += "\n对应代码：\n```\n\(trimmedSnippet)\n```"
            }
            sections.append(block)
        }
        return sections.joined(separator: "\n\n")
    }
}

enum CodexItemNormalizer {
    struct NormalizedItem: Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case userMessage(text: String, clientID: UUID?, imageNames: [String])
            case finalAssistantMessage(id: String, text: String)
            case traceStep(ChatTraceStep)
            case ignored
        }
        let kind: Kind
        let startedAtMs: Int64?
        let completedAtMs: Int64?
    }

    static func normalize(
        _ raw: [String: Any],
        defaultStatus: ChatTraceStepStatus = .completed,
        fallbackStartedAtMs: Int64? = nil,
        fallbackCompletedAtMs: Int64? = nil
    ) -> NormalizedItem {
        let rawType = (raw["type"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = rawType.lowercased()
        let itemID = (raw["id"] as? String) ?? (raw["call_id"] as? String) ?? UUID().uuidString
        let startedMs = parseMs(raw["startedAtMs"] ?? raw["started_at_ms"] ?? raw["createdAt"] ?? raw["created_at"]) ?? fallbackStartedAtMs
        let completedMs = parseMs(raw["completedAtMs"] ?? raw["completed_at_ms"] ?? raw["completedAt"] ?? raw["completed_at"]) ?? fallbackCompletedAtMs

        switch lowered {
        case "usermessage", "user_message":
            let content = raw["content"] as? [[String: Any]] ?? []
            let rawText = content
                .filter { ($0["type"] as? String)?.lowercased() == "text" || ($0["type"] as? String)?.lowercased() == "input_text" }
                .compactMap { $0["text"] as? String }
                .joined(separator: "\n")
            let images = content.compactMap { entry -> String? in
                switch (entry["type"] as? String)?.lowercased() {
                case "localimage", "local_image":
                    return (entry["path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? "图片"
                case "image", "input_image":
                    return "图片"
                default:
                    return nil
                }
            }
            let clientID = ((raw["clientId"] as? String) ?? (raw["client_id"] as? String)).flatMap(UUID.init(uuidString:))
            return NormalizedItem(kind: .userMessage(text: rawText, clientID: clientID, imageNames: images), startedAtMs: startedMs, completedAtMs: completedMs)

        case "agentmessage", "agent_message":
            let text = (raw["text"] as? String) ?? extractContentText(raw["content"])
            let phase = (raw["phase"] as? String)?.lowercased()
            if phase == "commentary" {
                guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    return NormalizedItem(kind: .ignored, startedAtMs: startedMs, completedAtMs: completedMs)
                }
                let step = ChatTraceStep(
                    id: itemID,
                    kind: .commentary,
                    status: defaultStatus,
                    title: "阶段播报",
                    detail: text,
                    startedAtMs: startedMs,
                    completedAtMs: completedMs
                )
                return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)
            }
            return NormalizedItem(kind: .finalAssistantMessage(id: itemID, text: text), startedAtMs: startedMs, completedAtMs: completedMs)

        case "reasoning":
            let summaries = extractStringList(raw["summary"] ?? raw["summary_text"])
            let contents = extractStringList(raw["content"] ?? raw["raw_content"])
            let combined = (!summaries.isEmpty ? summaries : contents).joined(separator: "\n\n")
            let firstLine = summaries.first?
                .components(separatedBy: .newlines)
                .first?
                .replacingOccurrences(of: "**", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let title = firstLine.isEmpty ? "思考过程" : String(firstLine.prefix(64))
            let step = ChatTraceStep(
                id: itemID,
                kind: .reasoning,
                status: defaultStatus,
                title: title,
                detail: combined,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "plan":
            let text = (raw["text"] as? String) ?? ""
            let step = ChatTraceStep(
                id: itemID,
                kind: .plan,
                status: defaultStatus,
                title: "执行计划",
                detail: text,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "commandexecution", "command_execution":
            let command = (raw["command"] as? String) ?? extractCommandString(raw["command"])
            let cwd = raw["cwd"] as? String
            let output = (raw["aggregatedOutput"] as? String) ?? (raw["aggregated_output"] as? String) ?? ""
            let exitCode = (raw["exitCode"] as? Int) ?? (raw["exit_code"] as? Int)
            let durationMs = parseMs(raw["durationMs"] ?? raw["duration_ms"])
            let status = parseStepStatus(raw["status"], exitCode: exitCode, fallback: defaultStatus)
            let actionTitle = summarizeCommandActions(raw["commandActions"] ?? raw["command_actions"] ?? raw["parsed_cmd"]) ?? command
            let step = ChatTraceStep(
                id: itemID,
                kind: .commandExecution,
                status: status,
                title: actionTitle.isEmpty ? "执行命令" : String(actionTitle.prefix(96)),
                detail: command.isEmpty || output.hasPrefix("$ ") ? output : "$ \(command)\n\(output)".trimmingCharacters(in: .newlines),
                cwd: cwd,
                exitCode: exitCode,
                durationMs: durationMs,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "filechange", "file_change":
            let extracted = extractFileChanges(raw["changes"])
            let paths = extracted.map(\.path)
            let status = parseStepStatus(raw["status"], exitCode: nil, fallback: defaultStatus)
            let title: String
            if paths.count == 1, let first = paths.first {
                title = "修改 \((first as NSString).lastPathComponent)"
            } else if paths.count > 1 {
                title = "修改 \(paths.count) 个文件"
            } else {
                title = "应用代码变更"
            }
            var detailSections: [String] = []
            if !paths.isEmpty {
                detailSections.append(paths.map { "• \($0)" }.joined(separator: "\n"))
            }
            let diffs = extracted.compactMap { entry -> String? in
                guard let diff = entry.diff?.trimmingCharacters(in: .whitespacesAndNewlines), !diff.isEmpty else { return nil }
                return "--- \(entry.path)\n\(diff)"
            }
            if !diffs.isEmpty {
                let combinedDiff = diffs.joined(separator: "\n\n")
                detailSections.append(String(combinedDiff.prefix(2400)))
            }
            let detail = detailSections.joined(separator: "\n\n")
            let step = ChatTraceStep(
                id: itemID,
                kind: .fileChange,
                status: status,
                title: title,
                detail: detail,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "mcptoolcall", "mcp_tool_call":
            let server = (raw["server"] as? String) ?? "MCP"
            let tool = (raw["tool"] as? String) ?? "tool"
            let durationMs = parseMs(raw["durationMs"] ?? raw["duration_ms"])
            let hasError = raw["error"] != nil && !(raw["error"] is NSNull)
            let status = hasError ? .failed : parseStepStatus(raw["status"], exitCode: nil, fallback: defaultStatus)
            let argsSummary = summarizeJSON(raw["arguments"])
            let errorSummary = summarizeJSON(raw["error"])
            let resultSummary = summarizeJSON(raw["result"])
            let detail = [argsSummary.isEmpty ? nil : "参数: \(argsSummary)", errorSummary.isEmpty ? nil : "错误: \(errorSummary)", resultSummary.isEmpty ? nil : resultSummary]
                .compactMap { $0 }
                .joined(separator: "\n")
            let step = ChatTraceStep(
                id: itemID,
                kind: .mcpToolCall,
                status: status,
                title: "\(server) · \(tool)",
                detail: detail,
                durationMs: durationMs,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "dynamictoolcall", "dynamic_tool_call":
            let ns = raw["namespace"] as? String
            let tool = (raw["tool"] as? String) ?? "tool"
            let durationMs = parseMs(raw["durationMs"] ?? raw["duration_ms"])
            let success = raw["success"] as? Bool
            let status: ChatTraceStepStatus = success == false ? .failed : parseStepStatus(raw["status"], exitCode: nil, fallback: defaultStatus)
            let label = ns.map { "\($0).\(tool)" } ?? tool
            let step = ChatTraceStep(
                id: itemID,
                kind: .dynamicToolCall,
                status: status,
                title: label,
                detail: summarizeJSON(raw["arguments"]),
                durationMs: durationMs,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "websearch", "web_search", "web_search_call":
            let query: String = {
                if let q = raw["query"] as? String, !q.isEmpty { return q }
                if let action = raw["action"] as? [String: Any] {
                    if let q = action["query"] as? String, !q.isEmpty { return q }
                    if let queries = action["queries"] as? [String], !queries.isEmpty { return queries.joined(separator: " | ") }
                }
                return ""
            }()
            let status = parseStepStatus(raw["status"], exitCode: nil, fallback: defaultStatus)
            let step = ChatTraceStep(
                id: itemID,
                kind: .webSearch,
                status: status,
                title: query.isEmpty ? "网页检索" : "搜索：\(String(query.prefix(64)))",
                detail: query,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "collabagenttoolcall", "collab_agent_tool_call", "subagentactivity", "sub_agent_activity":
            let tool = (raw["tool"] as? String) ?? (raw["kind"] as? String) ?? "子代理"
            let prompt = (raw["prompt"] as? String) ?? (raw["agentPath"] as? String) ?? ""
            let status = parseStepStatus(raw["status"], exitCode: nil, fallback: defaultStatus)
            let step = ChatTraceStep(
                id: itemID,
                kind: .collabAgent,
                status: status,
                title: "子代理 · \(tool)",
                detail: prompt,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "enteredreviewmode", "entered_review_mode", "exitedreviewmode", "exited_review_mode":
            let review = (raw["review"] as? String) ?? ""
            let step = ChatTraceStep(
                id: itemID,
                kind: .review,
                status: defaultStatus,
                title: lowered.contains("entered") ? "开始代码审查" : "完成代码审查",
                detail: review,
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        case "contextcompaction", "context_compaction":
            let step = ChatTraceStep(
                id: itemID,
                kind: .compaction,
                status: defaultStatus,
                title: "已自动压缩会话上下文",
                detail: "",
                startedAtMs: startedMs,
                completedAtMs: completedMs
            )
            return NormalizedItem(kind: .traceStep(step), startedAtMs: startedMs, completedAtMs: completedMs)

        default:
            return NormalizedItem(kind: .ignored, startedAtMs: startedMs, completedAtMs: completedMs)
        }
    }

    private static func parseStepStatus(_ raw: Any?, exitCode: Int?, fallback: ChatTraceStepStatus) -> ChatTraceStepStatus {
        if let str = (raw as? String)?.lowercased() {
            if ["inprogress", "in_progress", "running", "pending"].contains(str) { return .running }
            if ["failed", "error", "declined"].contains(str) { return .failed }
            if ["interrupted", "cancelled", "canceled", "aborted"].contains(str) { return .interrupted }
            if ["completed", "done", "succeeded", "applied"].contains(str) {
                if let exitCode, exitCode != 0 { return .failed }
                return .completed
            }
        }
        if let exitCode, exitCode != 0, fallback != .running { return .failed }
        return fallback
    }

    private static func parseMs(_ value: Any?) -> Int64? {
        if let i = value as? Int64 { return i }
        if let i = value as? Int { return Int64(i) }
        if let d = value as? Double { return Int64(d) }
        if let n = value as? NSNumber { return n.int64Value }
        return nil
    }

    private static func extractStringList(_ value: Any?) -> [String] {
        if let arr = value as? [String] { return arr.filter { !$0.isEmpty } }
        if let arr = value as? [[String: Any]] {
            return arr.compactMap { ($0["text"] as? String) ?? ($0["summary_text"] as? String) }.filter { !$0.isEmpty }
        }
        if let str = value as? String, !str.isEmpty { return [str] }
        return []
    }

    private static func extractContentText(_ value: Any?) -> String {
        if let str = value as? String { return str }
        if let arr = value as? [[String: Any]] {
            return arr.compactMap { ($0["text"] as? String) ?? ($0["output_text"] as? String) }.joined(separator: "\n")
        }
        return ""
    }

    private static func extractCommandString(_ value: Any?) -> String {
        if let arr = value as? [String] {
            if arr.count >= 3,
               ["/bin/zsh", "/bin/bash", "/bin/sh", "zsh", "bash", "sh"].contains(arr[0]),
               ["-lc", "-c"].contains(arr[1]) {
                return arr[2]
            }
            return arr.joined(separator: " ")
        }
        return ""
    }

    static func extractFileChanges(_ rawChanges: Any?) -> [(path: String, diff: String?)] {
        if let list = rawChanges as? [[String: Any]] {
            return list.compactMap { entry in
                guard let path = entry["path"] as? String, !path.isEmpty else { return nil }
                let diff = (entry["diff"] as? String) ?? (entry["unified_diff"] as? String) ?? (entry["unifiedDiff"] as? String)
                return (path: path, diff: diff)
            }
        }
        if let dict = rawChanges as? [String: Any] {
            return dict.keys.sorted().compactMap { path in
                guard !path.isEmpty else { return nil }
                let entry = dict[path] as? [String: Any]
                let diff = (entry?["unified_diff"] as? String)
                    ?? (entry?["unifiedDiff"] as? String)
                    ?? (entry?["diff"] as? String)
                return (path: path, diff: diff)
            }
        }
        return []
    }

    private static func summarizeCommandActions(_ value: Any?) -> String? {
        guard let actions = value as? [[String: Any]], !actions.isEmpty else { return nil }
        var labels: [String] = []
        for act in actions.prefix(3) {
            let type = (act["type"] as? String)?.lowercased() ?? ""
            switch type {
            case "read":
                if let path = act["path"] as? String { labels.append("读取 \((path as NSString).lastPathComponent)") }
            case "search":
                if let q = act["query"] as? String, !q.isEmpty { labels.append("搜索 \(q)") }
                else { labels.append("搜索代码") }
            case "listfiles", "list_files":
                labels.append("浏览目录")
            default:
                if let cmd = (act["command"] as? String) ?? (act["cmd"] as? String), !cmd.isEmpty { labels.append(cmd) }
            }
        }
        return labels.isEmpty ? nil : labels.joined(separator: " → ")
    }

    private static func summarizeJSON(_ value: Any?) -> String {
        guard let value, !(value is NSNull) else { return "" }
        if let str = value as? String { return String(str.prefix(600)) }
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else { return "" }
        return String(text.prefix(600))
    }
}

// MARK: - Shared SwiftUI Views for Turn Trace, Queue & Goal

struct ChatTurnTraceView: View {
    let trace: ChatTurnTrace
    let manualExpanded: Bool?
    let onToggle: () -> Void
    @State private var stepExpansionOverrides: [String: Bool] = [:]
    @Environment(\.colorScheme) private var scheme

    var isExpanded: Bool {
        manualExpanded ?? !trace.collapsedByDefault
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    statusIcon
                    Text(trace.summaryTitle)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(headerTextColor)
                        .lineLimit(1)
                    if !isExpanded, !trace.collapsedByDefault, let active = trace.steps.last {
                        Text("· \(active.displayTitle)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trace.summaryTitle)

            if isExpanded && !trace.steps.isEmpty {
                Divider().opacity(0.5)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(trace.steps) { step in
                        stepRow(step)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: 520, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 0.8)
        )
        .animation(.snappy(duration: 0.2), value: isExpanded)
    }

    @ViewBuilder private var statusIcon: some View {
        if !trace.collapsedByDefault && trace.turnStatus == .running {
            ProgressView()
                .controlSize(.small)
                .frame(width: 15, height: 15)
        } else {
            switch trace.turnStatus {
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
            case .interrupted:
                Image(systemName: "stop.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
            case .running, .completed:
                Image(systemName: trace.toolStepCount > 0 ? "bolt.horizontal.circle.fill" : "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor.opacity(0.85))
            }
        }
    }

    @ViewBuilder private func stepRow(_ step: ChatTraceStep) -> some View {
        let hasDetail = !step.detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let open = stepExpansionOverrides[step.id] ?? defaultStepExpanded(step)

        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard hasDetail else { return }
                stepExpansionOverrides[step.id] = !open
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 7) {
                    Image(systemName: step.kind.symbolName)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(stepTint(step))
                        .frame(width: 15)
                    Text(step.displayTitle)
                        .font(.system(size: 12.5, weight: step.kind == .commentary ? .regular : .medium, design: step.kind == .commandExecution ? .monospaced : .default))
                        .foregroundStyle(.primary)
                        .lineLimit(step.kind == .commentary ? 3 : 1)
                        .multilineTextAlignment(.leading)
                    Spacer(minLength: 4)
                    if step.status == .running {
                        ProgressView().controlSize(.mini)
                    } else if let exit = step.exitCode, exit != 0 {
                        Text("退出 \(exit)")
                            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.red)
                    }
                    if let dur = step.durationText {
                        Text(dur)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                    }
                    if hasDetail {
                        Image(systemName: open ? "chevron.up" : "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if open && hasDetail {
                if step.kind == .commandExecution || (step.kind == .fileChange && step.detail.contains("@@")) {
                    ScrollView(.vertical, showsIndicators: true) {
                        Text(verbatim: step.detail)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(Color.primary.opacity(0.88))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                            .padding(8)
                    }
                    .frame(maxHeight: 168)
                    .background(Color.black.opacity(scheme == .dark ? 0.35 : 0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 22)
                } else {
                    Text(step.detail)
                        .font(.system(size: step.kind == .commentary ? 12.5 : 12))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .padding(.leading, 22)
                }
            }
        }
    }

    private func defaultStepExpanded(_ step: ChatTraceStep) -> Bool {
        switch step.kind {
        case .reasoning, .commentary, .plan:
            return true
        default:
            if step.status == .failed {
                return true
            }
            if !trace.collapsedByDefault && (step.status == .running || step.id == trace.steps.last?.id) {
                return true
            }
            return false
        }
    }

    private func stepTint(_ step: ChatTraceStep) -> Color {
        switch step.status {
        case .failed: return .red
        case .interrupted: return .secondary
        case .running: return .accentColor
        case .completed: return .secondary
        }
    }

    private var headerTextColor: Color {
        trace.collapsedByDefault ? .secondary : .primary
    }

    private var cardBackground: Color {
        scheme == .dark ? Color.white.opacity(0.055) : Color.black.opacity(0.035)
    }

    private var borderColor: Color {
        scheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.08)
    }
}

struct ChatQueueStripView: View {
    let items: [ChatQueuedSubmissionItem]
    var onSteerItem: ((ChatQueuedSubmissionItem) -> Void)? = nil
    let onDeleteItem: (ChatQueuedSubmissionItem) -> Void
    let onMoveUp: ((Int) -> Void)?

    var body: some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Image(systemName: "tray.full")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("待发送（\(items.count)）")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                    HStack(spacing: 8) {
                        Text("\(index + 1).")
                            .font(.system(size: 11, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Text(item.text)
                            .font(.system(size: 12.5))
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if index > 0, let onMoveUp {
                            Button { onMoveUp(index) } label: {
                                Image(systemName: "arrow.up")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("上移队列消息")
                        }
                        Button { onDeleteItem(item) } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("撤回排队消息")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(.bar)
            .overlay(alignment: .top) { Divider() }
        }
    }
}

struct ChatThreadGoalBanner: View {
    let goalText: String
    let goalStatus: String?
    let isPlanMode: Bool
    let onClearGoal: (() -> Void)?
    let onExitPlan: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            if isPlanMode {
                Label("Plan 模式", systemImage: "map.fill")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.indigo)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.indigo.opacity(0.14), in: Capsule())
                if let onExitPlan {
                    Button("退出 Plan", action: onExitPlan)
                        .font(.system(size: 11))
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            if !goalText.isEmpty {
                Image(systemName: "target")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
                Text(goalText)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if let status = goalStatus, !status.isEmpty {
                    Text(status)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if let onClearGoal {
                    Button(action: onClearGoal) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            } else {
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}
