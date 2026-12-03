import Foundation
import CryptoKit
import WebRTC
import ForConnectCore
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum FileTransferPurposeWire: Codable, Equatable {
    case downloads
    case clipboard
    case chat(requestID: UUID, roomID: UUID, project: String?, thread: String?, caption: String?)
}

struct FileTransferRecord: Identifiable, Equatable {
    enum Direction: String, Equatable { case upload, download }
    enum Phase: Equatable {
        case connecting
        case transferring
        case completed([URL])
        case failed(String)
    }
    var id: UUID
    var direction: Direction
    var names: [String]
    var bytes: Int64
    var total: Int64
    var phase: Phase
    var remoteSavedPaths: [String] = []
    var updatedAt = Date()

    var isActive: Bool {
        switch phase {
        case .connecting, .transferring: return true
        case .completed, .failed: return false
        }
    }
    var progressFraction: Double {
        guard total > 0 else { return phase == .connecting ? 0 : 1 }
        return min(1, max(0, Double(bytes) / Double(total)))
    }
}

struct FileTransferSignal: Codable, Equatable {
    var connectionID: UUID
    var kind: String
    var sdp: String?
    var candidateSDP: String?
    var candidateMid: String?
    var candidateIndex: Int32?
}

struct ChatAttachmentReference: Codable, Equatable {
    let room: UUID
    let message: UUID
}

enum FileChannelControl: Codable, Equatable {
    case start(id: UUID, names: [String], total: Int64, purpose: FileTransferPurposeWire)
    case file(id: UUID, name: String, size: UInt64)
    case checkpoint(id: UUID, serial: Int)
    case finish(id: UUID, serial: Int)
    case receipt(id: UUID, serial: Int, ok: Bool, savedPaths: [String]?, error: String?)
    case cancel(id: UUID, reason: String?)
    case pullSelection(id: UUID)
    case pullChatAttachment(id: UUID, reference: ChatAttachmentReference)
}

enum FileChannelFrame: Equatable {
    case control(FileChannelControl)
    case chunk(id: UUID, data: Data)
}

enum FileChannelWire {
    static let channelLabel = "fc-files-v1"
    static let chunkSize = ClipboardFileSink.chunkSize
    static let windowBytes = 384 * 1024
    static let maxBufferedBytes: UInt64 = 512 * 1024

    static func encode(_ frame: FileChannelFrame) throws -> Data {
        switch frame {
        case .control(let control):
            var out = Data([0x01])
            out.append(try JSONEncoder().encode(control))
            return out
        case .chunk(let id, let payload):
            var out = Data(capacity: 17 + payload.count)
            out.append(0x02)
            withUnsafeBytes(of: id.uuid) { out.append(contentsOf: $0) }
            out.append(payload)
            return out
        }
    }

    static func decode(_ raw: Data) throws -> FileChannelFrame {
        guard let tag = raw.first else { throw ConnectionFault.invalidMessage }
        switch tag {
        case 0x01:
            let control = try JSONDecoder().decode(FileChannelControl.self, from: Data(raw.dropFirst()))
            return .control(control)
        case 0x02:
            guard raw.count >= 17 else { throw ConnectionFault.invalidMessage }
            var uuidBytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            _ = withUnsafeMutableBytes(of: &uuidBytes) { dest in
                raw[raw.startIndex.advanced(by: 1)..<raw.startIndex.advanced(by: 17)].copyBytes(to: dest)
            }
            return .chunk(id: UUID(uuid: uuidBytes), data: Data(raw.dropFirst(17)))
        default:
            throw ConnectionFault.invalidMessage
        }
    }

    static func saveUniqueFiles(_ stagedURLs: [URL], in folder: URL, copying: Bool = false) throws -> [URL] {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var saved: [URL] = []
        do {
            for source in stagedURLs {
                var dest = folder.appendingPathComponent(source.lastPathComponent)
                var suffix = 1
                while fm.fileExists(atPath: dest.path) {
                    suffix += 1
                    let stem = source.deletingPathExtension().lastPathComponent
                    let ext = source.pathExtension
                    let candidate = stem + " (\(suffix))" + (ext.isEmpty ? "" : "." + ext)
                    dest = folder.appendingPathComponent(candidate)
                }
                if copying { try fm.copyItem(at: source, to: dest) }
                else { try fm.moveItem(at: source, to: dest) }
                saved.append(dest)
            }
            return saved
        } catch {
            for item in saved { try? fm.removeItem(at: item) }
            throw error
        }
    }
}

@MainActor private final class FileChannelWaiters {
    private var pending: [UUID: CheckedContinuation<Void, Error>] = [:]

