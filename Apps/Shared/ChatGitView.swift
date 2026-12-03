import SwiftUI

private enum GitSurface {
    static let accent = Color(red: 0.16, green: 0.53, blue: 0.93)
    static let green = Color(red: 0.18, green: 0.65, blue: 0.34)
    static let red = Color(red: 0.85, green: 0.25, blue: 0.25)

    static var groupedBackground: Color {
        #if os(macOS)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color(uiColor: .systemGroupedBackground)
        #endif
    }

    static var cardBackground: Color {
        #if os(macOS)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color(uiColor: .secondarySystemGroupedBackground)
        #endif
    }

    static func bubbleBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.11, green: 0.15, blue: 0.20) : .white
    }

    static func laneColor(_ index: Int, scheme: ColorScheme) -> Color {
        if index == 0 { return accent }
        if index % 2 == 1 {
            return scheme == .dark ? Color.white.opacity(0.40) : Color.black.opacity(0.30)
        }
        return accent.opacity(0.52)
    }
}

private struct GitGraphRailCanvas: View {
    static let laneSpacing: CGFloat = 14
    static let leftInset: CGFloat = 11

    static func railWidth(for laneCount: Int) -> CGFloat {
        max(26, leftInset * 2 + CGFloat(max(laneCount - 1, 0)) * laneSpacing)
    }

    let row: GitGraphLayout.Row
    let laneCount: Int
    var nodeAnchorY: CGFloat = 19
    @Environment(\.colorScheme) private var scheme

    private func laneX(_ lane: Int) -> CGFloat {
        Self.leftInset + CGFloat(lane) * Self.laneSpacing
    }

    var body: some View {
        let width = Self.railWidth(for: laneCount)
        let maskColor = GitSurface.cardBackground
        Canvas { context, size in
            let anchorY = min(max(nodeAnchorY, 12), max(size.height - 10, 12))

            for segment in row.segments {
                let color = GitSurface.laneColor(segment.colorIndex, scheme: scheme)
                let stroke = StrokeStyle(
                    lineWidth: 1.6,
                    lineCap: .round,
                    lineJoin: .round,
                    dash: segment.dashed ? [3.0, 2.8] : []
                )
                var path = Path()
                switch segment.kind {
                case .passThrough(let lane):
                    let x = laneX(lane)
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                case .topToCenter(let fromLane, let toLane):
                    let x0 = laneX(fromLane)
                    let x1 = laneX(toLane)
                    path.move(to: CGPoint(x: x0, y: 0))
                    if fromLane == toLane {
                        path.addLine(to: CGPoint(x: x1, y: anchorY))
                    } else {
                        path.addCurve(
                            to: CGPoint(x: x1, y: anchorY),
                            control1: CGPoint(x: x0, y: anchorY * 0.56),
                            control2: CGPoint(x: x1, y: anchorY * 0.44)
                        )
                    }
                case .centerToBottom(let fromLane, let toLane):
                    let x0 = laneX(fromLane)
                    let x1 = laneX(toLane)
                    let lowerSpan = max(size.height - anchorY, 1)
                    path.move(to: CGPoint(x: x0, y: anchorY))
                    if fromLane == toLane {
                        path.addLine(to: CGPoint(x: x1, y: size.height))
                    } else {
                        path.addCurve(
                            to: CGPoint(x: x1, y: size.height),
                            control1: CGPoint(x: x0, y: anchorY + lowerSpan * 0.46),
                            control2: CGPoint(x: x1, y: size.height - lowerSpan * 0.46)
                        )
                    }
                }
                context.stroke(path, with: .color(color), style: stroke)
            }

            let center = CGPoint(x: laneX(row.nodeLane), y: anchorY)
            let nodeColor = GitSurface.laneColor(row.nodeColorIndex, scheme: scheme)

            let cutout = Path(ellipseIn: CGRect(x: center.x - 5.8, y: center.y - 5.8, width: 11.6, height: 11.6))
            context.fill(cutout, with: .color(maskColor))

            switch row.nodeStyle {
            case .workingTree:
                let ring = Path(ellipseIn: CGRect(x: center.x - 4.2, y: center.y - 4.2, width: 8.4, height: 8.4))
                context.stroke(
                    ring,
                    with: .color(GitSurface.accent.opacity(0.8)),
                    style: StrokeStyle(lineWidth: 1.5, lineCap: .round, dash: [2.2, 2.0])
                )
            case .headCommit:
                let dot = Path(ellipseIn: CGRect(x: center.x - 4.3, y: center.y - 4.3, width: 8.6, height: 8.6))
                context.fill(dot, with: .color(GitSurface.accent))
            case .mergeCommit:
                let ring = Path(ellipseIn: CGRect(x: center.x - 4.0, y: center.y - 4.0, width: 8.0, height: 8.0))
                context.stroke(ring, with: .color(nodeColor), style: StrokeStyle(lineWidth: 1.7))
            case .standardCommit:
                let dot = Path(ellipseIn: CGRect(x: center.x - 3.3, y: center.y - 3.3, width: 6.6, height: 6.6))
                context.fill(dot, with: .color(nodeColor))
            }
        }
        .frame(width: width)
    }
}

