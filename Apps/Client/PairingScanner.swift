import SwiftUI
import AVFoundation
import ForConnectCore

struct PairingScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    func makeUIViewController(context: Context) -> ScannerController { ScannerController(onCode: onCode) }
    func updateUIViewController(_ controller: ScannerController, context: Context) {}
}

final class ScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "org.forconnect.app.scanner")
    private var preview: AVCaptureVideoPreviewLayer?
    private let onCode: (String) -> Void
    private var found = false
    private let label = UILabel()
    init(onCode: @escaping (String) -> Void) { self.onCode = onCode; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .black
        label.text = "扫描 Mac 上的配对二维码"; label.textColor = .white; label.textAlignment = .center; label.numberOfLines = 0; view.addSubview(label)
        AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
            guard let self else { return }
            if granted { self.configure() }
            else { DispatchQueue.main.async { self.label.text = "相机未获授权。请在设置中允许相机，或返回使用配对链接。" } }
        }
    }
    private func configure() {
        queue.async { [weak self] in
            guard let self else { return }
            guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera), self.session.canAddInput(input) else { DispatchQueue.main.async { self.label.text = "相机不可用，请返回使用配对链接。" }; return }
            self.session.addInput(input)
            let output = AVCaptureMetadataOutput(); guard self.session.canAddOutput(output) else { return }
            self.session.addOutput(output); output.setMetadataObjectsDelegate(self, queue: .main); output.metadataObjectTypes = [.qr]
            DispatchQueue.main.async {
                let preview = AVCaptureVideoPreviewLayer(session: self.session); preview.videoGravity = .resizeAspectFill
                self.preview = preview; self.view.layer.insertSublayer(preview, at: 0); self.view.setNeedsLayout()
            }
            self.session.startRunning()
        }
    }
    override func viewDidLayoutSubviews() { super.viewDidLayoutSubviews(); preview?.frame = view.bounds; label.frame = CGRect(x: 30, y: view.safeAreaInsets.top + 30, width: view.bounds.width - 60, height: 80) }
    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); queue.async { [session] in session.stopRunning() } }
    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput metadataObjects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject, let text = object.stringValue else { return }
        receiveDecodedCode(text)
    }
    /// Version validation belongs to the selected pairing flow. The camera must
    /// deliver V2 codes too, rather than silently filtering them as old V1 did.
    func receiveDecodedCode(_ text: String) {
        guard !found else { return }
        guard ShortPairing.code(from: text) != nil || text.hasPrefix("forconnect://") || text.hasPrefix("forconnection://") else {
            label.text = "这不是 ForConnect 配对码，请扫描 Mac 上的 8 位配对二维码。"
            return
        }
        found = true; onCode(text)
    }
}
