#if os(macOS)
import AppKit
import SwiftUI

/// A text style in a row: size, weight, and whether its figures keep one width.
public struct LookText: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: LookWeight
    public var digits: Bool

    public init(size: Double, weight: LookWeight, digits: Bool = false) {
        self.size = size
        self.weight = weight
        self.digits = digits
    }

    public var font: Font {
        let plain = Font.system(size: CGFloat(size), weight: weight.font)
        return digits ? plain.monospacedDigit() : plain
    }
}

/// The three weights the rows use.
public enum LookWeight: String, Codable, Sendable, Equatable {
    case regular, medium, semibold

    public var font: Font.Weight {
        switch self {
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        }
    }
}

/// The measures of one size of the slider. Row paths: `slider.regular`, `slider.compact`.
public struct SliderSizeLook: Codable, Sendable, Equatable {
    public var trackHeight: Double
    public var trackCornerRadius: Double
    /// Gap between the track and the fill: at the start, and above and below it.
    public var fillInset: Double
    public var fillCornerRadius: Double
    /// Least width the fill is drawn at. Zero draws it at its true width.
    public var fillMinWidth: Double
    public var thumbWidth: Double
    public var thumbHeight: Double
    public var thumbCornerRadius: Double
    public var controlHeight: Double
}

/// A two-stop top-to-bottom sheen laid over the fill.
public struct SliderSheenLook: Codable, Sendable, Equatable {
    public var top: LookColour
    public var bottom: LookColour
}

/// A handle made of a top-to-bottom gradient with its own shadow. Without it the handle is the shared button face.
public struct SliderGradientHandleLook: Codable, Sendable, Equatable {
    public var top: LookColour
    public var bottom: LookColour
    public var shadowColour: LookColour
    /// Blur radius and vertical offset; the radius is the pressed value while the handle is dragged.
    public var shadow: Stated<ShadowLook>
}

/// The caption and value text beside a slider. Row path: `slider.row`.
public struct SliderRowLook: Codable, Sendable, Equatable {
    public var spacing: Double
    public var sliderWidth: Double
    public var caption: LookText
    public var captionColour: LookColour
    public var value: LookText
    public var valueColour: LookColour
}

/// Every number and colour of the slider. Row path: `slider`.
public struct SliderRows: LookRows {
    public static var key: String { "slider" }
    public var regular: SliderSizeLook
    public var compact: SliderSizeLook
    public var track: LookColour
    public var trackBorder: LookColour?
    public var trackBorderWidth: Double
    /// Clips the track and its fill to the track's shape. It changes the edge anti-aliasing, so the apps differ.
    public var clipsTrack: Bool
    /// The active fill. A call's accent colour replaces it.
    public var fill: LookColour
    /// The fill while muted.
    public var mutedFill: LookColour
    /// The fill while disabled. Nil keeps the fill.
    public var disabledFill: LookColour?
    public var fillSheen: SliderSheenLook?
    /// How much shorter than the handle's centre the fill stops, in points.
    public var fillEndInset: Double
    /// The fill is drawn only when its width is above this.
    public var fillShowsAbove: Double
    /// Nil draws the handle as the shared button face.
    public var gradientHandle: SliderGradientHandleLook?
    /// Handle scale at rest, hovered, and while dragged.
    public var scale: Stated<Double>
    public var motion: AnimationLook
    public var disabledOpacity: Double
    /// The arrow-key step when the call names no step, as a share of the range.
    public var keyboardStepFraction: Double
    public var row: SliderRowLook
}

/// Pure pointer and value math for the slider. No look numbers in here.
public enum SliderMath {
    public static func normalized(value: Double, in range: ClosedRange<Double>) -> Double {
        let span = range.upperBound - range.lowerBound
        guard span.isFinite, span > 0, value.isFinite else { return 0 }
        return min(1.0, max(0.0, (value - range.lowerBound) / span))
    }

    public static func clamped(_ value: Double, in range: ClosedRange<Double>) -> Double {
        guard value.isFinite else { return range.lowerBound }
        return min(range.upperBound, max(range.lowerBound, value))
    }

    public static func value(
        forLocationX x: CGFloat,
        inWidth width: CGFloat,
        range: ClosedRange<Double>,
        thumbWidth: CGFloat,
        step: Double? = nil
    ) -> Double {
        let travel = max(1, width - thumbWidth)
        let fraction = min(1.0, max(0.0, Double((x - thumbWidth * 0.5) / travel)))
        let raw = range.lowerBound + fraction * (range.upperBound - range.lowerBound)
        if let step, step > 0 {
            let snapped = range.lowerBound + ((raw - range.lowerBound) / step).rounded() * step
            return clamped(snapped, in: range)
        }
        return clamped(raw, in: range)
    }

