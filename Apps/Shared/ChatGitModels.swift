import Foundation

struct GitFileStatusEntry: Codable, Equatable, Identifiable {
    var id: String { path }
    let path: String
    let indexStatus: String
    let worktreeStatus: String
    var stagedAdditions: Int?
    var stagedDeletions: Int?
    var unstagedAdditions: Int?
    var unstagedDeletions: Int?

    init(
        path: String,
        indexStatus: String,
        worktreeStatus: String,
        stagedAdditions: Int? = nil,
        stagedDeletions: Int? = nil,
        unstagedAdditions: Int? = nil,
        unstagedDeletions: Int? = nil
    ) {
        self.path = path
        self.indexStatus = indexStatus
        self.worktreeStatus = worktreeStatus
        self.stagedAdditions = stagedAdditions
        self.stagedDeletions = stagedDeletions
        self.unstagedAdditions = unstagedAdditions
        self.unstagedDeletions = unstagedDeletions
    }

    var untracked: Bool { indexStatus == "?" }
    var staged: Bool { !untracked && indexStatus != " " }
    var unstaged: Bool { untracked || worktreeStatus != " " }

    var fileName: String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let tail = String(path[path.index(after: slash)...])
        return tail.isEmpty ? path : tail
    }

    var directoryPath: String {
        guard let slash = path.lastIndex(of: "/") else { return "" }
        return String(path[..<slash])
    }

    func badgeCode(staged: Bool) -> String {
        if staged {
            let trimmed = indexStatus.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? "M" : trimmed
        }
        if untracked || worktreeStatus == "?" { return "U" }
        let trimmed = worktreeStatus.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "M" : trimmed
    }

    func lineCounts(staged: Bool) -> (added: Int, deleted: Int)? {
        if staged {
            guard stagedAdditions != nil || stagedDeletions != nil else { return nil }
            return (stagedAdditions ?? 0, stagedDeletions ?? 0)
        }
        guard unstagedAdditions != nil || unstagedDeletions != nil else { return nil }
        return (unstagedAdditions ?? 0, unstagedDeletions ?? 0)
    }
}

struct GitCommitRefBadge: Codable, Equatable, Hashable, Identifiable {
    enum Kind: String, Codable, Equatable, Hashable {
        case headBranch
        case localBranch
        case remoteBranch
        case tag
        case headDetached
    }

    var id: String { "\(kind.rawValue):\(name)" }
    let name: String
    let kind: Kind
}

struct GitCommitEntry: Codable, Equatable, Identifiable {
    let id: String
    let subject: String
    var parents: [String]
    var author: String?
    var timestamp: Int64?
    var refs: [GitCommitRefBadge]

    init(
        id: String,
        subject: String,
        parents: [String] = [],
        author: String? = nil,
        timestamp: Int64? = nil,
        refs: [GitCommitRefBadge] = []
    ) {
        self.id = id
        self.subject = subject
        self.parents = parents
        self.author = author
        self.timestamp = timestamp
        self.refs = refs
    }

    private enum CodingKeys: String, CodingKey {
        case id, subject, parents, author, timestamp, refs
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        subject = try container.decode(String.self, forKey: .subject)
        parents = try container.decodeIfPresent([String].self, forKey: .parents) ?? []
        author = try container.decodeIfPresent(String.self, forKey: .author)
        timestamp = try container.decodeIfPresent(Int64.self, forKey: .timestamp)
        refs = try container.decodeIfPresent([GitCommitRefBadge].self, forKey: .refs) ?? []
    }
}

struct GitRepoStatusSnapshot: Codable, Equatable {
    let name: String
    let branch: String
    let upstream: String?
    let tracking: String?
    let isRoot: Bool
    let version: String
    let files: [GitFileStatusEntry]
    let branches: [String]
    let commits: [GitCommitEntry]
    var headOID: String?
    var aheadCount: Int?
    var behindCount: Int?

