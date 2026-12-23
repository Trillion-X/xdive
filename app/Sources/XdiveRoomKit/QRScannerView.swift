import SwiftUI
#if os(iOS)
import AVFoundation
import UIKit
#endif

/// Native QR scanner sheet using `AVCaptureSession` + `AVCaptureMetadataOutput` (`.qr`) on iOS.
/// Scans room links (`https://join.goxdive.com/r/...#t=...&k=...` or `xdive://...`), fires haptic feedback,
/// and invokes `onScanned` once before closing. Styled strictly via `XdiveLookTokens`.
public struct QRScannerView: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.dismiss) private var dismiss

    public var onScanned: (String) -> Void
    public var onCancel: (() -> Void)?

    #if os(iOS)
    @ViewState private var cameraState: QRScannerAvailability = .checking
    #endif

    public init(onScanned: @escaping (String) -> Void, onCancel: (() -> Void)? = nil) {
        self.onScanned = onScanned
        self.onCancel = onCancel
    }

    public var body: some View {
        ZStack {
            look.backgroundColor.ignoresSafeArea()

            #if os(iOS)
            switch cameraState {
            case .authorized:
                QRScannerRepresentable(
                    onScanned: { code in
                        onScanned(code)
                        dismiss()
                    },
                    onUnavailable: {
                        cameraState = .unavailable
                    }
                )
                .ignoresSafeArea()

                RoundedRectangle(cornerRadius: look.radiusOuter, style: .continuous)
                    .stroke(look.brandAccentColor, lineWidth: 2)
                    .frame(width: 240, height: 240)
                    .allowsHitTesting(false)

            case .denied:
                fallbackMessage(
                    symbol: "camera.fill",
                    title: "Camera access is off",
                    detail: "Turn on Camera access for this app in Settings, or go back and paste your room link."
                )

            case .unavailable:
                fallbackMessage(
                    symbol: "qrcode.viewfinder",
                    title: "Camera unavailable",
                    detail: "No camera input is available on this device. Copy your room link from your Mac and tap Paste Room Link."
                )

            case .checking:
                VStack(spacing: look.spacingMD) {
                    Image(systemName: "qrcode.viewfinder")
                        .font(look.font(.symbol(36)))
                        .foregroundStyle(look.inkSecondaryColor)
                    Text("Opening camera...")
                        .font(look.font(.callout))
                        .foregroundStyle(look.inkSecondaryColor)
                }
            }
            #else
            fallbackMessage(
                symbol: "qrcode.viewfinder",
                title: "Scan on iPhone",
                detail: "Open this room on your iPhone to scan your Mac's QR code."
            )
            #endif

            VStack {
                HStack {
                    Text("Scan Mac QR")
                        .font(look.font(.title))
                        .foregroundStyle(look.inkColor)
                    Spacer()
                    Button {
                        onCancel?()
                        dismiss()
                    } label: {
                        Text("Close")
                            .font(look.font(.callout, weight: .semibold))
                            .foregroundStyle(look.inkColor)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 36)
                            .background(look.surfaceOverlayColor, in: Capsule())
                            .overlay(Capsule().stroke(look.hairlineColor, lineWidth: 1))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, look.spacingLG)
                .padding(.top, look.spacingLG)

                Spacer()

                Text("Open your Mac app, click Share, and point the camera at the QR code.")
                    .font(look.font(.callout))
                    .foregroundStyle(look.inkColor)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, look.spacingLG)
                    .padding(.vertical, look.spacingMD)
                    .background(look.surfaceOverlayColor, in: RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: look.radiusInner, style: .continuous)
                            .stroke(look.hairlineColor, lineWidth: 1)
                    )
                    .padding(.horizontal, look.spacingLG)
                    .padding(.bottom, look.spacingLG)
            }
        }
        #if os(iOS)
        .task {
            let status = AVCaptureDevice.authorizationStatus(for: .video)
            switch status {
            case .authorized:
                cameraState = AVCaptureDevice.default(for: .video) == nil ? .unavailable : .authorized
            case .notDetermined:
                let granted = await AVCaptureDevice.requestAccess(for: .video)
                if granted {
                    cameraState = AVCaptureDevice.default(for: .video) == nil ? .unavailable : .authorized
                } else {
                    cameraState = .denied
                }
            case .denied, .restricted:
                cameraState = .denied
            @unknown default:
                cameraState = .denied
            }
        }
        #endif
    }

    private func fallbackMessage(symbol: String, title: String, detail: String) -> some View {
        VStack(spacing: look.spacingMD) {
            Image(systemName: symbol)
                .font(look.font(.symbol(36)))
                .foregroundStyle(look.inkSecondaryColor)
            Text(title)
                .font(look.font(.title))
                .foregroundStyle(look.inkColor)
            Text(detail)
                .font(look.font(.callout))
                .foregroundStyle(look.inkSecondaryColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
        }
    }
}

