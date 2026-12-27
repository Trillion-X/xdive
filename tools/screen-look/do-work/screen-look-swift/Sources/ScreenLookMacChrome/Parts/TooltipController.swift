import AppKit
import Combine
import SwiftUI

/// Where a tooltip card goes. Two rules, chosen by the `tooltip` rows:
/// - a flat card (no `arrow` row) opens above its control, goes below when there is no room, and keeps clear of the pointer;
/// - a card with an arrow goes beside its control first (left, then right), then above, then below, and points at the control.
/// Coordinates: the card and the screen in Quartz (origin top-left, as the window server uses); the panel in AppKit (origin bottom-left).
public struct TooltipPlacement: Equatable, Sendable {
    /// The card in Quartz coordinates.
    public let cardFrame: CGRect
    /// The click-through panel in AppKit coordinates, large enough for the card's shadow.
    public let panelFrame: CGRect
    /// True when the card sits above its control.
    public let placedAbove: Bool
    /// The edge the arrow sits on, or nil for a flat card.
    public let arrowEdge: Edge?
    /// Along the arrow's edge, from the card's start (its left for top and bottom, its top for left and right).
    public let arrowOffset: CGFloat?

    public static func compute(
        cardSize: CGSize,
        anchor: CGRect,
        visibleFrame: CGRect,
        mainDisplayHeight: CGFloat,
        rows: TooltipLook,
        pointer: CGPoint? = nil
    ) -> TooltipPlacement {
        if let arrow = rows.arrow {
            return beside(cardSize: cardSize, anchor: anchor, visible: visibleFrame, mainHeight: mainDisplayHeight, rows: rows, arrow: arrow)
        }
        return flat(cardSize: cardSize, anchor: anchor, visible: visibleFrame, mainHeight: mainDisplayHeight, rows: rows.placement, pointer: pointer)
    }

    private static func flat(
        cardSize: CGSize,
        anchor: CGRect,
        visible: CGRect,
        mainHeight: CGFloat,
        rows: TooltipPlacementRows,
        pointer: CGPoint?
    ) -> TooltipPlacement {
        let padding = CGFloat(rows.collisionPadding)
        let minX = visible.minX + padding
        let maxX = visible.maxX - padding - cardSize.width
        var clampedX = minX <= maxX ? min(max((anchor.midX - cardSize.width * 0.5).rounded(), minX), maxX) : visible.minX

        let minY = visible.minY + padding
        let maxY = visible.maxY - padding - cardSize.height
        let aboveY = (anchor.minY - CGFloat(rows.offset) - cardSize.height).rounded()
        let belowY = (anchor.maxY + CGFloat(rows.offset)).rounded()

        let placedAbove: Bool
        var chosenY: CGFloat
        if aboveY >= minY {
            placedAbove = true
            chosenY = min(maxY, aboveY)
        } else if belowY <= maxY {
            placedAbove = false
            chosenY = max(minY, belowY)
        } else {
            placedAbove = anchor.minY - visible.minY >= visible.maxY - anchor.maxY
            let target = placedAbove ? aboveY : belowY
            chosenY = minY <= maxY ? min(max(target, minY), maxY) : visible.minY
        }

        // A pointer cursor reaches about 20 pt below its hotspot. When the card would sit under it, move the card past the cursor.
        if let pointer {
            let side = CGFloat(rows.pointerSideGap)
            let clearance = CGFloat(rows.pointerClearance)
            let footprint = CGRect(
                x: pointer.x + CGFloat(rows.pointerX), y: pointer.y + CGFloat(rows.pointerY),
                width: CGFloat(rows.pointerWidth), height: CGFloat(rows.pointerHeight)
            )
            if CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height).intersects(footprint) {
                if !placedAbove {
                    let left = floor(footprint.minX - side - cardSize.width)
                    let right = ceil(footprint.maxX + side)
                    let beside = min(maxY, max(minY, round(anchor.minY + (anchor.height - cardSize.height) * 0.5)))
                    if left >= minX {
                        clampedX = left
                        chosenY = beside
                    } else if right <= maxX {
                        clampedX = right
                        chosenY = beside
                    } else if ceil(footprint.maxY + clearance) <= maxY {
                        chosenY = ceil(footprint.maxY + clearance)
                    }
                } else {
                    let clearAbove = floor(footprint.minY - clearance - cardSize.height)
                    if clearAbove >= minY { chosenY = clearAbove }
                }
            }
        }

