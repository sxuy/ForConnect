import Foundation
import VideoToolbox
import WebRTC
import ForConnectCore

/// Carries submission identity through the native buffer bridge, independent of
/// WebRTC's timestamp alignment. Cropping paths that replace the wrapper fail closed.
final class DesktopCapturePixelBuffer: RTCCVPixelBuffer {
    let captureMetadata: DesktopCaptureMetadata?
    init(pixelBuffer: CVPixelBuffer, metadata: DesktopCaptureMetadata?) {
        captureMetadata = metadata
        super.init(pixelBuffer: pixelBuffer, adaptedWidth: Int32(CVPixelBufferGetWidth(pixelBuffer)),
                   adaptedHeight: Int32(CVPixelBufferGetHeight(pixelBuffer)), cropWidth: Int32(CVPixelBufferGetWidth(pixelBuffer)),
                   cropHeight: Int32(CVPixelBufferGetHeight(pixelBuffer)), cropX: 0, cropY: 0)
    }
}

/// HEVC Main, 8-bit 4:2:0. The public WebRTC codec factories remain the
/// negotiation boundary; compressed video always travels over SRTP, not SCTP.
enum DesktopHEVC {
    static let codec = RTCVideoCodecInfo(name: "H265", parameters: ["profile-id": "1", "tier-flag": "0", "level-id": "153", "tx-mode": "SRST"])
    static var decodingSupported: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }
    static let encodingSupported: Bool = {
        var encoders: CFArray?
        guard VTCopyVideoEncoderList(nil, &encoders) == noErr,
              let values = encoders as? [[CFString: Any]] else { return false }
        return values.contains { ($0[kVTVideoEncoderList_CodecType] as? NSNumber)?.uint32Value == kCMVideoCodecType_HEVC && ($0[kVTVideoEncoderList_IsHardwareAccelerated] as? Bool) == true }
    }()
}

/// Delivered on main and owned by one PeerConnection, never shared globally.
final class DesktopCodecFailureRelay {
    var callback: (() -> Void)?
    private let lock = NSLock()
    private var refreshPending = false
    private var resetPending = false

