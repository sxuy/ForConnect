import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import ForConnectCore

final class ScreenCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let videoQueue = DispatchQueue(label: "org.forconnect.app.video", qos: .userInteractive)
    private let audioQueue = DispatchQueue(label: "org.forconnect.app.audio", qos: .userInteractive)
    var onVideo: ((CVPixelBuffer, Int64, DesktopCaptureMetadata) -> Void)?
    private var contentGeneration: UInt64 = 0
    private var contentTimeNS: Int64 = 0
    var onAudio: ((CMSampleBuffer) -> Void)?
    var onFailure: ((String) -> Void)?
    var onFirstFrame: (() -> Void)?
    private var firstFrame = true
    private var lastIdlePush = 0.0
    private let stateLock = NSLock()
    private var active = false
    private var sampleCount = 0
    private var refreshSource: (filter: SCContentFilter, config: SCStreamConfiguration)?
    private var submittedFrames = 0
    private var completeFrames = 0
    private var idleFrames = 0
    private var lastStatus = "waiting"
    private var appliedSize = CGSize.zero
    private var appliedFPS = 0
    func health(sentFrames: Int) -> DesktopHealthSnapshot {
        stateLock.withLock { .init(captureFrames: submittedFrames, sentFrames: sentFrames, captureIdle: lastStatus == String(SCFrameStatus.idle.rawValue)) }
    }
    var diagnostics: [String: String] {
        stateLock.withLock { ["captureSource": simulatorCrop == nil ? "display" : "iPhoneSimulator", "captureSamples": String(sampleCount), "captureFrames": String(submittedFrames), "captureCompleteFrames": String(completeFrames), "captureIdleFrames": String(idleFrames), "captureStatus": lastStatus, "captureWidth": String(Int(appliedSize.width)), "captureHeight": String(Int(appliedSize.height)), "captureFPS": String(appliedFPS)] }
    }
    private var simulatorCrop: SimulatorFrameCrop?
    private var captureSize = CGSize.zero
    func start(displayID: CGDirectDisplayID, quality: Quality, frameRate: VideoFrameRate? = nil, captureAudio: Bool = false, excludingWindows: [UInt32] = [], simulator: SimulatorWindow? = nil) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        let filter: SCContentFilter
        if let simulator {
            guard excludingWindows.isEmpty,
                  let window = content.windows.first(where: { $0.windowID == simulator.id && $0.owningApplication?.processID == simulator.pid }),
                  window.frame.size == simulator.frame.size, let crop = SimulatorFrameCrop(simulator) else {
                throw ConnectionFault.unavailable("模拟器窗口已变化，正在重新选择画面。")
            }
            simulatorCrop = crop
            filter = SCContentFilter(desktopIndependentWindow: window)
        } else {
            guard let display = content.displays.first(where: { $0.displayID == displayID }) else {
                throw ConnectionFault.unavailable("虚拟显示器尚未就绪，或当前会话不可捕获。")
            }
            let excluded = content.windows.filter { excludingWindows.contains($0.windowID) }
            guard excluded.count == excludingWindows.count else { throw ConnectionFault.unavailable("屏幕保护窗口尚未就绪，已取消桌面采集。") }
            filter = SCContentFilter(display: display, excludingWindows: excluded)
        }
        let points = simulator?.frame.size ?? filter.contentRect.size
        captureSize = CGSize(width: points.width * CGFloat(filter.pointPixelScale), height: points.height * CGFloat(filter.pointPixelScale))
        if captureSize.width < 2 || captureSize.height < 2 {
            captureSize = CGSize(width: CGDisplayPixelsWide(displayID), height: CGDisplayPixelsHigh(displayID))
        }
        let config = makeConfiguration(quality, frameRate: frameRate, captureAudio: captureAudio)
        let next = SCStream(filter: filter, configuration: config, delegate: self)
        try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio { try next.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQueue) }
        stateLock.withLock { firstFrame = true; active = true }
        stream = next
        do { try await next.startCapture(); recordConfiguration(config, filter: filter) }
        catch { stateLock.withLock { active = false }; stream = nil; throw error }
        if !stateLock.withLock({ active }) { try? await next.stopCapture() }
    }
    private func makeConfiguration(_ quality: Quality, frameRate: VideoFrameRate?, captureAudio: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        applyQuality(quality, frameRate: frameRate, to: config)
        config.scalesToFit = true
        if simulatorCrop != nil {
            config.ignoreShadowsSingleWindow = true
            config.ignoreGlobalClipSingleWindow = true
            config.preservesAspectRatio = false
        }
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.queueDepth = 3; config.showsCursor = false
        config.capturesAudio = captureAudio
        if captureAudio {
            config.sampleRate = 48_000; config.channelCount = 2
            config.excludesCurrentProcessAudio = true
            config.captureMicrophone = false
        }
        return config
    }
    private func recordConfiguration(_ config: SCStreamConfiguration, filter: SCContentFilter? = nil) {
        stateLock.withLock {
            if let current = filter ?? refreshSource?.filter { refreshSource = (current, config) }
            appliedSize = CGSize(width: config.width, height: config.height)
            appliedFPS = Int(config.minimumFrameInterval.timescale)
        }
    }
    private func applyQuality(_ quality: Quality, frameRate: VideoFrameRate?, to config: SCStreamConfiguration) {
        let ratio = min(1, Double(quality.maxPixelEdge) / max(captureSize.width, captureSize.height))
        config.width = max(2, Int(captureSize.width * ratio) / 2 * 2)
        config.height = max(2, Int(captureSize.height * ratio) / 2 * 2)
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(frameRate?.rawValue ?? quality.fps))
    }
    /// A stationary desktop may not produce a stream callback for the next
    /// IDR. Sample it once with the live stream's window exclusions and size.
    func refreshIfIdle() {
        let (source, previous) = stateLock.withLock { (refreshSource, submittedFrames) }
        guard let source else { return }
        videoQueue.asyncAfter(deadline: .now() + .milliseconds(60)) { [weak self] in
            guard let self, self.canRefresh(source.config, after: previous) else { return }
            SCScreenshotManager.captureSampleBuffer(contentFilter: source.filter, configuration: source.config) { [weak self] sample, _ in
                guard let self, let sample, sample.isValid, let buffer = sample.imageBuffer else { return }
                self.videoQueue.async {
                    guard self.canRefresh(source.config, after: previous), let buffer = self.videoBuffer(buffer) else { return }
                    let timestamp = Int64(ProcessInfo.processInfo.systemUptime * 1e9)
                    self.contentGeneration &+= 1; self.contentTimeNS = timestamp
                    self.onVideo?(buffer, timestamp, .init(generation: self.contentGeneration, contentTimeNS: timestamp, changedFraction: nil))
                    self.stateLock.withLock { self.submittedFrames += 1 }
                }
            }
        }
    }
    private func videoBuffer(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if let simulatorCrop { return simulatorCrop.crop(buffer) }
        return buffer
    }
    private func canRefresh(_ config: SCStreamConfiguration, after count: Int) -> Bool {
        stateLock.withLock { active && refreshSource?.config === config && submittedFrames == count }
    }

    func stop() async {
        stateLock.withLock { active = false; refreshSource = nil }
        let previous = stream; stream = nil
        try? await previous?.stopCapture()
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard stateLock.withLock({ active }) else { return }
        DispatchQueue.main.async { [weak self] in self?.onFailure?(error.localizedDescription) }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard stateLock.withLock({ active }), sampleBuffer.isValid else { return }
        if type == .audio { onAudio?(sampleBuffer); return }
        guard type == .screen else { return }
        let status = frameStatus(sampleBuffer)
        stateLock.withLock { sampleCount += 1; lastStatus = status.map { String($0.rawValue) } ?? "missing" }
        guard let pixelBuffer = sampleBuffer.imageBuffer else { return }
        // A static main display often sends one .started frame and then only .idle.
        // Dropping those leaves the client with a negotiated track and zero pictures.
        switch status {
        case .blank, .suspended, .stopped: return
        case .idle:
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastIdlePush > 0.5 else { return }
            lastIdlePush = now
        default: break
        }
        let presentation = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let seconds = CMTimeGetSeconds(presentation)
        let timestamp = seconds.isFinite && seconds > 0 ? Int64(seconds * 1_000_000_000) : Int64(ProcessInfo.processInfo.systemUptime * 1_000_000_000)
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        // ScreenCaptureKit dirty rectangles and contentRect share frame coordinates.
        // Unknown mappings retain ordinary capture behavior, never authorize refinement.
        let info = attachments?.first
        let bounds = info?[.contentRect] as? CGRect
        let dirty = info?[.dirtyRects] as? [CGRect]
        let fraction: Double? = status == .idle ? 0 : bounds.flatMap { DesktopDirtyRegion.fraction(dirty, bounds: $0) }
        if contentTimeNS == 0 || fraction == nil || (fraction ?? 0) > 0 {
            contentGeneration &+= 1; contentTimeNS = timestamp
        }
        guard let output = videoBuffer(pixelBuffer) else { return }
        onVideo?(output, timestamp, .init(generation: contentGeneration, contentTimeNS: contentTimeNS, changedFraction: fraction))
        stateLock.withLock {
            submittedFrames += 1
            if status == .complete { completeFrames += 1 }
            if status == .idle { idleFrames += 1 }
        }
        let first = stateLock.withLock { if firstFrame { firstFrame = false; return true }; return false }
        if first { DispatchQueue.main.async { [weak self] in self?.onFirstFrame?() } }
    }
    private func frameStatus(_ sample: CMSampleBuffer) -> SCFrameStatus? {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int else { return nil }
        return SCFrameStatus(rawValue: raw)
    }
}
