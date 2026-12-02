import Foundation

public struct FrameDeliverySnapshot: Codable, Equatable {
    public var uniqueFrames: Int
    public var intervalP95MS: Double?
    public var maximumGapMS: Double?
}

/// Bounded window of decoder-delivery timestamps. These are not physical
/// presentation times, and a repeated RTP timestamp is not a new frame.
public struct FrameDeliveryTracker {
    private var previousStamp: UInt32?
    private var previousTime: Double?
    private var intervals: [Double] = []
    private var count = 0
    public init() {}
    public mutating func observe(timestamp: UInt32, at time: Double) {
        guard time.isFinite, timestamp != previousStamp else { return }
        if let previousTime {
            guard time > previousTime else { return }
            intervals.append((time - previousTime) * 1000)
            if intervals.count > 600 { intervals.removeFirst() }
        }
        previousStamp = timestamp; previousTime = time; count += 1
    }
    public var snapshot: FrameDeliverySnapshot {
        let ordered = intervals.sorted()
        return .init(uniqueFrames: count,
                     intervalP95MS: ordered.isEmpty ? nil : ordered[min(ordered.count - 1, Int(ceil(Double(ordered.count) * 0.95)) - 1)],
                     maximumGapMS: ordered.last)
    }
}

public extension InputPacket {
    /// Merge only adjacent events within one gesture. Buttons, keys, gesture
    /// boundaries and changed pointer locations always remain ordering fences.
    func coalescing(_ newer: InputPacket) -> InputPacket? {
        guard sessionID == newer.sessionID, surfaceID == newer.surfaceID, newer.sequence > sequence else { return nil }
        switch (event, newer.event) {
        case (.move, .move): return newer
        case let (.simulatorTouch(.moved, _, a), .simulatorTouch(.moved, _, b)) where (a == nil) == (b == nil): return newer
        case let (.scroll(x, y, phase, momentum, point), .scroll(nx, ny, nextPhase, nextMomentum, nextPoint)):
            guard phase == 2, nextPhase == phase, momentum == nextMomentum, point == nextPoint,
                  abs(x + nx) <= 4096, abs(y + ny) <= 4096 else { return nil }
            var result = newer
            result.event = .scroll(dx: x + nx, dy: y + ny, phase: phase, momentum: momentum, point: point)
            return result
        default: return nil
        }
    }
}

public struct TrafficCounter: Codable, Equatable {
    public var id: String
    public var sent: UInt64
    public var received: UInt64
    public init(id: String, sent: UInt64, received: UInt64) { self.id = id; self.sent = sent; self.received = received }
}

public struct SessionTraffic: Codable, Equatable {
    public var sent: UInt64 = 0
    public var received: UInt64 = 0
    public var uploadBytesPerSecond: Double = 0
    public var downloadBytesPerSecond: Double = 0
    public var total: UInt64 { sent &+ received }
    public init() {}
}

/// Counters belong to transport instances, not candidate pairs or SSRCs. BUNDLE
/// transports are counted once; RTP and SCTP must not be added a second time.
public struct SessionTrafficAccumulator {
    public private(set) var value = SessionTraffic()
    private var previous: [String: TrafficCounter] = [:]
    private var lastTime: TimeInterval?
    public init() {}
    public mutating func observe(_ counters: [TrafficCounter], at now: TimeInterval) {
        guard now.isFinite else { return }
        var sent: UInt64 = 0, received: UInt64 = 0
        var next: [String: TrafficCounter] = [:]
        for counter in counters where next[counter.id] == nil {
            let old = previous[counter.id]
            sent &+= old.map { counter.sent >= $0.sent ? counter.sent - $0.sent : counter.sent } ?? counter.sent
            received &+= old.map { counter.received >= $0.received ? counter.received - $0.received : counter.received } ?? counter.received
            next[counter.id] = counter
        }
        let elapsed = lastTime.map { now - $0 } ?? 0
        value.uploadBytesPerSecond = elapsed > 0 ? Double(sent) / elapsed : 0
        value.downloadBytesPerSecond = elapsed > 0 ? Double(received) / elapsed : 0
        value.sent &+= sent; value.received &+= received
        // Keep prior instances until the logical session ends: a late report
        // from an old PeerConnection must not charge its entire lifetime again.
        previous.merge(next, uniquingKeysWith: { _, new in new }); lastTime = now
    }
    public mutating func stop() { value.uploadBytesPerSecond = 0; value.downloadBytesPerSecond = 0 }
}

