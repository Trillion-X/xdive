import AppKit
import SwiftUI
import TrillionScreens

/// Single scannable choice/detail line inside a `SettingHelpPopoverCard`.
public struct SettingHelpItem: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String
    public let detail: String

    public init(id: String? = nil, label: String, detail: String) {
        self.id = id ?? label
        self.label = label
        self.detail = detail
    }
}

/// Grade-5 plain-English help payload for any non-obvious setting across Settings, Onboarding, or Popover.
public struct SettingHelpContent: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let summary: String?
    public let items: [SettingHelpItem]
    public let maxWidth: CGFloat

    public init(
        id: String,
        title: String,
        summary: String? = nil,
        items: [SettingHelpItem] = [],
        maxWidth: CGFloat = 296
    ) {
        self.id = id
        self.title = title
        self.summary = summary
        self.items = items
        self.maxWidth = maxWidth
    }
}

/// Canonical Emil Kowalski / Apple craft cubic-bezier timing and hover-intent curves for `SettingHelpButton`.
public enum SettingHelpMotion {
    /// Hover-intent open delay (~120ms) so casual mouse sweeps never pop stray cards.
    public static let hoverOpenDelayMs: Int = 120
    /// Leave grace (~160ms) so moving the pointer from `?` onto the floating card never flickers.
    public static let hoverCloseGraceMs: Int = 160

    public static let enterDuration: Double = 0.22
    public static let exitDuration: Double = 0.14

    /// Enter bezier: fast confident ease-out (`cubic-bezier(0.22, 1.0, 0.36, 1.0)`).
    public static let enterControlPoints: (Double, Double, Double, Double) = (0.22, 1.0, 0.36, 1.0)
    /// Exit bezier: crisp ease-in fade (`cubic-bezier(0.4, 0.0, 1.0, 1.0)`).
    public static let exitControlPoints: (Double, Double, Double, Double) = (0.4, 0.0, 1.0, 1.0)

    public static let enterInitialScale: CGFloat = 0.94
    public static let exitFinalScale: CGFloat = 0.96
    public static let enterOffsetY: CGFloat = 4
    public static let exitOffsetY: CGFloat = 2

    public static func enterAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeOut(duration: 0.12)
            : .timingCurve(
                enterControlPoints.0,
                enterControlPoints.1,
                enterControlPoints.2,
                enterControlPoints.3,
                duration: enterDuration
            )
    }

    public static func exitAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeIn(duration: 0.10)
            : .timingCurve(
                exitControlPoints.0,
                exitControlPoints.1,
                exitControlPoints.2,
                exitControlPoints.3,
                duration: exitDuration
            )
    }
}

/// Testable hover-intent + click-pin state machine driving `SettingHelpButton`.
@MainActor
public final class SettingHelpController: ObservableObject {
    @Published public private(set) var isPresented: Bool = false
    @Published public private(set) var isPinned: Bool = false
    @Published public private(set) var isHoveringTrigger: Bool = false
    @Published public private(set) var isHoveringPopover: Bool = false

    private let openDelayNs: UInt64
    private let closeGraceNs: UInt64
    private var openTask: Task<Void, Never>?
    private var closeTask: Task<Void, Never>?

    public init(
        openDelayMs: Int = SettingHelpMotion.hoverOpenDelayMs,
        closeGraceMs: Int = SettingHelpMotion.hoverCloseGraceMs,
        initiallyPresented: Bool = false
    ) {
        self.openDelayNs = UInt64(max(0, openDelayMs)) * 1_000_000
        self.closeGraceNs = UInt64(max(0, closeGraceMs)) * 1_000_000
        self.isPresented = initiallyPresented
        self.isPinned = initiallyPresented
    }

    deinit {
        openTask?.cancel()
        closeTask?.cancel()
    }

