import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI

// MARK: - Trillion Tooltip Policy & Placement Math

/// Pure policy rules ported directly from Trillion's canonical `Tooltip.tsx` & `title-tooltips.tsx`.
public enum XdiveTooltipPolicy {
    /// Initial hover dwell delay in milliseconds (calm — never flashes on quick mouse pass-through).
    public static let defaultInitialDelayMs: Int = 450
    /// Moving between adjacent controls within this window opens the next tooltip immediately.
    public static let defaultWarmWindowMs: Int = 400
    /// Maximum readable tooltip width (matching Trillion `maxWidth: 320px`).
    public static let maxWidth: CGFloat = 320
    /// Vertical offset from the trigger control (matching `TOOLTIP_PLACEMENT.offset = 6`).
    public static let preferredOffset: CGFloat = 6
    /// Screen edge collision padding (matching `TOOLTIP_PLACEMENT.collisionPadding = 8`).
    public static let collisionPadding: CGFloat = 8
    /// Cold-open pre-scale matching transitions-ds `--scale-small: 0.98`.
    public static var preScale: CGFloat { Theme.Motion.surfacePreScaleTooltip }

    /// Normalizes whitespace and case for `titleRepeatsLabel` comparison.
    public static func normalized(_ text: String) -> String {
        text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    /// True when the tooltip label adds nothing beyond what the trigger already visibly shows
    /// (with no keyboard shortcut to add value) — exact port of Trillion's `titleRepeatsLabel`.
    public static func titleRepeatsLabel(
        visibleTriggerLabel: String?,
        tooltipLabel: String?,
        shortcut: String? = nil
    ) -> Bool {
        let wanted = normalized(tooltipLabel ?? "")
        if wanted.isEmpty { return true }
        if let shortcut, !normalized(shortcut).isEmpty {
            return false
        }
        guard let visibleTriggerLabel else { return false }
        let shown = normalized(visibleTriggerLabel)
        return !shown.isEmpty && shown.contains(wanted)
    }
}

/// Pure, deterministic Quartz <-> AppKit placement calculator matching Trillion `TOOLTIP_PLACEMENT`:
/// - Opens **ABOVE** its trigger by default (`offset: 6pt`) so the pointer never covers it.
/// - Flips **below** only when there is no room above within `collisionPadding` (`8pt`).
/// - Shifts horizontally to stay strictly inside `visibleFrameQuartz` with `collisionPadding`.
public struct XdiveTooltipPlacement: Equatable, Sendable {
    public static let shadowHorizontal: CGFloat = 14
    public static let shadowTop: CGFloat = 10
    public static let shadowBottom: CGFloat = 18

    /// Visual tooltip card frame in Quartz global coordinates (origin top-left).
    public let cardFrameQuartz: CGRect
    /// Transparent click-through `NSPanel` frame in AppKit global screen coordinates (origin bottom-left).
    public let panelFrameAppKit: CGRect
    /// `true` when placed above the trigger (default); `false` when flipped below due to top edge collision.
    public let placedAbove: Bool

