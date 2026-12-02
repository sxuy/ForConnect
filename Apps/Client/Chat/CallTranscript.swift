import Combine
import Foundation

struct CallCaption: Identifiable, Equatable {
    enum Speaker: Equatable { case user, assistant }
    var id: String
    var speaker: Speaker
    var text: String
    var final: Bool
}

enum CallOrbState: Equatable { case idle, listening, userSpeaking, thinking, speaking }

/// Pure reducer for realtime data channel events. It never stores raw events,
/// only the visible caption text for the live call.
struct CallTranscript: Equatable {
    private(set) var captions: [CallCaption] = []
    private(set) var orb: CallOrbState = .idle
    private(set) var tool: String?
    private(set) var realtimeEvents = 0
    private var seenEvents: [String] = []
    static let captionLimit = 80

    @discardableResult mutating func apply(_ event: [String: Any]) -> Bool {
        guard let type = event["type"] as? String else { return false }
        if let eventID = event["event_id"] as? String {
            if seenEvents.contains(eventID) { return false }
            seenEvents.append(eventID)
            if seenEvents.count > 256 { seenEvents.removeFirst(seenEvents.count - 256) }
        }
        let item = event["item_id"] as? String
        switch type {
        case "input_audio_buffer.speech_started":
            orb = .userSpeaking
            if let item { placeholder(item, .user) }
        case "input_audio_buffer.speech_stopped", "input_audio_buffer.committed":
            if orb == .userSpeaking { orb = .thinking }
            if let item { placeholder(item, .user) }
        case "conversation.item.input_audio_transcription.delta":
            guard let item, let delta = event["delta"] as? String else { return false }
            append(delta, to: item, .user)
        case "conversation.item.input_audio_transcription.completed":
            guard let item else { return false }
            finish(item, .user, text: event["transcript"] as? String)
        case "conversation.item.input_audio_transcription.failed":
            guard let item else { return false }
            finish(item, .user, text: nil)
        case "response.created":
            if orb != .speaking { orb = .thinking }
        case "response.output_audio_transcript.delta", "response.audio_transcript.delta",
             "response.output_text.delta", "response.text.delta":
            guard let item, let delta = event["delta"] as? String else { return false }
            orb = .speaking; tool = nil
            append(delta, to: item, .assistant)
        case "response.output_audio_transcript.done", "response.audio_transcript.done":
            guard let item else { return false }
            finish(item, .assistant, text: event["transcript"] as? String)
        case "response.output_text.done", "response.text.done":
            guard let item else { return false }
            finish(item, .assistant, text: event["text"] as? String)
        case "response.output_item.added":
            guard let added = event["item"] as? [String: Any], added["type"] as? String == "function_call" else { return false }
            tool = Self.toolLabel(added["name"] as? String); orb = .thinking
        case "response.function_call_arguments.delta":
            if tool == nil { tool = Self.toolLabel(nil) }
            orb = .thinking
        case "output_audio_buffer.started":
            orb = .speaking
        case "output_audio_buffer.stopped", "output_audio_buffer.cleared":
            if orb == .speaking { orb = .listening }
        case "response.done":
            tool = nil
            if orb != .userSpeaking { orb = .listening }
        default:
            return false
        }
        realtimeEvents += 1
        return true
    }

    static func toolLabel(_ name: String?) -> String {
        guard let name, !name.isEmpty else { return "正在交给 Codex…" }
        return "正在交给 Codex · \(name)"
    }

    mutating func setOrb(_ state: CallOrbState) { orb = state }

    /// Local captions: device speech recognition, synthesized speech progress or
    /// whole lines pushed by the Host.
    mutating func upsert(_ id: String, _ speaker: CallCaption.Speaker, text: String, final: Bool) {
        if let index = captions.firstIndex(where: { $0.id == id }) {
            captions[index].text = text; captions[index].final = final
        } else {
            guard !text.isEmpty else { return }
            captions.append(CallCaption(id: id, speaker: speaker, text: text, final: final)); trim()
        }
    }

    private mutating func placeholder(_ id: String, _ speaker: CallCaption.Speaker) {
        guard !captions.contains(where: { $0.id == id }) else { return }
        captions.append(CallCaption(id: id, speaker: speaker, text: "", final: false)); trim()
    }
    private mutating func append(_ delta: String, to id: String, _ speaker: CallCaption.Speaker) {
        if let index = captions.firstIndex(where: { $0.id == id }) {
            guard !captions[index].final else { return }
            captions[index].text += delta
        } else {
            captions.append(CallCaption(id: id, speaker: speaker, text: delta, final: false)); trim()
        }
    }
    private mutating func finish(_ id: String, _ speaker: CallCaption.Speaker, text: String?) {
        let cleaned = text?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let index = captions.firstIndex(where: { $0.id == id }) {
            if let cleaned, !cleaned.isEmpty { captions[index].text = cleaned }
            captions[index].final = true
            if captions[index].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { captions.remove(at: index) }
        } else if let cleaned, !cleaned.isEmpty {
            captions.append(CallCaption(id: id, speaker: speaker, text: cleaned, final: true)); trim()
        }
    }
    private mutating func trim() {
        if captions.count > Self.captionLimit { captions.removeFirst(captions.count - Self.captionLimit) }
    }
}