    public func hoverTriggerChanged(_ hovering: Bool) {
        isHoveringTrigger = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
            guard !isPresented else { return }
            openTask?.cancel()
            if openDelayNs == 0 {
                isPresented = true
            } else {
                let delay = openDelayNs
                openTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: delay)
                    guard !Task.isCancelled, let self, self.isHoveringTrigger else { return }
                    self.isPresented = true
                }
            }
        } else {
            openTask?.cancel()
            openTask = nil
            scheduleHoverCloseIfNeeded()
        }
    }

    public func hoverPopoverChanged(_ hovering: Bool) {
        isHoveringPopover = hovering
        if hovering {
            closeTask?.cancel()
            closeTask = nil
        } else {
            scheduleHoverCloseIfNeeded()
        }
    }

    public func toggleClick() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
        if isPresented && isPinned {
            isPinned = false
            isPresented = false
        } else {
            isPinned = true
            isPresented = true
        }
    }

    public func dismiss() {
        openTask?.cancel()
        openTask = nil
        closeTask?.cancel()
        closeTask = nil
        isPinned = false
        isPresented = false
    }

    private func scheduleHoverCloseIfNeeded() {
        guard !isPinned, !isHoveringTrigger, !isHoveringPopover else { return }
        closeTask?.cancel()
        if closeGraceNs == 0 {
            isPresented = false
            return
        }
        let grace = closeGraceNs
        closeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: grace)
            guard !Task.isCancelled, let self else { return }
            if !self.isPinned && !self.isHoveringTrigger && !self.isHoveringPopover {
                self.isPresented = false
            }
        }
    }
}

/// Sleek floating Liquid Glass help card rendered inside both the live floating `NSPanel`
/// and static preview overlays — pure crisp `#FFFFFF` in light mode, elevated obsidian glass in dark mode.
public struct SettingHelpPopoverCard: View {
    public let content: SettingHelpContent

    @Environment(\.colorScheme) private var colorScheme

    public init(content: SettingHelpContent) {
        self.content = content
    }

    public var body: some View {
        let isDark = colorScheme == .dark
        let shape = RoundedRectangle(cornerRadius: 13, style: .continuous)
        let cardFill = isDark
            ? Color(.sRGB, red: 0.145, green: 0.15, blue: 0.165, opacity: 0.98)
            : Color(.sRGB, red: 1.0, green: 1.0, blue: 1.0, opacity: 1.0)
        let outerRim = isDark
            ? Color.white.opacity(0.14)
            : Color.black.opacity(0.11)
        let topBevel = isDark
            ? Color.white.opacity(0.22)
            : Color.white.opacity(0.85)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "questionmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.Palette.ink2)
                Text(content.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(Theme.Palette.ink)
            }

            if let summary = content.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.Palette.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }

            if !content.items.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    ForEach(content.items) { item in
                        VStack(alignment: .leading, spacing: 1.5) {
                            Text(item.label)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(Theme.Palette.ink)
                            Text(item.detail)
                                .font(.system(size: 11.2))
                                .foregroundStyle(Theme.Palette.ink2)
                                .fixedSize(horizontal: false, vertical: true)
                                .lineSpacing(1.5)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(isDark ? Color.white.opacity(0.055) : Color.black.opacity(0.035))
                        )
                    }
                }
            }
        }
        .padding(13)
        .frame(width: content.maxWidth, alignment: .leading)
        .background {
            ZStack {
                shape.fill(cardFill)
                    .shadow(color: Color.black.opacity(isDark ? 0.56 : 0.14), radius: 18, y: 10)
                    .shadow(color: Color.black.opacity(isDark ? 0.34 : 0.08), radius: 3, y: 1)
                shape.inset(by: 0.5)
                    .stroke(topBevel, lineWidth: 1)
                    .offset(y: 0.75)
                    .mask(shape)
                shape.strokeBorder(outerRim, lineWidth: 0.75)
            }
        }
    }
}

// MARK: - Live Floating Borderless Child NSPanel Presenter (Zero Clipping + Exact Cubic-Bezier Motion)

@MainActor
private final class SettingHelpPanelHostModel: ObservableObject {
    @Published var visible: Bool = false
    @Published var content: SettingHelpContent
    @Published var colorScheme: ColorScheme = .dark
    @Published var reduceMotion: Bool = false
    var onHoverChange: ((Bool) -> Void)?

