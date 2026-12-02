import AVFoundation
import CallKit
import PushKit
import UIKit
import WebRTC
import ForConnectCore

/// CallKit owns activation. The desktop audio device never supplies the microphone track.
@MainActor final class ProjectPhone: NSObject, @preconcurrency CXProviderDelegate, @preconcurrency PKPushRegistryDelegate {
    static let shared = ProjectPhone()
    private let provider: CXProvider
    private let controller = CXCallController()
    private var registry: PKPushRegistry?
    private weak var chat: ProjectChatClient?
    private var selectHost: ((String) -> Bool)?
    private var id: UUID?
    private var incoming = false
    private var authorized = false
    private var answering: CXCallAction?
    private var media: ProjectVoiceMedia?
    private var token: Data?
    private var timeout: Task<Void, Never>?
    private var reportedConnected = false
    private var announced = false
    private var answered = false
    private var callMode: VoiceProviderMode = .codexSubscription
    private var muted = false
    private var priorAudio: RTCAudioSessionConfiguration?
    private weak var feed: CallLiveFeed?
    override init() {
        let config = CXProviderConfiguration()
        config.supportedHandleTypes = [.generic]; config.maximumCallsPerCallGroup = 1; config.maximumCallGroups = 1
        config.supportsVideo = false
        provider = CXProvider(configuration: config)
        super.init(); provider.setDelegate(self, queue: .main)
    }
    /// Streams captions, ownership and mute state into the in-app call stage.
    func attach(feed: CallLiveFeed) {
        self.feed = feed
        feed.setMutedAction = { [weak self] value in self?.requestMute(value) }
    }
    private func requestMute(_ value: Bool) {
        guard let id else { return }
        controller.request(CXTransaction(action: CXSetMutedCallAction(call: id, muted: value))) { _ in }
    }
    func install(chat: ProjectChatClient, selectHost: @escaping (String) -> Bool) {
        guard [.phone, .pad].contains(UIDevice.current.userInterfaceIdiom) else { return }
        self.chat = chat; self.selectHost = selectHost
        chat.phoneEvent = { [weak self] in self?.receive($0) }
        chat.localHangup = { [weak self] call in
            guard let self, id == call else { return }
            controller.request(CXTransaction(action: CXEndCallAction(call: call))) { _ in }
        }
        chat.didConnect = { [weak self, weak chat] in
            guard let self, let chat else { return }
            registerToken()
            if let id, incoming { chat.send(ChatPacket(kind: "lookup", call: id)) }
        }
        if registry == nil {
            let registry = PKPushRegistry(queue: .main)
            self.registry = registry; registry.delegate = self; registry.desiredPushTypes = [.voIP]
        }
    }
    func pushRegistry(_ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType) {
        token = pushCredentials.token; registerToken()
    }
    func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
        token = Data(); registerToken()
    }
    private func registerToken() {
        guard let token, let chat, chat.ready else { return }
        var m = RelayMessage("voipRegister")
        m.token = token.map { String(format: "%02x", $0) }.joined()
        m.stage = Bundle.main.object(forInfoDictionaryKey: "FCPushEnvironment") as? String
        chat.link?.transport.send(m)
    }
    func pushRegistry(_ registry: PKPushRegistry, didReceiveIncomingPushWith payload: PKPushPayload, for type: PKPushType, completion: @escaping () -> Void) {
        let call = (payload.dictionaryPayload["call"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
        let host = payload.dictionaryPayload["host"] as? String
        reportIncoming(call, name: "ForConnect", completion: completion)
        guard id == call, let host, selectHost?(host) == true else {
            provider.reportCall(with: call, endedAt: Date(), reason: .failed)
            if id == call { cleanup() }; return
        }
        if chat?.ready == true { chat?.send(ChatPacket(kind: "lookup", call: call)) }
    }
    private func reportIncoming(_ call: UUID, name: String, completion: @escaping () -> Void) {
        let update = CXCallUpdate(); update.localizedCallerName = name
        update.remoteHandle = CXHandle(type: .generic, value: name)
        update.supportsDTMF = false; update.supportsGrouping = false; update.supportsHolding = false
        if id == nil { id = call; incoming = true; armTimeout(call); feed?.audioOwnership(true) }
        provider.reportNewIncomingCall(with: call, update: update) { [weak self] error in
            Task { @MainActor in
                if let error = error as NSError?, error.code != CXErrorCodeIncomingCallError.callUUIDAlreadyExists.rawValue, self?.id == call {
                    self?.fail("系统未接收此次来电")
                }
                completion()
            }
        }
    }
    private func receive(_ p: ChatPacket) {
        guard let call = p.call else { return }
        switch p.kind {
        case "incoming":
            if id == nil { reportIncoming(call, name: p.text ?? "ForConnect") {} }
            guard id == call else { return }
            callMode = p.voiceConfig?.mode ?? chat?.voiceConfig.mode ?? .codexSubscription
            authorized = true
            let update = CXCallUpdate(); update.localizedCallerName = p.text
            provider.reportCall(with: call, updated: update); beginIfReady()
        case "outgoing":
            guard id == nil else { return }
            callMode = p.voiceConfig?.mode ?? chat?.voiceConfig.mode ?? .codexSubscription
            id = call; incoming = false; authorized = true; armTimeout(call); feed?.audioOwnership(true)
            let handle = CXHandle(type: .generic, value: p.text ?? "项目 Codex")
            controller.request(CXTransaction(action: CXStartCallAction(call: call, handle: handle))) { [weak self] error in
                if error != nil { Task { @MainActor in self?.fail("系统无法发起通话") } }
            }
        case "state":
            if id == call, p.text == "通话中" {
                timeout?.cancel()
                if !incoming, !reportedConnected {
                    reportedConnected = true; provider.reportOutgoingCall(with: call, connectedAt: Date())
                }
            }
        case "deviceVoice":
            guard id == call else { return }
            fail("Mac 未能接通实时语音，请更新 Host 或在「项目电话」中检查语音服务。")
        case "answerSDP":
            guard id == call, let text = p.text, let media else { return }
            media.answer(text)
        case "voiceICE":
            guard id == call, let cand = p.iceCandidate, let media else { return }
            media.addRemoteCandidate(cand)
        case "ended":
            guard id == call else { return }
            provider.reportCall(with: call, endedAt: Date(), reason: .remoteEnded); cleanup()
        default: break
        }
    }
    private func armTimeout(_ call: UUID) {
        timeout?.cancel()
        timeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(50)) } catch { return }
            if self?.id == call { self?.fail("主机或语音服务响应超时") }
        }
    }
    private func beginIfReady() {
        guard let id, answered, authorized, !announced else { return }; announced = true
        Task {
            guard await AVAudioApplication.requestRecordPermission() else { if self.id == id { fail("麦克风权限未开启") }; return }
            guard self.id == id else { return }
            do {
                RemotePlaybackAudioDevice.setVoiceActive(true)
                priorAudio = RTCAudioSessionConfiguration.webRTC()
                let config = RTCAudioSessionConfiguration()
                config.category = AVAudioSession.Category.playAndRecord.rawValue
                config.mode = AVAudioSession.Mode.voiceChat.rawValue
                config.categoryOptions = [.allowBluetoothHFP]
                RTCAudioSessionConfiguration.setWebRTC(config)
                try AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP])
                RTCAudioSession.sharedInstance().useManualAudio = true
                let transport = chat?.link?.transport
                let servers = transport?.ice ?? []
                let media = ProjectVoiceMedia(trickleICE: callMode == .thirdPartyRealtime,
                                              iceServers: servers.isEmpty ? transport?.rawICE ?? [] : servers)
                self.media = media
                media.onEvent = { [weak self] event in
                    guard self?.id == id else { return }
                    self?.feed?.realtime(event)
                }
                media.onLevels = { [weak self] input, output in
                    guard self?.id == id else { return }
                    self?.feed?.updateLevels(input: input, output: output)
                }
                media.onOffer = { [weak self] sdp in
                    guard self?.id == id else { return }
                    guard self?.chat?.ready == true else { self?.fail("主机信令已断开"); return }
                    self?.chat?.send(ChatPacket(kind: "offer", text: sdp, call: id))
                }
                media.onICECandidate = { [weak self] cand in
                    guard self?.id == id, self?.chat?.ready == true else { return }
                    self?.chat?.send(ChatPacket(kind: "voiceICE", call: id, iceCandidate: cand))
                }
                media.onConnected = { [weak self] in
                    guard let self, self.id == id else { return }
                    chat?.send(ChatPacket(kind: "connected", call: id))
                }
                media.onNegotiated = { [weak self] in
                    guard self?.id == id else { return }
                    self?.answering?.fulfill(); self?.answering = nil
                }
                media.onFailure = { [weak self] in if self?.id == id { self?.fail("实时语音连接中断") } }
                guard chat?.ready == true else { fail("主机连接已断开"); return }
                answering?.fulfill(); answering = nil; armTimeout(id)
                media.start()
            } catch { fail("无法启用双向通话音频") }
        }
    }
    private func fail(_ reason: String) {
        guard let id else { return }
        chat?.send(ChatPacket(kind: "end", text: reason, call: id)); chat?.notice = reason
        provider.reportCall(with: id, endedAt: Date(), reason: .failed); cleanup()
    }
    private func cleanup() {
        timeout?.cancel(); timeout = nil
        muted = false
        reportedConnected = false
        answering?.fail(); answering = nil; id = nil; announced = false; incoming = false; answered = false; authorized = false
        media?.stop(); media = nil
        feed?.updateLevels(input: 0, output: 0)
        feed?.audioOwnership(false); feed?.mutedChanged(false)
        if let priorAudio {
            RTCAudioSessionConfiguration.setWebRTC(priorAudio); self.priorAudio = nil
            RemotePlaybackAudioDevice.setVoiceActive(false)
        }
    }
    func providerDidReset(_ provider: CXProvider) { if let id { chat?.send(ChatPacket(kind: "end", call: id)) }; cleanup() }
    func provider(_ provider: CXProvider, perform action: CXStartCallAction) {
        guard action.callUUID == id else { action.fail(); return }
        provider.reportOutgoingCall(with: action.callUUID, startedConnectingAt: Date()); answered = true; answering = action; beginIfReady()
    }
    func provider(_ provider: CXProvider, perform action: CXAnswerCallAction) {
        guard action.callUUID == id else { action.fail(); return }
        answered = true; answering = action; beginIfReady()
    }
    func provider(_ provider: CXProvider, perform action: CXEndCallAction) {
        if action.callUUID == id { chat?.send(ChatPacket(kind: "end", text: answered ? "通话结束" : "已拒接", call: id)); cleanup() }
        action.fulfill()
    }
    func provider(_ provider: CXProvider, perform action: CXSetMutedCallAction) {
        guard action.callUUID == id else { action.fail(); return }
        muted = action.isMuted; media?.track?.isEnabled = !muted; action.fulfill()
        feed?.mutedChanged(muted)
    }
    func provider(_ provider: CXProvider, didActivate audioSession: AVAudioSession) {
        let audio = RTCAudioSession.sharedInstance(); audio.audioSessionDidActivate(audioSession); audio.isAudioEnabled = true
    }
    func provider(_ provider: CXProvider, didDeactivate audioSession: AVAudioSession) {
        let audio = RTCAudioSession.sharedInstance(); audio.isAudioEnabled = false; audio.audioSessionDidDeactivate(audioSession)
    }
}

