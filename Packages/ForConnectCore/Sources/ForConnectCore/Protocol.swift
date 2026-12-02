import Foundation
import Darwin

public enum ProtocolLimits {
    public static let version = 1
    public static let signalingPort: UInt16 = 47991
    public static let frameBytes = 2 * 1024 * 1024
    public static let clipboardBytes = 1024 * 1024
    public static let legacyClipboardFileBytes = 16 * 1024 * 1024
    public static let clipboardFileBytes = 32 * 1024 * 1024
    public static let clipboardTransferBytes = clipboardFileBytes + 128 * 1024
    public static let dataChannelBytes = 48 * 1024
}

public enum ConnectionFault: Error, LocalizedError, Equatable {
    case invalidMessage, unsupportedVersion, oversizedMessage, expiredPairing, untrustedDevice
    case staleSession, invalidCoordinate, unavailable(String)
    public var errorDescription: String? {
        switch self {
        case .invalidMessage: return "无法解析连接消息。"
        case .unsupportedVersion: return "两端协议版本不一致，请更新应用。"
        case .oversizedMessage: return "消息超过允许大小。"
        case .expiredPairing: return "配对码已过期，请在 Mac 上重新生成。"
        case .untrustedDevice: return "设备未获授权或授权已被撤销。"
        case .staleSession: return "会话已失效，请重新连接。"
        case .invalidCoordinate: return "输入坐标无效。"
        case .unavailable(let detail): return detail
        }
    }
}

public struct DeviceIdentity: Codable, Equatable, Identifiable {
    public var id: String
    public var name: String
    public var hardwareModel: String? = nil
    public var publicKey: Data
    public init(id: String, name: String, publicKey: Data, hardwareModel: String? = nil) { self.id = id; self.name = name; self.publicKey = publicKey; self.hardwareModel = hardwareModel }
}

public struct Challenge: Codable {
    public var nonce: Data
    public var version: Int
    public init(nonce: Data) { self.nonce = nonce; version = ProtocolLimits.version }
    public func transcript(fingerprint: String, deviceID: String) -> Data {
        Data("ForConnection/auth/v\(version)/\(fingerprint)/\(deviceID)/".utf8) + nonce
    }
}

public struct Authentication: Codable {
    public var device: DeviceIdentity
    public var signature: Data
    public var pairingToken: String?
    public init(device: DeviceIdentity, signature: Data, pairingToken: String?) {
        self.device = device; self.signature = signature; self.pairingToken = pairingToken
    }
}

public enum Quality: String, Codable, CaseIterable, Identifiable {
    case balanced, sharp, smooth, retina
    public var id: String { rawValue }
    public var title: String { switch self { case .balanced: return "省流量"; case .sharp: return "文字清晰"; case .smooth: return "1080 流畅"; case .retina: return "2K · 60fps" } }
    public var fps: Int { self == .smooth || self == .retina ? 60 : 30 }
    public var maxPixelEdge: Int { self == .retina ? 2560 : self == .sharp ? 3200 : 1920 }
    public var maxBitrate: Int { bitrate(frameRate: nil) }
    public func bitrate(frameRate: VideoFrameRate?, compression: VideoCompression = .balanced) -> Int {
        let base = self == .retina ? 5_000_000 : self == .sharp ? 6_000_000 : 3_000_000
        let rate = frameRate?.rawValue ?? fps
        let target = rate == 60 ? base * 8 / 5 : rate == 15 ? base * 2 / 3 : base
        return compression == .efficient ? target * 2 / 3 : target
    }
    /// Operating rate for a sharp direct stream at this resolution and frame rate.
    /// GCC may send faster, but it may not fall below this during ordinary jitter.
    public func directBitrateFloor(frameRate: VideoFrameRate?) -> Int {
        bitrate(frameRate: frameRate) * 2
    }
    public static var resolutions: [Quality] { [.balanced, .retina, .sharp] }
    public var resolutionTitle: String { self == .retina ? "2K（2560）" : self == .sharp ? "超清（3200）" : "1080p" }
}

