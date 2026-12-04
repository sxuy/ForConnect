import Foundation

/// The aggregate emitted by the turn owner also covers edits absent from recorded file-change items.
struct StudioTurnPatch: Codable, Sendable {
    let text: String
    let revision: Int

    private static func url(thread: String, turn: String) -> URL {
        let id = ChatLine.deterministicID(threadID: thread, turnID: turn, sequence: 0, role: "changes")
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ForConnect/TurnChanges", isDirectory: true)
            .appendingPathComponent(id.uuidString)
    }

    func save(thread: String, turn: String) throws {
        let url = Self.url(thread: thread, turn: turn)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func load(thread: String, turn: String) -> Self? {
        guard let data = try? Data(contentsOf: url(thread: thread, turn: turn)) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}
