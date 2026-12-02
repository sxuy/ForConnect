import Foundation

public enum DesktopFailureReason: String, Codable {
    case signaling, network, media, capture, codec, permission
}

/// One state contract shared by both native clients. A media replacement also
/// invalidates callbacks even when the host preserves the logical session ID.
public struct DesktopConnectionState: Equatable {
    public enum Phase: String, Codable { case idle, connecting, ready, paused, recovering, needsAttention }
    public private(set) var phase: Phase = .idle
    public private(set) var reason: DesktopFailureReason?
    public private(set) var generation = UUID()
    public private(set) var recoveryCount = 0
    public private(set) var firstFrameMS: Double?
    public private(set) var latestRecoveryMS: Double?
    private var began: TimeInterval?
    private var recoveringSince: TimeInterval?
    public var acceptsInput: Bool { phase == .ready }
    public init() {}
    @discardableResult public mutating func begin(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> UUID {
        began = now; recoveringSince = nil; firstFrameMS = nil; latestRecoveryMS = nil
        generation = UUID(); phase = .connecting; reason = nil; recoveryCount = 0; return generation
    }
    @discardableResult public mutating func replaceMedia() -> UUID {
        generation = UUID(); phase = recoveringSince == nil ? .connecting : .recovering; return generation
    }
    public func accepts(_ token: UUID) -> Bool { token == generation && phase != .idle && phase != .paused && phase != .needsAttention }
    public mutating func receivedFrame(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if firstFrameMS == nil, let began { firstFrameMS = max(0, now - began) * 1000 }
        if let recoveringSince { latestRecoveryMS = max(0, now - recoveringSince) * 1000; self.recoveringSince = nil }
        phase = .ready; if reason != .signaling { reason = nil }
    }
    public mutating func signaling(available: Bool) {
        if available { if reason == .signaling { reason = nil } }
        else { reason = .signaling; if phase != .ready { phase = .recovering } }
    }
    public mutating func waitForMedia(_ reason: DesktopFailureReason, now: TimeInterval = ProcessInfo.processInfo.systemUptime) { self.reason = reason; phase = .recovering; if recoveringSince == nil { recoveringSince = now } }
    public mutating func recover(_ reason: DesktopFailureReason, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        waitForMedia(reason, now: now); recoveryCount += 1; generation = UUID()
    }
    public mutating func pause() { generation = UUID(); phase = .paused; reason = nil }
    public mutating func stop() { generation = UUID(); phase = .idle; reason = nil }
    public mutating func fail(_ reason: DesktopFailureReason) { generation = UUID(); phase = .needsAttention; self.reason = reason }
}

/// Counts travel across machines; monotonic timestamps never do. Observation
/// times are assigned by the receiver in its own clock domain.
public struct DesktopHealthSnapshot: Codable, Equatable {
    public var captureFrames: Int
    public var sentFrames: Int
    public var captureIdle: Bool
    public var failure: DesktopFailureReason?
    public init(captureFrames: Int = 0, sentFrames: Int = 0, captureIdle: Bool = false, failure: DesktopFailureReason? = nil) {
        self.captureFrames = captureFrames; self.sentFrames = sentFrames; self.captureIdle = captureIdle; self.failure = failure
    }
}

public enum DesktopExperienceMode: String, Codable, CaseIterable, Identifiable {
    case automatic, text, economy
    public var id: String { rawValue }
    public var title: String { switch self { case .automatic: return "自动"; case .text: return "文字清晰"; case .economy: return "省流量" } }
}

public struct DesktopExperiencePreferences: Codable, Equatable {
    public var mode: DesktopExperienceMode
    public var quality: Quality?
    public var frameRate: VideoFrameRate?
    public var compression: VideoCompression?
    public init(mode: DesktopExperienceMode = .automatic, quality: Quality? = nil, frameRate: VideoFrameRate? = nil, compression: VideoCompression? = nil) {
        self.mode = mode; self.quality = quality; self.frameRate = frameRate; self.compression = compression
    }
}

public struct DesktopExperiencePolicy {
    public struct Target: Equatable {
        public var quality: Quality
        public var frameRate: VideoFrameRate
        public var compression: VideoCompression
    }
    public static func target(hot: Bool) -> Target {
        Target(quality: .balanced, frameRate: .standard, compression: .automatic)
    }
    public static func fallback(_ current: VideoCompression, reason: DesktopFailureReason) -> VideoCompression {
        reason == .codec ? .compatible : current
    }
}

/// Direct UDP keeps both the requested resolution and frame rate. The bitrate
/// floor is the rate those two settings need, so a jitter spike cannot trade
/// them for a 240p picture. Relay and economy sessions keep their cap instead.
public struct DesktopDirectMediaPolicy: Equatable {
    public var holdResolution: Bool
    public var minBitrateBps: Int?
    public init(holdResolution: Bool, minBitrateBps: Int?) {
        self.holdResolution = holdResolution
        self.minBitrateBps = minBitrateBps
    }
    public static func current(relay: Bool, experience: DesktopExperienceMode, quality: Quality, frameRate: VideoFrameRate?) -> Self {
        let direct = !relay && experience != .economy
        return .init(holdResolution: direct || experience == .text, minBitrateBps: direct ? quality.directBitrateFloor(frameRate: frameRate) : nil)
    }
}

/// Holds the direct-path operating rate through brief Wi-Fi jitter. The rate
/// steps down only after sustained loss or a send queue that is already late,
/// then climbs back to the design rate once the path is clear.
public struct DesktopDirectRateHold: Equatable {
    public let design: Int
    public private(set) var floor: Int
    private var previousLost: Int?
    private var previousSent: Int?
    private var stressedSince: TimeInterval?
    private var clearSince: TimeInterval?
    private var lastStep = -Double.infinity
    public init(design: Int) {
        self.design = max(300_000, design)
        floor = 300_000
    }
    public mutating func observe(packetsLost: Int?, packetsSent: Int?, sendQueueMS: Double?, availableMbps: Double? = nil, now: TimeInterval) -> Int? {
        let ratio: Double?
        if let packetsSent, let packetsLost, let previousSent, let previousLost,
           packetsSent - previousSent >= 20, packetsLost >= previousLost {
            ratio = Double(packetsLost - previousLost) / Double(packetsSent - previousSent)
        } else {
            ratio = nil
        }
        previousLost = packetsLost
        previousSent = packetsSent
        let queued = (sendQueueMS ?? 0) >= 60
        let lossy = (ratio ?? 0) >= 0.08
        if lossy || queued {
            clearSince = nil
            if stressedSince == nil { stressedSince = now }
            let waited = now - (stressedSince ?? now)
            guard waited >= (queued && !lossy ? 2 : 3), now - lastStep >= 5, floor > 300_000 else { return nil }
            floor = max(300_000, floor * 3 / 4)
            lastStep = now
            stressedSince = now
            return floor
        }
        stressedSince = nil
        // Do not raise the forced minimum while the RTP pacer is already
        // carrying more than about two 60 Hz frame intervals of backlog.
        guard let ratio, ratio <= 0.01, let sendQueueMS, sendQueueMS < 30 else { clearSince = nil; return nil }
        if clearSince == nil { clearSince = now }
        guard floor < design, now - (clearSince ?? now) >= 8, now - lastStep >= 8 else { return nil }
        guard let availableMbps, availableMbps.isFinite, availableMbps > 0 else { return nil }
        let supported = Int(min(Double(design), availableMbps * 800_000))
        let next = min(supported, floor + max(500_000, (design - floor) / 2))
        guard next > floor else { return nil }
        floor = next
        lastStep = now
        return floor
    }
}

/// Explicit allowlist: no addresses, device IDs, error strings, or content.
public struct DesktopDiagnosticReport: Codable {
    public var version: String
    public var phase: String
    public var reason: DesktopFailureReason?
    public var recoveryCount: Int
    public var path: String
    public var roundTripMS: Double?
    public var encodeOrDecodeMS: Double?
    public var sendQueueMS: Double?
    public var firstFrameMS: Double?
    public var latestRecoveryMS: Double?
    public var captureToEncoderQueueMS: Double?
    public var deliveredFrameIntervalP95MS: Double?
    public init(version: String, state: DesktopConnectionState, stats: SessionStatistics) {
        self.version = version; phase = state.phase.rawValue; reason = state.reason; recoveryCount = state.recoveryCount
        path = stats.media?.transportMode?.rawValue ?? "unknown"
        func finite(_ x: Double?) -> Double? { x.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } }
        firstFrameMS = finite(state.firstFrameMS); latestRecoveryMS = finite(state.latestRecoveryMS)
        captureToEncoderQueueMS = finite(stats.media?.captureToEncoderQueueMS)
        roundTripMS = finite(stats.roundTripMS); encodeOrDecodeMS = finite(stats.media?.codecTimeMS)
        sendQueueMS = finite(stats.media?.sendQueueMS); deliveredFrameIntervalP95MS = finite(stats.media?.frameDelivery?.intervalP95MS)
    }
    public func json() throws -> Data { let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]; return try encoder.encode(self) }
}

public enum DesktopPreferencesStore {
    private static func key(_ host: String) -> String { "desktop.experience.v1." + host }
    public static func load(host: String, legacyPrefix: String, defaults: UserDefaults = .standard) -> DesktopExperiencePreferences {
        if let data = defaults.data(forKey: key(host)), let saved = try? JSONDecoder().decode(DesktopExperiencePreferences.self, from: data) { return saved }
        return .init(quality: defaults.string(forKey: legacyPrefix + ".quality").flatMap(Quality.init(rawValue:)),
                     frameRate: VideoFrameRate(rawValue: defaults.integer(forKey: legacyPrefix + ".frameRate")),
                     compression: defaults.string(forKey: legacyPrefix + ".compression").flatMap(VideoCompression.init(rawValue:)))
    }
    public static func save(_ value: DesktopExperiencePreferences, host: String, defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(value) { defaults.set(data, forKey: key(host)) }
    }
}
