import AVFoundation
import SwiftUI
import UIKit

struct QRScannerSheet: View {
    let onScanned: (String) -> Void
    let onCancel: () -> Void

    @State private var cameraUnavailableReason: String?

    var body: some View {
        NavigationStack {
            ZStack {
                if let reason = cameraUnavailableReason {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(reason)
                            .font(.subheadline)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                    }
                } else {
                    QRScannerRepresentable(
                        onScanned: onScanned,
                        onError: { msg in cameraUnavailableReason = msg }
                    )
                    .ignoresSafeArea()
                }
            }
            .navigationTitle("扫描配对二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭", action: onCancel)
                }
            }
        }
    }
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    let onScanned: (String) -> Void
    let onError: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerViewController {
        let vc = QRScannerViewController()
        vc.onScanned = onScanned
        vc.onError = onError
        return vc
    }

    func updateUIViewController(_ uiViewController: QRScannerViewController, context: Context) {}
}

private final class QRScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    var onError: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "com.lifeprism.qr.session")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var isConfigured = false
    private var isActive = false
    private var didDeliver = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        let preview = AVCaptureVideoPreviewLayer(session: session)
        preview.videoGravity = .resizeAspectFill
        preview.frame = view.layer.bounds
        view.layer.addSublayer(preview)
        self.previewLayer = preview
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        sessionQueue.async { [weak self] in
            self?.isActive = true
        }
        checkPermissionAndStart()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.isActive = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    deinit {
        let capSession = session
        sessionQueue.async {
            if capSession.isRunning {
                capSession.stopRunning()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.layer.bounds
    }

    private func checkPermissionAndStart() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            sessionQueue.async { [weak self] in
                self?.configureAndStartOnSessionQueue()
            }
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                guard let self = self else { return }
                self.sessionQueue.async {
                    guard self.isActive else { return }
                    if granted {
                        self.configureAndStartOnSessionQueue()
                    } else {
                        self.emitError("未授予相机权限，请在系统设置中开启，或返回使用剪贴板粘贴配对 JSON。")
                    }
                }
            }
        default:
            emitError("未授予相机权限，请在系统设置中开启，或返回使用剪贴板粘贴配对 JSON。")
        }
    }

    private func configureAndStartOnSessionQueue() {
        guard isActive else { return }
        if !isConfigured {
            session.beginConfiguration()
            defer { session.commitConfiguration() }

            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input)
            else {
                emitError("当前设备无可用相机，请返回使用剪贴板粘贴配对 JSON。")
                return
            }
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                emitError("无法初始化二维码扫描输出。")
                return
            }
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
            guard output.availableMetadataObjectTypes.contains(.qr) else {
                emitError("当前设备相机不支持二维码识别，请返回使用剪贴板粘贴配对 JSON。")
                return
            }
            output.metadataObjectTypes = [.qr]
            isConfigured = true
        }
        if isActive && !session.isRunning {
            session.startRunning()
        }
    }

    private func emitError(_ message: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onError?(message)
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !didDeliver,
              let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              obj.type == .qr,
              let str = obj.stringValue
        else { return }
        didDeliver = true
        sessionQueue.async { [weak self] in
            guard let self = self else { return }
            self.isActive = false
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
        onScanned?(str)
    }
}
