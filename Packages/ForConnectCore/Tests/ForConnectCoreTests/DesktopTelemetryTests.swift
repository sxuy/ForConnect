import XCTest

@testable import ForConnectCore

final class DesktopTelemetryTests: XCTestCase {
    func testFrameDeliveryDeduplicatesTimestampsAndBoundsWindow() {
        var tracker = FrameDeliveryTracker()
        tracker.observe(timestamp: UInt32.max, at: 0)
        tracker.observe(timestamp: UInt32.max, at: 1)
        tracker.observe(timestamp: 0, at: 0.02)
        XCTAssertEqual(tracker.snapshot.uniqueFrames, 2)
        XCTAssertEqual(tracker.snapshot.maximumGapMS ?? 0, 20, accuracy: 0.01)
        tracker.observe(timestamp: 1, at: .nan)
        XCTAssertEqual(tracker.snapshot.uniqueFrames, 2)
        for index in 1...650 { tracker.observe(timestamp: UInt32(index), at: 2 + Double(index) / 60) }
        XCTAssertLessThan(tracker.snapshot.maximumGapMS ?? 1000, 17)
    }
    func testCoalescingKeepsScrollDistanceAndGestureFences() {
        let id = UUID()
        let a = InputPacket(sessionID: id, sequence: 1, event: .scroll(dx: 0.3, dy: 1.5, phase: 2, momentum: 0, point: nil))
        var b = InputPacket(sessionID: id, sequence: 2, event: .scroll(dx: 0.2, dy: 2.5, phase: 2, momentum: 0, point: nil))
        XCTAssertEqual(a.coalescing(b)?.event, .scroll(dx: 0.5, dy: 4, phase: 2, momentum: 0, point: nil))
        b.event = .scroll(dx: 0, dy: 0, phase: 3, momentum: 0, point: nil)
        XCTAssertNil(a.coalescing(b))
        b.event = .releaseAll; XCTAssertNil(a.coalescing(b))
    }
    func testTrafficDeduplicationResetAndRebuild() {
        var meter = SessionTrafficAccumulator()
        let first = TrafficCounter(id: "rtc-a/bundle", sent: 100, received: 200)
        meter.observe([first, first], at: 1)
        meter.observe([.init(id: first.id, sent: 150, received: 260)], at: 2)
        XCTAssertEqual(meter.value.sent, 150); XCTAssertEqual(meter.value.downloadBytesPerSecond, 60)
        meter.observe([.init(id: first.id, sent: 20, received: 30)], at: 3)
        meter.observe([.init(id: "rtc-b/bundle", sent: 50, received: 80)], at: 4)
        XCTAssertEqual(meter.value.sent, 220); XCTAssertEqual(meter.value.received, 370)
        meter.observe([.init(id: first.id, sent: 20, received: 30)], at: 5)
        XCTAssertEqual(meter.value.sent, 220)
        meter.stop(); XCTAssertEqual(meter.value.uploadBytesPerSecond, 0)
    }
    func testNetworkNoSamplesServiceFailureAndOfflineDiffer() {
        var network = NetworkQualityEvaluator()
        XCTAssertNil(network.observe(roundTripMS: 20).bars)
        _ = network.observe(roundTripMS: 21)
        XCTAssertEqual(network.observe(roundTripMS: 22).bars, 4)
        _ = network.observe(roundTripMS: nil); _ = network.observe(roundTripMS: nil)
        let failed = network.observe(roundTripMS: nil)
        XCTAssertNil(failed.bars); XCTAssertEqual(failed.title, "连接服务不可达")
        XCTAssertEqual(network.observe(roundTripMS: nil, reachable: false).bars, 0)
    }
    func testCaptureKeepsRequestedResolutionAndFrameRate() {
        var policy = DesktopVideoAdaptation(maxPixelEdge: 2560, fps: 60)
        for time in 0..<20 { _ = policy.observe(encodeMS: 25, sendQueueMS: 40, limitation: "bandwidth", now: Double(time)) }
        XCTAssertEqual(policy.target, .init(maxPixelEdge: 2560, fps: 60))
        XCTAssertEqual(policy.observe(encodeMS: 4, sendQueueMS: 0, limitation: nil, now: 21, hot: true)?.fps, 30)
        XCTAssertEqual(policy.target.maxPixelEdge, 2560)
    }
}