    init(
        name: String,
        branch: String,
        upstream: String?,
        tracking: String?,
        isRoot: Bool,
        version: String,
        files: [GitFileStatusEntry],
        branches: [String],
        commits: [GitCommitEntry],
        headOID: String? = nil,
        aheadCount: Int? = nil,
        behindCount: Int? = nil
    ) {
        self.name = name
        self.branch = branch
        self.upstream = upstream
        self.tracking = tracking
        self.isRoot = isRoot
        self.version = version
        self.files = files
        self.branches = branches
        self.commits = commits
        self.headOID = headOID
        self.aheadCount = aheadCount
        self.behindCount = behindCount
    }

    var resolvedAhead: Int {
        if let aheadCount { return aheadCount }
        guard let parts = tracking?.split(separator: " "), parts.count == 2,
              let value = Int(parts[0].dropFirst()) else { return 0 }
        return value
    }

    var resolvedBehind: Int {
        if let behindCount { return behindCount }
        guard let parts = tracking?.split(separator: " "), parts.count == 2,
              let value = Int(parts[1].dropFirst()) else { return 0 }
        return value
    }
}

struct GitWorktreeSummary: Codable, Equatable, Identifiable, Sendable {
    var id: String { path }
    var path: String
    var branch: String?
    var headOID: String?
    var isMain: Bool
}

struct GitOperationRequest: Codable, Equatable {
    enum Action: String, Codable {
        case status, diff, fullDiff, readFile, stage, unstage, commit, switchBranch, createBranch, pull, push, listWorktrees, createWorktree
        var writes: Bool {
            switch self {
            case .status, .diff, .fullDiff, .readFile, .listWorktrees:
                return false
            case .stage, .unstage, .commit, .switchBranch, .createBranch, .pull, .push, .createWorktree:
                return true
            }
        }
    }

    let action: Action
    var path: String?
    var staged = false
    var commitID: String?
    var branch: String?
    var message: String?
    var expectedVersion: String?
}

struct GitOperationResult: Codable {
    var status: GitRepoStatusSnapshot?
    var diff: String?
    var filePath: String?
    var fileContent: String?
    var worktrees: [GitWorktreeSummary]?
    var createdWorktreePath: String?
    var error: String?
}

enum ChatPatch {
    static let previewLimit = 96 * 1024
    static let truncation = "\n… 差异较大，仅显示前 96 KiB …"

    static func preview(_ text: String) -> String {
        guard text.utf8.count > previewLimit else { return text }
        return String(decoding: text.utf8.prefix(previewLimit), as: UTF8.self) + truncation
    }

    static func file(path: String, kind: String, destination: String?, diff: String) -> String {
        if diff.hasPrefix("diff --git ") { return diff }
        let target = destination ?? path
        var header = "diff --git a/\(path) b/\(target)\n"
        if let destination { header += "rename from \(path)\nrename to \(destination)\n" }
        if diff.hasPrefix("--- ") { return header + diff }
        header += (kind == "add" ? "--- /dev/null" : "--- a/\(path)") + "\n"
        header += (kind == "delete" ? "+++ /dev/null" : "+++ b/\(target)") + "\n"
        guard !diff.isEmpty, (kind == "add" || kind == "delete"), !diff.hasPrefix("@@") else { return header + diff }
        let body = diff.hasSuffix("\n") ? String(diff.dropLast()) : diff
        let lines = body.components(separatedBy: "\n")
        let adding = kind == "add"
        let hunk = adding ? "@@ -0,0 +1,\(lines.count) @@" : "@@ -1,\(lines.count) +0,0 @@"
        return header + hunk + "\n" + lines.map { (adding ? "+" : "-") + $0 }.joined(separator: "\n")
    }
}

struct GitFileTreeNode: Identifiable, Equatable {
    let id: String
    let name: String
    let fullPath: String
    let depth: Int
    let file: GitFileStatusEntry?
    let children: [GitFileTreeNode]
    let totalFileCount: Int

    var isFolder: Bool { file == nil }

    private final class TrieFolder {
        var name: String
        var fullPath: String
        var folders: [String: TrieFolder] = [:]
        var files: [GitFileStatusEntry] = []

        init(name: String, fullPath: String) {
            self.name = name
            self.fullPath = fullPath
        }
    }