    public static func compute(
        cardSize: CGSize,
        anchorQuartzRect: CGRect,
        visibleFrameQuartz: CGRect,
        mainDisplayHeight: CGFloat,
        offset: CGFloat = XdiveTooltipPolicy.preferredOffset,
        collisionPadding: CGFloat = XdiveTooltipPolicy.collisionPadding,
        pointerQuartzPoint: CGPoint? = nil
    ) -> XdiveTooltipPlacement {
        let minX = visibleFrameQuartz.minX + collisionPadding
        let maxX = visibleFrameQuartz.maxX - collisionPadding - cardSize.width
        let rawX = (anchorQuartzRect.midX - cardSize.width * 0.5).rounded()
        var clampedX = minX <= maxX ? min(max(rawX, minX), maxX) : visibleFrameQuartz.minX

        let minY = visibleFrameQuartz.minY + collisionPadding
        let maxY = visibleFrameQuartz.maxY - collisionPadding - cardSize.height
        let aboveY = (anchorQuartzRect.minY - offset - cardSize.height).rounded()
        let belowY = (anchorQuartzRect.maxY + offset).rounded()

        let placedAbove: Bool
        var chosenY: CGFloat
        if aboveY >= minY {
            placedAbove = true
            chosenY = min(maxY, aboveY)
        } else if belowY <= maxY {
            placedAbove = false
            chosenY = max(minY, belowY)
        } else {
            // Neither side has full room; prefer whichever side has more clearance and clamp inside screen.
            let spaceAbove = anchorQuartzRect.minY - visibleFrameQuartz.minY
            let spaceBelow = visibleFrameQuartz.maxY - anchorQuartzRect.maxY
            placedAbove = spaceAbove >= spaceBelow
            let target = placedAbove ? aboveY : belowY
            chosenY = minY <= maxY ? min(max(target, minY), maxY) : visibleFrameQuartz.minY
        }

        // Cursor-aware collision avoidance: when flipped below near the top edge (e.g. menu-bar
        // popover header icons), a macOS pointer cursor extends ~20pt below its hotspot. Prefer
        // dodging horizontally past the pointer footprint so the tooltip neither sits under the
        // cursor nor drops straight down over the Coordinator bar below the header row.
        if let pointer = pointerQuartzPoint {
            let cursorFootprint = CGRect(x: pointer.x - 4, y: pointer.y - 2, width: 18, height: 22)
            let initialCard = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
            if initialCard.intersects(cursorFootprint) {
                if !placedAbove {
                    let leftOfCursorX = floor(cursorFootprint.minX - 6 - cardSize.width)
                    let rightOfCursorX = ceil(cursorFootprint.maxX + 6)
                    let clearBelowY = ceil(cursorFootprint.maxY + 4)
                    if leftOfCursorX >= minX {
                        clampedX = leftOfCursorX
                        chosenY = min(maxY, max(minY, round(anchorQuartzRect.minY + (anchorQuartzRect.height - cardSize.height) * 0.5)))
                    } else if rightOfCursorX <= maxX {
                        clampedX = rightOfCursorX
                        chosenY = min(maxY, max(minY, round(anchorQuartzRect.minY + (anchorQuartzRect.height - cardSize.height) * 0.5)))
                    } else if clearBelowY <= maxY {
                        chosenY = clearBelowY
                    }
                } else {
                    let clearAboveY = floor(cursorFootprint.minY - 4 - cardSize.height)
                    if clearAboveY >= minY {
                        chosenY = clearAboveY
                    }
                }
            }
        }

        let cardQuartz = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
        let panelQuartz = CGRect(
            x: cardQuartz.minX - shadowHorizontal,
            y: cardQuartz.minY - shadowTop,
            width: cardQuartz.width + shadowHorizontal * 2,
            height: cardQuartz.height + shadowTop + shadowBottom
        )
        let panelAppKit = CGRect(
            x: panelQuartz.minX,
            y: mainDisplayHeight - panelQuartz.maxY,
            width: panelQuartz.width,
            height: panelQuartz.height
        )
        return XdiveTooltipPlacement(
            cardFrameQuartz: cardQuartz,
            panelFrameAppKit: panelAppKit,
            placedAbove: placedAbove
        )
    }
}

// MARK: - Canonical On-Brand Glass Tooltip View (`XdiveTooltip`)

/// Crisp keyboard shortcut keycap matching Trillion's `Kbd` component inside `Tooltip.tsx`.
public struct XdiveTooltipKbd: View {
    public let text: String
    @Environment(\.colorScheme) private var colorScheme

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 4, style: .continuous)
        let fill = colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055)
        let border = colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.12)

        Text(text)
            .font(.system(size: 10, weight: .semibold).monospaced())
            .foregroundStyle(Theme.Palette.ink2)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(border, lineWidth: 0.5))
    }
}

/// Canonical on-brand native Swift glass tooltip card matching Trillion `Tooltip.tsx`:
/// `10×6pt` inner padding, `8pt` continuous corners, `maxWidth: 320`,
/// `11.5pt` crisp label, optional `XdiveTooltipKbd` shortcut badge, `0.5pt` hairline border, and soft native shadow.
public struct XdiveTooltip: View {
    public static let horizontalPadding: CGFloat = 10
    public static let verticalPadding: CGFloat = 6
    public static let cornerRadius: CGFloat = 8

    public let label: String
    public var shortcut: String?

    @Environment(\.colorScheme) private var colorScheme

    public init(_ label: String, shortcut: String? = nil) {
        self.label = label
        self.shortcut = shortcut
    }

    private var surfaceFill: Color {
        colorScheme == .dark ? Color(red: 0.09, green: 0.09, blue: 0.10) : Color.white
    }

