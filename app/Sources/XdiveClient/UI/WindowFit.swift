import AppKit
import SwiftUI

/// Make room for growth immediately. On the way back, keep the corners inside the window until the spring settles.
@MainActor
public final class WindowFit {
    private weak var window: NSWindow?
    private var smaller: Task<Void, Never>?
    private var pending: CGRect?

    public init(_ window: NSWindow) { self.window = window }

    public func fit(_ next: CGRect, atOnce: Bool = false) {
        guard let window else { return }
        let now = window.frame
        if pending == next, !atOnce, now != next { return }
        smaller?.cancel()
        pending = nil
        guard now != next else { return }
        let shrinks = now.insetBy(dx: -1, dy: -1).contains(next) && abs(next.midX - now.midX) <= 1
        guard shrinks, !atOnce, !Theme.Motion.reduce else {
            window.setFrame(next, display: true)
            return redrawShadow()
        }
        pending = next
        smaller = Task { [weak self, weak window] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self, let window else { return }
            pending = nil
            guard window.frame == now else { return } // A drag has taken over.
            window.setFrame(next, display: true)
            redrawShadow()
        }
    }

    /// macOS takes the shadow from the pixels already drawn, even when the new frame is still empty.
    public func redrawShadow() {
        window?.invalidateShadow()
        for delay in [0.0, 0.15, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak window = window] in window?.invalidateShadow() }
        }
    }
}

public extension View {
    /// SwiftUI normally centres an oversized view. Keep its edge still when its window is a frame behind.
    func hangsInItsWindow(_ edge: VerticalEdge = .top) -> some View { HangsInItsWindow(edge: edge) { self } }
}

private struct HangsInItsWindow: Layout {
    let edge: VerticalEdge

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let own = subviews.first?.sizeThatFits(proposal) ?? .zero
        guard let height = proposal.height, height.isFinite, height > 0 else { return own }
        return CGSize(width: own.width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let top = edge == .top
        subviews.first?.place(at: CGPoint(x: bounds.midX, y: top ? bounds.minY : bounds.maxY),
                              anchor: top ? .top : .bottom, proposal: proposal)
    }
}
