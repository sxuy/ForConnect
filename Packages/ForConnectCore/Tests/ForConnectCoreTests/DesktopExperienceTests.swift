import XCTest
@testable import ForConnectCore

final class DesktopExperienceTests: XCTestCase {
    func testWatchdogDiagnosticsPreserveUnknownAndResetWithSession() {
        var watchdog = DesktopMediaWatchdog(now: 0)
        XCTAssertNil(watchdog.diagnostics(now: 1)["watchdogHeartbeatAgeMS"])
        XCTAssertNil(watchdog.diagnostics(now: 1)["watchdogHostIdle"])
        watchdog.observe(frames: 1, now: 1)
        watchdog.observeHost(.init(captureFrames: 2, sentFrames: 1, captureIdle: true), now: 9)
        watchdog.observeHeartbeat(now: 9)
        let snapshot = watchdog.diagnostics(now: 10)
        XCTAssertEqual(snapshot["watchdogHeartbeatAgeMS"], "1000.0")
        XCTAssertEqual(snapshot["watchdogHostHealthAgeMS"], "1000.0")
        XCTAssertEqual(snapshot["watchdogHostIdle"], "1")
        XCTAssertEqual(watchdog.poll(now: 10, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 13, signalingReady: true), .restartICE)
        XCTAssertEqual(watchdog.diagnostics(now: 14)["watchdogLastAction"], "restartICE")
        XCTAssertEqual(watchdog.poll(now: 25, signalingReady: true), .rebuildSession)
        XCTAssertEqual(watchdog.diagnostics(now: 26)["watchdogLastAction"], "rebuildSession")
        watchdog = DesktopMediaWatchdog(now: 30)
        XCTAssertNil(watchdog.diagnostics(now: 31)["watchdogLastAction"])
        XCTAssertNil(watchdog.diagnostics(now: 31)["watchdogHostHealthAgeMS"])
    }
    func testSignalingLossKeepsMediaAndReplacementRejectsOldCallbacks() {
        var state = DesktopConnectionState()
        let first = state.begin(); state.receivedFrame(); state.signaling(available: false)
        XCTAssertTrue(state.acceptsInput); XCTAssertTrue(state.accepts(first))
        state.waitForMedia(.network)
        XCTAssertFalse(state.acceptsInput); XCTAssertTrue(state.accepts(first))
        state.recover(.media); let second = state.replaceMedia()
        XCTAssertFalse(state.accepts(first)); XCTAssertTrue(state.accepts(second))
        state.pause(); XCTAssertFalse(state.accepts(second)); XCTAssertFalse(state.acceptsInput)
    }
    func testStageTimingUsesLocalClockAndOldErrorStillDecodes() throws {
        var state = DesktopConnectionState()
        state.begin(now: 10); state.receivedFrame(now: 12)
        state.waitForMedia(.network, now: 20); state.recover(.media, now: 21)
        state.receivedFrame(now: 24)
        XCTAssertEqual(state.firstFrameMS, 2000); XCTAssertEqual(state.latestRecoveryMS, 4000)
        let decoder = JSONDecoder()
        guard case .error(let message, let failure) = try decoder.decode(SignalMessage.self, from: Data(#"{"error":{"_0":"legacy"}}"#.utf8)) else { return XCTFail() }
        XCTAssertEqual(message, "legacy"); XCTAssertNil(failure)
        enum OldError: Decodable { case error(String) }
        let data = try JSONEncoder().encode(SignalMessage.error("permission", failure: .permission))
        guard case .error(let oldMessage) = try decoder.decode(OldError.self, from: data) else { return XCTFail() }
        XCTAssertEqual(oldMessage, "permission")
    }
    func testStaticDesktopRequiresRecentHeartbeatAndHostHealth() {
        var watchdog = DesktopMediaWatchdog(now: 0)
        watchdog.observe(frames: 1, now: 1)
        watchdog.observeHost(.init(captureFrames: 1, sentFrames: 1, captureIdle: true), now: 10)
        watchdog.observeHeartbeat(now: 10)
        XCTAssertEqual(watchdog.poll(now: 10, signalingReady: true), .none)
        XCTAssertEqual(watchdog.poll(now: 14, signalingReady: true), .restartICE)
        var firstFrame = DesktopMediaWatchdog(now: 0)
        firstFrame.observeHost(.init(captureIdle: true), now: 19); firstFrame.observeHeartbeat(now: 19)
        XCTAssertEqual(firstFrame.poll(now: 19, signalingReady: true), .restartICE)
    }
    func testSendingHostWithFrozenDecoderStillRepairs() {
        var watchdog = DesktopMediaWatchdog(now: 0)
        watchdog.observe(frames: 1, now: 1)
        watchdog.observeHost(.init(sentFrames: 1, captureIdle: true), now: 2)
        watchdog.observeHost(.init(sentFrames: 90, captureIdle: true), now: 10)
        watchdog.observeHeartbeat(now: 10)
        XCTAssertEqual(watchdog.poll(now: 10, signalingReady: true), .restartICE)
    }
    func testDesktopTargetsAndRecovery() {
        let normal = DesktopExperiencePolicy.target(hot: false)
        XCTAssertEqual(normal.quality, .balanced)
        XCTAssertEqual(normal.frameRate, .standard)
        XCTAssertEqual(normal.compression, .automatic)
        let hot = DesktopExperiencePolicy.target(hot: true)
        XCTAssertEqual(hot.quality, normal.quality)
        XCTAssertEqual(hot.frameRate, .standard)
        XCTAssertEqual(DesktopExperiencePolicy.fallback(.hevc, reason: .network), .hevc)
        XCTAssertEqual(DesktopExperiencePolicy.fallback(.hevc, reason: .codec), .compatible)
        let direct = DesktopDirectMediaPolicy.current(relay: false, experience: .automatic, quality: .retina, frameRate: .high)
        XCTAssertTrue(direct.holdResolution)
        XCTAssertEqual(direct.minBitrateBps, 16_000_000)
        XCTAssertEqual(Quality.balanced.directBitrateFloor(frameRate: .standard), 6_000_000)
        let relay = DesktopDirectMediaPolicy.current(relay: true, experience: .automatic, quality: .retina, frameRate: .high)
        XCTAssertFalse(relay.holdResolution)
        XCTAssertNil(relay.minBitrateBps)
        XCTAssertTrue(DesktopDirectMediaPolicy.current(relay: false, experience: .economy, quality: .balanced, frameRate: .standard).minBitrateBps == nil)
    }
    func testQueuePressureWithoutRTCPAndRecovery() {
        var hold = DesktopDirectRateHold(design: 8_000_000)
        XCTAssertEqual(hold.floor, 300_000)
        for t in 0...8 {
            XCTAssertNil(hold.observe(packetsLost: 0, packetsSent: t * 100, sendQueueMS: 10, availableMbps: 1, now: Double(t)))
        }
        XCTAssertEqual(hold.observe(packetsLost: 0, packetsSent: 900, sendQueueMS: 10, availableMbps: 1, now: 9), 800_000)
        XCTAssertNil(hold.observe(packetsLost: nil, packetsSent: 1000, sendQueueMS: 180, now: 14))
        XCTAssertEqual(hold.observe(packetsLost: nil, packetsSent: 1200, sendQueueMS: 180, now: 16), 600_000)
        for t in 17...26 {
            XCTAssertNil(hold.observe(packetsLost: nil, packetsSent: t * 100, sendQueueMS: nil, availableMbps: 10, now: Double(t)))
        }
        for t in 27...35 {
            XCTAssertNil(hold.observe(packetsLost: 0, packetsSent: t * 100, sendQueueMS: 10, availableMbps: 10, now: Double(t)))
        }
        XCTAssertEqual(hold.observe(packetsLost: 0, packetsSent: 3600, sendQueueMS: 10, availableMbps: 10, now: 36), 4_300_000)
    }
    func testBacklogPreventsRaisingDirectMinimumDespiteBandwidthEstimate() {
        var hold = DesktopDirectRateHold(design: 8_000_000)
        for t in 0...12 {
            XCTAssertNil(hold.observe(packetsLost: 0, packetsSent: t * 100, sendQueueMS: 45, availableMbps: 8, now: Double(t)))
        }
        XCTAssertEqual(hold.floor, 300_000)
    }
    func testHeatLowersFrameRateWithoutTouchingResolution() {
        var policy = DesktopVideoAdaptation(maxPixelEdge: 2560, fps: 60, mode: .text)
        for t in 0...20 { _ = policy.observe(encodeMS: 40, sendQueueMS: 80, limitation: "bandwidth", now: Double(t)) }
        XCTAssertEqual(policy.target, .init(maxPixelEdge: 2560, fps: 60))
        XCTAssertEqual(policy.observe(encodeMS: 4, sendQueueMS: 0, limitation: nil, now: 21, hot: true)?.fps, 30)
        XCTAssertEqual(policy.target.maxPixelEdge, 2560)
        for t in 22...36 { _ = policy.observe(encodeMS: 4, sendQueueMS: 0, limitation: nil, now: Double(t)) }
        XCTAssertEqual(policy.observe(encodeMS: 4, sendQueueMS: 0, limitation: nil, now: 37)?.fps, 60)
    }
    func testPerHostPreferencesAndLegacyMigration() {
        let suite = "desktop-test-" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("sharp", forKey: "desktop.quality")
        let legacy = DesktopPreferencesStore.load(host: "a", legacyPrefix: "desktop", defaults: defaults)
        XCTAssertEqual(legacy.quality, .sharp)
        DesktopPreferencesStore.save(.init(mode: .economy), host: "a", defaults: defaults)
        XCTAssertEqual(DesktopPreferencesStore.load(host: "a", legacyPrefix: "desktop", defaults: defaults).mode, .economy)
        XCTAssertEqual(DesktopPreferencesStore.load(host: "b", legacyPrefix: "desktop", defaults: defaults).mode, .automatic)
    }
    func testDiagnosticAllowlistAndNonFiniteValues() throws {
        var stats = SessionStatistics(); stats.connection = "secret-device-address"; stats.roundTripMS = .nan
        let data = try DesktopDiagnosticReport(version: "test", state: .init(), stats: stats).json()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(object["roundTripMS"])
        XCTAssertEqual(Set(object.keys), ["version", "phase", "recoveryCount", "path"])
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("secret"))
    }
}