private final class ProjectVoiceMedia: NSObject, RTCPeerConnectionDelegate, RTCDataChannelDelegate {
    private let factory = RTCPeerConnectionFactory()
    private let trickleICE: Bool
    private let iceServers: [RelayICE]
    private var peer: RTCPeerConnection?
    private var events: RTCDataChannel?
    private var levelTimer: Timer?
    private var iceConnected = false
    private var remoteDescriptionSet = false
    private var offerSent = false
    private var pendingRemoteCandidates: [VoiceICECandidatePayload] = []
    private(set) var track: RTCAudioTrack?
    var onEvent: (([String: Any]) -> Void)?
    var onLevels: ((Double, Double) -> Void)?
    var onOffer: ((String) -> Void)?
    var onICECandidate: ((VoiceICECandidatePayload) -> Void)?
    var onNegotiated: (() -> Void)?
    var onConnected: (() -> Void)?
    var onFailure: (() -> Void)?

    init(trickleICE: Bool = false, iceServers: [RelayICE] = []) {
        self.trickleICE = trickleICE
        self.iceServers = iceServers
        super.init()
    }

    private static func prepareICE(_ raw: [RelayICE]) -> [RelayICE] {
        DesktopTransportMode.direct.iceServers(from: raw)
    }

    func start() {
        let config = RTCConfiguration(); config.sdpSemantics = .unifiedPlan
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let createdPeer: RTCPeerConnection?
        if trickleICE || !iceServers.isEmpty {
            let prepared = Self.prepareICE(iceServers)
            config.bundlePolicy = .maxBundle
            config.tcpCandidatePolicy = .disabled
            config.iceTransportPolicy = .all
            config.candidateNetworkPolicy = .all
            config.continualGatheringPolicy = trickleICE ? .gatherContinually : .gatherOnce
            config.iceServers = prepared.map {
                RTCIceServer(
                    urlStrings: $0.urls,
                    username: $0.username,
                    credential: $0.credential,
                    tlsCertPolicy: .secure,
                    hostname: $0.tlsHostname
                )
            }
            createdPeer = factory.peerConnection(with: config, constraints: constraints, delegate: self)
        } else {
            createdPeer = factory.peerConnection(with: config, constraints: constraints, delegate: self)
        }
        guard let peer = createdPeer else { onFailure?(); return }
        self.peer = peer
        let audio = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "voice")
        track = audio; peer.add(audio, streamIds: ["project-call"])
        let channel = peer.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration())
        channel?.delegate = self
        events = channel
        peer.offer(for: constraints) { [weak self] offer, _ in
            guard let offer else { DispatchQueue.main.async { self?.onFailure?() }; return }
            peer.setLocalDescription(offer) { error in
                DispatchQueue.main.async {
                    guard let self, self.peer === peer else { return }
                    guard error == nil else { self.onFailure?(); return }
                    if self.trickleICE || peer.iceGatheringState == .complete {
                        self.sendLocalOffer(peer)
                    } else {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.sendLocalOffer(peer) }
                    }
                }
            }
        }
    }
    func answer(_ text: String) {
        peer?.setRemoteDescription(RTCSessionDescription(type: .answer, sdp: trickleICE ? DesktopUDPPolicy.filteringSDP(text) : text)) { [weak self] error in
            DispatchQueue.main.async {
                guard let self else { return }
                if error != nil {
                    self.onFailure?()
                } else {
                    self.remoteDescriptionSet = true
                    let queued = self.pendingRemoteCandidates
                    self.pendingRemoteCandidates.removeAll()
                    for item in queued {
                        let cand = RTCIceCandidate(sdp: item.sdp, sdpMLineIndex: item.sdpMLineIndex, sdpMid: item.sdpMid)
                        self.peer?.add(cand) { _ in }
                    }
                    self.onNegotiated?()
                }
            }
        }
    }
    func addRemoteCandidate(_ payload: VoiceICECandidatePayload) {
        guard DesktopUDPPolicy.allowsCandidate(payload.sdp) else { return }
        if !remoteDescriptionSet {
            pendingRemoteCandidates.append(payload)
            return
        }
        let candidate = RTCIceCandidate(sdp: payload.sdp, sdpMLineIndex: payload.sdpMLineIndex, sdpMid: payload.sdpMid)
        peer?.add(candidate) { _ in }
    }
    func stop() {
        levelTimer?.invalidate(); levelTimer = nil
        remoteDescriptionSet = false
        pendingRemoteCandidates.removeAll()
        peer?.delegate = nil; events?.delegate = nil; events?.close(); peer?.close(); peer = nil; events = nil; track = nil; iceConnected = false
    }
    private func startLevelSampling() {
        levelTimer?.invalidate()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            guard let self, let peer = self.peer else { return }
            peer.statistics { [weak self] report in
                var inbound = 0.0
                var outbound = 0.0
                for stat in report.statistics.values {
                    let kind = stat.values["kind"] as? String
                    if stat.type == "inbound-rtp", (kind == nil || kind == "audio"),
                       let level = (stat.values["audioLevel"] as? NSNumber)?.doubleValue {
                        inbound = max(inbound, Self.boostedLevel(level))
                    } else if stat.type == "media-source", (kind == nil || kind == "audio"),
                              let level = (stat.values["audioLevel"] as? NSNumber)?.doubleValue {
                        outbound = max(outbound, Self.boostedLevel(level))
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    self?.onLevels?(outbound, inbound)
                }
            }
        }
    }
    private static func boostedLevel(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0.001 else { return 0 }
        return min(1, pow(min(1, raw * 3.4), 0.62))
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange state: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if state == .connected || state == .completed {
                self.iceConnected = true
                self.startLevelSampling()
                self.onConnected?()
            }
            if state == .failed { self.onFailure?() }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    private func sendLocalOffer(_ connection: RTCPeerConnection) {
        guard peer === connection, !offerSent, let description = connection.localDescription else { return }
        offerSent = true
        onOffer?(description.sdp)
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
        if !trickleICE, newState == .complete {
            DispatchQueue.main.async { [weak self] in self?.sendLocalOffer(peerConnection) }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard DesktopUDPPolicy.allowsCandidate(candidate.sdp) else { return }
        guard trickleICE else { return }
        let payload = VoiceICECandidatePayload(
            sdp: candidate.sdp,
            sdpMLineIndex: candidate.sdpMLineIndex,
            sdpMid: candidate.sdpMid
        )
        DispatchQueue.main.async { [weak self] in
            self?.onICECandidate?(payload)
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        if dataChannel.label == "oai-events" {
            dataChannel.delegate = self
            events = dataChannel
        }
    }
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard !buffer.isBinary,
              let object = try? JSONSerialization.jsonObject(with: buffer.data) as? [String: Any],
              let eventType = object["type"] as? String else { return }
        let caption = CaptionEvent(object)
        DispatchQueue.main.async { [weak self] in
            if let caption { self?.onEvent?(caption.fields) }
        }
        if eventType == "session.closed" || eventType == "error" {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                if !self.iceConnected || eventType == "session.closed" {
                    self.onFailure?()
                }
            }
        }
    }
}