    static func build(from entries: [GitFileStatusEntry]) -> [GitFileTreeNode] {
        let root = TrieFolder(name: "", fullPath: "")
        for entry in entries {
            let segments = entry.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard segments.count > 1 else {
                root.files.append(entry)
                continue
            }
            var cursor = root
            var accumulated = ""
            for folderName in segments.dropLast() {
                accumulated = accumulated.isEmpty ? folderName : accumulated + "/" + folderName
                if let existing = cursor.folders[folderName] {
                    cursor = existing
                } else {
                    let created = TrieFolder(name: folderName, fullPath: accumulated)
                    cursor.folders[folderName] = created
                    cursor = created
                }
            }
            cursor.files.append(entry)
        }
        return convertChildren(of: root, depth: 0)
    }

    private static func convertChildren(of folder: TrieFolder, depth: Int) -> [GitFileTreeNode] {
        let sortedFolders = folder.folders.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        var result: [GitFileTreeNode] = []
        for sub in sortedFolders {
            var compacted = sub
            var combinedName = sub.name
            while compacted.files.isEmpty, compacted.folders.count == 1, let onlyChild = compacted.folders.values.first {
                combinedName += "/" + onlyChild.name
                compacted = onlyChild
            }
            let childNodes = convertChildren(of: compacted, depth: depth + 1)
            let count = childNodes.reduce(0) { $0 + ($1.isFolder ? $1.totalFileCount : 1) }
            result.append(
                GitFileTreeNode(
                    id: "dir:" + compacted.fullPath,
                    name: combinedName,
                    fullPath: compacted.fullPath,
                    depth: depth,
                    file: nil,
                    children: childNodes,
                    totalFileCount: count
                )
            )
        }
        let sortedFiles = folder.files.sorted {
            $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
        }
        for entry in sortedFiles {
            result.append(
                GitFileTreeNode(
                    id: "file:" + entry.path,
                    name: entry.fileName,
                    fullPath: entry.path,
                    depth: depth,
                    file: entry,
                    children: [],
                    totalFileCount: 1
                )
            )
        }
        return result
    }

    static func flatten(_ nodes: [GitFileTreeNode], collapsed: Set<String>) -> [GitFileTreeNode] {
        var output: [GitFileTreeNode] = []
        func visit(_ list: [GitFileTreeNode]) {
            for node in list {
                output.append(node)
                if node.isFolder, !collapsed.contains(node.id) {
                    visit(node.children)
                }
            }
        }
        visit(nodes)
        return output
    }
}

struct GitGraphLayout: Equatable {
    static let maxVisibleLanes = 7
    static let paletteSize = 6

    enum SegmentKind: Equatable {
        case passThrough(lane: Int)
        case topToCenter(fromLane: Int, toLane: Int)
        case centerToBottom(fromLane: Int, toLane: Int)
    }

    struct Segment: Equatable {
        let kind: SegmentKind
        let colorIndex: Int
        let dashed: Bool
    }

    enum NodeStyle: Equatable {
        case workingTree
        case headCommit
        case mergeCommit
        case standardCommit
    }

    struct Row: Identifiable, Equatable {
        let id: String
        let commit: GitCommitEntry?
        let nodeLane: Int
        let nodeColorIndex: Int
        let nodeStyle: NodeStyle
        let segments: [Segment]
    }

    let rows: [Row]
    let laneCount: Int

    private struct ActiveLane {
        var targetID: String
        var colorIndex: Int
        var dashed: Bool
    }