public struct NetworkQualitySnapshot: Equatable {
    public var bars: Int? = nil
    public var title = "评估中"
    public var roundTripMS: Double? = nil
    public var jitterMS: Double? = nil
    public var failureRate: Double? = nil
    public init() {}
}

public struct NetworkQualityEvaluator {
    private var samples: [Double?] = []
    private var current: Int?
    private var proposed: Int?
    private var consecutive = 0
    public init() {}
    public mutating func observe(roundTripMS: Double?, reachable: Bool = true) -> NetworkQualitySnapshot {
        var result = NetworkQualitySnapshot()
        guard reachable else { self = Self(); result.bars = 0; result.title = "离线"; return result }
        samples.append(roundTripMS.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil })
        if samples.count > 20 { samples.removeFirst() }
        guard samples.count >= 3 else { return result }
        guard !samples.suffix(3).allSatisfy({ $0 == nil }) else { result.title = "连接服务不可达"; current = nil; proposed = nil; consecutive = 0; return result }
        let values = samples.compactMap { $0 }
        guard !values.isEmpty else { return result }
        let rtt = values.sorted()[values.count / 2]
        let jitter = values.count > 1 ? zip(values.dropFirst(), values).map { abs($0 - $1) }.reduce(0, +) / Double(values.count - 1) : 0
        let loss = Double(samples.count - values.count) / Double(samples.count)
        let grade = rtt <= 80 && jitter <= 15 && loss == 0 ? 4 : rtt <= 150 && jitter <= 30 && loss <= 0.05 ? 3 : rtt <= 250 && jitter <= 60 && loss <= 0.15 ? 2 : 1
        if proposed == grade { consecutive += 1 } else { proposed = grade; consecutive = 1 }
        if current == nil || consecutive >= (grade < (current ?? grade) ? 2 : 3) { current = grade }
        result.bars = current; result.title = ["离线", "差", "一般", "良", "优"][current ?? 0]
        result.roundTripMS = rtt; result.jitterMS = jitter; result.failureRate = loss
        return result
    }
}

public struct AdaptiveVideoTarget: Equatable {
    public var maxPixelEdge: Int
    public var fps: Int
    public init(maxPixelEdge: Int, fps: Int) { self.maxPixelEdge = maxPixelEdge; self.fps = fps }
}

/// Capture resolution and frame rate stay at the requested desktop settings.
/// A bandwidth estimate, a short send queue, or one slow encode is not allowed
/// to drop either of them. Only sustained device heat lowers frame rate, and
/// it returns to the request after the device has cooled.
public struct DesktopVideoAdaptation {
    public private(set) var target: AdaptiveVideoTarget
    private let requested: AdaptiveVideoTarget
    private let mode: DesktopExperienceMode
    private var coolSince: TimeInterval?
    private var lastChange = -Double.infinity
    public init(maxPixelEdge: Int, fps: Int, mode: DesktopExperienceMode = .automatic) { self.mode = mode; requested = .init(maxPixelEdge: maxPixelEdge, fps: fps); target = requested }
    public mutating func observe(encodeMS: Double?, sendQueueMS: Double?, limitation: String?, now: TimeInterval, hot: Bool = false) -> AdaptiveVideoTarget? {
        _ = encodeMS; _ = sendQueueMS; _ = limitation; _ = mode
        if hot { coolSince = nil }
        else if coolSince == nil { coolSince = now }
        if hot, target.fps > 30 {
            target.fps = 30; lastChange = now; return target
        }
        guard !hot, target.fps < requested.fps, now - lastChange >= 15, now - (coolSince ?? now) >= 15 else { return nil }
        target = requested
        lastChange = now
        return target
    }
}