/// Live call state for the voice call stage. Captions only live in memory.
@MainActor final class CallLiveFeed: ObservableObject {
    enum Stage: Equatable { case idle, dialing, ringing, connecting, live, deviceVoice }
    @Published private(set) var transcript = CallTranscript()
    @Published private(set) var stage: Stage = .idle
    @Published private(set) var startedAt: Date?
    @Published private(set) var muted = false
    @Published var minimized = false
    @Published private(set) var inputLevel: Double = 0
    @Published private(set) var outputLevel: Double = 0
    /// True while this device owns the CallKit audio for the call.
    @Published private(set) var localAudio = false
    @Published private(set) var projectName = ""
    var setMutedAction: ((Bool) -> Void)?
    var describeHost: (() -> (id: String, name: String)?)?
    private unowned let chat: ProjectChatClient
    private let log: CallLogStore
    private var bag: Set<AnyCancellable> = []
    @Published private var activeCall: UUID?

    init(chat: ProjectChatClient, log: CallLogStore) {
        self.chat = chat; self.log = log
        chat.$callID.removeDuplicates().sink { [weak self] in self?.callChanged($0) }.store(in: &bag)
        chat.$callState.removeDuplicates().sink { [weak self] in self?.stateChanged($0) }.store(in: &bag)
    }

    var active: Bool { activeCall != nil }
    var combinedLevel: Double {
        let effectiveIn = muted ? 0 : inputLevel
        return min(1, max(effectiveIn, outputLevel))
    }
    var stageText: String {
        switch stage {
        case .idle: ""
        case .dialing: "正在呼叫…"
        case .ringing: localAudio ? "正在响铃…" : "等待 iPhone 接听…"
        case .connecting: "正在接通…"
        case .live: "通话中"
        case .deviceVoice: "设备端语音"
        }
    }

    func realtime(_ event: [String: Any]) {
        guard activeCall != nil else { return }
        transcript.apply(event)
    }
    func audioOwnership(_ local: Bool) { localAudio = local }
    func mutedChanged(_ value: Bool) {
        muted = value
        if value { inputLevel = 0 }
    }
    func toggleMute() { setMutedAction?(!muted) }
    func updateLevels(input: Double, output: Double) {
        guard activeCall != nil else { return }
        let clampedIn = muted ? 0 : min(1, max(0, input))
        let clampedOut = min(1, max(0, output))
        inputLevel = inputLevel * 0.35 + clampedIn * 0.65
        outputLevel = outputLevel * 0.35 + clampedOut * 0.65
    }
    func userPartial(_ id: String, text: String, final: Bool) {
        guard activeCall != nil else { return }
        transcript.upsert(id, .user, text: text, final: final)
        transcript.setOrb(final ? .thinking : .userSpeaking)
    }
    func speaking(_ id: String, text: String, final: Bool) {
        guard activeCall != nil else { return }
        transcript.upsert(id, .assistant, text: text, final: final)
        transcript.setOrb(final ? .listening : .speaking)
    }

    private func callChanged(_ id: UUID?) {
        if let id, activeCall != id {
            activeCall = id; transcript = CallTranscript(); stage = .dialing; startedAt = nil; minimized = false
            inputLevel = 0; outputLevel = 0
            projectName = chat.projects.first { $0.id == chat.project }?.name ?? ""
            let host = describeHost?()
            log.begin(call: id, kind: .voice, hostID: host?.id ?? chat.hostID ?? "", hostName: host?.name ?? "Mac", project: projectName)
        } else if id == nil, let previous = activeCall {
            log.finish(call: previous, connectedAt: startedAt)
            activeCall = nil; stage = .idle; startedAt = nil; minimized = false; muted = false; localAudio = false
            inputLevel = 0; outputLevel = 0
        }
    }
    private func stateChanged(_ text: String) {
        guard activeCall != nil else { return }
        switch text {
        case "正在拨号": stage = .dialing
        case "等待 iPhone 接听": stage = .ringing
        case "正在接通": stage = .connecting
        case "通话中":
            if stage != .deviceVoice { stage = .live }
            if startedAt == nil { startedAt = Date() }
            if transcript.orb == .idle { transcript.setOrb(.listening) }
        case "正在切换至设备端语音":
            stage = .deviceVoice
            if startedAt == nil { startedAt = Date() }
            transcript.setOrb(.listening)
        default: break
        }
        if chat.project != nil, projectName.isEmpty { projectName = chat.projects.first { $0.id == chat.project }?.name ?? "" }
    }
}
