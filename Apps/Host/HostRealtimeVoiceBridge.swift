import Foundation
import AVFoundation
import WebRTC
import ForConnectCore

struct HostThirdPartyVoiceRuntimeConfig: Sendable {
    var preset: ThirdPartyVoicePreset
    var endpointURL: String
    var model: String
    var voice: String
    var apiKey: String
}

/// Headless WebRTC audio device for Host-side Realtime bridging.
/// Never opens any macOS hardware microphone or speaker:
/// - Playout pulls 48kHz mono PCM16 from the remote iPhone peer, decimates 2:1 to 24kHz, and streams to WebSocket.
/// - Recording upsamples 24kHz mono PCM16 from WebSocket 1:2 to 48kHz and feeds the remote iPhone peer.
final class HeadlessVoiceAudioDevice: NSObject, RTCAudioDevice, @unchecked Sendable {
    private let lock = NSLock()
    private weak var delegate: RTCAudioDeviceDelegate?
    private var playing = false
    private var recording = false
    private var tickInFlight = false

    private let timerQueue = DispatchQueue(label: "org.forconnect.app.headless-voice-adm", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    private var playoutScratch = [Int16](repeating: 0, count: 480)
    private var recordScratch = [Int16](repeating: 0, count: 480)
    private var uplinkAccumulator24k = Data()
    private var downlinkPCM48k = Data()
    private var downlinkReadOffset = 0
    private var lastUpsampleSample: Int16 = 0
    private var playoutSampleTime: Float64 = 0
    private var recordSampleTime: Float64 = 0

    var onUplinkPCM24k: (@Sendable (Data) -> Void)?

    var deviceInputSampleRate: Double { 48_000 }
    var inputIOBufferDuration: TimeInterval { 0.01 }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { 0.01 }
    var deviceOutputSampleRate: Double { 48_000 }
    var outputIOBufferDuration: TimeInterval { 0.01 }
    var outputNumberOfChannels: Int { 1 }
    var outputLatency: TimeInterval { 0.01 }

    var isInitialized: Bool { lock.withLock { delegate != nil } }
    var isPlayoutInitialized: Bool { true }
    var isPlaying: Bool { lock.withLock { playing } }
    var isRecordingInitialized: Bool { true }
    var isRecording: Bool { lock.withLock { recording } }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        lock.withLock { self.delegate = delegate }
        ensureTimerRunning()
        return true
    }

    func terminateDevice() -> Bool {
        stopTimer()
        lock.withLock {
            delegate = nil
            playing = false
            recording = false
            tickInFlight = false
            uplinkAccumulator24k.removeAll()
            downlinkPCM48k.removeAll()
            downlinkReadOffset = 0
            lastUpsampleSample = 0
        }
        return true
    }

    func initializePlayout() -> Bool { true }
    func startPlayout() -> Bool {
        lock.withLock { playing = true }
        ensureTimerRunning()
        return true
    }
    func stopPlayout() -> Bool {
        lock.withLock {
            playing = false
            uplinkAccumulator24k.removeAll(keepingCapacity: true)
        }
        return true
    }

    func initializeRecording() -> Bool { true }
    func startRecording() -> Bool {
        lock.withLock { recording = true }
        ensureTimerRunning()
        return true
    }
    func stopRecording() -> Bool {
        lock.withLock { recording = false }
        return true
    }