    let refinementEnabled: Bool
    private var budget: DesktopHEVCBudget
    init(refinementEnabled: Bool = ProcessInfo.processInfo.environment["FC_HEVC_REFINEMENT"] == "1") {
        self.refinementEnabled = refinementEnabled; budget = DesktopHEVCBudget(enabled: refinementEnabled)
    }
    private var meter = DesktopEncoderMeter()
    private var latestContent: DesktopCaptureMetadata?
    private var encoderBusy = false
    private var encoderReady = false
    private var refinementPendingUntil = 0.0
    private var refinementSupported = true
    private var epoch = 0
    var encoderEpoch: Int { lock.withLock { epoch } }
    var hasHEVCEncoder: Bool { lock.withLock { encoderReady } }
    private var sendWaitMS: Double?
    private var feedbackAt = -Double.infinity
    private var previousLoss: Int?
    private var noNewLoss = false
    private var encoderOwner: UUID?
    private func resetEncoderState() {
        budget = DesktopHEVCBudget(enabled: refinementEnabled); latestContent = nil
        encoderBusy = false; encoderReady = false; refinementPendingUntil = 0; refinementSupported = true; epoch += 1; meter.reset()
        feedbackAt = -.infinity; previousLoss = nil; noNewLoss = false; sendWaitMS = nil
    }
    func resetEncoder(owner: UUID? = nil) { lock.withLock {
        guard owner == nil || encoderOwner == owner else { return }
        resetEncoderState(); encoderOwner = nil
    } }
    func prepareEncoder(owner: UUID) { lock.withLock { resetEncoderState(); encoderOwner = owner } }
    func encoderStarted(owner: UUID? = nil) { lock.withLock {
        if let owner, encoderOwner != owner { resetEncoderState(); encoderOwner = owner }
        encoderReady = true
    } }
    func feedback(wait: Double?, lost: Int?, now: Double) { lock.withLock {
        sendWaitMS = wait; feedbackAt = now
        noNewLoss = lost != nil && previousLoss != nil && lost == previousLoss
        previousLoss = lost
    } }
    func observe(_ value: DesktopCaptureMetadata, now: Double) { lock.withLock {
        if !value.refinement { latestContent = value; budget.observe(value, now: now) }
    } }
    func refinement(now: Double) -> DesktopCaptureMetadata? { lock.withLock {
        guard encoderReady, refinementSupported, var value = latestContent, now >= refinementPendingUntil,
              budget.shouldRefine(now: now, sendWaitMS: sendWaitMS, feedbackAge: now - feedbackAt,
                noNewLoss: noNewLoss, encoderIdle: !encoderBusy, keyframePending: refreshPending) else { return nil }
        value.refinement = true; refinementPendingUntil = now + 0.25; meter.submitRefinement(); return value
    } }
    func beginFrame(_ value: DesktopCaptureMetadata?) { lock.withLock {
        encoderBusy = true
        if value == nil, latestContent != nil { refinementSupported = false; meter.property("metadataBridge", status: -1) }
        else if value != nil { meter.property("metadataBridge", status: 0) }
        if value?.refinement == true { refinementPendingUntil = 0 }
    } }
    func frameEnded(_ value: DesktopCaptureMetadata?, bytes: Int?, milliseconds: Double = 0, key: Bool = false, owner: UUID? = nil) { lock.withLock {
        guard owner == nil || owner == encoderOwner else { return }
        encoderBusy = false
        if let bytes {
            meter.encoded(bytes: bytes, milliseconds: milliseconds, key: key, refinement: value?.refinement == true, contentGeneration: value?.generation)
            if let value, value.refinement { budget.completed(generation: value.generation) }
        }
    } }
    func qp(base: Int, bitrate: UInt32, first: Bool, key: Bool, value: DesktopCaptureMetadata?, keyBudget: Bool) -> Int { lock.withLock {
        budget.qp(base: base, bitrateKbps: bitrate, first: first, key: key,
                  refinement: refinementSupported && value?.refinement == true && value?.generation == latestContent?.generation, keyBudget: keyBudget)
    } }
    func skipped() { lock.withLock { meter.skip() } }
    func replaced() { lock.withLock { meter.replace() } }
    func property(_ name: String, status: OSStatus) { lock.withLock {
        meter.property(name, status: Int(status))
        if name == "minimumQP", status != noErr { refinementSupported = false }
    } }
    func encoderSnapshot(now: Double) -> DesktopEncoderSnapshot { lock.withLock { meter.snapshot(now: now) } }
    func requestKeyframe() { lock.withLock { refreshPending = true } }
    func takeKeyframeRequest() -> Bool { lock.withLock { defer { refreshPending = false }; return refreshPending } }
    func requestDecoderReset() { lock.withLock { resetPending = true } }
    func takeDecoderReset() -> Bool { lock.withLock { defer { resetPending = false }; return resetPending } }
    func failed() { DispatchQueue.main.async { [weak self] in self?.callback?() } }
}

private final class HEVCFrameContext {
    let timestamp: UInt32
    let captureNS: Int64
    let startMS: Int64
    var metadata: DesktopCaptureMetadata?
    init(_ frame: RTCVideoFrame) {
        timestamp = UInt32(bitPattern: frame.timeStamp); captureNS = frame.timeStampNs
        startMS = Int64(ProcessInfo.processInfo.systemUptime * 1000)
    }
}

private final class HEVCInfo: NSObject, RTCCodecSpecificInfo {}