    private var borderStroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.11)
    }

    /// Single-line width needed for `label` + optional `shortcut` + horizontal padding,
    /// capped at `XdiveTooltipPolicy.maxWidth`. Giving SwiftUI a concrete width when text
    /// wraps guarantees `Text` wraps onto multiple lines instead of squeezing vertical padding
    /// inside `NSHostingView` or `ImageRenderer`.
    public static func preferredWidth(for label: String, shortcut: String?) -> CGFloat? {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let textW = ceil((label as NSString).size(withAttributes: [.font: font]).width)
        let shortcutW: CGFloat = shortcut.flatMap { raw -> CGFloat? in
            let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !s.isEmpty else { return nil }
            let sFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
            let sw = ceil((s as NSString).size(withAttributes: [.font: sFont]).width)
            return sw + 10 + 8 // keycap padding + HStack spacing
        } ?? 0
        let total = textW + shortcutW + horizontalPadding * 2 + 2
        return total > XdiveTooltipPolicy.maxWidth ? XdiveTooltipPolicy.maxWidth : nil
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
        let trimmedShortcut = shortcut?.trimmingCharacters(in: .whitespacesAndNewlines)
        let wrappedWidth = Self.preferredWidth(for: label, shortcut: trimmedShortcut)

        HStack(alignment: .center, spacing: 8) {
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Theme.Palette.ink)
                .lineSpacing(2)
                .lineLimit(10)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)

            if let trimmedShortcut, !trimmedShortcut.isEmpty {
                XdiveTooltipKbd(trimmedShortcut)
            }
        }
        .padding(.horizontal, Self.horizontalPadding)
        .padding(.vertical, Self.verticalPadding)
        .frame(width: wrappedWidth, alignment: .leading)
        .frame(maxWidth: XdiveTooltipPolicy.maxWidth, alignment: .leading)
        .fixedSize(horizontal: wrappedWidth == nil, vertical: true)
        .background {
            ZStack(alignment: .top) {
                shape.fill(surfaceFill)
                LinearGradient(
                    colors: [
                        Color.clear,
                        colorScheme == .dark ? Color.white.opacity(0.15) : Color.white.opacity(0.90),
                        Color.clear,
                    ],
                    startPoint: .leading,
                    endPoint: .trailing
                )
                .frame(height: 0.75)
                .padding(.horizontal, 10)
                .allowsHitTesting(false)
            }
            .clipShape(shape)
        }
        .overlay(shape.strokeBorder(borderStroke, lineWidth: 0.5))
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.42 : 0.14), radius: 10, y: 4)
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.24 : 0.06), radius: 2, y: 1)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Singleton Warm-Window Tooltip Controller & Click-Through Floating Panel

/// Observable state backing `XdiveTooltipController`.
public final class XdiveTooltipState: ObservableObject {
    @Published public var ownerID: String?
    @Published public var label: String = ""
    @Published public var shortcut: String?
    @Published public var placedAbove: Bool = true
    @Published public var isPresented: Bool = false
    @Published public var visualVisible: Bool = false
    @Published public var isWarmSwitch: Bool = false

    public init() {}

    public func reset() {
        isPresented = false
        visualVisible = false
        isWarmSwitch = false
        ownerID = nil
        label = ""
        shortcut = nil
        placedAbove = true
    }
}

final class XdiveTooltipPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 3)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        ignoresMouseEvents = true
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = .readOnly
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct XdiveTooltipCardSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

private struct XdiveTooltipHostView: View {
    @ObservedObject var state: XdiveTooltipState
    let onCardSizeChange: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let reduced = reduceMotion || Theme.Motion.reduce
        let hiddenYOffset: CGFloat = reduced ? 0 : (state.placedAbove ? 3 : -3)
        let hiddenScale: CGFloat = reduced ? 1.0 : XdiveTooltipPolicy.preScale
        let activeAnimation: Animation = (state.isWarmSwitch || !state.visualVisible)
            ? Theme.Motion.tooltipExit
            : Theme.Motion.tooltipEnter

