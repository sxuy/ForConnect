import AppKit
import ForConnectCore

struct MacStreamSnapshot: Equatable {
    var id: UUID
    var outgoing: Bool
    var names: [String]
    var bytes: Int64
    var total: Int64
    var finished: Bool
    var message: String?
}

/// Owned by one authenticated RTC session. A receipt bounds outstanding data to
/// one window even when the receiver's network or disk is much slower.
@MainActor final class MacClipboardStream {
    private weak var rtc: RTCSession?
    private var inbound: (UUID, ClipboardFileSink)?
    private var idle: Task<Void, Never>?
    private var outbound: UUID?
    private var receipt: (Int, Bool)?
    private var names: ArraySlice<String> = []
    private var toDownloads = false
    var acceptDownloads: ((UUID, [String]) -> Bool)?
    var downloaded: ((UUID, [URL]) -> Void)?
    var failed: ((UUID) -> Void)?
    private var expected = 0
    private var receiverBoardVersion = 0
    var progress: ((String) -> Void)?
    /// Clipboard-shaped inbound streams are the shortcut path. The Mac client
    /// turns this off and only accepts files it explicitly requested.
    var acceptClipboardFiles = true
    var onSnapshot: ((MacStreamSnapshot) -> Void)?
    private var inboundBytes: Int64 = 0
    private var inboundTotal: Int64 = 0
    private var inboundNames: [String] = []
    private var inboundReported: Int64 = -1
    private let board: NSPasteboard
    private let downloadFolder: URL?
    init(_ rtc: RTCSession, board: NSPasteboard = .general, downloads: URL? = nil) {
        self.rtc = rtc; self.board = board; self.downloadFolder = downloads
    }
    func close() {
        if let id = inbound?.0 { failed?(id) }; idle?.cancel(); inbound = nil; outbound = nil; rtc = nil
        inboundBytes = 0; inboundTotal = 0; inboundNames = []; inboundReported = -1
    }
    static var files: [URL] {
        NSPasteboard.general.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }
    func send(_ urls: [URL], downloadID: UUID? = nil) async throws {
        guard outbound == nil else { throw ConnectionFault.unavailable("上一次文件传输仍在进行。") }
        guard (1...64).contains(urls.count) else { throw ConnectionFault.unavailable("每次请选择 1 到 64 个文件。") }
        let id = downloadID ?? UUID()
        let names = urls.map(\.lastPathComponent)
        var total: Int64 = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else {
                throw ConnectionFault.unavailable("请选择普通文件；文件夹请先压缩。")
            }
            total += Int64(size)
        }
        outbound = id; receipt = nil
        defer { outbound = nil }
        var sent: Int64 = 0
        var reported: Int64 = -1
        func report(finished: Bool = false, message: String? = nil) {
            if !finished, message == nil, reported >= 0, sent != total, sent - reported < 256 * 1024 { return }
            reported = sent
            onSnapshot?(MacStreamSnapshot(id: id, outgoing: true, names: names, bytes: sent, total: total, finished: finished, message: message))
        }
        var serial = 0
        func transmit(_ frame: ClipboardStreamFrame) throws {
            guard outbound == id, let rtc else { throw CancellationError() }
            rtc.send(.fileStream(id, frame))
        }
        func confirm(final: Bool = false) async throws {
            serial += 1
            try transmit(final ? .finish(serial) : .checkpoint(serial))
            let clock = ContinuousClock(), deadline = clock.now + .seconds(60)
            while clock.now < deadline {
                guard outbound == id else { throw CancellationError() }
                if let (n, ok) = receipt {
                    guard ok else { throw ConnectionFault.unavailable("对端取消了传输，或无法写入文件。") }
                    if n == serial { return }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ConnectionFault.unavailable("文件传输未收到确认，请重新复制。")
        }
        do {
            report()
            try transmit(.start(names, downloads: downloadID != nil))
            for (index, url) in urls.enumerated() {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize else {
                    throw ConnectionFault.unavailable("请选择普通文件；文件夹请先压缩。")
                }
                let handle = try FileHandle(forReadingFrom: url)
                defer { try? handle.close() }
                try transmit(.file(url.lastPathComponent, UInt64(size)))
                var offset = 0, window = 0
                while let data = try handle.read(upToCount: ClipboardFileSink.chunkSize), !data.isEmpty {
                    guard data.count <= size - offset else { throw ConnectionFault.unavailable("传输期间源文件大小发生变化，请重新复制。") }
                    try transmit(.bytes(data)); offset += data.count; window += data.count
                    sent += Int64(data.count); report()
                    if window >= 384 * 1024 {
                        try await confirm(); window = 0
                        progress?("正在发送文件 \(index + 1)/\(urls.count) · \(ByteCountFormatter.string(fromByteCount: Int64(offset), countStyle: .file))")
                    }
                }
                guard offset == size else { throw ConnectionFault.unavailable("源文件不完整，请重新复制。") }
                try await confirm()
            }
            try await confirm(final: true)
            sent = total
            report(finished: true)
            progress?("文件已送达")
        } catch {
            report(message: error.localizedDescription)
            try? transmit(.cancel); throw error
        }
    }
    func acknowledge(_ id: UUID, _ n: Int, _ ok: Bool) {
        if id == outbound { receipt = (n, ok) }
    }
    func receive(_ id: UUID, _ frame: ClipboardStreamFrame) throws {
        func clear() {
            inbound = nil; idle?.cancel(); idle = nil
            inboundBytes = 0; inboundTotal = 0; inboundNames = []; inboundReported = -1
        }
        func note(finished: Bool = false, message: String? = nil, force: Bool = false) {
            if !force, !finished, message == nil, inboundReported >= 0, inboundBytes - inboundReported < 256 * 1024 { return }
            inboundReported = inboundBytes
            onSnapshot?(MacStreamSnapshot(id: id, outgoing: false, names: inboundNames, bytes: inboundBytes, total: inboundTotal, finished: finished, message: message))
        }
        do {
            if case .start(let manifest, let downloads) = frame {
                if !downloads, !acceptClipboardFiles {
                    rtc?.send(.fileReceipt(id, 0, false))
                    progress?("快捷键不会传输文件")
                    return
                }
                let count = manifest.count
                guard inbound == nil, (1...64).contains(count),
                      manifest.allSatisfy(ClipboardFileSink.validName),
                      !downloads || acceptDownloads?(id, manifest) == true else {
                    rtc?.send(.fileReceipt(id, 0, false)); return
                }
                names = manifest[...]; toDownloads = downloads
                clear(); expected = 1; receiverBoardVersion = board.changeCount
                inboundNames = manifest
                let root = downloads ? try (downloadFolder ?? Self.downloadsDirectory()).appendingPathComponent(".ForConnection-Incoming") :
                    FileManager.default.temporaryDirectory.appendingPathComponent("ForConnectionClipboard")
                // Completed URLs must survive long enough for Finder's later paste.
                ClipboardBridge.pruneStagedFiles(in: root)
                inbound = (id, try ClipboardFileSink(count: count, root: root))
                progress?("正在接收文件…")
                note(force: true)
            }
            guard let (active, sink) = inbound, active == id else { return }
            switch frame {
            case .start: break
            case .file(let name, let size):
                guard names.popFirst() == name else { throw ConnectionFault.invalidMessage }
                try sink.begin(name: name, size: size)
                inboundTotal += Int64(size)
                note(force: true)
            case .bytes(let data):
                try sink.append(data)
                inboundBytes += Int64(data.count)
                note()
            case .checkpoint(let n), .finish(let n):
                guard n == expected else { throw ConnectionFault.invalidMessage }; expected += 1
                if case .finish = frame {
                    try sink.publish(keepingStaging: !toDownloads) { urls in
                        if toDownloads {
                            let saved = try Self.saveDownloads(urls, directory: downloadFolder); downloaded?(id, saved)
                            return
                        }
                        guard board.changeCount == receiverBoardVersion else { throw ConnectionFault.unavailable("传输期间剪贴板已更改，请重新复制。") }
                        board.prepareForNewContents(with: .currentHostOnly)
                        guard board.writeObjects(urls as [NSURL]) else { throw ConnectionFault.unavailable("无法写入文件剪贴板。") }
                    }
                    note(finished: true)
                    clear(); progress?(toDownloads ? "文件已保存到下载" : "文件已就绪，可以粘贴")
                }
                rtc?.send(.fileReceipt(id, n, true))
            case .cancel: failed?(id); note(message: "文件传输已取消"); clear(); progress?("文件传输已取消"); return
            }
            if inbound != nil {
                if case .bytes = frame { return }
                idle?.cancel()
                idle = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(120)) } catch { return }
                    guard let self, self.inbound?.0 == id else { return }
                    self.failed?(id)
                    self.onSnapshot?(MacStreamSnapshot(id: id, outgoing: false, names: self.inboundNames, bytes: self.inboundBytes, total: self.inboundTotal, finished: false, message: "文件传输中断，请重新复制"))
                    self.inbound = nil; self.rtc?.send(.fileReceipt(id, 0, false))
                    self.progress?("文件传输中断，请重新复制")
                }
            }
        } catch {
            failed?(id)
            note(message: error.localizedDescription)
            clear(); rtc?.send(.fileReceipt(id, 0, false)); throw error
        }
    }

    private static func downloadsDirectory() throws -> URL {
        try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
    }
    static func saveDownloads(_ urls: [URL], directory: URL? = nil) throws -> [URL] {
        let fm = FileManager.default, folder = try directory ?? downloadsDirectory()
        var saved: [URL] = []
        do {
            for url in urls {
                var dest = folder.appendingPathComponent(url.lastPathComponent), n = 1
                while true {
                    do { try fm.moveItem(at: url, to: dest); break }
                    catch let error as CocoaError where error.code == .fileWriteFileExists {
                        n += 1
                        let base = url.deletingPathExtension().lastPathComponent
                        let ext = url.pathExtension
                        dest = folder.appendingPathComponent(base + " (\(n))" + (ext.isEmpty ? "" : "." + ext))
                    }
                }
                saved.append(dest)
            }
            return saved
        } catch { for url in saved { try? fm.removeItem(at: url) }; throw error }
    }
}
