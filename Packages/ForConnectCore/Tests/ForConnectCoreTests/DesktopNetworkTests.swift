import XCTest
@testable import ForConnectCore

final class DesktopNetworkTests: XCTestCase {

    func testTransportTotalsDoNotAddRtpAgainAndCodecTimingUsesIntervals() {
        var reader = DesktopStatisticsReader()
        func records(_ frames: Int, _ seconds: Double) -> [DesktopRTCStatistic] {
            [record("bundle", "transport", ["bytesSent": 1000, "bytesReceived": 200]),
             record("audio-feedback", "remote-inbound-rtp", ["localId": "audio", "packetsLost": 72]),
             record("video-feedback", "remote-inbound-rtp", ["localId": "video", "packetsLost": 4, "jitter": 0.003]),
             record("video", "outbound-rtp", ["kind": "video", "transportId": "bundle", "bytesSent": 900,
                                            "framesEncoded": frames, "totalEncodeTime": seconds])]
        }
        let first = reader.read(records(100, 10), sending: true, time: 1)
        XCTAssertEqual(first.transportCounters, [.init(id: "bundle", sent: 1000, received: 200)])
        XCTAssertEqual(first.media?.packetsLost, 4)
        XCTAssertEqual(first.media?.jitterMS, 3)
        XCTAssertNil(first.media?.codecTimeMS)
        let next = reader.read(records(110, 10.02), sending: true, time: 2)
        XCTAssertEqual(next.media?.codecTimeMS ?? -1, 2, accuracy: 0.001)
    }
    func testJitterBufferResidenceIsPerEmittedFrameAndIndependentOfArrivalJitter() {
        var reader = DesktopStatisticsReader()
        func sample(_ delay: Double, _ emitted: Int) -> [DesktopRTCStatistic] {
            [record("video", "inbound-rtp", ["kind": "video", "bytesReceived": 100, "framesDecoded": emitted,
                    "jitterBufferDelay": delay, "jitterBufferEmittedCount": emitted, "jitter": 0.003, "nackCount": 4])]
        }
        XCTAssertNil(reader.read(sample(3, 100), sending: false, time: 0).media?.jitterBufferMS)
        let value = reader.read(sample(3.2, 110), sending: false, time: 1).media
        XCTAssertEqual(value?.jitterBufferMS ?? -1, 20, accuracy: 0.001)
        XCTAssertEqual(value?.jitterMS, 3)
        XCTAssertEqual(value?.nackCount, 4)
        XCTAssertNil(value?.fecPacketsReceived)
        XCTAssertNil(reader.read(sample(0.1, 1), sending: false, time: 2).media?.jitterBufferMS)
    }
    func testOnlySelectedPairDeterminesRoute() {
        var reader = DesktopStatisticsReader()
        let records = [record("transport", "transport", ["selectedCandidatePairId": "active"]),
                       record("old", "candidate-pair", ["state": "succeeded", "nominated": true, "localCandidateId": "relay"]),
                       record("active", "candidate-pair", ["state": "succeeded", "localCandidateId": "local", "remoteCandidateId": "remote", "currentRoundTripTime": 0.042]),
                       record("relay", "local-candidate", ["candidateType": "relay", "relayProtocol": "tls"]),
                       record("local", "local-candidate", ["candidateType": "srflx"]),
                       record("remote", "remote-candidate", ["candidateType": "host"])]
        let value = reader.read(records, sending: false, time: 1)
        XCTAssertEqual(value.connection, "设备直连")
        XCTAssertEqual(value.media?.selectedPairID, "active")
        XCTAssertEqual(value.roundTripMS, 42, accuracy: 0.01)
        XCTAssertEqual(reader.read(Array(records.dropFirst()), sending: false, time: 2).connection, "等待确认媒体路径")
    }
    func testReceiveCountersExcludeSendAndResetSafely() {
        var reader = DesktopStatisticsReader()
        func sample(_ bytes: Int, _ frames: Int, id: String = "video") -> [DesktopRTCStatistic] {
            [record(id, "inbound-rtp", ["kind": "video", "bytesReceived": bytes, "framesDecoded": frames, "frameWidth": 2560]),
             record("out", "outbound-rtp", ["kind": "video", "bytesSent": 90000000, "framesEncoded": 99999])]
        }
        XCTAssertEqual(reader.read(sample(100, 10), sending: false, time: 1).framesPerSecond, 0)
        let value = reader.read(sample(1000100, 70), sending: false, time: 2)
        XCTAssertEqual(value.framesPerSecond, 60)
        XCTAssertEqual(value.bitrateMbps, 8)
        XCTAssertEqual(value.media?.direction, "receive")
        XCTAssertEqual(value.media?.width, 2560)
        XCTAssertEqual(value.media?.videoBytes, 1000100)
        XCTAssertEqual(reader.read(sample(0, 0), sending: false, time: 3).bitrateMbps, 0)
        XCTAssertEqual(reader.read(sample(10000, 30, id: "newSSRC"), sending: false, time: 4).framesPerSecond, 0)
    }
    func testLegacyRequestAndStatisticsDecode() throws {
        let request = SessionRequest()
        XCTAssertNil(try JSONDecoder().decode(SessionRequest.self, from: JSONEncoder().encode(request)).transportMode)
        let legacy = Data(#"{"takeover":false,"display":{"logicalWidth":1366,"logicalHeight":1024,"hiDPI":true,"quality":"balanced"}}"#.utf8)
        XCTAssertEqual(try JSONDecoder().decode(SessionRequest.self, from: legacy).resolvedPlacement, .mirror)
        let data = Data(#"{"roundTripMS":2,"framesPerSecond":60,"bitrateMbps":1,"connection":"legacy"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(SessionStatistics.self, from: data).media)
        let oldMedia = Data(#"{"direction":"receive","frames":2}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(DesktopMediaSnapshot.self,from:oldMedia).videoBytes)
    }
    private func record(_ id: String, _ type: String, _ values: [String: Any]) -> DesktopRTCStatistic {
        .init(id: id, type: type, values: values)
    }
}
