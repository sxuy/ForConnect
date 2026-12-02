import AVKit
import SwiftUI

/// Voice call presented inside the chat: large streaming captions, a floating
/// sky orb, an "ask" field for mid-call text turns, mute and hang up.
struct VoiceCallStage: View {
    @ObservedObject var feed: CallLiveFeed
    @ObservedObject var chat: ProjectChatClient
    let hostName: String
    var minimize: () -> Void
    @State private var draft = ""
    @FocusState private var focused: Bool

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            captions
            LinearGradient(colors: [.clear, .black.opacity(0.92), .black], startPoint: .top, endPoint: .bottom)
                .frame(height: 230).allowsHitTesting(false)
            VStack(spacing: 14) {
                if let tool = feed.transcript.tool {
                    Label(tool, systemImage: "hammer.fill").font(.footnote.weight(.medium)).foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 12).padding(.vertical, 6).background(.white.opacity(0.12), in: Capsule())
                        .transition(.opacity)
                }
                CallOrb(state: feed.stage == .live || feed.stage == .deviceVoice ? feed.transcript.orb : .idle)
                    .frame(width: 112, height: 112)
                    .accessibilityLabel(orbLabel)
                controls
            }
            .padding(.horizontal, 16).padding(.bottom, 8)
        }
        .safeAreaInset(edge: .top, spacing: 0) { header }
        .environment(\.colorScheme, .dark)
        .toolbar(.hidden, for: .navigationBar)
        .animation(.easeInOut(duration: 0.25), value: feed.transcript.tool)
    }

    private var header: some View {
        HStack {
            circleButton("chevron.down", label: "收起通话", action: minimize)
            Spacer()
            VStack(spacing: 2) {
                Text(feed.projectName.isEmpty ? hostName : feed.projectName).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                Group {
                    if let start = feed.startedAt, feed.stage == .live || feed.stage == .deviceVoice {
                        HStack(spacing: 4) {
                            if feed.stage == .deviceVoice { Text("设备端语音 ·") }
                            Text(start, style: .timer).monospacedDigit()
                        }
                    } else { Text(feed.stageText) }
                }
                .font(.system(size: 13)).foregroundStyle(.white.opacity(0.6))
            }
            .foregroundStyle(.white)
            Spacer()
            if feed.localAudio {
                RoutePicker().frame(width: 48, height: 48).background(Color.white.opacity(0.12), in: Circle())
                    .accessibilityLabel("音频输出")
            } else {
                Color.clear.frame(width: 48, height: 48)
            }
        }
        .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
        .background(Color.black)
    }

    private var captions: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if feed.transcript.captions.isEmpty {
                        Text(placeholder).font(.system(size: 22, weight: .regular)).foregroundStyle(.white.opacity(0.45))
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.top, 40)
                    }
                    ForEach(feed.transcript.captions) { caption in
                        captionView(caption).id(caption.id)
                    }
                    Color.clear.frame(height: 1).id("caption-end")
                }
                .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 250)
            }
            .defaultScrollAnchor(.bottom)
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: feed.transcript.captions.last?.text) { _, _ in
                reader.scrollTo("caption-end", anchor: .bottom)
            }
        }
    }

    @ViewBuilder private func captionView(_ caption: CallCaption) -> some View {
        switch caption.speaker {
        case .assistant:
            MessageText(text: caption.text, size: 21, color: .white)
                .lineSpacing(5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
        case .user:
            Text(caption.text.isEmpty ? "…" : caption.text)
                .font(.system(size: 17))
                .foregroundStyle(.white.opacity(caption.final ? 0.75 : 0.5))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Color.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
                .padding(.leading, 48)
        }
    }

    private var placeholder: String {
        switch feed.stage {
        case .live, .deviceVoice: feed.localAudio || feed.stage == .deviceVoice ? "我在听，请直接说话。" : "通话在 iPhone 上进行，转写会显示在这里。"
        default: feed.stageText
        }
    }
    private var orbLabel: String {
        switch feed.transcript.orb {
        case .idle: feed.stageText
        case .listening: "正在聆听"
        case .userSpeaking: "你在说话"
        case .thinking: "正在思考"
        case .speaking: "正在回答"
        }
    }

    private var controls: some View {
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "plus").font(.system(size: 20, weight: .regular)).foregroundStyle(.white.opacity(0.9))
                TextField("", text: $draft, prompt: Text("询问 \(hostName)").foregroundStyle(.white.opacity(0.45)), axis: .vertical)
                    .lineLimit(1...4)
                    .focused($focused)
                    .foregroundStyle(.white)
                    .submitLabel(.send)
                    .onSubmit(sendDraft)
                if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(action: sendDraft) {
                        Image(systemName: "arrow.up.circle.fill").font(.system(size: 26)).foregroundStyle(.white)
                    }.accessibilityLabel("发送")
                }
            }
            .padding(.horizontal, 16).frame(minHeight: 56)
            .background(Color.white.opacity(0.1), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.08)))
            if feed.localAudio {
                Button { feed.toggleMute() } label: {
                    Image(systemName: feed.muted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: 20, weight: .medium))
                        .foregroundStyle(feed.muted ? .black : .white)
                        .frame(width: 56, height: 56)
                        .background(feed.muted ? Color.white : Color.white.opacity(0.12), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(feed.muted ? "取消静音" : "静音")
            }
            Button { chat.end() } label: {
                Image(systemName: "xmark").font(.system(size: 22, weight: .semibold)).foregroundStyle(.black)
                    .frame(width: 56, height: 56).background(Color.white, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("挂断")
        }
    }

    private func circleButton(_ symbol: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol).font(.system(size: 18, weight: .semibold)).foregroundStyle(.white)
                .frame(width: 48, height: 48).background(Color.white.opacity(0.12), in: Circle())
        }
        .buttonStyle(.plain).accessibilityLabel(label)
    }

    private func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        guard chat.room != nil, chat.ready else { chat.notice = "通话会话尚未就绪"; return }
        chat.post(text); draft = ""
    }
}

