#if os(macOS)
import AppKit
import Darwin
import ForConnectCore

/// Bounded binary PTY records. Commands and output never enter diagnostics.
private enum TerminalRecord {
    static let limit = 16_384
    static func make(_ kind: UInt8, _ payload: Data = Data()) -> Data {
        var size = UInt32(payload.count).bigEndian
        return Data([kind]) + withUnsafeBytes(of: &size) { Data($0) } + payload
    }
    static func valid(_ data: Data, kinds: [UInt8]) -> Bool {
        guard data.count >= 5, kinds.contains(data[0]) else { return false }
        let size = data[1..<5].reduce(0) { ($0 << 8) | Int($1) }
        return size <= limit && data.count == size + 5
    }
    static func read(_ file: FileHandle) -> Data? {
        func exact(_ n: Int) -> Data? {
            var value = Data()
            while value.count < n {
                guard let part = try? file.read(upToCount: n-value.count), !part.isEmpty else { return nil }
                value.append(part)
            }
            return value
        }
        guard let header = exact(5) else { return nil }
        let size = header[1..<5].reduce(0) { ($0 << 8) | Int($1) }
        guard size <= limit, let payload = exact(size) else { return nil }
        return header + payload
    }
}

@MainActor final class RemoteTerminal {
    static var helper: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/ForConnectTerminal") }
    static var available: Bool { FileManager.default.isExecutableFile(atPath: helper.path) }
    private var id: UUID?
    private var input: FileHandle?
    private var output: FileHandle?
    private var process: Process?
    private var listener: Int32 = -1
    private var directory: URL?
    private var send: ((UUID, Data) -> Void)?
    private let writes = DispatchQueue(label: "org.forconnect.app.terminal-write")

    func openClient(send: @escaping (UUID, Data) -> Void) throws {
        guard id == nil else { throw ConnectionFault.unavailable("已有远程终端窗口，请先关闭它。") }
        guard Self.available, let terminal = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") else {
            throw ConnectionFault.unavailable("当前安装缺少终端组件或系统终端。")
        }
        let token = UUID(); id = token; self.send = send
        do {
            let folder = URL(fileURLWithPath: "/tmp/fc-terminal-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            directory = folder
            let path = folder.appendingPathComponent("channel.sock").path
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { throw ConnectionFault.unavailable("无法创建本机终端通道。") }
            listener = fd
            var address = sockaddr_un(); address.sun_family = sa_family_t(AF_UNIX)
            let capacity = MemoryLayout.size(ofValue: address.sun_path)
            guard path.utf8.count < capacity else { throw ConnectionFault.invalidMessage }
            withUnsafeMutablePointer(to: &address.sun_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: capacity) { _ = strlcpy($0, path, capacity) }
            }
            let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) } }
            guard bound == 0, listen(fd, 1) == 0 else { throw ConnectionFault.unavailable("无法监听本机终端通道。") }
            func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let command = folder.appendingPathComponent("远程终端.command")
            try Data(("#!/bin/sh\nexec " + quote(Self.helper.path) + " --connect " + quote(path) + "\n").utf8).write(to: command)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: command.path)
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let peer = accept(fd, nil, nil)
                guard peer >= 0 else { return }
                var uid: uid_t = 0; var gid: gid_t = 0
                guard getpeereid(peer, &uid, &gid) == 0, uid == getuid() else { Darwin.close(peer); return }
                var one: Int32 = 1
                setsockopt(peer, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
                let file = FileHandle(fileDescriptor: peer, closeOnDealloc: true)
                Task { @MainActor in
                    guard let self, self.id == token else { try? file.close(); return }
                    self.input = file; self.output = file
                    if self.listener >= 0 { Darwin.close(self.listener); self.listener = -1 }
                    send(token, TerminalRecord.make(79)) // O: open PTY only after Terminal connects
                    self.read(file, token: token)
                }
            }
            NSWorkspace.shared.open([command], withApplicationAt: terminal, configuration: .init()) { [weak self] _, error in
                if error != nil { Task { @MainActor in self?.close() } }
            }
        } catch { close(); throw error }
    }

    func receiveHost(_ token: UUID, record: Data, allowed: Bool, send: @escaping (UUID, Data) -> Void) {
        guard TerminalRecord.valid(record, kinds: [79,73,82,65,67]) else { return }
        if record[0] == 79 {
            guard id == nil, allowed, Self.available, record.count == 5 else {
                send(token, TerminalRecord.make(88, Data("\r\n远程终端当前不可用。\r\n".utf8))); return
            }
            id = token; self.send = send
            let child = Process(), toChild = Pipe(), fromChild = Pipe()
            child.executableURL = Self.helper; child.arguments = ["--host"]
            child.standardInput = toChild; child.standardOutput = fromChild; child.standardError = FileHandle.nullDevice
            child.environment = ["PATH":"/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:/usr/local/bin", "LANG":"en_US.UTF-8"]
            process = child; input = toChild.fileHandleForWriting; output = fromChild.fileHandleForReading
            do { try child.run(); try? toChild.fileHandleForReading.close(); try? fromChild.fileHandleForWriting.close(); read(fromChild.fileHandleForReading, token: token) }
            catch { close() }
            return
        }
        guard id == token else { return }
        guard allowed, record[0] != 67 else { close(); return }
        write(record)
    }
    func receiveClient(_ token: UUID, record: Data) {
        guard token == id, TerminalRecord.valid(record, kinds: [68,75,88]) else { return }
        write(record)
        // Let Terminal consume X and close its socket before cleaning up.
    }
    private func write(_ data: Data) {
        guard let input else { return }
        writes.async { [weak self] in
            do { try input.write(contentsOf: data) }
            catch { Task { @MainActor in self?.close() } }
        }
    }
    private func read(_ file: FileHandle, token: UUID) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            while let record = TerminalRecord.read(file) {
                let delivered = DispatchSemaphore(value: 0)
                Task { @MainActor in
                    defer { delivered.signal() }
                    guard let self, self.id == token else { return }
                    self.send?(token, record)
                }
                delivered.wait()
            }
            Task { @MainActor in if self?.id == token { self?.close() } }
        }
    }
    func close() {
        guard let token = id else { return }
        id = nil
        send?(token, TerminalRecord.make(process == nil ? 67 : 88)); send = nil
        if listener >= 0 { shutdown(listener, SHUT_RDWR); Darwin.close(listener); listener = -1 }
        if let output { shutdown(output.fileDescriptor, SHUT_RDWR) }
        try? input?.close(); try? output?.close(); input = nil; output = nil
        if let process, process.isRunning { process.terminate() }; process = nil
        if let directory { try? FileManager.default.removeItem(at: directory) }; directory = nil
    }
}
#endif
