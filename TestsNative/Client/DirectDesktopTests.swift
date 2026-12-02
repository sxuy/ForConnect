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

    private static func forward(_ message: SignalMessage, to peer: RTCSession) {
        switch message {
        case let .sdp(type, value): peer.receiveSDP(type: type, value: value)
        case let .ice(sdp, mid, index): peer.addICE(sdp: sdp, mid: mid, index: index)
        default: break
        }
    }
}