        let card = CGRect(x: clampedX, y: chosenY, width: cardSize.width, height: cardSize.height)
        return TooltipPlacement(
            cardFrame: card,
            panelFrame: panel(card: card, shadowHorizontal: CGFloat(rows.shadowHorizontal), top: CGFloat(rows.shadowTop), bottom: CGFloat(rows.shadowBottom), mainHeight: mainHeight),
            placedAbove: placedAbove,
            arrowEdge: nil,
            arrowOffset: nil
        )
    }

    private static func beside(
        cardSize: CGSize,
        anchor: CGRect,
        visible: CGRect,
        mainHeight: CGFloat,
        rows: TooltipLook,
        arrow: TooltipArrowRows
    ) -> TooltipPlacement {
        let shadowH = CGFloat(rows.placement.shadowHorizontal)
        let top = CGFloat(rows.placement.shadowTop)
        let bottom = CGFloat(rows.placement.shadowBottom)
        let gap = CGFloat(arrow.gap)
        let side = CGFloat(arrow.sideMargin)
        let aboveMargin = CGFloat(arrow.aboveMargin)
        let clamp = CGFloat(arrow.clampMargin)
        let panelWidth = cardSize.width + shadowH * 2
        let panelHeight = cardSize.height + top + bottom

        let edge: Edge
        let cardX: CGFloat
        let cardY: CGFloat
        let offset: CGFloat
        if anchor.minX - cardSize.width - gap >= visible.minX + side {
            let panelTop = min(max(anchor.midY - panelHeight * 0.5, visible.minY + clamp), visible.maxY - panelHeight - clamp)
            edge = .trailing
            cardX = anchor.minX - gap - cardSize.width
            cardY = panelTop + top
            offset = anchor.midY - cardY
        } else if anchor.maxX + cardSize.width + gap <= visible.maxX - side {
            let panelTop = min(max(anchor.midY - panelHeight * 0.5, visible.minY + clamp), visible.maxY - panelHeight - clamp)
            edge = .leading
            cardX = anchor.maxX + gap
            cardY = panelTop + top
            offset = anchor.midY - cardY
        } else {
            let panelLeft = min(max(anchor.midX - panelWidth * 0.5, visible.minX + clamp), visible.maxX - panelWidth - clamp)
            cardX = panelLeft + shadowH
            offset = anchor.midX - cardX
            if anchor.minY - cardSize.height - gap >= visible.minY + aboveMargin {
                edge = .bottom
                cardY = anchor.minY - gap - cardSize.height
            } else {
                edge = .top
                cardY = min(anchor.maxY + gap, visible.maxY - clamp - panelHeight + top)
            }
        }

        let card = CGRect(x: cardX, y: cardY, width: cardSize.width, height: cardSize.height)
        return TooltipPlacement(
            cardFrame: card,
            panelFrame: panel(card: card, shadowHorizontal: shadowH, top: top, bottom: bottom, mainHeight: mainHeight),
            placedAbove: edge == .bottom,
            arrowEdge: edge,
            arrowOffset: offset
        )
    }

    /// The panel's frame in AppKit coordinates: the card with the shadow's room around it. Its origin is rounded.
    private static func panel(card: CGRect, shadowHorizontal: CGFloat, top: CGFloat, bottom: CGFloat, mainHeight: CGFloat) -> CGRect {
        let quartz = CGRect(
            x: (card.minX - shadowHorizontal).rounded(),
            y: (card.minY - top).rounded(),
            width: card.width + shadowHorizontal * 2,
            height: card.height + top + bottom
        )
        return CGRect(x: quartz.minX, y: mainHeight - quartz.maxY, width: quartz.width, height: quartz.height)
    }
}

