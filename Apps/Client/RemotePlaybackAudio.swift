import AVFoundation
import WebRTC

/// Plays the Mac's system audio. Recording methods succeed without opening the
/// microphone, so connecting does not touch microphone privacy.
final class RemotePlaybackAudioDevice: NSObject, RTCAudioDevice {
    private static let sessionLock = NSLock()
    private static var voiceActive = false
    private static var devices = NSHashTable<RemotePlaybackAudioDevice>.weakObjects()
    static func setVoiceActive(_ active: Bool) {
        sessionLock.withLock {
            voiceActive = active
            for device in devices.allObjects {
                if active { device.stopEngine() }
                else if device.isPlaying { _ = device.startEngine() }
            }
        }
    }
    private let lock = NSLock()
    private weak var delegate: RTCAudioDeviceDelegate?
    private let engine = AVAudioEngine()
    private var source: AVAudioSourceNode?
    private var playing = false
    private var recording = false
    private var pcm = [Int16](repeating: 0, count: 4800 * 2)

    var deviceInputSampleRate: Double { 48_000 }
    var inputIOBufferDuration: TimeInterval { 0.02 }
    var inputNumberOfChannels: Int { 1 }
    var inputLatency: TimeInterval { 0 }
    var deviceOutputSampleRate: Double { 48_000 }
    var outputIOBufferDuration: TimeInterval { 0.02 }
    var outputNumberOfChannels: Int { 2 }
    var outputLatency: TimeInterval { 0.01 }
    var isInitialized: Bool { lock.withLock { delegate != nil } }
    var isPlayoutInitialized: Bool { true }
    var isPlaying: Bool { lock.withLock { playing } }
    var isRecordingInitialized: Bool { true }
    var isRecording: Bool { lock.withLock { recording } }

    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool {
        lock.withLock { self.delegate = delegate }
        return true
    }
    func terminateDevice() -> Bool {
        Self.sessionLock.withLock { Self.devices.remove(self); stopEngine() }
        lock.withLock { delegate = nil; playing = false; recording = false }
        return true
    }
    func initializePlayout() -> Bool { true }
    func startPlayout() -> Bool {
        Self.sessionLock.withLock {
            Self.devices.add(self)
            guard Self.voiceActive || startEngine() else { return false }
            lock.withLock { playing = true }
            return true
        }
    }
    func stopPlayout() -> Bool {
        lock.withLock { playing = false }
        return true
    }
    func initializeRecording() -> Bool { true }
    func startRecording() -> Bool { lock.withLock { recording = true }; return true }
    func stopRecording() -> Bool { lock.withLock { recording = false }; return true }

    private func startEngine() -> Bool {
        if engine.isRunning { return true }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false) else { return false }
        let source = AVAudioSourceNode(format: format) { [weak self] _, timestamp, frameCount, audioBufferList -> OSStatus in
            self?.render(timestamp: timestamp, frameCount: frameCount, list: audioBufferList)
            return noErr
        }
        self.source = source
        engine.attach(source)
        engine.connect(source, to: engine.mainMixerNode, format: format)
        engine.prepare()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [])
            try session.setActive(true)
            try engine.start()
            return true
        } catch {
            stopEngine()
            return false
        }
    }
    private func stopEngine() {
        if engine.isRunning { engine.stop() }
        if let source {
            engine.detach(source)
            self.source = nil
        }
    }
    private func render(timestamp: UnsafePointer<AudioTimeStamp>, frameCount: AVAudioFrameCount, list: UnsafeMutablePointer<AudioBufferList>) {
        let frames = Int(frameCount)
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard frames > 0, frames <= 4800, buffers.count >= 2, let left = buffers[0].mData, let right = buffers[1].mData else { return }
        let samples = left.bindMemory(to: Float.self, capacity: frames)
        let opposite = right.bindMemory(to: Float.self, capacity: frames)
        guard isPlaying, let delegate = lock.withLock({ delegate }) else {
            for index in 0..<frames { samples[index] = 0; opposite[index] = 0 }
            return
        }
        pcm.withUnsafeMutableBytes { raw in
            var flags: AudioUnitRenderActionFlags = []
            var time = timestamp.pointee
            var input = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 4), mData: raw.baseAddress))
            _ = delegate.getPlayoutData(&flags, &time, 0, frameCount, &input)
        }
        for index in 0..<frames {
            samples[index] = Float(pcm[index * 2]) / 32768
            opposite[index] = Float(pcm[index * 2 + 1]) / 32768
        }
    }
}
