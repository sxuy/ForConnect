import Foundation

public struct FrameDecoder {
    private var buffer = Data()
    private let maximumFrameBytes: Int
    private let maximumChunkBytes: Int
    public init(maximumFrameBytes: Int = ProtocolLimits.frameBytes, maximumChunkBytes: Int? = nil) {
        self.maximumFrameBytes = maximumFrameBytes
        self.maximumChunkBytes = maximumChunkBytes ?? (maximumFrameBytes + 4)
    }
    public mutating func append(_ data: Data) throws -> [Data] {
        guard data.count <= maximumChunkBytes, buffer.count + data.count <= maximumChunkBytes + maximumFrameBytes + 8 else { throw ConnectionFault.oversizedMessage }
        buffer.append(data)
        var frames: [Data] = []
        while buffer.count >= 4 {
            let count = buffer.prefix(4).reduce(0) { ($0 << 8) | Int($1) }
            guard count > 0, count <= maximumFrameBytes else { throw ConnectionFault.oversizedMessage }
            guard buffer.count >= count + 4 else { break }
            frames.append(Data(buffer.dropFirst(4).prefix(count)))
            buffer = Data(buffer.dropFirst(count + 4))
        }
        return frames
    }
    public static func encode<T: Encodable>(_ message: T) throws -> Data {
        let payload = try JSONEncoder().encode(message)
        guard payload.count <= ProtocolLimits.frameBytes else { throw ConnectionFault.oversizedMessage }
        var length = UInt32(payload.count).bigEndian
        return withUnsafeBytes(of: &length) { Data($0) } + payload
    }
}

/// Echo a timestamp originating on the host, so clock skew cannot make a delayed
/// click appear fresh. This is a UX guard for authenticated peers, not a security token.
public enum InputFreshness {
    public static let maximumAge: TimeInterval = 3
    public static func accepts(_ packet: InputPacket, required: Bool, now: TimeInterval) -> Bool {
        if packet.event == .releaseAll || !required { return true }
        guard let stamp = packet.hostTime, stamp.isFinite, now.isFinite else { return false }
        return stamp <= now && now - stamp <= maximumAge
    }
}

public struct InputLedger {
    public private(set) var pressedKeys = Set<UInt16>()
    public private(set) var pressedButtons = Set<Int>()
    private var reliableSequence: UInt64 = 0
    public private(set) var pointerSequence: UInt64 = 0
    public let sessionID: UUID
    public init(sessionID: UUID) { self.sessionID = sessionID }
    public mutating func accept(_ packet: InputPacket) throws -> Bool {
        guard packet.sessionID == sessionID else { throw ConnectionFault.staleSession }
        try packet.event.validate()
        if case .move = packet.event {
            guard packet.sequence > pointerSequence else { return false }
            pointerSequence = packet.sequence
        } else {
            guard packet.sequence > reliableSequence else { return false }
            reliableSequence = packet.sequence
        }
        switch packet.event {
        case .key(let hid, let down, _, _): if down { pressedKeys.insert(hid) } else { pressedKeys.remove(hid) }
        case .button(let index, let down, _, _):
            if down { pressedButtons.insert(index) } else { pressedButtons.remove(index) }
            pointerSequence = max(pointerSequence, packet.pointerSequence ?? 0)
        case .scroll(_, _, _, _, .some): pointerSequence = max(pointerSequence, packet.pointerSequence ?? 0)
        case .releaseAll: pressedKeys.removeAll(); pressedButtons.removeAll()
        default: break
        }
        return true
    }
    public mutating func release() -> (keys: Set<UInt16>, buttons: Set<Int>) {
        let result = (pressedKeys, pressedButtons)
        pressedKeys.removeAll(); pressedButtons.removeAll()
        return result
    }
}