    func enqueueDownlinkPCM24k(_ pcm24k: Data) {
        let sampleCount = pcm24k.count / 2
        guard sampleCount > 0 else { return }
        var upsampled = [Int16](repeating: 0, count: sampleCount * 2)
        lock.lock()
        var prev = lastUpsampleSample
        pcm24k.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: Int16.self) else { return }
            for i in 0..<sampleCount {
                let curr = Int16(littleEndian: base[i])
                let mid = Int16((Int32(prev) + Int32(curr)) / 2)
                upsampled[i * 2] = mid
                upsampled[i * 2 + 1] = curr
                prev = curr
            }
        }
        lastUpsampleSample = prev
        // Compact read prefix periodically so Data buffer stays small.
        if downlinkReadOffset >= 38_400 {
            downlinkPCM48k.removeFirst(downlinkReadOffset)
            downlinkReadOffset = 0
        }
        let maxBufferedBytes = 48_000 * 2 * 45
        let unread = downlinkPCM48k.count - downlinkReadOffset
        if unread < maxBufferedBytes {
            upsampled.withUnsafeBytes { bytes in
                if let ptr = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    downlinkPCM48k.append(ptr, count: bytes.count)
                }
            }
        }
        lock.unlock()
    }

    func clearDownlink() {
        lock.withLock {
            downlinkPCM48k.removeAll(keepingCapacity: true)
            downlinkReadOffset = 0
            lastUpsampleSample = 0
        }
    }

    private func ensureTimerRunning() {
        lock.lock()
        if timer != nil {
            lock.unlock()
            return
        }
        let source = DispatchSource.makeTimerSource(flags: .strict, queue: timerQueue)
        source.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(10), leeway: .milliseconds(1))
        source.setEventHandler { [weak self] in
            self?.scheduleADMTick()
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    private func stopTimer() {
        let existing: DispatchSourceTimer? = lock.withLock {
            let current = timer
            timer = nil
            return current
        }
        existing?.cancel()
    }

    private func scheduleADMTick() {
        let delegateToCall: RTCAudioDeviceDelegate? = lock.withLock {
            guard !tickInFlight, (playing || recording), let delegate else { return nil }
            tickInFlight = true
            return delegate
        }
        guard let delegateToCall else { return }
        delegateToCall.dispatchAsync { [weak self, weak delegateToCall] in
            guard let self else { return }
            defer { self.lock.withLock { self.tickInFlight = false } }
            guard let adm = delegateToCall else { return }
            self.performADMTick(adm)
        }
    }

    private func performADMTick(_ adm: RTCAudioDeviceDelegate) {
        let (doPlay, doRecord, callback): (Bool, Bool, (@Sendable (Data) -> Void)?) = lock.withLock {
            (playing, recording, onUplinkPCM24k)
        }

        if doPlay {
            let pTime = playoutSampleTime
            playoutSampleTime += 480
            playoutScratch.withUnsafeMutableBytes { raw in
                guard let base = raw.baseAddress else { return }
                memset(base, 0, 960)
                var flags: AudioUnitRenderActionFlags = []
                var ts = AudioTimeStamp()
                ts.mSampleTime = pTime
                ts.mFlags = .sampleTimeValid
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 960, mData: base)
                )
                _ = adm.getPlayoutData(&flags, &ts, 0, 480, &bufferList)
            }

            // Decimate 480 frames @ 48kHz -> 240 frames @ 24kHz (480 bytes).
            var decimated = [Int16](repeating: 0, count: 240)
            for i in 0..<240 {
                let s0 = Int32(playoutScratch[i * 2])
                let s1 = Int32(playoutScratch[i * 2 + 1])
                decimated[i] = Int16(((s0 + s1) / 2).littleEndian)
            }
            var readyChunk: Data?
            lock.lock()
            decimated.withUnsafeBytes { bytes in
                if let ptr = bytes.baseAddress?.assumingMemoryBound(to: UInt8.self) {
                    uplinkAccumulator24k.append(ptr, count: bytes.count)
                }
            }
            // Flush every 40ms (4 ticks * 480 bytes = 1920 bytes @ 24kHz PCM16).
            if uplinkAccumulator24k.count >= 1920 {
                readyChunk = uplinkAccumulator24k
                uplinkAccumulator24k = Data()
                uplinkAccumulator24k.reserveCapacity(1920)
            }
            lock.unlock()
            if let readyChunk {
                callback?(readyChunk)
            }
        }

        if doRecord {
            let rTime = recordSampleTime
            recordSampleTime += 480
            recordScratch.withUnsafeMutableBytes { raw in
                guard let dst = raw.baseAddress else { return }
                lock.lock()
                let available = downlinkPCM48k.count - downlinkReadOffset
                let toCopy = min(960, max(0, available))
                if toCopy > 0 {
                    downlinkPCM48k.withUnsafeBytes { srcRaw in
                        if let srcBase = srcRaw.baseAddress {
                            memcpy(dst, srcBase.advanced(by: downlinkReadOffset), toCopy)
                        }
                    }
                    downlinkReadOffset += toCopy
                    if downlinkReadOffset >= downlinkPCM48k.count {
                        downlinkPCM48k.removeAll(keepingCapacity: true)
                        downlinkReadOffset = 0
                    }
                }
                lock.unlock()
                if toCopy < 960 {
                    memset(dst.advanced(by: toCopy), 0, 960 - toCopy)
                }
                var flags: AudioUnitRenderActionFlags = []
                var ts = AudioTimeStamp()
                ts.mSampleTime = rTime
                ts.mFlags = .sampleTimeValid
                var bufferList = AudioBufferList(
                    mNumberBuffers: 1,
                    mBuffers: AudioBuffer(mNumberChannels: 1, mDataByteSize: 960, mData: dst)
                )
                _ = adm.deliverRecordedData(&flags, &ts, 0, 480, &bufferList, nil, nil)
            }
        }
    }
}

