import Foundation

public enum DesktopTransportMode: String, Codable, CaseIterable, Identifiable {
    case direct
    public var id: String { rawValue }
    public var title: String { "直连" }
    public var initialAttempt: Self { self }

    public func iceServers(from servers: [RelayICE]) -> [RelayICE] {
        servers.compactMap { server in
            let urls = server.urls.filter(DesktopUDPPolicy.allowsServerURL)
            return urls.isEmpty ? nil : RelayICE(urls: urls)
        }
    }
}

public struct DesktopMediaSnapshot: Codable, Equatable {
    public var direction: String
    public var selectedPairID: String?
    public var localCandidateType: String?
    public var remoteCandidateType: String?
    public var relayProtocol: String?
    public var width: Int?
    public var height: Int?
    public var packetsLost: Int?
    public var packetsSent: Int?
    public var jitterMS: Double?
    public var frames: Int?
    /// Cumulative bytes of the selected video RTP stream, not total link traffic.
    public var videoBytes: UInt64?
    public var framesDropped: Int?
    public var availableOutgoingMbps: Double?
    /// Window mean for packets already sent; not the current backlog or oldest-frame age.
    public var sendQueueMS: Double?
    public var encoder: DesktopEncoderSnapshot?
    public var jitterBufferMS: Double?
    public var nackCount: Int?
    public var pliCount: Int?
    public var retransmittedBytes: Int?
    public var fecPacketsReceived: Int?
    public var targetBitrateMbps: Double?
    public var codec: String?
    public var codecImplementation: String?
    public var codecTimeMS: Double?
    public var qualityLimitation: String?
    public var addressFamily: String?
    public var frameDelivery: FrameDeliverySnapshot?
    public var captureToEncoderQueueMS: Double?
}

/// A WebRTC-independent view keeps path selection and counter handling testable.
public struct DesktopRTCStatistic {
    public var id: String
    public var type: String
    public var values: [String: Any]
    public init(id: String, type: String, values: [String: Any]) { self.id = id; self.type = type; self.values = values }
}

