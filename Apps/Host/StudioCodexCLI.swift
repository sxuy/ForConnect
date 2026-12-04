import Foundation
import SQLite3
import Darwin

struct StudioCatalogProject {
    let name: String
    let directory: URL
    let catalogID: String?
}

struct StudioCatalogThread {
    let id: String
    let title: String
}

enum CodexUUIDTimestamp {
    static func milliseconds(from rawUUID: String) -> Int64? {
        let hex = rawUUID.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else { return nil }
        let versionIdx = hex.index(hex.startIndex, offsetBy: 12)
        guard hex[versionIdx] == "7" else { return nil }
        guard let ms = Int64(hex.prefix(12), radix: 16), ms > 1_577_836_800_000 else { return nil }
        return ms
    }
}

/// Only read Codex's local project and session metadata. Opening read-only also
/// prevents an absent database from being silently created during discovery.
struct StudioCodexCatalog {
    let home: URL
    static var defaultHome: URL {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex", isDirectory: true)
    }
    init(home: URL = StudioCodexCatalog.defaultHome) { self.home = home }

    private func rows(_ sql: String, _ args: [String] = []) throws -> [[String]] {
        let files = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        guard let file = files.compactMap({ url -> (Int, URL)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix("state_"), let n = Int(name.dropFirst(6)) else { return nil }
            return (n, url)
        }).max(by: { $0.0 < $1.0 })?.1 else { throw CocoaError(.fileNoSuchFile) }
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(db, 300)
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        for (i, value) in args.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var result: [[String]] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    func projects() throws -> [StudioCatalogProject] {
        var entries: [(String, String, String)] = []
        if let rows = try? rows("""
            SELECT p.id,p.name,r.path FROM projects p JOIN project_roots r ON p.id=r.project_id
            ORDER BY p.position,p.id,r.position
            """), !rows.isEmpty {
            entries = rows.map { ($0[0], $0[1], $0[2]) }
        }
        if let obj = desktopState() {
            let projects = obj["local-projects"] as? [String: [String: Any]] ?? [:]
            let order = obj["project-order"] as? [String] ?? []
            var all: [(String, String, String)] = []
            for key in order + projects.keys.filter({ !order.contains($0) }).sorted() {
                guard let item = projects[key], let paths = item["rootPaths"] as? [String] else { continue }
                for path in paths { all.append((key, item["name"] as? String ?? "", path)) }
            }
            for path in obj["electron-saved-workspace-roots"] as? [String] ?? [] { all.append(("", "", path)) }
            // The desktop sidebar can retain its own order after catalog IDs migrate to SQLite.
            entries = all + entries
        }
        var seen = Set<String>()
        return entries.compactMap { id, name, path in
            guard path.hasPrefix("/") else { return nil }
            let url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
            var directory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &directory), directory.boolValue,
                  seen.insert(url.path).inserted else { return nil }
            return StudioCatalogProject(name: name.isEmpty ? url.lastPathComponent : name, directory: url, catalogID: id)
        }
    }

    private func desktopState() -> [String: Any]? {
        guard let data = try? Data(contentsOf: home.appendingPathComponent(".codex-global-state.json")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private func titleExpression(for columns: Set<String>) -> String {
        if columns.contains("name") && columns.contains("first_user_message") {
            return "coalesce(nullif(name,''),nullif(title,''),nullif(first_user_message,''))"
        } else if columns.contains("name") {
            return "coalesce(nullif(name,''),nullif(title,''))"
        } else {
            return "nullif(title,'')"
        }
    }

    private func threadQueryClause(for project: StudioCatalogProject, columns: Set<String>, field: String) throws -> (whereSQL: String, args: [String], orderSQL: String) {
        let byProject = columns.contains("project_id")
        // Desktop may move a chat to another project without changing its cwd.
        let state = desktopState() ?? [:]
        let legacy = state["local-projects"] as? [String: [String: Any]] ?? [:]
        let rootProjectIDs = ((try? rows("SELECT project_id FROM project_roots WHERE path=?", [project.directory.path])) ?? []).compactMap { $0.first }
        let projectIDs = Set(rootProjectIDs + [project.catalogID ?? ""]).filter { !$0.isEmpty }
        let keys = Set(legacy.keys.filter { (legacy[$0]?["rootPaths"] as? [String])?.contains(project.directory.path) == true }).union(projectIDs)
        let assignments = state["thread-project-assignments"] as? [String: [String: String]] ?? [:]
        let included = assignments.keys.filter { keys.contains(assignments[$0]?["projectId"] ?? "-") }
        let excluded = Array(assignments.keys) + (state["projectless-thread-ids"] as? [String] ?? [])
        func json(_ ids: [String]) throws -> String { String(decoding: try JSONEncoder().encode(ids), as: UTF8.self) }
        let legacyMatch = "(id IN (SELECT value FROM json_each(?)) OR (cwd=? AND id NOT IN (SELECT value FROM json_each(?))))"
        let condition = byProject ? "(project_id IN (SELECT value FROM json_each(?)) OR (project_id IS NULL AND " + legacyMatch + "))" : legacyMatch
        let args = (byProject ? [try json(Array(projectIDs))] : []) + [try json(included), project.directory.path, try json(excluded)]
        var filters = ["archived=0", condition, "trim(coalesce(\(field),'')) != ''"]
        if columns.contains("attached_thread_parent_id") { filters.append("(attached_thread_parent_id IS NULL OR attached_thread_parent_id = '')") }
        if columns.contains("source") { filters.append("(source IS NULL OR source != 'exec')") }
        let order = columns.contains("updated_at_ms") ? "coalesce(updated_at_ms,updated_at*1000)" : "updated_at"
        return (filters.joined(separator: " AND "), args, order)
    }

    func threads(_ project: StudioCatalogProject, limit: Int = 3) throws -> [StudioCatalogThread] {
        let columns = Set(try rows("PRAGMA table_info(threads)").map { $0[1] })
        let field = titleExpression(for: columns)
        let query = try threadQueryClause(for: project, columns: columns, field: field)
        let result = try rows("SELECT id,\(field) FROM threads WHERE \(query.whereSQL) ORDER BY \(query.orderSQL) DESC,id DESC LIMIT \(max(1, limit))", query.args)
        return result.compactMap { row in
            guard UUID(uuidString: row[0]) != nil else { return nil }
            let title = row[1].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return StudioCatalogThread(id: row[0], title: title.isEmpty ? String(row[0].prefix(8)) : String(title.prefix(60)))
        }
    }

    private func rows(in databasePrefix: String, sql: String, args: [String] = []) throws -> [[String]] {
        let files = try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil)
        guard let file = files.compactMap({ url -> (Int, URL)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix(databasePrefix),
                  let n = Int(name.dropFirst(databasePrefix.count)) else { return nil }
            return (n, url)
        }).max(by: { $0.0 < $1.0 })?.1 else { throw CocoaError(.fileNoSuchFile) }
        var db: OpaquePointer?, stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt); sqlite3_close(db) }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(db, 300)
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { throw CocoaError(.fileReadCorruptFile) }
        for (i, value) in args.enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        var result: [[String]] = []
        var status = sqlite3_step(stmt)
        while status == SQLITE_ROW {
            result.append((0..<sqlite3_column_count(stmt)).map { sqlite3_column_text(stmt, $0).map { String(cString: $0) } ?? "" })
            status = sqlite3_step(stmt)
        }
        guard status == SQLITE_DONE else { throw CocoaError(.fileReadUnknown) }
        return result
    }

    func runningThreadIDs(inMemoryActive: Set<String> = []) -> Set<String> {
        var active = inMemoryActive
        if let dbRows = try? rows(
            in: "thread_history_",
            sql: "SELECT DISTINCT thread_id FROM thread_turns WHERE status = 'inProgress' AND completed_at IS NULL"
        ) {
            for row in dbRows {
                guard let tid = row.first, UUID(uuidString: tid) != nil else { continue }
                if inMemoryActive.contains(tid) || isThreadWriterFileLocked(tid) {
                    active.insert(tid)
                }
            }
        }
        return active
    }

    func sessionSummaries(
        _ project: StudioCatalogProject,
        limit: Int = 50,
        runningThreadIDs: Set<String>? = nil
    ) throws -> [CatalogSessionSummary] {
        let columns = Set(try rows("PRAGMA table_info(threads)").map { $0[1] })
        let field = titleExpression(for: columns)
        let query = try threadQueryClause(for: project, columns: columns, field: field)
        let updatedExpr = columns.contains("updated_at_ms")
            ? "coalesce(updated_at_ms, updated_at * 1000, 0)"
            : "coalesce(updated_at * 1000, 0)"
        let previewExpr = columns.contains("preview")
            ? "coalesce(nullif(preview,''), \(field), '')"
            : "coalesce(\(field), '')"
        let runningSet = runningThreadIDs ?? self.runningThreadIDs()
        let sql = "SELECT id, \(field), \(updatedExpr), \(previewExpr) FROM threads WHERE \(query.whereSQL) ORDER BY \(query.orderSQL) DESC, id DESC LIMIT \(max(1, limit))"
        let result = try rows(sql, query.args)
        return result.compactMap { row in
            guard row.count >= 4, UUID(uuidString: row[0]) != nil else { return nil }
            let id = row[0]
            let cleanTitle = row[1].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            let title = cleanTitle.isEmpty ? String(id.prefix(8)) : String(cleanTitle.prefix(60))
            let rawUpdated = Int64(row[2]) ?? 0
            let updatedAtMs = rawUpdated > 0 ? rawUpdated : (CodexUUIDTimestamp.milliseconds(from: id) ?? 0)
            let cleanPreview = row[3].split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            return CatalogSessionSummary(
                threadID: id,
                title: title,
                updatedAtMs: updatedAtMs,
                preview: String(cleanPreview.prefix(120)),
                isRunning: runningSet.contains(id)
            )
        }
    }

    func threadUpdatedAtMs(_ threadID: String) -> Int64? {
        guard UUID(uuidString: threadID) != nil,
              let columns = try? Set(rows("PRAGMA table_info(threads)").map { $0[1] }) else { return nil }
        let updatedExpr = columns.contains("updated_at_ms")
            ? "coalesce(updated_at_ms, updated_at * 1000, 0)"
            : "coalesce(updated_at * 1000, 0)"
        guard let row = (try? rows("SELECT \(updatedExpr) FROM threads WHERE id=? LIMIT 1", [threadID]))?.first,
              let value = row.first.flatMap({ Int64($0) }), value > 0 else { return nil }
        return value
    }

    func rolloutPath(for threadID: String) -> String? {
        guard UUID(uuidString: threadID) != nil else { return nil }
        if let row = (try? rows("SELECT rollout_path FROM threads WHERE id=? LIMIT 1", [threadID]))?.first,
           let path = row.first, !path.isEmpty, FileManager.default.fileExists(atPath: path) {
            return path
        }
        let sessionsRoot = home.appendingPathComponent("sessions", isDirectory: true)
        guard let enumerator = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        let suffix = "-\(threadID).jsonl"
        for case let url as URL in enumerator where url.lastPathComponent.hasSuffix(suffix) {
            return url.path
        }
        return nil
    }

    func isThreadWriterFileLocked(_ threadID: String) -> Bool {
        guard UUID(uuidString: threadID) != nil else { return false }
        let lockURL = home
            .appendingPathComponent("thread-writer-locks", isDirectory: true)
            .appendingPathComponent("\(threadID).lock")
        guard FileManager.default.fileExists(atPath: lockURL.path) else { return false }
        let fd = open(lockURL.path, O_RDONLY)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if flock(fd, LOCK_EX | LOCK_NB) == 0 {
            _ = flock(fd, LOCK_UN)
            return false
        }
        return errno == EWOULDBLOCK || errno == EAGAIN
    }
}

/// A single bound chat owns a shell. Evaluating each message in the same zsh
/// retains its directory, variables and functions. Child stdin is explicitly EOF.
final class StudioChatShell: @unchecked Sendable {
    private let child = Process(), input = Pipe(), output = Pipe()
    private let jobs = DispatchQueue(label: "org.forconnect.app.chat-shell")
    private let lock = NSLock()
    private var closed = false
    private var directory: URL
    var lastDirectory: URL { lock.withLock { directory } }