/// The screen a tooltip is placed on, in Quartz coordinates. `pointer` is the cursor, when there is one.
public struct TooltipScreen: Equatable, Sendable {
    public var visibleFrame: CGRect
    public var mainHeight: CGFloat
    public var pointer: CGPoint?

    public init(visibleFrame: CGRect, mainHeight: CGFloat, pointer: CGPoint? = nil) {
        self.visibleFrame = visibleFrame
        self.mainHeight = mainHeight
        self.pointer = pointer
    }

    /// The screen that holds `anchor` (Quartz), or nil when there is no screen.
    @MainActor
    public static func holding(_ anchor: CGRect) -> TooltipScreen? {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return nil }
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let point = CGPoint(x: anchor.midX, y: mainHeight - anchor.midY)
        let screen = screens.first(where: { $0.frame.contains(point) }) ?? screens[0]
        let visible = screen.visibleFrame
        let mouse = NSEvent.mouseLocation
        return TooltipScreen(
            visibleFrame: CGRect(x: visible.minX, y: mainHeight - visible.maxY, width: visible.width, height: visible.height),
            mainHeight: mainHeight,
            pointer: CGPoint(x: mouse.x, y: mainHeight - mouse.y)
        )
    }
}

/// Compact windows can reserve their contents while a tooltip is up.
@MainActor public protocol TooltipBoundary {
    func tooltipAnchor(_ control: CGRect) -> CGRect
}

/// Where a hovered control is on screen, in Quartz coordinates, and its window's sharing. The `.tooltip` modifier reads it.
@MainActor
public final class TooltipAnchor {
    weak var view: NSView?

    public init() {}

    public func quartzRect() -> CGRect? {
        guard let view, let window = view.window else { return nil }
        let screen = window.convertToScreen(view.convert(view.bounds, to: nil))
        let mainHeight = CGDisplayBounds(CGMainDisplayID()).height
        let control = CGRect(x: screen.minX, y: mainHeight - screen.maxY, width: screen.width, height: screen.height)
        return (window as? TooltipBoundary)?.tooltipAnchor(control) ?? control
    }

    public func sharingType() -> NSWindow.SharingType? {
        view?.window?.sharingType
    }

    /// The layer its window floats on.
    public func layer() -> Int? {
        view?.window?.level.rawValue
    }
}

/// An invisible view that tells the tooltip where its control is.
struct TooltipAnchorView: NSViewRepresentable {
    let anchor: TooltipAnchor

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        anchor.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        anchor.view = view
    }
}

/// Shared state of the one tooltip on screen.
@MainActor
public final class TooltipState: ObservableObject {
    @Published public var content: TooltipContent?
    @Published public var ownerID: String?
    @Published public var placedAbove = true
    @Published public var visualVisible = false
    @Published public var isWarmSwitch = false
}

/// What closes a tooltip at once. A key other than Escape does not close it.
public enum TooltipDismissal: Equatable, Sendable {
    case press
    case scroll
    case escape
    case otherKey
    case windowClosed
    case appLostFocus
}

/// The clock the controller reads and waits on. The app uses `.system`; tests pass a clock they move by hand.
public struct TooltipClock {
    /// Milliseconds since an arbitrary start.
    public var nowMs: () -> Int64
    /// Runs `work` after `ms` milliseconds on the main actor. The result cancels the wait.
    public var after: (_ ms: Int, _ work: @escaping @MainActor () -> Void) -> (() -> Void)

    public init(nowMs: @escaping () -> Int64, after: @escaping (_ ms: Int, _ work: @escaping @MainActor () -> Void) -> (() -> Void)) {
        self.nowMs = nowMs
        self.after = after
    }

    public static let system = TooltipClock(
        nowMs: { Int64(Date().timeIntervalSinceReferenceDate * 1000) },
        after: { ms, work in
            let task = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(max(0, ms)))
                if !Task.isCancelled { work() }
            }
            return { task.cancel() }
        }
    )
}