public enum VideoCompression: String, Codable, CaseIterable, Identifiable {
    case automatic, hevc, balanced, efficient, compatible
    public var id: String { rawValue }
    public var title: String { self == .automatic ? "流畅自动" : self == .hevc ? "HEVC" : self == .efficient ? "省流量" : self == .compatible ? "兼容" : "均衡" }
    public var detail: String {
        self == .automatic ? "优先 HEVC 硬件压缩与稳定帧率，异常时回退 H.264。" : self == .hevc ? "使用 HEVC 硬件编解码，优先控制帧延迟，异常时回退 H.264。" : self == .efficient ? "更高压缩，增加两端计算与电量消耗。" : self == .compatible ? "优先硬件兼容，适合发热或编码异常时使用。" : "兼顾文字清晰度、带宽与设备负载。"
    }
    public var preferredCodec: String { self == .automatic || self == .hevc ? "H265" : self == .efficient ? "AV1" : self == .compatible ? "H264" : "VP9" }
    public func fallback(after failures: Int) -> Self {
        if failures >= 1 && (self == .automatic || self == .hevc) { return .compatible }
        if failures >= 2 { return .compatible }
        if failures >= 1 && self == .efficient { return .balanced }
        return self
    }
}

public enum VideoFrameRate: Int, Codable, CaseIterable, Identifiable {
    case low = 15, standard = 30, high = 60
    public var id: Int { rawValue }
    public var title: String { "\(rawValue) fps" }
}

public enum DesktopPlacement: String, Codable, CaseIterable, Identifiable {
    case mirror, extend
    public var id: String { rawValue }
    public var title: String { self == .mirror ? "镜像" : "拓展显示器" }
}

public struct DisplayConfiguration: Codable, Equatable {
    public var logicalWidth: Int
    public var logicalHeight: Int
    public var hiDPI: Bool
    public var quality: Quality
    public var frameRate: VideoFrameRate?
    public init(logicalWidth: Int = 1366, logicalHeight: Int = 1024, hiDPI: Bool = true, quality: Quality = .balanced, frameRate: VideoFrameRate? = nil) {
        self.logicalWidth = logicalWidth; self.logicalHeight = logicalHeight; self.hiDPI = hiDPI; self.quality = quality
        self.frameRate = frameRate
    }
    public func validate() throws {
        guard (640...2048).contains(logicalWidth), (480...1536).contains(logicalHeight) else { throw ConnectionFault.invalidMessage }
    }
}

public struct SessionRequest: Codable {
    public var connectionBudgetMS: Int?
    public var takeover: Bool
    public var display: DisplayConfiguration
    public var transportMode: DesktopTransportMode?
    /// Absent values are mirror. Older clients did not send this field.
    public var placement: DesktopPlacement?
    public var resumeSessionID: UUID?
    public var restartICE: Bool?
    public var followIPhoneSimulator: Bool?
    public var freshInput: Bool?
    public var compression: VideoCompression?
    public var clipboardFiles: Bool?
    public var directMediaOnly: Bool?
    public var clipboardStreaming: Bool?
    public var clipboardFileByteLimit: Int?
    public var interactiveChannelsV2: Bool?
    public var logicalSessionID: UUID?
    public var experienceMode: DesktopExperienceMode?
    /// Mac clients set this so copy and paste stay text-only. Absent means the
    /// older shortcut path may still move files, which iOS continues to use.
    public var explicitFileTransfer: Bool? = nil
    public var resolvedPlacement: DesktopPlacement { placement ?? .mirror }
    public init(takeover: Bool = false, display: DisplayConfiguration = .init(), transportMode: DesktopTransportMode? = nil, placement: DesktopPlacement? = nil, resumeSessionID: UUID? = nil, restartICE: Bool? = nil, freshInput: Bool? = nil, compression: VideoCompression? = nil) {
        self.takeover = takeover; self.display = display; self.transportMode = transportMode; self.placement = placement; self.resumeSessionID = resumeSessionID; self.restartICE = restartICE; self.freshInput = freshInput; self.compression = compression
    }
}