    public static func thumbOffsetX(normalized: Double, inWidth width: CGFloat, thumbWidth: CGFloat) -> CGFloat {
        let travel = max(0, width - thumbWidth)
        return CGFloat(min(1.0, max(0.0, normalized))) * travel
    }

    public static func fillWidth(normalized: Double, inWidth width: CGFloat, thumbWidth: CGFloat) -> CGFloat {
        let clampedNorm = min(1.0, max(0.0, normalized))
        guard clampedNorm > 0 else { return 0 }
        let thumbCenter = thumbOffsetX(normalized: clampedNorm, inWidth: width, thumbWidth: thumbWidth) + thumbWidth * 0.5
        return min(width, max(0, thumbCenter))
    }
}

/// AppKit pointer-capture view layered over the slider so dragging never moves the host window
/// and never leaves a focus ring stuck on it.
public final class ScreenLookSliderInteractionNSView: NSView {
    public var isSliderEnabled: Bool = true
    public var onDragBegan: ((CGFloat, CGFloat) -> Void)?
    public var onDragChanged: ((CGFloat, CGFloat) -> Void)?
    public var onDragEnded: ((CGFloat, CGFloat) -> Void)?
    public var onHoverChanged: ((Bool) -> Void)?

    private var isTrackingDrag = false
    private var trackingAreaRef: NSTrackingArea?

    public override var mouseDownCanMoveWindow: Bool { false }
    public override var acceptsFirstResponder: Bool { false }
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = trackingAreaRef {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingAreaRef = area
    }

    public override func mouseEntered(with event: NSEvent) {
        onHoverChanged?(true)
    }

    public override func mouseExited(with event: NSEvent) {
        onHoverChanged?(false)
    }

    public override func mouseDown(with event: NSEvent) {
        guard isSliderEnabled else { return }
        isTrackingDrag = true
        let localX = convert(event.locationInWindow, from: nil).x
        onDragBegan?(localX, bounds.width)
    }

    public override func mouseDragged(with event: NSEvent) {
        guard isSliderEnabled, isTrackingDrag else { return }
        let localX = convert(event.locationInWindow, from: nil).x
        onDragChanged?(localX, bounds.width)
    }

    public override func mouseUp(with event: NSEvent) {
        guard isTrackingDrag else { return }
        isTrackingDrag = false
        let localX = convert(event.locationInWindow, from: nil).x
        onDragEnded?(localX, bounds.width)
    }
}

private struct ScreenLookSliderInteractionOverlay: NSViewRepresentable {
    let isEnabled: Bool
    let onDragBegan: (CGFloat, CGFloat) -> Void
    let onDragChanged: (CGFloat, CGFloat) -> Void
    let onDragEnded: (CGFloat, CGFloat) -> Void
    let onHoverChanged: (Bool) -> Void

    func makeNSView(context: Context) -> ScreenLookSliderInteractionNSView {
        let view = ScreenLookSliderInteractionNSView(frame: .zero)
        configure(view)
        return view
    }

    func updateNSView(_ nsView: ScreenLookSliderInteractionNSView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: ScreenLookSliderInteractionNSView) {
        view.isSliderEnabled = isEnabled
        view.onDragBegan = onDragBegan
        view.onDragChanged = onDragChanged
        view.onDragEnded = onDragEnded
        view.onHoverChanged = onHoverChanged
    }
}

private extension View {
    /// Clips to the shape only when `on`.
    @ViewBuilder func clippedIf<S: Shape>(_ on: Bool, _ shape: S) -> some View {
        if on { clipShape(shape) } else { self }
    }
}