final class DesktopHEVCEncoder: NSObject, RTCVideoEncoder {
    private let encoderID = UUID()
    private let failures: DesktopCodecFailureRelay
    init(failures: DesktopCodecFailureRelay) { self.failures = failures; super.init() }
    private let options = ProcessInfo.processInfo.environment
    private let lock = NSRecursiveLock()
    private var session: VTCompressionSession?
    private var callback: RTCVideoEncoderCallback?
    private var inFlight = 0
    private var width = 0, height = 0
    private var frameRate: Int32 = 60
    private var bitrateKbps: UInt32 = 3000
    private var lastKeyNS: Int64?
    private var pendingKeyframe = false
    private var keyframePeriodNS: Int64 = 120_000_000_000
    private var baseQP = 28
    private var appliedQP = 28
    private var rateWindow = DesktopHEVCRateWindow(seconds: nil)
    private var savedSettings: RTCVideoEncoderSettings?
    private var hardware = false
    var resolutionAlignment: Int { 2 }
    var applyAlignmentToAllSimulcastLayers: Bool { true }
    var supportsNativeHandle: Bool { true }
    func setCallback(_ callback: RTCVideoEncoderCallback?) { lock.lock(); self.callback = callback; lock.unlock() }
    func implementationName() -> String { "VideoToolbox HEVC HW" }
    func scalingSettings() -> RTCVideoEncoderQpThresholds? { nil }

