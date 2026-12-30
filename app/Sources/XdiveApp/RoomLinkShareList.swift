import AppKit
import Combine
import SwiftUI

/// The Mac's own share list, for a room's link. Opening it starts nothing. Picking a way to send it does, because the
/// friend may open the link from then on. A pick counts even if they cancel in Messages or Mail: macOS doesn't promise
/// to report a sent message for every service, and a friend who comes in to no picture is worse than a screen that is
/// ready while nobody has the link.
@MainActor
final class RoomLinkShareList: NSObject, @preconcurrency NSSharingServicePickerDelegate {
    /// Kept here, not by the view that opened it, so a pick still counts if that view closes meanwhile.
    private static var current: RoomLinkShareList?
    /// When macOS closed the last list without a pick, in the time its events have.
    private static var closedAt: TimeInterval?

    private let link: String
    private let sharing: LiveSurfaceShareController
    private let onOpenChanged: (Bool) -> Void
    private var picker: NSSharingServicePicker?
    private var watching: [AnyCancellable] = []
    private var isOpen = true

    init(link: String, sharing: LiveSurfaceShareController, onOpenChanged: @escaping (Bool) -> Void) {
        self.link = link
        self.sharing = sharing
        self.onOpenChanged = onOpenChanged
    }

    static func open(_ link: String, sharing: LiveSurfaceShareController, from view: NSView, onOpenChanged: @escaping (Bool) -> Void) {
        guard !pressCloses(begun: pressBegan), let window = view.window, let items = items(link) else { return }
        let list = RoomLinkShareList(link: link, sharing: sharing, onOpenChanged: onOpenChanged)
        list.isInFront()
        let picker = NSSharingServicePicker(items: items)
        picker.delegate = list
        list.picker = picker
        onOpenChanged(true)
        list.closeWithout(window)
        picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
    }

    /// A second press on what opened the list closes it. macOS may have done that already when the mouse went down, and then
    /// the end of the same click must not open it again.
    static func pressCloses(begun: TimeInterval?) -> Bool {
        defer { closedAt = nil }
        if closeOpen() { return true }
        guard let begun, let closedAt else { return false }
        return closedAt >= begun
    }

    /// When the mouse went down for the click that is answered now. Nil for a key or a screen reader.
    private static var pressBegan: TimeInterval? {
        guard NSApp?.currentEvent?.type == .leftMouseUp else { return nil }
        return ProcessInfo.processInfo.systemUptime - CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .leftMouseDown)
    }

    /// A plain link. Wrapped in a title and icon of its own, macOS lists no app that takes it.
    static func items(_ link: String) -> [Any]? {
        guard let url = URL(string: link), url.host != nil else { return nil }
        return ["Come join me, I'm sharing my screen.", url]
    }

    /// macOS doesn't report a list that ends because the window under it went away (seen on macOS 15.7), and Invite would
    /// stay on the screen for good. A list with a link that no longer works closes too, before anybody sends it.
    func closeWithout(_ window: NSWindow) {
        watching = [
            window.publisher(for: \.isVisible).filter { !$0 }.sink { [weak self] _ in MainActor.assumeIsolated { self?.close() } },
            sharing.$shareLink.filter { [link] in $0 != link }.sink { [weak self] _ in MainActor.assumeIsolated { self?.close() } },
        ]
    }

    func isInFront() { Self.current = self }

    /// Escape. Nothing is sent. False when no list is open.
    static func closeOpen() -> Bool {
        guard let current, current.isOpen else { return false }
        current.close()
        return true
    }

    private func close() {
        picker?.close()
        ended()
    }

    private func ended() {
        guard isOpen else { return }
        isOpen = false
        watching = []
        onOpenChanged(false)
    }

    /// `service` is nil when the list was closed without a pick.
    func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        if isOpen, service == nil { Self.closedAt = ProcessInfo.processInfo.systemUptime }
        ended()
        // The room may have closed, or its link changed, while the list was open.
        if service != nil, sharing.shareLink == link { sharing.linkHandedOut() }
    }
}

/// Where the list opens from.
struct ShareListAnchor: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_: NSView, context: Context) {}
}