    func wait(seconds: Double, timeoutMessage: String) async throws {
        let id = UUID()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(seconds)) } catch { return }
            pending.removeValue(forKey: id)?.resume(throwing: ConnectionFault.unavailable(timeoutMessage))
        }
        defer { deadline.cancel() }
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { pending[id] = $0 }
        } onCancel: {
            Task { @MainActor in self.pending.removeValue(forKey: id)?.resume(throwing: CancellationError()) }
        }
    }

    func finish(_ result: Result<Void, Error>) {
        let replies = pending
        pending.removeAll()
        for reply in replies.values { reply.resume(with: result) }
    }
}

@MainActor final class FileTransferEngine: NSObject, @preconcurrency RTCPeerConnectionDelegate, @preconcurrency RTCDataChannelDelegate {
    private static let sharedFactory: RTCPeerConnectionFactory = {
        RTCInitializeSSL()
        return RTCPeerConnectionFactory()
    }()

    let connectionID: UUID
    private let isInitiator: Bool
    private var peer: RTCPeerConnection?
    private var channel: RTCDataChannel?
    private var pendingCandidates: [RTCIceCandidate] = []
    private let openWaiters = FileChannelWaiters()
    private var closed = false

    private struct InboundContext {
        var sink: ClipboardFileSink
        var names: [String]
        var total: Int64
        var received: Int64
        var expectedSerial: Int
        var purpose: FileTransferPurposeWire
    }
    private var inbound: [UUID: InboundContext] = [:]
    private var receipts: [UUID: (serial: Int, ok: Bool, savedPaths: [String]?, error: String?)] = [:]
    private var cancelledTransfers: Set<UUID> = []

    var onSignal: ((FileTransferSignal) -> Void)?
    var onRecord: ((FileTransferRecord) -> Void)?
    var onActivity: (() -> Void)?
    var onDisconnected: (() -> Void)?
    var onInstallInbound: ((_ id: UUID, _ staged: [URL], _ purpose: FileTransferPurposeWire) throws -> [URL])?
    var onPullSelection: ((_ id: UUID) -> Void)?
    var onPullAttachment: ((UUID, ChatAttachmentReference) -> Void)?

    var isReady: Bool { !closed && channel?.readyState == .open }
    var hasActiveTransfers: Bool { !inbound.isEmpty || activeOutboundCount > 0 }
    private var activeOutboundCount = 0

    init(connectionID: UUID = UUID(), initiator: Bool, iceServers: [RelayICE]) {
        self.connectionID = connectionID
        self.isInitiator = initiator
        super.init()

        let prepared = Self.prepareICE(iceServers)
        let config = RTCConfiguration()
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.tcpCandidatePolicy = .disabled
            config.iceTransportPolicy = .all
        config.candidateNetworkPolicy = .all
        config.continualGatheringPolicy = .gatherContinually
        config.iceServers = prepared.map {
            RTCIceServer(urlStrings: $0.urls, username: $0.username, credential: $0.credential, tlsCertPolicy: .secure, hostname: $0.tlsHostname)
        }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let pc = Self.sharedFactory.peerConnection(with: config, constraints: constraints, delegate: self)
        self.peer = pc

        if initiator, let pc {
            let dcConfig = RTCDataChannelConfiguration()
            dcConfig.isOrdered = true
            if let dc = pc.dataChannel(forLabel: FileChannelWire.channelLabel, configuration: dcConfig) {
                dc.delegate = self
                self.channel = dc
            }
        }
    }

    private static func prepareICE(_ raw: [RelayICE]) -> [RelayICE] {
        DesktopTransportMode.direct.iceServers(from: raw)
    }

    func startOffer() {
        guard isInitiator, let peer, !closed else { return }
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        peer.offer(for: constraints) { [weak self] sdp, error in
            Task { @MainActor [weak self] in
                guard let self, !self.closed, let peer = self.peer else { return }
                guard let sdp, error == nil else {
                    self.failWaiters(ConnectionFault.unavailable("无法建立文件传输连接。"))
                    return
                }
                peer.setLocalDescription(sdp) { setErr in
                    Task { @MainActor [weak self] in
                        guard let self, !self.closed else { return }
                        if setErr != nil {
                            self.failWaiters(ConnectionFault.unavailable("无法协商文件传输通道。"))
                            return
                        }
                        self.onSignal?(FileTransferSignal(connectionID: self.connectionID, kind: "offer", sdp: sdp.sdp))
                    }
                }
            }
        }
    }

