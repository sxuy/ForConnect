import Foundation
import AVFoundation
import WebRTC

/// Captured system PCM is the ONLY recording source. No microphone or loopback
/// driver is opened. All delivery to WebRTC runs on its ADM thread.
final class SystemAudioDevice: NSObject, RTCAudioDevice {
    private let lock = NSLock()
    private weak var delegate: RTCAudioDeviceDelegate?
    private var active = false
    private var converter: AVAudioConverter?
    private var inputFormat: AVAudioFormat?
    private let outputFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
    private var pending = Data()
    private var sampleTime: Float64 = 0
    private var queuedBlocks = 0
    var deviceInputSampleRate: Double { 48_000 }
    var inputIOBufferDuration: TimeInterval { 0.01 }
    var inputNumberOfChannels: Int { 2 }
    var inputLatency: TimeInterval { 0.01 }
    var deviceOutputSampleRate: Double { 48_000 }
    var outputIOBufferDuration: TimeInterval { 0.01 }
    var outputNumberOfChannels: Int { 2 }
    var outputLatency: TimeInterval { 0 }
    var isInitialized: Bool { lock.withLock { delegate != nil } }
    var isPlayoutInitialized: Bool { true }
    var isPlaying: Bool { false }
    var isRecordingInitialized: Bool { true }
    var isRecording: Bool { lock.withLock { active } }
    func initialize(with delegate: RTCAudioDeviceDelegate) -> Bool { lock.withLock { self.delegate = delegate }; return true }
    func terminateDevice() -> Bool { lock.withLock { delegate = nil; active = false }; return true }
    func initializePlayout() -> Bool { true }
    func startPlayout() -> Bool { true }
    func stopPlayout() -> Bool { true }
    func initializeRecording() -> Bool { true }
    func startRecording() -> Bool { lock.withLock { active = true }; return true }
    func stopRecording() -> Bool { lock.withLock { active = false }; return true }

    // Called exclusively on ScreenCapture's serial audio queue.
    func push(_ sample: CMSampleBuffer) {
        guard isRecording, let description = sample.formatDescription else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        let frames = AVAudioFrameCount(sample.numSamples)
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        input.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(frames), into: input.mutableAudioBufferList) == noErr else { return }
        if inputFormat != format { converter = AVAudioConverter(from: format, to: outputFormat); inputFormat = format; pending = Data() }
        guard let converter, let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(Double(frames) * 48_000 / format.sampleRate) + 32) else { return }
        var supplied = false, conversionError: NSError?
        let result = converter.convert(to: output, error: &conversionError) { _, status in
            if supplied { status.pointee = .noDataNow; return nil }
            supplied = true; status.pointee = .haveData; return input
        }
        guard result != .error, let bytes = output.audioBufferList.pointee.mBuffers.mData else { return }
        pending.append(bytes.assumingMemoryBound(to: UInt8.self), count: Int(output.frameLength) * 4)
        if pending.count > 48_000 * 4 / 5 { pending.removeAll(keepingCapacity: true); return }
        while pending.count >= 1920 {
            let block = Data(pending.prefix(1920)); pending.removeFirst(1920)
            let time = sampleTime; sampleTime += 480
            guard let delegate = lock.withLock({ self.delegate }) else { return }
            let accepted = lock.withLock { if queuedBlocks >= 20 { return false }; queuedBlocks += 1; return true }
            guard accepted else { continue }
            delegate.dispatchAsync { [weak self, weak delegate] in
                guard let self else { return }
                defer { self.lock.withLock { self.queuedBlocks -= 1 } }
                guard self.isRecording, let delegate else { return }
                block.withUnsafeBytes { bytes in
                    var flags: AudioUnitRenderActionFlags = []
                    var timestamp = AudioTimeStamp(); timestamp.mSampleTime = time; timestamp.mFlags = .sampleTimeValid
                    var list = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 2, mDataByteSize: 1920, mData: UnsafeMutableRawPointer(mutating: bytes.baseAddress)))
                    _ = delegate.deliverRecordedData(&flags, &timestamp, 0, 480, &list, nil, nil)
                }
            }
        }
    }
}
