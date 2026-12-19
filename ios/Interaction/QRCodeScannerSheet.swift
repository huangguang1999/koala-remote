import SwiftUI
import AVFoundation

struct QRCodeScannerSheet: UIViewControllerRepresentable {
    var onScanned: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeUIViewController(context: Context) -> ScannerViewController {
        let vc = ScannerViewController()
        vc.onCodeDetected = { code in
            onScanned(code)
            dismiss()
        }
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerViewController, context: Context) {}

    final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCodeDetected: ((String) -> Void)?
        private let captureSession = AVCaptureSession()
        private var previewLayer: AVCaptureVideoPreviewLayer?
        private var didEmit = false
        private var emptyCardContainer: UIView?
        private var emptyCardBorderLayer: CAShapeLayer?

        override func viewDidLoad() {
            super.viewDidLoad()

            guard let videoDevice = AVCaptureDevice.default(for: .video),
                  let videoInput = try? AVCaptureDeviceInput(device: videoDevice),
                  captureSession.canAddInput(videoInput) else {
                configureNoCameraEmptyState()
                return
            }

            view.backgroundColor = .black
            captureSession.addInput(videoInput)
            let metadataOutput = AVCaptureMetadataOutput()
            if captureSession.canAddOutput(metadataOutput) {
                captureSession.addOutput(metadataOutput)
                metadataOutput.setMetadataObjectsDelegate(self, queue: .main)
                metadataOutput.metadataObjectTypes = [.qr]
            }

            let layer = AVCaptureVideoPreviewLayer(session: captureSession)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.layer.bounds
            view.layer.addSublayer(layer)
            self.previewLayer = layer

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.captureSession.startRunning()
            }
        }

        private func configureNoCameraEmptyState() {
            view.backgroundColor = DesignSystem.Colors.dynamicUIColor(\.pageBackground)

            let card = UIView()
            card.backgroundColor = DesignSystem.Colors.dynamicUIColor(\.cardBackground).withAlphaComponent(0.6)
            card.layer.cornerRadius = DesignSystem.Radius.card
            card.layer.cornerCurve = .continuous
            card.translatesAutoresizingMaskIntoConstraints = false

            let borderLayer = CAShapeLayer()
            borderLayer.fillColor = UIColor.clear.cgColor
            borderLayer.lineWidth = DesignSystem.Border.width
            borderLayer.lineDashPattern = [4, 4]
            card.layer.addSublayer(borderLayer)

            let label = UILabel()
            label.text = String(localized: "当前设备（如模拟器）无可用相机，请直接粘贴配对串。")
            label.font = UIFont.systemFont(ofSize: 13, weight: .regular)
            label.textColor = DesignSystem.Colors.dynamicUIColor(\.tertiaryText)
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false

            card.addSubview(label)
            view.addSubview(card)

            NSLayoutConstraint.activate([
                card.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                card.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
                card.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
                label.topAnchor.constraint(equalTo: card.topAnchor, constant: 24),
                label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -24),
                label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 18),
                label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -18)
            ])

            emptyCardContainer = card
            emptyCardBorderLayer = borderLayer
            updateEmptyCardBorderColor()

            registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
                self.updateEmptyCardBorderColor()
            }
        }

        private func updateEmptyCardBorderColor() {
            let resolvedBorder = DesignSystem.Colors.dynamicUIColor(\.border).resolvedColor(with: traitCollection)
            emptyCardBorderLayer?.strokeColor = resolvedBorder.cgColor
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
            if let card = emptyCardContainer, let borderLayer = emptyCardBorderLayer {
                borderLayer.frame = card.bounds
                borderLayer.path = UIBezierPath(
                    roundedRect: card.bounds.insetBy(dx: 0.5, dy: 0.5),
                    cornerRadius: DesignSystem.Radius.card
                ).cgPath
            }
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            if captureSession.isRunning {
                captureSession.stopRunning()
            }
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !didEmit,
                  let readable = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let stringValue = readable.stringValue else {
                return
            }
            didEmit = true
            captureSession.stopRunning()
            onCodeDetected?(stringValue)
        }
    }
}