/// Bridges iPhone WebRTC voice media + `"oai-events"` DataChannel to any OpenAI-compatible
/// third-party Realtime WebSocket endpoint while delegating workspace tasks to local `StudioCLI`.
final class HostRealtimeVoiceBridge: NSObject, @preconcurrency RTCPeerConnectionDelegate, @preconcurrency RTCDataChannelDelegate, @unchecked Sendable {
    typealias EventHandler = @Sendable (StudioVoiceEvent) async -> Void

    private let lock = NSLock()
    private let audioDevice = HeadlessVoiceAudioDevice()
    private let factory: RTCPeerConnectionFactory
    private var peer: RTCPeerConnection?
    private var audioTrack: RTCAudioTrack?
    private var eventsChannel: RTCDataChannel?
    private var remoteDescriptionSet = false
    private var pendingRemoteCandidates: [VoiceICECandidatePayload] = []

    private var urlSession: URLSession?
    private var webSocket: URLSessionWebSocketTask?
    private var receiveTask: Task<Void, Never>?
    private var backendTask: Task<Void, Never>?
    private var rpc: StudioCLI?

    private var isStopped = false
    private var wsSessionReady = false
    private var retriedMinimalSessionUpdate = false
    private var emittedReady = false
    private var streamingAudioActive = false
    private var recentTranscripts: [(String, String)] = []
    private var pendingToolCalls: [String: (name: String, args: String)] = [:]
    private var handledToolCallIDs = Set<String>()
    private var eventHandler: EventHandler?
    private var sessionInstructions = ""
    private var runtimeConfig: HostThirdPartyVoiceRuntimeConfig?

    override init() {
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory(encoderFactory: nil, decoderFactory: nil, audioDevice: audioDevice)
        super.init()
    }

    func start(
        offerSDP: String,
        iceServers: [RelayICE],
        config: HostThirdPartyVoiceRuntimeConfig,
        options: StudioVoiceOptions,
        rpc: StudioCLI?,
        event: @escaping EventHandler
    ) async throws {
        try lock.withLock {
            guard !isStopped else { rpc?.close(); throw CancellationError() }
            self.eventHandler = event
            self.runtimeConfig = config
            self.rpc = rpc
        }

        var recentMessages = options.recentMessages
        var resumedExisting = false

        if let rpc {
            let prepared = try await Task.detached(priority: .userInitiated) {
                try rpc.prepareRealtimeBackend(options: options)
            }.value
            resumedExisting = !prepared.created
            if prepared.temporary { await event(.temporaryThread) }
            await event(.thread(prepared.roomThreadID))
            if let snapshot = prepared.snapshot {
                await event(.existingThread(snapshot))
                let snapshotLines = snapshot.turns.flatMap(\.lines)
                if !snapshotLines.isEmpty {
                    recentMessages = snapshotLines
                }
            }
            let backendThreadID = prepared.runtimeID
            let task = Task.detached(priority: .userInitiated) { [weak self] in
                await rpc.runRealtimeBackendLoop(threadID: backendThreadID) { [weak self] backendEvent in
                    guard let self else { return }
                    await self.handleBackendEvent(backendEvent)
                }
            }
            lock.withLock { self.backendTask = task }
        }

        let bundle = StudioCLI.buildVoicePromptBundle(
            options: options,
            resumedExistingThread: resumedExisting,
            recentMessages: recentMessages
        )
        let fullInstructions = Self.composeSessionInstructions(bundle: bundle)
        lock.withLock { self.sessionInstructions = fullInstructions }

        try await setupWebRTC(offerSDP: offerSDP, iceServers: iceServers, event: event)
        try startWebSocket(config: config, instructions: fullInstructions)

        audioDevice.onUplinkPCM24k = { [weak self] pcm24k in
            self?.sendUplinkAudio(pcm24k)
        }
    }

