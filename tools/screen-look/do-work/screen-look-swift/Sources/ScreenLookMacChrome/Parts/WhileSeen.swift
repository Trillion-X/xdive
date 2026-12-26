// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/WhileSeen.swift
//
// PURPOSE
//   Nothing has to move or redraw where nobody can see it. macOS says when a window is closed, covered, hidden or on
//   another Space, a phone when its app is put away, and a watch when the wrist goes down. These parts listen, so what is
//   inside rests, and catches up when it can be seen again.
//
// NON-NEGOTIABLE INVARIANTS
//   1. Motion that never ends goes through `TimelineWhileSeen`. An animation with `repeatForever` and a plain `TimelineView`
//      go on in a window that was put away, and take a whole processor there.
//   2. Everything with the same pace, up to 30 pictures a second, is drawn in one pass, by one clock. SwiftUI's own
//      timeline goes through its whole window at the screen's rate (120 times a second) whatever pace it is given.

#if os(macOS)
import AppKit
#elseif os(watchOS)
import WatchKit
#else
import UIKit
#endif
import Combine
import SwiftUI

/// Motion, at most `framesPerSecond` pictures a second. It stops while its window can't be seen.
public struct TimelineWhileSeen<Look: Equatable, Content: View>: View {
    private let framesPerSecond: Double
    private let paused: Bool
    private let look: (Date) -> Look
    private let content: (Look) -> Content
    @State private var isSeen = true

    /// `look` says how it looks at a moment. Up to 30 pictures a second, a moment that looks like the one before is not drawn.
    public init(framesPerSecond: Double = 30, paused: Bool = false, look: @escaping (Date) -> Look, @ViewBuilder content: @escaping (Look) -> Content) {
        self.framesPerSecond = framesPerSecond
        self.paused = paused
        self.look = look
        self.content = content
    }

    public var body: some View {
        if framesPerSecond > 30 {
            TimelineView(.animation(minimumInterval: 1 / framesPerSecond, paused: paused || !isSeen)) { content(look($0.date)) }
                .background { WindowSight { isSeen = $0 } }
        } else {
            OnAClock(framesPerSecond: paused ? nil : framesPerSecond, look: look, content: content)
        }
    }
}

public extension TimelineWhileSeen where Look == Date {
    init(framesPerSecond: Double = 30, paused: Bool = false, @ViewBuilder content: @escaping (Date) -> Content) {
        self.init(framesPerSecond: framesPerSecond, paused: paused, look: { $0 }, content: content)
    }
}

/// Looks at each beat of the clock for its pace, and draws when it looks different. No pace: it rests.
private struct OnAClock<Look: Equatable, Content: View>: View {
    let framesPerSecond: Double?
    let look: (Date) -> Look
    let content: (Look) -> Content
    @StateObject private var hand = Hand()

    var body: some View {
        content(hand.drawn(look))
            .onChange(of: framesPerSecond, initial: true) { _, pace in hand.pace = pace }
            .tells(hand.sight)
    }

    @MainActor private final class Hand: ObservableObject {
        @Published private var date = Date()
        private var look: ((Date) -> Look)?
        private var last: Look?
        private var following: AnyCancellable?
        private var watching: AnyCancellable?
        /// Asked directly: a view that was taken out of its window draws no more, so nothing it would draw can stop the clock.
        let sight = Sight()
        var pace: Double? { didSet { if pace != oldValue { follow() } } }

        init() {
            watching = sight.changes.sink { [weak self] _ in self?.follow() }
        }

        func drawn(_ look: @escaping (Date) -> Look) -> Look {
            let now = look(date)
            (self.look, last) = (look, now)
            return now
        }

        private func follow() {
            following = (sight.isSeen ? pace : nil).map { Clocks.clock($0).sink { [weak self] now in
                if let self, look?(now) != last { date = now }
            } }
        }
    }
}

/// One clock for each pace in the whole app. It runs while somebody follows it.
@MainActor private enum Clocks {
    private static var made: [Double: Publishers.Autoconnect<Timer.TimerPublisher>] = [:]