/// The slider drawn from its state alone: value, hover and drag are plain inputs, so a picture can set them.
public struct ScreenLookSliderFace: View {
    public var value: Double
    public var range: ClosedRange<Double>
    public var compact: Bool
    public var muted: Bool
    public var accentColor: Color?
    public var hovered: Bool
    public var dragging: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        value: Double,
        range: ClosedRange<Double> = 0...1,
        compact: Bool = false,
        muted: Bool = false,
        accentColor: Color? = nil,
        hovered: Bool = false,
        dragging: Bool = false
    ) {
        self.value = value
        self.range = range
        self.compact = compact
        self.muted = muted
        self.accentColor = accentColor
        self.hovered = hovered
        self.dragging = dragging
    }

    public var body: some View {
        let rows = look.rows(SliderRows.self)
        let size = compact ? rows.compact : rows.regular
        let norm = SliderMath.normalized(value: value, in: range)
        let trackH = CGFloat(size.trackHeight)
        let inset = CGFloat(size.fillInset)
        let thumbW = CGFloat(size.thumbWidth)
        let thumbH = CGFloat(size.thumbHeight)
        let thumbR = CGFloat(size.thumbCornerRadius)
        let controlH = CGFloat(size.controlHeight)
        let trackShape = RoundedRectangle(cornerRadius: CGFloat(size.trackCornerRadius), style: .continuous)
        let fillShape = RoundedRectangle(cornerRadius: CGFloat(size.fillCornerRadius), style: .continuous)
        let trackColour = look.colour(rows.track, scheme: scheme)
        let fillColour: Color = {
            if muted { return look.colour(rows.mutedFill, scheme: scheme) }
            if !isEnabled, let disabled = rows.disabledFill { return look.colour(disabled, scheme: scheme) }
            return accentColor ?? look.colour(rows.fill, scheme: scheme)
        }()
        let sheen = (!muted && isEnabled) ? rows.fillSheen : nil
        let motion = rows.motion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds)
        let shadow = rows.gradientHandle?.shadow.value(hovered: false, pressed: dragging)
        let clipsTrack = rows.clipsTrack

        GeometryReader { geo in
            let width = max(thumbW + 4, geo.size.width)
            let fillW = SliderMath.fillWidth(normalized: norm, inWidth: width, thumbWidth: thumbW)
            let thumbX = SliderMath.thumbOffsetX(normalized: norm, inWidth: width, thumbWidth: thumbW)

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    trackShape.fill(trackColour)

                    if fillW > CGFloat(rows.fillShowsAbove) {
                        ZStack {
                            fillShape.fill(fillColour)
                            if let sheen {
                                fillShape.fill(LinearGradient(
                                    colors: [look.colour(sheen.top, scheme: scheme), look.colour(sheen.bottom, scheme: scheme)],
                                    startPoint: .top,
                                    endPoint: .bottom
                                ))
                            }
                        }
                        .frame(
                            width: max(CGFloat(size.fillMinWidth), fillW - CGFloat(rows.fillEndInset)),
                            height: max(2, trackH - inset * 2)
                        )
                        .padding(.leading, inset)
                    }

                    if let border = rows.trackBorder {
                        trackShape.strokeBorder(look.colour(border, scheme: scheme), lineWidth: CGFloat(rows.trackBorderWidth))
                    }
                }
                .frame(width: width, height: trackH)
                .clippedIf(clipsTrack, trackShape)

                Group {
                    if let gradient = rows.gradientHandle, let shadow {
                        RoundedRectangle(cornerRadius: thumbR, style: .continuous)
                            .fill(LinearGradient(
                                colors: [look.colour(gradient.top, scheme: scheme), look.colour(gradient.bottom, scheme: scheme)],
                                startPoint: .top,
                                endPoint: .bottom
                            ))
                            .frame(width: thumbW, height: thumbH)
                            .shadow(
                                color: look.colour(gradient.shadowColour, scheme: scheme),
                                radius: CGFloat(shadow.radius),
                                x: 0,
                                y: CGFloat(shadow.y)
                            )
                    } else {
                        TactileButtonFace(primary: false, pressed: dragging, cornerRadius: thumbR)
                            .frame(width: thumbW, height: thumbH)
                    }
                }
                .scaleEffect(CGFloat(rows.scale.value(hovered: hovered, pressed: dragging)))
                .animation(motion, value: dragging)
                .animation(motion, value: hovered)
                .offset(x: thumbX)
            }
            .frame(width: width, height: controlH, alignment: .leading)
        }
        .frame(height: controlH)
        .opacity(isEnabled ? 1 : rows.disabledOpacity)
    }
}

/// The slider with its pointer, keyboard and VoiceOver behaviour. Use with a binding to its value.
public struct ScreenLookTactileSlider: View {
    @Binding public var value: Double
    public var range: ClosedRange<Double>
    public var step: Double?
    public var compact: Bool
    public var muted: Bool
    public var accentColor: Color?
    public var accessibilityLabel: String
    public var onEditingChanged: ((Bool) -> Void)?

    @State private var isDragging = false
    @State private var isHovered = false
    @Environment(\.macLook) private var look
    @Environment(\.isEnabled) private var isEnabled

