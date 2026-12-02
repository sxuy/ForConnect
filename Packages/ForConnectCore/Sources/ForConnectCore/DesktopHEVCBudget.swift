import Foundation
import CoreGraphics

/// Content time is never rewritten when submitting a refinement of the same image.
public struct DesktopCaptureMetadata: Equatable {
    public var generation: UInt64
    public var contentTimeNS: Int64
    public var changedFraction: Double?
    public var refinement: Bool
    public init(generation: UInt64, contentTimeNS: Int64, changedFraction: Double?, refinement: Bool = false) {
        self.generation = generation; self.contentTimeNS = contentTimeNS
        self.changedFraction = changedFraction.flatMap { $0.isFinite && (0...1).contains($0) ? $0 : nil }; self.refinement = refinement
    }
}

public enum DesktopDirtyRegion {
    /// Exact union, clipped in the coordinate space of the supplied content bounds.
    public static func fraction(_ rects: [CGRect]?, bounds: CGRect) -> Double? {
        guard let rects, bounds.width > 0, bounds.height > 0,
              [bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy({ $0.isFinite }), rects.count <= 512 else { return nil }
        guard rects.allSatisfy({ [$0.origin.x, $0.origin.y, $0.width, $0.height].allSatisfy({ $0.isFinite }) && $0.width >= 0 && $0.height >= 0 }) else { return nil }
        let clipped = rects.map { $0.intersection(bounds) }.filter { !$0.isNull && !$0.isEmpty }
        let xs = Array(Set(clipped.flatMap { [$0.minX, $0.maxX] })).sorted()
        var area: CGFloat = 0
        for (a, b) in zip(xs, xs.dropFirst()) {
            let spans = clipped.filter { $0.minX < b && $0.maxX > a }.map { ($0.minY, $0.maxY) }.sorted { $0.0 < $1.0 }
            var end = -CGFloat.infinity, covered: CGFloat = 0
            for (low, high) in spans { covered += max(0, high - max(low, end)); end = max(end, high) }
            area += (b - a) * covered
        }
        return min(1, max(0, Double(area / (bounds.width * bounds.height))))
    }
}

/// Pure, bounded experiment. Missing/stale feedback never authorizes extra traffic.
public struct DesktopHEVCBudget {
    public let enabled: Bool
    public let reservoirSeconds: Double?
    public private(set) var generation: UInt64?
    public private(set) var completedRefinements = 0
    private var changedAt = 0.0
    private var startedAt: Double?
    private var lastSubmit = -Double.infinity
    private var attempts = 0
    private var exhausted = false
    private var known = false
    public init(enabled: Bool, reservoirSeconds: Double? = nil) {
        self.enabled = enabled
        self.reservoirSeconds = [0.1, 0.2].contains(reservoirSeconds ?? 0) ? reservoirSeconds : nil
    }
    public mutating func observe(_ metadata: DesktopCaptureMetadata, now: Double) {
        if generation != metadata.generation || (metadata.changedFraction ?? 0) > 0 || (!known && metadata.changedFraction != nil) {
            generation = metadata.generation; changedAt = now; startedAt = nil
            attempts = 0; completedRefinements = 0; exhausted = false; lastSubmit = -.infinity
        }
        known = metadata.changedFraction != nil
        if !known { exhausted = true }
    }
    public mutating func shouldRefine(now: Double, sendWaitMS: Double?, feedbackAge: Double,
                                      noNewLoss: Bool, encoderIdle: Bool, keyframePending: Bool) -> Bool {
        guard enabled, known, generation != nil, !exhausted else { return false }
        guard let wait = sendWaitMS, wait.isFinite, wait >= 0, feedbackAge >= 0, feedbackAge <= 2,
              noNewLoss, !keyframePending else { if startedAt != nil { exhausted = true }; return false }
        if wait >= 30 { exhausted = true; return false }
        guard encoderIdle, now - changedAt >= 0.25, now - lastSubmit >= 0.1 else { return false }
        if let start = startedAt {
            guard now - start < 1, attempts < 10 else { exhausted = true; return false }
        } else {
            guard wait < 20 else { return false }
            startedAt = now
        }
        attempts += 1; lastSubmit = now; return true
    }
    public mutating func completed(generation: UInt64) {
        if self.generation == generation { completedRefinements += 1 }
    }
    public func qp(base: Int, bitrateKbps: UInt32, first: Bool, key: Bool, refinement: Bool, keyBudget: Bool = true) -> Int {
        let ordinary = bitrateKbps >= 6000 ? min(base, 22) : bitrateKbps >= 2500 ? base : max(base, 34)
        if key && keyBudget {
            return first ? 48 : max(base, min(48, Int((40 - 10 * log2(Double(max(100, bitrateKbps)) / 5000)).rounded())))
        }
        return enabled && refinement ? min(ordinary, max(18, ordinary - 2 * (completedRefinements / 2))) : ordinary
    }
    public func reservoirBytes(bitrateKbps: UInt32) -> Double? {
        reservoirSeconds.map { Double(max(100, bitrateKbps)) * 125 * $0 }
    }
}

public struct DesktopEncoderSnapshot: Codable, Equatable {
    public var generation: Int
    public var frameBytesP50: Double?
    public var frameBytesP95: Double?
    public var frameBytesMax: Int?
    public var keyframeBytesMax: Int?
    public var keyframeCount: Int
    public var encodeMSP95: Double?
    public var encodeMSP99: Double?
    public var encodedFrames: Int
    public var distinctContentEncodedFrames: Int?
    public var skippedBeforeEncode: Int
    public var replacedBeforeEncode: Int
    public var refinementSubmissions: Int
    public var refinementEncodedFrames: Int
    public var propertyStatus: [String: Int]
}

/// Bounded one-second windows. Counts are per encoder generation; percentiles are window-local.
public struct DesktopEncoderMeter {
    private var generation = 0, encoded = 0, skipped = 0, replaced = 0, refinements = 0, refined = 0, keys = 0
    private var lastContent: UInt64?
    private var distinctContent: Int?
    private var sizes: [Int] = [], times: [Double] = [], keySizes: [Int] = []
    private var statuses: [String: Int] = [:]
    private var lastSnapshot = -Double.infinity
    private var cached: DesktopEncoderSnapshot?
    public init() {}
    public mutating func reset() { let next = generation + 1; self = Self(); generation = next }
    public mutating func skip() { skipped += 1 }
    public mutating func replace() { replaced += 1 }
    public mutating func submitRefinement() { refinements += 1 }
    public mutating func property(_ name: String, status: Int) { statuses[name] = status }
    public mutating func encoded(bytes: Int, milliseconds: Double, key: Bool, refinement: Bool, contentGeneration: UInt64? = nil) {
        if let contentGeneration, contentGeneration != lastContent {
            distinctContent = (distinctContent ?? 0) + 1; lastContent = contentGeneration
        }
        encoded += 1; if refinement { refined += 1 }; if key { keys += 1 }
        if sizes.count < 1024 { sizes.append(bytes); times.append(milliseconds); if key { keySizes.append(bytes) } }
    }
    public mutating func snapshot(now: Double) -> DesktopEncoderSnapshot {
        if now - lastSnapshot < 1, let cached { return cached }
        func percentile(_ values: [Double], _ p: Double) -> Double? {
            guard !values.isEmpty else { return nil }; let sorted = values.sorted()
            return sorted[max(0, Int(ceil(Double(sorted.count) * p)) - 1)]
        }
        let value = DesktopEncoderSnapshot(generation: generation, frameBytesP50: percentile(sizes.map(Double.init), 0.5),
            frameBytesP95: percentile(sizes.map(Double.init), 0.95), frameBytesMax: sizes.max(), keyframeBytesMax: keySizes.max(),
            keyframeCount: keys, encodeMSP95: percentile(times, 0.95), encodeMSP99: percentile(times, 0.99), encodedFrames: encoded, distinctContentEncodedFrames: distinctContent,
            skippedBeforeEncode: skipped, replacedBeforeEncode: replaced, refinementSubmissions: refinements,
            refinementEncodedFrames: refined, propertyStatus: statuses)
        sizes.removeAll(keepingCapacity: true); times.removeAll(keepingCapacity: true); keySizes.removeAll(keepingCapacity: true)
        cached = value; lastSnapshot = now; return value
    }
}

/// Injectable property transaction: unsupported rate windows are disabled for
/// this encoder generation. Failed rollback explicitly requires reconstruction.
public struct DesktopHEVCRateWindow {
    private let budget: DesktopHEVCBudget
    public private(set) var disabled = false
    public private(set) var requiresRebuild = false
    public init(seconds: Double?) { budget = DesktopHEVCBudget(enabled: false, reservoirSeconds: seconds) }
    public mutating func update(bitrateKbps: UInt32, apply: ([Double]) -> Int) -> [String: Int] {
        guard !disabled, let seconds = budget.reservoirSeconds, let bytes = budget.reservoirBytes(bitrateKbps: bitrateKbps) else { return [:] }
        let status = apply([bytes, seconds])
        if status == 0 { return ["reservoir": 0] }
        disabled = true
        let rollback = apply([])
        requiresRebuild = rollback != 0
        return ["reservoir": status, "reservoirReset": rollback]
    }
    public mutating func rebuiltWithoutLimit() { disabled = true; requiresRebuild = false }
}
