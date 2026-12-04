import Foundation

struct ChatWorkspaceScope: Equatable {
    let host: String
    let project: String
    let room: UUID
}

struct ChatPacketFragment: Codable {
    let offset: Int
    let total: Int
    let bytes: Data
    static let chunkSize = 24 * 1024
    static let limit = 2 * 1024 * 1024
    static let kinds: Set<String> = [
        "gitResult", "modelConfigResult", "modelConfigChanged",
        "turnChanges", "syncCatalog", "traceUpdated",
        "threadSettingsChanged", "sideChatReply", "threadDelta"
    ]

    static func packets(for data: Data) -> [ChatPacket] {
        guard (1...limit).contains(data.count) else { return [] }
        let transfer = UUID()
        return stride(from: 0, to: data.count, by: chunkSize).map { offset in
            let bytes = data.subdata(in: offset..<min(data.count, offset + chunkSize))
            return ChatPacket(kind: "workspacePart", request: transfer, fragment: Self(offset: offset, total: data.count, bytes: bytes))
        }
    }
}

struct ChatPacketAssembler {
    private struct Partial {
        var bytes: Data
        let total: Int
        var updated: Date
    }
    private var partials: [UUID: Partial] = [:]

    mutating func accept(_ packet: ChatPacket) -> ChatPacket? {
        guard let part = packet.fragment else { return nil }
        let now = Date()
        partials = partials.filter { now.timeIntervalSince($0.value.updated) < 30 }
        var partial = partials.removeValue(forKey: packet.request) ?? Partial(bytes: Data(), total: part.total, updated: now)
        guard partials.count < 8, (1...ChatPacketFragment.limit).contains(part.total), part.total == partial.total,
              part.offset == partial.bytes.count, (1...ChatPacketFragment.chunkSize).contains(part.bytes.count),
              part.bytes.count <= part.total - part.offset else { return nil }
        partial.bytes.append(part.bytes)
        if partial.bytes.count == part.total {
            guard let decoded = try? JSONDecoder().decode(ChatPacket.self, from: partial.bytes),
                  ChatPacketFragment.kinds.contains(decoded.kind) else { return nil }
            return decoded
        }
        partial.updated = now
        partials[packet.request] = partial
        return nil
    }
}
