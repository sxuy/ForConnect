import Foundation

/// Bounded state transitions for diagnosing intermittent failures. Only explicit
/// metadata fields are retained; frame counters and payloads never enter history.
public struct SessionJournal {
    public struct Entry: Codable, Equatable {
        public let time: Date
        public let state: [String: String]
    }
    public private(set) var entries: [Entry] = []
    private let limit: Int
    private static let fields: Set<String> = [
        "role", "status", "error", "mode", "path", "connection", "quality",
        "requestedFPS", "qualityStatus", "recovering", "signalRecovering",
        "captureStatus", "screen", "accessibility", "running"
    ]
    public init(limit: Int = 64) { self.limit = min(256, max(1, limit)) }
    @discardableResult public mutating func record(_ values: [String: String], at time: Date = Date()) -> Bool {
        let state = values.filter { Self.fields.contains($0.key) }.mapValues { String($0.prefix(256)) }
        guard !state.isEmpty, entries.last?.state != state else { return false }
        entries.append(Entry(time: time, state: state))
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        return true
    }
}
