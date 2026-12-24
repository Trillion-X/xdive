import AppKit
import Combine
import SwiftUI

// Nothing has to move or redraw where nobody can see it. macOS says when a window is closed, covered, hidden or on
// another Space. These parts listen, so what is inside rests, and catches up when it can be seen again.

/// A `TimelineView` for motion. It draws at most `framesPerSecond`, and stops while its window can't be seen.
public struct TimelineWhileSeen<Content: View>: View {
    private let framesPerSecond: Double
    private let paused: Bool
    private let content: (Date) -> Content
    @ViewState private var isSeen = true

    public init(framesPerSecond: Double = 30, paused: Bool = false, @ViewBuilder content: @escaping (Date) -> Content) {
        self.framesPerSecond = framesPerSecond
        self.paused = paused
        self.content = content
    }

    public var body: some View {
        TimelineView(.animation(minimumInterval: 1 / framesPerSecond, paused: paused || !isSeen)) { context in
            content(context.date)
        }
        .background { WindowSight { isSeen = $0 } }
    }
}

/// `@ObservedObject` for a view inside `restsWhileUnseen()`: while that view can't be seen, changes to the object wait,
/// and the view draws them all at once when it is seen again. Anywhere else it is an `@ObservedObject`.
@MainActor @propertyWrapper
public struct ObservedWhileSeen<Object: ObservableObject>: DynamicProperty {
    public var wrappedValue: Object
    @Environment(\.sight) private var sight
    @StateObject private var follower = Follower()

    public init(wrappedValue: Object) {
        self.wrappedValue = wrappedValue
    }

    public var projectedValue: ObservedObject<Object>.Wrapper {
        ObservedObject(wrappedValue: wrappedValue).projectedValue
    }

    nonisolated public func update() {
        MainActor.assumeIsolated { follower.follow(wrappedValue, while: sight) }
    }

    @MainActor private final class Follower: ObservableObject {
        private weak var object: Object?
        private weak var sight: Sight?
        private var following: Set<AnyCancellable> = []
        private var missedAChange = false

        func follow(_ object: Object, while sight: Sight?) {
            guard object !== self.object || sight !== self.sight else { return }
            (self.object, self.sight, following) = (object, sight, [])
            object.objectWillChange.sink { [weak self, weak sight] _ in
                if sight?.isSeen ?? true { self?.objectWillChange.send() } else { self?.missedAChange = true }
            }.store(in: &following)
            sight?.changes.sink { [weak self] isSeen in
                guard let self, isSeen, missedAChange else { return }
                missedAChange = false
                objectWillChange.send()
            }.store(in: &following)
        }
    }
}

public extension View {
    /// Lets every `@ObservedWhileSeen` object in this view rest while the view is out of its window, or while nobody
    /// can see that window.
    func restsWhileUnseen() -> some View {
        modifier(RestsWhileUnseen())
    }

    /// Runs `refresh` each time this view is seen, and each time the app comes forward while it is. For what can change
    /// outside the app, such as a permission or a file. Slow reads belong off the main thread: the view draws first.
    func refreshesWhenSeen(_ refresh: @escaping @MainActor () async -> Void) -> some View {
        modifier(RefreshesWhenSeen(refresh: refresh))
    }
}

private struct RefreshesWhenSeen: ViewModifier {
    let refresh: @MainActor () async -> Void
    @Environment(\.sight) private var sight
    @ViewState private var isSeen = true
    @ViewState private var timesForward = 0

    func body(content: Content) -> some View {
        content
            .task(id: isSeen ? timesForward : nil) {
                if isSeen { await refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                timesForward += 1
            }
            .onReceive(sight.map { $0.changes.eraseToAnyPublisher() } ?? Empty().eraseToAnyPublisher()) { isSeen = $0 }
    }
}

private struct RestsWhileUnseen: ViewModifier {
    @ViewState private var sight = Sight()

    func body(content: Content) -> some View {
        content
            .environment(\.sight, sight)
            .background { WindowSight { sight.windowIsSeen = $0 } }
            .onAppear { sight.isInWindow = true }
            .onDisappear { sight.isInWindow = false }
    }
}

/// Whether a person can see a view. It counts as seen until something says otherwise, so a picture, a test, and the
/// first moment of a new window all draw.
@MainActor private final class Sight {
    let changes = PassthroughSubject<Bool, Never>()
    var isInWindow = true { didSet { settle() } }
    var windowIsSeen = true { didSet { settle() } }
    private(set) var isSeen = true

    private func settle() {
        guard isSeen != (isInWindow && windowIsSeen) else { return }
        isSeen.toggle()
        changes.send(isSeen)
    }
}

private extension EnvironmentValues {
    var sight: Sight? {
        get { self[SightKey.self] }
        set { self[SightKey.self] = newValue }
    }
}

private struct SightKey: EnvironmentKey {
    static let defaultValue: Sight? = nil
}

/// Passes on what macOS says about the window this is in. It takes no room and draws nothing.
private struct WindowSight: NSViewRepresentable {
    let tell: (Bool) -> Void

    func makeNSView(context: Context) -> Listener { Listener() }
    func updateNSView(_ listener: Listener, context: Context) { listener.tell = tell }
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Listener, context: Context) -> CGSize? { .zero }

    final class Listener: NSView {
        var tell: (Bool) -> Void = { _ in }
        private var told = true

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let changed = NSWindow.didChangeOcclusionStateNotification
            NotificationCenter.default.removeObserver(self, name: changed, object: nil)
            guard let window else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(sightChanged), name: changed, object: window)
            // This view may have left while its window was closed. SwiftUI can be the one that moves it, so tell it after.
            if !told { DispatchQueue.main.async { [weak self] in self?.settle(!window.isVisible || window.canBeSeen) } }
        }

        @objc private func sightChanged() {
            settle(window?.canBeSeen ?? false)
        }

        private func settle(_ isSeen: Bool) {
            guard isSeen != told else { return }
            told = isSeen
            tell(isSeen)
        }
    }
}

private extension NSWindow {
    var canBeSeen: Bool { occlusionState.contains(.visible) }
}
