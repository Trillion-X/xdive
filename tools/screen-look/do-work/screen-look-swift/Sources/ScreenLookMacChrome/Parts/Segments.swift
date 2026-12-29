#if os(macOS)
import AppKit
import SwiftUI

/// A label's weights: one while unselected, one while selected.
public struct SegmentTextLook: Codable, Sendable, Equatable {
    public var size: Double
    public var weight: LookWeight
    public var selectedWeight: LookWeight
}

/// Every number and colour of the segmented control. Row path: `segments`.
public struct SegmentsRows: LookRows {
    public static var key: String { "segments" }
    /// The track that holds the segments.
    public var trackHeight: Double
    public var trackInset: Double
    public var trackSpacing: Double
    public var trackCornerRadius: Double
    public var trackFill: LookColour
    public var trackBorder: LookColour
    public var trackBorderWidth: Double
    /// A segment's own height and corner, inside the track.
    public var segmentHeight: Double
    public var segmentCornerRadius: Double
    public var segmentHoverFill: LookColour
    /// Text of a segment with no symbol, and of one with a symbol.
    public var label: SegmentTextLook
    public var labelWithSymbol: SegmentTextLook
    public var symbolSize: Double
    public var symbolSpacing: Double
    /// Text colour of an unselected segment, and of the selected one.
    public var ink: LookColour
    public var selectedInk: LookColour
    public var disabledInk: LookColour
    /// Ring drawn while the control holds the keyboard.
    public var focusStroke: LookColour
    public var focusStrokeWidth: Double
    public var disabledOpacity: Double
    public var motion: AnimationLook
}

/// One segment: its value, its words, an optional symbol and tooltip, and whether it can be chosen.
public struct SegmentOption<Selection: Hashable> {
    public var value: Selection
    public var label: String
    public var symbol: String?
    public var tooltip: String?
    public var isEnabled: Bool

    public init(value: Selection, label: String, symbol: String? = nil, tooltip: String? = nil, isEnabled: Bool = true) {
        self.value = value
        self.label = label
        self.symbol = symbol
        self.tooltip = tooltip
        self.isEnabled = isEnabled
    }
}

/// Which segment the arrow keys move to.
public enum SegmentChoice {
    /// The next enabled index one step away from `current` (−1 or +1), or nil when there is none. Does not wrap.
    public static func next(from current: Int?, step: Int, enabled: [Bool]) -> Int? {
        var index = (current ?? (step > 0 ? -1 : enabled.count)) + step
        while index >= 0, index < enabled.count {
            if enabled[index] { return index }
            index += step
        }
        return nil
    }
}

/// Decides when a segmented control's keyboard focus ring should be drawn.
/// Opening a window or clicking a segment hands AppKit's automatic first responder to the control without
/// keyboard navigation; the ring appears only for deliberate keyboard navigation or VoiceOver.
public enum SegmentFocusPolicy {
    public static func shouldShowFocusRing(
        focused: Bool,
        eventType: NSEvent.EventType?,
        isVoiceOverEnabled: Bool = false
    ) -> Bool {
        guard focused else { return false }
        if isVoiceOverEnabled { return true }
        return eventType == .keyDown
    }
}

/// A row of segments on a recessed track: one is chosen at a time. Arrow keys move the choice while it has focus.
public struct ScreenLookSegmentedControl<Selection: Hashable>: View {
    @Binding public var selection: Selection
    public var options: [SegmentOption<Selection>]
    /// Put before each label for VoiceOver ("Mode: Guide"). Empty speaks the label alone.
    public var accessibilityLabel: String

    @State private var hoveredIndex: Int?
    @State private var showsFocusRing = false
    @FocusState private var focused: Bool
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(selection: Binding<Selection>, options: [SegmentOption<Selection>], accessibilityLabel: String = "") {
        self._selection = selection
        self.options = options
        self.accessibilityLabel = accessibilityLabel
    }

    /// Plain (value, label) pairs, for callers that have no symbol, tooltip or disabled segment.
    public init(selection: Binding<Selection>, options: [(value: Selection, label: String)], accessibilityLabel: String = "") {
        self.init(
            selection: selection,
            options: options.map { SegmentOption(value: $0.value, label: $0.label) },
            accessibilityLabel: accessibilityLabel
        )
    }

    private var selectedIndex: Int? {
        options.firstIndex { $0.value == selection }
    }