    init(content: SettingHelpContent) {
        self.content = content
    }
}

private struct SettingHelpAnimatedPanelRoot: View {
    @ObservedObject var model: SettingHelpPanelHostModel

    var body: some View {
        let entering = model.visible
        let scale: CGFloat = entering ? 1.0 : SettingHelpMotion.enterInitialScale
        let yOffset: CGFloat = entering ? 0 : SettingHelpMotion.enterOffsetY
        let anim = entering
            ? SettingHelpMotion.enterAnimation(reduceMotion: model.reduceMotion)
            : SettingHelpMotion.exitAnimation(reduceMotion: model.reduceMotion)

        SettingHelpPopoverCard(content: model.content)
            .opacity(entering ? 1.0 : 0.0)
            .scaleEffect(model.reduceMotion ? 1.0 : scale, anchor: .topLeading)
            .offset(y: model.reduceMotion ? 0 : yOffset)
            .animation(anim, value: entering)
            .padding(24)
            .onHover { hovering in
                model.onHoverChange?(hovering)
            }
            .environment(\.colorScheme, model.colorScheme)
    }
}

@MainActor
private final class SettingHelpWindowPresenter {
    private var panel: NSPanel?
    private var hosting: NSHostingView<AnyView>?
    private var model: SettingHelpPanelHostModel?
    private var dismissWork: DispatchWorkItem?
    private var localClickMonitor: Any?
    private var localKeyMonitor: Any?

    weak var anchorView: NSView?

    func sync(
        presented: Bool,
        content: SettingHelpContent,
        colorScheme: ColorScheme,
        reduceMotion: Bool,
        onHoverPopover: @escaping (Bool) -> Void,
        onExternalDismiss: @escaping () -> Void
    ) {
        if presented {
            show(
                content: content,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion,
                onHoverPopover: onHoverPopover,
                onExternalDismiss: onExternalDismiss
            )
        } else {
            hide(reduceMotion: reduceMotion)
        }
    }

    private func show(
        content: SettingHelpContent,
        colorScheme: ColorScheme,
        reduceMotion: Bool,
        onHoverPopover: @escaping (Bool) -> Void,
        onExternalDismiss: @escaping () -> Void
    ) {
        dismissWork?.cancel()
        dismissWork = nil

        guard let anchorView, let parentWindow = anchorView.window else { return }

        let hostModel: SettingHelpPanelHostModel
        if let existing = model {
            hostModel = existing
            hostModel.content = content
            hostModel.colorScheme = colorScheme
            hostModel.reduceMotion = reduceMotion
            hostModel.onHoverChange = onHoverPopover
        } else {
            hostModel = SettingHelpPanelHostModel(content: content)
            hostModel.colorScheme = colorScheme
            hostModel.reduceMotion = reduceMotion
            hostModel.onHoverChange = onHoverPopover
            self.model = hostModel
        }

        let hostingView: NSHostingView<AnyView>
        if let existingHosting = hosting {
            hostingView = existingHosting
        } else {
            hostingView = NSHostingView(rootView: ScreenOpener.open("screen:xdive/setting-help") {
                SettingHelpAnimatedPanelRoot(model: hostModel)
            })
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
            self.hosting = hostingView
        }

        let targetPanel: NSPanel
        if let existingPanel = panel {
            targetPanel = existingPanel
        } else {
            let p = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: content.maxWidth + 48, height: 220),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .floating
            p.hidesOnDeactivate = true
            p.ignoresMouseEvents = false
            p.contentView = hostingView
            self.panel = p
            targetPanel = p
        }

        targetPanel.appearance = parentWindow.appearance
        hostingView.layoutSubtreeIfNeeded()
        let fitting = hostingView.fittingSize
        let panelSize = NSSize(
            width: max(content.maxWidth + 48, fitting.width),
            height: max(110, fitting.height)
        )

        let inWindow = anchorView.convert(anchorView.bounds, to: nil)
        let anchorScreen = parentWindow.convertToScreen(inWindow)
        let screenFrame = (parentWindow.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)

