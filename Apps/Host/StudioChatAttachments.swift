import Foundation
import ForConnectCore

struct StudioChatAttachments {
    struct FileIdentity: Codable, Equatable {
        let volume: UInt64
        let inode: UInt64
        let size: Int64
        let modified: Date

        init(_ url: URL) throws {
            let info = try FileManager.default.attributesOfItem(atPath: url.path)
            guard info[.type] as? FileAttributeType == .typeRegular,
                  let volume = info[.systemNumber] as? NSNumber, let inode = info[.systemFileNumber] as? NSNumber,
                  let size = info[.size] as? NSNumber, let modified = info[.modificationDate] as? Date else {
                throw CocoaError(.fileReadUnknown)
            }
            self.volume = volume.uint64Value
            self.inode = inode.uint64Value
            self.size = size.int64Value
            self.modified = modified
        }
    }

    struct Entry: Codable {
        let room: UUID
        let project: String
        var thread: String?
        let files: [String]
        let metadata: ChatAttachmentMeta
        var caption: String?
        var identities: [FileIdentity]?
    }

    let downloads: URL
    let index: URL

    init(downloads: URL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("ForConnect", isDirectory: true),
         index: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("ForConnect/ChatAttachments", isDirectory: true)) {
        self.downloads = downloads
        self.index = index
    }

    func save(_ urls: [URL], names: [String], id: UUID, room: UUID, project: String, thread: String?, caption: String) throws -> ChatAttachmentMeta {
        let stored = urls.map(\.lastPathComponent)
        guard !urls.isEmpty, names.count == urls.count, stored.allSatisfy(ClipboardFileSink.validName),
              urls.allSatisfy({ $0.deletingLastPathComponent().standardizedFileURL.path == downloads.standardizedFileURL.path })
        else { throw CocoaError(.fileWriteInvalidFileName) }
        let identities = try urls.map(FileIdentity.init)
        let size = identities.reduce(Int64(0)) { $0 + $1.size }
        let ext = urls.map { $0.pathExtension.lowercased() }
        let kind = ext.allSatisfy(Self.images.contains) ? "photo" : ext.allSatisfy(Self.videos.contains) ? "video" : "file"
        let meta = ChatAttachmentMeta(kind: kind, names: names, totalBytes: size, transferID: id)
        try persist(.init(room: room, project: project, thread: thread, files: stored, metadata: meta, caption: caption, identities: identities), id: id)
        return meta
    }

    static let images: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic", "heif", "bmp", "tif", "tiff"]
    static let videos: Set<String> = ["mp4", "mov", "m4v", "webm"]

    func entry(_ id: UUID) -> Entry? {
        guard let bytes = try? Data(contentsOf: index.appendingPathComponent(id.uuidString)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: bytes)
    }

    func bind(_ id: UUID, room: UUID, thread: String) {
        guard var value = entry(id), value.room == room, value.thread != thread else { return }
        value.thread = thread
        try? persist(value, id: id)
    }

    func files(_ id: UUID, room: UUID, project: String, thread: String?) throws -> [URL] {
        guard let value = entry(id), value.project == project,
              value.room == room || (thread != nil && thread == value.thread) else { throw CocoaError(.fileNoSuchFile) }
        return try value.files.enumerated().map { offset, name in
            guard ClipboardFileSink.validName(name) else { throw CocoaError(.fileReadInvalidFileName) }
            let url = downloads.appendingPathComponent(name)
            let current = try FileIdentity(url)
            if let originals = value.identities {
                guard originals.indices.contains(offset), current == originals[offset] else { throw CocoaError(.fileNoSuchFile) }
            }
            return url
        }
    }

    private func persist(_ entry: Entry, id: UUID) throws {
        try FileManager.default.createDirectory(at: index, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(entry).write(to: index.appendingPathComponent(id.uuidString), options: .atomic)
    }
}