    func receiveSignal(_ signal: FileTransferSignal) {
        guard !closed, signal.connectionID == connectionID, let peer else { return }
        onActivity?()
        switch signal.kind {
        case "offer":
            guard !isInitiator, let sdpText = signal.sdp, sdpText.utf8.count < 64_000 else { return }
            let remote = RTCSessionDescription(type: .offer, sdp: DesktopUDPPolicy.filteringSDP(sdpText))
            peer.setRemoteDescription(remote) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, !self.closed, error == nil, let peer = self.peer else { return }
                    self.flushPendingCandidates()
                    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
                    peer.answer(for: constraints) { answer, ansErr in
                        Task { @MainActor [weak self] in
                            guard let self, !self.closed, let answer, ansErr == nil, let peer = self.peer else { return }
                            peer.setLocalDescription(answer) { setErr in
                                Task { @MainActor [weak self] in
                                    guard let self, !self.closed, setErr == nil else { return }
                                    self.onSignal?(FileTransferSignal(connectionID: self.connectionID, kind: "answer", sdp: answer.sdp))
                                }
                            }
                        }
                    }
                }
            }
        case "answer":
            guard isInitiator, let sdpText = signal.sdp, sdpText.utf8.count < 64_000 else { return }
            let remote = RTCSessionDescription(type: .answer, sdp: DesktopUDPPolicy.filteringSDP(sdpText))
            peer.setRemoteDescription(remote) { [weak self] error in
                Task { @MainActor [weak self] in
                    guard let self, !self.closed else { return }
                    if error != nil {
                        self.failWaiters(ConnectionFault.unavailable("远端拒绝文件通道应答。"))
                        return
                    }
                    self.flushPendingCandidates()
                }
            }
        case "candidate":
            guard let sdp = signal.candidateSDP, sdp.utf8.count < 8192, DesktopUDPPolicy.allowsCandidate(sdp) else { return }
            let candidate = RTCIceCandidate(sdp: sdp, sdpMLineIndex: signal.candidateIndex ?? 0, sdpMid: signal.candidateMid)
            if peer.remoteDescription == nil {
                if pendingCandidates.count < 128 { pendingCandidates.append(candidate) }
            } else {
                peer.add(candidate) { _ in }
            }
        case "close":
            close()
        default:
            break
        }
    }

    private func flushPendingCandidates() {
        guard let peer else { return }
        let queued = pendingCandidates
        pendingCandidates.removeAll()
        for candidate in queued {
            peer.add(candidate) { _ in }
        }
    }

    func waitUntilOpen(timeoutSeconds: Double = 20) async throws {
        if isReady { return }
        guard !closed else { throw ConnectionFault.unavailable("文件通道已关闭。") }
        try await openWaiters.wait(seconds: timeoutSeconds, timeoutMessage: "建立独立文件传输通道超时，请确认主机在线。")
    }

    func cancelTransfer(_ id: UUID) {
        cancelledTransfers.insert(id)
        if inbound.removeValue(forKey: id) != nil {
            _ = try? sendFrame(.control(.receipt(id: id, serial: 0, ok: false, savedPaths: nil, error: "已取消")))
        } else {
            _ = try? sendFrame(.control(.cancel(id: id, reason: "已取消")))
        }
    }

    func requestRemoteSelection(_ id: UUID, attachment: ChatAttachmentReference? = nil) throws {
        onActivity?()
        try sendFrame(.control(attachment.map { .pullChatAttachment(id: id, reference: $0) } ?? .pullSelection(id: id)))
    }

    @discardableResult
    func sendFiles(_ urls: [URL], transferID: UUID = UUID(), purpose: FileTransferPurposeWire) async throws -> [String] {
        guard !urls.isEmpty else { return [] }
        guard urls.count <= 64 else { throw ConnectionFault.unavailable("单次最多传输 64 个文件。") }
        try await waitUntilOpen()

        var totalBytes: Int64 = 0
        var fileEntries: [(url: URL, name: String, size: Int)] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                throw ConnectionFault.unavailable("请选择普通文件；文件夹请先压缩后再发送。")
            }
            let safeName = ClipboardFileSink.validName(url.lastPathComponent) ? url.lastPathComponent : "file-\(fileEntries.count + 1)"
            totalBytes += Int64(size)
            fileEntries.append((url, safeName, size))
        }

        let names = fileEntries.map(\.name)
        activeOutboundCount += 1
        cancelledTransfers.remove(transferID)
        receipts.removeValue(forKey: transferID)
        defer {
            activeOutboundCount = max(0, activeOutboundCount - 1)
            receipts.removeValue(forKey: transferID)
        }

        var sentBytes: Int64 = 0
        var lastReported: Int64 = -1
        func emitProgress(phase: FileTransferRecord.Phase, remotePaths: [String] = [], force: Bool = false) {
            if !force, case .transferring = phase, lastReported >= 0, sentBytes - lastReported < 128 * 1024, sentBytes < totalBytes {
                return
            }
            lastReported = sentBytes
            onRecord?(FileTransferRecord(
                id: transferID,
                direction: .upload,
                names: names,
                bytes: sentBytes,
                total: totalBytes,
                phase: phase,
                remoteSavedPaths: remotePaths,
                updatedAt: Date()
            ))
        }

        var serial = 0
        func awaitReceipt(final: Bool) async throws -> [String] {
            serial += 1
            try sendFrame(.control(final ? .finish(id: transferID, serial: serial) : .checkpoint(id: transferID, serial: serial)))
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline {
                if closed || cancelledTransfers.contains(transferID) { throw CancellationError() }
                if let r = receipts[transferID] {
                    guard r.ok else {
                        throw ConnectionFault.unavailable(r.error ?? "对端无法保存文件。")
                    }
                    if r.serial == serial {
                        return r.savedPaths ?? []
                    }
                }
                try await Task.sleep(for: .milliseconds(10))
            }
            throw ConnectionFault.unavailable("等待对端确认文件写入超时。")
        }

        do {
            emitProgress(phase: .transferring, force: true)
            try sendFrame(.control(.start(id: transferID, names: names, total: totalBytes, purpose: purpose)))
            for entry in fileEntries {
                if cancelledTransfers.contains(transferID) { throw CancellationError() }
                let scoped = entry.url.startAccessingSecurityScopedResource()
                defer { if scoped { entry.url.stopAccessingSecurityScopedResource() } }
                let handle = try FileHandle(forReadingFrom: entry.url)
                defer { try? handle.close() }
                try sendFrame(.control(.file(id: transferID, name: entry.name, size: UInt64(entry.size))))
                var offset = 0
                var window = 0
                while let chunk = try handle.read(upToCount: FileChannelWire.chunkSize), !chunk.isEmpty {
                    if cancelledTransfers.contains(transferID) || closed { throw CancellationError() }
                    guard chunk.count <= entry.size - offset else {
                        throw ConnectionFault.unavailable("发送过程中文件发生变化，请重试。")
                    }
                    while let dc = channel, dc.readyState == .open, dc.bufferedAmount > FileChannelWire.maxBufferedBytes {
                        try await Task.sleep(for: .milliseconds(8))
                        if cancelledTransfers.contains(transferID) || closed { throw CancellationError() }
                    }
                    try sendFrame(.chunk(id: transferID, data: chunk))
                    offset += chunk.count
                    window += chunk.count
                    sentBytes += Int64(chunk.count)
                    onActivity?()
                    emitProgress(phase: .transferring)
                    if window >= FileChannelWire.windowBytes {
                        _ = try await awaitReceipt(final: false)
                        window = 0
                    }
                }
                guard offset == entry.size else {
                    throw ConnectionFault.unavailable("文件读取不完整，请重试。")
                }
                _ = try await awaitReceipt(final: false)
            }
            let remotePaths = try await awaitReceipt(final: true)
            sentBytes = totalBytes
            emitProgress(phase: .completed(urls), remotePaths: remotePaths, force: true)
            return remotePaths
        } catch {
            let msg = (error is CancellationError) ? "已取消" : error.localizedDescription
            emitProgress(phase: .failed(msg), force: true)
            _ = try? sendFrame(.control(.cancel(id: transferID, reason: msg)))
            throw error
        }
    }

    func sendCancel(_ id: UUID, reason: String) {
        _ = try? sendFrame(.control(.cancel(id: id, reason: reason)))
    }

    private func sendFrame(_ frame: FileChannelFrame) throws {
        guard !closed, let channel, channel.readyState == .open else {
            throw ConnectionFault.unavailable("独立文件通道尚未就绪。")
        }
        let bytes = try FileChannelWire.encode(frame)
        guard channel.sendData(RTCDataBuffer(data: bytes, isBinary: true)) else {
            throw ConnectionFault.unavailable("文件数据发送缓冲已满，请重试。")
        }
    }

    private func handleIncomingData(_ raw: Data) {
        onActivity?()
        guard let frame = try? FileChannelWire.decode(raw) else { return }
        switch frame {
        case .control(let control):
            handleControl(control)
        case .chunk(let id, let bytes):
            guard var ctx = inbound[id] else { return }
            do {
                try ctx.sink.append(bytes)
                ctx.received += Int64(bytes.count)
                inbound[id] = ctx
                if ctx.received == ctx.total || ctx.received % (128 * 1024) < Int64(FileChannelWire.chunkSize) {
                    onRecord?(FileTransferRecord(
                        id: id,
                        direction: .download,
                        names: ctx.names,
                        bytes: ctx.received,
                        total: ctx.total,
                        phase: .transferring,
                        updatedAt: Date()
                    ))
                }
            } catch {
                inbound.removeValue(forKey: id)
                _ = try? sendFrame(.control(.receipt(id: id, serial: 0, ok: false, savedPaths: nil, error: error.localizedDescription)))
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ctx.names, bytes: ctx.received, total: ctx.total, phase: .failed(error.localizedDescription)))
            }
        }
    }

    private func handleControl(_ control: FileChannelControl) {
        switch control {
        case .start(let id, let names, let total, let purpose):
            do {
                let stagingRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ForConnectFileStaging", isDirectory: true)
                try FileManager.default.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
                let sink = try ClipboardFileSink(count: names.count, root: stagingRoot)
                inbound[id] = InboundContext(sink: sink, names: names, total: total, received: 0, expectedSerial: 1, purpose: purpose)
                onRecord?(FileTransferRecord(id: id, direction: .download, names: names, bytes: 0, total: total, phase: .transferring))
            } catch {
                _ = try? sendFrame(.control(.receipt(id: id, serial: 0, ok: false, savedPaths: nil, error: error.localizedDescription)))
            }
        case .file(let id, let name, let size):
            guard let ctx = inbound[id] else { return }
            do {
                try ctx.sink.begin(name: name, size: size)
            } catch {
                inbound.removeValue(forKey: id)
                _ = try? sendFrame(.control(.receipt(id: id, serial: 0, ok: false, savedPaths: nil, error: error.localizedDescription)))
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ctx.names, bytes: ctx.received, total: ctx.total, phase: .failed(error.localizedDescription)))
            }
        case .checkpoint(let id, let serial):
            guard var ctx = inbound[id] else { return }
            guard serial == ctx.expectedSerial else {
                inbound.removeValue(forKey: id)
                _ = try? sendFrame(.control(.receipt(id: id, serial: serial, ok: false, savedPaths: nil, error: "分块序号不匹配")))
                return
            }
            ctx.expectedSerial += 1
            inbound[id] = ctx
            _ = try? sendFrame(.control(.receipt(id: id, serial: serial, ok: true, savedPaths: nil, error: nil)))
        case .finish(let id, let serial):
            guard let ctx = inbound.removeValue(forKey: id) else { return }
            do {
                guard serial == ctx.expectedSerial else { throw ConnectionFault.invalidMessage }
                var finalURLs: [URL] = []
                try ctx.sink.publish(keepingStaging: false) { staged in
                    if let installer = onInstallInbound {
                        finalURLs = try installer(id, staged, ctx.purpose)
                    }
                }
                let paths = finalURLs.map(\.path)
                _ = try? sendFrame(.control(.receipt(id: id, serial: serial, ok: true, savedPaths: paths, error: nil)))
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ctx.names, bytes: ctx.total, total: ctx.total, phase: .completed(finalURLs), remoteSavedPaths: paths))
            } catch {
                _ = try? sendFrame(.control(.receipt(id: id, serial: serial, ok: false, savedPaths: nil, error: error.localizedDescription)))
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ctx.names, bytes: ctx.received, total: ctx.total, phase: .failed(error.localizedDescription)))
            }
        case .receipt(let id, let serial, let ok, let savedPaths, let error):
            receipts[id] = (serial, ok, savedPaths, error)
        case .cancel(let id, let reason):
            cancelledTransfers.insert(id)
            if let ctx = inbound.removeValue(forKey: id) {
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ctx.names, bytes: ctx.received, total: ctx.total, phase: .failed(reason ?? "对端已取消")))
            } else {
                onRecord?(FileTransferRecord(id: id, direction: .download, names: ["远端文件"], bytes: 0, total: 0, phase: .failed(reason ?? "远端未能发送文件")))
            }
        case .pullSelection(let id):
            onPullSelection?(id)
        case .pullChatAttachment(let id, let reference):
            onPullAttachment?(id, reference)
        }
    }

    private func resumeWaitersIfOpen() {
        if isReady { openWaiters.finish(.success(())) }
    }

    private func failWaiters(_ error: Error) {
        openWaiters.finish(.failure(error))
    }

    func close() {
        guard !closed else { return }
        closed = true
        inbound.removeAll()
        channel?.delegate = nil
        channel?.close()
        channel = nil
        peer?.delegate = nil
        peer?.close()
        peer = nil
        failWaiters(ConnectionFault.unavailable("文件通道已断开。"))
    }

    // MARK: RTCPeerConnectionDelegate & RTCDataChannelDelegate

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {
        guard DesktopUDPPolicy.allowsCandidate(candidate.sdp) else { return }
        let sdp = candidate.sdp
        let mid = candidate.sdpMid
        let index = candidate.sdpMLineIndex
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            self.onSignal?(FileTransferSignal(connectionID: self.connectionID, kind: "candidate", candidateSDP: sdp, candidateMid: mid, candidateIndex: index))
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            if newState == .failed || newState == .closed {
                self.close()
                self.onDisconnected?()
            }
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {
        guard dataChannel.label == FileChannelWire.channelLabel else { return }
        dataChannel.delegate = self
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            self.channel = dataChannel
            self.resumeWaitersIfOpen()
        }
    }

    nonisolated func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        let state = dataChannel.readyState
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.closed else { return }
            if state == .open {
                self.resumeWaitersIfOpen()
            } else if state == .closed {
                self.close()
                self.onDisconnected?()
            }
        }
    }

    nonisolated func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        let copy = Data(buffer.data)
        // Preserve WebRTC's ordered sequence of start, file, bytes and receipts.
        DispatchQueue.main.async { [weak self] in
            self?.handleIncomingData(copy)
        }
    }

    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    nonisolated func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    nonisolated func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
}

