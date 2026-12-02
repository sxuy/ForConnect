import Foundation

/// Local call history. Stores only host, project name, time, duration and an
/// outcome category — never transcripts, summaries or message text.
struct CallLogEntry: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case voice, video }
    enum Outcome: String, Codable { case completed, missed }
    var id: UUID
    var kind: Kind
    var hostID: String
    var hostName: String
    var project: String
    var started: Date
    var duration: TimeInterval
    var outcome: Outcome
}

@MainActor final class CallLogStore: ObservableObject {
    static let limit = 200
    @Published private(set) var entries: [CallLogEntry] = []
    private var pending: [UUID: CallLogEntry] = [:]
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "calls.log.v1") {
        self.defaults = defaults; self.key = key
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode([CallLogEntry].self, from: data) { entries = saved }
    }

    func begin(call: UUID, kind: CallLogEntry.Kind, hostID: String, hostName: String, project: String = "", at date: Date = Date()) {
        pending[call] = CallLogEntry(id: call, kind: kind, hostID: hostID, hostName: hostName, project: project, started: date, duration: 0, outcome: .missed)
    }

    func finish(call: UUID, connectedAt: Date?, at date: Date = Date()) {
        guard var entry = pending.removeValue(forKey: call) else { return }
        if let connectedAt { entry.outcome = .completed; entry.duration = max(0, date.timeIntervalSince(connectedAt)) }
        entries.insert(entry, at: 0)
        if entries.count > Self.limit { entries.removeLast(entries.count - Self.limit) }
        save()
    }

    func remove(_ ids: Set<UUID>) { entries.removeAll { ids.contains($0.id) }; save() }
    func clear() { entries.removeAll(); save() }
    func entries(for hostID: String) -> [CallLogEntry] { entries.filter { $0.hostID == hostID } }

    private func save() {
        if let data = try? JSONEncoder().encode(entries) { defaults.set(data, forKey: key) }
    }

    static func durationText(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60) : String(format: "%d:%02d", total / 60, total % 60)
    }
}