    static func clock(_ framesPerSecond: Double) -> Publishers.Autoconnect<Timer.TimerPublisher> {
        let every = 1 / framesPerSecond
        let clock = made[framesPerSecond] ?? Timer.publish(every: every, tolerance: every / 10, on: .main, in: .common).autoconnect()
        made[framesPerSecond] = clock
        return clock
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
        onTheMainThread { follower.follow(wrappedValue, while: sight) }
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
                onTheMainThread { if sight?.isSeen ?? true { self?.objectWillChange.send() } else { self?.missedAChange = true } }
            }.store(in: &following)
            sight?.changes.sink { [weak self] isSeen in
                guard let self, isSeen, missedAChange else { return }
                missedAChange = false
                objectWillChange.send()
            }.store(in: &following)
        }
    }
}

/// An object can change on another thread, and SwiftUI may then draw there. It only warns about that, so this waits its turn.
private func onTheMainThread(_ work: @escaping @MainActor () -> Void) {
    if Thread.isMainThread { MainActor.assumeIsolated(work) } else { DispatchQueue.main.async { work() } }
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
    @State private var isSeen = true
    @State private var timesForward = 0
    #if os(macOS)
    private static let cameForward = NSApplication.didBecomeActiveNotification
    #elseif os(watchOS)
    private static let cameForward = WKApplication.didBecomeActiveNotification
    #else
    private static let cameForward = UIApplication.didBecomeActiveNotification
    #endif

    func body(content: Content) -> some View {
        content
            .task(id: isSeen ? timesForward : nil) {
                if isSeen { await refresh() }
            }
            .onReceive(NotificationCenter.default.publisher(for: Self.cameForward)) { _ in
                timesForward += 1
            }
            .onReceive(sight.map { $0.changes.eraseToAnyPublisher() } ?? Empty().eraseToAnyPublisher()) { isSeen = $0 }
    }
}

private struct RestsWhileUnseen: ViewModifier {
    @State private var sight = Sight()

    func body(content: Content) -> some View {
        content
            .environment(\.sight, sight)
            .tells(sight)
    }
}

private extension View {
    func tells(_ sight: Sight) -> some View {
        background { WindowSight { sight.windowIsSeen = $0 } }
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

#if os(macOS)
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
#elseif os(watchOS)
/// Passes on whether the app is in front and the wrist up. It takes no room and draws nothing.
private struct WindowSight: View {
    let tell: (Bool) -> Void
    @Environment(\.scenePhase) private var phase

    init(tell: @escaping (Bool) -> Void) { self.tell = tell }

    var body: some View {
        Color.clear.frame(width: 0, height: 0).onChange(of: phase, initial: true) { tell(phase == .active) }
    }
}
#else
/// Passes on whether the app is on the screen, and this in its window. It takes no room and draws nothing.
private struct WindowSight: UIViewRepresentable {
    let tell: (Bool) -> Void

    func makeUIView(context: Context) -> Listener { Listener(frame: .zero) }
    func updateUIView(_ listener: Listener, context: Context) { listener.tell = tell }
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: Listener, context: Context) -> CGSize? { .zero }

    final class Listener: UIView {
        var tell: (Bool) -> Void = { _ in }
        private var told = true
        private var isAway = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(putAway), name: UIApplication.didEnterBackgroundNotification, object: nil)
            center.addObserver(self, selector: #selector(broughtBack), name: UIApplication.willEnterForegroundNotification, object: nil)
        }

        required init?(coder: NSCoder) { nil }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            // SwiftUI can be the one that moves it, so tell it after.
            DispatchQueue.main.async { [weak self] in self?.settle() }
        }

        @objc private func putAway() { isAway = true; settle() }
        @objc private func broughtBack() { isAway = false; settle() }

        private func settle() {
            let isSeen = window != nil && !isAway
            guard isSeen != told else { return }
            told = isSeen
            tell(isSeen)
        }
    }
}
#endif