/// The panel the card floats in. Tests replace it with a recorder. The surface reports what closes the card.
@MainActor
public protocol TooltipSurface: AnyObject {
    /// Shows the card's panel at `panelFrame` (AppKit), with the window sharing the control has, when the rows say so.
    func show(panelFrame: CGRect, sharing: NSWindow.SharingType?, over layer: Int?)
    func hide()
    /// Calls `dismiss` for a press, a scroll, a key, a closed window or a lost app focus, until `stopWatching`.
    func startWatching(_ dismiss: @escaping (TooltipDismissal) -> Void)
    func stopWatching()
}

/// The motion of the card, worked out from the rows, so a test can check it without an animation running.
public struct TooltipMotion: Equatable, Sendable {
    public let startScale: Double
    public let startOffset: Double
    public let startsFromCentre: Bool
    public let reduced: Bool
    public let seconds: Double
    public let curve: [Double]

    public static func plan(rows: TooltipLook, reduceMotion: Bool, reducedSeconds: Double, placedAbove: Bool, closing: Bool) -> TooltipMotion {
        TooltipMotion(
            startScale: reduceMotion ? 1 : rows.startScale,
            startOffset: reduceMotion ? 0 : (placedAbove ? rows.startOffset : -rows.startOffset),
            startsFromCentre: rows.startsFromCentre,
            reduced: reduceMotion,
            seconds: reduceMotion ? reducedSeconds : (closing ? rows.exitSeconds : rows.enterSeconds),
            curve: closing ? rows.exitCurve : rows.enterCurve
        )
    }

    public var animation: Animation {
        if reduced { return .easeOut(duration: seconds) }
        return .timingCurve(curve[0], curve[1], curve[2], curve[3], duration: seconds)
    }
}

/// The one tooltip controller of the Mac parts. It opens after the hover delay, moves at once between neighbouring
/// controls inside the warm window, drops a tooltip that repeats its control's visible words, and closes at once on a
/// press, a scroll, Escape, a closed window or a lost app focus. Numbers come from the `tooltip` row.
@MainActor
public final class TooltipController {
    public static let shared = TooltipController()

    public let state = TooltipState()
    private let rows: TooltipLook
    private let clock: TooltipClock
    private let screenFor: @MainActor (CGRect) -> TooltipScreen?
    private let makeSurface: @MainActor (TooltipState, TooltipLook, @escaping @MainActor (CGSize) -> Void) -> TooltipSurface
    private var surface: TooltipSurface?

    private var anchorRect: CGRect?
    private var sharing: NSWindow.SharingType?
    private var layer: Int?
    private var cardSize = CGSize.zero
    private var pendingOwnerID: String?
    private var cancelShow: (() -> Void)?
    private var cancelHide: (() -> Void)?
    private var cancelRemove: (() -> Void)?
    private var cancelEnter: (() -> Void)?
    private var lastClosedAtMs: Int64 = 0

    /// - Parameters:
    ///   - look: the rows to read. Defaults to the `tooltip` rows of the look the app set at start.
    ///   - clock: the clock and the waits. Defaults to the real clock.
    ///   - screenFor: the screen that holds an anchor. Defaults to the real screens.
    ///   - makeSurface: the panel. Defaults to the real floating panel.
    public init(
        look: TooltipLook? = nil,
        clock: TooltipClock = .system,
        screenFor: @escaping @MainActor (CGRect) -> TooltipScreen? = { TooltipScreen.holding($0) },
        makeSurface: @escaping @MainActor (TooltipState, TooltipLook, @escaping @MainActor (CGSize) -> Void) -> TooltipSurface = { state, rows, onMeasured in
            TooltipPanelSurface(state: state, rows: rows, onMeasured: onMeasured)
        }
    ) {
        self.rows = look ?? MacLook.current.rows(TooltipLook.self)
        self.clock = clock
        self.screenFor = screenFor
        self.makeSurface = makeSurface
    }

    public var isPresented: Bool { state.content != nil }

