import AVFoundation
import Speech

/// Keeps the project call usable when the Host can run text turns but its realtime
/// control connection is unavailable. Both recognition and synthesis run on device.
@MainActor final class DeviceProjectVoice {
    var onUtterance: ((String) -> Void)?
    var onFailure: ((String) -> Void)?
    /// Recognition revision, current text and whether it is final.
    var onPartial: ((Int, String, Bool) -> Void)?
    /// Spoken utterance index, text revealed so far and whether speech finished.
    var onSpeech: ((Int, String, Bool) -> Void)?
    var onLevels: ((Double, Double) -> Void)?
    private let engine = AVAudioEngine()
    private let speaker = AVSpeechSynthesizer()
    private let progress = SpeechProgress()
    private var utterances: [ObjectIdentifier: (index: Int, text: String)] = [:]
    private var utteranceCount = 0
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var recognition: SFSpeechRecognitionTask?
    private var silence: Task<Void, Never>?
    private var speechPulseTask: Task<Void, Never>?
    private var currentInputLevel = 0.0
    private var currentOutputLevel = 0.0
    private var revision = 0
    private var stopped = false
    private var muted = false
    private var lastText = ""
    private var tap = false

    func start() async throws {
        let granted = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
        }
        guard !stopped else { throw CancellationError() }
        guard granted else { throw VoiceUnavailable("请在 iPhone 设置中允许 ForConnect 使用语音识别。") }
        let candidates = [Locale.current, Locale(identifier: "zh-CN"), Locale(identifier: "en-US")]
        recognizer = candidates.compactMap { SFSpeechRecognizer(locale: $0) }.first { $0.supportsOnDeviceRecognition && $0.isAvailable }
        guard recognizer != nil else { throw VoiceUnavailable("此 iPhone 缺少可用的设备端语音识别语言。") }
        try engine.inputNode.setVoiceProcessingEnabled(true)
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.channelCount > 0, format.sampleRate > 0 else { throw VoiceUnavailable("通话麦克风暂不可用。") }
        speaker.usesApplicationAudioSession = true
        speaker.delegate = progress
        progress.onProgress = { [weak self] utterance, end, finished in
            guard let self, let entry = utterances[utterance] else { return }
            let full = entry.text as NSString
            let prefix = finished ? entry.text : full.substring(to: min(end, full.length))
            onSpeech?(entry.index, prefix, finished)
            if finished {
                speechPulseTask?.cancel()
                speechPulseTask = nil
                currentOutputLevel = 0
                onLevels?(currentInputLevel, 0)
            } else if speechPulseTask == nil {
                startSpeechEnvelope()
            }
            if finished { utterances[utterance] = nil }
        }
        listen()
        engine.prepare()
        try engine.start()
    }
    private func startSpeechEnvelope() {
        speechPulseTask?.cancel()
        speechPulseTask = Task { @MainActor [weak self] in
            var tick = 0.0
            while !Task.isCancelled, let self, !self.stopped, self.speaker.isSpeaking {
                tick += 0.35
                let env = 0.38 + 0.42 * abs(sin(tick * 2.1)) * (0.55 + 0.45 * abs(cos(tick * 0.9)))
                self.currentOutputLevel = env
                self.onLevels?(self.currentInputLevel, env)
                try? await Task.sleep(for: .milliseconds(60))
            }
            if let self {
                self.currentOutputLevel = 0
                self.onLevels?(self.currentInputLevel, 0)
            }
            self?.speechPulseTask = nil
        }
    }
    private func listen() {
        guard !stopped, !muted, let recognizer else { return }
        revision += 1; let current = revision
        let next = SFSpeechAudioBufferRecognitionRequest()
        next.requiresOnDeviceRecognition = true
        next.shouldReportPartialResults = true
        request = next
        let meterGate = MeterThrottle()
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
            next.append(buffer)
            if let sample = meterGate.sample(buffer) {
                Task { @MainActor [weak self] in
                    guard let self, !self.stopped else { return }
                    self.currentInputLevel = self.muted ? 0 : sample
                    self.onLevels?(self.currentInputLevel, self.currentOutputLevel)
                }
            }
        }
        tap = true
        recognition = recognizer.recognitionTask(with: next) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString ?? ""
            let final = result?.isFinal == true
            Task { @MainActor [weak self] in
                guard let self, self.revision == current, !self.stopped else { return }
                if !text.isEmpty, text != lastText {
                    lastText = text; speaker.stopSpeaking(at: .immediate)
                    onPartial?(current, text, false)
                    silence?.cancel()
                    silence = Task { [weak self] in
                        do { try await Task.sleep(for: .milliseconds(1000)) } catch { return }
                        if self?.revision == current { self?.complete() }
                    }
                }
                if final { complete() }
                else if let error = error as NSError? {
                    if error.code == 1110 || !lastText.isEmpty { complete() }
                    else { onFailure?("设备端语音识别中断，请重新拨打。") }
                }
            }
        }
    }
    private func complete() {
        let text = lastText.trimmingCharacters(in: .whitespacesAndNewlines)
        let utteranceRevision = revision
        cancelRecognition()
        if !text.isEmpty { onPartial?(utteranceRevision, text, true); onUtterance?(text) }
        listen()
    }
    private func cancelRecognition() {
        revision += 1; silence?.cancel(); silence = nil
        if tap { engine.inputNode.removeTap(onBus: 0); tap = false }
        request?.endAudio(); recognition?.cancel(); recognition = nil; request = nil; lastText = ""
    }
    func setMuted(_ value: Bool) {
        guard muted != value else { return }; muted = value
        if value { cancelRecognition() } else if engine.isRunning { listen() }
    }
    func speak(_ text: String) {
        guard !stopped else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: recognizer?.locale.identifier)
        utteranceCount += 1
        utterances[ObjectIdentifier(utterance)] = (utteranceCount, text)
        speaker.speak(utterance)
    }
    func stop() {
        stopped = true
        speechPulseTask?.cancel(); speechPulseTask = nil
        cancelRecognition(); speaker.stopSpeaking(at: .immediate); engine.stop()
        onLevels?(0, 0)
    }
    private struct VoiceUnavailable: LocalizedError {
        var errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

private final class MeterThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTime = 0.0
    func sample(_ buffer: AVAudioPCMBuffer) -> Double? {
        let now = CACurrentMediaTime()
        let allow = lock.withLock { () -> Bool in
            guard now - lastTime >= 0.055 else { return false }
            lastTime = now
            return true
        }
        guard allow, let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return nil }
        let count = Int(buffer.frameLength)
        let samples = channels[0]
        var sum: Float = 0
        for idx in 0..<count {
            let v = samples[idx]
            sum += v * v
        }
        let rms = sqrt(sum / Float(count))
        guard rms > 0.002 else { return 0 }
        return min(1.0, pow(Double(min(1.0, rms * 5.2)), 0.65))
    }
}

/// Reports how far synthesized speech has progressed so captions follow the voice.
private final class SpeechProgress: NSObject, AVSpeechSynthesizerDelegate {
    var onProgress: (@MainActor (ObjectIdentifier, Int, Bool) -> Void)?
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString characterRange: NSRange, utterance: AVSpeechUtterance) {
        report(utterance, end: characterRange.location + characterRange.length, finished: false)
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        report(utterance, end: .max, finished: true)
    }
    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        report(utterance, end: .max, finished: true)
    }
    private func report(_ utterance: AVSpeechUtterance, end: Int, finished: Bool) {
        let id = ObjectIdentifier(utterance)
        let callback = onProgress
        Task { @MainActor in callback?(id, end, finished) }
    }
}
