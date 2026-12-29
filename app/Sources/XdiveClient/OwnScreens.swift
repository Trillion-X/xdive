import AppKit
import CoreImage
import CoreVideo
import SwiftUI
import XdiveCore

/// One of the screens in front of you, as a live picture for your own eyes. It goes from macOS straight to the layer that shows
/// it: nothing copies it, keeps it or sends it.
@MainActor
public final class OwnScreen: ObservableObject, Identifiable {
    public nonisolated let id: CGDirectDisplayID
    /// Where it stands, in the points all screens share.
    public nonisolated let frame: CGRect
    /// There is something to see.
    @Published public private(set) var isSeen = false
    /// There won't be: nobody may look, or this screen is gone.
    public private(set) var isBlank = false
    /// Once it is clear which of the two.
    public var onSeen: (() -> Void)?
    /// Every view that shows it has a layer of its own, so one may come before the other has gone.
    private let layers = NSHashTable<CALayer>.weakObjects()
    private var contents: Any?
    /// Ours until the next one is shown, so macOS never draws over what you look at.
    private var picture: CVPixelBuffer?

    public init(id: CGDirectDisplayID, frame: CGRect) {
        (self.id, self.frame) = (id, frame)
    }

    fileprivate func newLayer() -> CALayer {
        let layer = CALayer()
        layer.contentsGravity = .resize
        layer.minificationFilter = .trilinear
        layer.contents = contents
        layers.add(layer)
        return layer
    }

    public func show(_ picture: CVPixelBuffer) {
        (self.picture, isBlank) = (picture, false)
        contents = CVPixelBufferGetIOSurface(picture)?.takeUnretainedValue() ?? still()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers.allObjects { layer.contents = contents }
        CATransaction.commit()
        guard !isSeen else { return }
        isSeen = true
        onSeen?()
    }

    fileprivate func staysBlank() {
        // What stood there last would look like now.
        (picture, contents, isBlank, isSeen) = (nil, nil, true, false)
        for layer in layers.allObjects { layer.contents = nil }
        onSeen?()
    }

    /// What stands on it now, or on this part of it, in the points all screens share.
    public func still(of part: CGRect? = nil) -> CGImage? {
        guard let all = picture.map({ CIImage(cvPixelBuffer: $0) }) else { return nil }
        guard let part else { return Self.drawing.createCGImage(all, from: all.extent) }
        // A picture counts from below.
        let size = all.extent.width / max(1, frame.width)
        let there = CGRect(x: (part.minX - frame.minX) * size, y: (frame.maxY - part.maxY) * size, width: part.width * size, height: part.height * size)
        return Self.drawing.createCGImage(all, from: there.integral.intersection(all.extent))
    }

    /// The light it throws on what is around it: its colours, soft. The strong ones count most, so a white page doesn't wash the
    /// others out. `soft`: how far a colour reaches, against how wide the screen is. `grey`: how much a place without colour counts.
    public func light(soft: Double, grey: Double) async -> CGImage? {
        guard let picture else { return nil }
        nonisolated(unsafe) let all = CIImage(cvPixelBuffer: picture)
        return await Task.detached(priority: .userInitiated) { Self.light(of: all, soft: soft, grey: Float(grey)) }.value
    }

    private nonisolated static let drawing = CIContext(options: [.cacheIntermediates: false])

    private nonisolated static func light(of picture: CIImage, soft: Double, grey: Float) -> CGImage? {
        guard let colours = CGColorSpace(name: CGColorSpace.sRGB), picture.extent.width >= 1, picture.extent.height >= 1 else { return nil }
        let wide = 40, scale = CGFloat(wide) / picture.extent.width, high = max(1, Int((picture.extent.height * scale).rounded()))
        let frame = CGRect(x: 0, y: 0, width: wide, height: high), bigger = 16
        var dots = [Float](repeating: 0, count: wide * high * 4)
        drawing.render(picture.applyingFilter("CILanczosScaleTransform", parameters: [kCIInputScaleKey: scale]).clampedToExtent(),
                       toBitmap: &dots, rowBytes: wide * 16, bounds: frame, format: .RGBAf, colorSpace: colours)
        for dot in stride(from: 0, to: dots.count, by: 4) {
            let (red, green, blue) = (dots[dot], dots[dot + 1], dots[dot + 2])
            let counts = grey + max(red, green, blue) - min(red, green, blue)
            (dots[dot], dots[dot + 1], dots[dot + 2], dots[dot + 3]) = (red * counts, green * counts, blue * counts, counts)
        }
        // How much a dot counts is its opacity here, so the blur weighs them by itself.
        let weighed = dots.withUnsafeBytes { CIImage(bitmapData: Data($0), bytesPerRow: wide * 16, size: frame.size, format: .RGBAf, colorSpace: colours) }
        let whole = CGRect(x: 0, y: 0, width: wide * bigger, height: high * bigger)
        let light = weighed.clampedToExtent().applyingGaussianBlur(sigma: Double(wide) * soft).cropped(to: frame.insetBy(dx: -4, dy: -4))
            .applyingFilter("CIBicubicScaleTransform", parameters: [kCIInputScaleKey: bigger, "inputB": 1, "inputC": 0])
            .unpremultiplyingAlpha().settingAlphaOne(in: whole).cropped(to: whole)
        return drawing.createCGImage(light, from: whole, format: .RGBA16, colorSpace: colours)
    }
}

