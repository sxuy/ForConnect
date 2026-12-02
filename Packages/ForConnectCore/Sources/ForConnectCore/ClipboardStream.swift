import Foundation

/// All frames for one direction use the same ordered, reliable channel.
public enum ClipboardStreamFrame: Codable {
    case start([String], downloads: Bool), file(String, UInt64), bytes(Data), checkpoint(Int), finish(Int), cancel
}

/// A private staging directory is published only after every advertised byte arrives.
public final class ClipboardFileSink {
    public static let chunkSize = 24 * 1024
    private let directory: URL
    private var urls: [URL] = []
    private var output: FileHandle?
    private var remaining: UInt64 = 0
    private let count: Int
    private var published = false

    public init(count: Int, root: URL) throws {
        guard (1...64).contains(count) else { throw ConnectionFault.invalidMessage }
        self.count = count
        directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }
    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
              name.utf8.count <= 255 && !name.contains("/") && !name.contains(":") &&
              !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
    }
    public func begin(name: String, size: UInt64) throws {
        guard remaining == 0, urls.count < count, Self.validName(name) else { throw ConnectionFault.invalidMessage }
        try output?.close()
        // Separate directories preserve duplicate Finder names without overwriting.
        let parent = directory.appendingPathComponent(String(urls.count))
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false)
        let url = parent.appendingPathComponent(name)
        try Data().write(to: url, options: .withoutOverwriting)
        output = try FileHandle(forWritingTo: url); remaining = size; urls.append(url)
    }
    public func append(_ data: Data) throws {
        guard let output, !data.isEmpty, data.count <= Self.chunkSize, UInt64(data.count) <= remaining else { throw ConnectionFault.invalidMessage }
        try output.write(contentsOf: data); remaining -= UInt64(data.count)
    }
    public func publish(keepingStaging: Bool = true, _ install: ([URL]) throws -> Void) throws {
        guard urls.count == count, remaining == 0, !published else { throw ConnectionFault.invalidMessage }
        try output?.close(); output = nil
        try install(urls); published = keepingStaging
    }
    deinit {
        try? output?.close()
        if !published { try? FileManager.default.removeItem(at: directory) }
    }
}