    /// True when a tooltip is open, or closed within the warm window (the next one opens at once).
    public var isWarm: Bool {
        if isPresented { return true }
        guard lastClosedAtMs > 0 else { return false }
        let elapsed = clock.nowMs() - lastClosedAtMs
        return elapsed >= 0 && elapsed < Int64(max(0, rows.warmWindowMs))
    }

    /// Starts hovering a control. `visibleLabel` is the words the control already shows; a tooltip that only repeats them is dropped.
    public func beginHover(ownerID: String, content: TooltipContent, visibleLabel: String?, anchor: CGRect?, sharing: NSWindow.SharingType? = nil, over layer: Int? = nil) {
        let text = content.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !Self.repeatsVisibleLabel(visibleLabel, text: text, shortcut: content.shortcut, title: content.title) else {
            if pendingOwnerID == ownerID || state.ownerID == ownerID { dismiss() }
            return
        }
        cancelHide?()
        cancelHide = nil
        cancelRemove?()
        cancelRemove = nil
        cancelShow?()
        cancelShow = nil
        pendingOwnerID = ownerID
        var shown = content
        shown.text = text

        let warm = isWarm
        let delay = warm ? 0 : max(0, rows.initialDelayMs)
        if delay == 0 {
            present(ownerID: ownerID, content: shown, anchor: anchor, sharing: sharing, over: layer, isWarmSwitch: warm)
            return
        }
        cancelShow = clock.after(delay) { [weak self] in
            guard let self, self.pendingOwnerID == ownerID else { return }
            self.cancelShow = nil
            self.present(ownerID: ownerID, content: shown, anchor: anchor, sharing: sharing, over: layer, isWarmSwitch: false)
        }
    }

    /// Ends hovering. A visible tooltip closes after the hide delay, and the next one opens at once within the warm window.
    public func endHover(ownerID: String) {
        if pendingOwnerID == ownerID {
            pendingOwnerID = nil
            cancelShow?()
            cancelShow = nil
        }
        guard isPresented, state.ownerID == ownerID else { return }
        cancelHide?()
        cancelHide = nil
        guard rows.hideDelayMs > 0 else {
            beginClose()
            return
        }
        cancelHide = clock.after(rows.hideDelayMs) { [weak self] in
            self?.beginClose()
        }
    }

    /// Closes the tooltip at once, with no warm window. A press, a scroll, Escape, a closed window or a lost app focus calls this.
    public func dismiss(_ reason: TooltipDismissal? = nil) {
        if reason == .otherKey { return }
        pendingOwnerID = nil
        cancelAllWaits()
        removeNow()
    }

    /// True when the tooltip only says what the control's visible words already say, and adds no shortcut.
    public static func repeatsVisibleLabel(_ visible: String?, text: String, shortcut: String?, title: String?) -> Bool {
        if title != nil { return false }
        if let shortcut, !normalized(shortcut).isEmpty { return false }
        let wanted = normalized(text)
        if wanted.isEmpty { return true }
        guard let visible else { return false }
        let shown = normalized(visible)
        return !shown.isEmpty && shown.contains(wanted)
    }

    /// The card's size as the panel measured it. A change moves the card.
    func measured(_ size: CGSize) {
        guard abs(size.width - cardSize.width) > 0.5 || abs(size.height - cardSize.height) > 0.5 else { return }
        cardSize = size
        state.content?.height = size.height
        relayout()
    }

    nonisolated static func normalized(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ").lowercased()
    }

    private func present(ownerID: String, content: TooltipContent, anchor: CGRect?, sharing: NSWindow.SharingType?, over layer: Int?, isWarmSwitch: Bool) {
        var sized = content
        sized.width = Self.width(for: content, rows: rows)
        cardSize = Self.estimatedSize(for: sized, rows: rows)
        sized.height = cardSize.height
        anchorRect = anchor
        self.sharing = rows.followsWindowSharing ? sharing : nil
        self.layer = layer
        state.ownerID = ownerID
        state.content = sized
        state.isWarmSwitch = isWarmSwitch

        if anchor != nil {
            relayout()
            surfaceForCard().startWatching { [weak self] reason in
                self?.dismiss(reason)
            }
        }
        if isWarmSwitch {
            state.visualVisible = true
        } else if !state.visualVisible {
            cancelEnter?()
            cancelEnter = clock.after(0) { [weak self] in
                guard let self, self.state.ownerID == ownerID, self.isPresented else { return }
                self.cancelEnter = nil
                self.state.visualVisible = true
            }
        }
    }

