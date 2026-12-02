import Foundation

/// Per-host list metadata for the bot list. Only a topic name and a time are
/// kept on the device; message text stays on the Host.
struct ChatActivity: Codable, Equatable {
    var topic: String
    var date: Date

    private static func key(_ hostID: String) -> String { "chat.activity." + hostID }
    static func load(_ hostID: String) -> ChatActivity? {
        guard let data = UserDefaults.standard.data(forKey: key(hostID)) else { return nil }
        return try? JSONDecoder().decode(ChatActivity.self, from: data)
    }
    static func save(_ activity: ChatActivity, for hostID: String) {
        guard load(hostID) != activity, let data = try? JSONEncoder().encode(activity) else { return }
        UserDefaults.standard.set(data, forKey: key(hostID))
    }
    static func remove(_ hostID: String) { UserDefaults.standard.removeObject(forKey: key(hostID)) }

    static func timeText(_ date: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        if calendar.isDate(date, inSameDayAs: now) { return date.formatted(date: .omitted, time: .shortened) }
        if let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day, days < 7 {
            return date.formatted(.dateTime.weekday(.abbreviated))
        }
        return date.formatted(.dateTime.month(.defaultDigits).day())
    }
}

/// Actions that open root-level sheets or the desktop call.
struct ChatRoomActions {
    var video: (SavedHost) -> Void
    var sendFiles: () -> Void
    var receivedFiles: () -> Void
    var diagnostics: () -> Void
    var settings: () -> Void
    var scan: () -> Void
    var forget: (SavedHost) -> Void
}
