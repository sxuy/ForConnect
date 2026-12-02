import SwiftUI
import UIKit

/// Standalone macOS Terminal.app-styled session sheet, isolated from chat history.
struct TerminalSessionSheet: View {
    @ObservedObject var chat: ProjectChatClient
    @ObservedObject var window: TerminalSessionState
    let minimize: () -> Void
    let close: () -> Void
    @State private var scrollPosition = ScrollPosition(edge: .bottom)

    private var connected: Bool { chat.ready && chat.hostID == window.hostID }
    private var connectionStatus: String {
        if chat.hostID != window.hostID { return "尚未连接此主机" }
        return connected ? "已连接" : chat.status
    }
    private var canSend: Bool {
        let command = window.draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return connected && !command.isEmpty && command.utf8.count <= 16_000
    }

    private let bgDark = Color(red: 0.11, green: 0.12, blue: 0.14)
    private let barDark = Color(red: 0.18, green: 0.19, blue: 0.22)
    private let promptGreen = Color(red: 0.33, green: 0.85, blue: 0.48)
    private let pathCyan = Color(red: 0.42, green: 0.76, blue: 0.98)

    private var windowTitle: String {
        "\(window.hostLabel) — zsh — \(window.cwd)"
    }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Divider().overlay(Color.white.opacity(0.1))
            terminalViewport
            Divider().overlay(Color.white.opacity(0.1))
            quickKeyStrip.fixedSize(horizontal: false, vertical: true)
            commandPromptBar.fixedSize(horizontal: false, vertical: true)
        }
        .background(bgDark.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .interactiveDismissDisabled()
    }

    private var titleBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 8) {
                Button(action: close) {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.37, blue: 0.34))
                        .frame(width: 14, height: 14)
                        .overlay {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.black.opacity(0.65))
                        }
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭并结束终端会话")
                .accessibilityIdentifier("terminal.window.close")

                Button(action: minimize) {
                    Circle()
                        .fill(Color(red: 1.0, green: 0.74, blue: 0.18))
                        .frame(width: 14, height: 14)
                        .overlay {
                            Image(systemName: "minus")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.black.opacity(0.65))
                        }
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("最小化收起终端")
            }

            Spacer(minLength: 4)

            HStack(spacing: 5) {
                Image(systemName: "apple.terminal.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.7))
                Text(windowTitle)
                    .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            Spacer(minLength: 4)

            HStack(spacing: 12) {
                Button {
                    chat.interruptTerminal(window)
                } label: {
                    Text("⌃C")
                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                        .foregroundStyle(window.running ? Color.orange : .white.opacity(0.75))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("发送中断信号")

                Button {
                    window.entries.removeAll()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.75))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清屏")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(barDark)
    }

    private var terminalViewport: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                Text(connectionStatus)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.45))
                    .padding(.bottom, 2)

                ForEach(window.entries) { entry in
                    VStack(alignment: .leading, spacing: 4) {
                        if !entry.command.isEmpty {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(window.hostLabel)
                                    .foregroundStyle(promptGreen)
                                Text(entry.cwd)
                                    .foregroundStyle(pathCyan)
                                Text("%")
                                    .foregroundStyle(.white.opacity(0.65))
                                Text(entry.command)
                                    .foregroundStyle(.white)
                                    .fontWeight(.medium)
                            }
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                        }

                        if !entry.output.isEmpty {
                            Text(entry.output)
                                .font(.system(size: 12.5, design: .monospaced))
                                .foregroundStyle(Color(white: 0.90))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }

                        if entry.running {
                            HStack(spacing: 6) {
                                ProgressView()
                                    .controlSize(.mini)
                                    .tint(promptGreen)
                                Text("正在执行…")
                                    .font(.system(size: 11.5, design: .monospaced))
                                    .foregroundStyle(.white.opacity(0.5))
                            }
                        } else if let code = entry.exitCode, code != 0 {
                            Text("exit \(code)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color(red: 1.0, green: 0.42, blue: 0.42))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.red.opacity(0.16), in: RoundedRectangle(cornerRadius: 4))
                        }
                    }
                    .contextMenu {
                        if !entry.command.isEmpty {
                            Button("复制命令", systemImage: "terminal") {
                                UIPasteboard.general.string = entry.command
                            }
                        }
                        if !entry.output.isEmpty {
                            Button("复制输出", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = entry.output
                            }
                        }
                    }
                    .id(entry.id)
                }
            }
            .padding(12)
        }
        .defaultScrollAnchor(.bottom)
        .scrollDismissesKeyboard(.never)
        .scrollPosition($scrollPosition)
        .onChange(of: window.entries, initial: true) { _, _ in
            scrollPosition.scrollTo(edge: .bottom)
        }
        .onScrollGeometryChange(for: CGSize.self) { geometry in
            CGSize(width: geometry.containerSize.width, height: geometry.visibleRect.height)
        } action: { _, _ in
            scrollPosition.scrollTo(edge: .bottom)
        }
    }

    private var quickKeyStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                keyCap("Tab") { window.draft += "    " }
                keyCap("⌃C") { chat.interruptTerminal(window) }
                keyCap("↑") { navigateHistory(delta: -1) }
                keyCap("↓") { navigateHistory(delta: 1) }
                keyCap("cd ~") { window.draft = "cd ~" }
                keyCap("git status") { window.draft = "git status --short" }
                ForEach(["/", "-", "|", "~", "&&", "*"], id: \.self) { token in
                    keyCap(token) { window.draft += token }
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
        }
        .scrollDismissesKeyboard(.never)
        .background(Color(red: 0.15, green: 0.16, blue: 0.18))
    }

    private func keyCap(_ label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white.opacity(0.9))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var commandPromptBar: some View {
        HStack(spacing: 8) {
            Text(window.cwd)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(pathCyan)
                .lineLimit(1)
            Text("%")
                .font(.system(size: 13.5, weight: .bold, design: .monospaced))
                .foregroundStyle(promptGreen)

            TerminalCommandField(text: $window.draft, submit: submitCommand)
                .frame(maxWidth: .infinity)
                .frame(height: 34)

            Button(action: submitCommand) {
                Image(systemName: "return")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(canSend ? ChatTheme.accent : Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
            .buttonStyle(.plain)
            .disabled(!canSend)
            .accessibilityLabel("执行命令")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(barDark)
    }

    private func submitCommand() {
        guard canSend else { return }
        let command = window.draft
        window.draft = ""
        window.historyCursor = nil
        chat.runTerminalCommand(command, in: window)
    }

    private func navigateHistory(delta: Int) {
        let hist = window.history
        guard !hist.isEmpty else { return }
        let nextIndex: Int
        if let current = window.historyCursor {
            nextIndex = current + delta
        } else {
            nextIndex = delta < 0 ? hist.count - 1 : hist.count
        }
        if nextIndex >= hist.count {
            window.historyCursor = nil
            window.draft = ""
        } else {
            let clamped = max(0, nextIndex)
            window.historyCursor = clamped
            window.draft = hist[clamped]
        }
    }
}

// UITextField lets Return submit without resigning first responder.
private struct TerminalCommandField: UIViewRepresentable {
    @Binding var text: String
    let submit: () -> Void

    final class Field: UITextField {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                DispatchQueue.main.async { [weak self] in
                    guard let self, window != nil else { return }
                    becomeFirstResponder()
                }
            }
        }
    }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var field: TerminalCommandField
        init(_ field: TerminalCommandField) { self.field = field }
        @objc func edited(_ sender: UITextField) { field.text = sender.text ?? "" }
        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            if textField.markedTextRange == nil { field.submit() }
            return false
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIView(context: Context) -> Field {
        let view = Field()
        view.delegate = context.coordinator
        view.addTarget(context.coordinator, action: #selector(Coordinator.edited), for: .editingChanged)
        view.placeholder = "输入 zsh 命令…"
        view.accessibilityLabel = "终端命令"
        view.overrideUserInterfaceStyle = .dark
        view.font = .monospacedSystemFont(ofSize: 14, weight: .regular)
        view.textColor = .white
        view.autocapitalizationType = .none
        view.autocorrectionType = .no
        view.smartDashesType = .no
        view.smartQuotesType = .no
        view.spellCheckingType = .no
        view.keyboardType = .asciiCapable
        view.returnKeyType = .send
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }
    func updateUIView(_ view: Field, context: Context) {
        context.coordinator.field = self
        if view.text != text, view.markedTextRange == nil { view.text = text }
    }
}