    /// Closes the card with its exit motion, then takes the panel away after `removeAfterMs`.
    private func beginClose() {
        cancelHide = nil
        guard isPresented else { return }
        cancelEnter?()
        cancelEnter = nil
        state.visualVisible = false
        lastClosedAtMs = clock.nowMs()
        guard rows.removeAfterMs > 0 else {
            removeNow()
            return
        }
        cancelRemove = clock.after(rows.removeAfterMs) { [weak self] in
            self?.removeNow()
        }
    }

    private func removeNow() {
        cancelRemove = nil
        surface?.stopWatching()
        surface?.hide()
        anchorRect = nil
        sharing = nil
        state.content = nil
        state.ownerID = nil
        state.visualVisible = false
        state.isWarmSwitch = false
    }

    private func cancelAllWaits() {
        cancelShow?()
        cancelShow = nil
        cancelHide?()
        cancelHide = nil
        cancelRemove?()
        cancelRemove = nil
        cancelEnter?()
        cancelEnter = nil
    }

    private func surfaceForCard() -> TooltipSurface {
        if let surface { return surface }
        let made = makeSurface(state, rows) { [weak self] size in self?.measured(size) }
        surface = made
        return made
    }

    /// Places the card for the anchor and shows its panel.
    private func relayout() {
        guard let anchor = anchorRect, let screen = screenFor(anchor) else { return }
        let placement = TooltipPlacement.compute(
            cardSize: cardSize, anchor: anchor, visibleFrame: screen.visibleFrame,
            mainDisplayHeight: screen.mainHeight, rows: rows, pointer: screen.pointer
        )
        state.placedAbove = placement.placedAbove
        state.content?.arrowEdge = placement.arrowEdge
        state.content?.arrowOffset = placement.arrowOffset
        surfaceForCard().show(panelFrame: placement.panelFrame, sharing: sharing, over: layer)
    }

    /// The card's width when its words wrap to `maxWidth`, or nil when it sizes to its words.
    static func width(for content: TooltipContent, rows: TooltipLook) -> CGFloat? {
        if content.picture != nil, let fixed = rows.fixedWidthWithPicture { return CGFloat(fixed) }
        if content.picture == nil, let fixed = rows.fixedWidth { return CGFloat(fixed) }
        let natural = naturalWidth(content, rows: rows)
        return natural > CGFloat(rows.maxWidth) ? CGFloat(rows.maxWidth) : nil
    }

    /// The words' width on one line, with the key beside them and the padding.
    static func naturalWidth(_ content: TooltipContent, rows: TooltipLook) -> CGFloat {
        let wordsWidth = textWidth(content.text, style: rows.body)
        let titleWidth = content.title.map { textWidth($0, style: rows.title) } ?? 0
        let keyWidth: CGFloat = content.shortcut.flatMap { raw -> CGFloat? in
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return textWidth(text, style: rows.shortcut.asTextRows) + CGFloat(rows.shortcut.horizontalPadding * 2 + rows.keySpacing)
        } ?? 0
        return max(wordsWidth, titleWidth) + keyWidth + CGFloat(rows.horizontalPadding * 2) + 2
    }

    static func estimatedSize(for content: TooltipContent, rows: TooltipLook) -> CGSize {
        let arrowHeight = CGFloat(rows.arrow?.height ?? 0)
        let width = content.width ?? min(CGFloat(rows.maxWidth), naturalWidth(content, rows: rows))
        let textWidth = width - CGFloat(rows.horizontalPadding * 2)
        var height = textHeight(content.text, width: textWidth, style: rows.body, spacing: rows.lineSpacing)
        if let title = content.title {
            height += textHeight(title, width: textWidth, style: rows.title, spacing: 0) + CGFloat(rows.gap)
        }
        return CGSize(width: width, height: ceil(height + CGFloat(rows.verticalPadding * 2)) + arrowHeight)
    }

