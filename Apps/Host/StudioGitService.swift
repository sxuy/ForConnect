import CryptoKit
import Darwin
import Foundation

struct StudioGitService {
    struct Failure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    let directory: URL
    let helper: URL

    private func git(_ arguments: [String], limit: Int = 512 * 1024, allowDiffExit: Bool = false,
                     preview: Bool = false, writing: Bool = false) throws -> Data {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = helper
        process.currentDirectoryURL = directory
        process.arguments = ["--im-exec", "/usr/bin/git", "--no-pager", "--literal-pathspecs", "-c", "color.ui=false", "-c", "core.quotepath=false"] + arguments
        var environment = ProcessInfo.processInfo.environment
        for key in ["GIT_DIR", "GIT_COMMON_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY"] {
            environment.removeValue(forKey: key)
        }
        environment["GIT_TERMINAL_PROMPT"] = "0"
        environment["GIT_EDITOR"] = "true"
        environment["LC_ALL"] = "C"
        if !writing { environment["GIT_OPTIONAL_LOCKS"] = "0" }
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = writing ? pipe : FileHandle.nullDevice
        try process.run()
        let pid = process.processIdentifier
        let deadline = DispatchWorkItem { if process.isRunning { kill(-pid, SIGKILL) } }
        DispatchQueue.global().asyncAfter(deadline: .now() + (writing ? 40 : 10), execute: deadline)
        defer { deadline.cancel(); try? pipe.fileHandleForReading.close() }
        try pipe.fileHandleForWriting.close()
        var output = Data()
        var clipped = false
        while let part = try pipe.fileHandleForReading.read(upToCount: 16_384), !part.isEmpty {
            let space = limit - output.count
            output.append(part.prefix(space))
            if part.count > space { clipped = true }
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 || (allowDiffExit && process.terminationStatus == 1) else {
            let detail = String(decoding: output.prefix(1600), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw Failure(detail.isEmpty ? "Git 未能完成操作，请检查仓库、分支和 Mac 上的 Git 认证。" : detail)
        }
        if clipped {
            guard preview else { throw Failure("Git 结果过大，请在 Mac 上缩小项目范围后重试。") }
            output.append(contentsOf: ChatPatch.truncation.utf8)
        }
        return output
    }

    private func records(_ data: Data) throws -> [String] {
        var fields = data.split(separator: 0, omittingEmptySubsequences: false)
        if fields.last?.isEmpty == true { fields.removeLast() }
        return try fields.map {
            guard let value = String(bytes: $0, encoding: .utf8) else { throw Failure("仓库包含无法用 UTF-8 表示的文件名。") }
            return value
        }
    }

    func snapshot() throws -> GitRepoStatusSnapshot {
        guard let location = try? git(["rev-parse", "--show-toplevel"]), location.last == 10,
              let path = String(data: location.dropLast(), encoding: .utf8) else { throw Failure("当前项目没有可访问的 Git 工作区。") }
        let root = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
        let folder = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let isRoot = folder == root.path
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        guard isRoot || folder.hasPrefix(rootPrefix) else { throw Failure("项目已移出此仓库，请重新选择。") }
        let prefix = isRoot ? "" : String(folder.dropFirst(rootPrefix.count)) + "/"
        let raw = try git(["status", "--porcelain=v2", "-z", "--branch", "--no-renames", "--untracked-files=all", "--", "."])
        var branch = "", upstream: String?, tracking: String?, headOID: String?, aheadCount: Int?, behindCount: Int?, initial = false
        var files: [GitFileStatusEntry] = []
        for record in try records(raw) {
            if record.hasPrefix("# branch.head ") { branch = String(record.dropFirst("# branch.head ".count)); continue }
            if record.hasPrefix("# branch.upstream ") { upstream = String(record.dropFirst("# branch.upstream ".count)); continue }
            if record.hasPrefix("# branch.ab ") {
                let ab = String(record.dropFirst("# branch.ab ".count))
                tracking = ab
                let parts = ab.split(separator: " ")
                if parts.count == 2 {
                    aheadCount = Int(parts[0].dropFirst())
                    behindCount = Int(parts[1].dropFirst())
                }
                continue
            }
            if record.hasPrefix("# branch.oid ") {
                let oid = String(record.dropFirst("# branch.oid ".count))
                if oid == "(initial)" { initial = true } else { headOID = oid }
                continue
            }
            let name: String, flags: String
            if record.hasPrefix("? ") {
                name = String(record.dropFirst(2)); flags = "??"
            } else if record.hasPrefix("1 ") || record.hasPrefix("u ") {
                let count = record.hasPrefix("1 ") ? 8 : 10
                let fields = record.split(separator: " ", maxSplits: count, omittingEmptySubsequences: false)
                guard fields.count == count + 1, fields[1].count == 2 else { throw Failure("无法解析 Git 文件状态。") }
                name = String(fields[count]); flags = fields[1].replacingOccurrences(of: ".", with: " ")
            } else { continue }
            guard name.hasPrefix(prefix) else { throw Failure("Git 返回的路径超出项目范围。") }
            files.append(.init(path: String(name.dropFirst(prefix.count)), indexStatus: String(flags.prefix(1)), worktreeStatus: String(flags.suffix(1))))
        }
        if !files.isEmpty {
            let unstagedStats = files.contains(where: { !$0.untracked && $0.worktreeStatus != " " }) ? numstat(cached: false) : [:]
            let stagedStats = files.contains(where: \.staged) ? numstat(cached: true) : [:]
            for index in files.indices {
                let path = files[index].path
                if let (added, deleted) = stagedStats[path] {
                    files[index].stagedAdditions = added
                    files[index].stagedDeletions = deleted
                }
                if files[index].untracked {
                    if let added = untrackedLineCount(for: path) {
                        files[index].unstagedAdditions = added
                        files[index].unstagedDeletions = 0
                    }
                } else if let (added, deleted) = unstagedStats[path] {
                    files[index].unstagedAdditions = added
                    files[index].unstagedDeletions = deleted
                }
            }
        }
        let refBytes = try git([
            "for-each-ref",
            "--format=%(refname)%00%(objectname)%00%(*objectname)%00%(symref)",
            "refs/heads", "refs/remotes", "refs/tags"
        ])
        var branches: [String] = []
        var badgesByCommit: [String: [GitCommitRefBadge]] = [:]
        for lineSlice in refBytes.split(separator: 10, omittingEmptySubsequences: true) {
            let cols = lineSlice.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard cols.count >= 4 else { continue }
            let refname = cols[0], objectOID = cols[1], peeledOID = cols[2], symref = cols[3]
            let targetOID = peeledOID.isEmpty ? objectOID : peeledOID
            if refname.hasPrefix("refs/heads/") {
                let short = String(refname.dropFirst("refs/heads/".count))
                if symref.isEmpty { branches.append(short) }
                guard symref.isEmpty, !targetOID.isEmpty else { continue }
                if short == branch {
                    badgesByCommit[targetOID, default: []].insert(.init(name: short, kind: .headBranch), at: 0)
                } else {
                    badgesByCommit[targetOID, default: []].append(.init(name: short, kind: .localBranch))
                }
            } else if refname.hasPrefix("refs/remotes/"), symref.isEmpty, !targetOID.isEmpty {
                let short = String(refname.dropFirst("refs/remotes/".count))
                badgesByCommit[targetOID, default: []].append(.init(name: short, kind: .remoteBranch))
            } else if refname.hasPrefix("refs/tags/"), symref.isEmpty, !targetOID.isEmpty {
                let short = String(refname.dropFirst("refs/tags/".count))
                badgesByCommit[targetOID, default: []].append(.init(name: short, kind: .tag))
            }
        }
        if branch == "(detached)", let headOID {
            badgesByCommit[headOID, default: []].insert(.init(name: "HEAD", kind: .headDetached), at: 0)
        }
        var commits: [GitCommitEntry] = []
        if !initial {
            var logArgs = ["log", "--topo-order", "--parents", "-n", "28", "-z", "--format=%H%x00%P%x00%an%x00%ct%x00%s"]
            if isRoot {
                logArgs += ["--branches", "--remotes", "--tags", "HEAD", "--"]
            } else {
                logArgs += ["HEAD", "--", "."]
            }
            let fields = try records(git(logArgs))
            let usable = fields.count - (fields.count % 5)
            for index in stride(from: 0, to: usable, by: 5) {
                let commitID = fields[index]
                let parents = fields[index + 1].split(separator: " ").map(String.init)
                let author = fields[index + 2].isEmpty ? nil : String(fields[index + 2].prefix(80))
                let timestamp = Int64(fields[index + 3])
                let subject = String(fields[index + 4].prefix(160))
                commits.append(
                    .init(
                        id: commitID,
                        subject: subject,
                        parents: parents,
                        author: author,
                        timestamp: timestamp,
                        refs: badgesByCommit[commitID] ?? []
                    )
                )
            }
        }
        return .init(
            name: root.lastPathComponent,
            branch: branch,
            upstream: upstream,
            tracking: tracking,
            isRoot: isRoot,
            version: Data(SHA256.hash(data: raw)).base64EncodedString(),
            files: files,
            branches: branches,
            commits: commits,
            headOID: headOID,
            aheadCount: aheadCount,
            behindCount: behindCount
        )
    }

    private func numstat(cached: Bool) -> [String: (Int, Int)] {
        var args = ["diff", "--numstat", "-z", "--no-renames", "--relative"]
        if cached { args.append("--cached") }
        args += ["--", "."]
        guard let data = try? git(args), let entries = try? records(data) else { return [:] }
        var stats: [String: (Int, Int)] = [:]
        for entry in entries {
            let cols = entry.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard cols.count == 3, let added = Int(cols[0]), let deleted = Int(cols[1]) else { continue }
            stats[String(cols[2])] = (added, deleted)
        }
        return stats
    }

    private func untrackedLineCount(for relativePath: String) -> Int? {
        let url = directory.appendingPathComponent(relativePath)
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              let size = values.fileSize, size <= 64 * 1024,
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.contains(0) else { return nil }
        if data.isEmpty { return 0 }
        var lines = 0
        for byte in data where byte == 10 { lines += 1 }
        return data.last == 10 ? lines : lines + 1
    }

    func execute(_ request: GitOperationRequest) throws -> GitOperationResult {
        let status = try snapshot()
        if request.action == .status { return .init(status: status) }
        if request.action == .listWorktrees {
            return .init(worktrees: try listWorktrees())
        }
        if request.action == .createWorktree {
            let createdURL = try createIsolatedWorktree(branch: request.branch)
            return .init(worktrees: (try? listWorktrees()) ?? [], createdWorktreePath: createdURL.path)
        }
        if request.action == .readFile {
            guard let rawPath = request.path?.trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty else {
                throw Failure("请指定要查看的文件路径。")
            }
            return try readWorkspaceFile(relativePath: rawPath)
        }
        if request.action == .fullDiff {
            return try readFullDiff(request: request, status: status)
        }
        let file = request.path.flatMap { path in status.files.first { $0.path == path } }
        if request.path != nil && file == nil { throw Failure("文件状态已变化，请刷新后再操作。") }
        if request.action == .diff {
            let options = ["--no-ext-diff", "--no-textconv", "--no-color"]
            let args: [String]
            var noIndex = false
            if let commit = request.commitID, status.commits.contains(where: { $0.id == commit }) {
                args = ["show", "--format=", "--first-parent"] + options + [commit, "--", "."]
            } else if let file, file.untracked {
                let url = directory.appendingPathComponent(file.path)
                let resource = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard resource.isSymbolicLink == true || resource.isRegularFile == true else { throw Failure("仅支持预览普通文件或符号链接。") }
                noIndex = true
                args = ["diff"] + options + ["--no-index", "--", "/dev/null", "./" + file.path]
            } else if let file {
                args = ["diff"] + options + (request.staged ? ["--cached"] : []) + ["--", file.path]
            } else { throw Failure("请选择有效的文件或提交。") }
            let bytes = try git(args, limit: ChatPatch.previewLimit, allowDiffExit: noIndex, preview: true)
            return .init(diff: String(decoding: bytes, as: UTF8.self))
        }
        guard request.expectedVersion == status.version else { throw Failure("仓库状态已变化，请刷新后确认。") }
        let paths = ["--", file?.path ?? "."]
        let arguments: [String]
        switch request.action {
        case .stage:
            arguments = ["add", "-A"] + paths
        case .unstage:
            if (try? git(["rev-parse", "--verify", "HEAD"])) != nil {
                arguments = ["restore", "--staged"] + paths
            } else {
                arguments = ["rm", "-r", "--cached", "-f", "--ignore-unmatch"] + paths
            }
        default:
            guard status.isRoot else { throw Failure("请在 Mac 上打开仓库根目录后执行仓库级操作。") }
            arguments = try repositoryArguments(request, status: status)
        }
        _ = try git(arguments, writing: true)
        return .init()
    }

    private func repositoryArguments(_ request: GitOperationRequest, status: GitRepoStatusSnapshot) throws -> [String] {
        switch request.action {
        case .commit:
            guard let message = request.message?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !message.isEmpty, message.utf8.count <= 4000, !message.utf8.contains(0), status.files.contains(where: \.staged) else {
                throw Failure("请暂存文件并填写提交说明。")
            }
            return ["commit", "-m", message]
        case .switchBranch, .createBranch:
            guard let branch = request.branch, !branch.isEmpty, !branch.hasPrefix("-"), branch.utf8.count <= 255, !branch.utf8.contains(0),
                  (try? git(["check-ref-format", "refs/heads/" + branch])) != nil else { throw Failure("分支名称无效。") }
            if request.action == .createBranch { return ["switch", "-c", branch] }
            guard status.branches.contains(branch) else { throw Failure("分支已变化，请刷新。") }
            return ["switch", "--no-guess", "--", branch]
        case .pull, .push:
            guard status.upstream != nil else { throw Failure("当前分支尚未在 Mac 配置上游。") }
            if request.action == .pull { return ["pull", "--ff-only", "--no-rebase"] }
            let ref = try git(["for-each-ref", "--format=%(upstream:remotename)%00%(upstream:remoteref)", "refs/heads/" + status.branch])
            let fields = try records(ref.dropLast())
            guard fields.count == 2, fields[1].hasPrefix("refs/heads/") else { throw Failure("当前分支没有可推送的上游。") }
            return ["push", "--no-force", "--no-follow-tags", "--", fields[0], "HEAD:" + fields[1]]
        default: throw Failure("此 Git 操作不可用。")
        }
    }

    private static let fullDiffLimit = 1_800 * 1024
    private static let sourceFileLimit = 512 * 1024

    private func repositoryRootURL() throws -> URL {
        guard let location = try? git(["rev-parse", "--show-toplevel"]), location.last == 10,
              let path = String(data: location.dropLast(), encoding: .utf8) else {
            throw Failure("当前项目没有可访问的 Git 工作区。")
        }
        return URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath()
    }

    private func readFullDiff(request: GitOperationRequest, status: GitRepoStatusSnapshot) throws -> GitOperationResult {
        let options = ["--no-ext-diff", "--no-textconv", "--no-color"]
        var noIndex = false
        let args: [String]
        if let commit = request.commitID, !commit.isEmpty {
            let pathArgs = request.path.map { ["--", $0] } ?? ["--", "."]
            args = ["show", "--format=", "--first-parent"] + options + [commit] + pathArgs
        } else if let rawPath = request.path, !rawPath.isEmpty {
            if let tracked = status.files.first(where: { $0.path == rawPath }), tracked.untracked {
                let url = directory.appendingPathComponent(tracked.path)
                let resource = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey])
                guard resource.isSymbolicLink == true || resource.isRegularFile == true else {
                    throw Failure("仅支持预览普通文件或符号链接。")
                }
                noIndex = true
                args = ["diff"] + options + ["--no-index", "--", "/dev/null", "./" + tracked.path]
            } else if request.staged {
                args = ["diff"] + options + ["--cached", "--", rawPath]
            } else {
                let hasHead = (try? git(["rev-parse", "--verify", "HEAD"])) != nil
                args = hasHead
                    ? (["diff"] + options + ["HEAD", "--", rawPath])
                    : (["diff"] + options + ["--", rawPath])
            }
        } else {
            args = ["diff"] + options + (request.staged ? ["--cached", "--", "."] : ["--", "."])
        }
        let bytes = try git(args, limit: Self.fullDiffLimit, allowDiffExit: noIndex, preview: true)
        return .init(diff: String(decoding: bytes, as: UTF8.self), filePath: request.path)
    }