        let pad: CGFloat = 24
        var x = anchorScreen.maxX + 8 - pad
        if x + panelSize.width - pad > screenFrame.maxX - 12 {
            x = anchorScreen.minX - (panelSize.width - pad) - 8
        }
        x = max(screenFrame.minX + 8 - pad, min(x, screenFrame.maxX - panelSize.width + pad - 8))

        var y = anchorScreen.midY - panelSize.height + 38
        if y + pad < screenFrame.minY + 12 {
            y = anchorScreen.maxY - 14 - pad
        }
        y = max(screenFrame.minY + 8 - pad, min(y, screenFrame.maxY - panelSize.height + pad - 8))

        targetPanel.setFrame(NSRect(origin: NSPoint(x: x, y: y), size: panelSize), display: true)
        if targetPanel.parent !== parentWindow {
            parentWindow.addChildWindow(targetPanel, ordered: .above)
        }
        targetPanel.orderFront(nil)

        installDismissMonitors(parentWindow: parentWindow, panel: targetPanel, onExternalDismiss: onExternalDismiss)

        DispatchQueue.main.async {
            hostModel.visible = true
        }
    }

    private func hide(reduceMotion: Bool) {
        removeDismissMonitors()
        guard let hostModel = model, let targetPanel = panel else { return }
        hostModel.visible = false
        let exitDelay = reduceMotion ? 0.11 : SettingHelpMotion.exitDuration + 0.03
        let work = DispatchWorkItem { [weak self, weak targetPanel] in
            guard let self, let targetPanel else { return }
            if self.model?.visible == false {
                targetPanel.parent?.removeChildWindow(targetPanel)
                targetPanel.orderOut(nil)
            }
        }
        dismissWork?.cancel()
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + exitDelay, execute: work)
    }

    private func installDismissMonitors(
        parentWindow: NSWindow,
        panel: NSPanel,
        onExternalDismiss: @escaping () -> Void
    ) {
        removeDismissMonitors()
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self, weak panel] event in
            guard let self, let panel else { return event }
            if event.window === panel { return event }
            if let anchorView = self.anchorView, event.window === anchorView.window {
                let loc = anchorView.convert(event.locationInWindow, from: nil)
                if anchorView.bounds.insetBy(dx: -4, dy: -4).contains(loc) {
                    return event
                }
            }
            onExternalDismiss()
            return event
        }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { event in
            if event.keyCode == 53 { // Escape
                onExternalDismiss()
            }
            return event
        }
    }

    private func removeDismissMonitors() {
        if let m = localClickMonitor {
            NSEvent.removeMonitor(m)
            localClickMonitor = nil
        }
        if let m = localKeyMonitor {
            NSEvent.removeMonitor(m)
            localKeyMonitor = nil
        }
    }

    deinit {
        dismissWork?.cancel()
        if let m = localClickMonitor { NSEvent.removeMonitor(m) }
        if let m = localKeyMonitor { NSEvent.removeMonitor(m) }
    }
}

private struct SettingHelpAnchorBridge: NSViewRepresentable {
    let presenter: SettingHelpWindowPresenter

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        presenter.anchorView = view
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        presenter.anchorView = nsView
    }
}

// MARK: - Static Snapshot Popover Overlay Bridge (Zero Clipping in 2× PNG Shots)

private struct SettingHelpPreviewIdKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

public extension EnvironmentValues {
    /// When set to a `SettingHelpContent.id` inside a static preview (`ImageRenderer`),
    /// renders that help button's Liquid Glass popover card cleanly via `.settingHelpPopoverOverlay()`.
    var settingHelpPreviewId: String? {
        get { self[SettingHelpPreviewIdKey.self] }
        set { self[SettingHelpPreviewIdKey.self] = newValue }
    }
}

public struct SettingHelpAnchorRecord: Equatable {
    public let content: SettingHelpContent
    public let anchor: Anchor<CGRect>

    public static func == (lhs: SettingHelpAnchorRecord, rhs: SettingHelpAnchorRecord) -> Bool {
        lhs.content == rhs.content
    }
}