/// Sendable copy of the caption-relevant fields of one realtime event. Audio
/// payloads and unrelated fields are dropped before leaving the WebRTC thread.
private struct CaptionEvent: Sendable {
    let type: String
    let eventID: String?
    let itemID: String?
    let delta: String?
    let transcript: String?
    let text: String?
    let itemType: String?
    let itemName: String?
    init?(_ object: [String: Any]) {
        guard let type = object["type"] as? String,
              type.hasPrefix("response.") || type.hasPrefix("input_audio_buffer.") || type.hasPrefix("output_audio_buffer.")
                || type.hasPrefix("conversation.item.input_audio_transcription.") else { return nil }
        self.type = type
        eventID = object["event_id"] as? String; itemID = object["item_id"] as? String
        delta = object["delta"] as? String; transcript = object["transcript"] as? String; text = object["text"] as? String
        let item = object["item"] as? [String: Any]
        itemType = item?["type"] as? String; itemName = item?["name"] as? String
    }
    var fields: [String: Any] {
        var result: [String: Any] = ["type": type]
        result["event_id"] = eventID; result["item_id"] = itemID; result["delta"] = delta
        result["transcript"] = transcript; result["text"] = text
        if let itemType { var item: [String: Any] = ["type": itemType]; item["name"] = itemName; result["item"] = item }
        return result
    }
}