@MainActor final class FileTransferClient: ObservableObject {
    @Published private(set) var transfers: [FileTransferRecord] = []
    @Published private(set) var receivedFiles: [URL] = []

    var fallbackSendSignal: ((String) -> Bool)?
    var fallbackICEProvider: (() -> [RelayICE])?
    var onReceivedFiles: (([URL]) -> Void)?

    private var activeHostID: String?
    private var transport: RelayTransport?
    private var session: RelaySession?
    private var engine: FileTransferEngine?
    private var usingChatFallback = false
    private let signalWaiters = FileChannelWaiters()
    private var connecting: (id: UUID, task: Task<FileTransferEngine, Error>)?
    private var idleTask: Task<Void, Never>?
    private let receivedRoot: URL

    init(receivedRoot: URL? = nil) {
        let base = receivedRoot ?? FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ForConnectFiles", isDirectory: true)
        self.receivedRoot = base
        reloadReceivedFiles()
    }

    var activeTransferCount: Int {
        transfers.filter(\.isActive).count
    }

    func reloadReceivedFiles() {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: receivedRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            receivedFiles = []
            return
        }
        receivedFiles = items.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    func deleteReceivedFile(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        reloadReceivedFiles()
    }

    func receiveChatSignal(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let signal = try? JSONDecoder().decode(FileTransferSignal.self, from: data) else { return }
        engine?.receiveSignal(signal)
    }

