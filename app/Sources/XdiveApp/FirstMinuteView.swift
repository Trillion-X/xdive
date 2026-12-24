import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// xdive's own cursor and what it says now, in the small window that flies with it.
struct FirstMinuteView: View {
    @ObservedObject var guide: FirstMinuteGuide

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The window, and where in it the arrow points: near the side its card doesn't hang to.
    static let size = CGSize(width: 400, height: 400)
    static func tip(onLeft: Bool) -> CGPoint { CGPoint(x: onLeft ? size.width - 48 : 32, y: 32) }

    var body: some View {
        let rows = look.rows(CursorLook.self), tip = Self.tip(onLeft: guide.onLeft), near = rows.card(of: CGSize(width: rows.ask.width, height: 0), onLeft: guide.onLeft).origin
        ZStack(alignment: .topLeading) {
            Color.clear
            if let card = guide.card {
                ask(card)
                    .offset(x: tip.x + near.x, y: tip.y + near.y)
                    .transition(.scale(scale: reduceMotion ? 1 : rows.motion.appearScale, anchor: UnitPoint(x: tip.x / Self.size.width, y: tip.y / Self.size.height)).combined(with: .opacity))
            }
            CursorPointer(colour: look.colour(guide.look.colour, scheme: .light), plays: guide.plays)
                .scaleEffect(guide.isHere || reduceMotion ? 1 : rows.motion.appearScale, anchor: .topLeading)
                .opacity(guide.isHere ? 1 : 0)
                .offset(x: tip.x - rows.pointer.tip.x, y: tip.y - rows.pointer.tip.y)
        }
        .frame(width: Self.size.width, height: Self.size.height, alignment: .topLeading)
        .animation(rows.motion.open.animation(reduceMotion: reduceMotion), value: guide.card)
        .animation(rows.motion.appear.animation(reduceMotion: reduceMotion), value: guide.isHere)
        .onChange(of: guide.card?.id) {
            guard let words = guide.card?.words else { return }
            AccessibilityNotification.Announcement([words.title, words.text].compactMap { $0 }.joined(separator: " ")).post()
        }
    }

    private func ask(_ card: FirstMinuteGuide.Card) -> some View {
        CursorAsk(title: card.words.title, text: card.words.text, note: card.words.note, press: card.words.press, later: card.words.later,
                  isBusy: guide.isBusy, onPress: guide.press, onLater: guide.goOn) {
            switch card.shows {
            case .nothing: EmptyView()
            case .apps: apps
            case .keys(let keys): HStack(spacing: Theme.Space.s6) { ForEach(keys, id: \.self) { Keycap(text: $0, lit: guide.held.contains($0), raised: true) } }
            case .login:
                SettingsToggleRow(title: "Open xdive when I log in", isOn: guide.opensAtLogin) { guide.opensAtLogin = $0 }
                    .padding(.horizontal, -CGFloat(look.rows(RowLook.self).horizontalPadding))  // its words start where the others do
            }
        }
        .id(card.id)
        .transition(.opacity)
    }

    private var apps: some View {
        WrapLayout(look: look, spacing: Theme.Space.s8) {
            ForEach(guide.apps) { app in
                let isOut = guide.leftOut.contains(app.id), isIn = guide.joined.contains(app.id)
                Button { guide.leave(app) } label: {
                    ProviderLogoView(provider: app.id, maker: app.maker, size: 24)
                        .opacity(isOut ? 0.3 : 1)
                        .plays(isIn ? MotionCall("hop") : nil)
                }
                .buttonStyle(TactilePressStyle(isIcon: true))
                .iconTooltip(isOut ? "\(app.name) stays out" : app.name)
                .accessibilityAddTraits(isOut ? [] : .isSelected)
            }
        }
    }
}

/// The small window that flies. It lies over other windows and under what macOS asks, and takes nobody's keyboard.
final class FirstMinuteWindow: KeyablePanel {
    private(set) var guide: FirstMinuteGuide?
    private var frames: CADisplayLink?
    private var last = 0.0
    private var looks: Task<Void, Never>?

    @MainActor convenience init(_ guide: FirstMinuteGuide) {
        self.init(contentRect: NSRect(origin: .zero, size: FirstMinuteView.size), floatingLevel: .floating, resizable: false)
        self.guide = guide
        (reDispatchesFirstClickWhenInactive, hasShadow, isReleasedWhenClosed, isMovableByWindowBackground) = (false, false, false, true)
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        animationBehavior = .none
        setAccessibilityLabel("xdive")
        setClickThroughContent(ScreenOpener.open("screen:xdive/first-minute") { FirstMinuteView(guide: guide) })
        NotificationCenter.default.addObserver(self, selector: #selector(hasMoved), name: NSWindow.didMoveNotification, object: self)
        guide.onMove = { [weak self] in self?.follow() }
    }

    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }

    /// What an AI clicks or types is never your answer.
    override func sendEvent(_ event: NSEvent) {
        if !InjectedInput.isOurs(event.cgEvent) { super.sendEvent(event) }
    }

    override func cancelOperation(_ sender: Any?) { guide?.goOn() }

    @MainActor func begin() {
        guard let guide else { return }
        guide.begin()
        place()
        // Opened by you just now: Return and Escape are its. Else your keyboard stays where it is.
        if NSApp.isActive { makeKeyAndOrderFront(nil) } else { orderFrontRegardless() }
        follow()
        looks = Task { @MainActor [weak self] in
            while !Task.isCancelled, let self, let guide = self.guide {
                guide.look()
                if case .keys? = guide.card?.shows { guide.keysAre(NSEvent.modifierFlags) }
                let shows = if case .keys? = guide.card?.shows { true } else { false }
                try? await Task.sleep(for: .seconds(shows ? 0.05 : guide.look.seconds.looks))
            }
        }
    }

    @MainActor func end() {
        looks?.cancel()
        frames?.invalidate()
        (looks, frames) = (nil, nil)
        Task { @MainActor in  // it gets small and is gone
            try? await Task.sleep(for: .seconds(0.3))
            orderOut(nil)
        }
    }

    // MARK: Where it is

    @MainActor private func place() {
        guard let guide else { return }
        let tip = guide.glide.current, inside = FirstMinuteView.tip(onLeft: guide.onLeft)
        setFrameTopLeftPoint(NSPoint(x: tip.x - inside.x, y: Displays.main.heightPt - (tip.y - inside.y)))
    }

    @MainActor private func follow() {
        guard frames == nil, let view = contentView else { return }
        last = 0
        let link = view.displayLink(target: self, selector: #selector(frame(_:)))
        link.add(to: .main, forMode: .common)
        frames = link
    }

    @MainActor @objc private func frame(_ link: CADisplayLink) {
        let goesOn = guide?.fly(by: last == 0 ? link.duration : min(0.05, link.timestamp - last)) ?? false
        last = link.timestamp
        place()
        if !goesOn {
            frames?.invalidate()
            frames = nil
        }
    }

    /// You carried it somewhere else.
    @MainActor @objc private func hasMoved() {
        guard frames == nil, let guide, NSEvent.pressedMouseButtons & 1 == 1 else { return }
        let inside = FirstMinuteView.tip(onLeft: guide.onLeft)
        guide.moved(to: CGPoint(x: frame.minX + inside.x, y: Displays.main.heightPt - frame.maxY + inside.y))
    }
}