    private static func font(_ style: TooltipTextRows) -> NSFont {
        let weight: NSFont.Weight = style.fontWeight == "semibold" ? .semibold : (style.fontWeight == "medium" ? .medium : .regular)
        return NSFont.systemFont(ofSize: CGFloat(style.fontSize), weight: weight)
    }

    private static func textWidth(_ text: String, style: TooltipTextRows) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font(style)]).width)
    }

    private static func textHeight(_ text: String, width: CGFloat, style: TooltipTextRows, spacing: Double) -> CGFloat {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = CGFloat(spacing)
        let rect = (text as NSString).boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font(style), .paragraphStyle: paragraph]
        )
        return ceil(rect.height)
    }
}

private extension TooltipShortcutRows {
    var asTextRows: TooltipTextRows {
        TooltipTextRows(fontSize: fontSize, fontWeight: fontWeight, ink: ink, lineLimit: 1)
    }
}

/// The click-through panel the card floats in. It never takes key focus.
final class TooltipPanel: NSPanel {
    init(contentRect: CGRect) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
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

/// The real panel: a click-through window with the card hosted in it, watching for presses, scrolls, keys and focus.
@MainActor
public final class TooltipPanelSurface: TooltipSurface {
    private let state: TooltipState
    private let rows: TooltipLook
    private let onMeasured: @MainActor (CGSize) -> Void
    private var panel: TooltipPanel?
    private var monitor: Any?
    private var observers: [NSObjectProtocol] = []

    public init(state: TooltipState, rows: TooltipLook, onMeasured: @escaping @MainActor (CGSize) -> Void) {
        self.state = state
        self.rows = rows
        self.onMeasured = onMeasured
    }

    /// Always above the window its control is in: a card opened at a cursor floats far above every menu.
    public func show(panelFrame: CGRect, sharing: NSWindow.SharingType?, over layer: Int?) {
        let level = NSWindow.Level(rawValue: max(NSWindow.Level.popUpMenu.rawValue + rows.windowLevelOffset, (layer ?? 0) + 1))
        if let panel {
            panel.level = level
            panel.setFrame(panelFrame, display: true)
            panel.sharingType = sharing ?? .readOnly
            panel.orderFront(nil)
            return
        }
        let host = NSHostingView(rootView: TooltipHostView(state: state, rows: rows, onSize: onMeasured))
        host.frame = CGRect(origin: .zero, size: panelFrame.size)
        host.autoresizingMask = [.width, .height]
        let window = TooltipPanel(contentRect: panelFrame)
        window.level = level
        window.sharingType = sharing ?? .readOnly
        window.contentView = host
        window.orderFront(nil)
        panel = window
    }

    public func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    public func startWatching(_ dismiss: @escaping (TooltipDismissal) -> Void) {
        stopWatching()
        let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]
        monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            switch event.type {
            case .keyDown: dismiss(event.keyCode == 53 ? .escape : .otherKey)
            case .scrollWheel: dismiss(.scroll)
            default: dismiss(.press)
            }
            return event
        }
        observers.append(NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { dismiss(.windowClosed) }
        })
        observers.append(NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { dismiss(.appLostFocus) }
        })
    }

    public func stopWatching() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers = []
    }
}

private struct TooltipSizeKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 0 && next.height > 0 { value = next }
    }
}

/// The card inside the panel, with its entrance and exit motion. It is hidden from VoiceOver: the trigger speaks the help text instead.
private struct TooltipHostView: View {
    @ObservedObject var state: TooltipState
    let rows: TooltipLook
    let onSize: @MainActor (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.macLook) private var look

