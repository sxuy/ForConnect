import SwiftUI

extension EnvironmentValues {
    @Entry var openTerminalWindow: (_ hostName: String, _ initialCommand: String?) -> Void = { _, _ in }
    @Entry var activateTerminalHost: (String) -> Bool = { _ in false }
}

extension View {
    func terminalWorkspace(_ chat: ProjectChatClient) -> some View {
        modifier(TerminalWorkspace(chat: chat))
    }

    // Sheets have their own safe area and presentation hierarchy.
    func terminalSheet<Content: View>(_ chat: ProjectChatClient, isPresented: Binding<Bool>,
                                     onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) { content().terminalWorkspace(chat) }
    }
}

private struct TerminalWorkspace: ViewModifier {
    enum Route { case cards, terminal(TerminalSessionState) }
    @ObservedObject var chat: ProjectChatClient
    @Environment(\.activateTerminalHost) private var activateHost
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var cardAnimation
    @State private var route: Route?
    @State private var presented = false
    @GestureState private var pull: CGFloat = 0

    func body(content: Content) -> some View {
        VStack(spacing: 0) {
            content
                .frame(maxHeight: .infinity)
            if let last = chat.terminalWindows.last {
                dock(last)
                    .background(.regularMaterial, ignoresSafeAreaEdges: .bottom)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
            .environment(\.openTerminalWindow) { name, command in
                if let window = chat.openTerminal(hostName: name, initialCommand: command) {
                    route = .terminal(window)
                    presented = true
                }
            }
            .accessibilityHidden(presented)
            .allowsHitTesting(!presented)
            .sheet(isPresented: $presented, onDismiss: { route = nil }) {
                switch route {
                case .terminal(let window):
                    TerminalSessionSheet(chat: chat, window: window, minimize: { presented = false }, close: {
                        chat.closeTerminal(window)
                        presented = false
                    })
                    .presentationDetents([.large])
                    .presentationDragIndicator(.hidden)
                    .id(window.id)
                    .matchedGeometryEffect(id: window.id, in: cardAnimation)
                case .cards:
                    cards
                        .presentationBackground(.ultraThinMaterial)
                case nil:
                    Color.clear
                }
            }
            .onChange(of: chat.terminalWindows.map(\.id)) { _, ids in
                if ids.isEmpty { presented = false }
                if case .terminal(let window) = route, !ids.contains(window.id) { presented = false }
            }
    }

    private func restore(_ window: TerminalSessionState) {
        if chat.hostID != window.hostID { _ = activateHost(window.hostID) }
        let fromCards = presented
        withAnimation(fromCards && !reduceMotion ? .snappy(duration: 0.35) : nil) {
            chat.bringTerminalToFront(window)
            route = .terminal(window)
        }
        presented = true
    }

    private func expandDock() {
        if chat.terminalWindows.count > 1 {
            route = .cards
            presented = true
        } else if let only = chat.terminalWindows.first {
            restore(only)
        }
    }

    private func dock(_ window: TerminalSessionState) -> some View {
        let count = chat.terminalWindows.count
        return HStack(spacing: 0) {
            if count == 1 {
                Button {
                    closeCard(window)
                } label: {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }
                .accessibilityLabel("关闭底部终端窗口")
            }
            Button(action: expandDock) {
                HStack(spacing: 10) {
                    Image(systemName: count > 1 ? "square.stack.3d.up.fill" : "terminal")
                    if count == 1 { TerminalWindowTitle(window: window) }
                    else { Text("\(count) 个终端窗口") }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.up").font(.caption.bold())
                }
                .padding(.leading, count == 1 ? 0 : 16)
                .padding(.trailing, 16)
                .frame(maxWidth: .infinity, minHeight: 44)
                .contentShape(Rectangle())
            }
            .accessibilityIdentifier("terminal.dock.expand")
            .accessibilityHint(count > 1 ? "展开终端窗口预览" : "恢复终端")
        }
        .buttonStyle(.plain)
        .font(.subheadline.weight(.semibold))
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 15))
        .overlay { RoundedRectangle(cornerRadius: 15).strokeBorder(.primary.opacity(0.12)) }
        .background(alignment: .top) {
            if count > 1 {
                RoundedRectangle(cornerRadius: 12).fill(.thinMaterial)
                    .padding(.horizontal, 6).offset(y: -4)
            }
        }
        .offset(y: reduceMotion ? 0 : -min(pull * 0.35, 26))
        .padding(.horizontal, 6)
        .padding(.top, count > 1 ? 7 : 3)
        .contentShape(Rectangle())
        .simultaneousGesture(DragGesture(minimumDistance: 10)
            .updating($pull) { value, state, _ in state = max(0, -value.translation.height) }
            .onEnded { value in
                if value.translation.height < -24 || value.predictedEndTranslation.height < -60 { expandDock() }
            })
    }