    private func readWorkspaceFile(relativePath: String) throws -> GitOperationResult {
        guard !relativePath.hasPrefix("/"), !relativePath.contains("\0") else {
            throw Failure("文件路径无效。")
        }
        let root = try repositoryRootURL()
        let baseDir = directory.standardizedFileURL.resolvingSymlinksInPath()
        let candidateInDir = baseDir.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        let candidateInRoot = root.appendingPathComponent(relativePath).standardizedFileURL.resolvingSymlinksInPath()
        let rootPrefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        let resolved: URL
        if FileManager.default.fileExists(atPath: candidateInDir.path),
           candidateInDir.path == root.path || candidateInDir.path.hasPrefix(rootPrefix) {
            resolved = candidateInDir
        } else if FileManager.default.fileExists(atPath: candidateInRoot.path),
                  candidateInRoot.path.hasPrefix(rootPrefix) {
            resolved = candidateInRoot
        } else {
            throw Failure("找不到目标文件（可能已被重命名或删除）。")
        }
        let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else {
            throw Failure("仅支持查看普通源代码文本文件。")
        }
        if let size = values.fileSize, size > Self.sourceFileLimit {
            let handle = try FileHandle(forReadingFrom: resolved)
            defer { try? handle.close() }
            let data = try handle.read(upToCount: Self.sourceFileLimit) ?? Data()
            guard !data.contains(0) else { throw Failure("暂不支持预览二进制文件。") }
            let text = String(decoding: data, as: UTF8.self) + "\n\n…（文件超过 512 KiB，已截断尾部）"
            return .init(filePath: relativePath, fileContent: text)
        }
        let data = try Data(contentsOf: resolved, options: .mappedIfSafe)
        guard !data.contains(0) else { throw Failure("暂不支持预览二进制文件。") }
        return .init(filePath: relativePath, fileContent: String(decoding: data, as: UTF8.self))
    }