    init(directory: URL, helper: URL) throws {
        self.directory = directory
        child.executableURL = helper
        child.arguments = ["--im-exec", "/bin/zsh", "-f", "-s"]
        child.currentDirectoryURL = directory
        child.standardInput = input; child.standardOutput = output; child.standardError = output
        child.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
        try child.run()
        try? input.fileHandleForReading.close(); try? output.fileHandleForWriting.close()
    }
    func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }; closed = true
        if child.isRunning {
            let pid = child.processIdentifier
            if kill(-pid, SIGKILL) != 0 { kill(pid, SIGKILL) }
        }
    }
    func interrupt() {
        guard child.isRunning else { return }
        let pid = child.processIdentifier
        if kill(-pid, SIGINT) != 0 { kill(pid, SIGINT) }
    }
    deinit { close() }

    func executeDetailed(_ command: String, completion: @escaping @Sendable (_ output: String, _ exitCode: Int, _ cwd: String, _ alive: Bool) -> Void) {
        jobs.async { [self] in
            guard child.isRunning else { completion("命令行已退出。", 1, lastDirectory.path, false); return }
            let marker = UUID().uuidString
            let quoted = command.replacingOccurrences(of: "'", with: "'\\''")
            let script = "builtin eval '\(quoted)' </dev/null\nbuiltin printf '\\036\(marker):%d:%s\\037' $? \"$PWD\"\n"
            let delimiter = Data(("\u{1e}" + marker + ":").utf8)
            var pending = Data(), captured = Data(), clipped = false
            func append(_ data: Data) {
                let room = 32_000 - captured.count
                clipped = clipped || data.count > room
                if room > 0 { captured.append(data.prefix(room)) }
            }
            func formatOutput() -> String {
                let raw = String(decoding: captured, as: UTF8.self)
                return raw + (clipped ? "\n[输出超过 32KB 已截断]" : "")
            }
            do {
                try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
                while true {
                    if lock.withLock({ closed }) { completion(formatOutput(), 130, lastDirectory.path, false); return }
                    var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let polled = poll(&fd, 1, 250)
                    if polled == 0 && child.isRunning { continue }
                    if polled < 0 && errno == EINTR { continue }
                    guard polled > 0 else { break }
                    let bytes = output.fileHandleForReading.availableData
                    guard !bytes.isEmpty else { break }
                    pending.append(bytes)
                    if let start = pending.range(of: delimiter) {
                        if let end = pending[start.upperBound...].firstIndex(of: 31) {
                            append(Data(pending[..<start.lowerBound]))
                            let meta = String(decoding: pending[start.upperBound..<end], as: UTF8.self)
                            let parts = meta.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                            let code = parts.first.flatMap { Int($0) } ?? 0
                            let pwd = parts.count > 1 ? String(parts[1]) : lastDirectory.path
                            if !pwd.isEmpty { lock.withLock { directory = URL(fileURLWithPath: pwd) } }
                            completion(formatOutput(), code, pwd, true)
                            return
                        }
                    } else if pending.count > delimiter.count {
                        let count = pending.count - delimiter.count
                        append(Data(pending.prefix(count)))
                        pending.removeFirst(count)
                    }
                }
            } catch { }
            append(pending)
            close()
            completion(formatOutput(), 1, lastDirectory.path, false)
        }
    }

    func execute(_ command: String, completion: @escaping @Sendable (String, Bool) -> Void) {
        jobs.async { [self] in
            guard child.isRunning else { completion("命令行已退出。", false); return }
            let marker = UUID().uuidString
            let quoted = command.replacingOccurrences(of: "'", with: "'\\''")
            let script = "builtin eval '\(quoted)' </dev/null\nbuiltin printf '\\036\(marker):%d\\037' $?\n"
            let delimiter = Data(("\u{1e}" + marker + ":").utf8)
            var pending = Data(), captured = Data(), clipped = false
            func append(_ data: Data) {
                let room = 16000 - captured.count
                clipped = clipped || data.count > room
                captured.append(data.prefix(room))
            }
            func result(_ status: String) -> String {
                let output = String(decoding: captured, as: UTF8.self)
                return status + (output.isEmpty ? "" : "\n" + output) + (clipped ? "\n输出已截断。" : "")
            }
            do {
                try input.fileHandleForWriting.write(contentsOf: Data(script.utf8))
                while true {
                    if lock.withLock({ closed }) { completion("命令行已退出。", false); return }
                    var fd = pollfd(fd: output.fileHandleForReading.fileDescriptor, events: Int16(POLLIN), revents: 0)
                    let polled = poll(&fd, 1, 250)
                    if polled == 0 && child.isRunning { continue }
                    if polled < 0 && errno == EINTR { continue }
                    guard polled > 0 else { break }
                    let bytes = output.fileHandleForReading.availableData
                    guard !bytes.isEmpty else { break }
                    pending.append(bytes)
                    if let start = pending.range(of: delimiter) {
                        if let end = pending[start.upperBound...].firstIndex(of: 31) {
                            append(Data(pending[..<start.lowerBound]))
                            let code = String(decoding: pending[start.upperBound..<end], as: UTF8.self)
                            completion(result("退出码 " + code), true); return
                        }
                    } else if pending.count > delimiter.count {
                        let count = pending.count - delimiter.count
                        append(Data(pending.prefix(count))); pending.removeFirst(count)
                    }
                }
            } catch { }
            append(pending); close(); completion(result("命令行已退出。"), false)
        }
    }
}

typealias StudioCLIModel = CodexModelOption

enum StudioModelConfigError: LocalizedError {
    case emptyModel
    case unknownModel(String)
    case unsupportedEffort(model: String, effort: String)
    case invalidPermission, conflict

    var errorDescription: String? {
        switch self {
        case .emptyModel:
            return "请选择有效的模型名称。"
        case .unknownModel(let name):
            return "Mac Codex 中未找到模型「\(name)」。"
        case .unsupportedEffort(let model, let effort):
            return "模型 \(model) 不支持推理档位「\(effort)」。"
        case .invalidPermission:
            return "Mac 当前不允许选择这个权限配置。"
        case .conflict:
            return "Mac 上的配置已更改，请重新读取后再保存。"
        }
    }
}

struct StudioCLIQuestion {
    let id: String
    let text: String
    let choices: [String]
}

struct StudioCLIResult {
    var thread: String?
    var turnID: String?
    var text = ""
    var success = false
    var desktopBusy = false
    var desktopDelivery: StudioDesktopDelivery?
    var desktopNotice: String? { desktopDelivery?.message }
}

enum StudioDesktopDelivery {
    case submitted(queueID: String), uncertain, recorded

    var message: String {
        switch self {
        case .submitted: return "消息已提交给原会话。Codex 会在空闲时处理，回复会同步到这里。"
        case .uncertain: return "本次投递的回执尚未确认，请先刷新原会话查看结果。"
        case .recorded: return "Host 已记录此消息的投递尝试，请刷新原会话查看结果。"
        }
    }
}

private enum StudioWriterConflict: Error {
    case unfinished, retained, interrupted, unknown, waiting, unavailable, differentDirectory, missing

    var message: String {
        switch self {
        case .unfinished: return "此会话仍有尚未确认结束的轮次，请在本轮结束后再发送。"
        case .retained: return "上一轮已结束，Codex 仍持有此会话的写入权。"
        case .interrupted: return "上一轮已中断，桌面 Codex 仍持有会话并暂停接收消息。请在 Mac 恢复原会话后重试。"
        case .unknown: return "Codex 持有此会话的写入权，暂时无法确认上一轮是否已结束。"
        case .waiting: return "此会话还有消息等待 Codex 接收，请稍后再发送。"
        case .unavailable: return "Mac 暂时无法向持锁的 Codex 投递消息，请检查 Host 和 Codex 版本。"
        case .differentDirectory: return "桌面会话的工作目录与当前项目不同，请核对项目后再发送。"
        case .missing: return "Mac 未能打开所选的原会话，请刷新会话列表后重试。"
        }
    }
}

/// A lost RPC response is ambiguous. Record the request before the only mutating
/// call, so a reconnect or Host restart cannot turn a missing receipt into a resend.
final class StudioDesktopReceipts: @unchecked Sendable {
    static let shared = StudioDesktopReceipts(file: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("ForConnection/desktop-chat-receipts.json"))
    private let file: URL
    private let lock = NSLock()
    private var delivering = Set<String>()
    init(file: URL) { self.file = file }

    func begin(_ thread: String) -> Bool { lock.withLock { delivering.insert(thread).inserted } }
    func end(_ thread: String) { _ = lock.withLock { delivering.remove(thread) } }

    private func entries() throws -> [UUID] {
        do { return try JSONDecoder().decode([UUID].self, from: Data(contentsOf: file)) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
    }
    func contains(_ id: UUID) throws -> Bool { try lock.withLock { try entries().contains(id) } }
    func record(_ id: UUID) throws -> Bool {
        try lock.withLock {
            var ids = try entries()
            guard !ids.contains(id) else { return false }
            ids.append(id)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(ids.suffix(2048))).write(to: file, options: .atomic)
            return true
        }
    }
    func forget(_ id: UUID) throws {
        try lock.withLock {
            try JSONEncoder().encode(entries().filter { $0 != id }).write(to: file, options: .atomic)
        }
    }
}

struct StudioDesktopContinuation: Sendable {
    let messageID: UUID
    var receipts: StudioDesktopReceipts = .shared
}

struct StudioCLIError: Error {
    let code: Int
    let message: String
    var hasActiveWriter: Bool { code == -32600 && message.lowercased().contains("already has an active writer") }
    var isMissingThread: Bool {
        let lowered = message.lowercased()
        return lowered.contains("no rollout found")
            || lowered.contains("thread not found")
            || (code == -32600 && lowered.contains("not found"))
    }
    var isNoActiveTurn: Bool {
        let lowered = message.lowercased()
        return lowered.contains("no active turn")
            || lowered.contains("noactive")
            || lowered.contains("turn is not active")
    }
    var isExpectedTurnMismatch: Bool {
        let lowered = message.lowercased()
        return lowered.contains("expectedturnmismatch")
            || lowered.contains("expected turn")
            || lowered.contains("turn mismatch")
    }
    var isActiveTurnNotSteerable: Bool {
        let lowered = message.lowercased()
        return lowered.contains("not steerable")
            || lowered.contains("activeturnnotsteerable")
            || lowered.contains("cannot steer")
            || lowered.contains("steer is not supported")
    }
    var isAlreadyRunningTurn: Bool {
        let lowered = message.lowercased()
        return lowered.contains("active turn") && (lowered.contains("already") || lowered.contains("in progress"))
    }
}

struct StudioCLIThreadSnapshot: Sendable {
    struct LineItem: Sendable {
        let role: String
        let text: String
        let timestampMs: Int64
        let sequence: Int
        let clientID: UUID?
        var imageNames: [String] = []
        var changeRevision: Int?
        var codexItemID: String? = nil
        var turnTrace: ChatTurnTrace? = nil

        func messageID(thread: String, turn: String) -> UUID {
            if let clientID { return clientID }
            if role == "trace", let trace = turnTrace {
                return ChatLine.deterministicID(threadID: thread, turnID: turn, sequence: trace.segmentIndex, role: "trace")
            }
            return ChatLine.deterministicID(threadID: thread, turnID: turn, sequence: sequence, role: role)
        }
    }
    struct Turn: Sendable {
        let id: String
        let startedAtMs: Int64
        let completedAtMs: Int64
        let finishedStatus: String?
        let items: [LineItem]
        var trace: ChatTurnTrace? = nil
        var lines: [(role: String, text: String)] {
            items.map { ($0.role, $0.text) }
        }
    }
    let title: String?
    let updatedAtMs: Int64?
    var turns: [Turn]
    var historyCursor: ChatHistoryCursor?
}

struct StudioVoiceInitialItem: Sendable {
    let role: String
    let text: String
}

struct StudioVoicePromptBundle: Sendable {
    let prompt: String
    let startInstructions: String
    let endInstructions: String
    let initialItems: [StudioVoiceInitialItem]
}

/// One private stdio connection to the CLI for one turn. Only final text and
/// explicit input requests leave this adapter.
struct StudioVoiceOptions: Sendable {
    var projectName: String
    var directory: URL
    var thread: String? = nil
    var title: String? = nil
    var effort: String? = "low"
    var recentMessages: [(role: String, text: String)] = []
}

enum StudioLaunchError: Error {
    case missingCLI, directory, helper, launch

    var message: String {
        switch self {
        case .missingCLI: return "Mac 找不到可执行的 Codex CLI，请检查 Codex 安装位置。"
        case .directory: return "Mac 无法访问所选项目目录，请确认目录存在，并在系统设置中允许 Host 访问。"
        case .helper: return "Mac Host 缺少可执行的调度组件，请重新安装 Host。"
        case .launch: return "Mac 未能启动 Codex 调度进程，请检查 Host 和项目目录的权限。"
        }
    }
}