public enum ViewportMapping {
    public static func normalized(x: Double, y: Double, viewWidth: Double, viewHeight: Double, desktopWidth: Double, desktopHeight: Double) -> NormalizedPoint? {
        guard [x, y, viewWidth, viewHeight, desktopWidth, desktopHeight].allSatisfy(\.isFinite), viewWidth > 0, viewHeight > 0, desktopWidth > 0, desktopHeight > 0 else { return nil }
        let scale = min(viewWidth / desktopWidth, viewHeight / desktopHeight)
        let width = desktopWidth * scale, height = desktopHeight * scale
        let result = NormalizedPoint(x: (x - (viewWidth - width) / 2) / width, y: (y - (viewHeight - height) / 2) / height)
        return result.isValid ? result : nil
    }
}

public struct ClipboardFile: Codable, Equatable, Sendable {
    public var name: String
    public var data: Data
    public init(name: String, data: Data) { self.name = name; self.data = data }
}

public enum ClipboardContent: Equatable, Sendable {
    case text(String), files([ClipboardFile])
    public func validate() throws {
        switch self {
        case .text(let text):
            guard text.utf8.count <= ProtocolLimits.clipboardBytes else { throw ConnectionFault.oversizedMessage }
        case .files(let files):
            guard !files.isEmpty, files.count <= 64 else { throw ConnectionFault.invalidMessage }
            var names = Set<String>(), bytes = 0
            for file in files {
                // Filenames are single path components, never paths supplied by the peer.
                guard !file.name.isEmpty, file.name != ".", file.name != "..", file.name.utf8.count <= 240,
                      !file.name.contains("/"), !file.name.contains("\\"), !file.name.contains(":"),
                      !file.name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                      names.insert(file.name.precomposedStringWithCanonicalMapping.lowercased()).inserted else { throw ConnectionFault.invalidMessage }
                bytes += file.data.count
                guard bytes <= ProtocolLimits.clipboardFileBytes else { throw ConnectionFault.unavailable("每次最多传输 64 个文件，总大小不超过 32 MiB。") }
            }
        }
    }
}

public struct ClipboardAssembler {
    private var transfer: UUID?
    private var chunks: [Int: Data] = [:]
    private var count = 0
    private var byteCount = 0
    private var files = false
    private var deadline = Date.distantPast
    public init() {}
    public mutating func append(_ chunk: ClipboardChunk, now: Date = Date()) throws -> String? {
        guard let content = try appendContent(chunk, now: now) else { return nil }
        guard case .text(let text) = content else { throw ConnectionFault.invalidMessage }
        return text
    }
    public mutating func appendContent(_ chunk: ClipboardChunk, now: Date = Date()) throws -> ClipboardContent? {
        let isFiles = chunk.files == true
        let limit = isFiles ? ProtocolLimits.clipboardTransferBytes : ProtocolLimits.clipboardBytes
        guard (1...((limit + 4095) / 4096)).contains(chunk.count), (0..<chunk.count).contains(chunk.index), chunk.data.count <= 24_576 else { throw ConnectionFault.invalidMessage }
        if transfer != chunk.id || deadline < now {
            transfer = chunk.id; chunks = [:]; count = chunk.count; byteCount = 0; files = isFiles
            deadline = now.addingTimeInterval(isFiles ? 120 : 15)
        }
        guard count == chunk.count, files == isFiles else { reset(); throw ConnectionFault.invalidMessage }
        if let previous = chunks[chunk.index] {
            guard previous == chunk.data else { reset(); throw ConnectionFault.invalidMessage }
        } else { byteCount += chunk.data.count; chunks[chunk.index] = chunk.data }
        guard byteCount <= limit else { reset(); throw ConnectionFault.oversizedMessage }
        guard chunks.count == count else { return nil }
        let data = (0..<count).reduce(into: Data()) { $0.append(chunks[$1]!) }
        reset()
        let content: ClipboardContent
        if isFiles { content = .files(try PropertyListDecoder().decode([ClipboardFile].self, from: data)) }
        else {
            guard let text = String(data: data, encoding: .utf8) else { throw ConnectionFault.invalidMessage }
            content = .text(text)
        }
        try content.validate(); return content
    }
    public mutating func reset() { transfer = nil; chunks = [:]; byteCount = 0; count = 0 }
    public static func split(_ text: String, chunkBytes: Int = 24_576) throws -> [ClipboardChunk] {
        try splitContent(.text(text), chunkBytes: chunkBytes)
    }
    public static func splitContent(_ content: ClipboardContent, chunkBytes: Int = 4096, peerFileByteLimit: Int = ProtocolLimits.clipboardFileBytes) throws -> [ClipboardChunk] {
        try content.validate()
        let data: Data, files: Bool?
        switch content {
        case .text(let text): data = Data(text.utf8); files = nil
        case .files(let items):
            guard items.reduce(0, { $0 + $1.data.count }) <= peerFileByteLimit else {
                throw ConnectionFault.unavailable("文件超过对端允许的剪贴板大小（\(max(0, peerFileByteLimit) / 1_048_576) MiB）。")
            }
            let encoder = PropertyListEncoder(); encoder.outputFormat = .binary
            data = try encoder.encode(items); files = true
        }
        guard data.count <= ProtocolLimits.clipboardTransferBytes else { throw ConnectionFault.oversizedMessage }
        let id = UUID(), size = min(24_576, max(4096, chunkBytes)), count = max(1, (data.count + size - 1) / size)
        return (0..<count).map { ClipboardChunk(id: id, index: $0, count: count, data: data.subdata(in: min($0 * size, data.count)..<min(($0 + 1) * size, data.count)), files: files) }
    }
}

