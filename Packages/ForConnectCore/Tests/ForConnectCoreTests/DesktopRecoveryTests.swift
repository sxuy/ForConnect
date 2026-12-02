import XCTest
@testable import ForConnectCore

final class DesktopRecoveryTests: XCTestCase {
    func testReconnectKeepsDirectPolicy() {
        let servers = [RelayICE(urls: ["turn:example:3478?transport=udp", "turns:example:443?transport=tcp"], username: "temporary", credential: "test")]
        var plan = DesktopRecoveryPlan()
        XCTAssertEqual(plan.failed(requested: .direct, available: servers, current: .direct).mode, .direct)
        plan.healthy(now: 1, path: .direct); plan.healthy(now: 32, path: .direct)
        XCTAssertEqual(plan.failed(requested: .direct, available: servers, current: .direct).mode, .direct)
        XCTAssertEqual(plan.failed(requested: .direct, available: servers, current: .direct).mode, .direct)
    }
    func testCompressionFallbackAndLegacyRequests() throws {
        XCTAssertEqual(Quality.balanced.bitrate(frameRate: .standard, compression: .efficient), 2_000_000)
        XCTAssertEqual(Quality.balanced.bitrate(frameRate: .standard), 3_000_000)
        XCTAssertEqual(VideoCompression.efficient.preferredCodec, "AV1")
        XCTAssertEqual(VideoCompression.efficient.fallback(after: 0), .efficient)
        XCTAssertEqual(VideoCompression.efficient.fallback(after: 1), .balanced)
        XCTAssertEqual(VideoCompression.balanced.fallback(after: 1), .balanced)
        XCTAssertEqual(VideoCompression.efficient.fallback(after: 2), .compatible)
        XCTAssertEqual(VideoCompression.compatible.fallback(after: 1), .compatible)
        let old = try JSONEncoder().encode(SessionRequest())
        XCTAssertNil(try JSONDecoder().decode(SessionRequest.self, from: old).compression)
        let next = SessionRequest(compression: .efficient)
        XCTAssertEqual(try JSONDecoder().decode(SessionRequest.self, from: JSONEncoder().encode(next)).compression, .efficient)
        struct Legacy: Decodable { let takeover: Bool; let display: DisplayConfiguration }
        XCTAssertNoThrow(try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(next)))
    }
    func testDelayedInputUsesHostClockAndAlwaysAllowsRelease() throws {
        let id = UUID()
        var packet = InputPacket(sessionID: id, sequence: 1, event: .button(index: 0, down: true, point: .init(x: 0.5, y: 0.5), clicks: 1), hostTime: 100)
        XCTAssertTrue(InputFreshness.accepts(packet, required: true, now: 100.1))
        XCTAssertTrue(InputFreshness.accepts(packet, required: true, now: 103))
        XCTAssertFalse(InputFreshness.accepts(packet, required: true, now: 103.001))
        XCTAssertFalse(InputFreshness.accepts(packet, required: true, now: 99))
        packet.hostTime = nil
        XCTAssertFalse(InputFreshness.accepts(packet, required: true, now: 100))
        XCTAssertTrue(InputFreshness.accepts(packet, required: false, now: 100))
        packet.hostTime = .nan
        XCTAssertFalse(InputFreshness.accepts(packet, required: true, now: 100))
        packet.event = .releaseAll
        XCTAssertTrue(InputFreshness.accepts(packet, required: true, now: 100))
    }
    func testOldInputAndCursorDecodeWithoutFreshnessFields() throws {
        let packet = InputPacket(sessionID: UUID(), sequence: 1, event: .releaseAll)
        let decoded = try JSONDecoder().decode(InputPacket.self, from: JSONEncoder().encode(packet))
        XCTAssertNil(decoded.hostTime)
        let cursor = try JSONDecoder().decode(CursorState.self, from: Data(#"{"point":{"x":0.5,"y":0.5},"hotX":0,"hotY":0,"width":20,"height":24}"#.utf8))
        XCTAssertNil(cursor.hostTime)
        XCTAssertNil(cursor.pointerSequence)
    }
    func testOnlyLiveOriginalDeviceMayResume() {
        let id = UUID(); var lease = DesktopSessionLease(sessionID: id, deviceID: "paired-phone", now: 0)
        XCTAssertTrue(lease.mayResume(sessionID: id, deviceID: "paired-phone", now: 20))
        XCTAssertFalse(lease.mayResume(sessionID: UUID(), deviceID: "paired-phone", now: 20))
        XCTAssertFalse(lease.mayResume(sessionID: id, deviceID: "other-phone", now: 20))
        XCTAssertFalse(lease.mayResume(sessionID: id, deviceID: "paired-phone", now: 46))
        lease.activity(now: 30)
        XCTAssertTrue(lease.mayResume(sessionID: id, deviceID: "paired-phone", now: 60))
        lease.activity(now: 20)
        XCTAssertEqual(lease.lastActivity, 30)
    }
    func testMissingFirstFrameHasBoundedRecovery() {
        var watchdog = DesktopMediaWatchdog(now: 10)
        XCTAssertEqual(watchdog.poll(now: 27, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 28, signalingReady: true), .restartICE)
        XCTAssertEqual(watchdog.poll(now: 29, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 40, signalingReady: true), .rebuildSession)
        XCTAssertEqual(watchdog.poll(now: 60, signalingReady: true), .none)
    }
    func testFrozenVideoRecoversEvenWhenControlChannelLives() {
        var watchdog = DesktopMediaWatchdog(now: 0)
        watchdog.observe(frames: 60, now: 2)
        for time in 3...9 { watchdog.observe(frames: 60, now: Double(time)) }
        XCTAssertEqual(watchdog.poll(now: 10, signalingReady: true), .restartICE)
        watchdog.observe(frames: 61, now: 11)
        XCTAssertEqual(watchdog.poll(now: 18, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 19, signalingReady: true), .restartICE)
    }
    func testOfflineSignalDoesNotTearDownHealthyMediaOrSendLostOffers() {
        var watchdog = DesktopMediaWatchdog(now: 0)
        for time in 1...120 {
            watchdog.observe(frames: time * 30, now: Double(time))
            XCTAssertEqual(watchdog.poll(now: Double(time), signalingReady: false), .none)
        }
        XCTAssertEqual(watchdog.poll(now: 121, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 200, signalingReady: false), .none)
        XCTAssertEqual(watchdog.poll(now: 201, signalingReady: true), .restartICE)
    }
    func testFallbackPreservesExplicitModeAndResetsOnlyAfterStableSuccess() {
        let servers = [RelayICE(urls: ["turn:example:3478?transport=udp", "turns:example:443?transport=tcp"], username: "temporary", credential: "test")]
        var plan = DesktopRecoveryPlan()
        XCTAssertEqual(plan.failed(requested: .direct, available: servers).mode, .direct)
        plan.healthy(now: 1); plan.healthy(now: 10)
        XCTAssertEqual(plan.failed(requested: .direct, available: servers).mode, .direct)
        XCTAssertEqual(plan.failed(requested: .direct, available: servers).mode, .direct)
        XCTAssertEqual(plan.failed(requested: .direct, available: servers).mode, .direct)
        plan.healthy(now: 20); plan.healthy(now: 51)
        XCTAssertEqual(plan.failures, 0)
        XCTAssertEqual(plan.failed(requested: .direct, available: []).mode, .direct)
        for _ in 0..<100 { XCTAssertLessThanOrEqual(plan.failed(requested: .direct, available: []).delay, 15) }
    }
    func testOldCapabilitiesAndRequestsRemainDecodable() throws {
        let old = Data(#"{"hostName":"Mac","virtualDisplay":true,"screenCapture":true,"accessibility":true,"audio":false}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(HostCapabilities.self, from: old).sessionResumption)
        let request = SessionRequest(resumeSessionID: UUID(), restartICE: true)
        struct Legacy: Decodable { let takeover: Bool; let display: DisplayConfiguration }
        XCTAssertNoThrow(try JSONDecoder().decode(Legacy.self, from: JSONEncoder().encode(request)))
    }
}