#if os(iOS)
private enum QRScannerAvailability {
    case checking
    case authorized
    case denied
    case unavailable
}

private struct QRScannerRepresentable: UIViewControllerRepresentable {
    var onScanned: (String) -> Void
    var onUnavailable: () -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onScanned = onScanned
        controller.onUnavailable = onUnavailable
        return controller
    }

    func updateUIViewController(_ uiViewController: QRScannerController, context: Context) {
        uiViewController.onScanned = onScanned
        uiViewController.onUnavailable = onUnavailable
    }
}

private final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onScanned: ((String) -> Void)?
    var onUnavailable: (() -> Void)?

    private let captureSession = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "ai.xdive.room.qr-scanner")
    private var previewLayer: AVCaptureVideoPreviewLayer?
    private var hasConfiguredSession = false
    private var hasDeliveredCode = false

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        configureCaptureSession()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        previewLayer?.frame = view.bounds
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard hasConfiguredSession else { return }
        sessionQueue.async { [weak self] in
            guard let self, !self.captureSession.isRunning, !self.hasDeliveredCode else { return }
            self.captureSession.startRunning()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        sessionQueue.async { [weak self] in
            guard let self, self.captureSession.isRunning else { return }
            self.captureSession.stopRunning()
        }
    }

    private func configureCaptureSession() {
        guard let device = AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              captureSession.canAddInput(input) else {
            DispatchQueue.main.async { [weak self] in
                self?.onUnavailable?()
            }
            return
        }

        captureSession.beginConfiguration()
        captureSession.addInput(input)

        let metadataOutput = AVCaptureMetadataOutput()
        guard captureSession.canAddOutput(metadataOutput) else {
            captureSession.commitConfiguration()
            DispatchQueue.main.async { [weak self] in
                self?.onUnavailable?()
            }
            return
        }
        captureSession.addOutput(metadataOutput)
        metadataOutput.setMetadataObjectsDelegate(self, queue: DispatchQueue.main)
        if metadataOutput.availableMetadataObjectTypes.contains(.qr) {
            metadataOutput.metadataObjectTypes = [.qr]
        }
        captureSession.commitConfiguration()

        let layer = AVCaptureVideoPreviewLayer(session: captureSession)
        layer.videoGravity = .resizeAspectFill
        layer.frame = view.bounds
        view.layer.addSublayer(layer)
        previewLayer = layer
        hasConfiguredSession = true

        sessionQueue.async { [weak self] in
            self?.captureSession.startRunning()
        }
    }

    func metadataOutput(
        _ output: AVCaptureMetadataOutput,
        didOutput metadataObjects: [AVMetadataObject],
        from connection: AVCaptureConnection
    ) {
        guard !hasDeliveredCode,
              let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
              let raw = object.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return
        }

        let lower = raw.lowercased()
        let looksLikeRoomLink = lower.hasPrefix("https://")
            || lower.hasPrefix("http://")
            || lower.hasPrefix("xdive://")
            || lower.contains("#t=")
        guard looksLikeRoomLink else { return }

        hasDeliveredCode = true
        let feedback = UINotificationFeedbackGenerator()
        feedback.notificationOccurred(.success)

        sessionQueue.async { [weak self] in
            self?.captureSession.stopRunning()
        }
        onScanned?(raw)
    }
}
#endif