    private func move(_ step: Int) -> KeyPress.Result {
        guard let index = SegmentChoice.next(from: selectedIndex, step: step, enabled: options.map(\.isEnabled)) else {
            return .ignored
        }
        let rows = look.rows(SegmentsRows.self)
        withAnimation(rows.motion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds)) {
            selection = options[index].value
        }
        return .handled
    }

    public var body: some View {
        let rows = look.rows(SegmentsRows.self)
        let motion = rows.motion.animation(reduceMotion: reduceMotion, reducedSeconds: look.rows(MotionRows.self).reducedSeconds)
        let trackShape = RoundedRectangle(cornerRadius: CGFloat(rows.trackCornerRadius), style: .continuous)
        let segmentShape = RoundedRectangle(cornerRadius: CGFloat(rows.segmentCornerRadius), style: .continuous)

        HStack(spacing: CGFloat(rows.trackSpacing)) {
            ForEach(Array(options.enumerated()), id: \.offset) { index, option in
                segment(index: index, option: option, rows: rows, shape: segmentShape, motion: motion)
            }
        }
        .padding(CGFloat(rows.trackInset))
        .frame(height: CGFloat(rows.trackHeight))
        .background(trackShape.fill(look.colour(rows.trackFill, scheme: scheme)))
        .overlay(trackShape.strokeBorder(look.colour(rows.trackBorder, scheme: scheme), lineWidth: CGFloat(rows.trackBorderWidth)))
        .overlay {
            if focused && showsFocusRing {
                trackShape.strokeBorder(look.colour(rows.focusStroke, scheme: scheme), lineWidth: CGFloat(rows.focusStrokeWidth))
            }
        }
        .opacity(isEnabled ? 1 : rows.disabledOpacity)
        .animation(motion, value: selectedIndex)
        .focusable()
        .focused($focused)
        .focusEffectDisabled()
        .onChange(of: focused) { _, now in
            showsFocusRing = SegmentFocusPolicy.shouldShowFocusRing(
                focused: now,
                eventType: NSApp.currentEvent?.type,
                isVoiceOverEnabled: NSWorkspace.shared.isVoiceOverEnabled
            )
        }
        .onKeyPress(.leftArrow) {
            showsFocusRing = true
            return move(-1)
        }
        .onKeyPress(.rightArrow) {
            showsFocusRing = true
            return move(1)
        }
    }

    private func segment(
        index: Int,
        option: SegmentOption<Selection>,
        rows: SegmentsRows,
        shape: RoundedRectangle,
        motion: Animation?
    ) -> some View {
        let isSelected = selectedIndex == index
        let isHovered = hoveredIndex == index
        let canChoose = option.isEnabled && isEnabled
        let labelLook = option.symbol == nil ? rows.label : rows.labelWithSymbol
        let inkColour: Color = option.isEnabled
            ? look.colour(isSelected ? rows.selectedInk : rows.ink, scheme: scheme)
            : look.colour(rows.disabledInk, scheme: scheme)
        let spokenLabel = accessibilityLabel.isEmpty ? option.label : "\(accessibilityLabel): \(option.label)"

        return Button {
            guard option.isEnabled else { return }
            showsFocusRing = false
            withAnimation(motion) {
                selection = option.value
            }
        } label: {
            HStack(spacing: CGFloat(rows.symbolSpacing)) {
                if let symbol = option.symbol {
                    Image(systemName: symbol)
                        .font(.system(size: CGFloat(rows.symbolSize), weight: (isSelected ? labelLook.selectedWeight : labelLook.weight).font))
                }
                Text(option.label)
                    .font(.system(
                        size: CGFloat(labelLook.size),
                        weight: (isSelected ? labelLook.selectedWeight : labelLook.weight).font
                    ))
                    .lineLimit(1)
            }
            .foregroundStyle(inkColour)
            .frame(maxWidth: .infinity)
            .frame(height: CGFloat(rows.segmentHeight))
            .background {
                if isSelected {
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: CGFloat(rows.segmentCornerRadius))
                } else if isHovered && canChoose {
                    shape.fill(look.colour(rows.segmentHoverFill, scheme: scheme))
                }
            }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .disabled(!option.isEnabled)
        .onHover { over in
            hoveredIndex = over ? index : (hoveredIndex == index ? nil : hoveredIndex)
        }
        .tooltip(option.tooltip, visibleLabel: option.label)
        .accessibilityLabel(spokenLabel)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
#endif
