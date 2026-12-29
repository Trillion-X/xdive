import AppKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// Lightweight, borderless, immediately clickable top-right Liquid Glass notification toast
/// with canonical 3-icon `[Avatar]⫘[Harness]⫘[Model]`, agent + session thread name,
/// tactile white buttons, and smooth slide/fade motion.
struct RoomToastMessage: Equatable, Identifiable {
    let id: String
    let speakerID: String
    let speakerName: String
    let provider: String?
    let harness: String?
    let model: String?
    let sessionTitle: String?
    let text: String
    let timestamp: Date
    var speaking = false

    var caption: String? {
        if speaking { return "Speaking" }
        guard let title = sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        return title
    }
}

extension RoomToastMessage {
    init(_ actor: ActorSeen, text: String) {
        let (harness, model) = ActiveActors.harnessAndModel(for: actor)
        self.init(id: UUID().uuidString, speakerID: actor.id, speakerName: ActiveActors.shortName(for: actor.name), provider: actor.provider,
                  harness: harness, model: model, sessionTitle: ActiveActors.cleanedSessionTitle(for: actor), text: text, timestamp: Date(), speaking: actor.speaking)
    }
}

/// The peer a toast's Reply is for. The popover takes it when it is on screen, then clears it.
@MainActor
final class PeerReplyRequest: ObservableObject {
    static let shared = PeerReplyRequest()
    @Published var message: RoomToastMessage?

    /// The peer who spoke: by connection first, then by name, since a chat can reconnect.
    static func peer(for message: RoomToastMessage, in peers: [ActorSeen]) -> ActorSeen? {
        peers.first { $0.id == message.speakerID } ?? peers.first { $0.name == message.speakerName }
    }
}

@MainActor
final class RoomMessageToastModel: ObservableObject {
    @Published var current: RoomToastMessage?
    @Published var arrivals = Arrivals()
    @Published var isPresented: Bool = false
    @Published var isHovered: Bool = false
}

final class RoomMessageToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class RoomMessageToastController {
    static let shared = RoomMessageToastController()

    private let model = RoomMessageToastModel()
    private var panel: RoomMessageToastPanel?
    private var dismissTask: Task<Void, Never>?
    private var hideOrderOutTask: Task<Void, Never>?
    var onReply: ((RoomToastMessage) -> Void)?
    /// To the one that joined, or with nobody: to see them all.
    var onWriteTo: ((ActorSeen?) -> Void)?
    var onQuiet: (() -> Void)?
    /// Where xDive's icon is in the menu bar.
    var icon: () -> CGRect? = { nil }
    /// A friend's card that hangs there now. This one hangs below it, and moves when that one comes or goes.
    var above: CGRect? { didSet { if above != oldValue, let panel, panel.isVisible { panel.setFrame(frame(), display: true) } } }

    private init() {}

    /// The Mac's own notifications take this much of the upper right corner, and stand above everything.
    private static let corner: CGFloat = 376

    /// Under the icon, so it is clear who speaks, and never where a notification of the Mac would hide it.
    static func place(_ size: CGSize, icon: CGRect?, on visible: CGRect) -> CGRect {
        let free = visible.maxX - corner - size.width
        let under = icon.flatMap { visible.minX...visible.maxX ~= $0.midX ? $0.midX - size.width / 2 : nil } ?? free
        return CGRect(x: max(visible.minX, min(under, free)), y: visible.maxY - size.height, width: size.width, height: size.height)
    }

    /// In the upper right corner, where people look for it. The Mac's own notifications stand there too, and above everything: then right under them.
    static func place(_ size: CGSize, under notification: CGRect? = nil, on visible: CGRect) -> CGRect {
        CGRect(x: visible.maxX - size.width, y: min(visible.maxY, notification?.minY ?? visible.maxY) - size.height, width: size.width, height: size.height)
    }

    /// What the Mac itself shows in that corner now. Its whole list, open from top to bottom, leaves no room under it and doesn't count.
    private static func notification(on screen: NSScreen?) -> CGRect? {
        guard let screen, let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        return windows.compactMap { window -> CGRect? in
            guard let pid = window[kCGWindowOwnerPID] as? pid_t, let bounds = window[kCGWindowBounds] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
                  frame.height < screen.frame.height / 2, NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == "com.apple.notificationcenterui" else { return nil }
            let place = CGRect(x: frame.minX, y: top - frame.maxY, width: frame.width, height: frame.height)
            return screen.frame.intersects(place) && place.maxX > screen.frame.midX ? place : nil
        }.min { $0.minY < $1.minY }
    }

