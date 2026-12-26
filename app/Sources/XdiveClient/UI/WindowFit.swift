import AppKit
import SwiftUI

/// Keeps a window around something that grows and shrinks in an animation. What gets larger has its room at once. What
/// gets smaller is still drawn large on its way there, so the window follows when it has arrived, or it would cut the
/// round corners off. The shadow follows what is drawn.
@MainActor
public final class WindowFit {
    private weak var window: NSWindow?
    private var smaller: Task<Void, Never>?

    public init(_ window: NSWindow) { self.window = window }

    /// `atOnce` while somebody pulls at the window's edge: then nothing is on its way.
    public func fit(_ next: CGRect, atOnce: Bool = false) {
        smaller?.cancel()
        guard let window else { return }
        let now = window.frame
        let onlySmaller = next != now && now.insetBy(dx: -1, dy: -1).contains(next) && abs(next.midX - now.midX) <= 1
        castShadow()
        guard onlySmaller, !atOnce, !Theme.Motion.reduce else { return window.setFrame(next, display: true) }
        smaller = Task { [weak window] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let window, !Task.isCancelled else { return }
            window.setFrame(next, display: true)
            window.invalidateShadow()
        }
    }

    /// What grows is drawn at its full size a moment later.
    public func castShadow() {
        for later in [0, 0.15, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + later) { [weak window = window] in window?.invalidateShadow() }
        }
    }
}

public extension View {
    /// Hangs at one edge of its window, with room to spare and while it is still too tall for it. SwiftUI lays whatever is
    /// too tall for its window into the middle of it, so what grew before its window did jumped by half of that. Asked
    /// without a height, it says how tall it wants to be.
    func hangsInItsWindow(_ edge: VerticalEdge = .top) -> some View { HangsInItsWindow(edge: edge) { self } }
}

private struct HangsInItsWindow: Layout {
    let edge: VerticalEdge

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let own = subviews.first?.sizeThatFits(proposal) ?? .zero, room = proposal.height ?? 0
        return CGSize(width: max(own.width, proposal.width ?? 0), height: room > 0 ? room : own.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: edge == .top ? bounds.minY : bounds.maxY), anchor: edge == .top ? .top : .bottom, proposal: proposal)
    }
}