public struct DesktopStatisticsReader {
    private var jitterBuffers: [String: (seconds: Double, emitted: Double)] = [:]
    private var previous: [String: (time: Double, bytes: Double, frames: Double)] = [:]
    private var durations: [String: (codec: Double, frames: Double, delay: Double, packets: Double)] = [:]
    public init() {}
    public mutating func read(_ records: [DesktopRTCStatistic], sending: Bool, time: Double) -> SessionStatistics {
        let byID = Dictionary(records.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let streams = records.filter { $0.type == (sending ? "outbound-rtp" : "inbound-rtp") && ($0.values["kind"] as? String ?? $0.values["mediaType"] as? String) == "video" }
        var stats = SessionStatistics(connection: "等待确认媒体路径")
        var media = DesktopMediaSnapshot(direction: sending ? "send" : "receive")
        // Only the transport's selected pair identifies the active route. A
        // succeeded/nominated pair can survive in reports after a route change.
        let transportIDs = Set(streams.compactMap { $0.values["transportId"] as? String })
        let transports = records.filter { $0.type == "transport" && (transportIDs.isEmpty || transportIDs.contains($0.id)) }
        stats.transportCounters = transports.map { record in
            TrafficCounter(id: record.id, sent: UInt64(max(0, number(record, "bytesSent") ?? 0)), received: UInt64(max(0, number(record, "bytesReceived") ?? 0)))
        }
        let selectedIDs = Set(transports.compactMap { $0.values["selectedCandidatePairId"] as? String })
        if selectedIDs.count == 1, let id = selectedIDs.first, let pair = byID[id], pair.type == "candidate-pair", pair.values["state"] as? String == "succeeded" {
            media.selectedPairID = id
            stats.roundTripMS = number(pair, "currentRoundTripTime").map { $0 * 1000 } ?? 0
            media.availableOutgoingMbps = number(pair, "availableOutgoingBitrate").map { $0 / 1_000_000 }
            let local = (pair.values["localCandidateId"] as? String).flatMap { byID[$0] }
            let remote = (pair.values["remoteCandidateId"] as? String).flatMap { byID[$0] }
            if let address = local?.values["address"] as? String { media.addressFamily = address.contains(":") ? "IPv6" : "IPv4" }
            media.localCandidateType = local?.values["candidateType"] as? String
            media.remoteCandidateType = remote?.values["candidateType"] as? String
            media.relayProtocol = local?.values["relayProtocol"] as? String ?? remote?.values["relayProtocol"] as? String
            if media.localCandidateType == "relay" || media.remoteCandidateType == "relay" {
                stats.connection = "服务器中继" + (media.relayProtocol.map { " · " + $0.uppercased() } ?? " · 对端路径")
            } else if media.localCandidateType != nil && media.remoteCandidateType != nil { stats.connection = "设备直连" }
        }
        var next: [String: (time: Double, bytes: Double, frames: Double)] = [:]
        for stream in streams {
            let bytes = number(stream, sending ? "bytesSent" : "bytesReceived")
            media.videoBytes = bytes.flatMap { $0.isFinite && $0 >= 0 && $0 < Double(UInt64.max) ? UInt64($0) : nil }
            let frames = number(stream, sending ? "framesEncoded" : "framesDecoded")
            if let bytes, let frames {
                if let old = previous[stream.id], time > old.time, bytes >= old.bytes, frames >= old.frames {
                    stats.bitrateMbps += (bytes - old.bytes) * 8 / (time - old.time) / 1_000_000
                    stats.framesPerSecond += (frames - old.frames) / (time - old.time)
                }
                next[stream.id] = (time, bytes, frames)
            }
            if let codecID = stream.values["codecId"] as? String { media.codec = byID[codecID]?.values["mimeType"] as? String }
            media.codecImplementation = stream.values[sending ? "encoderImplementation" : "decoderImplementation"] as? String
            media.qualityLimitation = stream.values["qualityLimitationReason"] as? String
            if let duration = number(stream, sending ? "totalEncodeTime" : "totalDecodeTime"), let frames, frames > 0 {
                if let old = durations[stream.id], frames > old.frames, duration >= old.codec {
                    media.codecTimeMS = (duration - old.codec) * 1000 / (frames - old.frames)
                }
            }
            media.width = number(stream, "frameWidth").map(Int.init)
            media.height = number(stream, "frameHeight").map(Int.init)
            media.frames = frames.map(Int.init)
            media.framesDropped = number(stream, "framesDropped").map(Int.init)
            media.nackCount = number(stream, "nackCount").map(Int.init)
            media.pliCount = number(stream, "pliCount").map(Int.init)
            media.retransmittedBytes = number(stream, sending ? "retransmittedBytesSent" : "retransmittedBytesReceived").map(Int.init)
            media.fecPacketsReceived = number(stream, "fecPacketsReceived").map(Int.init)
            media.targetBitrateMbps = number(stream, "targetBitrate").map { $0 / 1_000_000 }
            if let delay = number(stream, "jitterBufferDelay"), let emitted = number(stream, "jitterBufferEmittedCount") {
                if let old = jitterBuffers[stream.id], emitted > old.emitted, delay >= old.seconds {
                    media.jitterBufferMS = (delay - old.seconds) * 1000 / (emitted - old.emitted)
                }
                jitterBuffers[stream.id] = (delay, emitted)
            } else { jitterBuffers.removeValue(forKey: stream.id) }
            let feedback: DesktopRTCStatistic?
            if sending {
                let remote = (stream.values["remoteId"] as? String).flatMap { byID[$0] }
                feedback = remote?.type == "remote-inbound-rtp" ? remote : records.first {
                    $0.type == "remote-inbound-rtp" && $0.values["localId"] as? String == stream.id
                }
            } else {
                feedback = stream
            }
            media.packetsLost = feedback.flatMap { number($0, "packetsLost") }.map(Int.init)
            media.packetsSent = number(stream, "packetsSent").map(Int.init)
            media.jitterMS = feedback.flatMap { number($0, "jitter") }.map { $0 * 1000 }
            if let delay = number(stream, "totalPacketSendDelay"), let packets = number(stream, "packetsSent"), packets > 0 {
                if let old = durations[stream.id], packets > old.packets, delay >= old.delay {
                    media.sendQueueMS = (delay - old.delay) * 1000 / (packets - old.packets)
                }
            }
            durations[stream.id] = (number(stream, sending ? "totalEncodeTime" : "totalDecodeTime") ?? 0, frames ?? 0, number(stream, "totalPacketSendDelay") ?? 0, number(stream, "packetsSent") ?? 0)
        }
        jitterBuffers = jitterBuffers.filter { next[$0.key] != nil }
        durations = durations.filter { next[$0.key] != nil }
        previous = next; stats.media = media
        return stats
    }
    private func number(_ record: DesktopRTCStatistic, _ name: String) -> Double? {
        guard let value = (record.values[name] as? NSNumber)?.doubleValue, value.isFinite else { return nil }
        return value
    }
}