    static func build(
        commits: [GitCommitEntry],
        headOID: String?,
        branchName: String,
        workingFileCount: Int
    ) -> GitGraphLayout {
        guard !commits.isEmpty || workingFileCount > 0 else {
            return GitGraphLayout(rows: [], laneCount: 1)
        }

        let resolvedHeadID: String? = {
            if let headOID, commits.contains(where: { $0.id == headOID }) { return headOID }
            if let byBadge = commits.first(where: { commit in
                commit.refs.contains { $0.kind == .headBranch || $0.kind == .headDetached || ($0.kind == .localBranch && $0.name == branchName) }
            }) {
                return byBadge.id
            }
            return commits.first?.id
        }()

        var lanes: [ActiveLane?] = []
        var nextColor = 0
        var builtRows: [Row] = []
        var maxLaneUsed = 0

        func takeColor() -> Int {
            let assigned = nextColor % paletteSize
            nextColor += 1
            return assigned
        }

        func allocateSlot(in slots: inout [ActiveLane?], lane: ActiveLane) -> Int {
            if let free = slots.firstIndex(where: { $0 == nil }) {
                slots[free] = lane
                maxLaneUsed = max(maxLaneUsed, free)
                return free
            }
            if slots.count < maxVisibleLanes {
                let idx = slots.count
                slots.append(lane)
                maxLaneUsed = max(maxLaneUsed, idx)
                return idx
            }
            let clamped = maxVisibleLanes - 1
            slots[clamped] = lane
            maxLaneUsed = max(maxLaneUsed, clamped)
            return clamped
        }

        if workingFileCount > 0 {
            let baseColor = takeColor()
            var segments: [Segment] = []
            if let target = resolvedHeadID {
                let slot = allocateSlot(in: &lanes, lane: ActiveLane(targetID: target, colorIndex: baseColor, dashed: true))
                segments.append(Segment(kind: .centerToBottom(fromLane: slot, toLane: slot), colorIndex: baseColor, dashed: true))
                builtRows.append(
                    Row(
                        id: "working-tree",
                        commit: nil,
                        nodeLane: slot,
                        nodeColorIndex: baseColor,
                        nodeStyle: .workingTree,
                        segments: segments
                    )
                )
            } else {
                builtRows.append(
                    Row(
                        id: "working-tree",
                        commit: nil,
                        nodeLane: 0,
                        nodeColorIndex: baseColor,
                        nodeStyle: .workingTree,
                        segments: []
                    )
                )
            }
        }

        for commit in commits {
            let entering = lanes
            var matching: [Int] = []
            for (index, slot) in entering.enumerated() where slot?.targetID == commit.id {
                matching.append(index)
            }

            var nextLanes = entering
            var segments: [Segment] = []
            let nodeLane: Int
            let nodeColor: Int

            if let primary = matching.first, let primarySlot = entering[primary] {
                nodeLane = primary
                nodeColor = primarySlot.colorIndex
                maxLaneUsed = max(maxLaneUsed, nodeLane)
                for idx in matching {
                    nextLanes[idx] = nil
                }
            } else {
                let assignedColor = takeColor()
                if let free = nextLanes.firstIndex(where: { $0 == nil }) {
                    nodeLane = free
                } else if nextLanes.count < maxVisibleLanes {
                    nodeLane = nextLanes.count
                    nextLanes.append(nil)
                } else {
                    nodeLane = maxVisibleLanes - 1
                }
                nodeColor = assignedColor
                maxLaneUsed = max(maxLaneUsed, nodeLane)
            }

            for (idx, slot) in entering.enumerated() {
                guard let slot else { continue }
                if matching.contains(idx) { continue }
                if idx == nodeLane { continue }
                segments.append(Segment(kind: .passThrough(lane: idx), colorIndex: slot.colorIndex, dashed: slot.dashed))
            }

            for idx in matching {
                if let slot = entering[idx] {
                    segments.append(Segment(kind: .topToCenter(fromLane: idx, toLane: nodeLane), colorIndex: slot.colorIndex, dashed: slot.dashed))
                }
            }

            for (parentOrder, parentID) in commit.parents.enumerated() where !parentID.isEmpty {
                if parentOrder == 0 {
                    nextLanes[nodeLane] = ActiveLane(targetID: parentID, colorIndex: nodeColor, dashed: false)
                    segments.append(Segment(kind: .centerToBottom(fromLane: nodeLane, toLane: nodeLane), colorIndex: nodeColor, dashed: false))
                } else if let existing = nextLanes.firstIndex(where: { $0?.targetID == parentID }), let targetSlot = nextLanes[existing] {
                    segments.append(Segment(kind: .centerToBottom(fromLane: nodeLane, toLane: existing), colorIndex: targetSlot.colorIndex, dashed: false))
                } else {
                    let branchColor = takeColor()
                    let spawned = allocateSlot(in: &nextLanes, lane: ActiveLane(targetID: parentID, colorIndex: branchColor, dashed: false))
                    segments.append(Segment(kind: .centerToBottom(fromLane: nodeLane, toLane: spawned), colorIndex: branchColor, dashed: false))
                }
            }

            while nextLanes.last == nil && !nextLanes.isEmpty {
                if let unwrapped = nextLanes.last, unwrapped == nil {
                    nextLanes.removeLast()
                } else {
                    break
                }
            }
            lanes = nextLanes

            let isHead = commit.id == resolvedHeadID || commit.refs.contains { $0.kind == .headBranch || $0.kind == .headDetached }
            let style: NodeStyle = isHead ? .headCommit : (commit.parents.count > 1 ? .mergeCommit : .standardCommit)
            builtRows.append(
                Row(
                    id: commit.id,
                    commit: commit,
                    nodeLane: nodeLane,
                    nodeColorIndex: nodeColor,
                    nodeStyle: style,
                    segments: segments
                )
            )
        }

        return GitGraphLayout(rows: builtRows, laneCount: max(1, min(maxVisibleLanes, maxLaneUsed + 1)))
    }
}