    @discardableResult
    func sendFiles(_ urls: [URL], credentials: RelayCredentials, purpose: FileTransferPurposeWire = .downloads) async throws -> [String] {
        let currentEngine = try await ensureEngine(credentials: credentials)
        bumpIdleTimer()
        let paths = try await currentEngine.sendFiles(urls, purpose: purpose)
        bumpIdleTimer()
        return paths
    }

    func pullRemoteSelection(credentials: RelayCredentials, attachment: ChatAttachmentReference? = nil) async throws -> [URL] {
        let currentEngine = try await ensureEngine(credentials: credentials)
        bumpIdleTimer()
        let pullID = UUID()
        record(FileTransferRecord(id: pullID, direction: .download, names: [attachment == nil ? "正在读取 Mac 选中文件…" : "正在取回聊天附件…"], bytes: 0, total: 0, phase: .connecting))
        try currentEngine.requestRemoteSelection(pullID, attachment: attachment)
        var deadline = ContinuousClock.now + .seconds(45)
        var lastBytes: Int64 = 0
        while ContinuousClock.now < deadline {
            if let item = transfers.first(where: { $0.id == pullID }) {
                switch item.phase {
                case .completed(let urls):
                    bumpIdleTimer()
                    return urls
                case .failed(let message):
                    throw ConnectionFault.unavailable(message)
                case .connecting, .transferring:
                    if item.bytes > lastBytes { lastBytes = item.bytes; deadline = ContinuousClock.now + .seconds(45) }
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ConnectionFault.unavailable("取回远端文件超时。")
    }

    func cancel(_ id: UUID) {
        engine?.cancelTransfer(id)
        if let idx = transfers.firstIndex(where: { $0.id == id }) {
            transfers[idx].phase = .failed("已取消")
        }
    }

    func disconnect() {
        connecting?.task.cancel()
        connecting = nil
        idleTask?.cancel()
        idleTask = nil
        engine?.close()
        engine = nil
        session?.reset()
        session = nil
        transport?.stop()
        transport = nil
        usingChatFallback = false
        activeHostID = nil
        signalWaiters.finish(.failure(ConnectionFault.unavailable("连接已断开")))
    }

    private func ensureEngine(credentials: RelayCredentials) async throws -> FileTransferEngine {
        let targetHost = credentials.device.hostID
        if activeHostID != targetHost {
            disconnect()
            activeHostID = targetHost
        }
        if let engine, engine.isReady {
            return engine
        }
        if let connecting { return try await connecting.task.value }
        let id = UUID()
        let task = Task { try await openEngine(credentials: credentials) }
        connecting = (id, task)
        defer { if connecting?.id == id { connecting = nil } }
        return try await task.value
    }

    private func openEngine(credentials: RelayCredentials) async throws -> FileTransferEngine {
        try Task.checkCancellation()
        engine?.close()
        engine = nil

        try await ensureSignaling(credentials: credentials)
        try Task.checkCancellation()
        let ice = (usingChatFallback ? fallbackICEProvider?() : transport?.ice) ?? transport?.rawICE ?? fallbackICEProvider?() ?? []
        let created = FileTransferEngine(initiator: true, iceServers: ice)
        created.onSignal = { [weak self] signal in
            self?.sendSignal(signal)
        }
        created.onActivity = { [weak self] in
            self?.bumpIdleTimer()
        }
        created.onDisconnected = { [weak self, weak created] in
            guard let self, self.engine === created else { return }
            self.engine = nil
        }
        created.onRecord = { [weak self] item in
            self?.record(item)
        }
        created.onInstallInbound = { [weak self] _, staged, purpose in
            guard let self else { return [] }
            let saved = try FileChannelWire.saveUniqueFiles(staged, in: self.receivedRoot)
            self.reloadReceivedFiles()
            if purpose == .clipboard {
                #if os(iOS)
                UIPasteboard.general.urls = saved
                #else
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects(saved as [NSURL])
                #endif
            }
            self.onReceivedFiles?(saved)
            return saved
        }
        self.engine = created
        created.startOffer()
        try await created.waitUntilOpen()
        return created
    }

    private func ensureSignaling(credentials: RelayCredentials) async throws {
        if usingChatFallback { return }
        if let session, session.ready, session.transport.ready { return }
        guard let hostKey = credentials.hostPublicKey else {
            throw ConnectionFault.untrustedDevice
        }

        session?.reset()
        transport?.stop()
        let nextTransport = RelayTransport(credentials: credentials, endpoint: "files")
        let nextSession = RelaySession(
            transport: nextTransport,
            peerID: credentials.device.hostID,
            peerEndpoint: "desktop",
            peerKey: hostKey,
            pairingToken: credentials.pairingSecret
        )
        self.transport = nextTransport
        self.session = nextSession

        nextTransport.onReady = { [weak nextSession] in nextSession?.begin() }
        nextTransport.onPermanentError = { [weak self, weak nextSession] reason in
            guard let self, let nextSession, session === nextSession else { return }
            signalWaiters.finish(.failure(ConnectionFault.unavailable(reason)))
        }
        nextTransport.onMessage = { [weak self, weak nextSession] message in
            guard let self, let nextSession, session === nextSession else { return }
            if message.type == "offline" || message.type == "filePeerOffline" {
                nextSession.reset()
                signalWaiters.finish(.failure(ConnectionFault.unavailable("主机当前离线。")))
            } else {
                nextSession.receive(message)
            }
        }
        nextSession.onReady = { [weak self, weak nextSession] in
            guard let self, let nextSession, session === nextSession else { return }
            signalWaiters.finish(.success(()))
        }
        nextSession.onData = { [weak self, weak nextSession] data in
            guard let self, let nextSession, session === nextSession, let signal = try? JSONDecoder().decode(FileTransferSignal.self, from: data) else { return }
            engine?.receiveSignal(signal)
        }
        nextSession.onError = { [weak self, weak nextSession] reason in
            guard let self, let nextSession, session === nextSession else { return }
            signalWaiters.finish(.failure(ConnectionFault.unavailable(reason)))
        }
        nextTransport.start()

        do {
            try await signalWaiters.wait(seconds: 6, timeoutMessage: "无法连接主机文件服务，请确认主机在线。")
        } catch {
            try Task.checkCancellation()
            guard session === nextSession, fallbackSendSignal != nil else { throw error }
            usingChatFallback = true
            transport?.stop()
            transport = nil
            session = nil
        }
    }

    private func sendSignal(_ signal: FileTransferSignal) {
        guard let data = try? JSONEncoder().encode(signal) else { return }
        if usingChatFallback, let text = String(data: data, encoding: .utf8) {
            _ = fallbackSendSignal?(text)
            return
        }
        if let session, session.ready, session.transport.ready {
            session.send(data)
        } else if let text = String(data: data, encoding: .utf8), fallbackSendSignal?(text) == true {
            usingChatFallback = true
        }
    }

    private func record(_ item: FileTransferRecord) {
        if let index = transfers.firstIndex(where: { $0.id == item.id }) {
            transfers[index] = item
        } else {
            transfers.insert(item, at: 0)
            if transfers.count > 50 {
                transfers.removeLast(transfers.count - 50)
            }
        }
    }

    private func bumpIdleTimer() {
        idleTask?.cancel()
        idleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(60)) } catch { return }
            guard let self else { return }
            if self.engine?.hasActiveTransfers != true {
                self.disconnect()
            } else {
                self.bumpIdleTimer()
            }
        }
    }
}