/// Sky orb driven only by call state, not by audio levels.
struct CallOrb: View {
    var state: CallOrbState
    var body: some View {
        TimelineView(.animation) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                Circle().fill(LinearGradient(colors: [Color(red: 0.25, green: 0.45, blue: 0.92), Color(red: 0.55, green: 0.72, blue: 0.98), Color(red: 0.93, green: 0.96, blue: 1.0)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                ForEach(0..<4, id: \.self) { index in
                    let phase = Double(index) * 1.7
                    Ellipse().fill(Color.white.opacity(0.75))
                        .frame(width: 70, height: 34)
                        .offset(x: cos(t * speed * 0.6 + phase) * 26, y: sin(t * speed * 0.45 + phase) * 22 + 18)
                        .blur(radius: 9)
                }
            }
            .clipShape(Circle())
            .rotationEffect(.degrees(state == .thinking ? t * 50 : 0))
            .scaleEffect(scale(t))
            .shadow(color: Color(red: 0.4, green: 0.6, blue: 1.0).opacity(glow), radius: 26)
        }
        .animation(.easeInOut(duration: 0.3), value: state)
    }
    private var speed: Double {
        switch state {
        case .idle: 0.6
        case .listening: 1.0
        case .userSpeaking: 2.6
        case .thinking: 1.8
        case .speaking: 2.2
        }
    }
    private var glow: Double { state == .speaking || state == .userSpeaking ? 0.6 : 0.3 }
    private func scale(_ t: Double) -> Double {
        switch state {
        case .idle: 0.9 + 0.015 * sin(t * 1.2)
        case .listening: 1.0 + 0.025 * sin(t * 1.6)
        case .userSpeaking: 1.08 + 0.05 * sin(t * 7)
        case .thinking: 0.96 + 0.02 * sin(t * 3)
        case .speaking: 1.03 + 0.06 * abs(sin(t * 5.3)) * (0.6 + 0.4 * abs(sin(t * 1.3)))
        }
    }
}

private struct RoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white; view.activeTintColor = .white
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ view: AVRoutePickerView, context: Context) {}
}

/// Telegram-style green bar while a minimized voice call is running.
struct CallReturnBar: View {
    @ObservedObject var feed: CallLiveFeed
    var open: () -> Void
    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: feed.muted ? "mic.slash.fill" : "phone.fill")
                Text(feed.projectName.isEmpty ? "语音通话" : feed.projectName).lineLimit(1)
                Spacer()
                if let start = feed.startedAt { Text(start, style: .timer).monospacedDigit() } else { Text(feed.stageText) }
                Image(systemName: "chevron.up")
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14).frame(height: 36)
            .frame(maxWidth: .infinity)
            .background(ChatTheme.callGreen)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("轻点返回通话")
    }
}
