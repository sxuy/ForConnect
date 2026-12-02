import Foundation
import OSLog
import Security
import WebRTC
import ForConnectCore


final class RTCSession: NSObject {
    // Desktop video is interactive and has no synchronized audio track.
    // This is a best-effort receiver hint; loss repair can still take longer.
    static let desktopPlaybackTrials = ["WebRTC-ForcePlayoutDelay": "min_ms:0,max_ms:0"]
    static func configureDesktopPlayback() {
        RTCInitFieldTrialDictionary(desktopPlaybackTrials)
    }

    private let codecControl: DesktopCodecFailureRelay
    private var lastRefreshRequest = -Double.infinity
    func resumeVideo() {
        codecControl.requestDecoderReset()
        send(.requestVideoRefresh)
    }
    let factory: RTCPeerConnectionFactory
    private(set) var peer: RTCPeerConnection!
    private var reliable: RTCDataChannel?
    private var pointer: RTCDataChannel?
    private var bulk: RTCDataChannel?
    private let interactiveV2: Bool
    private var bulkOutgoing: [Data] = []
    private var bulkBytes = 0
    private var pendingStatistics: Data?
    private var pendingScroll: InputPacket?
    private var scrollFlush: DispatchWorkItem?
    private var flushingScroll = false
    var isTransferringClipboard: Bool { clipboardBarrier != nil }
    private var clipboardBarrier: UUID?
    private var clipboardCompletion: (() -> Void)?
    private var barrierTimeout: DispatchWorkItem?
    private var blockedInput: [SessionMessage] = []
    private let inputLock = NSLock()
    private var inputCallback: ((InputPacket) -> Void)?
    var onInput: ((InputPacket) -> Void)? {
        get { inputLock.withLock { inputCallback } }
        set { inputLock.withLock { inputCallback = newValue } }
    }
    private var videoSource: RTCVideoSource?
    private var videoCapturer: RTCVideoCapturer?
    private var remoteSDPRevision = 0
    private var pendingRemoteSDP: (type: String, value: String)?
    private var pendingICE: [RTCIceCandidate] = []
    private var outgoing: [Data] = []
    private var pendingCursor: Data?
    private var closed = false
    private let videoLock = NSLock()
    private let videoQueue = DispatchQueue(label: "org.forconnect.app.encode-feed", qos: .userInteractive)
    private var pendingVideo: (CVPixelBuffer, Int64, DesktopCaptureMetadata?)?
    private var refinementVideo: (CVPixelBuffer, DesktopCaptureMetadata, Int)?
    private var refinementTimer: DispatchSourceTimer?
    private var lastVideoTimestamp: Int64 = 0
    private var feedingVideo = false
    private var captureQueueAgeMS = 0.0
    private let deliveryMeter = DesktopFrameDeliveryMeter()
    private let isHost: Bool
    private let instanceID = UUID().uuidString
    private var statsReader = DesktopStatisticsReader()
    private var recoveryTask: Task<Void, Never>?
    private var waitingForInitialICE = false
    private var connectionEvents: [[String: Any]] = []
    private var signalingCounters: [String: Int] = [:]
    var onSignal: ((SignalMessage) -> Void)?
    var onMessage: ((SessionMessage) -> Void)?
    var onVideo: ((RTCVideoTrack) -> Void)?
    var onState: ((RTCPeerConnectionState) -> Void)?
    var onChannelsReady: (() -> Void)?
    var onControlClosed: (() -> Void)?
    var onError: ((String) -> Void)?
    var onVideoRefresh: (() -> Void)?
    var onCodecFailure: (() -> Void)?
    private(set) var codecFailed = false
    private var useRelayBudget = false
    private var qualitySettings: (Quality, VideoFrameRate?, VideoCompression, DesktopExperienceMode)?
    private var rateHold: DesktopDirectRateHold?
    private var appliedFloor: Int?
    private var peerConnected = false
    private var signalingAvailable = true
    private var lastControlReceived = -Double.infinity
    private var lastMediaProgress = -Double.infinity
    private var observedFrames = 0
    private var pendingRestart = false
    private var makingOffer = false
    private(set) var rejectedCandidates = 0