#if os(macOS)
@MainActor final class FileTransferHost {
    var iceProvider: () -> [RelayICE] = { [] }
    var sendFallbackSignal: ((_ device: String, _ text: String) -> Void)?
    var onChatAttachment: ((_ device: String, _ requestID: UUID, _ roomID: UUID, _ project: String?, _ thread: String?, _ savedURLs: [URL], _ names: [String], _ caption: String?) throws -> Void)?
    var resolveChatAttachment: ((String, ChatAttachmentReference) throws -> [URL])?
    var onClipboardFilesInstalled: (([URL]) -> Void)?
    var resolveRemoteSelection: (() async -> [URL])?

    private var sessions: [String: RelaySession] = [:]
    private var engines: [String: FileTransferEngine] = [:]
    private var idleTasks: [String: Task<Void, Never>] = [:]

    func attach(_ device: String, session: RelaySession) {
        sessions[device] = session
        session.onData = { [weak self, weak session] data in
            guard let self, self.sessions[device] === session,
                  let signal = try? JSONDecoder().decode(FileTransferSignal.self, from: data) else { return }
            self.handleSignal(signal, from: device, viaChat: false)
        }
    }

    func receiveFallbackSignal(_ raw: String, from device: String) {
        guard let data = raw.data(using: .utf8),
              let signal = try? JSONDecoder().decode(FileTransferSignal.self, from: data) else { return }
        handleSignal(signal, from: device, viaChat: true)
    }