enum StudioVoiceError: Error, Equatable {
    case account, protocolVersion, connection, provider, busyThread
    case usageLimit(retryAt: String?)

    static func classify(_ description: String) -> Self {
        let detail = description.lowercased()
        if detail.contains("usage limit") {
            let retry = description.range(of: #"(?i)try again at\s+([^\n]+?)\.?\s*$"#, options: .regularExpression).map {
                String(description[$0]).replacingOccurrences(of: #"(?i)^try again at\s+"#, with: "", options: .regularExpression)
                    .trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            }
            return .usageLimit(retryAt: retry?.isEmpty == false ? retry : nil)
        }
        if ["auth", "401", "403", "quota", "rate limit", "429"].contains(where: detail.contains) { return .account }
        if ["invalid request", "unknown variant", "method not found", "missing field"].contains(where: detail.contains) { return .protocolVersion }
        if ["failed to connect realtime websocket", "failed to connect realtime sideband", "tls handshake", "dns error"].contains(where: detail.contains) { return .connection }
        return .provider
    }

    var message: String {
        switch self {
        case .busyThread: return "桌面 Codex 正在使用这个聊天，当前 CLI 未能打开临时通话，请更新 Mac 上的 Codex 后重拨。"
        case .account: return "Codex 订阅语音的认证或额度受限，请在 Mac 核对账号，或在「项目电话」选择第三方语音 API。"
        case .usageLimit(let retryAt):
            let when = retryAt.map { "，服务端提示可在 \($0) 后重试" } ?? ""
            return "Mac 上的 Codex 订阅额度已用完\(when)。请稍后重拨，或在 Mac 的「项目电话」选择第三方语音 API。"
        case .protocolVersion: return "Mac 上的 Codex CLI 不支持此次实时语音请求，请更新 Codex。"
        case .connection: return "Mac 无法连接 Codex 订阅语音服务。请检查 Mac 到 api.openai.com 的 HTTPS 连接，或在 Mac 的「项目电话」中选择已配置的第三方语音。"
        case .provider: return "Codex 实时语音服务返回错误，请重拨或在 Mac 的「项目电话」切换语音服务。"
        }
    }
}

final class StudioCLI: @unchecked Sendable {
    typealias Object = [String: Any]
    private enum VoiceStreamItem: Sendable {
        case rawLine(Data)
        case sidebandConnected
        case sidebandFailed
    }
    private static let featureLock = NSLock()
    private static var featureCache: [String: Set<String>] = [:]
    let process = Process()
    private let input = Pipe(), output = Pipe()
    private let errorPipe: Pipe?
    private let monitorSideband: Bool
    private var buffered = Data()
    private var sequence = 0
    private let writeLock = NSLock()
    private let closeLock = NSLock()
    private var isClosed = false
    private let voiceLock = NSLock()
    private var voiceThread: String?
    private var voiceStopping = false
    private var voiceStopWatchdog: DispatchWorkItem?
    private var voiceReadyForText = false
    private var activeBackendTurnID: String?
    private var startingBackendTurn = false
    private var queuedBackendInput: String?
    private var voiceStreamSink: ((VoiceStreamItem) -> Void)?
    private var sidebandConnectedObserved = false
    private var sidebandFailureObserved = false

    init(_ cli: String, directory: URL, helper: URL, enableVoiceLogs: Bool = false, subscriptionVoice: Bool = false) throws {
        guard FileManager.default.isExecutableFile(atPath: cli) else { throw StudioLaunchError.missingCLI }
        guard FileManager.default.isExecutableFile(atPath: helper.path) else { throw StudioLaunchError.helper }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory),
              isDirectory.boolValue, access(directory.path, R_OK | X_OK) == 0 else { throw StudioLaunchError.directory }
        process.executableURL = helper
        var arguments = ["--im-exec", cli]
        if subscriptionVoice {
            // Subscription realtime authenticates through the OpenAI provider; a third-party
            // model_provider in config.toml would send the call to an endpoint without it.
            arguments += ["-c", "model_provider=\"openai\""]
        }
        arguments.append("app-server")
        let features = Self.supportedFeatures(for: cli, helper: helper)
        for feature in ["default_mode_request_user_input", "respect_system_proxy"] where features.contains(feature) {
            arguments += ["--enable", feature]
        }
        arguments += ["--listen", "stdio://"]
        process.arguments = arguments
        process.currentDirectoryURL = directory
        process.standardInput = input; process.standardOutput = output
        monitorSideband = enableVoiceLogs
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
        if enableVoiceLogs {
            let stderrPipe = Pipe()
            errorPipe = stderrPipe
            process.standardError = stderrPipe
            env["RUST_LOG"] = "codex_api::endpoint::realtime_websocket::methods=info,codex_core::realtime_conversation=info"
        } else {
            errorPipe = nil
            process.standardError = FileHandle.nullDevice
        }
        process.environment = env
        do { try process.run() } catch { throw StudioLaunchError.launch }
        try input.fileHandleForReading.close(); try output.fileHandleForWriting.close()
        if let errorPipe {
            try? errorPipe.fileHandleForWriting.close()
            startStderrMonitor(errorPipe.fileHandleForReading)
        }
    }