/// All your screens, while you stand back from them.
@MainActor
public final class OwnScreens: ObservableObject {
    /// The longest edge in pixels, and how many pictures a second.
    public typealias Care = (edge: Int, fps: Int)
    /// Shows one screen until the token stops, or says that it ended by itself. Nil: it can't be shown. Tests have their own.
    public typealias Show = @Sendable (CGDirectDisplayID, Care, @escaping @Sendable (CVPixelBuffer) -> Void, @escaping @Sendable () -> Void) async -> ActorSurfaceStreamToken?

    /// The one you stepped back from comes first.
    @Published public private(set) var all: [OwnScreen] = []
    /// One of them ended by itself or never began, so they have to be opened again.
    public private(set) var hasEnded = false
    private let show: Show
    private var running: [ActorSurfaceStreamToken] = []
    private var round = 0

    public init(show: @escaping Show = OwnScreens.capture) { self.show = show }

    public func open(_ screens: [OwnScreen], near: Care, far: Care) {
        close()
        all = screens
        let round = round
        for screen in screens {
            Task {
                let token = await show(screen.id, screen === screens.first ? near : far, { picture in
                    nonisolated(unsafe) let picture = picture
                    Task { @MainActor in screen.show(picture) }
                }, { [weak self] in
                    Task { @MainActor in if let self, self.round == round { self.hasEnded = true } }
                })
                guard self.round == round else { return token?.stop() ?? () }
                if let token { running.append(token) } else {
                    objectWillChange.send()
                    screen.staysBlank()
                    hasEnded = true
                }
            }
        }
    }

    public func close() {
        round += 1
        running.forEach { $0.stop() }
        (running, all, hasEnded) = ([], [], false)
    }

    /// The Mac slept, or somebody else used it: what they show may be from before.
    public func areOld() { if !all.isEmpty { hasEnded = true } }

    public static let capture: Show = { screen, care, picture, ended in
        await ScreenCaptureKitSurfaceBackend.shared.startOwnScreen(screen, maxEdgePx: care.edge, maxFPS: care.fps, onBuffer: picture, onEnded: ended)
    }
}

/// The picture of one of your screens, with everybody's cursors and marks where they are on the screen itself.
public struct OwnScreenPicture: View {
    @ObservedObject private var screen: OwnScreen
    private let cursors: LiveCursors
    private let marks: LiveMarks
    /// How big a cursor is, against its size on the screen.
    private let figure: CGFloat
    @Environment(\.livingAvatarStatic) private var isStill

    public init(_ screen: OwnScreen, cursors: LiveCursors, marks: LiveMarks, figure: CGFloat) {
        (self.screen, self.cursors, self.marks, self.figure) = (screen, cursors, marks, figure)
    }

    public var body: some View {
        GeometryReader { place in
            let scale = place.size.width / max(1, screen.frame.width)
            ZStack(alignment: .topLeading) {
                if isStill, let still = screen.still() { Image(decorative: still, scale: 1).resizable() } else { Showing(screen: screen) }
                LiveMarksView(marks: marks, screen: screen.frame, isPicture: true)
                    .frame(width: screen.frame.width, height: screen.frame.height)
                    .scaleEffect(scale, anchor: .topLeading)
                    .frame(width: place.size.width, height: place.size.height, alignment: .topLeading)
                CursorsOnPicture(cursors: cursors, screen: screen.frame, figure: figure)
            }
        }
    }

    private struct Showing: NSViewRepresentable {
        let screen: OwnScreen
        func makeNSView(context: Context) -> NSView {
            let view = NSView()
            view.layer = screen.newLayer()
            view.wantsLayer = true
            return view
        }
        func updateNSView(_ view: NSView, context: Context) {}
    }
}