struct GitDiffDocument: Equatable {
    enum LineKind: Equatable {
        case hunkHeader
        case addition
        case deletion
        case context
        case meta
    }

    struct Line: Identifiable, Equatable {
        let id: Int
        let kind: LineKind
        let oldLineNumber: Int?
        let newLineNumber: Int?
        let prefixSymbol: String
        let content: String
    }

    struct FileSection: Identifiable, Equatable {
        let id: Int
        var path: String
        var oldPath: String?
        var statusCode: String
        var isBinary: Bool
        var added: Int
        var removed: Int
        var lines: [Line]

        var fileName: String {
            guard let slash = path.lastIndex(of: "/") else { return path }
            let tail = String(path[path.index(after: slash)...])
            return tail.isEmpty ? path : tail
        }

        var directoryPath: String {
            guard let slash = path.lastIndex(of: "/") else { return "" }
            return String(path[..<slash])
        }
    }

    let files: [FileSection]
    let totalAdded: Int
    let totalRemoved: Int
    let isTruncated: Bool

    static func parse(_ rawPatch: String) -> GitDiffDocument {
        guard !rawPatch.isEmpty else {
            return GitDiffDocument(files: [], totalAdded: 0, totalRemoved: 0, isTruncated: false)
        }

        let truncated = rawPatch.hasSuffix(ChatPatch.truncation)
        var body = truncated ? String(rawPatch.dropLast(ChatPatch.truncation.count)) : rawPatch
        if body.hasSuffix("\n") { body.removeLast() }
        if body.isEmpty {
            return GitDiffDocument(files: [], totalAdded: 0, totalRemoved: 0, isTruncated: truncated)
        }

        var sections: [FileSection] = []
        var current: FileSection?
        var inHunk = false
        var oldCursor = 0
        var newCursor = 0
        var nextLineID = 0

        func flushCurrent() {
            if let existing = current {
                sections.append(existing)
                current = nil
            }
        }

        for rawLine in body.components(separatedBy: "\n") {
            if rawLine.hasPrefix("diff --git ") {
                flushCurrent()
                let parsedName = rawLine.range(of: " b/", options: .backwards).map { String(rawLine[$0.upperBound...]) }
                current = FileSection(
                    id: sections.count,
                    path: parsedName ?? String(rawLine.dropFirst(11)),
                    oldPath: nil,
                    statusCode: "M",
                    isBinary: false,
                    added: 0,
                    removed: 0,
                    lines: []
                )
                inHunk = false
                continue
            }

            if current == nil {
                current = FileSection(
                    id: sections.count,
                    path: "差异预览",
                    oldPath: nil,
                    statusCode: "M",
                    isBinary: false,
                    added: 0,
                    removed: 0,
                    lines: []
                )
            }

            if !inHunk {
                if rawLine.hasPrefix("new file mode") || rawLine == "--- /dev/null" {
                    current?.statusCode = "A"
                    continue
                }
                if rawLine.hasPrefix("deleted file mode") || rawLine == "+++ /dev/null" {
                    current?.statusCode = "D"
                    continue
                }
                if rawLine.hasPrefix("rename from ") {
                    current?.statusCode = "R"
                    current?.oldPath = String(rawLine.dropFirst("rename from ".count))
                    continue
                }
                if rawLine.hasPrefix("rename to ") {
                    current?.statusCode = "R"
                    current?.path = String(rawLine.dropFirst("rename to ".count))
                    continue
                }
                if rawLine.hasPrefix("Binary files ") || rawLine.hasPrefix("GIT binary patch") {
                    current?.isBinary = true
                    nextLineID += 1
                    current?.lines.append(Line(id: nextLineID, kind: .meta, oldLineNumber: nil, newLineNumber: nil, prefixSymbol: " ", content: rawLine))
                    continue
                }
                if rawLine.hasPrefix("+++ b/") {
                    current?.path = String(rawLine.dropFirst(6)).trimmingCharacters(in: .whitespaces)
                    continue
                }
                if rawLine.hasPrefix("--- a/") || rawLine.hasPrefix("index ") || rawLine.hasPrefix("similarity index ") || rawLine.hasPrefix("old mode ") || rawLine.hasPrefix("new mode ") {
                    continue
                }
            }

            if rawLine.hasPrefix("@@") {
                inHunk = true
                let cursors = parseHunkHeader(rawLine)
                oldCursor = cursors.oldStart
                newCursor = cursors.newStart
                nextLineID += 1
                current?.lines.append(
                    Line(id: nextLineID, kind: .hunkHeader, oldLineNumber: nil, newLineNumber: nil, prefixSymbol: "@", content: rawLine)
                )
                continue
            }

            guard inHunk else {
                nextLineID += 1
                current?.lines.append(Line(id: nextLineID, kind: .meta, oldLineNumber: nil, newLineNumber: nil, prefixSymbol: " ", content: rawLine))
                continue
            }

            nextLineID += 1
            if rawLine.hasPrefix("+") {
                current?.added += 1
                current?.lines.append(
                    Line(id: nextLineID, kind: .addition, oldLineNumber: nil, newLineNumber: newCursor, prefixSymbol: "+", content: String(rawLine.dropFirst()))
                )
                newCursor += 1
            } else if rawLine.hasPrefix("-") {
                current?.removed += 1
                current?.lines.append(
                    Line(id: nextLineID, kind: .deletion, oldLineNumber: oldCursor, newLineNumber: nil, prefixSymbol: "−", content: String(rawLine.dropFirst()))
                )
                oldCursor += 1
            } else if rawLine.hasPrefix("\\") {
                current?.lines.append(
                    Line(id: nextLineID, kind: .meta, oldLineNumber: nil, newLineNumber: nil, prefixSymbol: " ", content: rawLine)
                )
            } else {
                let content = rawLine.hasPrefix(" ") ? String(rawLine.dropFirst()) : rawLine
                current?.lines.append(
                    Line(id: nextLineID, kind: .context, oldLineNumber: oldCursor, newLineNumber: newCursor, prefixSymbol: " ", content: content)
                )
                oldCursor += 1
                newCursor += 1
            }
        }

        flushCurrent()
        let addedSum = sections.reduce(0) { $0 + $1.added }
        let removedSum = sections.reduce(0) { $0 + $1.removed }
        return GitDiffDocument(files: sections, totalAdded: addedSum, totalRemoved: removedSum, isTruncated: truncated)
    }

    private static func parseHunkHeader(_ header: String) -> (oldStart: Int, newStart: Int) {
        let parts = header.split(separator: " ")
        var oldStart = 1
        var newStart = 1
        for token in parts {
            if token.hasPrefix("-") {
                let numberText = token.dropFirst().split(separator: ",").first ?? "1"
                if let parsed = Int(numberText) { oldStart = max(parsed, 1) }
            } else if token.hasPrefix("+") {
                let numberText = token.dropFirst().split(separator: ",").first ?? "1"
                if let parsed = Int(numberText) { newStart = max(parsed, 1) }
            } else if token == "@@" && oldStart != 1 {
                break
            }
        }
        return (oldStart, newStart)
    }
}