private struct ChatDiffContent: View {
    private struct LineAnnotationDraft: Identifiable {
        let id = UUID()
        let filePath: String
        let lineNumber: Int
        let snippet: String
    }

    private struct SourceFilePreview: Identifiable {
        let id = UUID()
        let path: String
        let content: String
    }

    let patch: String
    var wrapLines: Bool = true
    var chat: ProjectChatClient? = nil
    var scope: ChatWorkspaceScope? = nil
    var onReviewSent: (() -> Void)? = nil
    @State private var toggledSections = Set<Int>()
    @State private var fullDiffOverrides: [String: GitDiffDocument.FileSection] = [:]
    @State private var loadingFilePath: String?
    @State private var actionNotice: String?
    @State private var sourcePreview: SourceFilePreview?
    @State private var comments: [ChatInlineReviewComment] = []
    @State private var annotationDraft: LineAnnotationDraft?
    @State private var annotationText = ""
    @Environment(\.colorScheme) private var scheme

    private var resolvedScope: ChatWorkspaceScope? {
        scope ?? chat?.workspaceScope
    }

    private var canUseWorkspaceGit: Bool {
        chat?.ready == true && chat?.supportsWorkspaceTools == true && resolvedScope != nil
    }

    var body: some View {
        let document = GitDiffDocument.parse(patch)
        VStack(spacing: 0) {
            Group {
                if document.files.isEmpty {
                    ContentUnavailableView("暂无差异", systemImage: "checkmark.circle")
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if let actionNotice {
                                Text(actionNotice)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                            }
                            ForEach(document.files) { section in
                                diffFileCard(fullDiffOverrides[section.path] ?? section, sectionID: section.id)
                            }
                            if document.isTruncated {
                                Text("仅显示前 96 KiB 差异，可点击单文件右侧「完整」突破截断。")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.vertical, 4)
                            }
                        }
                        .padding(12)
                    }
                }
            }
            if !comments.isEmpty, let chat {
                reviewCommentBar(chat: chat)
            }
        }
        .background(GitSurface.groupedBackground.ignoresSafeArea())
        .onChange(of: patch) { _, _ in
            toggledSections.removeAll()
            fullDiffOverrides.removeAll()
        }
        .sheet(item: $annotationDraft) { draft in
            NavigationStack {
                Form {
                    Section("代码位置") {
                        Text("\(draft.filePath):L\(draft.lineNumber)")
                            .font(.system(.caption, design: .monospaced))
                        if !draft.snippet.isEmpty {
                            Text(verbatim: draft.snippet)
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                    }
                    Section("评审意见") {
                        TextField("描述希望 Codex 如何修改这一行…", text: $annotationText, axis: .vertical)
                            .lineLimit(3...8)
                    }
                }
                .navigationTitle("添加行级批注")
                #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { annotationDraft = nil; annotationText = "" }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("添加") {
                            let trimmed = annotationText.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            comments.append(ChatInlineReviewComment(
                                filePath: draft.filePath,
                                startLine: draft.lineNumber,
                                endLine: draft.lineNumber,
                                snippet: draft.snippet,
                                comment: trimmed
                            ))
                            annotationDraft = nil
                            annotationText = ""
                        }
                        .disabled(annotationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 420, minHeight: 280)
            #endif
        }
        .sheet(item: $sourcePreview) { preview in
            NavigationStack {
                ScrollView([.vertical, .horizontal]) {
                    let lines = preview.content.components(separatedBy: "\n")
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { index, text in
                            HStack(alignment: .top, spacing: 8) {
                                Text("\(index + 1)")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 40, alignment: .trailing)
                                Text(verbatim: text.isEmpty ? " " : text)
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .textSelection(.enabled)
                                Spacer(minLength: 0)
                            }
                            .padding(.vertical, 1.5)
                            .padding(.horizontal, 8)
                        }
                    }
                    .padding(.vertical, 8)
                }
                .navigationTitle((preview.path as NSString).lastPathComponent)
                #if !os(macOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("关闭") { sourcePreview = nil }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 560, minHeight: 420)
            #endif
        }
    }

    private func diffFileCard(_ section: GitDiffDocument.FileSection, sectionID: Int) -> some View {
        let defaultOpen = sectionID < 6
        let isOpen = toggledSections.contains(sectionID) ? !defaultOpen : defaultOpen
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Button {
                    if toggledSections.contains(sectionID) {
                        toggledSections.remove(sectionID)
                    } else {
                        toggledSections.insert(sectionID)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 12)
                        Text(verbatim: section.oldPath.map { "\($0) → \(section.path)" } ?? section.path)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 6)
                        diffCountsText(added: section.added, removed: section.removed)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if canUseWorkspaceGit {
                    if loadingFilePath == section.path {
                        ProgressView().controlSize(.mini)
                    } else {
                        Button("完整") {
                            Task { await loadFullDiff(for: section.path) }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)

                        Button("源码") {
                            Task { await loadSourceFile(for: section.path) }
                        }
                        .font(.system(size: 11, weight: .medium))
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)

            if isOpen {
                Divider()
                if wrapLines {
                    diffLinesStack(section.lines, filePath: section.path, scrollable: false)
                } else {
                    ScrollView(.horizontal, showsIndicators: true) {
                        diffLinesStack(section.lines, filePath: section.path, scrollable: true)
                    }
                }
            }
        }
        .background {
            Rectangle().fill(GitSurface.cardBackground)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func diffLinesStack(_ lines: [GitDiffDocument.Line], filePath: String, scrollable: Bool) -> some View {
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(lines) { line in
                diffLineRow(line, filePath: filePath, scrollable: scrollable)
            }
        }
        .frame(maxWidth: scrollable ? nil : .infinity, alignment: .leading)
    }

    @ViewBuilder private func diffLineRow(_ line: GitDiffDocument.Line, filePath: String, scrollable: Bool) -> some View {
        let gutterBg = Color.primary.opacity(scheme == .dark ? 0.04 : 0.028)
        let dividerColor = Color.primary.opacity(0.08)

        switch line.kind {
        case .hunkHeader:
            HStack(spacing: 0) {
                Text("···")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .frame(width: 62, alignment: .center)
                    .padding(.vertical, 3.5)
                Color.clear.frame(width: 1, height: 1)
                Text(verbatim: line.content)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .lineLimit(scrollable ? 1 : nil)
                Spacer(minLength: 0)
            }
            .background(alignment: .leading) {
                HStack(spacing: 0) {
                    Rectangle().fill(gutterBg).frame(width: 62)
                    Rectangle().fill(dividerColor).frame(width: 1)
                }
            }
            .background {
                Rectangle().fill(Color.primary.opacity(scheme == .dark ? 0.05 : 0.035))
            }

        case .addition, .deletion, .context, .meta:
            let rowBg: Color = switch line.kind {
            case .addition: GitSurface.green.opacity(scheme == .dark ? 0.17 : 0.10)
            case .deletion: GitSurface.red.opacity(scheme == .dark ? 0.17 : 0.09)
            default: Color.clear
            }
            let prefixTint: Color = switch line.kind {
            case .addition: GitSurface.green
            case .deletion: GitSurface.red
            default: .secondary
            }
            let lineNum = line.newLineNumber ?? line.oldLineNumber
            let lineComments = lineNum.map { num in
                comments.filter { $0.filePath == filePath && $0.startLine == num }
            } ?? []
            let canAnnotate = chat != nil && line.kind != .meta && lineNum != nil

            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top, spacing: 0) {
                    HStack(spacing: 2) {
                        Text(verbatim: line.oldLineNumber.map(String.init) ?? "")
                            .frame(width: 28, alignment: .trailing)
                        Text(verbatim: line.newLineNumber.map(String.init) ?? "")
                            .frame(width: 28, alignment: .trailing)
                    }
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.trailing, 4)
                    .padding(.vertical, 2)

                    Color.clear.frame(width: 1, height: 1)

                    Text(verbatim: line.prefixSymbol)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(prefixTint)
                        .frame(width: 14, alignment: .center)
                        .padding(.vertical, 2)

                    Text(verbatim: line.content.isEmpty ? " " : line.content)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(line.kind == .meta ? .secondary : .primary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: scrollable, vertical: true)
                        .padding(.trailing, 8)
                        .padding(.vertical, 2)

                    Spacer(minLength: 0)

                    if canAnnotate, let num = lineNum {
                        Button {
                            annotationText = ""
                            annotationDraft = LineAnnotationDraft(filePath: filePath, lineNumber: num, snippet: line.content)
                        } label: {
                            Image(systemName: "plus.bubble")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary.opacity(0.75))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("在第 \(num) 行添加批注")
                    }
                }
                .background(alignment: .leading) {
                    HStack(spacing: 0) {
                        Rectangle().fill(gutterBg).frame(width: 62)
                        Rectangle().fill(dividerColor).frame(width: 1)
                    }
                }
                .background {
                    Rectangle().fill(rowBg)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    guard canAnnotate, let num = lineNum else { return }
                    annotationText = ""
                    annotationDraft = LineAnnotationDraft(filePath: filePath, lineNumber: num, snippet: line.content)
                }

                ForEach(lineComments) { item in
                    HStack(spacing: 6) {
                        Image(systemName: "text.bubble.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(GitSurface.accent)
                        Text(item.comment)
                            .font(.system(size: 12))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 4)
                        Button {
                            comments.removeAll { $0.id == item.id }
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(GitSurface.accent.opacity(0.10))
                }
            }
        }
    }

    private func reviewCommentBar(chat: ProjectChatClient) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("已添加 \(comments.count) 条行级批注")
                    .font(.system(size: 12.5, weight: .semibold))
                Text("点击后整理为结构化评审意见发回 Codex")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 6)
            Button("清空") { comments.removeAll() }
                .buttonStyle(.bordered)
                .controlSize(.small)
            if chat.isCurrentTurnRunning {
                Button("插话") { sendReview(to: chat, steer: true) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("排队发回") { sendReview(to: chat, steer: false) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            } else {
                Button("发回 Codex") { sendReview(to: chat, steer: false) }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .overlay(alignment: .top) { Divider() }
    }

    private func sendReview(to chat: ProjectChatClient, steer: Bool) {
        let prompt = ChatInlineReviewComment.buildReviewPrompt(comments)
        guard !prompt.isEmpty else { return }
        if steer {
            chat.steerTurn(prompt)
        } else {
            chat.post(prompt)
        }
        comments.removeAll()
        onReviewSent?()
    }

    private func loadFullDiff(for path: String) async {
        guard let chat, let scope = resolvedScope else { return }
        loadingFilePath = path
        actionNotice = nil
        defer { if loadingFilePath == path { loadingFilePath = nil } }
        do {
            let result = try await chat.requestGit(GitOperationRequest(action: .fullDiff, path: path), in: scope)
            let parsed = GitDiffDocument.parse(result.diff ?? "")
            if let match = parsed.files.first {
                fullDiffOverrides[path] = match
            } else {
                actionNotice = "当前工作区未检测到 \(path) 的更多差异。"
            }
        } catch {
            actionNotice = "加载完整差异失败：\(error.localizedDescription)"
        }
    }

    private func loadSourceFile(for path: String) async {
        guard let chat, let scope = resolvedScope else { return }
        loadingFilePath = path
        actionNotice = nil
        defer { if loadingFilePath == path { loadingFilePath = nil } }
        do {
            let result = try await chat.requestGit(GitOperationRequest(action: .readFile, path: path), in: scope)
            sourcePreview = SourceFilePreview(path: result.filePath ?? path, content: result.fileContent ?? "")
        } catch {
            actionNotice = "读取源文件失败：\(error.localizedDescription)"
        }
    }
}

@ViewBuilder
private func diffCountsText(added: Int, removed: Int) -> some View {
    HStack(spacing: 4) {
        if added > 0 || removed == 0 {
            Text("+\(added)").foregroundStyle(GitSurface.green)
        }
        if removed > 0 {
            Text("−\(removed)").foregroundStyle(GitSurface.red)
        }
    }
    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
}

struct ChatChangesButton: View {
    let line: ChatLine
    var chat: ProjectChatClient? = nil
    @State private var opened = false
    @State private var wrapLines = true
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let document = GitDiffDocument.parse(line.text)
        let previewFiles = Array(document.files.prefix(4))
        let remainingCount = max(document.files.count - previewFiles.count, 0)

        HStack(spacing: 0) {
            Button {
                opened = true
            } label: {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 8) {
                        Text("代码变更")
                            .font(.system(size: 14.5, weight: .semibold))
                            .foregroundStyle(.primary)
                        Spacer(minLength: 8)
                        diffCountsText(added: document.totalAdded, removed: document.totalRemoved)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }

                    if !previewFiles.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(previewFiles) { file in
                                HStack(spacing: 6) {
                                    Text(verbatim: file.fileName)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 6)
                                    diffCountsText(added: file.added, removed: file.removed)
                                }
                            }
                            if remainingCount > 0 {
                                Text("其余 \(remainingCount) 个文件")
                                    .font(.system(size: 12))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.leading, 9)
                        .background(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(GitSurface.accent.opacity(0.45))
                                .frame(width: 2)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: 290, alignment: .leading)
                .background(GitSurface.bubbleBackground(scheme), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("查看本轮 Codex Changes")
            Spacer(minLength: 52)
        }
        .sheet(isPresented: $opened) {
            NavigationStack {
                ChatDiffContent(patch: line.text, wrapLines: wrapLines, chat: chat, onReviewSent: { opened = false })
                    .navigationTitle("代码变更")
                    #if !os(macOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("关闭") { opened = false } }
                        ToolbarItem(placement: .primaryAction) {
                            Button {
                                wrapLines.toggle()
                            } label: {
                                Image(systemName: wrapLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing")
                            }
                            .accessibilityLabel(wrapLines ? "横向滚动" : "自动换行")
                        }
                    }
            }
            #if os(macOS)
            .frame(minWidth: 580, minHeight: 440)
            #endif
        }
    }
}