    init(host: Bool, audioDevice: RTCAudioDevice? = nil, iceServers: [RelayICE] = [], transmitAudio: Bool = false, preferredCodec: String = "VP9", interactiveV2: Bool = false) {
        codecControl = DesktopCodecFailureRelay(refinementEnabled: ProcessInfo.processInfo.environment["FC_HEVC_REFINEMENT"] == "1")
        self.interactiveV2 = interactiveV2
        isHost = host
        let prepared = DesktopTransportMode.direct.iceServers(from: iceServers)
        RTCInitializeSSL()
        let failures = codecControl
        factory = RTCPeerConnectionFactory(encoderFactory: DesktopVideoEncoderFactory(preferredCodec: preferredCodec, failures: failures), decoderFactory: DesktopVideoDecoderFactory(failures: failures), audioDevice: audioDevice)
        super.init()
        failures.callback = { [weak self] in
            guard let self, !self.closed, !self.codecFailed else { return }
            self.codecFailed = true; self.onCodecFailure?()
        }
        let configuration = RTCConfiguration()
        configuration.sdpSemantics = .unifiedPlan
        configuration.bundlePolicy = .maxBundle
        configuration.iceServers = prepared.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential, tlsCertPolicy: .secure, hostname: $0.tlsHostname)
        }
        configuration.iceTransportPolicy = .all
        // Let native IPv4/IPv6 checks overlap on every eligible interface.
        configuration.candidateNetworkPolicy = .all
        configuration.disableIPV6OnWiFi = false
        configuration.maxIPv6Networks = 8
        configuration.iceCandidatePoolSize = 1
        configuration.continualGatheringPolicy = .gatherContinually
        configuration.shouldSurfaceIceCandidatesOnIceTransportTypeChanged = true
        configuration.tcpCandidatePolicy = .disabled
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
            peer = factory.peerConnection(with: configuration, constraints: constraints, delegate: self)
        if host {
            // Start before the first receiver report with a modest bitrate.
            // GCC can probe up immediately, independently of the adaptive floor.
            _ = peer.setBweMinBitrateBps(300_000, currentBitrateBps: 1_000_000, maxBitrateBps: nil)
            let source = factory.videoSource(forScreenCast: true); videoSource = source; videoCapturer = RTCVideoCapturer(delegate: source)
            let track = factory.videoTrack(with: source, trackId: "desktop")
            peer.add(track, streamIds: ["desktop"])
            if transmitAudio {
                let audioConstraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: ["googEchoCancellation": "false", "googAutoGainControl": "false", "googNoiseSuppression": "false", "googHighpassFilter": "false"])
                let audio = factory.audioTrack(with: factory.audioSource(with: audioConstraints), trackId: "system-audio")
                peer.add(audio, streamIds: ["desktop"])
            }
            let reliableConfig = RTCDataChannelConfiguration(); reliableConfig.isOrdered = true
            reliable = peer.dataChannel(forLabel: "control-v1", configuration: reliableConfig); reliable?.delegate = self
            let pointerConfig = RTCDataChannelConfiguration(); pointerConfig.isOrdered = false; pointerConfig.maxRetransmits = 0
            pointer = peer.dataChannel(forLabel: interactiveV2 ? "pointer-v2" : "pointer-v1", configuration: pointerConfig); pointer?.delegate = self
            if interactiveV2 {
                let bulkConfig = RTCDataChannelConfiguration(); bulkConfig.isOrdered = true
                bulk = peer.dataChannel(forLabel: "bulk-v2", configuration: bulkConfig); bulk?.delegate = self
            }
        }
    }
    func setSignalingAvailable(_ available: Bool) {
        signalingAvailable = available
        if available, pendingRestart { makeOffer(iceRestart: true) }
    }
    private func recordConnectionEvent(_ kind: String, state: Int? = nil) {
        var event: [String: Any] = ["time": ISO8601DateFormatter().string(from: Date()), "kind": kind]
        if let state { event["state"] = state }
        connectionEvents.append(event)
        if connectionEvents.count > 48 { connectionEvents.removeFirst(connectionEvents.count - 48) }
    }
    // Counts survive ICE restarts, unlike candidate-pair stats after pruning.
    // Never retain SDP, candidate endpoints, credentials or error descriptions.
    private func countSignal(_ kind: String) {
        signalingCounters[kind, default: 0] += 1
    }
    private func applyRemoteCandidate(_ candidate: RTCIceCandidate) {
        guard DesktopUDPPolicy.allowsCandidate(candidate.sdp) else { countSignal("remoteICEPolicyRejected"); return }
        peer.add(candidate) { [weak self] error in
            let failed = error != nil
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                self.countSignal(failed ? "remoteICEAddFailed" : "remoteICEAdded")
                if failed { self.rejectedCandidates += 1 }
            }
        }
    }
    func makeOffer(iceRestart: Bool = false) {
        guard !closed, isHost else { return }
        Logger(subsystem: "org.forconnect.app", category: "Recovery").notice("offerRequested instance=\(self.instanceID, privacy: .public) restart=\(iceRestart) uptime=\(ProcessInfo.processInfo.systemUptime)")
        if iceRestart { pendingRestart = true }
        guard signalingAvailable, !makingOffer, peer.signalingState == .stable else { return }
        pendingRestart = false
        makingOffer = true
        recordConnectionEvent(iceRestart ? "restart-offer" : "initial-offer")
        if iceRestart { peer.restartIce() }
        peer.offer(for: RTCMediaConstraints(mandatoryConstraints: iceRestart ? ["IceRestart": "true"] : nil, optionalConstraints: nil)) { [weak self] sdp, error in
            guard let self else { return }
            if let error { DispatchQueue.main.async { self.makingOffer = false }; self.report(error); return }
            guard let sdp else { DispatchQueue.main.async { self.makingOffer = false }; return }
            self.peer.setLocalDescription(sdp) { error in
                DispatchQueue.main.async {
                    self.makingOffer = false
                    guard !self.closed else { return }
                    if let error { self.report(error) } else { self.onSignal?(.sdp(type: "offer", value: sdp.sdp)) }
                }
            }
        }
    }
    func receiveSDP(type: String, value: String) {
        applyRemoteSDP(type: type, value: value)
    }
    private func applyRemoteSDP(type: String, value: String) {
        remoteSDPRevision += 1
        let revision = remoteSDPRevision
        guard type == "offer" || type == "answer", value.utf8.count < 128_000 else { onError?("媒体协商消息无效。"); return }
        countSignal(type == "offer" ? "remoteOfferReceived" : "remoteAnswerReceived")
        let description = RTCSessionDescription(type: type == "offer" ? .offer : .answer,
                                                 sdp: DesktopUDPPolicy.filteringSDP(value))
        peer.setRemoteDescription(description) { [weak self] error in
            guard let self else { return }
            DispatchQueue.main.async {
                guard !self.closed else { return }
                guard self.remoteSDPRevision == revision else { self.countSignal("staleSDPCompletion"); return }
                if let error {
                    self.countSignal("remoteSDPFailed")
                    self.recordConnectionEvent("remote-\(type)-failed")
                    self.report(error); return
                }
                self.countSignal("remoteSDPApplied")
                self.recordConnectionEvent("remote-\(type)-applied")
                self.pendingICE.forEach { self.applyRemoteCandidate($0) }; self.pendingICE = []
                if type == "offer" { self.answer() }
            }
        }
    }
    private func answer() {
        peer.answer(for: RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)) { [weak self] sdp, error in
            guard let self else { return }
            if let error { self.report(error); return }
            guard let sdp else { return }
            self.peer.setLocalDescription(sdp) { error in
                if let error { self.report(error) } else { DispatchQueue.main.async { self.onSignal?(.sdp(type: "answer", value: sdp.sdp)) } }
            }
        }
    }
    func addICE(sdp: String, mid: String?, index: Int32) {
        countSignal("remoteICEReceived")
        guard sdp.utf8.count < 8192 else { countSignal("remoteICEPolicyRejected"); return }
        guard DesktopUDPPolicy.allowsCandidate(sdp) else { countSignal("remoteICEPolicyRejected"); return }
        let fields = sdp.split(whereSeparator: { $0.isWhitespace })
        countSignal(fields[4].contains(":") ? "remoteICEIPv6Accepted" : "remoteICENonIPv6Accepted")
        let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: index, sdpMid: mid)
        if peer.remoteDescription == nil {
            if pendingICE.count < 128 { pendingICE.append(candidate); countSignal("remoteICEQueued") }
            else { countSignal("remoteICEQueueOverflow") }
        } else { applyRemoteCandidate(candidate) }
    }
    func beginClipboardBarrier(_ chunks: [ClipboardChunk], completion: (() -> Void)? = nil) {
        guard let id = chunks.first?.id else { return }
        if interactiveV2 {
            guard clipboardBarrier == nil else {
                // Never let a second paste shortcut use the previous transfer's
                // text. Closing also releases modifiers held by either paste.
                onError?("上一条粘贴尚未确认，已取消输入，请重新连接后重试。")
                return
            }
            clipboardBarrier = id; clipboardCompletion = completion
            let timeout = DispatchWorkItem { [weak self] in
                guard let self, self.clipboardBarrier == id else { return }
                self.clipboardBarrier = nil; self.clipboardCompletion = nil; self.blockedInput.removeAll()
                // Close the connection so the host releases any held modifiers.
                self.onError?("剪贴板未确认，已取消粘贴并释放输入。")
            }
            barrierTimeout = timeout; DispatchQueue.main.asyncAfter(deadline: .now() + (chunks.first?.files == true ? 120 : 15), execute: timeout)
        }
        chunks.forEach { send(.clipboard($0)) }
        if !interactiveV2 { completion?() }
    }
    private func acknowledgeClipboard(_ id: UUID) {
        guard clipboardBarrier == id else { return }
        barrierTimeout?.cancel(); barrierTimeout = nil; clipboardBarrier = nil
        let completion = clipboardCompletion; clipboardCompletion = nil
        let pending = blockedInput; blockedInput.removeAll(); pending.forEach { send($0) }
        completion?()
    }
    /// Lifecycle cancellation is separate from ordered shortcut key releases.
    func releaseInputs(_ packet: InputPacket) {
        scrollFlush?.cancel(); scrollFlush = nil; pendingScroll = nil
        barrierTimeout?.cancel(); barrierTimeout = nil; clipboardBarrier = nil; clipboardCompletion = nil; blockedInput = []
        outgoing.removeAll { data in
            if let message = try? JSONDecoder().decode(SessionMessage.self, from: data), case .input = message { return true }
            return false
        }
        send(.input(packet))
    }
    func send(_ message: SessionMessage, lossy: Bool = false) {
        guard !closed else { return }
        if !flushingScroll {
            if case .input(let packet) = message, case .scroll(_, _, 2, _, _) = packet.event,
               pendingScroll != nil || (reliable?.bufferedAmount ?? 0) > 0 {
                if let current = pendingScroll {
                    if let merged = current.coalescing(packet) { pendingScroll = merged; return }
                    flushScroll()
                }
                pendingScroll = packet
                let work = DispatchWorkItem { [weak self] in self?.flushScroll() }
                scrollFlush = work; DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(8), execute: work)
                return
            }
            if case .input = message { flushScroll() }
        }
        if clipboardBarrier != nil, !lossy, case .input = message {
            guard blockedInput.count < 128 else { onError?("等待粘贴确认时输入过多，正在释放输入。"); return }
            blockedInput.append(message); return
        }
        if interactiveV2, case .cursor(var cursor) = message {
            if cursor.imagePNG != nil, let data = try? JSONEncoder().encode(message) { enqueueBulk(data) }
            cursor.imagePNG = nil
            send(.cursorPosition(cursor), lossy: true); flush(); return
        }
        if lossy {
            // An absolute position supersedes earlier positions. Send immediately
            // on a clear channel and drop the sample if SCTP already has a backlog.
            guard let pointer, pointer.readyState == .open, pointer.bufferedAmount < 1200,
                  let data = try? JSONEncoder().encode(message), data.count <= ProtocolLimits.dataChannelBytes else { return }
            _ = pointer.sendData(RTCDataBuffer(data: data, isBinary: true))
            return
        }
        guard let data = try? JSONEncoder().encode(message), data.count <= ProtocolLimits.dataChannelBytes else { return }
        if case .cursor = message { pendingCursor = data; flush(); return }
        if case .statistics = message { pendingStatistics = data; flush(); return }
        if interactiveV2 {
            switch message {
            case .clipboard, .fileStream, .terminal:
                enqueueBulk(data); flush()
                return
            default: break
            }
        }
        if reliable?.readyState != .open, Self.refreshable(message) { return }
        guard outgoing.count < 128 else { onError?("控制通道拥塞，正在重新连接。"); return }
        outgoing.append(data); flush()
    }
    private func flushScroll() {
        scrollFlush?.cancel(); scrollFlush = nil
        guard let packet = pendingScroll else { return }; pendingScroll = nil
        flushingScroll = true; send(.input(packet)); flushingScroll = false
    }
    private static func refreshable(_ message: SessionMessage) -> Bool {
        switch message {
        case .statistics, .heartbeat, .status: return true
        default: return false
        }
    }
    private func flush() {
        defer { flushBulk() }
        guard let reliable, reliable.readyState == .open else { return }
        if let cursor = pendingCursor, reliable.bufferedAmount < 16_384, reliable.sendData(RTCDataBuffer(data: cursor, isBinary: true)) {
            pendingCursor = nil
        }
        while !outgoing.isEmpty && reliable.bufferedAmount < 16_384 {
            if !reliable.sendData(RTCDataBuffer(data: outgoing[0], isBinary: true)) { break }
            outgoing.removeFirst()
        }
        if !interactiveV2, outgoing.isEmpty, let data = pendingStatistics, reliable.bufferedAmount < 4096,
           reliable.sendData(RTCDataBuffer(data: data, isBinary: true)) { pendingStatistics = nil }
    }
    private func enqueueBulk(_ data: Data) {
        guard bulkBytes + data.count <= 48 * 1024 * 1024, bulkOutgoing.count < 8448 else { onError?("数据通道拥塞，正在恢复连接。"); return }
        bulkOutgoing.append(data); bulkBytes += data.count
    }
    private func flushBulk() {
        guard outgoing.isEmpty, let bulk, bulk.readyState == .open else { return }
        // Do not fill the shared SCTP congestion window with a whole clipboard.
        while !bulkOutgoing.isEmpty && bulk.bufferedAmount < 16_384 {
            guard bulk.sendData(RTCDataBuffer(data: bulkOutgoing[0], isBinary: true)) else { return }
            bulkBytes -= bulkOutgoing.removeFirst().count
        }
        if bulkOutgoing.isEmpty, let data = pendingStatistics, bulk.bufferedAmount < 4096,
           bulk.sendData(RTCDataBuffer(data: data, isBinary: true)) { pendingStatistics = nil }
    }
    /// Continual ICE gathering surfaces direct candidates on the same connection,
    /// keeping the DTLS transport and ordered control channels alive.
    @discardableResult
    func updateICEServers(_ servers: [RelayICE]) -> Bool {
        guard !closed else { return false }
        let prepared = DesktopTransportMode.direct.iceServers(from: servers)
        let configuration = peer.configuration
        configuration.iceServers = prepared.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential, tlsCertPolicy: .secure, hostname: $0.tlsHostname)
        }
        configuration.iceTransportPolicy = .all
        configuration.tcpCandidatePolicy = .disabled
        guard peer.setConfiguration(configuration) else {
            countSignal("iceConfigurationRejected")
            return false
        }
        countSignal("iceConfigurationApplied")
        return true
    }
    func pushVideo(pixelBuffer: CVPixelBuffer, timestampNS: Int64, metadata: DesktopCaptureMetadata? = nil) {
        videoLock.lock()
        guard !closed else { videoLock.unlock(); return }
        if let metadata, metadata.refinement, metadata.generation != refinementVideo?.1.generation {
            videoLock.unlock(); return
        }
        let stamp = max(timestampNS, lastVideoTimestamp + 1)
        lastVideoTimestamp = stamp
        if pendingVideo != nil { codecControl.replaced() }
        pendingVideo = (pixelBuffer, stamp, metadata)
        if let metadata {
            codecControl.observe(metadata, now: ProcessInfo.processInfo.systemUptime)
            if codecControl.refinementEnabled && !metadata.refinement {
                refinementVideo = (pixelBuffer, metadata, codecControl.encoderEpoch)
                if refinementTimer == nil {
                    let timer = DispatchSource.makeTimerSource(queue: videoQueue)
                    timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                    timer.setEventHandler { [weak self] in self?.submitRefinement() }
                    refinementTimer = timer; timer.resume()
                }
            }
        }
        guard !feedingVideo else { videoLock.unlock(); return }
        feedingVideo = true; videoLock.unlock()
        videoQueue.async { [weak self] in
            guard let self else { return }
            while true {
                self.videoLock.lock()
                guard !self.closed, let frame = self.pendingVideo, let source = self.videoSource, let capturer = self.videoCapturer else {
                    self.feedingVideo = false; self.pendingVideo = nil; self.videoLock.unlock(); return
                }
                self.pendingVideo = nil
                self.captureQueueAgeMS = max(0, ProcessInfo.processInfo.systemUptime * 1000 - Double(frame.1) / 1_000_000)
                self.videoLock.unlock()
                source.capturer(capturer, didCapture: RTCVideoFrame(buffer: DesktopCapturePixelBuffer(pixelBuffer: frame.0, metadata: frame.2), rotation: ._0, timeStampNs: frame.1))
            }
        }
    }
    private func submitRefinement() {
        videoLock.lock()
        if let frame = refinementVideo, frame.2 != codecControl.encoderEpoch { refinementVideo = nil }
        guard !closed, pendingVideo == nil, !feedingVideo, let frame = refinementVideo,
              let metadata = codecControl.refinement(now: ProcessInfo.processInfo.systemUptime),
              metadata.generation == frame.1.generation else { videoLock.unlock(); return }
        videoLock.unlock()
        // pushVideo rechecks liveness and content generation before accepting a repeat.
        pushVideo(pixelBuffer: frame.0, timestampNS: Int64(ProcessInfo.processInfo.systemUptime * 1e9), metadata: metadata)
    }
    func setQuality(_ quality: Quality, frameRate: VideoFrameRate? = nil, compression: VideoCompression = .balanced, experience: DesktopExperienceMode = .automatic) {
        qualitySettings = (quality, frameRate, compression, experience)
        let policy = DesktopDirectMediaPolicy.current(relay: useRelayBudget, experience: experience, quality: quality, frameRate: frameRate)
        if let design = policy.minBitrateBps {
            if rateHold?.design != design { rateHold = DesktopDirectRateHold(design: design); appliedFloor = rateHold?.floor }
        } else { rateHold = nil; appliedFloor = nil }
        applyMediaPolicy(policy, quality: quality, frameRate: frameRate, compression: compression, experience: experience)
    }
    private func applyMediaPolicy(_ policy: DesktopDirectMediaPolicy, quality: Quality, frameRate: VideoFrameRate?, compression: VideoCompression, experience: DesktopExperienceMode) {
        let floor = appliedFloor ?? policy.minBitrateBps
        let preference: RTCDegradationPreference = policy.holdResolution ? .maintainFramerateAndResolution : .maintainFramerate
        for sender in peer.senders where sender.track?.kind == "video" {
            let parameters = sender.parameters
            parameters.degradationPreference = NSNumber(value: preference.rawValue)
            for encoding in parameters.encodings {
                encoding.maxBitrateBps = (useRelayBudget || experience == .economy) ? NSNumber(value: quality.bitrate(frameRate: frameRate, compression: compression)) : nil
                encoding.minBitrateBps = floor.map { NSNumber(value: $0) }
                encoding.scaleResolutionDownBy = policy.holdResolution ? NSNumber(value: 1) : nil
                encoding.maxFramerate = NSNumber(value: frameRate?.rawValue ?? quality.fps)
                encoding.networkPriority = policy.holdResolution ? .high : .medium
            }
            sender.parameters = parameters
        }
        _ = peer.setBweMinBitrateBps(NSNumber(value: floor ?? 300_000), currentBitrateBps: nil, maxBitrateBps: nil)
    }
    private func reviewDirectRate(_ stats: SessionStatistics, now: TimeInterval) {
        guard isHost, let settings = qualitySettings, !useRelayBudget, settings.3 != .economy,
              let media = stats.media else { return }
        let design = settings.0.directBitrateFloor(frameRate: settings.1)
        if rateHold?.design != design { rateHold = DesktopDirectRateHold(design: design) }
        guard let floor = rateHold?.observe(packetsLost: media.packetsLost, packetsSent: media.packetsSent, sendQueueMS: media.sendQueueMS, availableMbps: media.availableOutgoingMbps, now: now), floor != appliedFloor else { return }
        appliedFloor = floor
        applyMediaPolicy(DesktopDirectMediaPolicy(holdResolution: true, minBitrateBps: design), quality: settings.0, frameRate: settings.1, compression: settings.2, experience: settings.3)
    }
    func statistics(_ completion: @escaping (SessionStatistics) -> Void) {
        guard !closed else { return }
        peer.statistics { [weak self] report in
            let records = report.statistics.values.map { DesktopRTCStatistic(id: $0.id, type: $0.type, values: $0.values) }
            DispatchQueue.main.async {
                guard let self, !self.closed else { return }
                var stats = self.statsReader.read(records, sending: self.isHost, time: ProcessInfo.processInfo.systemUptime)
                let frames = stats.media?.frames ?? 0
                if frames > self.observedFrames { self.lastMediaProgress = ProcessInfo.processInfo.systemUptime }
                self.observedFrames = frames
                if self.isHost {
                    stats.media?.captureToEncoderQueueMS = self.videoLock.withLock { self.captureQueueAgeMS }
                    self.codecControl.feedback(wait: stats.media?.sendQueueMS, lost: stats.media?.packetsLost, now: ProcessInfo.processInfo.systemUptime)
                    stats.media?.encoder = self.codecControl.hasHEVCEncoder ? self.codecControl.encoderSnapshot(now: ProcessInfo.processInfo.systemUptime) : nil
                    self.reviewDirectRate(stats, now: ProcessInfo.processInfo.systemUptime)
                } else { stats.media?.frameDelivery = self.deliveryMeter.snapshot }
                stats.transportCounters = stats.transportCounters?.map { .init(id: self.instanceID + ":" + $0.id, sent: $0.sent, received: $0.received) }
                completion(stats)
            }
        }
    }
    private func connectionChanged(_ state: RTCPeerConnectionState) {
        guard !closed else { return }
        recordConnectionEvent("peer-state", state: state.rawValue)
        if state == .connected || state == .closed {
            recoveryTask?.cancel(); recoveryTask = nil
            onState?(state); return
        }
        if state == .disconnected || state == .failed {
            if waitingForInitialICE { recoveryTask?.cancel(); recoveryTask = nil }
        }
        // The host is the sole offerer, including ICE restarts, avoiding glare.
        // A bounded deadline also covers a peer that never reaches connected.
        onState?(state == .failed ? .disconnected : state)
        guard isHost, state == .connecting || state == .disconnected || state == .failed, recoveryTask == nil else { return }
        let coldStart = state == .connecting
        waitingForInitialICE = coldStart
        recoveryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(coldStart ? 12_000 : (state == .failed ? 0 : 750)))
            guard !Task.isCancelled, let self, !self.closed else { return }
            self.waitingForInitialICE = false
            if self.isHost { self.makeOffer(iceRestart: true) }
            try? await Task.sleep(for: .seconds(coldStart ? 12 : 6))
            guard !Task.isCancelled, !self.closed else { return }
            self.recoveryTask = nil
            guard self.signalingAvailable else { return }
            self.onState?(.failed)
        }
    }
    func close() {
        recoveryTask?.cancel(); recoveryTask = nil
        scrollFlush?.cancel(); pendingScroll = nil; barrierTimeout?.cancel(); onInput = nil
        clipboardBarrier = nil; clipboardCompletion = nil
        blockedInput = []; bulkOutgoing = []; bulkBytes = 0; bulk?.close()
        videoLock.withLock { closed = true; pendingVideo = nil; refinementVideo = nil; refinementTimer?.cancel(); refinementTimer = nil }
        pendingStatistics = nil; onCodecFailure = nil
        onSignal = nil; onMessage = nil; onVideo = nil; onState = nil; onError = nil; onChannelsReady = nil
        outgoing = []; pendingCursor = nil; pendingICE = []; reliable?.close(); pointer?.close(); peer.close()
    }
    private func report(_ error: Error) { DispatchQueue.main.async { [weak self] in self?.onError?(error.localizedDescription) } }
}