        Group {
            if state.isPresented, !state.label.isEmpty {
                XdiveTooltip(state.label, shortcut: state.shortcut)
                    .background(GeometryReader { g in
                        Color.clear.preference(key: XdiveTooltipCardSizeKey.self, value: g.size)
                    })
                    .scaleEffect(state.visualVisible ? 1.0 : hiddenScale, anchor: state.placedAbove ? .bottom : .top)
                    .offset(y: state.visualVisible ? 0 : hiddenYOffset)
                    .opacity(state.visualVisible ? 1.0 : 0.0)
                    .animation(activeAnimation, value: state.visualVisible)
                    .padding(.top, XdiveTooltipPlacement.shadowTop)
                    .padding(.bottom, XdiveTooltipPlacement.shadowBottom)
                    .padding(.horizontal, XdiveTooltipPlacement.shadowHorizontal)
            }
        }
        .onPreferenceChange(XdiveTooltipCardSizeKey.self) { size in
            guard size.width > 4, size.height > 4 else { return }
            onCardSizeChange(size)
        }
    }
}

/// Single-instance-per-app (and unit-testable) tooltip coordinator implementing:
/// - `450ms` initial hover delay (zero noise on quick mouse pass-through)
/// - `400ms` warm-window instant switch between adjacent controls
/// - `titleRepeatsLabel` suppression
/// - Click-through floating `NSPanel` positioned above its trigger
/// - Automatic dismissal on click, Escape, or pointer exit.
@MainActor
public final class XdiveTooltipController: ObservableObject {
    public static let shared = XdiveTooltipController()

    public let state = XdiveTooltipState()
    public var initialDelayMs: Int
    public var warmWindowMs: Int
    /// Injectable clock (epoch ms) for deterministic unit tests of warm-window transitions.
    public var nowMs: () -> Int64

    private var panel: XdiveTooltipPanel?
    private var anchorRect: CGRect?
    private var lastCardSize = CGSize(width: 140, height: 32)
    private var pendingOwnerID: String?
    private var showTask: Task<Void, Never>?
    private var dismissAnimationTask: Task<Void, Never>?
    private var lastClosedAtMs: Int64 = 0
    private var localMonitor: Any?

    public var isPresented: Bool { state.isPresented }

    public init(
        initialDelayMs: Int = XdiveTooltipPolicy.defaultInitialDelayMs,
        warmWindowMs: Int = XdiveTooltipPolicy.defaultWarmWindowMs,
        nowMs: @escaping () -> Int64 = { Int64(Date().timeIntervalSinceReferenceDate * 1000) }
    ) {
        self.initialDelayMs = initialDelayMs
        self.warmWindowMs = warmWindowMs
        self.nowMs = nowMs
    }

