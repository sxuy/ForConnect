import Foundation
import UniformTypeIdentifiers
import ForConnectCore
#if os(macOS)
import AppKit
typealias NativeClipboard = NSPasteboard
#else
import UIKit
typealias NativeClipboard = UIPasteboard
#endif

/// Native pasteboards contain URLs; the wire always contains file bytes.
@MainActor enum ClipboardBridge {
    static func read(from board: NativeClipboard = .general) async throws -> ClipboardContent? {
        #if os(macOS)
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { return try await readFiles(urls) }
        return board.string(forType: .string).map(ClipboardContent.text)
        #else
        let urls = (board.urls ?? []).filter(\.isFileURL)
        if !urls.isEmpty { return try await readFiles(urls) }
        let providers = board.itemProviders
        let attachments = providers.filter { $0.preferredPresentationStyle == .attachment || $0.suggestedName != nil || !$0.hasItemConformingToTypeIdentifier(UTType.text.identifier) }
        if !attachments.isEmpty {
            guard attachments.count <= 64 else { throw ConnectionFault.oversizedMessage }
            var files: [ClipboardFile] = [], bytes = 0
            for provider in attachments {
                guard let type = (provider.registeredTypeIdentifiers.contains(UTType.data.identifier) ? UTType.data.identifier : provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true && $0 != UTType.fileURL.identifier })) else {
                    throw ConnectionFault.unavailable("无法读取这个剪贴板文件，请使用“选择文件粘贴”。")
                }
                let remaining = ProtocolLimits.clipboardFileBytes - bytes
                var file: ClipboardFile
                do {
                    file = try await withCheckedThrowingContinuation { continuation in
                        provider.loadFileRepresentation(forTypeIdentifier: type) { url, error in
                            do {
                                guard let url else { throw error ?? ConnectionFault.unavailable("无法读取剪贴板文件。") }
                                // Provider URLs are valid only during this callback.
                                continuation.resume(returning: try readFile(url, remaining: remaining))
                            } catch { continuation.resume(throwing: error) }
                        }
                    }
                } catch {
                    // UIPasteboard may preserve only a data representation of a
                    // provider (notably arbitrary binary documents).
                    let data: Data = try await withCheckedThrowingContinuation { continuation in
                        provider.loadDataRepresentation(forTypeIdentifier: type) { data, error in
                            if let data, data.count <= remaining { continuation.resume(returning: data) }
                            else { continuation.resume(throwing: error ?? ConnectionFault.oversizedMessage) }
                        }
                    }
                    file = .init(name: "文件", data: data)
                }
                if let name = provider.suggestedName, !name.isEmpty { file.name = name }
                if URL(fileURLWithPath: file.name).pathExtension.isEmpty, let ext = UTType(type)?.preferredFilenameExtension { file.name += "." + ext }
                bytes += file.data.count; files.append(file)
            }
            let content = ClipboardContent.files(files); try content.validate(); return content
        }
        return board.string.map(ClipboardContent.text)
        #endif
    }
    static func readFiles(_ urls: [URL]) async throws -> ClipboardContent {
        try await Task.detached(priority: .userInitiated) {
            guard !urls.isEmpty, urls.count <= 64 else { throw ConnectionFault.oversizedMessage }
            var files: [ClipboardFile] = [], bytes = 0
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let file = try readFile(url, remaining: ProtocolLimits.clipboardFileBytes - bytes)
                bytes += file.data.count; files.append(file)
            }
            let content = ClipboardContent.files(files); try content.validate(); return content
        }.value
    }
    nonisolated private static func readFile(_ url: URL, remaining: Int) throws -> ClipboardFile {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, values.isRegularFile == true, values.isSymbolicLink != true else {
            throw ConnectionFault.unavailable("请选择普通文件；文件夹请先压缩为 ZIP。")
        }
        guard let size = values.fileSize, size <= remaining else { throw ConnectionFault.unavailable("文件总大小不能超过 32 MiB。") }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let data = try handle.read(upToCount: remaining + 1) ?? Data()
        guard data.count <= remaining else { throw ConnectionFault.oversizedMessage }
        return ClipboardFile(name: url.lastPathComponent, data: data)
    }
    static func pruneStagedFiles(in root: URL) {
        for url in (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])) ?? [] {
            if let created = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate, created < Date().addingTimeInterval(-86400) { try? FileManager.default.removeItem(at: url) }
        }
    }
    /// Returns staged files so iOS can export them through the Files picker too.
    @discardableResult static func install(_ content: ClipboardContent, on board: NativeClipboard = .general) throws -> [URL] {
        try content.validate()
        switch content {
        case .text(let text):
            #if os(macOS)
            board.prepareForNewContents(with: .currentHostOnly)
            guard board.setString(text, forType: .string) else { throw ConnectionFault.unavailable("无法写入剪贴板。") }
            #else
            board.setItems([[UTType.utf8PlainText.identifier: text]], options: [.localOnly: true])
            #endif
            return []
        case .files(let files):
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("ForConnectionClipboard", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            // Keep recent URLs valid for external apps that paste lazily.
            pruneStagedFiles(in: root)
            let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            do {
                let urls = try files.map { file in
                    let url = directory.appendingPathComponent(file.name)
                    try file.data.write(to: url, options: .atomic); return url
                }
                #if os(macOS)
                board.prepareForNewContents(with: .currentHostOnly)
                guard board.writeObjects(urls as [NSURL]) else { throw ConnectionFault.unavailable("无法写入文件剪贴板。") }
                #else
                let items: [[String: Any]] = zip(urls, files).map { url, file in
                    // Store bytes eagerly: UIKit can drop lazy file providers
                    // when serializing arbitrary binary types to a pasteboard.
                    var item: [String: Any] = [UTType.fileURL.identifier: url,
                                              UTType.data.identifier: file.data]
                    if let type = UTType(filenameExtension: url.pathExtension), type != .fileURL {
                        item[type.identifier] = file.data
                    }
                    return item
                }
                board.setItems(items, options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(86400)])
                #endif
                return urls
            } catch { try? FileManager.default.removeItem(at: directory); throw error }
        }
    }
}