    func startEncode(with settings: RTCVideoEncoderSettings, numberOfCores: Int32) -> Int {
        _ = release()
        failures.prepareEncoder(owner: encoderID)
        rateWindow = DesktopHEVCRateWindow(seconds: Double(options["FC_HEVC_RESERVOIR"] ?? "0")); savedSettings = settings
        lock.lock(); defer { lock.unlock() }
        width = Int(settings.width); height = Int(settings.height)
        frameRate = Int32(max(1, settings.maxFramerate))
        let keyframeSeconds = max(2, min(120, Double(options["FC_HEVC_KEYFRAME_SECONDS"] ?? "120") ?? 120))
        keyframePeriodNS = Int64(keyframeSeconds * 1_000_000_000); lastKeyNS = nil; pendingKeyframe = false
        bitrateKbps = UInt32(max(100, settings.startBitrate))
        // On the macOS 27 validation host, the low-latency VT path at
        // 3200×1800 deadlocked inside RemoteVideoEncoder during teardown.
        // Keep the verified standard hardware path above 2560; the explicit
        // override exists only for controlled codec experiments.
        let lowLatency = options["FC_HEVC_LOW_LATENCY"].map { $0 == "1" } ?? (max(width, height) <= 2560)
        var specification: [CFString: Any] = [kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder: true]
        if lowLatency { specification[kVTVideoEncoderSpecification_EnableLowLatencyRateControl] = true }
        let sourceAttributes: [CFString: Any] = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                               kCVPixelBufferWidthKey: width, kCVPixelBufferHeightKey: height,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:]]
        let status = VTCompressionSessionCreate(allocator: kCFAllocatorDefault, width: Int32(width), height: Int32(height), codecType: kCMVideoCodecType_HEVC, encoderSpecification: specification as CFDictionary, imageBufferAttributes: sourceAttributes as CFDictionary, compressedDataAllocator: nil, outputCallback: { refcon, context, status, flags, sample in
            guard let refcon, let context else { return }
            let encoder = Unmanaged<DesktopHEVCEncoder>.fromOpaque(refcon).takeUnretainedValue()
            let frame = Unmanaged<HEVCFrameContext>.fromOpaque(context).takeRetainedValue()
            encoder.completed(frame, status: status, flags: flags, sample: sample)
        }, refcon: Unmanaged.passUnretained(self).toOpaque(), compressionSessionOut: &session)
        guard status == noErr, let session else { failures.failed(); return -1 }
        failures.property("maxFrameDelay", status: VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxFrameDelayCount, value: NSNumber(value: 1)))
        let properties: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_HEVC_Main_AutoLevel,
            // RTCP PLI requests still force an immediate keyframe. Avoid an
            // unnecessary full refresh every ten seconds during healthy use.
            kVTCompressionPropertyKey_MaxKeyFrameInterval: Int(keyframeSeconds * Double(frameRate)),
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: keyframeSeconds,
            kVTCompressionPropertyKey_ExpectedFrameRate: settings.maxFramerate,
            kVTCompressionPropertyKey_AverageBitRate: max(100_000, settings.startBitrate * 1000)
        ]
        let propertyStatus = VTSessionSetProperties(session, propertyDictionary: properties as CFDictionary)
        failures.property("configuration", status: propertyStatus)
        guard propertyStatus == noErr,
              VTCompressionSessionPrepareToEncodeFrames(session) == noErr else { VTCompressionSessionInvalidate(session); self.session = nil; failures.failed(); return -1 }
        // With unbounded quality, almost static text produced ~400 KB IDRs
        // despite tiny delta frames, stalling RTP delivery for ~600 ms. A QP
        // floor of 32 reduced those bursts to ~150 KB in the M4 2K/60 fixture.
        // GCC still chooses bitrate; this is an encoder quality/latency tradeoff,
        // not a fixed network bitrate limit. The override supports A/B testing.
        if let qp = Int(options["FC_HEVC_MIN_QP"] ?? "28") {
            baseQP = min(51, max(0, qp)); appliedQP = baseQP
            let result = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: NSNumber(value: min(51, max(0, qp))))
            failures.property("minimumQP", status: result)
            var effective: CFTypeRef?
            VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, allocator: nil, valueOut: &effective)
            if options["FC_HEVC_TRACE"] == "1" { fputs("HEVC minimum QP status=\(result) effective=\(String(describing: effective))\n", stderr) }
        }
        var accelerated: CFTypeRef?
        VTSessionCopyProperty(session, key: kVTCompressionPropertyKey_UsingHardwareAcceleratedVideoEncoder, allocator: nil, valueOut: &accelerated)
        // RequireHardwareAcceleratedVideoEncoder also covers Apple's low-latency
        // encoder, which does not consistently expose the runtime property.
        hardware = (accelerated as? Bool) ?? true
        if hardware { failures.encoderStarted(owner: encoderID) } else { failures.failed() }; return hardware ? 0 : -1
    }
    func encode(_ frame: RTCVideoFrame, codecSpecificInfo info: RTCCodecSpecificInfo?, frameTypes: [NSNumber]) -> Int {
        lock.lock()
        if rateWindow.requiresRebuild, inFlight == 0, let settings = savedSettings {
            lock.unlock()
            guard startEncode(with: settings, numberOfCores: 1) == 0 else { return -1 }
            lock.lock(); rateWindow.rebuiltWithoutLimit()
        }
        guard let session, let buffer = frame.buffer as? RTCCVPixelBuffer else { lock.unlock(); return -1 }
        let requestedKey = frameTypes.contains { $0.uintValue == RTCFrameType.videoFrameKey.rawValue }
        // Keep only one VT submission active. On macOS 27 the low-latency
        // encoder can synchronously renegotiate pixel attributes in its XPC
        // callback; submitting the next frame during that callback deadlocks
        // inside VT. The raw-frame mailbox still keeps the latest capture.
        guard inFlight == 0 else { pendingKeyframe = pendingKeyframe || requestedKey; lock.unlock(); failures.skipped(); return 0 }
        let frameContext = HEVCFrameContext(frame)
        frameContext.metadata = (frame.buffer as? DesktopCapturePixelBuffer)?.captureMetadata
        failures.encoderStarted(owner: encoderID)
        failures.beginFrame(frameContext.metadata)
        let context = Unmanaged.passRetained(frameContext)
        inFlight += 1
        let duration = CMTime(value: 1, timescale: frameRate)
        let refresh = failures.takeKeyframeRequest()
        let key = requestedKey || refresh || pendingKeyframe || lastKeyNS == nil || frame.timeStampNs - (lastKeyNS ?? frame.timeStampNs) >= keyframePeriodNS
        pendingKeyframe = false
        let nextQP = failures.qp(base: baseQP, bitrate: bitrateKbps, first: lastKeyNS == nil, key: key,
                                  value: frameContext.metadata, keyBudget: options["FC_HEVC_KEYFRAME_BUDGET"] != "0")
        let changeQP = nextQP != appliedQP; appliedQP = nextQP
        if key { lastKeyNS = frame.timeStampNs }
        // VideoToolbox can synchronously wait for its output callback on another
        // thread. Never hold the callback's state lock across a VT operation.
        lock.unlock()
        if changeQP {
            let status = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MinAllowedFrameQP, value: NSNumber(value: nextQP))
            failures.property("minimumQP", status: status)
        }
        let properties = key ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        let result = VTCompressionSessionEncodeFrame(session, imageBuffer: buffer.pixelBuffer, presentationTimeStamp: CMTime(value: frame.timeStampNs, timescale: 1_000_000_000), duration: duration, frameProperties: properties, sourceFrameRefcon: context.toOpaque(), infoFlagsOut: nil)
        if result == kVTVideoEncoderMalfunctionErr { failures.failed() }
        if result != noErr { lock.lock(); inFlight -= 1; lock.unlock(); failures.frameEnded(frameContext.metadata, bytes: nil, owner: encoderID); context.release() }
        return result == noErr ? 0 : -1
    }
    func setBitrate(_ bitrateKbit: UInt32, framerate: UInt32) -> Int32 {
        let funded = max(100, bitrateKbit)
        lock.lock(); let current = session; frameRate = Int32(max(1, framerate)); bitrateKbps = funded; lock.unlock()
        guard let session = current else { return -1 }
        if options["FC_HEVC_TRACE_RATES"] == "1" { fputs("HEVC rate target=\(funded)kbps requested=\(bitrateKbit)kbps fps=\(framerate)\n", stderr) }
        let result = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: NSNumber(value: UInt64(max(100, funded)) * 1000))
        // Follow WebRTC's live congestion target with a short encoder reservoir.
        // This bounds keyframe bursts, not the connection's available bandwidth;
        // the budget rises with WebRTC and has no application bitrate ceiling.
        let statuses = rateWindow.update(bitrateKbps: funded) { limits in
            Int(VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: limits as CFArray))
        }
        for (name, status) in statuses { failures.property(name, status: OSStatus(status)) }
        failures.property("averageBitrate", status: result)
        _ = VTSessionSetProperty(session, key: kVTCompressionPropertyKey_ExpectedFrameRate, value: NSNumber(value: framerate))
        return result == noErr ? 0 : -1
    }
    func release() -> Int {
        lock.lock(); let old = session; session = nil; lock.unlock()
        if let old { VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid); VTCompressionSessionInvalidate(old) }
        failures.resetEncoder(owner: encoderID)
        return 0
    }
    private func completed(_ frame: HEVCFrameContext, status: OSStatus, flags: VTEncodeInfoFlags, sample: CMSampleBuffer?) {
        lock.lock(); inFlight = max(0, inFlight - 1); let deliver = callback; lock.unlock()
        var reported = false
        defer { if !reported { failures.frameEnded(frame.metadata, bytes: nil, owner: encoderID) } }
        if status == kVTVideoEncoderMalfunctionErr { failures.failed() }
        guard status == noErr, !flags.contains(.frameDropped), let sample, let block = CMSampleBufferGetDataBuffer(sample), let format = CMSampleBufferGetFormatDescription(sample) else { return }
        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]]
        let key = attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool != true
        var data = Data()
        let startCode = Data([0, 0, 0, 1])
        if key {
            for index in 0..<3 {
                var pointer: UnsafePointer<UInt8>?, size = 0
                guard CMVideoFormatDescriptionGetHEVCParameterSetAtIndex(format, parameterSetIndex: index, parameterSetPointerOut: &pointer, parameterSetSizeOut: &size, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil) == noErr, let pointer else { return }
                data.append(startCode); data.append(pointer, count: size)
            }
        }
        guard Self.appendAnnexB(block, to: &data) else { return }
        let image = RTCEncodedImage()
        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
        image.buffer = data; image.encodedWidth = dimensions.width; image.encodedHeight = dimensions.height
        image.timeStamp = frame.timestamp; image.captureTimeMs = frame.captureNS / 1_000_000
        image.encodeStartMs = frame.startMS; image.encodeFinishMs = Int64(ProcessInfo.processInfo.systemUptime * 1000)
        image.frameType = key ? .videoFrameKey : .videoFrameDelta; image.rotation = ._0; image.contentType = .screenshare
        if options["FC_HEVC_TRACE"] == "1", key || image.encodeFinishMs - image.encodeStartMs > 30 {
            fputs("HEVC frame key=\(key) bytes=\(data.count) encodeMS=\(image.encodeFinishMs - image.encodeStartMs) at=\(image.encodeFinishMs) rtp=\(image.timeStamp)\n", stderr)
        }
        failures.frameEnded(frame.metadata, bytes: data.count, milliseconds: Double(image.encodeFinishMs - image.encodeStartMs), key: key, owner: encoderID)
        reported = true
        _ = deliver?(image, HEVCInfo())
    }
    /// VideoToolbox length prefixes and Annex B start codes are both four
    /// bytes here. Copy the (possibly fragmented) VT block directly into its
    /// final packetizer input and replace just the prefixes in place.
    static func appendAnnexB(_ block: CMBlockBuffer, to data: inout Data) -> Bool {
        let length = CMBlockBufferGetDataLength(block)
        guard length >= 5 else { return false }
        let prefixLength = data.count
        data.count += length
        let valid = data.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) -> Bool in
            let base = raw.baseAddress! + prefixLength
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: base) == noErr else { return false }
            var offset = 0
            while offset + 4 <= length {
                let count = Int(UInt32(bigEndian: base.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard count > 0, count <= length - offset - 4 else { return false }
                base.storeBytes(of: UInt32(1).bigEndian, toByteOffset: offset, as: UInt32.self)
                offset += 4 + count
            }
            return offset == length
        }
        if !valid { data.count = prefixLength }
        return valid
    }
    deinit { _ = release() }
}