// The bundled H.264 factories advertise Level 3.1 (720p). VideoToolbox rejects
// our 2560/3200-pixel desktop frames at that level with kVTParameterErr (-12902).
// Negotiate Level 5.2 on both ends, while passing the negotiated codec through
// unchanged so a peer with a lower level is never silently overridden.
private enum DesktopH264 {
    static var codecs: [RTCVideoCodecInfo] {
        ["640c34", "42e034"].map {
            RTCVideoCodecInfo(name: "H264", parameters: ["profile-level-id": $0, "level-asymmetry-allowed": "1", "packetization-mode": "1"])
        }
    }
}

private final class DesktopVideoEncoderFactory: NSObject, RTCVideoEncoderFactory {
    private let native = RTCDefaultVideoEncoderFactory()
    private let preferredCodec: String
    private let failures: DesktopCodecFailureRelay
    init(preferredCodec: String, failures: DesktopCodecFailureRelay) { self.preferredCodec = preferredCodec; self.failures = failures; super.init() }
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        // Profile 0 is 8-bit 4:2:0, matching our NV12 capture. H.264 remains
        // negotiable for older clients and uses the corrected desktop level.
        let efficient = native.supportedCodecs().filter {
            ["VP9", "AV1"].contains(preferredCodec) && $0.name == preferredCodec && ($0.name != "VP9" || $0.parameters["profile-id"] == "0")
        }
        return (preferredCodec == "H265" ? [DesktopHEVC.codec] : []) + efficient + DesktopH264.codecs
    }
    func createEncoder(_ info: RTCVideoCodecInfo) -> RTCVideoEncoder? {
        if info.name == "H265" { return DesktopHEVCEncoder(failures: failures) }
        return info.name == "H264" ? RTCVideoEncoderH264(codecInfo: info) : native.createEncoder(info)
    }
}