    var body: some View {
        let motion = TooltipMotion.plan(
            rows: rows,
            reduceMotion: reduceMotion,
            reducedSeconds: look.rows(MotionRows.self).reducedSeconds,
            placedAbove: state.placedAbove,
            closing: state.isWarmSwitch || !state.visualVisible
        )
        let anchor: UnitPoint = motion.startsFromCentre ? .center : (state.placedAbove ? .bottom : .top)
        Group {
            if let content = state.content {
                TooltipCard(content)
                    .background(GeometryReader { geometry in
                        Color.clear.preference(key: TooltipSizeKey.self, value: geometry.size)
                    })
                    .scaleEffect(state.visualVisible ? 1 : CGFloat(motion.startScale), anchor: anchor)
                    .offset(y: state.visualVisible ? 0 : CGFloat(motion.startOffset))
                    .opacity(state.visualVisible ? 1 : 0)
                    .animation(motion.animation, value: state.visualVisible)
                    .padding(.top, CGFloat(rows.placement.shadowTop))
                    .padding(.bottom, CGFloat(rows.placement.shadowBottom))
                    .padding(.horizontal, CGFloat(rows.placement.shadowHorizontal))
            }
        }
        .accessibilityHidden(true)
        .onPreferenceChange(TooltipSizeKey.self) { size in
            guard size.width > 0, size.height > 0 else { return }
            onSize(size)
        }
    }
}

/// The words VoiceOver reads for a control with a tooltip: the tooltip's title, its words and its shortcut, without the card.
/// What the control is already called (`name`) is not said a second time.
public enum TooltipAccessibility {
    public static func spokenHelp(_ text: String?, title: String?, shortcut: String?, name: String? = nil) -> String? {
        let called = name.map(TooltipController.normalized)
        let parts = [title, text, shortcut]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && TooltipController.normalized($0) != called }
        return parts.isEmpty ? nil : parts.joined(separator: ". ")
    }
}

/// Shows `text` (with an optional title, shortcut and picture) after the hover delay, from the one tooltip controller.
/// `visibleLabel` is the control's own visible words; a tooltip that only repeats them is not shown.
/// `name` is what VoiceOver calls the control, when that is not its visible words.
public struct TooltipModifier: ViewModifier {
    let text: String?
    let shortcut: String?
    let visibleLabel: String?
    let name: String?
    let title: String?
    let picture: AnyView?

    @State private var ownerID = UUID().uuidString
    @State private var anchor = TooltipAnchor()
    @Environment(\.livingFaceStill) private var still

    public func body(content: Content) -> some View {
        content
            .background {
                // Only a view that shows a tooltip needs its place on the screen, and a still picture can't hold an AppKit view
                if !still, let text, !text.isEmpty { TooltipAnchorView(anchor: anchor).allowsHitTesting(false) }
            }
            .accessibilityHint(Text(TooltipAccessibility.spokenHelp(text, title: title, shortcut: shortcut, name: name ?? visibleLabel) ?? ""))
            .onHover { inside in
                // The words may be gone by the time the pointer leaves: leaving always ends it
                guard inside, let text, !text.isEmpty else {
                    TooltipController.shared.endHover(ownerID: ownerID)
                    return
                }
                TooltipController.shared.beginHover(
                    ownerID: ownerID,
                    content: TooltipContent(text: text, title: title, shortcut: shortcut, picture: picture),
                    visibleLabel: visibleLabel,
                    anchor: anchor.quartzRect(),
                    sharing: anchor.sharingType(), over: anchor.layer()
                )
            }
            .onDisappear { TooltipController.shared.endHover(ownerID: ownerID) }
    }
}

public extension View {
    /// A tooltip shown on hover. Pass nil or "" to show none. Give `visibleLabel` the words the control already shows, and `name`
    /// what VoiceOver calls it when it shows none (an icon alone).
    func tooltip(
        _ text: String?,
        title: String? = nil,
        shortcut: String? = nil,
        visibleLabel: String? = nil,
        name: String? = nil,
        picture: AnyView? = nil
    ) -> some View {
        modifier(TooltipModifier(text: text, shortcut: shortcut, visibleLabel: visibleLabel, name: name, title: title, picture: picture))
    }
}