    func detach(_ device: String) {
        sessions.removeValue(forKey: device)
        if engines[device]?.hasActiveTransfers != true {
            idleTasks[device]?.cancel()
            idleTasks.removeValue(forKey: device)
            engines.removeValue(forKey: device)?.close()
        }
    }

    func revoke(_ device: String) {
        sessions.removeValue(forKey: device)?.reset()
        idleTasks.removeValue(forKey: device)?.cancel()
        engines.removeValue(forKey: device)?.close()
    }

    func stop() {
        idleTasks.values.forEach { $0.cancel() }
        idleTasks.removeAll()
        engines.values.forEach { $0.close() }
        engines.removeAll()
        sessions.removeAll()
    }

    private func handleSignal(_ signal: FileTransferSignal, from device: String, viaChat: Bool) {
        if signal.kind == "offer" {
            engines.removeValue(forKey: device)?.close()
            let engine = FileTransferEngine(connectionID: signal.connectionID, initiator: false, iceServers: iceProvider())
            engine.onSignal = { [weak self] out in
                self?.sendSignal(out, to: device, preferChat: viaChat)
            }
            engine.onActivity = { [weak self] in
                self?.bumpIdle(for: device)
            }
            engine.onDisconnected = { [weak self, weak engine] in
                guard let self, self.engines[device] === engine else { return }
                self.engines.removeValue(forKey: device)
            }
            engine.onInstallInbound = { [weak self] _, staged, purpose in
                guard let self else { return [] }
                let downloadsRoot = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
                    .appendingPathComponent("ForConnect", isDirectory: true)
                let saved = try FileChannelWire.saveUniqueFiles(staged, in: downloadsRoot)
                switch purpose {
                case .downloads:
                    break
                case .clipboard:
                    let board = NSPasteboard.general
                    board.prepareForNewContents(with: .currentHostOnly)
                    _ = board.writeObjects(saved as [NSURL])
                    self.onClipboardFilesInstalled?(saved)
                case .chat(let requestID, let roomID, let project, let thread, let caption):
                    try self.onChatAttachment?(device, requestID, roomID, project, thread, saved, staged.map(\.lastPathComponent), caption)
                }
                return saved
            }
            engine.onPullAttachment = { [weak self, weak engine] transferID, reference in
                guard let self, let engine else { return }
                Task {
                    do {
                        guard let urls = try self.resolveChatAttachment?(device, reference), !urls.isEmpty else { throw CocoaError(.fileNoSuchFile) }
                        _ = try await engine.sendFiles(urls, transferID: transferID, purpose: .downloads)
                    } catch { engine.sendCancel(transferID, reason: "无法取回此会话的附件，请检查 Mac 上的原文件。") }
                }
            }
            engine.onPullSelection = { [weak self, weak engine] transferID in
                guard let self, let engine else { return }
                Task { @MainActor in
                    let selected = await (self.resolveRemoteSelection?() ?? MacClipboardStream.files)
                    guard !selected.isEmpty else {
                        engine.sendCancel(transferID, reason: "请先在 Mac 的 Finder 中选中或复制（⌘C）要取回的文件。")
                        return
                    }
                    _ = try? await engine.sendFiles(selected, transferID: transferID, purpose: .downloads)
                }
            }
            engines[device] = engine
            bumpIdle(for: device)
        }
        engines[device]?.receiveSignal(signal)
    }

    private func sendSignal(_ signal: FileTransferSignal, to device: String, preferChat: Bool) {
        guard let data = try? JSONEncoder().encode(signal) else { return }
        if !preferChat, let session = sessions[device], session.ready, session.transport.ready {
            session.send(data)
        } else if let text = String(data: data, encoding: .utf8) {
            sendFallbackSignal?(device, text)
        }
    }

    private func bumpIdle(for device: String) {
        idleTasks[device]?.cancel()
        idleTasks[device] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(65)) } catch { return }
            guard let self else { return }
            if self.engines[device]?.hasActiveTransfers != true {
                self.engines.removeValue(forKey: device)?.close()
                self.idleTasks.removeValue(forKey: device)
            } else {
                self.bumpIdle(for: device)
            }
        }
    }
}
#endif