private final class DesktopVideoDecoderFactory: NSObject, RTCVideoDecoderFactory {
    private let native = RTCDefaultVideoDecoderFactory()
    private let failures: DesktopCodecFailureRelay
    init(failures: DesktopCodecFailureRelay) { self.failures = failures; super.init() }
    func supportedCodecs() -> [RTCVideoCodecInfo] {
        (DesktopHEVC.decodingSupported ? [DesktopHEVC.codec] : []) + native.supportedCodecs().filter { $0.name == "AV1" || ($0.name == "VP9" && $0.parameters["profile-id"] == "0") } + DesktopH264.codecs
    }
    func createDecoder(_ info: RTCVideoCodecInfo) -> RTCVideoDecoder? {
        if info.name == "H265" { return DesktopHEVCDecoder(failures: failures) }
        return info.name == "H264" ? RTCVideoDecoderH264() : native.createDecoder(info)
    }
}

extension RTCSession: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {
        if stateChanged == .stable {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.pendingRestart, self.signalingAvailable else { return }
                self.makeOffer(iceRestart: true)
            }
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.recordConnectionEvent("ice-state", state: newState.rawValue)
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {

    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.countSignal("localICEGenerated")
            guard DesktopUDPPolicy.allowsCandidate(candidate.sdp) else { self.countSignal("localICEPolicyRejected"); return }
            guard let signal = self.onSignal else { self.countSignal("localICEMissingHandler"); return }
            self.countSignal("localICEHandedToSignal")
            signal(.ice(sdp: candidate.sdp, mid: candidate.sdpMid, index: candidate.sdpMLineIndex))
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if dataChannel.label == "control-v1" { self.reliable = dataChannel }
            else if dataChannel.label == (self.interactiveV2 ? "pointer-v2" : "pointer-v1") { self.pointer = dataChannel }
            else if self.interactiveV2, dataChannel.label == "bulk-v2" { self.bulk = dataChannel }
            else { dataChannel.close(); return }
            dataChannel.delegate = self
            self.dataChannelDidChangeState(dataChannel)
        }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        peerConnected = newState == .connected
        DispatchQueue.main.async { [weak self] in self?.connectionChanged(newState) }
    }
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd rtpReceiver: RTCRtpReceiver, streams: [RTCMediaStream]) {
        if let video = rtpReceiver.track as? RTCVideoTrack {
            video.add(deliveryMeter)
            DispatchQueue.main.async { [weak self] in self?.onVideo?(video) }
        }
    }
}