public struct HostCapabilities: Codable {
    public var remoteTerminalV1: Bool?
    public var opensMissionControl: Bool?
    public var lockedUseV1: Bool?
    public var simulatorWindowV1: Bool?
    public var manualSimulatorWindowV1: Bool?
    public var simulatorHomeButtonV1: Bool?
    public var hostName: String
    public var virtualDisplay: Bool
    public var liveDisplayResize: Bool?
    public var screenCapture: Bool
    public var accessibility: Bool
    public var audio: Bool
    public var sessionResumption: Bool?
    public var compressionSelection: Bool?
    public var clipboardFiles: Bool?
    public var directMediaOnly: Bool?
    public var clipboardStreaming: Bool?
    public var clipboardFileByteLimit: Int?
    public var interactiveChannelsV2: Bool?
    public var codecs: [String]?
    public var telemetry: Bool?
    public var desktopExperience: Bool?
    public var updatePending: Bool?
    public init(hostName: String, virtualDisplay: Bool, screenCapture: Bool, accessibility: Bool, audio: Bool = true, sessionResumption: Bool? = nil, compressionSelection: Bool? = nil) {
        self.hostName = hostName; self.virtualDisplay = virtualDisplay; self.screenCapture = screenCapture
        self.accessibility = accessibility; self.audio = audio; self.sessionResumption = sessionResumption; self.compressionSelection = compressionSelection
    }
}

public enum SignalMessage: Codable {
    case lockedUse(LockedUseMessage)
    case challenge(Challenge), authenticate(Authentication), authenticated(HostCapabilities)
    case resizeDisplay(sessionID: UUID, width: Int, height: Int)
    case start(SessionRequest), started(UUID), busy(String), end, ping, pong
    case sdp(type: String, value: String), ice(sdp: String, mid: String?, index: Int32)
    // Extra optional fields preserve decoding of existing quality messages.
    // The host echoes requestID only after capture and encoder settings apply.
    case error(String, failure: DesktopFailureReason? = nil), status(String), quality(Quality, frameRate: VideoFrameRate? = nil, requestID: UUID? = nil, experience: DesktopExperienceMode? = nil)
}

public struct NormalizedPoint: Codable, Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public var isValid: Bool { x.isFinite && y.isFinite && (0...1).contains(x) && (0...1).contains(y) }
}

public struct KeyModifiers: OptionSet, Codable, Equatable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let shift = Self(rawValue: 1), control = Self(rawValue: 2), option = Self(rawValue: 4), command = Self(rawValue: 8), capsLock = Self(rawValue: 16)
}

public enum SimulatorTouchPhase: UInt, Codable { case began, moved, ended }

public enum InputEvent: Codable, Equatable {
    case simulatorHome
    case simulatorTouch(SimulatorTouchPhase, NormalizedPoint, NormalizedPoint?)
    case move(NormalizedPoint)
    case button(index: Int, down: Bool, point: NormalizedPoint, clicks: Int)
    case scroll(dx: Double, dy: Double, phase: Int, momentum: Int? = nil, point: NormalizedPoint? = nil)
    case key(hid: UInt16, down: Bool, modifiers: KeyModifiers, isRepeat: Bool)
    case text(String)
    case releaseAll
    public func validate() throws {
        switch self {
        case .simulatorTouch(_, let first, let second):
            guard first.isValid, second?.isValid != false else { throw ConnectionFault.invalidCoordinate }
        case .move(let point): guard point.isValid else { throw ConnectionFault.invalidCoordinate }
        case .button(let index, _, let point, let clicks):
            guard point.isValid, (0...2).contains(index), (1...3).contains(clicks) else { throw ConnectionFault.invalidMessage }
        case .scroll(let dx, let dy, let phase, let momentum, let point):
            guard dx.isFinite, dy.isFinite, abs(dx) <= 4096, abs(dy) <= 4096, (0...4).contains(phase), (0...3).contains(momentum ?? 0), point?.isValid != false else { throw ConnectionFault.invalidMessage }
        case .key(let hid, _, _, _): guard hid <= 231 else { throw ConnectionFault.invalidMessage }
        case .text(let text): guard text.utf8.count <= 32_768 else { throw ConnectionFault.oversizedMessage }
        case .simulatorHome, .releaseAll: break
        }
    }
}