    deinit {
        showTask?.cancel()
        dismissAnimationTask?.cancel()
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
        }
    }

    /// True when the last tooltip closed within `warmWindowMs` (adjacent control opens immediately).
    public var isWarm: Bool {
        if state.isPresented { return true }
        guard lastClosedAtMs > 0 else { return false }
        let elapsed = nowMs() - lastClosedAtMs
        return elapsed >= 0 && elapsed < Int64(max(0, warmWindowMs))
    }

    /// Begins hovering a control. Suppresses tooltips that repeat the trigger's own visible label.
    public func beginHover(
        ownerID: String,
        label: String?,
        shortcut: String? = nil,
        visibleTriggerLabel: String? = nil,
        anchorRect: CGRect?,
        openPanelWindow: Bool = true
    ) {
        guard !XdiveTooltipPolicy.titleRepeatsLabel(
            visibleTriggerLabel: visibleTriggerLabel,
            tooltipLabel: label,
            shortcut: shortcut
        ), let rawLabel = label else {
            if pendingOwnerID == ownerID || state.ownerID == ownerID {
                dismiss(recordWarmTimestamp: false)
            }
            return
        }

        let trimmedLabel = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedLabel.isEmpty else { return }

        dismissAnimationTask?.cancel()
        dismissAnimationTask = nil
        showTask?.cancel()
        showTask = nil
        pendingOwnerID = ownerID

        let warm = isWarm
        let delay = warm ? 0 : max(0, initialDelayMs)
        if delay == 0 {
            presentNow(
                ownerID: ownerID,
                label: trimmedLabel,
                shortcut: shortcut,
                anchorRect: anchorRect,
                openPanelWindow: openPanelWindow,
                isWarmSwitch: warm
            )
            return
        }

        showTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(delay))
            guard let self, !Task.isCancelled, self.pendingOwnerID == ownerID else { return }
            self.presentNow(
                ownerID: ownerID,
                label: trimmedLabel,
                shortcut: shortcut,
                anchorRect: anchorRect,
                openPanelWindow: openPanelWindow,
                isWarmSwitch: false
            )
        }
    }

    /// Ends hover for `ownerID`, recording the warm-window timestamp when a visible tooltip closes.
    public func endHover(ownerID: String) {
        if pendingOwnerID == ownerID {
            pendingOwnerID = nil
            showTask?.cancel()
            showTask = nil
        }
        guard state.isPresented, state.ownerID == ownerID else { return }
        dismiss(recordWarmTimestamp: true)
    }

    /// Immediately dismisses any visible or pending tooltip.
    public func dismiss(recordWarmTimestamp: Bool = false) {
        let wasVisible = state.isPresented
        pendingOwnerID = nil
        showTask?.cancel()
        showTask = nil
        dismissAnimationTask?.cancel()
        dismissAnimationTask = nil
        removeMonitor()

        if wasVisible && recordWarmTimestamp {
            lastClosedAtMs = nowMs()
        }

        if let p = panel {
            p.orderOut(nil)
            panel = nil
        }
        anchorRect = nil
        state.reset()
    }

    private func presentNow(
        ownerID: String,
        label: String,
        shortcut: String?,
        anchorRect: CGRect?,
        openPanelWindow: Bool,
        isWarmSwitch: Bool = false
    ) {
        let estimate = Self.estimatedSize(label: label, shortcut: shortcut)
        self.lastCardSize = estimate
        self.anchorRect = anchorRect

        state.ownerID = ownerID
        state.label = label
        state.shortcut = shortcut
        state.isWarmSwitch = isWarmSwitch
        state.isPresented = true

        if openPanelWindow, let anchorRect {
            showOrUpdatePanel(anchorRect: anchorRect)
            installDismissMonitor()
        }

        if isWarmSwitch {
            state.visualVisible = true
        } else if !state.visualVisible {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.state.isPresented, self.state.ownerID == ownerID else { return }
                self.state.visualVisible = true
            }
        }
    }

    private func showOrUpdatePanel(anchorRect: CGRect) {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }

        let mainH = CGDisplayBounds(CGMainDisplayID()).height
        let appKitPt = CGPoint(x: anchorRect.midX, y: mainH - anchorRect.midY)
        let screen = screens.first(where: { $0.frame.contains(appKitPt) }) ?? screens[0]
        let vf = screen.visibleFrame
        let visibleQuartz = CGRect(
            x: vf.minX,
            y: mainH - vf.maxY,
            width: vf.width,
            height: vf.height
        )

        let mouseAppKit = NSEvent.mouseLocation
        let pointerQuartz = CGPoint(x: mouseAppKit.x, y: mainH - mouseAppKit.y)

        let placement = XdiveTooltipPlacement.compute(
            cardSize: lastCardSize,
            anchorQuartzRect: anchorRect,
            visibleFrameQuartz: visibleQuartz,
            mainDisplayHeight: mainH,
            pointerQuartzPoint: pointerQuartz
        )
        state.placedAbove = placement.placedAbove

        if let existing = panel {
            existing.setFrame(placement.panelFrameAppKit, display: true)
            existing.orderFront(nil)
            return
        }

        let p = XdiveTooltipPanel(contentRect: placement.panelFrameAppKit)
        let hostView = XdiveTooltipHostView(
            state: state,
            onCardSizeChange: { [weak self] measured in
                self?.reposition(cardSize: measured)
            }
        )
        let hosting = NSHostingView(rootView: hostView)
        hosting.frame = CGRect(origin: .zero, size: placement.panelFrameAppKit.size)
        hosting.autoresizingMask = [.width, .height]
        hosting.layoutSubtreeIfNeeded()
        let fitted = hosting.fittingSize
        let measuredCard = CGSize(
            width: min(XdiveTooltipPolicy.maxWidth, max(lastCardSize.width, ceil(fitted.width - XdiveTooltipPlacement.shadowHorizontal * 2))),
            height: max(lastCardSize.height, ceil(fitted.height - (XdiveTooltipPlacement.shadowTop + XdiveTooltipPlacement.shadowBottom)))
        )
        if abs(measuredCard.width - lastCardSize.width) > 0.5 || abs(measuredCard.height - lastCardSize.height) > 0.5 {
            lastCardSize = measuredCard
            let refined = XdiveTooltipPlacement.compute(
                cardSize: measuredCard,
                anchorQuartzRect: anchorRect,
                visibleFrameQuartz: visibleQuartz,
                mainDisplayHeight: mainH,
                pointerQuartzPoint: pointerQuartz
            )
            state.placedAbove = refined.placedAbove
            p.setFrame(refined.panelFrameAppKit, display: false)
            hosting.frame = CGRect(origin: .zero, size: refined.panelFrameAppKit.size)
        }
        p.contentView = hosting
        p.orderFront(nil)
        self.panel = p
    }

    private func reposition(cardSize: CGSize) {
        let dw = abs(cardSize.width - lastCardSize.width)
        let dh = abs(cardSize.height - lastCardSize.height)
        guard dw > 0.5 || dh > 0.5 else { return }
        lastCardSize = cardSize
        guard let anchorRect, panel != nil else { return }
        showOrUpdatePanel(anchorRect: anchorRect)
    }

    private func installDismissMonitor() {
        guard localMonitor == nil else { return }
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
            guard let self, self.isPresented else { return event }
            if event.type == .keyDown && event.keyCode != 53 {
                return event
            }
            self.dismiss(recordWarmTimestamp: false)
            return event
        }
    }

    private func removeMonitor() {
        if let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }

    private static func estimatedSize(label: String, shortcut: String?) -> CGSize {
        let font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        let para = NSMutableParagraphStyle()
        para.lineSpacing = 2
        let hPad = XdiveTooltip.horizontalPadding * 2
        let vPad = XdiveTooltip.verticalPadding * 2
        let shortcutW: CGFloat = shortcut.map { s in
            let sFont = NSFont.monospacedSystemFont(ofSize: 10, weight: .semibold)
            let sw = (s as NSString).size(withAttributes: [.font: sFont]).width
            return ceil(sw) + 18
        } ?? 0
        let maxTextW = XdiveTooltipPolicy.maxWidth - hPad - shortcutW
        let rect = (label as NSString).boundingRect(
            with: CGSize(width: max(60, maxTextW), height: 240),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font, .paragraphStyle: para]
        )
        let w = min(XdiveTooltipPolicy.maxWidth, ceil(rect.width) + hPad + shortcutW + 4)
        let h = max(28, ceil(rect.height) + vPad + 4)
        return CGSize(width: w, height: h)
    }
}