private final class DesktopFrameDeliveryMeter: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var tracker = FrameDeliveryTracker()
    var snapshot: FrameDeliverySnapshot { lock.withLock { tracker.snapshot } }
    func setSize(_ size: CGSize) {}
    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        lock.withLock { tracker.observe(timestamp: UInt32(bitPattern: frame.timeStamp), at: ProcessInfo.processInfo.systemUptime) }
    }
}
extension RTCSession: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            if dataChannel.readyState == .closed {
                if let onControlClosed = self.onControlClosed { onControlClosed() }
                else { self.onError?("控制通道已断开，正在恢复连接。") }
                return
            }
            self.flush()
            if self.reliable?.readyState == .open, self.pointer?.readyState == .open, !self.interactiveV2 || self.bulk?.readyState == .open { self.onChannelsReady?() }
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        guard buffer.data.count <= ProtocolLimits.dataChannelBytes, let message = try? JSONDecoder().decode(SessionMessage.self, from: buffer.data) else { return }
        if dataChannel.label == "pointer-v1" || dataChannel.label == "pointer-v2" {
            switch message {
            case .input(let packet): guard case .move = packet.event else { return }
            case .cursorPosition: guard interactiveV2, !isHost else { return }
            default: return
            }
        } else if dataChannel.label == "bulk-v2" {
            switch message { case .clipboard, .fileStream, .terminal, .cursor, .statistics: break; default: return }
        }
        if case .input(let packet) = message, let callback = onInput { callback(packet); return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.lastControlReceived = ProcessInfo.processInfo.systemUptime
            if case .requestVideoRefresh = message {
                let now = ProcessInfo.processInfo.systemUptime
                if self.isHost, dataChannel.label == "control-v1", now - self.lastRefreshRequest >= 0.5 {
                    self.lastRefreshRequest = now
                    self.codecControl.requestKeyframe()
                    self.onVideoRefresh?()
                }
                return
            }
            if case .clipboardAcknowledged(let id) = message { self.acknowledgeClipboard(id); return }
            if case .cursorPosition(let cursor) = message { self.onMessage?(.cursor(cursor)); return }
            self.onMessage?(message)
        }
    }
    func dataChannel(_ dataChannel: RTCDataChannel, didChangeBufferedAmount amount: UInt64) { DispatchQueue.main.async { [weak self] in self?.flush() } }
}