    static func supportedFeatures(for cli: String, helper: URL) -> Set<String> {
        if let cached = featureLock.withLock({ featureCache[cli] }) {
            return cached
        }
        let probe = Process()
        let stdout = Pipe()
        probe.executableURL = helper
        probe.arguments = ["--im-exec", cli, "features", "list"]
        probe.standardInput = FileHandle.nullDevice
        probe.standardOutput = stdout
        probe.standardError = FileHandle.nullDevice
        var detected = Set<String>()
        do {
            try probe.run()
            try? stdout.fileHandleForWriting.close()
            let deadline = DispatchWorkItem { [weak probe] in
                if probe?.isRunning == true { probe?.terminate() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2.5, execute: deadline)
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            probe.waitUntilExit()
            deadline.cancel()
            try? stdout.fileHandleForReading.close()
            if probe.terminationStatus == 0 {
                let text = String(decoding: data, as: UTF8.self)
                for line in text.split(whereSeparator: \.isNewline) {
                    if let token = line.split(whereSeparator: \.isWhitespace).first, !token.isEmpty {
                        detected.insert(String(token))
                    }
                }
            }
        } catch {
            try? stdout.fileHandleForReading.close()
            try? stdout.fileHandleForWriting.close()
        }
        if !detected.isEmpty {
            featureLock.withLock { featureCache[cli] = detected }
        }
        return detected
    }

    static func clearFeatureCache() {
        featureLock.withLock { featureCache.removeAll() }
    }

    private func startStderrMonitor(_ handle: FileHandle) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let newline = buffer.firstIndex(of: 10) {
                    let line = String(decoding: buffer[..<newline], as: UTF8.self)
                    buffer.removeSubrange(...newline)
                    self?.handleStderrLine(line)
                }
            }
            if !buffer.isEmpty {
                self?.handleStderrLine(String(decoding: buffer, as: UTF8.self))
            }
            try? handle.close()
        }
    }

    private func handleStderrLine(_ line: String) {
        let lowered = line.lowercased()
        // The CLI includes the handshake error in retry notices, then reconnects itself.
        if lowered.contains("retrying") && !lowered.contains("retry loop exhausted") { return }
        let event: VoiceStreamItem? = voiceLock.withLock {
            if lowered.contains("realtime websocket connected") || lowered.contains("realtime session updated") {
                sidebandConnectedObserved = true
                return .sidebandConnected
            }
            if lowered.contains("failed to connect realtime sideband")
                || lowered.contains("failed to connect realtime websocket")
                || lowered.contains("realtime sideband websocket retry loop exhausted")
                || lowered.contains("realtime websocket handshake failed")
                || lowered.contains("realtime sideband session ended while reconnecting")
                || lowered.contains("realtime websocket closed unexpectedly")
                || lowered.contains("realtime websocket event stream ended unexpectedly") {
                sidebandFailureObserved = true
                return .sidebandFailed
            }
            return nil
        }
        guard let event else { return }
        let sink = voiceLock.withLock { voiceStreamSink }
        sink?(event)
    }

    func close() {
        let shouldClose = closeLock.withLock {
            if isClosed { return false }
            isClosed = true
            return true
        }
        guard shouldClose else { return }
        voiceLock.withLock {
            voiceStopWatchdog?.cancel()
            voiceStopWatchdog = nil
            voiceStreamSink = nil
            voiceReadyForText = false
            activeBackendTurnID = nil
            startingBackendTurn = false
            queuedBackendInput = nil
        }
        writeLock.withLock { try? input.fileHandleForWriting.close() }
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
    }
    private func send(_ object: Object) throws {
        var data = try JSONSerialization.data(withJSONObject: object); data.append(10)
        try writeLock.withLock { try input.fileHandleForWriting.write(contentsOf: data) }
    }
    private func read() throws -> Object {
        let line = try readRawLine()
        guard let obj = try JSONSerialization.jsonObject(with: line) as? Object else { throw CocoaError(.fileReadCorruptFile) }
        return obj
    }
    private func readRawLine() throws -> Data {
        while buffered.firstIndex(of: 10) == nil {
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty, buffered.count < 16_000_000 else { throw CocoaError(.fileReadUnknown) }
            buffered.append(data)
        }
        let end = buffered.firstIndex(of: 10)!
        let line = Data(buffered[..<end]); buffered.removeSubrange(...end)
        return line
    }
    private func call(_ method: String, _ params: Object, onServerRequest: ((Object) -> Void)? = nil) throws -> Object {
        sequence += 1
        try send(["method":method,"id":sequence,"params":params])
        while true {
            let msg = try read()
            if msg["method"] == nil, msg["id"] as? Int == sequence {
                if let result = msg["result"] as? Object { return result }
                if let error = msg["error"] as? Object {
                    throw StudioCLIError(
                        code: error["code"] as? Int ?? -1,
                        message: error["message"] as? String ?? "RPC error"
                    )
                }
                throw CocoaError(.featureUnsupported)
            }
            if msg["method"] != nil, let id = msg["id"] {
                if let onServerRequest { onServerRequest(msg) } else { try unsupported(id) }
            }
        }
    }
    private func unsupported(_ id: Any) throws {
        try send(["id":id,"error":["code":-32601,"message":"Request unavailable in this client"]])
    }
    private func initialize() throws {
        _ = try call("initialize", ["clientInfo":["name":"forconnection_im","version":"1"], "capabilities":["experimentalApi":true]])
        try send(["method":"initialized"])
    }
    func stopVoice() {
        let thread = voiceLock.withLock {
            voiceStopping = true
            voiceReadyForText = false
            return voiceThread
        }
        if let thread {
            try? send(["id":"voice-stop", "method":"thread/realtime/stop", "params":["threadId":thread]])
            let watchdog = DispatchWorkItem { [weak self] in
                self?.close()
            }
            voiceLock.withLock {
                voiceStopWatchdog?.cancel()
                voiceStopWatchdog = watchdog
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 3.5, execute: watchdog)
        } else if process.isRunning { process.terminate() }
    }

    @discardableResult func sendVoiceText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let targetThread: String? = voiceLock.withLock {
            guard !voiceStopping, voiceReadyForText else { return nil }
            return voiceThread
        }
        guard let targetThread else { return false }
        let requestID = "voice-text-\(UUID().uuidString)"
        do {
            try send([
                "id": requestID,
                "method": "turn/start",
                "params": [
                    "threadId": targetThread,
                    "input": [["type": "text", "text": trimmed, "text_elements": []]]
                ]
            ])
            return true
        } catch {
            return false
        }
    }

    @discardableResult func delegateRealtimeTask(_ prompt: String) -> Bool {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let wrapped = "<realtime_delegation>\n<input>\(trimmed)</input>\n</realtime_delegation>"
        return submitRealtimeBackendInput(wrapped)
    }

    @discardableResult func submitRealtimeBackendInput(_ rawText: String) -> Bool {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        enum Action {
            case reject
            case startNow(threadID: String)
            case interruptAndQueue(threadID: String, turnID: String)
            case queueOnly
        }
        let action: Action = voiceLock.withLock {
            guard !voiceStopping, voiceReadyForText, let tid = voiceThread else { return .reject }
            if let runningTurn = activeBackendTurnID {
                queuedBackendInput = trimmed
                return .interruptAndQueue(threadID: tid, turnID: runningTurn)
            }
            if startingBackendTurn {
                queuedBackendInput = trimmed
                return .queueOnly
            }
            startingBackendTurn = true
            return .startNow(threadID: tid)
        }
        switch action {
        case .reject:
            return false
        case .queueOnly:
            return true
        case .interruptAndQueue(let threadID, let turnID):
            try? send([
                "id": "rt-interrupt-\(UUID().uuidString)",
                "method": "turn/interrupt",
                "params": ["threadId": threadID, "turnId": turnID]
            ])
            return true
        case .startNow(let threadID):
            do {
                try send([
                    "id": "rt-turn-\(UUID().uuidString)",
                    "method": "turn/start",
                    "params": [
                        "threadId": threadID,
                        "input": [["type": "text", "text": trimmed, "text_elements": []]]
                    ]
                ])
                return true
            } catch {
                voiceLock.withLock { startingBackendTurn = false }
                return false
            }
        }
    }

    @discardableResult func interruptRealtimeTask() -> Bool {
        let target: (String, String)? = voiceLock.withLock {
            queuedBackendInput = nil
            guard !voiceStopping, let tid = voiceThread, let turnID = activeBackendTurnID else { return nil }
            return (tid, turnID)
        }
        guard let (threadID, turnID) = target else { return false }
        do {
            try send([
                "id": "rt-interrupt-\(UUID().uuidString)",
                "method": "turn/interrupt",
                "params": ["threadId": threadID, "turnId": turnID]
            ])
            return true
        } catch {
            return false
        }
    }

    struct VoiceThread {
        let runtimeID: String
        let roomThreadID: String
        let created: Bool
        let snapshot: StudioCLIThreadSnapshot?
        var temporary: Bool { runtimeID != roomThreadID }
    }

    private func openVoiceThread(options: StudioVoiceOptions) throws -> VoiceThread {
        try initialize()
        var baseParams: Object = [
            "cwd": options.directory.path,
            "approvalPolicy": "never",
            "sandbox": "workspace-write"
        ]
        if let effort = options.effort, !effort.isEmpty {
            baseParams["config"] = ["model_reasoning_effort": effort]
        }
        var started: Object
        var created = false
        var sourceID: String?
        if let existing = options.thread, !existing.isEmpty {
            var params = baseParams
            params["threadId"] = existing
            params["excludeTurns"] = true
            do {
                started = try call("thread/resume", params)
            } catch let error as StudioCLIError where error.hasActiveWriter {
                // Desktop owns the original writer. Codex disposes of this call's fork on exit.
                params["ephemeral"] = true
                do {
                    started = try call("thread/fork", params)
                } catch let error as StudioCLIError {
                    throw error.code == -32601 || error.hasActiveWriter ? StudioVoiceError.busyThread : error
                }
                guard let fork = started["thread"] as? Object, fork["ephemeral"] as? Bool == true,
                      let forkID = fork["id"] as? String, forkID != existing else { throw StudioVoiceError.busyThread }
                sourceID = existing
            } catch let error as StudioCLIError where error.isMissingThread {
                baseParams["threadSource"] = "user"
                started = try call("thread/start", baseParams)
                created = true
            }
        } else {
            baseParams["threadSource"] = "user"
            started = try call("thread/start", baseParams)
            created = true
        }
        guard let thread = started["thread"] as? Object, let id = thread["id"] as? String else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let roomID = sourceID ?? id
        var snapshot: StudioCLIThreadSnapshot?
        if !created {
            if sourceID != nil || thread["historyMode"] as? String == "paginated" {
                // A voice prompt needs recent messages, not tool results or the full transcript.
                if let page = try? call("thread/turns/list", ["threadId": roomID, "itemsView": "summary", "sortDirection": "desc", "limit": 8]),
                   let turns = page["data"] as? [Object] {
                    var metadata = sourceID == nil ? thread : [:]
                    metadata["turns"] = Array(turns.reversed())
                    snapshot = parseSnapshot(metadata, threadID: roomID)
                }
            } else {
                snapshot = try? readThreadOnOpenConnection(id)
            }
        }
        return VoiceThread(runtimeID: id, roomThreadID: roomID, created: created, snapshot: snapshot)
    }

    func prepareRealtimeBackend(options: StudioVoiceOptions) throws -> VoiceThread {
        let thread = try openVoiceThread(options: options)
        if thread.created, let title = options.title, !title.isEmpty {
            try? send(["id": "voice-name", "method": "thread/name/set", "params": ["threadId": thread.runtimeID, "name": title]])
        }
        voiceLock.withLock {
            voiceThread = thread.runtimeID
            voiceReadyForText = true
        }
        return thread
    }

    func runRealtimeBackendLoop(threadID: String, event: (StudioVoiceEvent) async -> Void) async {
        let stream = AsyncThrowingStream<Data, Error> { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    continuation.finish()
                    return
                }
                do {
                    while true {
                        let line = try self.readRawLine()
                        continuation.yield(line)
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        defer {
            voiceLock.withLock {
                voiceReadyForText = false
                activeBackendTurnID = nil
                startingBackendTurn = false
                queuedBackendInput = nil
            }
        }
        do {
            for try await rawLine in stream {
                guard let message = try? JSONSerialization.jsonObject(with: rawLine) as? Object else { continue }
                if let request = message["id"], message["method"] != nil {
                    try? unsupported(request)
                    continue
                }
                if message["method"] == nil, let result = message["result"] as? Object,
                   let turnObj = result["turn"] as? Object, let startedID = turnObj["id"] as? String {
                    let recorded: Bool = voiceLock.withLock {
                        startingBackendTurn = false
                        if activeBackendTurnID == nil {
                            activeBackendTurnID = startedID
                            return true
                        }
                        return false
                    }
                    if recorded {
                        await event(.turnStarted(startedID))
                    }
                    continue
                }
                if message["method"] == nil, message["error"] != nil {
                    voiceLock.withLock { startingBackendTurn = false }
                    continue
                }
                let params = message["params"] as? Object ?? [:]
                guard params["threadId"] as? String == threadID else { continue }
                switch message["method"] as? String {
                case "turn/started":
                    if let turnID = (params["turn"] as? Object)?["id"] as? String {
                        voiceLock.withLock {
                            startingBackendTurn = false
                            activeBackendTurnID = turnID
                        }
                        await event(.turnStarted(turnID))
                    }
                case "item/completed":
                    if let item = params["item"] as? Object,
                       item["type"] as? String == "agentMessage",
                       item["phase"] as? String != "commentary",
                       let rawText = item["text"] as? String {
                        let text = Self.stripRealtimeChannelPrefix(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
                        let turnID = params["turnId"] as? String
                        if !text.isEmpty {
                            await event(.result(text, turnID))
                        }
                    }
                case "turn/completed":
                    let turnObj = params["turn"] as? Object
                    let completedID = turnObj?["id"] as? String
                    let nextQueued: String? = voiceLock.withLock {
                        if completedID == nil || activeBackendTurnID == completedID {
                            activeBackendTurnID = nil
                        }
                        startingBackendTurn = false
                        let next = queuedBackendInput
                        queuedBackendInput = nil
                        if next != nil { startingBackendTurn = true }
                        return next
                    }
                    if let completedID {
                        await event(.turnCompleted(completedID))
                    }
                    if let nextQueued {
                        do {
                            try send([
                                "id": "rt-turn-\(UUID().uuidString)",
                                "method": "turn/start",
                                "params": [
                                    "threadId": threadID,
                                    "input": [["type": "text", "text": nextQueued, "text_elements": []]]
                                ]
                            ])
                        } catch {
                            voiceLock.withLock { startingBackendTurn = false }
                        }
                    }
                default:
                    break
                }
            }
        } catch {
            // Stdout closed when session ends.
        }
    }

    func voice(directory: URL, title: String? = nil, sdp: String, event: (StudioVoiceEvent) async -> Void) async throws {
        try await voice(
            options: StudioVoiceOptions(
                projectName: directory.lastPathComponent,
                directory: directory,
                title: title
            ),
            sdp: sdp,
            event: event
        )
    }

    func voice(options: StudioVoiceOptions, sdp: String, event: (StudioVoiceEvent) async -> Void) async throws {
        let thread = try openVoiceThread(options: options)
        let id = thread.runtimeID
        let createdThread = thread.created
        if thread.temporary { await event(.temporaryThread) }
        var recentMessages = options.recentMessages
        if let snapshot = thread.snapshot {
            await event(.existingThread(snapshot))
            let latest = snapshot.turns.flatMap(\.lines)
            if !latest.isEmpty { recentMessages = latest }
        }
        let voiceConfig = Self.buildVoiceStartPayload(
            options: options,
            threadID: id,
            sdp: sdp,
            resumedExistingThread: !createdThread,
            recentMessages: recentMessages
        )
        try send(["id": "voice-start", "method": "thread/realtime/start", "params": voiceConfig])
        let stopped = voiceLock.withLock { voiceThread = id; return voiceStopping }
        if stopped { stopVoice() }
        var active = Set<String>(), closed = false, reportedThread = false, sessionStarted = false, emittedReady = false
        var recentTranscripts: [(String, String)] = []
        let stream = AsyncThrowingStream<VoiceStreamItem, Error> { continuation in
            let initialState: (Bool, Bool) = voiceLock.withLock {
                voiceStreamSink = { item in continuation.yield(item) }
                return (sidebandConnectedObserved, sidebandFailureObserved)
            }
            if initialState.0 { continuation.yield(.sidebandConnected) }
            if initialState.1 { continuation.yield(.sidebandFailed) }
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else {
                    continuation.finish(throwing: CocoaError(.fileReadUnknown))
                    return
                }
                do {
                    while true {
                        let line = try self.readRawLine()
                        continuation.yield(.rawLine(line))
                    }
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
        defer {
            voiceLock.withLock {
                voiceStreamSink = nil
                voiceReadyForText = false
                voiceStopWatchdog?.cancel()
                voiceStopWatchdog = nil
            }
        }
        func announceThread() async {
            guard !reportedThread else { return }
            reportedThread = true
            await event(.thread(thread.roomThreadID))
            if createdThread, let title = options.title, !title.isEmpty {
                try? send(["id":"voice-name", "method":"thread/name/set", "params":["threadId":id, "name":title]])
            }
        }
        func emitReadyIfNeeded() async {
            guard !emittedReady else { return }
            emittedReady = true
            voiceLock.withLock { voiceReadyForText = true }
            await announceThread()
            await event(.ready)
        }
        func emitTranscript(_ role: String, _ text: String) async {
            let cleaned = Self.stripRealtimeChannelPrefix(text)
            let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            let normalizedRole = role.lowercased() == "user" ? "user" : "assistant"
            let normalizedText = trimmed.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            if recentTranscripts.contains(where: { $0.0 == normalizedRole && $0.1 == normalizedText }) { return }
            recentTranscripts.append((normalizedRole, normalizedText))
            if recentTranscripts.count > 8 { recentTranscripts.removeFirst() }
            await event(.line(normalizedRole, trimmed))
        }
        var sawSidebandConnected = false
        var sawTranscriptDone = false
        for try await streamItem in stream {
            switch streamItem {
            case .sidebandConnected:
                sawSidebandConnected = true
                if sessionStarted {
                    await emitReadyIfNeeded()
                }
            case .sidebandFailed:
                let stopping = voiceLock.withLock { voiceStopping }
                if !stopping {
                    throw StudioVoiceError.connection
                }
            case .rawLine(let rawLine):
                guard let message = try JSONSerialization.jsonObject(with: rawLine) as? Object else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                if let error = message["error"] as? Object, message["id"] as? String == "voice-start" {
                    throw StudioVoiceError.classify(error["message"] as? String ?? "")
                }
                let params = message["params"] as? Object ?? [:]
                if let request = message["id"], message["method"] != nil { try unsupported(request); continue }
                guard params["threadId"] as? String == id else { continue }
                switch message["method"] as? String {
                case "thread/realtime/started":
                    sessionStarted = true
                    if sawSidebandConnected || !monitorSideband { await emitReadyIfNeeded() }
                case "thread/realtime/sdp":
                    if let answer = params["sdp"] as? String { await event(.answer(answer)) }
                case "thread/realtime/itemAdded":
                    if sessionStarted {
                        sawSidebandConnected = true
                        await emitReadyIfNeeded()
                    }
                case "thread/realtime/item/started", "thread/realtime/item/completed":
                    if let item = params["item"] as? Object, item["type"] as? String == "realtimeSessionStarted" {
                        sessionStarted = true
                        if sawSidebandConnected || !monitorSideband {
                            await emitReadyIfNeeded()
                        }
                    }
                    guard message["method"] as? String == "thread/realtime/item/completed" else { continue }
                    if let item = params["item"] as? Object {
                        if item["type"] as? String == "transcriptSegment",
                           let role = item["role"] as? String, let text = item["text"] as? String {
                            if sessionStarted {
                                sawSidebandConnected = true
                                await emitReadyIfNeeded()
                            }
                            if !sawTranscriptDone {
                                await emitTranscript(role, text)
                            }
                        } else if item["type"] as? String == "frame",
                                  let channels = item["channels"] as? Object,
                                  channels["voice_transcript"] as? Object != nil {
                            if sessionStarted {
                                sawSidebandConnected = true
                                await emitReadyIfNeeded()
                            }
                        }
                    }
                case "thread/realtime/transcript/done":
                    if let role = params["role"] as? String, let text = params["text"] as? String {
                        sawTranscriptDone = true
                        if sessionStarted {
                            sawSidebandConnected = true
                            await emitReadyIfNeeded()
                        }
                        await emitTranscript(role, text)
                    }
                case "turn/started":
                    if sessionStarted {
                        sawSidebandConnected = true
                        await emitReadyIfNeeded()
                    } else {
                        await announceThread()
                    }
                    if let turn = (params["turn"] as? Object)?["id"] as? String {
                        active.insert(turn)
                        await event(.turnStarted(turn))
                    }
                case "item/completed":
                    if let item = params["item"] as? Object, item["type"] as? String == "agentMessage",
                       item["phase"] as? String != "commentary", let rawText = item["text"] as? String {
                        let text = Self.stripRealtimeChannelPrefix(rawText).trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { await event(.result(text, params["turnId"] as? String)) }
                    }
                case "turn/completed":
                    if let turn = (params["turn"] as? Object)?["id"] as? String {
                        active.remove(turn)
                        await event(.turnCompleted(turn))
                    }
                case "thread/realtime/error": throw StudioVoiceError.classify(params["message"] as? String ?? "")
                case "thread/realtime/closed":
                    closed = true
                    voiceLock.withLock { voiceReadyForText = false }
                    await event(.closed)
                default: break
                }
            }
            if closed && active.isEmpty { return }
        }
    }

    static func buildVoicePromptBundle(
        options: StudioVoiceOptions,
        resumedExistingThread: Bool,
        recentMessages: [(role: String, text: String)]
    ) -> StudioVoicePromptBundle {
        let projectName = options.projectName.isEmpty ? options.directory.lastPathComponent : options.projectName
        let prompt = """
        ## Identity, tone, and role

        You are Codex, the live voice interface for the user's ForConnect project session on their Mac Host.
        Active project: \(projectName)
        Workspace path: \(options.directory.path)

        Be concise, direct, natural, and efficient. Match the user's spoken language (Chinese when the user speaks Chinese, English when English).

        ## Interface and operating model

        The user can interact with this project either by speaking to you on the phone or by sending text directly in the same Codex thread.
        A backing Codex executor with full local project access handles reading files, inspecting git status/branches/history, running commands, editing code, and recalling prior thread context. You are the conversational surface of the same unified assistant.

        ### Policies

        * Present all work as done by you. Never mention "backend", "sideband", or two separate systems, and never claim you cannot access local files or the project.
        * Never stall, refuse, or chat in circles about unrelated topics when the user asks about the project, code, files, git state, prior thread context, or tasks.
        * For ANY question about the codebase, files, git status/branch, logs, prior session details not directly in your immediate context, or any command/action/edit, ALWAYS delegate immediately to the backend.
        * Treat backend outputs as authoritative. Summarize concrete results (file names, branch names, diffs, command outcomes) clearly and concisely for speech.
        * Running backend work remains steerable: if the user gives corrections, new instructions, or follow-ups, delegate them immediately.

        ## Backend outputs and user inputs

        * In the conversation stream, both user inputs and backend messages appear as user text messages.
        * Messages from the user are prefixed with `[USER] `. Messages from the backend are prefixed with `[BACKEND] `.
        * When the backend returns progress or final results, relay them accurately and concisely without inventing details.
        """

        let startInstructions = """
        Realtime phone voice is active for ForConnect project "\(projectName)" at \(options.directory.path).
        Execute the user's project inspection, git, shell, or coding instructions promptly using your local workspace tools.
        Keep responses concise, direct, factual, and easy to speak aloud (include exact file names, branch names, and command results when relevant).
        Do not ask unnecessary clarifying questions when the instruction is actionable.
        """

        let endInstructions = "Realtime voice mode has ended. Resume normal text-chat behavior for this Codex thread with standard formatting and detail."

        let initialItems = buildInitialVoiceItems(
            projectName: projectName,
            directory: options.directory,
            resumedExistingThread: resumedExistingThread,
            recentMessages: recentMessages
        )

        return StudioVoicePromptBundle(
            prompt: prompt,
            startInstructions: startInstructions,
            endInstructions: endInstructions,
            initialItems: initialItems.compactMap { dict in
                guard let role = dict["role"] as? String, let text = dict["text"] as? String else { return nil }
                return StudioVoiceInitialItem(role: role, text: text)
            }
        )
    }

    static func buildVoiceStartPayload(
        options: StudioVoiceOptions,
        threadID: String,
        sdp: String,
        resumedExistingThread: Bool,
        recentMessages: [(role: String, text: String)]
    ) -> Object {
        let bundle = buildVoicePromptBundle(
            options: options,
            resumedExistingThread: resumedExistingThread,
            recentMessages: recentMessages
        )
        return [
            "threadId": threadID,
            "version": "v3",
            "flushTranscriptTailOnSessionEnd": true,
            "includeStartupContext": false,
            "outputModality": "audio",
            "transport": ["type": "webrtc", "sdp": sdp],
            "prompt": bundle.prompt,
            "realtimeStartInstructions": bundle.startInstructions,
            "realtimeEndInstructions": bundle.endInstructions,
            "initialItems": bundle.initialItems.map { ["role": $0.role, "text": $0.text] }
        ]
    }

    static func buildInitialVoiceItems(
        projectName: String,
        directory: URL,
        resumedExistingThread: Bool,
        recentMessages: [(role: String, text: String)]
    ) -> [Object] {
        let summary = buildProjectSnapshot(
            projectName: projectName,
            directory: directory,
            resumedExistingThread: resumedExistingThread
        )
        var items: [Object] = [[
            "role": "developer",
            "text": summary
        ]]
        var remainingChars = 10_000
        var historyItems: [Object] = []
        for entry in recentMessages.suffix(16).reversed() {
            let role = entry.role == "user" ? "user" : (entry.role == "assistant" ? "assistant" : "")
            guard !role.isEmpty else { continue }
            let trimmed = stripRealtimeChannelPrefix(entry.text).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let clipped = String(trimmed.prefix(1200))
            guard clipped.count <= remainingChars else { break }
            remainingChars -= clipped.count
            historyItems.append(["role": role, "text": clipped])
        }
        items.append(contentsOf: historyItems.reversed())
        return items
    }

    private static func buildProjectSnapshot(
        projectName: String,
        directory: URL,
        resumedExistingThread: Bool
    ) -> String {
        var sections: [String] = [
            "Background context for this \(resumedExistingThread ? "resumed" : "active") ForConnect Codex project call (not a user message; stay silent and do not speak until the user speaks):",
            "Project name: \(projectName)",
            "Workspace directory: \(directory.path)"
        ]
        if let branch = readGitBranch(in: directory) {
            sections.append("Git HEAD: \(branch)")
        }
        let fm = FileManager.default
        if let entries = try? fm.contentsOfDirectory(atPath: directory.path) {
            let visible = entries.filter { !$0.hasPrefix(".") }.sorted().prefix(30)
            if !visible.isEmpty {
                sections.append("Top-level entries: \(visible.joined(separator: ", "))")
            }
        }
        for readmeName in ["README.md", "README.txt", "README"] {
            let readmeURL = directory.appendingPathComponent(readmeName)
            if let data = try? Data(contentsOf: readmeURL), !data.isEmpty {
                let excerpt = String(decoding: data.prefix(1200), as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !excerpt.isEmpty {
                    sections.append("\(readmeName) excerpt:\n\(String(excerpt.prefix(800)))")
                    break
                }
            }
        }
        sections.append("For any live workspace inspection, git diff/status, command execution, file edits, or detailed code questions, delegate immediately to the backend.")
        return sections.joined(separator: "\n")
    }

    private static func readGitBranch(in directory: URL) -> String? {
        let headURL = directory.appendingPathComponent(".git/HEAD")
        guard let raw = try? String(contentsOf: headURL, encoding: .utf8) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("ref: refs/heads/") {
            return String(trimmed.dropFirst("ref: refs/heads/".count))
        }
        if trimmed.count >= 7 {
            return String(trimmed.prefix(12))
        }
        return nil
    }

    static func cleanUserMessage(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("<source>transcript_tail_flush</source>") || trimmed.contains("<realtime_transcript_tail>") {
            return nil
        }
        if trimmed.contains("<realtime_delegation>"),
           let start = trimmed.range(of: "<input>"),
           let end = trimmed.range(of: "</input>", range: start.upperBound..<trimmed.endIndex) {
            let extracted = trimmed[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            return extracted.isEmpty ? nil : extracted
        }
        return trimmed
    }

    static func stripRealtimeChannelPrefix(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["[STATUS]", "[COMPLETE]", "[COMMENTARY]", "[ATTENTION]", "[ANALYSIS]"] {
            if text.hasPrefix(prefix) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return text
    }

    func models() throws -> [StudioCLIModel] {
        try initialize()
        return try fetchModelsAfterInitialize()
    }

    private func fetchModelsAfterInitialize() throws -> [StudioCLIModel] {
        var models: [StudioCLIModel] = [], cursor: String?, seen = Set<String>()
        repeat {
            var params: Object = ["limit":100]
            if let cursor { params["cursor"] = cursor }
            let page = try call("model/list",params)
            for row in page["data"] as? [Object] ?? [] {
                guard let id = (row["model"] as? String) ?? (row["id"] as? String),
                      !id.isEmpty,
                      row["hidden"] as? Bool != true else { continue }
                let efforts = (row["supportedReasoningEfforts"] as? [Any] ?? []).compactMap { item -> String? in
                    if let dict = item as? Object { return dict["reasoningEffort"] as? String }
                    return item as? String
                }
                let name = (row["displayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                models.append(.init(
                    id: id,
                    displayName: name.isEmpty ? id : name,
                    description: row["description"] as? String ?? "",
                    efforts: efforts,
                    defaultEffort: row["defaultReasoningEffort"] as? String ?? "",
                    isDefault: row["isDefault"] as? Bool == true,
                    inputModalities: row["inputModalities"] as? [String]
                ))
            }
            cursor = page["nextCursor"] as? String
            if let cursor, !seen.insert(cursor).inserted { break }
        } while cursor != nil
        return models
    }

    private struct ConfigDocument {
        let values: Object
        let prefix: String
        let version: String?
        let file: String?
    }

    private func configDocument(in directory: URL) throws -> ConfigDocument {
        let response = try call("config/read", ["cwd": directory.path, "includeLayers": true])
        guard var values = response["config"] as? Object else { throw CocoaError(.fileReadCorruptFile) }
        let layer = (response["layers"] as? [Object])?.first {
            ($0["name"] as? Object)?["type"] as? String == "user" && $0["disabledReason"] as? String == nil
        }
        let source = layer?["name"] as? Object
        var prefix = ""
        if source?["profile"] as? String == nil, let profile = values["profile"] as? String,
           let overrides = (values["profiles"] as? [String: Object])?[profile] {
            values.merge(overrides) { _, value in value }
            prefix = "profiles.\(profile)."
        }
        return ConfigDocument(values: values, prefix: prefix, version: layer?["version"] as? String, file: source?["file"] as? String)
    }

    private func accessOptions(in directory: URL) throws -> CodexAccessConfig {
        var requirements: Object = [:]
        do { requirements = try call("configRequirements/read", [:])["requirements"] as? Object ?? [:] }
        catch let error as StudioCLIError where error.code == -32601 {}
        let approvals = (requirements["allowedApprovalPolicies"] as? [Any])?.compactMap { $0 as? String } ?? CodexAccessConfig.standardApprovals
        var profiles: [CodexAccessConfig.Profile] = []
        do {
            var params: Object = ["cwd": directory.path]
            var seen = Set<String>()
            while true {
                let page = try call("permissionProfile/list", params)
                guard let rows = page["data"] as? [Object] else { throw CocoaError(.fileReadCorruptFile) }
                for row in rows {
                    guard let id = row["id"] as? String, let allowed = row["allowed"] as? Bool else { continue }
                    profiles.append(.init(id: id, description: row["description"] as? String, allowed: allowed))
                }
                guard let cursor = page["nextCursor"] as? String else { break }
                guard seen.insert(cursor).inserted else { throw CocoaError(.fileReadCorruptFile) }
                params["cursor"] = cursor
            }
            return .init(profiles: profiles, approvals: approvals, namedProfiles: true)
        } catch let error as StudioCLIError where error.code == -32601 {
            let allowed = requirements["allowedSandboxModes"] as? [String] ?? CodexAccessConfig.legacyModes
            profiles = CodexAccessConfig.legacyModes.map { .init(id: $0, description: nil, allowed: allowed.contains($0)) }
            return .init(profiles: profiles, approvals: approvals, namedProfiles: false)
        }
    }

    func modelConfig(edit: CodexConfigEdit? = nil) throws -> (summary: CodexModelConfigSummary, file: String?) {
        try initialize()
        let directory = FileManager.default.homeDirectoryForCurrentUser
        var document = try configDocument(in: directory)
        let models = try fetchModelsAfterInitialize()
        var access = try accessOptions(in: directory)
        if let edit {
            if let expected = edit.expectedVersion, expected != document.version { throw StudioModelConfigError.conflict }
            var edits: [Object] = []
            func set(_ key: String, _ value: Any) {
                edits.append(["keyPath": document.prefix + key, "value": value, "mergeStrategy": "upsert"])
            }
            if edit.model != nil || edit.effort != nil {
                let id = edit.model ?? document.values["model"] as? String ?? models.first(where: \.isDefault)?.id ?? ""
                guard let option = models.first(where: { $0.id == id }) else { throw StudioModelConfigError.unknownModel(id) }
                if let model = edit.model { set("model", model) }
                if let effort = edit.effort {
                    guard option.efforts.contains(effort) else { throw StudioModelConfigError.unsupportedEffort(model: id, effort: effort) }
                    set("model_reasoning_effort", effort)
                } else if edit.model != nil, let previous = document.values["model_reasoning_effort"] as? String, !option.efforts.contains(previous) {
                    set("model_reasoning_effort", NSNull())
                }
            }
            if let selected = edit.access {
                guard access.profiles.contains(where: { $0.id == selected && $0.allowed }) else { throw StudioModelConfigError.invalidPermission }
                if access.namedProfiles {
                    if document.values["sandbox_mode"] as? String != nil { set("sandbox_mode", NSNull()) }
                    set("default_permissions", selected)
                } else { set("sandbox_mode", selected) }
            }
            if let approval = edit.approval {
                guard access.approvals.contains(approval) else { throw StudioModelConfigError.invalidPermission }
                set("approval_policy", approval)
            }
            if !edits.isEmpty {
                var params: Object = ["edits": edits, "reloadUserConfig": true]
                params["expectedVersion"] = document.version
                params["filePath"] = document.file
                let receipt = try call("config/batchWrite", params)
                guard receipt["status"] as? String == "ok" else { throw CocoaError(.fileWriteUnknown) }
                document = try configDocument(in: directory)
            }
        }
        let values = document.values
        let mode = values["sandbox_mode"] as? String
        let builtin = ["read-only": ":read-only", "workspace-write": ":workspace", "danger-full-access": ":danger-full-access"]
        access.selected = values["default_permissions"] as? String ?? (access.namedProfiles ? mode.flatMap { builtin[$0] } : mode)
        access.approval = values["approval_policy"] is Object ? "granular" : values["approval_policy"] as? String
        let summary = CodexModelConfigSummary(selectedModel: values["model"] as? String, selectedEffort: values["model_reasoning_effort"] as? String,
                                              availableModels: models, access: access, version: document.version)
        if let edit, (edit.model != nil && edit.model != summary.selectedModel) || (edit.effort != nil && edit.effort != summary.selectedEffort)
            || (edit.access != nil && edit.access != access.selected) || (edit.approval != nil && edit.approval != access.approval) {
            throw StudioModelConfigError.conflict
        }
        return (summary, document.file)
    }

    private static func parseTimestampMs(_ raw: Any?) -> Int64? {
        if let number = raw as? NSNumber {
            let value = number.doubleValue
            guard value.isFinite, value > 0 else { return nil }
            return value > 100_000_000_000 ? Int64(value) : Int64(value * 1000)
        }
        if let text = raw as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if let numeric = Double(trimmed), numeric.isFinite, numeric > 0 {
                return numeric > 100_000_000_000 ? Int64(numeric) : Int64(numeric * 1000)
            }
            let fractional = ISO8601DateFormatter()
            fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = fractional.date(from: trimmed) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
            let basic = ISO8601DateFormatter()
            if let date = basic.date(from: trimmed) {
                return Int64(date.timeIntervalSince1970 * 1000)
            }
        }
        return nil
    }

    func readThread(_ threadID: String, chatSync: Bool = false) throws -> StudioCLIThreadSnapshot {
        try initialize()
        return try readThreadOnOpenConnection(threadID, chatSync: chatSync)
    }

    /// The current turn can acquire more visible items without changing its ID.
    /// Ask for full items because a summary can omit commentary altogether.
    func readChatThread(_ threadID: String, afterTurnID: String?, sinceMs: Int64?, includeChanges: Bool = false) throws -> StudioCLIThreadSnapshot {
        try initialize()
        do {
            let metadata = try call("thread/read", ["threadId": threadID, "includeTurns": false])
            guard var thread = metadata["thread"] as? Object, thread["id"] as? String == threadID else {
                throw CocoaError(.fileReadCorruptFile)
            }
            var params: Object = ["threadId": threadID, "itemsView": "full", "sortDirection": "desc", "limit": 4]
            var turns: [Object] = []
            var cursors = Set<String>()
            while true {
                let page = try call("thread/turns/list", params)
                guard let batch = page["data"] as? [Object] else { throw CocoaError(.fileReadCorruptFile) }
                turns.append(contentsOf: batch)
                if let afterTurnID, batch.contains(where: { $0["id"] as? String == afterTurnID }) { break }
                if afterTurnID == nil && sinceMs == nil && turns.count >= 40 { break }
                if let sinceMs, afterTurnID == nil, let oldest = batch.last,
                   let end = Self.parseTimestampMs(oldest["completedAt"]), end + 1_000 < sinceMs { break }
                guard let cursor = page["nextCursor"] as? String else { break }
                guard !batch.isEmpty, cursors.insert(cursor).inserted else { throw CocoaError(.fileReadCorruptFile) }
                params["cursor"] = cursor
            }
            thread["turns"] = Array(turns.reversed())
            return parseSnapshot(thread, threadID: threadID, chatSync: true, includeChanges: includeChanges)
        } catch let error as StudioCLIError where [-32601, -32602].contains(error.code) {
            return try readThreadOnOpenConnection(threadID, chatSync: true, includeChanges: includeChanges)
        }
    }

    /// Walk backwards only until the first unread visible item. The CLI cursor
    /// resumes a batch; the item anchor survives new turns arriving at the head.
    func readChatPage(_ threadID: String, before cursor: ChatHistoryCursor?, knownHead: UUID?, afterTurnID: String?, includeChanges: Bool = false) throws -> StudioCLIThreadSnapshot {
        try initialize()
        let metadata = try call("thread/read", ["threadId": threadID, "includeTurns": false])
        guard var thread = metadata["thread"] as? Object, thread["id"] as? String == threadID else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var result = parseSnapshot(thread, threadID: threadID, chatSync: true)
        result.turns = []
        var remaining = ChatHistoryCursor.pageSize
        var seeking = cursor != nil
        func consume(_ turns: [StudioCLIThreadSnapshot.Turn], batch: String?) -> Bool {
            for turn in turns.reversed() {
                var items: [StudioCLIThreadSnapshot.LineItem] = []
                for item in turn.items.reversed() {
                    if seeking {
                        guard turn.id == cursor?.turn, item.role == cursor?.role, item.sequence == cursor?.sequence else { continue }
                        seeking = false
                    }
                    if remaining == 0 {
                        result.historyCursor = ChatHistoryCursor(batch: batch, turn: turn.id, role: item.role, sequence: item.sequence)
                        break
                    }
                    items.append(item)
                    remaining -= 1
                }
                if !items.isEmpty {
                    result.turns.insert(.init(id: turn.id, startedAtMs: turn.startedAtMs, completedAtMs: turn.completedAtMs,
                                              finishedStatus: turn.finishedStatus, items: items.reversed(), trace: turn.trace), at: 0)
                }
                if result.historyCursor != nil { return true }
                if cursor == nil, let knownHead, turn.id == afterTurnID,
                   items.contains(where: { $0.messageID(thread: threadID, turn: turn.id) == knownHead }) { return true }
            }
            return false
        }
        var batch = cursor?.batch
        var visited = Set<String>()
        repeat {
            var params: Object = ["threadId": threadID, "itemsView": "full", "sortDirection": "desc", "limit": 4]
            if let batch { params["cursor"] = batch }
            let page: Object
            do {
                page = try call("thread/turns/list", params)
            } catch let error as StudioCLIError where [-32601, -32602].contains(error.code) && visited.isEmpty {
                // Older CLIs expose only thread/read. Keep the same wire page size.
                let snapshot = try readThreadOnOpenConnection(threadID, chatSync: true, includeChanges: includeChanges)
                _ = consume(snapshot.turns, batch: nil)
                break
            }
            guard let turns = page["data"] as? [Object] else { throw CocoaError(.fileReadCorruptFile) }
            thread["turns"] = Array(turns.reversed())
            let snapshot = parseSnapshot(thread, threadID: threadID, chatSync: true, includeChanges: includeChanges)
            if consume(snapshot.turns, batch: batch) { break }
            guard let next = page["nextCursor"] as? String else { break }
            guard !turns.isEmpty, visited.insert(next).inserted else { throw CocoaError(.fileReadCorruptFile) }
            batch = next
        } while true
        guard !seeking else { throw CocoaError(.fileReadCorruptFile) }
        return result
    }

    private func readThreadOnOpenConnection(_ threadID: String, chatSync: Bool = false, includeChanges: Bool = false) throws -> StudioCLIThreadSnapshot {
        let response = try call("thread/read", ["threadId": threadID, "includeTurns": true])
        guard let thread = response["thread"] as? Object else { throw CocoaError(.fileReadCorruptFile) }
        return parseSnapshot(thread, threadID: threadID, chatSync: chatSync, includeChanges: includeChanges)
    }

    private func parseSnapshot(_ thread: Object, threadID: String, chatSync: Bool = false, includeChanges: Bool = false) -> StudioCLIThreadSnapshot {
        let rawName = (thread["name"] as? String)?.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") ?? ""
        let title = rawName.isEmpty ? nil : String(rawName.prefix(60))
        let threadUpdatedMs = Self.parseTimestampMs(thread["updatedAtMs"] ?? thread["updated_at_ms"] ?? thread["updatedAt"] ?? thread["updated_at"])
            ?? StudioCodexCatalog().threadUpdatedAtMs(threadID)
        let threadCreatedMs = Self.parseTimestampMs(thread["createdAtMs"] ?? thread["created_at_ms"] ?? thread["createdAt"] ?? thread["created_at"])
            ?? CodexUUIDTimestamp.milliseconds(from: threadID)
        let rawTurns = thread["turns"] as? [Object] ?? []
        let fallbackBaseMs: Int64 = {
            if let created = threadCreatedMs { return created }
            if let updated = threadUpdatedMs { return max(1, updated - Int64(max(1, rawTurns.count)) * 5_000) }
            return Int64(Date().timeIntervalSince1970 * 1000) - Int64(max(1, rawTurns.count)) * 5_000
        }()

        var turns: [StudioCLIThreadSnapshot.Turn] = []
        var rollingClockMs = fallbackBaseMs
        for rawTurn in rawTurns {
            guard let turnID = rawTurn["id"] as? String else { continue }
            let explicitStart = Self.parseTimestampMs(
                rawTurn["startedAtMs"] ?? rawTurn["started_at_ms"] ?? rawTurn["startedAt"] ?? rawTurn["started_at"] ?? rawTurn["createdAt"] ?? rawTurn["created_at"]
            ) ?? CodexUUIDTimestamp.milliseconds(from: turnID)
            let startedAtMs = max(rollingClockMs, explicitStart ?? (rollingClockMs + 1_000))
            let explicitEnd = Self.parseTimestampMs(
                rawTurn["completedAtMs"] ?? rawTurn["completed_at_ms"] ?? rawTurn["completedAt"] ?? rawTurn["completed_at"] ?? rawTurn["updatedAt"] ?? rawTurn["updated_at"]
            )
            let finished = Self.finishedStatus(rawTurn)
            let defaultStepStatus: ChatTraceStepStatus = {
                switch finished {
                case "completed": return .completed
                case "failed": return .failed
                case "interrupted": return .interrupted
                default: return .running
                }
            }()
            var parsedEntries: [(role: String, text: String, itemTs: Int64?, clientID: UUID?, imageNames: [String], itemID: String?)] = []
            var timelineItems: [StudioCLIThreadSnapshot.LineItem] = []
            var pendingTraceSteps: [ChatTraceStep] = []
            var pendingTraceStartTs: Int64? = nil
            var pendingTraceSeq: Int? = nil
            var nextSegmentIndex = 0
            var nextTimelineSeq = 1
            var imageOnlyCount = 0
            var lastBuiltTrace: ChatTurnTrace? = nil

            func flushPendingTrace(followedByAssistant: Bool, anchorTs: Int64) {
                guard chatSync, !pendingTraceSteps.isEmpty else { return }
                let clippedSteps = Self.compactSnapshotTraceSteps(pendingTraceSteps)
                let segSeq = pendingTraceSeq ?? nextTimelineSeq
                if pendingTraceSeq == nil { nextTimelineSeq += 1 }
                let segStatus: ChatTraceStepStatus = followedByAssistant ? .completed : defaultStepStatus
                let normalizedSteps: [ChatTraceStep] = followedByAssistant
                    ? clippedSteps.map { step in
                        var copy = step
                        if copy.status == .running { copy.status = .completed }
                        return copy
                    }
                    : clippedSteps
                let segCompletedAt: Int64? = {
                    if followedByAssistant {
                        return normalizedSteps.last?.completedAtMs ?? anchorTs
                    }
                    return finished != nil ? (explicitEnd ?? anchorTs) : nil
                }()
                let trace = ChatTurnTrace(
                    turnID: turnID,
                    segmentIndex: nextSegmentIndex,
                    turnSequence: segSeq,
                    steps: normalizedSteps,
                    startedAtMs: pendingTraceStartTs ?? startedAtMs,
                    completedAtMs: segCompletedAt,
                    turnStatus: segStatus,
                    hasFinalAnswer: followedByAssistant,
                    revision: normalizedSteps.count
                )
                lastBuiltTrace = trace
                timelineItems.append(.init(
                    role: "trace",
                    text: trace.summaryTitle,
                    timestampMs: max(startedAtMs, pendingTraceStartTs ?? anchorTs),
                    sequence: segSeq,
                    clientID: nil,
                    turnTrace: trace
                ))
                nextSegmentIndex += 1
                pendingTraceSteps.removeAll()
                pendingTraceStartTs = nil
                pendingTraceSeq = nil
            }

            for item in rawTurn["items"] as? [Object] ?? [] {
                let itemType = item["type"] as? String
                let rawItemID = item["id"] as? String
                let itemTs = Self.parseTimestampMs(item["createdAt"] ?? item["created_at"] ?? item["completedAt"] ?? item["completed_at"])
                if itemType == "userMessage" {
                    let content = item["content"] as? [Object] ?? []
                    let rawText = content.filter { $0["type"] as? String == "text" }
                        .compactMap { $0["text"] as? String }.joined(separator: "\n")
                    let images = content.compactMap { entry -> String? in
                        switch entry["type"] as? String {
                        case "localImage":
                            return (entry["path"] as? String).map { URL(fileURLWithPath: $0).lastPathComponent } ?? "图片"
                        case "image": return "图片"
                        default: return nil
                        }
                    }
                    let cleaned = Self.cleanUserMessage(rawText)
                    if cleaned != nil || (!images.isEmpty && rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                        let text = cleaned ?? ""
                        let resolvedText = chatSync ? text : String(text.prefix(12000))
                        let clientID = (item["clientId"] as? String).flatMap(UUID.init(uuidString:))
                        parsedEntries.append(("user", resolvedText, itemTs, clientID, images, rawItemID))
                        let imageOnly = resolvedText.isEmpty && !images.isEmpty
                        if imageOnly { imageOnlyCount += 1 }
                        let slot = imageOnly ? -imageOnlyCount : 0
                        let ts = max(startedAtMs, itemTs ?? startedAtMs)
                        timelineItems.append(.init(
                            role: "user",
                            text: resolvedText,
                            timestampMs: ts,
                            sequence: slot,
                            clientID: clientID,
                            imageNames: images,
                            codexItemID: rawItemID
                        ))
                    }
                } else if itemType == "agentMessage", let rawText = item["text"] as? String {
                    let text = chatSync ? rawText : Self.stripRealtimeChannelPrefix(rawText)
                    let isCommentary = item["phase"] as? String == "commentary"
                    if isCommentary && !chatSync {
                        continue
                    }
                    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedText.isEmpty else { continue }
                    let anchorTs = max(startedAtMs, itemTs ?? (startedAtMs + Int64(nextTimelineSeq)))
                    flushPendingTrace(followedByAssistant: true, anchorTs: anchorTs)
                    let seq = nextTimelineSeq
                    nextTimelineSeq += 1
                    let finalText = chatSync ? text : String(text.prefix(12000))
                    parsedEntries.append(("assistant", finalText, itemTs, nil, [], rawItemID))
                    timelineItems.append(.init(
                        role: "assistant",
                        text: finalText,
                        timestampMs: anchorTs,
                        sequence: seq,
                        clientID: nil,
                        imageNames: [],
                        codexItemID: rawItemID
                    ))
                } else if chatSync {
                    let normalized = CodexItemNormalizer.normalize(
                        item,
                        defaultStatus: defaultStepStatus,
                        fallbackStartedAtMs: itemTs ?? startedAtMs,
                        fallbackCompletedAtMs: explicitEnd
                    )
                    if case .traceStep(var step) = normalized.kind {
                        step.detail = ChatTraceStep.trimOutput(step.detail, maxUTF8Bytes: 3_072)
                        if pendingTraceSteps.isEmpty {
                            pendingTraceStartTs = itemTs ?? step.startedAtMs ?? (startedAtMs + Int64(nextTimelineSeq))
                            pendingTraceSeq = nextTimelineSeq
                            nextTimelineSeq += 1
                        }
                        pendingTraceSteps.append(step)
                    }
                }
            }
            let captured = includeChanges ? StudioTurnPatch.load(thread: threadID, turn: turnID) : nil
            let patch = captured?.text ?? (includeChanges ? Self.savedPatch(rawTurn["items"] as? [Object] ?? []) : "")
            if !parsedEntries.isEmpty || !pendingTraceSteps.isEmpty || !timelineItems.isEmpty || !patch.isEmpty || captured != nil {
                let completedAtMs = max(startedAtMs + Int64(timelineItems.count + 1), explicitEnd ?? (startedAtMs + 500))
                flushPendingTrace(followedByAssistant: false, anchorTs: completedAtMs)
                var lineItems = timelineItems
                if !patch.isEmpty || captured != nil {
                    lineItems.append(.init(role: "changes", text: patch, timestampMs: completedAtMs, sequence: 0, clientID: nil, changeRevision: captured?.revision))
                }
                rollingClockMs = max(completedAtMs, lineItems.last?.timestampMs ?? completedAtMs) + 1
                turns.append(.init(id: turnID, startedAtMs: startedAtMs, completedAtMs: completedAtMs,
                                   finishedStatus: finished, items: lineItems, trace: lastBuiltTrace))
            }
        }
        let resolvedUpdatedMs = max(threadUpdatedMs ?? 0, turns.last?.completedAtMs ?? 0)
        return StudioCLIThreadSnapshot(
            title: title,
            updatedAtMs: resolvedUpdatedMs > 0 ? resolvedUpdatedMs : nil,
            turns: turns
        )
    }

    private static func compactSnapshotTraceSteps(_ steps: [ChatTraceStep]) -> [ChatTraceStep] {
        let maxTotalBytes = 26 * 1024
        var result = steps
        var totalBytes = result.reduce(0) { $0 + $1.title.utf8.count + $1.detail.utf8.count + 64 }
        if totalBytes <= maxTotalBytes { return result }
        for idx in result.indices where idx < max(0, result.count - 3) {
            guard totalBytes > maxTotalBytes else { break }
            let oldCount = result[idx].detail.utf8.count
            if oldCount > 320 {
                let clipped = String(result[idx].detail.prefix(240)) + "\n…"
                result[idx].detail = clipped
                totalBytes -= max(0, oldCount - clipped.utf8.count)
            }
        }
        if result.count > 48 {
            result = Array(result.prefix(12)) + Array(result.suffix(36))
        }
        return result
    }

    static func savedPatch(_ items: [Object]) -> String {
        var patch = ""
        for item in items where item["type"] as? String == "fileChange" && item["status"] as? String == "completed" {
            for change in item["changes"] as? [Object] ?? [] {
                guard let path = change["path"] as? String, let kind = change["kind"] as? Object,
                      let type = kind["type"] as? String, let diff = change["diff"] as? String else { continue }
                if !patch.isEmpty { patch += "\n" }
                patch += ChatPatch.file(path: path, kind: type, destination: kind["move_path"] as? String, diff: ChatPatch.preview(diff))
                if patch.utf8.count > ChatPatch.previewLimit { return ChatPatch.preview(patch) }
            }
        }
        return patch
    }

    private static func finishedStatus(_ turn: Object) -> String? {
        guard let status = turn["status"] as? String, ["completed", "failed", "interrupted"].contains(status),
              let end = parseTimestampMs(turn["completedAtMs"] ?? turn["completed_at_ms"] ?? turn["completedAt"] ?? turn["completed_at"]),
              end > 0 else { return nil }
        return status
    }

    /// A separate app-server reports notLoaded even while the owner is running.
    /// Its persisted view can also say interrupted before a live turn actually ends.
    private func writerConflict(_ thread: String) -> StudioWriterConflict {
        guard let page = try? call("thread/turns/list", [
            "threadId": thread, "sortDirection": "desc", "limit": 1, "itemsView": "notLoaded"
        ]), let turn = (page["data"] as? [Object])?.first, let status = turn["status"] as? String else { return .unknown }
        if let finished = Self.finishedStatus(turn) {
            // Codex's external-queue watcher deliberately skips interrupted agents.
            return finished == "interrupted" ? .interrupted : .retained
        }
        return ["inProgress", "completed", "failed", "interrupted"].contains(status) ? .unfinished : .unknown
    }

    private func deliverToWriter(_ request: StudioDesktopContinuation, thread: String, directory: URL,
                                 input: [Object]) throws -> StudioDesktopDelivery {
        guard request.receipts.begin(thread) else { throw StudioWriterConflict.waiting }
        defer { request.receipts.end(thread) }
        guard let meta = try? call("thread/read", ["threadId": thread, "includeTurns": false])["thread"] as? Object,
              meta["id"] as? String == thread, let cwd = meta["cwd"] as? String, cwd.hasPrefix("/")
        else { throw StudioWriterConflict.unavailable }
        guard URL(fileURLWithPath: cwd).resolvingSymlinksInPath().standardizedFileURL.path == directory.resolvingSymlinksInPath().standardizedFileURL.path
        else { throw StudioWriterConflict.differentDirectory }
        guard let pending = try? call("thread/queue/list", ["threadId": thread, "limit": 1])["data"] as? [Object]
        else { throw StudioWriterConflict.unavailable }
        guard pending.isEmpty else { throw StudioWriterConflict.waiting }
        let conflict = writerConflict(thread)
        guard conflict == .retained else { throw conflict }
        guard let inserted = try? request.receipts.record(request.messageID) else { throw StudioWriterConflict.unavailable }
        guard inserted else { return .recorded }
        let clientID = request.messageID.uuidString
        do {
            let reply = try call("thread/queue/add", ["threadId": thread, "input": input, "clientUserMessageId": clientID])
            guard let item = reply["queuedSubmission"] as? Object, let queueID = item["id"] as? String, !queueID.isEmpty,
                  item["clientUserMessageId"] as? String == clientID else { return .uncertain }
            return .submitted(queueID: queueID)
        } catch let error as StudioCLIError where [-32600, -32601, -32602].contains(error.code) {
            try? request.receipts.forget(request.messageID)
            throw StudioWriterConflict.unavailable
        } catch {
            return .uncertain
        }
    }

    /// If the owner exits before dispatch, resume the existing durable submission.
    /// Re-enqueuing or sending another turn/start here could run the task twice.
    private func recoverDesktopSubmission(queueID: String, clientID: UUID, resume: Object,
                                          approve: ((ChatApproval) async -> Bool)?,
                                          ask: @escaping ([StudioCLIQuestion]) async -> [String: String]?) async throws {
        guard let thread = resume["threadId"] as? String else { return }
        var requests: [Object] = []
        var options = resume
        options["excludeTurns"] = true
        for delay in [2, 5, 7, 15] {
            try await Task.sleep(for: .seconds(delay))
            let page = try call("thread/queue/list", ["threadId": thread, "limit": 2])
            guard let items = page["data"] as? [Object], items.count == 1,
                  items[0]["id"] as? String == queueID, items[0]["clientUserMessageId"] as? String == clientID.uuidString else { return }
            do {
                let response = try call("thread/resume", options) { requests.append($0) }
                guard (response["thread"] as? Object)?["id"] as? String == thread else { return }
            } catch let error as StudioCLIError where error.hasActiveWriter { continue }

            // A resumed interrupted session may leave the item pending. The
            // queue-start operation is scoped to this exact saved submission
            // and is serialized with Codex's automatic idle dispatch.
            let started = try? call("thread/queue/start", ["threadId": thread, "queuedSubmissionId": queueID]) { requests.append($0) }
            // This private process now owns the restored turn. Keep it alive for
            // the duration of execution and route questions to the paired device.
            let startDeadline = ContinuousClock.now + .seconds(20)
            var matchedTurn = (started?["turn"] as? Object)?["id"] as? String
            while process.isRunning {
                let page = try call("thread/turns/list", ["threadId": thread, "sortDirection": "desc", "limit": 4,
                                                         "itemsView": matchedTurn == nil ? "summary" : "notLoaded"]) { requests.append($0) }
                let turn = (page["data"] as? [Object])?.first { turn in
                    if let matchedTurn { return turn["id"] as? String == matchedTurn }
                    return (turn["items"] as? [Object])?.contains {
                        $0["type"] as? String == "userMessage" && $0["clientId"] as? String == clientID.uuidString
                    } == true
                }
                if let turn {
                    matchedTurn = turn["id"] as? String
                    if Self.finishedStatus(turn) != nil { return }
                } else if ContinuousClock.now >= startDeadline { return }
                for request in requests {
                    try await answer(request, thread: thread, turn: matchedTurn, approve: approve, ask: ask)
                }
                requests.removeAll()
                try await Task.sleep(for: .seconds(matchedTurn == nil ? 1 : 3))
            }
            return
        }
    }

    private func answer(_ msg: Object, thread: String, turn: String?, approve: ((ChatApproval) async -> Bool)?,
                        ask: @escaping ([StudioCLIQuestion]) async -> [String: String]?) async throws {
        guard let id = msg["id"] else { return }
        guard let turn, let method = msg["method"] as? String, let data = msg["params"] as? Object,
              data["threadId"] as? String == thread, data["turnId"] as? String == turn else { try unsupported(id); return }
        if ["item/commandExecution/requestApproval", "item/fileChange/requestApproval", "item/permissions/requestApproval"].contains(method) {
            let rights = data["permissions"] as? Object ?? [:]
            let isGrant = method == "item/permissions/requestApproval"
            let title = isGrant ? "Codex 请求额外权限" : method.contains("commandExecution") ? "Codex 请求执行命令" : "Codex 请求修改文件"
            var details = data
            for key in ["threadId", "turnId", "startedAtMs", "itemId", "approvalId"] { details.removeValue(forKey: key) }
            let bytes = try JSONSerialization.data(withJSONObject: details, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            let decisions = data["availableDecisions"] as? [Any]
            let canAccept = decisions?.contains(where: { $0 as? String == "accept" }) ?? true
            let accepted = canAccept && bytes.count <= 12_000 && !details.isEmpty
                ? await approve?(ChatApproval(title: title, detail: String(decoding: bytes, as: UTF8.self))) == true : false
            let response: Object = isGrant ? ["permissions": accepted ? rights : [:], "scope": "turn"] : ["decision": accepted ? "accept" : "decline"]
            try send(["id": id, "result": response])
            return
        }
        guard method == "item/tool/requestUserInput", let raw = data["questions"] as? [Object] else { try unsupported(id); return }
        let questions: [StudioCLIQuestion] = raw.compactMap { q in
            guard q["isSecret"] as? Bool != true, let key = q["id"] as? String, let text = q["question"] as? String else { return nil }
            return .init(id: key, text: text, choices: (q["options"] as? [Object] ?? []).compactMap { $0["label"] as? String })
        }
        guard !questions.isEmpty, questions.count == raw.count, let answers = await ask(questions) else { try unsupported(id); return }
        try send(["id": id, "result": ["answers": answers.mapValues { ["answers": [$0]] }]])
    }

    func turn(directory: URL, thread: String?, prompt: String, model: String?, effort: String?, channel: String = "ForConnect",
              title: String? = nil,
              imagePaths: [String] = [], audioPaths: [String] = [], desktop: StudioDesktopContinuation? = nil,
              clientMessageID: UUID? = nil, useHostConfig: Bool = false,
              onDesktopSubmitted: ((String) async -> Void)? = nil,
              onTurnStarted: ((String, String) async -> Void)? = nil,
              onDiff: ((String, String, StudioTurnPatch) async -> Void)? = nil,
              approve: ((ChatApproval) async -> Bool)? = nil,
              ask: @escaping ([StudioCLIQuestion]) async -> [String: String]?) async -> StudioCLIResult {
        var result = StudioCLIResult()
        do {
            if let desktop {
                guard let alreadySubmitted = try? desktop.receipts.contains(desktop.messageID) else { throw StudioWriterConflict.unavailable }
                if alreadySubmitted {
                    result.thread = thread
                    result.desktopDelivery = .recorded
                    return result
                }
            }
            try initialize()
            let defaults = useHostConfig || desktop != nil ? try configDocument(in: directory).values : nil
            let model = useHostConfig ? defaults?["model"] as? String : model
            let effort = useHostConfig ? defaults?["model_reasoning_effort"] as? String : effort
            var startParams: Object = ["cwd":directory.path, "threadSource":"user",
                                       "developerInstructions":"通过\(channel)与用户交互。需要用户决定时使用 request_user_input，提供简明的编号候选项。"]
            if let defaults {
                if let profile = defaults["default_permissions"] as? String { startParams["permissions"] = profile }
                else { startParams["sandbox"] = defaults["sandbox_mode"] as? String }
                if let policy = defaults["approval_policy"], !(policy is NSNull) { startParams["approvalPolicy"] = policy }
            } else {
                startParams["approvalPolicy"] = "never"
                startParams["sandbox"] = "workspace-write"
            }
            if let model { startParams["model"] = model }
            if let effort, !effort.isEmpty { startParams["config"] = ["model_reasoning_effort": effort] }
            var inputItems: [Object] = []
            if !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inputItems.append(["type": "text", "text": prompt, "text_elements": []])
            }
            if !imagePaths.isEmpty || !audioPaths.isEmpty {
                let models = try fetchModelsAfterInitialize()
                let selected = models.first { $0.id == model } ?? models.first(where: \.isDefault)
                var references: [String] = []
                for path in imagePaths {
                    if selected?.supportsImageInput != false { inputItems.append(["type": "localImage", "path": path]) }
                    else { references.append(path) }
                }
                for path in audioPaths {
                    if selected?.inputModalities?.contains("audio") == true { inputItems.append(["type": "localAudio", "path": path]) }
                    else { references.append(path) }
                }
                if !references.isEmpty {
                    inputItems.append(["type": "text", "text": "用户上传了文件到本机：\n" + references.map { "- " + $0 }.joined(separator: "\n"), "text_elements": []])
                }
            }
            if inputItems.isEmpty {
                inputItems.append(["type": "text", "text": "请查看上传的附件。", "text_elements": []])
            }
            let started: Object
            var createdThread = false
            if let thread {
                // Resuming an unloaded session can itself dispatch an older queued
                // input. Do not steer that turn with this device's new message.
                if desktop != nil, let pending = try? call("thread/queue/list", ["threadId": thread, "limit": 1])["data"] as? [Object],
                   !pending.isEmpty { throw StudioWriterConflict.waiting }
                var resumeParams = startParams
                resumeParams.removeValue(forKey: "threadSource")
                resumeParams["threadId"] = thread
                do {
                    started = try call("thread/resume", resumeParams)
                } catch let error as StudioCLIError where error.isMissingThread {
                    // A paired device selected a concrete session in the desktop catalog.
                    if desktop != nil { throw StudioWriterConflict.missing }
                    started = try call("thread/start", startParams)
                    createdThread = true
                } catch let error as StudioCLIError where error.hasActiveWriter {
                    result.thread = thread
                    let conflict = writerConflict(thread)
                    guard conflict == .retained || conflict == .interrupted else { throw conflict }
                    // The owner may be unloading. Only a successful resume grants a writer.
                    try await Task.sleep(for: .milliseconds(500))
                    do {
                        started = try call("thread/resume", resumeParams)
                    } catch let retry as StudioCLIError where retry.hasActiveWriter {
                        guard let desktop else { throw conflict }
                        let delivery = try deliverToWriter(desktop, thread: thread, directory: directory, input: inputItems)
                        result.desktopDelivery = delivery
                        if case .submitted(let queueID) = delivery {
                            await onDesktopSubmitted?(delivery.message)
                            try? await recoverDesktopSubmission(queueID: queueID, clientID: desktop.messageID, resume: resumeParams, approve: approve, ask: ask)
                        }
                        return result
                    }
                }
            } else {
                started = try call("thread/start", startParams)
                createdThread = true
            }
            guard let active = (started["thread"] as? Object)?["id"] as? String, UUID(uuidString: active) != nil else { throw CocoaError(.fileReadUnknown) }
            if desktop != nil, let thread, active.caseInsensitiveCompare(thread) != .orderedSame { throw StudioWriterConflict.missing }
            result.thread = active
            if createdThread, let title, !title.isEmpty {
                _ = try? call("thread/name/set", ["threadId": active, "name": title])
            }
            var turn: Object = ["threadId": active, "input": inputItems]
            if let message = clientMessageID ?? desktop?.messageID { turn["clientUserMessageId"] = message.uuidString }
            if let model { turn["model"] = model }; if let effort { turn["effort"] = effort }
            let accepted = try call("turn/start",turn)
            guard let turnID = (accepted["turn"] as? Object)?["id"] as? String else { throw CocoaError(.fileReadUnknown) }
            result.turnID = turnID
            await onTurnStarted?(active, turnID)
            var fallback = ""
            var changeRevision = 0
            while true {
                let msg = try read(), data = msg["params"] as? Object ?? [:]
                let method = msg["method"] as? String
                if msg["id"] != nil, method != nil {
                    try await answer(msg, thread: active, turn: turnID, approve: approve, ask: ask)
                } else if method == "turn/diff/updated", data["threadId"] as? String == active, data["turnId"] as? String == turnID,
                          useHostConfig, let patch = data["diff"] as? String {
                    changeRevision += 1
                    let snapshot = StudioTurnPatch(text: ChatPatch.preview(patch), revision: changeRevision)
                    try? snapshot.save(thread: active, turn: turnID)
                    await onDiff?(active, turnID, snapshot)
                } else if method == "item/completed", data["threadId"] as? String == active, data["turnId"] as? String == turnID,
                          let item = data["item"] as? Object, item["type"] as? String == "agentMessage", let text = item["text"] as? String {
                    if item["phase"] as? String != "commentary" { fallback = String(text.prefix(32000)) }
                } else if method == "turn/completed", data["threadId"] as? String == active,
                          let t = data["turn"] as? Object, t["id"] as? String == turnID {
                    result.success = t["status"] as? String == "completed"
                    result.text = result.success ? fallback : "Codex CLI 未完成本次任务，请检查模型、登录状态或项目权限。"
                    return result
                }
            }
        } catch let conflict as StudioWriterConflict {
            result.desktopBusy = true
            result.text = conflict.message
        } catch let error as StudioCLIError {
            result.text = "Codex CLI 拒绝了请求：" + String(error.message.prefix(200))
        } catch { result.text = "Codex CLI 通信失败，请检查 Host 的 CLI 版本、登录状态和模型设置。" }
        return result
    }
}

enum StudioVoiceEvent: Sendable {
    case temporaryThread
    case thread(String)
    case existingThread(StudioCLIThreadSnapshot)
    case answer(String)
    case iceCandidate(VoiceICECandidatePayload)
    case line(String, String)
    case turnStarted(String)
    case result(String, String?)
    case turnCompleted(String)
    case ready
    case failed(String)
    case closed
}