    func listWorktrees() throws -> [GitWorktreeSummary] {
        let data = try git(["worktree", "list", "--porcelain", "-z"])
        let tokens = try records(data)
        var list: [GitWorktreeSummary] = []
        var currentPath: String?
        var currentHead: String?
        var currentBranch: String?
        var index = 0
        func flush() {
            guard let path = currentPath, !path.isEmpty else { return }
            list.append(
                GitWorktreeSummary(
                    path: path,
                    branch: currentBranch,
                    headOID: currentHead,
                    isMain: index == 0
                )
            )
            index += 1
            currentPath = nil
            currentHead = nil
            currentBranch = nil
        }
        for token in tokens {
            if token.isEmpty {
                flush()
                continue
            }
            if token.hasPrefix("worktree ") {
                if currentPath != nil { flush() }
                currentPath = String(token.dropFirst("worktree ".count))
            } else if token.hasPrefix("HEAD ") {
                currentHead = String(token.dropFirst("HEAD ".count))
            } else if token.hasPrefix("branch ") {
                let rawRef = String(token.dropFirst("branch ".count))
                currentBranch = rawRef.hasPrefix("refs/heads/")
                    ? String(rawRef.dropFirst("refs/heads/".count))
                    : rawRef
            }
        }
        flush()
        return list
    }

