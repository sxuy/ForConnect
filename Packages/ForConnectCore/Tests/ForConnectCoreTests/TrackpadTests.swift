import XCTest
@testable import ForConnectCore

final class TrackpadTests: XCTestCase {
    private let origin = TrackpadPoint(x: 100, y: 100)
    func testFingerMotionDoesNotPressMouseAndLiftDoesNotClick() {
        var pad = TrackpadGesture()
        XCTAssertTrue(pad.begin([1: origin], time: 0).isEmpty)
        let moved = pad.update([1: .init(x: 140, y: 100)], time: 0.02)
        XCTAssertEqual(moved, [.move(.init(x: 40, y: 0), elapsed: 0.02)])
        XCTAssertTrue(pad.end([1], time: 0.1).isEmpty)
    }
    func testTapClicksImmediatelyAndDoubleTapCanDrag() {
        var pad = TrackpadGesture()
        _ = pad.begin([1: origin], time: 0)
        XCTAssertEqual(pad.end([1], time: 0.08), [.button(index: 0, down: true, clicks: 1), .button(index: 0, down: false, clicks: 1), .feedback])
        XCTAssertEqual(pad.begin([2: origin], time: 0.2), [.button(index: 0, down: true, clicks: 2), .feedback])
        XCTAssertEqual(pad.update([2: .init(x: 150, y: 100)], time: 0.22).count, 1)
        XCTAssertEqual(pad.end([2], time: 0.4), [.button(index: 0, down: false, clicks: 2)])
        XCTAssertTrue(pad.cancel().isEmpty)
    }
    func testStaggeredTwoFingerTapProducesOnlyRightClick() {
        var pad = TrackpadGesture()
        _ = pad.begin([1: origin], time: 0)
        _ = pad.begin([2: .init(x: 130, y: 100)], time: 0.02)
        XCTAssertTrue(pad.end([1], time: 0.1).isEmpty)
        XCTAssertEqual(pad.end([2], time: 0.12), [.button(index: 1, down: true, clicks: 1), .button(index: 1, down: false, clicks: 1), .feedback])
    }
    func testScrollDoesNotMovePointerOrClickAndIgnoresRemainingFinger() {
        var pad = TrackpadGesture()
        _ = pad.begin([1: origin, 2: .init(x: 130, y: 100)], time: 0)
        XCTAssertEqual(pad.update([1: .init(x: 100, y: 120), 2: .init(x: 130, y: 120)], time: 0.02), [.scroll(.init(x: 0, y: 20), phase: 1)])
        let ended = pad.end([1], time: 0.03)
        XCTAssertEqual(ended.first, .scroll(.zero, phase: 3))
        XCTAssertTrue(pad.update([2: .init(x: 160, y: 140)], time: 0.04).isEmpty)
        XCTAssertTrue(pad.end([2], time: 0.06).isEmpty)
    }
    func testPinchAndThreeFingersNeverBecomeRightClick() {
        var pad = TrackpadGesture()
        _ = pad.begin([1: origin, 2: .init(x: 130, y: 100)], time: 0)
        XCTAssertTrue(pad.update([1: .init(x: 80, y: 100), 2: .init(x: 150, y: 100)], time: 0.1).isEmpty)
        XCTAssertTrue(pad.end([1, 2], time: 0.2).isEmpty)
        _ = pad.begin([1: origin, 2: origin, 3: origin], time: 1)
        XCTAssertTrue(pad.end([1, 2, 3], time: 1.1).isEmpty)
    }
    func testLongPressAndCancellationReleaseExactlyOnce() {
        var pad = TrackpadGesture()
        _ = pad.begin([1: origin], time: 0)
        XCTAssertTrue(pad.advance(time: 0.39).isEmpty)
        XCTAssertEqual(pad.advance(time: 0.4), [.button(index: 0, down: true, clicks: 1), .feedback])
        XCTAssertNil(pad.holdDeadline)
        XCTAssertEqual(pad.cancel(), [.button(index: 0, down: false, clicks: 1)])
        XCTAssertTrue(pad.cancel().isEmpty)
        XCTAssertFalse(pad.active)
    }
    func testNaturalScrollingAndTapPreference() {
        var pad = TrackpadGesture(); pad.naturalScrolling = false; pad.tapToClick = false
        _ = pad.begin([1: origin], time: 0)
        XCTAssertTrue(pad.end([1], time: 0.1).isEmpty)
        _ = pad.begin([1: origin, 2: origin], time: 1)
        XCTAssertEqual(pad.update([1: .init(x: 100, y: 120), 2: .init(x: 100, y: 120)], time: 1.02), [.scroll(.init(x: 0, y: -20), phase: 1)])
    }
    func testMotionAccelerationIsPreciseIsotropicAndClamped() {
        func trajectory(dt: Double) -> NormalizedPoint {
            var motion = TrackpadMotion(), point = NormalizedPoint(x: 0.2, y: 0.2)
            for _ in 0..<20 { point = motion.move(from: point, delta: .init(x: 5, y: 5), elapsed: dt, aspect: 16.0 / 9, sensitivity: 1) }
            return point
        }
        let slow = trajectory(dt: 0.08), fast = trajectory(dt: 0.01)
        XCTAssertGreaterThan(fast.x - 0.2, (slow.x - 0.2) * 2)
        XCTAssertEqual((fast.x - 0.2) * 16 / 9, fast.y - 0.2, accuracy: 0.00001)
        var motion = TrackpadMotion()
        XCTAssertEqual(motion.move(from: fast, delta: .init(x: 10000, y: -10000), elapsed: 0.01, aspect: 1.7, sensitivity: 1), .init(x: 1, y: 0))
    }
    func testCursorAcknowledgementsNeverUndoNewerLocalMovement() {
        var prediction = PointerPrediction()
        prediction.local(.init(x: 0.8, y: 0.4), sequence: 3, time: 1)
        XCTAssertEqual(prediction.remote(.init(x: 0.2, y: 0.2), acknowledged: 2, time: 2, roundTripMS: 500), .init(x: 0.8, y: 0.4))
        XCTAssertEqual(prediction.remote(.init(x: 0.81, y: 0.41), acknowledged: 3, time: 1.01, roundTripMS: 500), .init(x: 0.8, y: 0.4))
        XCTAssertEqual(prediction.remote(.init(x: 0.81, y: 0.41), acknowledged: 3, time: 1.2, roundTripMS: 500), .init(x: 0.81, y: 0.41))
    }
    func testClickFencesDelayedMotionPackets() throws {
        let id = UUID(); var ledger = InputLedger(sessionID: id)
        XCTAssertTrue(try ledger.accept(.init(sessionID: id, sequence: 1, event: .button(index: 0, down: true, point: .init(x: 0.8, y: 0.5), clicks: 1), pointerSequence: 5)))
        XCTAssertFalse(try ledger.accept(.init(sessionID: id, sequence: 4, event: .move(.init(x: 0.2, y: 0.5)))))
        XCTAssertTrue(try ledger.accept(.init(sessionID: id, sequence: 6, event: .move(.init(x: 0.9, y: 0.5)))))
    }
    func testMomentumIsTimeBasedAndStops() {
        func distance(step: Double) -> Double {
            var momentum = TrackpadMomentum(); momentum.start(velocity: .init(x: 0, y: 1000), time: 0)
            var time = 0.0, total = 0.0
            for _ in 0..<500 { time += step; total += momentum.step(time: time)?.y ?? 0 }
            XCTAssertFalse(momentum.active)
            return total
        }
        XCTAssertEqual(distance(step: 1.0 / 60), distance(step: 1.0 / 120), accuracy: 0.2)
        XCTAssertGreaterThan(distance(step: 1.0 / 60), 100)
    }
    func testLegacyScrollAndInputDecode() throws {
        let event = try JSONDecoder().decode(InputEvent.self, from: Data(#"{"scroll":{"dx":1,"dy":2,"phase":2}}"#.utf8))
        XCTAssertEqual(event, .scroll(dx: 1, dy: 2, phase: 2))
        let encoded = try JSONEncoder().encode(InputEvent.scroll(dx: 1, dy: 2, phase: 0, momentum: 1, point: .init(x: 0.5, y: 0.5)))
        enum Legacy: Decodable { case scroll(dx: Double, dy: Double, phase: Int) }
        XCTAssertNoThrow(try JSONDecoder().decode(Legacy.self, from: encoded))
    }
}