public struct DisplaySafetyState {
    public enum Phase: Equatable { case local, preparing, awaitingConfirmation(Date), remote }
    public private(set) var phase: Phase = .local
    public init() {}
    public mutating func prepare() { phase = .preparing }
    public mutating func capturedFrame(now: Date = Date()) throws {
        guard phase == .preparing else { throw ConnectionFault.invalidMessage }
        phase = .awaitingConfirmation(now.addingTimeInterval(15))
    }
    public mutating func confirm(now: Date = Date()) throws {
        guard case .awaitingConfirmation(let deadline) = phase, now <= deadline else { throw ConnectionFault.unavailable("显示切换确认已超时。") }
        phase = .remote
    }
    public func shouldRestore(now: Date = Date()) -> Bool {
        if case .awaitingConfirmation(let deadline) = phase { return now > deadline }
        return false
    }
    public mutating func restore() { phase = .local }
}

public struct ReconnectPolicy {
    public private(set) var attempts = 0
    public init() {}
    public mutating func nextDelay() -> TimeInterval { defer { attempts += 1 }; return min(pow(2, Double(min(attempts, 5))), 30) }
    public mutating func reset() { attempts = 0 }
}

/// Keeps a drag paired even when its release lands in a letterbox or outside the view.
public struct DesktopPointerState {
    public private(set) var buttons = Set<Int>()
    public init() {}
    public mutating func reset() { buttons.removeAll() }
    public func point(x: Double, y: Double, dragging: Bool = false) -> NormalizedPoint? {
        guard x.isFinite, y.isFinite else { return nil }
        let point = NormalizedPoint(x: x, y: y)
        if point.isValid { return point }
        return dragging && !buttons.isEmpty ? NormalizedPoint(x: min(1, max(0, x)), y: min(1, max(0, y))) : nil
    }
    public mutating func button(_ index: Int, down: Bool, x: Double, y: Double, clicks: Int) -> InputEvent? {
        guard (0...2).contains(index), down || buttons.contains(index), let point = point(x: x, y: y, dragging: !down) else { return nil }
        if down { buttons.insert(index) } else { buttons.remove(index) }
        return .button(index: index, down: down, point: point, clicks: min(3, max(1, clicks)))
    }
}