public struct SettingHelpAnchorPreferenceKey: PreferenceKey {
    public static var defaultValue: [SettingHelpAnchorRecord] = []
    public static func reduce(value: inout [SettingHelpAnchorRecord], nextValue: () -> [SettingHelpAnchorRecord]) {
        value.append(contentsOf: nextValue())
    }
}

public extension View {
    /// Hosts any preview-open `SettingHelpPopoverCard` above all cards and scroll containers with zero clipping.
    func settingHelpPopoverOverlay() -> some View {
        overlayPreferenceValue(SettingHelpAnchorPreferenceKey.self) { records in
            GeometryReader { proxy in
                if let active = records.first {
                    let triggerRect = proxy[active.anchor]
                    let cardWidth = active.content.maxWidth
                    let containerSize = proxy.size
                    let preferredX = triggerRect.minX - 10
                    let clampedX = max(14, min(preferredX, containerSize.width - cardWidth - 16))
                    let belowY = triggerRect.maxY + 8

                    ZStack(alignment: .topLeading) {
                        Color.clear
                        ScreenOpener.open("screen:xdive/setting-help") { SettingHelpPopoverCard(content: active.content) }
                            .offset(x: clampedX, y: belowY)
                    }
                    .allowsHitTesting(false)
                }
            }
        }
    }
}

/// Reusable `?` help tooltip trigger button with:
/// - Subtle `questionmark.circle` icon matching `Theme.Palette`
/// - Hover-intent delay (`~120ms`) + leave grace (`~160ms`) OR click toggle
/// - Cubic-bezier enter `(0.22, 1.0, 0.36, 1.0, 0.22s)` and exit `(0.4, 0.0, 1.0, 1.0, 0.14s)`
/// - Borderless floating child `NSPanel` in live macOS runtime (ZERO clipping inside any scroll/card!)
/// - Clean top-level overlay anchor support for deterministic static renders.
public struct SettingHelpButton: View {
    public let content: SettingHelpContent
    public var previewOpen: Bool

    @StateObject private var controller: SettingHelpController
    @ViewState private var presenter = SettingHelpWindowPresenter()
    @ViewState private var triggerHovered = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingAvatarStatic) private var staticShot
    @Environment(\.settingHelpPreviewId) private var previewId

    public init(_ content: SettingHelpContent, previewOpen: Bool = false) {
        self.content = content
        self.previewOpen = previewOpen
        self._controller = StateObject(wrappedValue: SettingHelpController(initiallyPresented: previewOpen))
    }

    private var isPreviewActive: Bool {
        previewOpen || previewId == content.id
    }

    public var body: some View {
        let lit = triggerHovered || controller.isPresented || isPreviewActive
        return Button {
            controller.toggleClick()
        } label: {
            Image(systemName: lit ? "questionmark.circle.fill" : "questionmark.circle")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(lit ? Theme.Palette.ink : Theme.Palette.ink3)
                .frame(width: 18, height: 18)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            triggerHovered = hovering
            controller.hoverTriggerChanged(hovering)
        }
        .background {
            if !staticShot {
                SettingHelpAnchorBridge(presenter: presenter)
                    .allowsHitTesting(false)
            }
        }
        .anchorPreference(key: SettingHelpAnchorPreferenceKey.self, value: .bounds) { anchor in
            isPreviewActive ? [SettingHelpAnchorRecord(content: content, anchor: anchor)] : []
        }
        .onChange(of: controller.isPresented) { _, presented in
            guard !staticShot else { return }
            presenter.sync(
                presented: presented,
                content: content,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion,
                onHoverPopover: { controller.hoverPopoverChanged($0) },
                onExternalDismiss: { controller.dismiss() }
            )
        }
        .onDisappear {
            controller.dismiss()
            presenter.sync(
                presented: false,
                content: content,
                colorScheme: colorScheme,
                reduceMotion: reduceMotion,
                onHoverPopover: { _ in },
                onExternalDismiss: {}
            )
        }
        .accessibilityLabel("Help for \(content.title)")
        .accessibilityHint(content.summary ?? content.items.map { "\($0.label): \($0.detail)" }.joined(separator: " "))
    }
}