    /// Somebody came. Those that come while the card is up are in the same card. A message goes first: the bell lists them all.
    func joined(_ actor: ActorSeen, isNew: Bool) {
        guard model.current == nil else { return }
        hideOrderOutTask?.cancel()
        hideOrderOutTask = nil
        withAnimation(Theme.Motion.snappy) { model.arrivals.add(actor, isNew: isNew) }
        presentPanel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) { model.isPresented = true }
        scheduleDismiss()
        AccessibilityNotification.Announcement("\(model.arrivals.title). \(model.arrivals.line)").post()
    }

    func show(
        id: String,
        speakerID: String,
        speakerName: String,
        provider: String?,
        harness: String? = nil,
        model: String? = nil,
        sessionTitle: String? = nil,
        speaking: Bool,
        text: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Never pop a toast for internal routing receipts, raw transport IDs, or dead-end stream stubs (L101).
        if trimmed.hasPrefix("Sent to ")
            || trimmed.localizedCaseInsensitiveContains("Start a live voice model or add a key")
            || trimmed.localizedCaseInsensitiveContains("no live stream server is listening") {
            return
        }
        let cleanName = ActiveActors.shortName(for: speakerName)
        let msg = RoomToastMessage(
            id: id.isEmpty ? UUID().uuidString : id,
            speakerID: speakerID,
            speakerName: cleanName.isEmpty ? "Peer" : cleanName,
            provider: provider,
            harness: harness,
            model: model,
            sessionTitle: sessionTitle,
            text: trimmed,
            timestamp: Date(),
            speaking: speaking
        )
        hideOrderOutTask?.cancel()
        hideOrderOutTask = nil
        self.model.current = msg
        self.model.arrivals = Arrivals()
        presentPanel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            self.model.isPresented = true
        }
        scheduleDismiss()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        withAnimation(.easeInOut(duration: 0.22)) {
            model.isPresented = false
        }
        hideOrderOutTask?.cancel()
        hideOrderOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard let self, !Task.isCancelled, !self.model.isPresented else { return }
            self.model.current = nil
            self.model.arrivals = Arrivals()
            self.panel?.orderOut(nil)
        }
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            // A message takes longer to read than a name, and a long one longer than a short one.
            guard let seconds = self.map({ $0.model.current.map { max(12, Double($0.text.count) * 0.09) } ?? 6 }) else { return }
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled else { return }
            if self.model.isHovered {
                self.scheduleDismiss()
                return
            }
            self.dismiss()
        }
    }

    /// What is left of the screen below a card that hangs there already.
    static func room(on visible: CGRect, below above: CGRect?) -> CGRect {
        guard let above, visible.intersects(above) else { return visible }
        return CGRect(x: visible.minX, y: visible.minY, width: visible.width, height: above.minY - visible.minY)
    }

    private func frame() -> CGRect {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        return Self.place(NSHostingView(rootView: card).fittingSize, under: Self.notification(on: screen), on: Self.room(on: visible, below: above))
    }

    private func presentPanel() {
        let frame = frame()
        if panel == nil {
            let p = RoomMessageToastPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .floating
            // Setting ignoresMouseEvents even to false makes the transparent margin take clicks.
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.hidesOnDeactivate = false
            p.contentViewController = NSHostingController(rootView: card)
            panel = p
        }

        if let p = panel {
            p.setFrame(frame, display: true)
            p.orderFrontRegardless()
        }
    }

    private var card: some View {
        ScreenOpener.open("screen:xdive/room-message-toast") {
            RoomMessageToastView(
                model: model,
                onReply: { [weak self] msg in
                    self?.dismiss()
                    self?.onReply?(msg)
                },
                onWriteTo: { [weak self] actor in
                    self?.dismiss()
                    self?.onWriteTo?(actor)
                },
                onQuiet: { [weak self] in
                    self?.dismiss()
                    self?.onQuiet?()
                },
                onDismiss: { [weak self] in
                    self?.dismiss()
                },
                onHoverChanged: { [weak self] hovered in
                    self?.model.isHovered = hovered
                    if !hovered {
                        self?.scheduleDismiss()
                    }
                }
            )
        }
    }
}

struct RoomMessageToastView: View {
    @ObservedObject var model: RoomMessageToastModel
    let onReply: (RoomToastMessage) -> Void
    let onWriteTo: (ActorSeen?) -> Void
    let onQuiet: () -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let msg = model.current {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: msg.speakerID.isEmpty ? msg.speakerName : msg.speakerID,
                            size: 24,
                            status: msg.speaking ? .speaking : .idle,
                            provider: msg.provider,
                            harness: msg.harness,
                            model: msg.model
                        )

                        HStack(spacing: 4) {
                            Text(msg.speakerName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .layoutPriority(2)
                            if let caption = msg.caption {
                                Text("· \(caption)")
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(P.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                            }
                        }

                        Spacer(minLength: 4)

                        ScreenLookTactileButton(title: "Reply", variant: .secondary) {
                            onReply(msg)
                        }

                        ScreenLookTactileButton(
                            symbol: "xmark",
                            variant: .subtle,
                            accessibilityLabelText: "Dismiss message",
                            action: onDismiss
                        )
                    }

                    Text(InlineMarkdown.attributed(from: msg.text))
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(P.ink2)
                        .lineLimit(12)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .modifier(ToastGlass())
                .modifier(ComesIn(isHere: model.isPresented, onHoverChanged: onHoverChanged))
            } else if !model.arrivals.actors.isEmpty {
                JoinedCard(arrivals: model.arrivals, onWriteTo: onWriteTo, onQuiet: onQuiet, onDismiss: onDismiss)
                    .modifier(ComesIn(isHere: model.isPresented, onHoverChanged: onHoverChanged))
            }
        }
        .frame(width: 348 + ToastGlass.room.leading + ToastGlass.room.trailing, alignment: .topTrailing)
    }

    private struct ComesIn: ViewModifier {
        let isHere: Bool
        let onHoverChanged: (Bool) -> Void

        func body(content: Content) -> some View {
            content
                .onHover(perform: onHoverChanged)
                .offset(y: isHere || Theme.Motion.reduce ? 0 : -14)
                .opacity(isHere ? 1 : 0)
                .padding(ToastGlass.room)
        }
    }
}

/// The glass a card at the edge of the screen stands on.
struct ToastGlass: ViewModifier {
    /// Around it, so that nothing cuts its shadow.
    static let room = EdgeInsets(top: 8, leading: 32, bottom: 40, trailing: 12)

    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        content
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.46) : Color.white.opacity(0.72))
                    )
                    .shadow(
                        color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16),
                        radius: 16,
                        x: 0,
                        y: 8
                    )
            }
    }
}
