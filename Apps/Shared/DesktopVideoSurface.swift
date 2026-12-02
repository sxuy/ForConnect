#if os(macOS)
import AppKit
typealias DesktopSurfaceView = NSView
private typealias CompatibilityVideoView = RTCMTLNSVideoView
#else
import UIKit
typealias DesktopSurfaceView = UIView
private typealias CompatibilityVideoView = RTCMTLVideoView
#endif
import AVFoundation
import WebRTC

/// WebRTC calls this sink on a video thread. Keep one pending decoded frame so
/// a busy AppKit run loop resumes with the current desktop.
final class DesktopFrameSink: NSObject, RTCVideoRenderer {
    private let lock = NSLock()
    private var pending: RTCVideoFrame?
    private var replacements = 0
    var supersededFrames: Int { lock.withLock { replacements } }
    private let present: @MainActor (RTCVideoFrame) -> Void

    init(present: @escaping @MainActor (RTCVideoFrame) -> Void) {
        self.present = present
    }

    func setSize(_ size: CGSize) {} // Size and rotation come from the delivered frame.

    func renderFrame(_ frame: RTCVideoFrame?) {
        guard let frame else { return }
        let schedule = lock.withLock {
            let empty = pending == nil
            if !empty { replacements += 1 }
            pending = frame
            return empty
        }
        guard schedule else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let latest = lock.withLock {
                defer { self.pending = nil }
                return self.pending
            }
            if let latest { present(latest) }
        }
    }
}

final class DesktopVideoSurface: DesktopSurfaceView {
    #if os(macOS)
    private let display = AVSampleBufferDisplayLayer()
    #else
    override class var layerClass: AnyClass { AVSampleBufferDisplayLayer.self }
    private var display: AVSampleBufferDisplayLayer { layer as! AVSampleBufferDisplayLayer }
    #endif
    private var readiness: NSObjectProtocol?
    private var reportedReady = false
    var onFirstPicture: (() -> Void)?
    private var nextPictureBaseline = 0
    private var nextPicture: (() -> Void)?
    func afterNextPicture(_ action: @escaping () -> Void) {
        nextPictureBaseline = nativeFrames + fallbackFrames
        nextPicture = action
    }

    private func reportReady() {
        if let action = nextPicture, nativeFrames + fallbackFrames > nextPictureBaseline {
            nextPicture = nil
            action()
        }
        guard !reportedReady else { return }
        reportedReady = true
        onFirstPicture?()
    }
    private var format: CMVideoFormatDescription?
    private var fallback: CompatibilityVideoView?
    private var lastSize = CGSize.zero
    private var nativeFrames = 0
    private var fallbackFrames = 0
    var diagnostics: [String: String] {
        ["displayNativeEnqueues": String(nativeFrames), "displayFallbackSubmissions": String(fallbackFrames),
         "displaySupersededFrames": String(sink.supersededFrames), "displayLayerReady": display.isReadyForDisplay ? "1" : "0"]
    }
    var sizeChanged: ((CGSize) -> Void)?
    lazy var sink = DesktopFrameSink { [weak self] frame in self?.present(frame) }

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        layer = display
        #else
        isUserInteractionEnabled = false
        #endif
        readiness = NotificationCenter.default.addObserver(forName: .AVSampleBufferDisplayLayerReadyForDisplayDidChange,
                                                            object: display, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                guard let self, self.display.isReadyForDisplay else { return }
                self.reportReady()
            }
        }
        display.videoGravity = .resizeAspect
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    deinit { if let readiness { NotificationCenter.default.removeObserver(readiness) } }

    private func present(_ frame: RTCVideoFrame) {
        let rotated = frame.rotation == ._90 || frame.rotation == ._270
        let size = CGSize(width: Int(rotated ? frame.height : frame.width), height: Int(rotated ? frame.width : frame.height))
        let resized = size != lastSize
        if resized { lastSize = size; sizeChanged?(size) }
        if frame.rotation == ._0, let native = frame.buffer as? RTCCVPixelBuffer,
           Self.isNV12(native.pixelBuffer), !native.requiresCropping(),
           frame.width == CVPixelBufferGetWidth(native.pixelBuffer),
           frame.height == CVPixelBufferGetHeight(native.pixelBuffer),
           let sample = immediateSample(native.pixelBuffer, timestamp: frame.timeStampNs) {
            let renderer = display.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding { renderer.flush() }
            renderer.enqueue(sample)
            nativeFrames += 1
            if (!reportedReady || nextPicture != nil) && display.isReadyForDisplay { reportReady() }
            fallback?.removeFromSuperview()
            fallback = nil
        } else {
            // Preserve the SDK's handling of I420, crop/scale and rotation.
            let view: CompatibilityVideoView
            if let fallback {
                view = fallback
                if resized { view.setSize(size) }
            } else {
                view = CompatibilityVideoView(frame: bounds)
                #if os(macOS)
                view.autoresizingMask = [.width, .height]
                #else
                view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                view.videoContentMode = .scaleAspectFit
                #endif
                addSubview(view)
                fallback = view
                view.setSize(size)
            }
            view.renderFrame(frame)
            fallbackFrames += 1
            reportReady()
        }
    }

    private static func isNV12(_ image: CVPixelBuffer) -> Bool {
        let format = CVPixelBufferGetPixelFormatType(image)
        return format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
    }

    private func immediateSample(_ image: CVPixelBuffer, timestamp: Int64) -> CMSampleBuffer? {
        if format.map({ CMVideoFormatDescriptionMatchesImageBuffer($0, imageBuffer: image) }) != true {
            guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: image, formatDescriptionOut: &format) == noErr else { return nil }
        }
        guard let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: CMTime(value: timestamp, timescale: 1_000_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: image, formatDescription: format, sampleTiming: &timing, sampleBufferOut: &sample) == noErr,
              let sample, let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) else { return nil }
        let flags = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(flags, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(), Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return sample
    }
}