    func addRemoteCandidate(_ payload: VoiceICECandidatePayload) {
        guard DesktopUDPPolicy.allowsCandidate(payload.sdp) else { return }
        let targetPeer: RTCPeerConnection? = lock.withLock {
            guard !isStopped else { return nil }
            if !remoteDescriptionSet {
                pendingRemoteCandidates.append(payload)
                return nil
            }
            return peer
        }
        guard let targetPeer else { return }
        let candidate = RTCIceCandidate(sdp: payload.sdp, sdpMLineIndex: payload.sdpMLineIndex, sdpMid: payload.sdpMid)
        targetPeer.add(candidate) { _ in }
    }

    @discardableResult
    func sendUserText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let ready = lock.withLock { !isStopped && wsSessionReady }
        guard ready else { return false }
        sendWSJSON([
            "event_id": "evt_\(UUID().uuidString)",
            "type": "conversation.item.create",
            "item": [
                "type": "message",
                "role": "user",
                "content": [
                    ["type": "input_text", "text": "[USER] \(trimmed)"]
                ]
            ]
        ])
        sendWSJSON([
            "event_id": "evt_\(UUID().uuidString)",
            "type": "response.create"
        ])
        return true
    }

    func stop() {
        let resources: (
            Task<Void, Never>?,
            Task<Void, Never>?,
            URLSessionWebSocketTask?,
            URLSession?,
            RTCDataChannel?,
            RTCPeerConnection?,
            StudioCLI?
        )? = lock.withLock {
            if isStopped { return nil }
            isStopped = true
            audioDevice.onUplinkPCM24k = nil
            let rTask = receiveTask; receiveTask = nil
            let bTask = backendTask; backendTask = nil
            let ws = webSocket; webSocket = nil
            let session = urlSession; urlSession = nil
            let dc = eventsChannel; eventsChannel = nil
            let pc = peer; peer = nil; audioTrack = nil
            let cli = rpc; rpc = nil
            return (rTask, bTask, ws, session, dc, pc, cli)
        }
        guard let (rTask, bTask, ws, session, dc, pc, cli) = resources else { return }
        rTask?.cancel()
        bTask?.cancel()
        ws?.cancel(with: .normalClosure, reason: nil)
        session?.invalidateAndCancel()
        dc?.delegate = nil
        dc?.close()
        pc?.delegate = nil
        pc?.close()
        _ = audioDevice.terminateDevice()
        cli?.close()
    }

    // MARK: - WebRTC Setup

    private static func prepareICE(_ raw: [RelayICE]) -> [RelayICE] {
        DesktopTransportMode.direct.iceServers(from: raw)
    }

    private func setupWebRTC(offerSDP: String, iceServers: [RelayICE], event: @escaping EventHandler) async throws {
        let prepared = Self.prepareICE(iceServers)
        let rtcConfig = RTCConfiguration()
        rtcConfig.sdpSemantics = .unifiedPlan
        rtcConfig.bundlePolicy = .maxBundle
        rtcConfig.tcpCandidatePolicy = .disabled
        rtcConfig.iceTransportPolicy = .all
        rtcConfig.candidateNetworkPolicy = .all
        rtcConfig.continualGatheringPolicy = .gatherContinually
        rtcConfig.iceServers = prepared.map {
            RTCIceServer(
                urlStrings: $0.urls,
                username: $0.username,
                credential: $0.credential,
                tlsCertPolicy: .secure,
                hostname: $0.tlsHostname
            )
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: rtcConfig, constraints: constraints, delegate: self) else {
            throw CocoaError(.featureUnsupported)
        }
        let track = factory.audioTrack(with: factory.audioSource(with: constraints), trackId: "host-voice")
        pc.add(track, streamIds: ["project-call-host"])
        try lock.withLock {
            guard !isStopped else { throw CancellationError() }
            self.peer = pc
            self.audioTrack = track
        }

        let offer = RTCSessionDescription(type: .offer, sdp: DesktopUDPPolicy.filteringSDP(offerSDP))
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(offer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        let queuedCandidates: [VoiceICECandidatePayload] = lock.withLock {
            remoteDescriptionSet = true
            let pending = pendingRemoteCandidates
            pendingRemoteCandidates.removeAll()
            return pending
        }
        for item in queuedCandidates {
            let cand = RTCIceCandidate(sdp: item.sdp, sdpMLineIndex: item.sdpMLineIndex, sdpMid: item.sdpMid)
            pc.add(cand) { _ in }
        }

        let answer: RTCSessionDescription = try await withCheckedThrowingContinuation { cont in
            pc.answer(for: constraints) { sdp, error in
                if let error { cont.resume(throwing: error) }
                else if let sdp { cont.resume(returning: sdp) }
                else { cont.resume(throwing: CocoaError(.featureUnsupported)) }
            }
        }

        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(answer) { error in
                if let error { cont.resume(throwing: error) }
                else { cont.resume() }
            }
        }

        await event(.answer(answer.sdp))
    }

    // MARK: - Realtime WebSocket Setup & Loop

    private static func composeSessionInstructions(bundle: StudioVoicePromptBundle) -> String {
        var parts: [String] = [bundle.prompt, bundle.startInstructions]
        let devNotes = bundle.initialItems.filter { $0.role == "developer" }.map(\.text)
        if !devNotes.isEmpty {
            parts.append("## Workspace Snapshot\n" + devNotes.joined(separator: "\n\n"))
        }
        let history = bundle.initialItems.filter { $0.role == "user" || $0.role == "assistant" }
        if !history.isEmpty {
            let formatted = history.map { entry in
                let tag = entry.role == "user" ? "User" : "Assistant"
                return "\(tag): \(entry.text)"
            }.joined(separator: "\n")
            parts.append("## Recent Session Context\n" + formatted)
        }
        return parts.joined(separator: "\n\n")
    }

    private static func makeWebSocketURL(endpoint: String, model: String) throws -> URL {
        var normalized = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        if normalized.hasPrefix("https://") {
            normalized = "wss://" + normalized.dropFirst("https://".count)
        } else if normalized.hasPrefix("http://") {
            normalized = "ws://" + normalized.dropFirst("http://".count)
        }
        guard var components = URLComponents(string: normalized),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss",
              components.host != nil else {
            throw CocoaError(.fileNoSuchFile)
        }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedModel.isEmpty {
            var items = components.queryItems ?? []
            if !items.contains(where: { $0.name == "model" }) {
                items.append(URLQueryItem(name: "model", value: trimmedModel))
                components.queryItems = items
            }
        }
        guard let finalURL = components.url else {
            throw CocoaError(.fileNoSuchFile)
        }
        return finalURL
    }

    private func startWebSocket(config: HostThirdPartyVoiceRuntimeConfig, instructions: String) throws {
        let url = try Self.makeWebSocketURL(endpoint: config.endpointURL, model: config.model)
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        request.setValue("Bearer \(config.apiKey)", forHTTPHeaderField: "Authorization")
        if url.host?.lowercased().contains("dashscope.aliyuncs.com") != true {
            request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")
        }

        let session = URLSession(configuration: .ephemeral)
        let ws = session.webSocketTask(with: request)
        ws.maximumMessageSize = 8 * 1024 * 1024
        try lock.withLock {
            guard !isStopped else { session.invalidateAndCancel(); throw CancellationError() }
            self.urlSession = session
            self.webSocket = ws
        }
        ws.resume()
        sendSessionUpdate(config: config, instructions: instructions, minimalFallback: false)

        let reader = Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }
            await self.readWebSocketLoop(ws)
        }
        lock.withLock { self.receiveTask = reader }
    }

    private func sendSessionUpdate(config: HostThirdPartyVoiceRuntimeConfig, instructions: String, minimalFallback: Bool) {
        let voiceName = config.voice.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? config.preset.defaultVoice
            : config.voice.trimmingCharacters(in: .whitespacesAndNewlines)

        var sessionDict: [String: Any] = [
            "modalities": ["text", "audio"],
            "instructions": instructions,
            "voice": voiceName,
            "input_audio_format": "pcm16",
            "output_audio_format": "pcm16",
            "turn_detection": [
                "type": "server_vad",
                "threshold": 0.5,
                "prefix_padding_ms": 300,
                "silence_duration_ms": 600
            ]
        ]

        if !minimalFallback {
            if let asrModel = config.preset.transcriptionModel {
                sessionDict["input_audio_transcription"] = ["model": asrModel]
            }
            let hasBackend = lock.withLock { rpc != nil }
            if hasBackend {
                sessionDict["tools"] = Self.realtimeToolsSchema
                sessionDict["tool_choice"] = "auto"
            }
        }

        sendWSJSON([
            "event_id": "evt_\(UUID().uuidString)",
            "type": "session.update",
            "session": sessionDict
        ])
    }

    private static var realtimeToolsSchema: [[String: Any]] {
        [
            [
                "type": "function",
                "name": "delegate_to_backend",
                "description": "Delegate any project inspection, file reading, git status/diff/branch check, shell command execution, code modification, or thread history query to the local Codex workspace executor.",
                "parameters": [
                    "type": "object",
                    "properties": [
                        "prompt": [
                            "type": "string",
                            "description": "Clear, complete natural-language task or question for the local Codex executor, preserving exact file names, branch names, and user constraints."
                        ]
                    ],
                    "required": ["prompt"]
                ]
            ],
            [
                "type": "function",
                "name": "interrupt_backend",
                "description": "Interrupt and stop the currently running local Codex workspace task when the user asks to cancel or abort ongoing execution.",
                "parameters": [
                    "type": "object",
                    "properties": [:] as [String: Any]
                ]
            ]
        ]
    }

    private func sendUplinkAudio(_ pcm24k: Data) {
        let ready = lock.withLock { !isStopped && wsSessionReady }
        guard ready else { return }
        sendWSJSON([
            "type": "input_audio_buffer.append",
            "audio": pcm24k.base64EncodedString()
        ])
    }

    private func sendWSJSON(_ object: [String: Any]) {
        guard let ws = lock.withLock({ isStopped ? nil : webSocket }),
              let data = try? JSONSerialization.data(withJSONObject: object),
              let text = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(text)) { _ in }
    }

    private func readWebSocketLoop(_ ws: URLSessionWebSocketTask) async {
        while !Task.isCancelled {
            do {
                let message = try await ws.receive()
                let rawData: Data?
                switch message {
                case .string(let text): rawData = Data(text.utf8)
                case .data(let data): rawData = data
                @unknown default: rawData = nil
                }
                guard let rawData,
                      let obj = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any],
                      let type = obj["type"] as? String else { continue }
                await handleWebSocketEvent(type: type, object: obj)
            } catch {
                let handler: EventHandler? = lock.withLock {
                    guard !isStopped else { return nil }
                    return eventHandler
                }
                if let handler {
                    await handler(.failed("Mac 与第三方语音服务的连接中断，请检查 Mac 网络、端点和 API 密钥。"))
                }
                return
            }
        }
    }

    private func handleWebSocketEvent(type: String, object: [String: Any]) async {
        switch type {
        case "session.updated":
            let shouldEmitReady: EventHandler? = lock.withLock {
                wsSessionReady = true
                guard !emittedReady else { return nil }
                emittedReady = true
                return eventHandler
            }
            if let shouldEmitReady {
                await shouldEmitReady(.ready)
            }

        case "input_audio_buffer.speech_started":
            audioDevice.clearDownlink()
            let wasStreaming: Bool = lock.withLock {
                let prev = streamingAudioActive
                streamingAudioActive = false
                return prev
            }
            if wasStreaming {
                forwardCaptionEvent(["type": "output_audio_buffer.cleared"])
            }
            forwardCaptionEvent(object)

        case "response.audio.delta", "response.output_audio.delta":
            if let b64 = object["delta"] as? String, let pcm24k = Data(base64Encoded: b64), !pcm24k.isEmpty {
                audioDevice.enqueueDownlinkPCM24k(pcm24k)
                let becameActive: Bool = lock.withLock {
                    if !streamingAudioActive {
                        streamingAudioActive = true
                        return true
                    }
                    return false
                }
                if becameActive {
                    forwardCaptionEvent(["type": "output_audio_buffer.started"])
                }
            }

        case "response.audio.done", "response.output_audio.done":
            let ended: Bool = lock.withLock {
                let prev = streamingAudioActive
                streamingAudioActive = false
                return prev
            }
            if ended {
                forwardCaptionEvent(["type": "output_audio_buffer.stopped"])
            }

        case "conversation.item.input_audio_transcription.completed":
            forwardCaptionEvent(object)
            if let transcript = object["transcript"] as? String {
                await emitTranscriptLine(role: "user", text: transcript)
            }

        case "response.audio_transcript.done", "response.output_audio_transcript.done":
            forwardCaptionEvent(object)
            if let transcript = object["transcript"] as? String {
                await emitTranscriptLine(role: "assistant", text: transcript)
            }

        case "response.output_item.added":
            forwardCaptionEvent(object)
            if let item = object["item"] as? [String: Any],
               item["type"] as? String == "function_call",
               let callID = item["call_id"] as? String ?? item["id"] as? String {
                let name = item["name"] as? String ?? ""
                let initialArgs = item["arguments"] as? String ?? ""
                lock.withLock {
                    pendingToolCalls[callID] = (name: name, args: initialArgs)
                }
            }

        case "response.function_call_arguments.delta":
            forwardCaptionEvent(object)
            if let callID = object["call_id"] as? String ?? object["item_id"] as? String,
               let delta = object["delta"] as? String {
                lock.withLock {
                    var current = pendingToolCalls[callID] ?? (name: object["name"] as? String ?? "", args: "")
                    current.args += delta
                    pendingToolCalls[callID] = current
                }
            }

        case "response.function_call_arguments.done":
            let callID = object["call_id"] as? String ?? object["item_id"] as? String ?? ""
            let explicitName = object["name"] as? String
            let explicitArgs = object["arguments"] as? String
            await finalizeToolCallIfNeeded(callID: callID, name: explicitName, arguments: explicitArgs)

        case "response.output_item.done":
            if let item = object["item"] as? [String: Any],
               item["type"] as? String == "function_call" {
                let callID = item["call_id"] as? String ?? item["id"] as? String ?? ""
                await finalizeToolCallIfNeeded(
                    callID: callID,
                    name: item["name"] as? String,
                    arguments: item["arguments"] as? String
                )
            }

        case "error":
            let retryInfo: (HostThirdPartyVoiceRuntimeConfig, String)? = lock.withLock {
                guard !retriedMinimalSessionUpdate, let cfg = runtimeConfig else { return nil }
                retriedMinimalSessionUpdate = true
                return (cfg, sessionInstructions)
            }
            if let (cfg, instructions) = retryInfo {
                sendSessionUpdate(config: cfg, instructions: instructions, minimalFallback: true)
            } else {
                let shouldClose: EventHandler? = lock.withLock {
                    guard !emittedReady, !isStopped else { return nil }
                    return eventHandler
                }
                if let shouldClose {
                    await shouldClose(.failed("第三方语音服务拒绝了会话配置，请在 Mac 检查语音模型、音色和 API 密钥。"))
                }
            }

        default:
            if type.hasPrefix("response.")
                || type.hasPrefix("input_audio_buffer.")
                || type.hasPrefix("output_audio_buffer.")
                || type.hasPrefix("conversation.item.input_audio_transcription.") {
                forwardCaptionEvent(object)
            }
        }
    }

    private func finalizeToolCallIfNeeded(callID: String, name: String?, arguments: String?) async {
        guard !callID.isEmpty else { return }
        let resolved: (name: String, args: String, cli: StudioCLI?)? = lock.withLock {
            guard handledToolCallIDs.insert(callID).inserted else { return nil }
            let stored = pendingToolCalls.removeValue(forKey: callID)
            let fnName = (name?.isEmpty == false ? name! : stored?.name) ?? ""
            let fnArgs = (arguments?.isEmpty == false ? arguments! : stored?.args) ?? "{}"
            return (fnName, fnArgs, rpc)
        }
        guard let resolved, !resolved.name.isEmpty else { return }

        switch resolved.name {
        case "delegate_to_backend":
            var prompt = ""
            if let data = resolved.args.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let parsed = json["prompt"] as? String {
                prompt = parsed.trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                prompt = resolved.args.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let dispatched = (!prompt.isEmpty) && (resolved.cli?.delegateRealtimeTask(prompt) == true)
            let ackPayload = dispatched
                ? "{\"status\":\"running\",\"message\":\"[BACKEND] Task started in local Codex workspace. Briefly tell the user you are checking/executing it now; authoritative results will arrive shortly prefixed with [BACKEND].\"}"
                : "{\"status\":\"unavailable\",\"message\":\"[BACKEND] The workspace task was not dispatched. Ask for a concrete task or retry it in the project chat.\"}"
            sendToolOutputAndRespond(callID: callID, output: ackPayload)

        case "interrupt_backend":
            let interrupted = resolved.cli?.interruptRealtimeTask() == true
            let ackPayload = interrupted
                ? "{\"status\":\"interrupted\",\"message\":\"[BACKEND] Stopped the running workspace task.\"}"
                : "{\"status\":\"idle\",\"message\":\"[BACKEND] No active workspace task was running.\"}"
            sendToolOutputAndRespond(callID: callID, output: ackPayload)

        default:
            sendToolOutputAndRespond(callID: callID, output: "{\"error\":\"unsupported_tool\"}")
        }
    }

    private func sendToolOutputAndRespond(callID: String, output: String) {
        sendWSJSON([
            "event_id": "evt_\(UUID().uuidString)",
            "type": "conversation.item.create",
            "item": [
                "type": "function_call_output",
                "call_id": callID,
                "output": output
            ]
        ])
        sendWSJSON([
            "event_id": "evt_\(UUID().uuidString)",
            "type": "response.create"
        ])
    }

    private func handleBackendEvent(_ backendEvent: StudioVoiceEvent) async {
        let handler = lock.withLock { isStopped ? nil : eventHandler }
        guard let handler else { return }
        switch backendEvent {
        case .turnStarted(let turnID):
            await handler(.turnStarted(turnID))
        case .result(let text, let turnID):
            await handler(.result(text, turnID))
            let clipped = String(text.prefix(6_000))
            sendWSJSON([
                "event_id": "evt_\(UUID().uuidString)",
                "type": "conversation.item.create",
                "item": [
                    "type": "message",
                    "role": "user",
                    "content": [
                        [
                            "type": "input_text",
                            "text": "[BACKEND] \(clipped)"
                        ]
                    ]
                ]
            ])
            sendWSJSON([
                "event_id": "evt_\(UUID().uuidString)",
                "type": "response.create"
            ])
        case .turnCompleted(let turnID):
            await handler(.turnCompleted(turnID))
        default:
            break
        }
    }

    private func emitTranscriptLine(role: String, text: String) async {
        let cleaned = StudioCLI.stripRealtimeChannelPrefix(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return }
        let normalizedRole = role == "user" ? "user" : "assistant"
        let normalizedText = cleaned.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let handler: EventHandler? = lock.withLock {
            guard !isStopped else { return nil }
            if recentTranscripts.contains(where: { $0.0 == normalizedRole && $0.1 == normalizedText }) {
                return nil
            }
            recentTranscripts.append((normalizedRole, normalizedText))
            if recentTranscripts.count > 12 { recentTranscripts.removeFirst() }
            return eventHandler
        }
        if let handler {
            await handler(.line(normalizedRole, cleaned))
        }
    }

    private func forwardCaptionEvent(_ object: [String: Any]) {
        guard let type = object["type"] as? String else { return }
        guard let channel = lock.withLock({ isStopped ? nil : eventsChannel }),
              channel.readyState == .open else { return }
        var compact: [String: Any] = ["type": type]
        if let eventID = object["event_id"] as? String { compact["event_id"] = eventID }
        if let itemID = object["item_id"] as? String { compact["item_id"] = itemID }
        if let delta = object["delta"] as? String { compact["delta"] = delta }
        if let transcript = object["transcript"] as? String { compact["transcript"] = transcript }
        if let text = object["text"] as? String { compact["text"] = text }
        if let item = object["item"] as? [String: Any], let itemType = item["type"] as? String {
            var compactItem: [String: Any] = ["type": itemType]
            if let name = item["name"] as? String { compactItem["name"] = name }
            compact["item"] = compactItem
        }
        guard let data = try? JSONSerialization.data(withJSONObject: compact) else { return }
        channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }

    // MARK: - RTCPeerConnectionDelegate & RTCDataChannelDelegate

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        if newState == .failed || newState == .closed {
            let handler: EventHandler? = lock.withLock {
                guard !isStopped else { return nil }
                return eventHandler
            }
            if let handler {
                Task { await handler(.closed) }
            }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard DesktopUDPPolicy.allowsCandidate(candidate.sdp) else { return }
        let payload = VoiceICECandidatePayload(
            sdp: candidate.sdp,
            sdpMLineIndex: candidate.sdpMLineIndex,
            sdpMid: candidate.sdpMid
        )
        let handler: EventHandler? = lock.withLock {
            guard !isStopped else { return nil }
            return eventHandler
        }
        if let handler {
            Task { await handler(.iceCandidate(payload)) }
        }
    }

    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        if dataChannel.label == "oai-events" {
            dataChannel.delegate = self
            lock.withLock { self.eventsChannel = dataChannel }
        }
    }

    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {}
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {}
}
