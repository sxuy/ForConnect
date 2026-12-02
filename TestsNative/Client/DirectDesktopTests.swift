import CoreVideo
import ForConnectCore
import WebRTC
import XCTest
@testable import ForConnectClient

@MainActor final class DirectDesktopTests: XCTestCase {
    func testNativePeersDecodeVideoAndExchangeControlWithoutRelay() async throws {
        let host = RTCSession(host: true, preferredCodec: DesktopHEVC.encodingSupported && DesktopHEVC.decodingSupported ? "H265" : "H264")
        let client = RTCSession(host: false)
        defer { client.close(); host.close() }
        host.onSignal = { Self.forward($0, to: client) }
        client.onSignal = { Self.forward($0, to: host) }
        var receivedHeartbeat = false
        host.onMessage = { if case .heartbeat = $0 { receivedHeartbeat = true } }
        host.setQuality(.balanced, frameRate: .standard)
        host.makeOffer()

        var firstBytes: UInt64?
        var frameCount = 0
        let deadline = ContinuousClock.now + .seconds(18)
        while ContinuousClock.now < deadline {
            var pixel: CVPixelBuffer?
            let result = CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &pixel)
            XCTAssertEqual(result, kCVReturnSuccess)
            let buffer = try XCTUnwrap(pixel)
            CVPixelBufferLockBaseAddress(buffer, [])
            memset(CVPixelBufferGetBaseAddress(buffer), frameCount.isMultiple(of: 2) ? 20 : 180, CVPixelBufferGetBytesPerRow(buffer) * CVPixelBufferGetHeight(buffer))
            CVPixelBufferUnlockBaseAddress(buffer, [])
            host.pushVideo(pixelBuffer: buffer, timestampNS: Int64(DispatchTime.now().uptimeNanoseconds))
            frameCount += 1
            if frameCount.isMultiple(of: 5) {
                client.send(.heartbeat)
                let stats = await withCheckedContinuation { done in client.statistics { done.resume(returning: $0) } }
                if let media = stats.media, let bytes = media.videoBytes, bytes > 0, (media.frames ?? 0) > 0 {
                    if let firstBytes, bytes > firstBytes, receivedHeartbeat {
                        XCTAssertNotNil(media.selectedPairID)
                        XCTAssertEqual(media.transportMode, .direct)
                        return
                    }
                    firstBytes = firstBytes ?? bytes
                }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTFail("等待直连视频解码、RTP 字节增长和控制通道回执超时")
    }

    func testSimulatorHomeAndDesktopReturnUseTheSameReliableSession() async throws {
        let host = RTCSession(host: true), client = RTCSession(host: false)
        defer { client.close(); host.close() }
        host.onSignal = { Self.forward($0, to: client) }
        client.onSignal = { Self.forward($0, to: host) }
        let window = CaptureSurface(id: UUID(), simulator: true, width: 600, height: 800,
                                    deviceScreen: CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.8))
        let desktop = CaptureSurface(id: UUID(), simulator: false, width: 1440, height: 900)
        let returned = expectation(description: "Return to the desktop on the original control channel")
        let session = UUID()
        var homeReceived = false
        host.onChannelsReady = { host.send(.captureSurface(window)) }
        client.onMessage = { message in
            guard case let .captureSurface(surface) = message else { return }
            if surface == window {
                client.send(.input(.init(sessionID: session, sequence: 1, event: .simulatorHome, surfaceID: surface.id)))
                client.send(.followIPhoneSimulator(false))
            } else if surface == desktop { returned.fulfill() }
        }
        host.onMessage = { message in
            switch message {
            case .input(let packet):
                homeReceived = packet.sessionID == session && packet.surfaceID == window.id && packet.event == .simulatorHome
            case .followIPhoneSimulator(false):
                XCTAssertTrue(homeReceived)
                host.send(.captureSurface(desktop))
            default: break
            }
        }
        host.makeOffer()
        await fulfillment(of: [returned], timeout: 15)
    }

    private static func forward(_ message: SignalMessage, to peer: RTCSession) {
        switch message {
        case let .sdp(type, value): peer.receiveSDP(type: type, value: value)
        case let .ice(sdp, mid, index): peer.addICE(sdp: sdp, mid: mid, index: index)
        default: break
        }
    }
}
