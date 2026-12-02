import Foundation
import SwiftUI

/// Client-local slash commands. Every `/` input stays strictly on the client
/// device and is never forwarded into remote Codex session history.
enum ChatCommand: String, CaseIterable, Identifiable {
    case sync, new, project, threads, sh, status, clear, diff
    case model, effort, cancel
    case call, desktop, files, received, diag, settings, help

    static let menuItems: [ChatCommand] = [
        .sync, .new, .project, .threads, .model, .effort, .sh, .call, .desktop, .status, .clear, .help
    ]

    var id: String { rawValue }
    var trigger: String { "/" + rawValue }

    var title: String {
        switch self {
        case .sync: "管理同步的项目与会话"
        case .project: "切换当前工作项目"
        case .threads: "查看并切换历史会话"
        case .new: "在当前项目新建会话"
        case .sh: "打开 macOS 独立终端会话"
        case .status: "查看当前会话与语音配置状态"
        case .clear: "清空当前会话本机缓存视图"
        case .diff: "在独立终端查看 Git 改动"
        case .model: "切换 Mac 的 Codex 模型"
        case .effort: "切换模型推理档位"
        case .cancel: "取消本机等待状态"
        case .call: "语音通话"
        case .desktop: "视频通话（远程桌面）"
        case .files: "发送文件到 Mac"
        case .received: "已接收的文件"
        case .diag: "网络诊断"
        case .settings: "桌面与触控设置"
        case .help: "指令帮助"
        }
    }

    var symbol: String {
        switch self {
        case .sync: "arrow.triangle.2.circlepath.circle.fill"
        case .project: "folder.fill"
        case .threads: "clock.arrow.circlepath"
        case .new: "square.and.pencil"
        case .sh: "terminal.fill"
        case .clear: "trash.slash.fill"
        case .model: "cpu.fill"
        case .effort: "dial.high.fill"
        case .diff: "doc.text.magnifyingglass"
        case .status: "chart.bar.fill"
        case .cancel: "stop.circle.fill"
        case .call: "phone.fill"
        case .desktop: "video.fill"
        case .files: "paperclip"
        case .received: "tray.and.arrow.down.fill"
        case .diag: "network"
        case .settings: "gearshape.fill"
        case .help: "questionmark.circle.fill"
        }
    }

    var iconTint: Color {
        switch self {
        case .sync: Color(red: 0.16, green: 0.54, blue: 0.96)
        case .project: Color(red: 0.20, green: 0.56, blue: 0.96)
        case .threads: Color(red: 0.56, green: 0.40, blue: 0.94)
        case .new: Color(red: 0.16, green: 0.72, blue: 0.58)
        case .sh: Color(red: 0.22, green: 0.25, blue: 0.30)
        case .clear: Color(red: 0.88, green: 0.42, blue: 0.24)
        case .model: Color(red: 0.36, green: 0.44, blue: 0.92)
        case .effort: Color(red: 0.96, green: 0.58, blue: 0.18)
        case .diff: Color(red: 0.18, green: 0.66, blue: 0.78)
        case .status: Color(red: 0.22, green: 0.74, blue: 0.38)
        case .cancel: Color(red: 0.92, green: 0.28, blue: 0.28)
        case .call: ChatTheme.callGreen
        case .desktop: Color(red: 0.55, green: 0.40, blue: 0.95)
        case .files, .received, .diag, .settings, .help: ChatTheme.accent
        }
    }

    enum Parsed: Equatable {
        case empty
        case local(ChatCommand, argument: String)
        case unknownLocal(command: String, message: String)
        case remote(String)
    }

    static func parse(_ raw: String) -> Parsed {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .empty }
        guard text.hasPrefix("/") else { return .remote(text) }
        let head = text.prefix { !$0.isWhitespace }
        let name = head.dropFirst().split(separator: "@", maxSplits: 1).first.map { String($0).lowercased() } ?? ""
        let triggerToken = String(head)
        guard let command = ChatCommand(rawValue: name) else {
            return .unknownLocal(
                command: triggerToken,
                message: "未知本地指令 \(triggerToken)，输入 /help 查看可用指令。"
            )
        }
        let argument = text.dropFirst(head.count).trimmingCharacters(in: .whitespacesAndNewlines)
        return .local(command, argument: argument)
    }

    static var helpSummaryText: String {
        let items = [
            "/sync · 管理同步的 Project 与 Session",
            "/new · 在当前项目新建会话",
            "/project · 切换项目",
            "/threads · 查看当前项目会话",
            "/model · 切换 Mac 默认模型",
            "/effort · 切换推理档位",
            "/call · 发起语音通话",
            "/desktop · 打开远程桌面",
            "/sh [cmd] · 打开独立终端",
            "/status · 查看当前会话与语音状态",
            "/clear · 清空当前会话本机缓存"
        ]
        return "可用指令：\n" + items.joined(separator: "\n")
    }

    /// Suggestions while the draft is still a bare command token.
    static func suggestions(for draft: String) -> [ChatCommand] {
        guard draft.hasPrefix("/"), !draft.contains(where: \.isWhitespace) else { return [] }
        let token = draft.dropFirst().lowercased()
        if token.isEmpty { return menuItems }
        return allCases.filter { $0.rawValue.hasPrefix(token) }
    }
}