    public init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0...1,
        step: Double? = nil,
        compact: Bool = false,
        muted: Bool = false,
        accentColor: Color? = nil,
        accessibilityLabel: String = "Slider",
        onEditingChanged: ((Bool) -> Void)? = nil
    ) {
        self._value = value
        self.range = range
        self.step = step
        self.compact = compact
        self.muted = muted
        self.accentColor = accentColor
        self.accessibilityLabel = accessibilityLabel
        self.onEditingChanged = onEditingChanged
    }

    private var size: SliderSizeLook {
        let rows = look.rows(SliderRows.self)
        return compact ? rows.compact : rows.regular
    }

    private func apply(_ locationX: CGFloat, width: CGFloat) {
        let thumbW = CGFloat(size.thumbWidth)
        let next = SliderMath.value(
            forLocationX: locationX,
            inWidth: max(thumbW + 4, width),
            range: range,
            thumbWidth: thumbW,
            step: step
        )
        if abs(next - value) > 0.0001 {
            value = next
        }
    }

    private func nudge(_ direction: Double) {
        let span = range.upperBound - range.lowerBound
        let increment: Double
        if let step, step > 0 {
            increment = step
        } else {
            increment = span * look.rows(SliderRows.self).keyboardStepFraction
        }
        value = SliderMath.clamped(value + direction * increment, in: range)
    }

    public var body: some View {
        let norm = SliderMath.normalized(value: value, in: range)

        ScreenLookSliderFace(
            value: value,
            range: range,
            compact: compact,
            muted: muted,
            accentColor: accentColor,
            hovered: isHovered,
            dragging: isDragging
        )
        .overlay {
            // The pointer layer is an AppKit view that draws nothing; without a running app (headless picture proofs)
            // it is left out, because an image renderer would draw it as a placeholder.
            if let app = NSApp, app.activationPolicy() != .prohibited {
                ScreenLookSliderInteractionOverlay(
                    isEnabled: isEnabled,
                    onDragBegan: { x, viewWidth in
                        guard isEnabled else { return }
                        if !isDragging {
                            isDragging = true
                            onEditingChanged?(true)
                        }
                        apply(x, width: viewWidth)
                    },
                    onDragChanged: { x, viewWidth in
                        guard isEnabled else { return }
                        apply(x, width: viewWidth)
                    },
                    onDragEnded: { x, viewWidth in
                        guard isEnabled else { return }
                        apply(x, width: viewWidth)
                        if isDragging {
                            isDragging = false
                            onEditingChanged?(false)
                        }
                    },
                    onHoverChanged: { over in
                        isHovered = over
                    }
                )
            }
        }
        .focusEffectDisabled()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(Int((norm * 100).rounded()))%")
        .accessibilityAdjustableAction { direction in
            guard isEnabled else { return }
            switch direction {
            case .increment: nudge(1)
            case .decrement: nudge(-1)
            @unknown default: break
            }
        }
    }
}

/// A slider with its caption at each end and its value after it. The caller adds any title and wrapper.
public struct ScreenLookSliderRow: View {
    @Binding public var value: Double
    public var range: ClosedRange<Double>
    public var minLabel: String
    public var maxLabel: String
    public var valueText: String?
    public var sliderWidth: CGFloat?
    public var accessibilityLabel: String

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(
        value: Binding<Double>,
        in range: ClosedRange<Double> = 0...1,
        minLabel: String,
        maxLabel: String,
        valueText: String? = nil,
        sliderWidth: CGFloat? = nil,
        accessibilityLabel: String
    ) {
        self._value = value
        self.range = range
        self.minLabel = minLabel
        self.maxLabel = maxLabel
        self.valueText = valueText
        self.sliderWidth = sliderWidth
        self.accessibilityLabel = accessibilityLabel
    }

    public var body: some View {
        let row = look.rows(SliderRows.self).row
        HStack(spacing: CGFloat(row.spacing)) {
            Text(minLabel)
                .font(row.caption.font)
                .foregroundStyle(look.colour(row.captionColour, scheme: scheme))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            ScreenLookTactileSlider(value: $value, in: range, accessibilityLabel: accessibilityLabel)
                .frame(width: sliderWidth ?? CGFloat(row.sliderWidth))

            Text(maxLabel)
                .font(row.caption.font)
                .foregroundStyle(look.colour(row.captionColour, scheme: scheme))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)

            if let valueText, !valueText.isEmpty {
                Text(valueText)
                    .font(row.value.font)
                    .foregroundStyle(look.colour(row.valueColour, scheme: scheme))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}
#endif
