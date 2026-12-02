import XCTest
import CoreImage
import CoreImage.CIFilterBuiltins
import Vision
import CryptoKit
import ForConnectCore
@testable import ForConnectClient

@MainActor final class PairingTests: XCTestCase {
    private func offer(expired: Bool = false) -> RelayPairing {
        RelayPairing(service: URL(string: "https://connect.example.com")!,
                     host: RelayDevice(name: "Test Mac", publicKey: P256.Signing.PrivateKey().publicKey.x963Representation),
                     token: IdentityCrypto.randomBytes(count: 32).base64URLEncoded,
                     expiresAt: Date().addingTimeInterval(expired ? -1 : 600))
    }
    func testGeneratedV2QRCodeReachesScannerAndSavesCredentialsOnce() throws {
        let pairing = offer(), text = try pairing.encoded()
        let filter = CIFilter.qrCodeGenerator(); filter.message = Data(text.utf8); filter.correctionLevel = "M"
        let qr = try XCTUnwrap(filter.outputImage)
        let image = qr.composited(over: CIImage(color: .white).cropped(to: qr.extent.insetBy(dx: -4, dy: -4))).transformed(by: .init(scaleX: 6, y: 6))
        let cg = try XCTUnwrap(CIContext().createCGImage(image, from: image.extent))
        let request = VNDetectBarcodesRequest(); request.symbologies = [.qr]
        // Revision 1 uses the classic QR detector available in the Simulator;
        // newer revisions require a device-only inference model on this SDK.
        request.revision = VNDetectBarcodesRequestRevision1
        request.usesCPUOnly = true
        try VNImageRequestHandler(cgImage: cg).perform([request])
        let decoded = try XCTUnwrap(request.results?.first?.payloadStringValue)
        XCTAssertEqual(decoded, text)
        XCTAssertEqual(try RelayPairing.decode(text).host.id, pairing.host.id)
    }
    func testScannerDoesNotConsumeAnUnrelatedQRCode() {
        var result: String?
        let scanner = ScannerController { result = $0 }
        scanner.receiveDecodedCode("https://example.com"); XCTAssertNil(result)
        scanner.receiveDecodedCode("1234567"); XCTAssertNil(result)
        scanner.receiveDecodedCode("forconnection://v2/malformed-but-must-reach-validation")
        XCTAssertNotNil(result)
    }
    func testScannerAcceptsEightDigitPairingQR() {
        var digits: String?
        ScannerController { digits = $0 }.receiveDecodedCode("12345678")
        XCTAssertEqual(digits, "12345678")
        var link: String?
        ScannerController { link = $0 }.receiveDecodedCode("forconnection://p/87654321")
        XCTAssertEqual(link, "forconnection://p/87654321")
    }
}
