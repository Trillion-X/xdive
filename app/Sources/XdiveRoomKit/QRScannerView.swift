#if os(iOS)
@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The camera that looks for a room's code. It runs only while somebody looks through it.
@MainActor
final class RoomCamera: NSObject, ObservableObject {
    enum State: Equatable { case unasked, looking, refused, none }
    struct Found: Equatable { let words: String; let corners: [CGPoint] }

    @Published private(set) var state: State
    @Published private(set) var found: Found?
    let session = AVCaptureSession()
    private let line = DispatchQueue(label: "ai.xdive.room.camera")
    fileprivate weak var layer: AVCaptureVideoPreviewLayer?
    private var isSetUp = false
    private var forgetting: Task<Void, Never>?

    override init() {
        state = Self.now
        super.init()
    }

    private static var now: State {
        guard AVCaptureDevice.default(for: .video) != nil else { return .none }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .looking
        case .notDetermined: return .unasked
        default: return .refused
        }
    }

    /// Starts looking if the person already let it. It never asks by itself.
    func wake() {
        state = Self.now
        if state == .looking { start() }
    }

    func ask() async {
        _ = await AVCaptureDevice.requestAccess(for: .video)
        wake()
    }

    func sleep() {
        let session = session
        line.async { if session.isRunning { session.stopRunning() } }
    }

    private func start() {
        let session = session
        if !isSetUp {
            isSetUp = true
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { state = .none; return }
            let codes = AVCaptureMetadataOutput()
            session.beginConfiguration()
            session.addInput(input)
            if session.canAddOutput(codes) {
                session.addOutput(codes)
                codes.setMetadataObjectsDelegate(self, queue: .main)
                if codes.availableMetadataObjectTypes.contains(.qr) { codes.metadataObjectTypes = [.qr] }
            }
            session.commitConfiguration()
        }
        line.async { if !session.isRunning { session.startRunning() } }
    }

    fileprivate func see(_ words: String, _ corners: [CGPoint]) {
        found = Found(words: words, corners: corners)
        // A code that leaves the picture lets the marks go home.
        forgetting?.cancel()
        forgetting = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 700_000_000)
            if !Task.isCancelled { self?.found = nil }
        }
    }
}

extension RoomCamera: AVCaptureMetadataOutputObjectsDelegate {
    nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        MainActor.assumeIsolated {
            guard let code = objects.first as? AVMetadataMachineReadableCodeObject, let words = code.stringValue,
                  let here = layer?.transformedMetadataObject(for: code) as? AVMetadataMachineReadableCodeObject else { return }
            see(words, here.corners)
        }
    }
}

/// What the camera sees, in a window of its own, with four marks that breathe and then close on the code they find.
struct QRScannerView: View {
    @ObservedObject var camera: RoomCamera
    let side: CGFloat
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill
    @ViewState private var breath = false

    var body: some View {
        let inset: CGFloat = breath ? 34 : 42
        let home = [CGPoint(x: inset, y: inset), CGPoint(x: inset, y: side - inset), CGPoint(x: side - inset, y: side - inset), CGPoint(x: side - inset, y: inset)]
        let corners = camera.found.flatMap { $0.corners.count == 4 ? $0.corners : nil } ?? home
        Lens(camera: camera)
            .frame(width: side, height: side)
            .overlay { CodeMarks(corners: corners).stroke(camera.found == nil ? look.inkOnDarkSurfaceColor : look.successColor, style: StrokeStyle(lineWidth: 5, lineCap: .round, lineJoin: .round)) }
            .clipShape(RoundedRectangle(cornerRadius: 40, style: .continuous))
            .animation(.room(isStill, 0.34, 0.7), value: camera.found)
            .onAppear { if !isStill { withAnimation(.easeInOut(duration: 1.6).repeatForever(autoreverses: true)) { breath = true } } }
            .accessibilityElement()
            .accessibilityLabel("Camera")
    }

    private struct Lens: UIViewRepresentable {
        let camera: RoomCamera
        final class Glass: UIView {
            override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
            var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        }
        func makeUIView(context: Context) -> Glass {
            let glass = Glass()
            glass.preview.session = camera.session
            glass.preview.videoGravity = .resizeAspectFill
            camera.layer = glass.preview
            return glass
        }
        func updateUIView(_ glass: Glass, context: Context) {}
    }
}

/// Four corners, in order around, that move to any four places.
struct CodeMarks: Shape {
    private var places: [CGFloat]

    init(corners: [CGPoint]) { places = corners.flatMap { [$0.x, $0.y] } }

    var animatableData: Numbers {
        get { Numbers(places) }
        set { places = newValue.each }
    }

    func path(in rect: CGRect) -> Path {
        let corners = stride(from: 0, to: places.count - 1, by: 2).map { CGPoint(x: places[$0], y: places[$0 + 1]) }
        return Path { path in
            for index in corners.indices {
                let here = corners[index], before = corners[(index + corners.count - 1) % corners.count], after = corners[(index + 1) % corners.count]
                func toward(_ other: CGPoint) -> CGPoint { CGPoint(x: here.x + (other.x - here.x) * 0.2, y: here.y + (other.y - here.y) * 0.2) }
                path.move(to: toward(before))
                path.addArc(tangent1End: here, tangent2End: toward(after), radius: 14)
                path.addLine(to: toward(after))
            }
        }
    }

    struct Numbers: VectorArithmetic {
        var each: [CGFloat]
        init(_ each: [CGFloat]) { self.each = each }
        static var zero: Numbers { Numbers([]) }
        private static func both(_ one: Numbers, _ other: Numbers, _ how: (CGFloat, CGFloat) -> CGFloat) -> Numbers {
            Numbers((0..<max(one.each.count, other.each.count)).map { how($0 < one.each.count ? one.each[$0] : 0, $0 < other.each.count ? other.each[$0] : 0) })
        }
        static func + (one: Numbers, other: Numbers) -> Numbers { both(one, other, +) }
        static func - (one: Numbers, other: Numbers) -> Numbers { both(one, other, -) }
        mutating func scale(by factor: Double) { each = each.map { $0 * factor } }
        var magnitudeSquared: Double { each.reduce(0) { $0 + Double($1 * $1) } }
    }
}
#endif
