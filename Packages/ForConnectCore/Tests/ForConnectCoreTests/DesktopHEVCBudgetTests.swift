import XCTest
import CoreGraphics
@testable import ForConnectCore

final class DesktopHEVCBudgetTests: XCTestCase {
    func testUnionClipsOverlapAndPreservesUnknown() {
        let bounds = CGRect(x: 10, y: 20, width: 100, height: 100)
        XCTAssertNil(DesktopDirtyRegion.fraction(nil, bounds: bounds))
        XCTAssertEqual(DesktopDirtyRegion.fraction([], bounds: bounds), 0)
        XCTAssertEqual(DesktopDirtyRegion.fraction([CGRect(x: 0, y: 0, width: 60, height: 120), CGRect(x: 35, y: 20, width: 50, height: 100)], bounds: bounds), 0.75)
        let scale = CGAffineTransform(scaleX: 2, y: 2)
        XCTAssertEqual(DesktopDirtyRegion.fraction([CGRect(x: 10, y: 20, width: 50, height: 100).applying(scale)], bounds: bounds.applying(scale)), 0.5)
        XCTAssertNil(DesktopDirtyRegion.fraction([CGRect(x: Double.nan, y: 0, width: 1, height: 1)], bounds: bounds))
    }
    private func content(_ generation: UInt64 = 1, _ fraction: Double? = 0) -> DesktopCaptureMetadata {
        .init(generation: generation, contentTimeNS: 123, changedFraction: fraction)
    }
    private func refine(_ policy: inout DesktopHEVCBudget, _ time: Double, wait: Double? = 10, age: Double = 0, lossless: Bool = true, idle: Bool = true, key: Bool = false) -> Bool {
        policy.shouldRefine(now: time, sendWaitMS: wait, feedbackAge: age, noNewLoss: lossless, encoderIdle: idle, keyframePending: key)
    }
    func testDefaultOffAndUnknownNeverGenerateTraffic() {
        var off = DesktopHEVCBudget(enabled: false); off.observe(content(), now: 0)
        XCTAssertFalse(refine(&off, 1))
        var unknown = DesktopHEVCBudget(enabled: true); unknown.observe(content(1, nil), now: 0)
        XCTAssertFalse(refine(&unknown, 1))
        unknown.observe(content(1, 0), now: 1)
        XCTAssertFalse(refine(&unknown, 1.1))
        XCTAssertTrue(refine(&unknown, 1.3))
        XCTAssertNil(content(1, .nan).changedFraction)
    }
    func testFeedbackGatesAndQPOnlyAfterSuccessfulCompletions() {
        var policy = DesktopHEVCBudget(enabled: true); policy.observe(content(), now: 0)
        XCTAssertFalse(refine(&policy, 0.2))
        XCTAssertFalse(refine(&policy, 0.3, wait: nil))
        XCTAssertFalse(refine(&policy, 0.3, age: 3))
        XCTAssertFalse(refine(&policy, 0.3, idle: false))
        XCTAssertFalse(refine(&policy, 0.3, key: true))
        XCTAssertFalse(refine(&policy, 0.3, wait: 25))
        XCTAssertTrue(refine(&policy, 0.3))
        XCTAssertFalse(refine(&policy, 0.35))
        XCTAssertEqual(policy.qp(base: 28, bitrateKbps: 3000, first: false, key: false, refinement: true), 28)
        policy.completed(generation: 1); policy.completed(generation: 1)
        XCTAssertEqual(policy.qp(base: 28, bitrateKbps: 3000, first: false, key: false, refinement: true), 26)
        XCTAssertEqual(policy.qp(base: 28, bitrateKbps: 3000, first: false, key: false, refinement: false), 28)
        XCTAssertEqual(policy.qp(base: 28, bitrateKbps: 3000, first: true, key: true, refinement: true), 48)
        XCTAssertFalse(refine(&policy, 0.5, wait: 30))
        XCTAssertFalse(refine(&policy, 0.7))
        policy.observe(content(2, 0.2), now: 1)
        policy.completed(generation: 1)
        XCTAssertEqual(policy.completedRefinements, 0)
        XCTAssertTrue(refine(&policy, 1.3))
        XCTAssertFalse(refine(&policy, 1.5, lossless: false))
        XCTAssertFalse(refine(&policy, 1.7))
    }
    func testBoundedRoundAndReservoirTracksGCC() {
        var policy = DesktopHEVCBudget(enabled: true, reservoirSeconds: 0.1); policy.observe(content(), now: 0)
        var count = 0
        for n in 0..<100 { if refine(&policy, 0.3 + Double(n) * 0.101) { count += 1; policy.completed(generation: 1) } }
        XCTAssertEqual(count, 10)
        XCTAssertEqual(policy.reservoirBytes(bitrateKbps: 3000), 37500)
        XCTAssertEqual(policy.reservoirBytes(bitrateKbps: 10000), 125000)
        XCTAssertNil(DesktopHEVCBudget(enabled: true, reservoirSeconds: 1).reservoirSeconds)
        XCTAssertGreaterThanOrEqual(policy.qp(base: 20, bitrateKbps: 6000, first: false, key: false, refinement: true), 18)
    }
    func testRatePropertyFailureDisablesAndRequestsRebuildOnlyOnFailedRollback() {
        var policy = DesktopHEVCRateWindow(seconds: 0.1)
        var requests: [[Double]] = []
        let first = policy.update(bitrateKbps: 6000) { requests.append($0); return -12900 }
        XCTAssertEqual(requests, [[75000, 0.1], []])
        XCTAssertEqual(first["reservoirReset"], -12900)
        XCTAssertTrue(policy.requiresRebuild)
        XCTAssertTrue(policy.update(bitrateKbps: 10000) { _ in XCTFail("Must not retry unsupported property"); return 0 }.isEmpty)
        policy.rebuiltWithoutLimit(); XCTAssertFalse(policy.requiresRebuild); XCTAssertTrue(policy.disabled)
        var supported = DesktopHEVCRateWindow(seconds: 0.2)
        _ = supported.update(bitrateKbps: 3000) { XCTAssertEqual($0, [75000, 0.2]); return 0 }
        _ = supported.update(bitrateKbps: 10000) { XCTAssertEqual($0, [250000, 0.2]); return 0 }
        var rollback = DesktopHEVCRateWindow(seconds: 0.1)
        _ = rollback.update(bitrateKbps: 3000) { $0.isEmpty ? 0 : -12900 }
        XCTAssertTrue(rollback.disabled); XCTAssertFalse(rollback.requiresRebuild)
    }
    func testMeterWindowsResetAndLegacyDecode() throws {
        var meter = DesktopEncoderMeter(); meter.reset()
        for n in 1...100 { meter.encoded(bytes: n, milliseconds: Double(n), key: n == 1, refinement: false) }
        meter.skip(); meter.replace(); meter.submitRefinement(); meter.property("reservoir", status: -1)
        let first = meter.snapshot(now: 0)
        XCTAssertEqual(first.frameBytesP95, 95); XCTAssertEqual(first.encodeMSP99, 99)
        XCTAssertEqual(first.keyframeCount, 1); XCTAssertEqual(first.encodedFrames, 100)
        XCTAssertEqual(meter.snapshot(now: 0.5), first)
        XCTAssertNil(meter.snapshot(now: 1).frameBytesP50)
        meter.reset(); XCTAssertEqual(meter.snapshot(now: 2).encodedFrames, 0)
        XCTAssertEqual(meter.snapshot(now: 2).generation, 2)
        let old = try JSONDecoder().decode(DesktopMediaSnapshot.self, from: Data(#"{"direction":"outbound"}"#.utf8))
        XCTAssertNil(old.encoder)
        XCTAssertEqual(try JSONDecoder().decode(DesktopEncoderSnapshot.self, from: JSONEncoder().encode(first)), first)
    }
}