struct ChatApprovalBar: View {
    @ObservedObject var chat: ProjectChatClient
    @State private var detail: ChatApproval?
    @State private var answers: [String: String] = [:]

    var body: some View {
        if let prompt = chat.approvals.first(where: { $0.room == chat.room }) {
            Button {
                answers = [:]
                detail = prompt
            } label: {
                Label(prompt.title + " · 查看并决定", systemImage: "lock.shield")
            }
                .buttonStyle(.borderedProminent).padding(6)
                .sheet(item: $detail) { item in
                    NavigationStack {
                        approvalSheetBody(item)
                            .navigationTitle(item.title)
                            .toolbar {
                                if let questions = item.questions, !questions.isEmpty {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("取消") { chat.answerApproval(item, decision: "decline", accepted: false); detail = nil }
                                    }
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("提交回答") {
                                            chat.answerApproval(item, decision: "accept", accepted: true, answers: answers)
                                            detail = nil
                                        }
                                    }
                                } else if item.decisions == nil || item.decisions?.isEmpty == true {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("拒绝") { chat.answerApproval(item, accepted: false); detail = nil }
                                    }
                                    ToolbarItem(placement: .confirmationAction) {
                                        Button("本次允许") { chat.answerApproval(item, accepted: true); detail = nil }
                                    }
                                } else {
                                    ToolbarItem(placement: .cancellationAction) {
                                        Button("关闭") { detail = nil }
                                    }
                                }
                            }
                    }
                    #if os(macOS)
                    .frame(minWidth: 450, minHeight: 300)
                    #endif
                }
                .onChange(of: chat.approvals) { _, next in if let detail, !next.contains(detail) { self.detail = nil } }
        }
    }

    @ViewBuilder
    private func approvalSheetBody(_ item: ChatApproval) -> some View {
        if let questions = item.questions, !questions.isEmpty {
            Form {
                ForEach(questions) { question in
                    Section(question.text) {
                        if !question.choices.isEmpty {
                            ForEach(question.choices, id: \.self) { choice in
                                Button {
                                    answers[question.id] = choice
                                } label: {
                                    HStack {
                                        Text(choice)
                                            .foregroundStyle(.primary)
                                        Spacer()
                                        if answers[question.id] == choice {
                                            Image(systemName: "checkmark")
                                                .foregroundStyle(GitSurface.accent)
                                        }
                                    }
                                }
                            }
                        }
                        TextField(
                            "输入自定义回答…",
                            text: Binding(
                                get: { answers[question.id] ?? "" },
                                set: { answers[question.id] = $0 }
                            ),
                            axis: .vertical
                        )
                        .lineLimit(1...4)
                    }
                }
            }
        } else {
            VStack(spacing: 0) {
                ScrollView {
                    Text(verbatim: item.detail)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
                if let decisions = item.decisions, !decisions.isEmpty {
                    Divider()
                    VStack(spacing: 8) {
                        ForEach(decisions) { option in
                            Button(role: option.destructive ? .destructive : nil) {
                                chat.answerApproval(item, decision: option.id, accepted: !option.destructive)
                                detail = nil
                            } label: {
                                Text(option.label)
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(option.destructive ? .red : GitSurface.accent)
                        }
                    }
                    .padding()
                }
            }
        }
    }
}

struct ChatGitView: View {
    @ObservedObject var chat: ProjectChatClient
    let scope: ChatWorkspaceScope
    @Environment(\.dismiss) private var dismiss
    @State private var status: GitRepoStatusSnapshot?
    @State private var readError: String?
    @State private var actionMessage: String?
    @State private var commitMessage = ""
    @State private var branchName = ""
    @State private var writing = false
    @State private var refreshToken = 0
    @State private var confirm: GitOperationRequest?
    @State private var prompt = ""
    @State private var showBranchDrawer = false
    @State private var treeMode = true
    @State private var collapsedFolders = Set<String>()

    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter
    }()

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    statusNotices
                    if let status {
                        branchCard(status)
                        changesCard(status)
                        if !status.commits.isEmpty || !status.files.isEmpty {
                            commitsGraphCard(status)
                        }
                    } else if readError == nil && chat.ready {
                        ProgressView()
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(GitSurface.groupedBackground.ignoresSafeArea())
            .disabled(writing || !chat.ready || readError != nil && status != nil)
            .navigationTitle(status?.name ?? "Git")
            #if !os(macOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    if writing {
                        ProgressView()
                    } else {
                        Button("刷新", systemImage: "arrow.clockwise") { refreshToken &+= 1 }
                            .disabled(!chat.ready)
                    }
                }
            }
            .confirmationDialog(
                prompt,
                isPresented: Binding(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                titleVisibility: .visible,
                presenting: confirm
            ) { request in
                Button("确认") { run(request) }
                Button("取消", role: .cancel) {}
            } message: { request in
                Text(request.message ?? status?.name ?? "")
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 500)
        #endif
        .task(id: refreshToken) {
            guard chat.ready, chat.workspaceScope == scope else { return }
            repeat {
                do {
                    let result = try await chat.requestGit(.init(action: .status), in: scope)
                    guard !Task.isCancelled else { return }
                    status = result.status
                    readError = nil
                } catch { if !Task.isCancelled { readError = error.localizedDescription } }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            } while !Task.isCancelled
        }
        .onChange(of: chat.gitUpdates[scope.project]) { _, _ in refreshToken &+= 1 }
        .onChange(of: chat.ready) { _, _ in refreshToken &+= 1 }
        .onChange(of: chat.supportsWorkspaceTools) { _, _ in refreshToken &+= 1 }
        .onChange(of: chat.workspaceScope) { _, next in if next != scope { dismiss() } }
    }

    @ViewBuilder private var statusNotices: some View {
        if !chat.ready {
            Label("主机离线", systemImage: "wifi.slash")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        if let actionMessage {
            HStack {
                Text(actionMessage)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    self.actionMessage = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
            }
        }
        if let readError {
            Label(readError, systemImage: "exclamationmark.circle")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func branchCard(_ status: GitRepoStatusSnapshot) -> some View {
        let ahead = status.resolvedAhead
        let behind = status.resolvedBehind
        let customUpstream: String? = {
            guard let upstream = status.upstream, !upstream.isEmpty else { return nil }
            if !status.branch.isEmpty && upstream.hasSuffix("/" + status.branch) {
                return nil
            }
            return upstream
        }()

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    guard status.isRoot else { return }
                    withAnimation(.snappy(duration: 0.18)) { showBranchDrawer.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(GitSurface.accent)
                            .frame(width: 7, height: 7)
                        Text(verbatim: status.branch.isEmpty ? "HEAD" : status.branch)
                            .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if status.isRoot {
                            Image(systemName: showBranchDrawer ? "chevron.up" : "chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .layoutPriority(1)

                if let upstream = customUpstream {
                    Text(verbatim: upstream)
                        .font(.system(size: 12, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if status.upstream != nil && (ahead > 0 || behind > 0) {
                    HStack(spacing: 3) {
                        if ahead > 0 { Text("↑\(ahead)") }
                        if behind > 0 { Text("↓\(behind)") }
                    }
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(GitSurface.accent)
                    .fixedSize()
                }

                Spacer(minLength: 4)

                if status.isRoot, let upstream = status.upstream {
                    HStack(spacing: 10) {
                        Button("拉取") {
                            prepare(.init(action: .pull), "从 \(upstream) 拉取？")
                        }
                        .font(.system(size: 13, weight: behind > 0 ? .semibold : .regular))
                        .foregroundStyle(GitSurface.accent)
                        .buttonStyle(.plain)

                        Button("推送") {
                            prepare(.init(action: .push), "将 \(status.branch) 推送到 \(upstream)？")
                        }
                        .font(.system(size: 13, weight: ahead > 0 ? .semibold : .regular))
                        .foregroundStyle(GitSurface.accent)
                        .buttonStyle(.plain)
                    }
                    .fixedSize()
                }
            }

            if showBranchDrawer && status.isRoot {
                Divider()
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(status.branches, id: \.self) { branch in
                        let current = branch == status.branch
                        Button {
                            guard !current else { return }
                            prepare(.init(action: .switchBranch, branch: branch), "切换到 \(branch)？")
                        } label: {
                            HStack {
                                Text(verbatim: branch)
                                    .font(.system(size: 13, weight: current ? .semibold : .regular, design: .monospaced))
                                    .foregroundStyle(current ? GitSurface.accent : .primary)
                                Spacer()
                                if current {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(GitSurface.accent)
                                }
                            }
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(current)
                    }
                }

                Divider()
                HStack(spacing: 8) {
                    TextField("新分支名称", text: $branchName)
                        .font(.system(size: 13, design: .monospaced))
                        .textFieldStyle(.plain)
                    Button("新建") {
                        let trimmed = branchName.trimmingCharacters(in: .whitespacesAndNewlines)
                        prepare(.init(action: .createBranch, branch: trimmed), "创建并切换到 \(trimmed)？")
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? Color.secondary : GitSurface.accent)
                    .buttonStyle(.plain)
                    .disabled(branchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.top, 2)
            }

            if !status.isRoot {
                Text("子目录仅支持暂存与查看差异")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(GitSurface.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func changesCard(_ status: GitRepoStatusSnapshot) -> some View {
        let stagedFiles = status.files.filter(\.staged)
        let unstagedFiles = status.files.filter(\.unstaged)
        let canCommit = !stagedFiles.isEmpty && !commitMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        return VStack(alignment: .leading, spacing: 10) {
            if status.isRoot {
                HStack(alignment: .bottom, spacing: 8) {
                    TextField("提交说明", text: $commitMessage, axis: .vertical)
                        .font(.system(size: 14))
                        .lineLimit(1...4)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                    Button {
                        prepare(.init(action: .commit, message: commitMessage), "提交到 \(status.branch)？")
                    } label: {
                        Text("提交")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(canCommit ? .white : .secondary)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 7.5)
                            .background(
                                canCommit ? GitSurface.accent : Color.primary.opacity(0.06),
                                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canCommit)
                }
            }

            if status.files.isEmpty {
                Text("工作区干净")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 2)
            } else {
                if !stagedFiles.isEmpty {
                    fileGroupSection(
                        title: "已暂存",
                        files: stagedFiles,
                        staged: true,
                        showTreeToggle: true
                    )
                }
                if !stagedFiles.isEmpty && !unstagedFiles.isEmpty {
                    Divider()
                }
                if !unstagedFiles.isEmpty {
                    fileGroupSection(
                        title: "未暂存",
                        files: unstagedFiles,
                        staged: false,
                        showTreeToggle: stagedFiles.isEmpty
                    )
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(GitSurface.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func fileGroupSection(
        title: String,
        files: [GitFileStatusEntry],
        staged: Bool,
        showTreeToggle: Bool
    ) -> some View {
        let groupPrefix = staged ? "s:" : "u:"
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("\(title) \(files.count)")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Spacer()

                if showTreeToggle {
                    Button {
                        treeMode.toggle()
                    } label: {
                        Image(systemName: treeMode ? "list.bullet.indent" : "list.bullet")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 22)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(treeMode ? "切换为列表" : "切换为目录树")
                }

                Button(staged ? "全部取消" : "全部暂存") {
                    prepare(.init(action: staged ? .unstage : .stage), (staged ? "取消暂存" : "暂存") + "全部文件？")
                }
                .font(.system(size: 12.5))
                .foregroundStyle(GitSurface.accent)
                .buttonStyle(.plain)
            }

            VStack(alignment: .leading, spacing: 0) {
                if treeMode {
                    let roots = GitFileTreeNode.build(from: files)
                    let scopedCollapsed = Set(
                        collapsedFolders.compactMap { key in
                            key.hasPrefix(groupPrefix) ? String(key.dropFirst(groupPrefix.count)) : nil
                        }
                    )
                    let flattened = GitFileTreeNode.flatten(roots, collapsed: scopedCollapsed)
                    ForEach(flattened) { node in
                        if let entry = node.file {
                            fileLeafRow(entry: entry, staged: staged, depth: node.depth, showDirectory: false)
                        } else {
                            folderRow(node: node, groupPrefix: groupPrefix, isCollapsed: scopedCollapsed.contains(node.id))
                        }
                    }
                } else {
                    ForEach(files) { entry in
                        fileLeafRow(entry: entry, staged: staged, depth: 0, showDirectory: true)
                    }
                }
            }
        }
    }

    private func folderRow(node: GitFileTreeNode, groupPrefix: String, isCollapsed: Bool) -> some View {
        let storageKey = groupPrefix + node.id
        return Button {
            if collapsedFolders.contains(storageKey) {
                collapsedFolders.remove(storageKey)
            } else {
                collapsedFolders.insert(storageKey)
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.tertiary)
                    .frame(width: 11)
                Text(verbatim: node.name)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
            }
            .padding(.vertical, 5)
            .padding(.leading, CGFloat(node.depth) * 14)
            .background(alignment: .leading) { indentGuides(depth: node.depth) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func fileLeafRow(entry: GitFileStatusEntry, staged: Bool, depth: Int, showDirectory: Bool) -> some View {
        let code = entry.badgeCode(staged: staged)
        let counts = entry.lineCounts(staged: staged)

        return HStack(spacing: 6) {
            NavigationLink {
                GitPatchPage(
                    chat: chat,
                    scope: scope,
                    operation: .init(action: .diff, path: entry.path, staged: staged),
                    title: entry.fileName
                )
            } label: {
                HStack(spacing: 6) {
                    Text(verbatim: entry.fileName.replacingOccurrences(of: "\n", with: "↵"))
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if showDirectory && !entry.directoryPath.isEmpty {
                        Text(verbatim: entry.directoryPath)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 4)
                    if let counts {
                        diffCountsText(added: counts.added, removed: counts.deleted)
                    }
                    Text(verbatim: String(code.prefix(1)))
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 14)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                run(.init(action: staged ? .unstage : .stage, path: entry.path, expectedVersion: status?.version))
            } label: {
                Image(systemName: staged ? "minus" : "plus")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(GitSurface.accent)
                    .frame(width: 26, height: 26)
                    .background(Color.primary.opacity(0.05), in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel((staged ? "取消暂存 " : "暂存 ") + entry.path)
        }
        .padding(.leading, CGFloat(depth) * 14)
        .background(alignment: .leading) { indentGuides(depth: depth) }
    }

    private func indentGuides(depth: Int) -> some View {
        HStack(spacing: 0) {
            ForEach(0..<depth, id: \.self) { _ in
                ZStack(alignment: .leading) {
                    Color.clear.frame(width: 14)
                    Rectangle()
                        .fill(Color.primary.opacity(0.10))
                        .frame(width: 1)
                        .padding(.leading, 5)
                }
            }
        }
    }

    private func commitsGraphCard(_ status: GitRepoStatusSnapshot) -> some View {
        let layout = GitGraphLayout.build(
            commits: status.commits,
            headOID: status.headOID,
            branchName: status.branch,
            workingFileCount: status.files.count
        )
        let stagedCount = status.files.filter(\.staged).count
        let unstagedCount = status.files.filter(\.unstaged).count

        return VStack(alignment: .leading, spacing: 4) {
            Text("提交")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 11)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(layout.rows) { row in
                    if let commit = row.commit {
                        commitGraphRow(row: row, commit: commit, laneCount: layout.laneCount, status: status)
                    } else {
                        workingTreeRow(row: row, laneCount: layout.laneCount, stagedCount: stagedCount, unstagedCount: unstagedCount)
                    }
                }
            }
            .padding(.horizontal, 6)
            .padding(.bottom, 8)
        }
        .background(GitSurface.cardBackground, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func workingTreeRow(row: GitGraphLayout.Row, laneCount: Int, stagedCount: Int, unstagedCount: Int) -> some View {
        let parts = [
            stagedCount > 0 ? "\(stagedCount) 已暂存" : nil,
            unstagedCount > 0 ? "\(unstagedCount) 未暂存" : nil
        ].compactMap { $0 }.joined(separator: " · ")

        return HStack(spacing: 6) {
            Text("未提交")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            Text(parts)
                .font(.system(size: 12))
                .foregroundStyle(.tertiary)
            Spacer(minLength: 0)
        }
        .frame(minHeight: 34)
        .padding(.leading, GitGraphRailCanvas.railWidth(for: laneCount) + 6)
        .padding(.trailing, 8)
        .background(alignment: .leading) {
            GitGraphRailCanvas(row: row, laneCount: laneCount, nodeAnchorY: 17)
        }
    }

    private func commitGraphRow(
        row: GitGraphLayout.Row,
        commit: GitCommitEntry,
        laneCount: Int,
        status: GitRepoStatusSnapshot
    ) -> some View {
        let leadingWidth = GitGraphRailCanvas.railWidth(for: laneCount) + 6
        let metaItems: [String] = [
            String(commit.id.prefix(7)),
            commit.author,
            commit.timestamp.map { Self.timestampFormatter.string(from: Date(timeIntervalSince1970: TimeInterval($0))) }
        ].compactMap { item in
            guard let item, !item.isEmpty else { return nil }
            return item
        }

        return VStack(alignment: .leading, spacing: 3) {
            NavigationLink {
                GitPatchPage(
                    chat: chat,
                    scope: scope,
                    operation: .init(action: .diff, commitID: commit.id),
                    title: String(commit.id.prefix(8))
                )
            } label: {
                VStack(alignment: .leading, spacing: 3) {
                    Text(verbatim: commit.subject.isEmpty ? "无标题提交" : commit.subject)
                        .font(.system(size: 13.5, weight: row.nodeStyle == .headCommit ? .semibold : .regular))
                        .foregroundStyle(commit.subject.isEmpty ? .secondary : .primary)
                        .lineLimit(1)

                    HStack(spacing: 6) {
                        Text(verbatim: metaItems.joined(separator: " · "))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if !commit.refs.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 5) {
                        ForEach(commit.refs) { badge in
                            refTagView(badge: badge, status: status)
                        }
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(.vertical, 7)
        .padding(.trailing, 8)
        .padding(.leading, leadingWidth)
        .background(alignment: .leading) {
            GitGraphRailCanvas(row: row, laneCount: laneCount, nodeAnchorY: 16)
        }
    }

    @ViewBuilder
    private func refTagView(badge: GitCommitRefBadge, status: GitRepoStatusSnapshot) -> some View {
        let isCurrent = badge.kind == .headBranch || badge.kind == .headDetached
        let canSwitch = status.isRoot && badge.kind == .localBranch && badge.name != status.branch
        let pill = Text(verbatim: badge.name)
            .font(.system(size: 11, weight: isCurrent ? .semibold : .regular, design: .monospaced))
            .foregroundStyle(isCurrent ? GitSurface.accent : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                isCurrent ? GitSurface.accent.opacity(0.12) : Color.primary.opacity(0.055),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )

        if canSwitch {
            Button {
                prepare(.init(action: .switchBranch, branch: badge.name), "切换到 \(badge.name)？")
            } label: {
                pill
            }
            .buttonStyle(.plain)
        } else {
            pill
        }
    }

    private func prepare(_ operation: GitOperationRequest, _ title: String) {
        var request = operation
        request.expectedVersion = status?.version
        prompt = title
        confirm = request
    }

    private func run(_ request: GitOperationRequest) {
        guard !writing else { return }
        writing = true
        Task {
            defer { writing = false; refreshToken &+= 1 }
            do {
                _ = try await chat.requestGit(request, in: scope)
                if request.action == .commit { commitMessage = "" }
                if request.action == .createBranch { branchName = "" }
                actionMessage = "已完成"
            } catch { actionMessage = error.localizedDescription }
        }
    }
}

struct GitPatchPage: View {
    @ObservedObject var chat: ProjectChatClient
    let scope: ChatWorkspaceScope
    let operation: GitOperationRequest
    let title: String
    @State private var patch: String?
    @State private var failure: String?
    @State private var wrapLines = true

    var body: some View {
        Group {
            if let failure {
                ContentUnavailableView(failure, systemImage: "exclamationmark.circle")
            } else if let patch {
                ChatDiffContent(patch: patch, wrapLines: wrapLines, chat: chat, scope: scope)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(GitSurface.groupedBackground.ignoresSafeArea())
        .navigationTitle(title)
        #if !os(macOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if patch != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        wrapLines.toggle()
                    } label: {
                        Image(systemName: wrapLines ? "arrow.left.and.right.text.vertical" : "text.word.spacing")
                    }
                    .accessibilityLabel(wrapLines ? "横向滚动" : "自动换行")
                }
            }
        }
        .task(id: chat.ready && chat.supportsWorkspaceTools ? (chat.gitUpdates[scope.project] ?? 0) : nil) {
            guard chat.ready else {
                if patch == nil { failure = "主机离线，重连后会刷新差异。" }
                return
            }
            repeat {
                do {
                    let result = try await chat.requestGit(operation, in: scope)
                    guard !Task.isCancelled else { return }
                    patch = result.diff ?? ""
                    failure = nil
                } catch { if !Task.isCancelled { failure = error.localizedDescription } }
                guard operation.commitID == nil, chat.ready else { return }
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
            } while !Task.isCancelled
        }
    }
}
