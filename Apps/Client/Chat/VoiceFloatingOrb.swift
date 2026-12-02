import AVKit
import SwiftUI

/// Draggable voice floating orb inside the normal chat room.
/// Scales dynamically with real-time duplex audio loudness and expands on tap.
struct VoiceFloatingOrbOverlay: View {
    @ObservedObject var feed: CallLiveFeed
    var hangup: () -> Void

    @State private var expanded = false
    @State private var anchoredLeading = false
    @State private var verticalOffset: CGFloat = 86
    @GestureState private var dragTranslation: CGSize = .zero

    private let orbBaseSize: CGFloat = 58

    var body: some View {
        GeometryReader { proxy in
            let safeTop: CGFloat = 14
            let safeBottom = max(safeTop + 40, proxy.size.height - 96)
            let clampedY = min(safeBottom, max(safeTop, verticalOffset + dragTranslation.height))
            let baseX: CGFloat = anchoredLeading
                ? 14 + (expanded ? 128 : orbBaseSize / 2)
                : proxy.size.width - 14 - (expanded ? 128 : orbBaseSize / 2)
            let currentX = min(proxy.size.width - 36, max(36, baseX + dragTranslation.width))

            orbContainer
                .position(x: currentX, y: clampedY)
                .gesture(
                    DragGesture(minimumDistance: 6)
                        .updating($dragTranslation) { value, state, _ in
                            state = value.translation
                        }
                        .onEnded { value in
                            let finalX = baseX + value.translation.width
                            let finalY = min(safeBottom, max(safeTop, verticalOffset + value.translation.height))
                            withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
                                anchoredLeading = finalX < proxy.size.width / 2
                                verticalOffset = finalY
                            }
                        }
                )
        }
        .allowsHitTesting(true)
    }

    @ViewBuilder
    private var orbContainer: some View {
        if expanded {
            HStack(spacing: 10) {
                orbButton(size: 44)
                VStack(alignment: .leading, spacing: 2) {
                    Text(feed.projectName.isEmpty ? "语音通话" : feed.projectName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    if let start = feed.startedAt {
                        Text(start, style: .timer)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.8))
                    } else {
                        Text(feed.stageText)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }
                .frame(minWidth: 58, alignment: .leading)

                if feed.localAudio {
                    Button {
                        feed.toggleMute()
                    } label: {
                        Image(systemName: feed.muted ? "mic.slash.fill" : "mic.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(feed.muted ? .red : .white)
                            .frame(width: 34, height: 34)
                            .background(Color.white.opacity(feed.muted ? 0.92 : 0.16), in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(feed.muted ? "取消静音" : "静音")

                    CompactAudioRoutePicker()
                        .frame(width: 32, height: 32)
                        .background(Color.white.opacity(0.16), in: Circle())
                }

                Button(action: hangup) {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.red, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("挂断语音通话")
            }
            .padding(.leading, 8)
            .padding(.trailing, 10)
            .padding(.vertical, 7)
            .background(Color(red: 0.10, green: 0.13, blue: 0.18).opacity(0.94), in: Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.14), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.28), radius: 14, y: 6)
            .transition(.scale(scale: 0.88).combined(with: .opacity))
        } else {
            orbButton(size: orbBaseSize)
                .transition(.scale(scale: 0.9).combined(with: .opacity))
        }
    }

    private func orbButton(size: CGFloat) -> some View {
        let level = feed.combinedLevel
        let dynamicScale = 1.0 + CGFloat(level) * 0.38
        return Button {
            withAnimation(.spring(response: 0.28, dampingFraction: 0.8)) {
                expanded.toggle()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [
                                Color(red: 0.35, green: 0.68, blue: 1.0).opacity(0.32 + level * 0.36),
                                Color.clear
                            ],
                            center: .center,
                            startRadius: size * 0.25,
                            endRadius: size * (0.68 + CGFloat(level) * 0.35)
                        )
                    )
                    .frame(width: size * 1.48, height: size * 1.48)
                    .scaleEffect(dynamicScale)

                TimelineView(.animation) { context in
                    let t = context.date.timeIntervalSinceReferenceDate
                    ZStack {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color(red: 0.20, green: 0.48, blue: 0.96),
                                        Color(red: 0.46, green: 0.73, blue: 0.99),
                                        Color(red: 0.88, green: 0.95, blue: 1.0)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                        ForEach(0..<3, id: \.self) { idx in
                            let phase = Double(idx) * 2.1
                            let speed = 1.1 + level * 2.8
                            Ellipse()
                                .fill(Color.white.opacity(0.68))
                                .frame(width: size * 0.56, height: size * 0.28)
                                .offset(
                                    x: cos(t * speed * 0.7 + phase) * (size * 0.16),
                                    y: sin(t * speed * 0.55 + phase) * (size * 0.15) + size * 0.10
                                )
                                .blur(radius: size * 0.08)
                        }
                        if feed.muted {
                            Image(systemName: "mic.slash.fill")
                                .font(.system(size: size * 0.30, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.25), radius: 2)
                        } else if !expanded, let start = feed.startedAt {
                            Text(start, style: .timer)
                                .font(.system(size: 10.5, weight: .bold).monospacedDigit())
                                .foregroundStyle(Color(red: 0.08, green: 0.22, blue: 0.48))
                                .lineLimit(1)
                                .minimumScaleFactor(0.7)
                                .padding(.horizontal, 4)
                        } else if !expanded {
                            Image(systemName: "waveform")
                                .font(.system(size: size * 0.30, weight: .semibold))
                                .foregroundStyle(Color(red: 0.08, green: 0.22, blue: 0.48))
                        }
                    }
                    .frame(width: size, height: size)
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.white.opacity(0.65), lineWidth: 1.2))
                    .scaleEffect(dynamicScale)
                    .shadow(color: Color(red: 0.22, green: 0.52, blue: 0.96).opacity(0.38 + level * 0.3), radius: 10, y: 4)
                }
            }
            .animation(.interpolatingSpring(stiffness: 260, damping: 20), value: level)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "收起通话控制" : "展开通话控制")
    }
}

private struct CompactAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = UIColor(red: 0.35, green: 0.74, blue: 1.0, alpha: 1.0)
        view.prioritizesVideoDevices = false
        return view
    }
    func updateUIView(_ uiView: AVRoutePickerView, context: Context) {}
}