public struct InputPacket: Codable {
    public var sessionID: UUID
    public var sequence: UInt64
    public var event: InputEvent
    public var surfaceID: UUID?
    public var pointerSequence: UInt64?
    public var hostTime: TimeInterval?
    public init(sessionID: UUID, sequence: UInt64, event: InputEvent, pointerSequence: UInt64? = nil, hostTime: TimeInterval? = nil, surfaceID: UUID? = nil) { self.surfaceID = surfaceID; self.sessionID = sessionID; self.sequence = sequence; self.event = event; self.pointerSequence = pointerSequence; self.hostTime = hostTime }
}

public struct CursorState: Codable {
    public var point: NormalizedPoint
    public var imagePNG: Data?
    public var hotX: Double
    public var hotY: Double
    public var width: Double
    public var height: Double
    public var pointerSequence: UInt64?
    public var hostTime: TimeInterval?
    public init(point: NormalizedPoint, imagePNG: Data?, hotX: Double = 0, hotY: Double = 0, width: Double = 20, height: Double = 24, pointerSequence: UInt64? = nil, hostTime: TimeInterval? = nil) {
        self.point = point; self.imagePNG = imagePNG; self.hotX = hotX; self.hotY = hotY; self.width = width; self.height = height; self.pointerSequence = pointerSequence; self.hostTime = hostTime
    }
}

public struct ClipboardChunk: Codable {
    /// Missing on older peers: plain UTF-8 text.
    public var files: Bool?
    public var id: UUID
    public var index: Int
    public var count: Int
    public var data: Data
    public init(id: UUID, index: Int, count: Int, data: Data, files: Bool? = nil) { self.id = id; self.index = index; self.count = count; self.data = data; self.files = files }
}

public struct DesktopLogicalSize: Codable, Equatable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) { self.width = width; self.height = height }
}

public struct SessionStatistics: Codable {
    public var roundTripMS: Double
    public var framesPerSecond: Double
    public var bitrateMbps: Double
    public var connection: String
    public var media: DesktopMediaSnapshot?
    public var transportCounters: [TrafficCounter]?
    public var health: DesktopHealthSnapshot?
    /// Logical size of the display that produced the current capture.
    public var logicalDisplaySize: DesktopLogicalSize?
    public init(roundTripMS: Double = 0, framesPerSecond: Double = 0, bitrateMbps: Double = 0, connection: String = "等待媒体") {
        self.roundTripMS = roundTripMS; self.framesPerSecond = framesPerSecond; self.bitrateMbps = bitrateMbps; self.connection = connection
    }
}

public struct CaptureSurface: Codable, Equatable {
    public let id: UUID
    public let simulator: Bool
    public let width: Int
    public let height: Int
    /// Device display within the full window frame, normalized from its top left.
    public let deviceScreen: CGRect?
    public init(id: UUID, simulator: Bool, width: Int, height: Int, deviceScreen: CGRect? = nil) {
        self.deviceScreen = deviceScreen
        self.id = id; self.simulator = simulator; self.width = width; self.height = height
    }
}

public enum SessionMessage: Codable {
    case captureSurface(CaptureSurface), followIPhoneSimulator(Bool)
    case selectSimulatorWindow(preferredModel: String?)
    case terminal(UUID, Data)
    case input(InputPacket), cursor(CursorState), clipboard(ClipboardChunk), requestClipboard
    case downloadSelection(UUID)
    case fileStream(UUID, ClipboardStreamFrame), fileReceipt(UUID, Int, Bool)
    case openMissionControl(sessionID: UUID, hostTime: TimeInterval)
    case clipboardAcknowledged(UUID), cursorPosition(CursorState), decodedFrame, updatingHost, requestVideoRefresh
    case statistics(SessionStatistics), enablePrivacy, displayConfirmationRequired, confirmDisplay, restoreDisplay, heartbeat, status(String)
}

extension Data {
    public var base64URLEncoded: String { base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
    public init?(base64URLEncoded string: String) {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        self.init(base64Encoded: s)
    }
}