    func createIsolatedWorktree(branch rawBranch: String?) throws -> URL {
        let root = try repositoryRootURL()
        let repoName = root.lastPathComponent
        let shortID = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(6))
        let trimmed = rawBranch?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedBranch: String = {
            if trimmed.isEmpty { return "codex/wt-\(shortID)" }
            if trimmed.hasPrefix("codex/") || trimmed.contains("/") { return trimmed }
            return "codex/\(trimmed)"
        }()
        guard !resolvedBranch.hasPrefix("-"), resolvedBranch.utf8.count <= 200, !resolvedBranch.utf8.contains(0),
              (try? git(["check-ref-format", "refs/heads/" + resolvedBranch])) != nil else {
            throw Failure("Worktree 分支名称无效。")
        }
        let baseFolder = StudioCodexCatalog.defaultHome
            .appendingPathComponent("worktrees", isDirectory: true)
            .appendingPathComponent(shortID, isDirectory: true)
        try FileManager.default.createDirectory(at: baseFolder, withIntermediateDirectories: true)
        let targetURL = baseFolder.appendingPathComponent(repoName, isDirectory: true)
        let branchExists = (try? git(["show-ref", "--verify", "--quiet", "refs/heads/" + resolvedBranch])) != nil
        if branchExists {
            _ = try git(["worktree", "add", "--", targetURL.path, resolvedBranch], writing: true)
        } else {
            _ = try git(["worktree", "add", "-b", resolvedBranch, "--", targetURL.path, "HEAD"], writing: true)
        }
        copyWorktreeIncludesIfNeeded(from: root, to: targetURL)
        return targetURL
    }

    private func copyWorktreeIncludesIfNeeded(from sourceRoot: URL, to destRoot: URL) {
        let includeFile = sourceRoot.appendingPathComponent(".worktreeinclude")
        guard let content = try? String(contentsOf: includeFile, encoding: .utf8) else { return }
        let fm = FileManager.default
        let srcPrefix = sourceRoot.path.hasSuffix("/") ? sourceRoot.path : sourceRoot.path + "/"
        let dstPrefix = destRoot.path.hasSuffix("/") ? destRoot.path : destRoot.path + "/"
        for rawLine in content.components(separatedBy: .newlines).prefix(64) {
            let entry = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !entry.isEmpty, !entry.hasPrefix("#"), !entry.hasPrefix("/"), !entry.contains(".."),
                  !entry.contains("*"), !entry.contains("?") else { continue }
            let src = sourceRoot.appendingPathComponent(entry).standardizedFileURL
            let dst = destRoot.appendingPathComponent(entry).standardizedFileURL
            guard src.path.hasPrefix(srcPrefix), dst.path.hasPrefix(dstPrefix),
                  fm.fileExists(atPath: src.path), !fm.fileExists(atPath: dst.path) else { continue }
            if let values = try? src.resourceValues(forKeys: [.isSymbolicLinkKey]), values.isSymbolicLink == true {
                continue
            }
            try? fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? fm.copyItem(at: src, to: dst)
        }
    }
}