final class DesktopHEVCDecoder: NSObject, RTCVideoDecoder {
    private let failures: DesktopCodecFailureRelay
    init(failures: DesktopCodecFailureRelay) { self.failures = failures; super.init() }
    private let trace = ProcessInfo.processInfo.environment["FC_HEVC_TRACE"] == "1"
    private var session: VTDecompressionSession?
    private var format: CMVideoFormatDescription?
    private var parameterSets: [Int: Data] = [:]
    private let lock = NSLock()
    private var callback: RTCVideoDecoderCallback?
    func setCallback(_ callback: @escaping RTCVideoDecoderCallback) { lock.withLock { self.callback = callback } }
    func implementationName() -> String { "VideoToolbox HEVC HW" }
    func startDecode(withNumberOfCores numberOfCores: Int32) -> Int { if !DesktopHEVC.decodingSupported { failures.failed(); return -1 }; return 0 }
    func release() -> Int {
        if let session { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session) }
        session = nil; format = nil; parameterSets = [:]; return 0
    }
    func decode(_ encodedImage: RTCEncodedImage, missingFrames: Bool, codecSpecificInfo info: RTCCodecSpecificInfo?, renderTimeMs: Int64) -> Int {
        if failures.takeDecoderReset() { _ = release() }
        let bytes = encodedImage.buffer
        let units = Self.nalRanges(bytes)
        guard !units.isEmpty else { return -1 }
        if trace, encodedImage.frameType == .videoFrameKey {
            fputs("HEVC decode key bytes=\(encodedImage.buffer.count) at=\(Int64(ProcessInfo.processInfo.systemUptime * 1000)) render=\(renderTimeMs) rtp=\(encodedImage.timeStamp)\n", stderr)
        }
        var changed = false
        var slices = [Range<Data.Index>]()
        var size = 0
        for unit in units {
            let type = Int((bytes[unit.lowerBound] >> 1) & 0x3f)
            if (32...34).contains(type) {
                let value = bytes[unit]
                if parameterSets[type] != value { parameterSets[type] = Data(value); changed = true }
            } else {
                guard UInt32(exactly: unit.count) != nil else { return -1 }
                slices.append(unit)
                size += 4 + unit.count
            }
        }
        if changed || session == nil {
            guard let vps = parameterSets[32], let sps = parameterSets[33], let pps = parameterSets[34] else { return -1 }
            if let session { VTDecompressionSessionWaitForAsynchronousFrames(session); VTDecompressionSessionInvalidate(session); self.session = nil }
            let result = vps.withUnsafeBytes { v in sps.withUnsafeBytes { s in pps.withUnsafeBytes { p in
                let pointers = [v.bindMemory(to: UInt8.self).baseAddress!, s.bindMemory(to: UInt8.self).baseAddress!, p.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [vps.count, sps.count, pps.count]
                return CMVideoFormatDescriptionCreateFromHEVCParameterSets(allocator: nil, parameterSetCount: 3, parameterSetPointers: pointers, parameterSetSizes: sizes, nalUnitHeaderLength: 4, extensions: nil, formatDescriptionOut: &format)
            } } }
            guard result == noErr, let format else { return -1 }
            var output = VTDecompressionOutputCallbackRecord(decompressionOutputCallback: { refcon, context, status, _, buffer, _, _ in
                guard let context else { return }
                let stamp = Unmanaged<HEVCDecodeContext>.fromOpaque(context).takeRetainedValue()
                guard status == noErr, let buffer, let refcon else { return }
                let decoder = Unmanaged<DesktopHEVCDecoder>.fromOpaque(refcon).takeUnretainedValue()
                let frame = RTCVideoFrame(buffer: RTCCVPixelBuffer(pixelBuffer: buffer), rotation: ._0, timeStampNs: stamp.captureMS * 1_000_000)
                frame.timeStamp = Int32(bitPattern: stamp.timestamp)
                decoder.lock.withLock { decoder.callback }?(frame)
            }, decompressionOutputRefCon: Unmanaged.passUnretained(self).toOpaque())
            let attributes = [kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary
            let specification = [kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder: true] as CFDictionary
            guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: specification, imageBufferAttributes: attributes, outputCallback: &output, decompressionSessionOut: &session) == noErr else { failures.failed(); return -1 }
        }
        guard size > 0, let session, let format else { return 0 }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: size, blockAllocator: nil, customBlockSource: nil, offsetToData: 0, dataLength: size, flags: 0, blockBufferOut: &block) == noErr, let block,
              CMBlockBufferAssureBlockMemory(block) == noErr else { return -1 }
        var destination: UnsafeMutablePointer<Int8>?
        guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: nil, dataPointerOut: &destination) == noErr, let destination else { return -1 }
        bytes.withUnsafeBytes { source in
            var out = UnsafeMutableRawPointer(destination)
            for slice in slices {
                var length = UInt32(slice.count).bigEndian
                withUnsafeBytes(of: &length) { out.copyMemory(from: $0.baseAddress!, byteCount: 4) }
                out += 4
                out.copyMemory(from: source.baseAddress! + (slice.lowerBound - bytes.startIndex), byteCount: slice.count)
                out += slice.count
            }
        }
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: block, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr, let sample else { return -1 }
        let context = Unmanaged.passRetained(HEVCDecodeContext(timestamp: encodedImage.timeStamp, captureMS: encodedImage.captureTimeMs))
        // Reordering is disabled at the encoder. Temporal processing permits
        // indefinite output delay, which is inappropriate for an interactive stream.
        let status = VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression], frameRefcon: context.toOpaque(), infoFlagsOut: nil)
        if status == kVTVideoDecoderMalfunctionErr { failures.failed() }
        if status != noErr { context.release() }
        return status == noErr ? 0 : -1
    }
    // Annex B start codes are 00 00 01 or 00 00 00 01. Search the original
    // compressed bytes and copy each slice only into the VT-owned block.
    static func nalRanges(_ data: Data) -> [Range<Data.Index>] {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress, raw.count >= 3 else { return [] }
            var ranges = [Range<Data.Index>]()
            var start: Int?
            var offset = 2
            while offset < raw.count, let one = memchr(base + offset, 1, raw.count - offset) {
                let i = base.distance(to: UnsafeRawPointer(one))
                offset = i + 1
                guard raw[i - 1] == 0, raw[i - 2] == 0 else { continue }
                let end = i >= 3 && raw[i - 3] == 0 ? i - 3 : i - 2
                if let start, end - start >= 2 {
                    ranges.append((data.startIndex + start)..<(data.startIndex + end))
                }
                start = offset
            }
            if let start, raw.count - start >= 2 {
                ranges.append((data.startIndex + start)..<data.endIndex)
            }
            return ranges
        }
    }
    deinit { _ = release() }
}

private final class HEVCDecodeContext {
    let timestamp: UInt32, captureMS: Int64
    init(timestamp: UInt32, captureMS: Int64) { self.timestamp = timestamp; self.captureMS = captureMS }
}