    private func closeCard(_ window: TerminalSessionState) {
        if chat.hostID != window.hostID { _ = activateHost(window.hostID) }
        withAnimation(reduceMotion ? nil : .snappy) { chat.closeTerminal(window) }
    }

    private var cards: some View {
        GeometryReader { proxy in
            let height = max(180, min(proxy.size.height * 0.47, 380))
            let step = max(94, min(height * 0.8, (proxy.size.height - height - 16) / CGFloat(max(1, chat.terminalWindows.count - 1))))
            VStack(spacing: 0) {
                HStack {
                    Text("终端窗口").font(.headline)
                    Spacer()
                    Button("收起") { presented = false }
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
                ScrollView {
                    VStack(spacing: step - height) {
                        ForEach(chat.terminalWindows) { window in
                            TerminalPreviewCard(window: window, restore: { restore(window) }, close: { closeCard(window) })
                                .frame(height: height)
                                .matchedGeometryEffect(id: window.id, in: cardAnimation)
                                .rotation3DEffect(.degrees(reduceMotion ? 0 : -9), axis: (x: 1, y: 0, z: 0), anchor: .top, perspective: 0.6)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 620)
                    .frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
    }
}

private struct TerminalWindowTitle: View {
    @ObservedObject var window: TerminalSessionState
    var body: some View {
        Text(verbatim: "\(window.hostLabel) · \(window.cwd)")
            .lineLimit(1).truncationMode(.middle)
    }
}

private struct TerminalPreviewCard: View {
    @ObservedObject var window: TerminalSessionState
    let restore: () -> Void
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("关闭此终端")
                Button(action: restore) {
                    HStack(spacing: 8) {
                        Image(systemName: "terminal")
                        TerminalWindowTitle(window: window)
                        Spacer()
                        Text("#\(window.number)").foregroundStyle(.secondary).padding(.trailing, 14)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
            }
            .font(.subheadline.weight(.semibold))
            .background(.white.opacity(0.09))
            Button(action: restore) {
                VStack(alignment: .leading, spacing: 8) {
                    if let last = window.entries.last {
                        Text(verbatim: "% " + last.command).foregroundStyle(.mint).lineLimit(2)
                        Text(verbatim: String(last.output.suffix(1400))).lineLimit(7)
                        if last.running { ProgressView().controlSize(.small) }
                    } else {
                        Text(verbatim: window.cwd + " % " + window.draft).foregroundStyle(.mint)
                    }
                    Spacer(minLength: 0)
                }
                .font(.system(.footnote, design: .monospaced))
                .padding(14)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
            }
            .accessibilityLabel("恢复终端，\(window.hostLabel)，\(window.cwd)")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .background(Color(red: 0.11, green: 0.12, blue: 0.14))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay { RoundedRectangle(cornerRadius: 18).strokeBorder(.white.opacity(0.19)) }
        .shadow(color: .black.opacity(0.28), radius: 8, y: 4)
    }
}