// MARK: - Drop-In SwiftUI Modifier (`.xdiveTooltip(_:shortcut:)`)

private struct XdiveTooltipModifier: ViewModifier {
    let label: String?
    let shortcut: String?
    let visibleTriggerLabel: String?

    @ViewState private var ownerID = UUID().uuidString
    @ViewState private var anchorBox = ActorHoverAnchorBox()
    @Environment(\.livingAvatarStatic) private var avatarStatic

    func body(content: Content) -> some View {
        content
            .background {
                if !avatarStatic {
                    ActorHoverAnchorRepresentable(box: anchorBox)
                        .allowsHitTesting(false)
                }
            }
            .onHover { isInside in
                guard !avatarStatic else { return }
                if isInside {
                    XdiveTooltipController.shared.beginHover(
                        ownerID: ownerID,
                        label: label,
                        shortcut: shortcut,
                        visibleTriggerLabel: visibleTriggerLabel,
                        anchorRect: anchorBox.quartzScreenRect()
                    )
                } else {
                    XdiveTooltipController.shared.endHover(ownerID: ownerID)
                }
            }
            .onDisappear {
                XdiveTooltipController.shared.endHover(ownerID: ownerID)
            }
    }
}

public extension View {
    /// Drop-in on-brand replacement for raw macOS `.help(...)` tooltips.
    /// Renders a click-through native glass tooltip above its trigger with Trillion's
    /// `450ms` initial delay, `400ms` warm-window switching, optional `Kbd` shortcut badge,
    /// and automatic `titleRepeatsLabel` suppression.
    func xdiveTooltip(
        _ label: String?,
        shortcut: String? = nil,
        visibleTriggerLabel: String? = nil
    ) -> some View {
        modifier(
            XdiveTooltipModifier(
                label: label,
                shortcut: shortcut,
                visibleTriggerLabel: visibleTriggerLabel
            )
        )
    }
}
