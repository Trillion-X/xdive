import AppKit
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// What the question has beside the shared part (`mac-look-app/ask-to-see.json`). Its words and the cursor's colour are those of the first
/// minute (card `eyes`).
struct AskToSeeLook: LookRows {
    static var key: String { "ask-to-see" }
    struct Scene: Codable, Sendable {
        /// The scene in the window, and how wide the stage is that it shows in small.
        var wide, high, stage: Double
        /// The windows that stand on it.
        var windows: [Window]
        /// How strong a window is in the dark and in the light, and the light itself and how far it reaches.
        var dark, lit, glow, far: Double
        /// How big the cursor is, against its size on the desktop.
        var cursor: Double
        /// The second that a picture shows, and whoever has motion reduced.
        var still: Double
    }
    struct Window: Codable, Sendable {
        var x, y, width, height: Double
        /// How long the lines in it are, as parts of its width.
        var lines: [Double]
        var frame: CGRect { CGRect(x: x, y: y, width: width, height: height) }
    }
    struct Choice: Codable, Sendable { var name, screen, app, pick, apps: String; var wide, appWide: Double }

    /// What stands over the question when an AI wants to look.
    var wants: String
    var scene: Scene
    var choice: Choice
}

/// "May your AIs see your screen?", when it has to be asked outside the first minute: another company would get what they see, somebody said
/// "Later" and now wants something that needs it, or an AI wants to look for what they asked it. Then it's this AI that looks round in the
/// scene of the first minute, which is here in small. Nothing is captured before the yes.
@MainActor final class AskToSee: ObservableObject {
    let state: AppState
    /// What they are about to share. It becomes so with the yes, not before.
    @Published var capture = CaptureMode.screen
    @Published var app = ""
    /// The apps to pick from.
    @Published private(set) var apps: [String] = []
    private(set) var panel: ShowPanel?

    /// The first minute asks for this itself.
    private let isOnStage: () -> Bool
    /// What makes room for the window.
    private let comes: () -> Void
    /// When the window came. A Return meant for something else is no yes.
    private var came = 0.0
    /// Brings the window before the person. This, the clock and what was pressed last are replaced in tests.
    var raise: (ShowPanel) -> Void = AskToSee.bringForward
    var clock: () -> Double = { BuddyModel.now }
    var pressed: () -> CGEvent? = { (NSApp as NSApplication?)?.currentEvent?.cgEvent }

    init(state: AppState, isOnStage: @escaping () -> Bool = { false }, comes: @escaping () -> Void = {}) { (self.state, self.isOnStage, self.comes) = (state, isOnStage, comes) }

    /// The words of the card, with what is sent in them.
    var words: BigQuestionWords {
        let look: FirstMinuteLook = MacLook.current.rows(), card = look.cards["eyes"]
        let sent = state.disclosureText(capture: capture, app: app.isEmpty ? nil : app)
        let wants = whoWants.map { (MacLook.current.rows() as AskToSeeLook).wants.replacingOccurrences(of: "{name}", with: $0.name) }
        return BigQuestionWords(card?.title ?? "", news: state.disclosureNewLine ?? wants, text: card?.text?.replacingOccurrences(of: "{sent}", with: sent), press: card?.press, later: card?.later)
    }

    /// The AI they're asked for, with its own colour.
    var whoWants: (name: String, colour: Color)? {
        let cursors = state.overlay.cursors
        return state.wantsToLook.map { (cursors.look(of: $0).name, Color(hex: cursors.hex(of: $0))) }
    }

    /// There is something to say yes to.
    var isPicked: Bool { capture == .screen || !app.isEmpty }

    /// Asks, unless the first minute does. Asked again, the same window comes forward. Whether it is there now.
    @discardableResult func ask() -> Bool {
        guard !isOnStage() else { return false }
        comes()
        came = clock()
        if let panel {
            raise(panel)
            return true
        }
        (capture, app) = (state.captureMode, state.privateApp)
        let panel = ShowPanel(contentRect: .zero, floatingLevel: .floating, resizable: false), title = words.title
        panel.setClickThroughContent(ScreenOpener.open("screen:xdive/ask-to-see") { AskToSeeView(question: self, state: state) })
        (panel.hasShadow, panel.isMovableByWindowBackground, panel.animationBehavior, panel.title) = (true, true, .alertPanel, title)
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .ignoresCycle]
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.setAccessibilityLabel(title)
        panel.setAccessibilitySubrole(.dialog)
        panel.onCancel = { [weak self] in self?.later() }
        self.panel = panel
        fit()
        raise(panel)
        Task { [weak self] in
            let names = await RunningApps.names()
            self?.apps = names
        }
        return true
    }

    /// The window is as big as what it says. Its lower edge stays where it is, so nothing goes away from under the pointer.
    func fit() {
        guard let panel, let size = panel.contentView?.fittingSize, size.height > 0, size != panel.frame.size else { return }
        panel.setFrame(NSRect(origin: panel.frame.origin, size: size), display: true)
        panel.invalidateShadow()
    }

    /// "Allow": first what is shared is as they chose, and then what waited for the yes happens. An AI can't say yes for them.
    func allow() {
        guard panel != nil, isPicked, clock() - came >= BuddyModel.approveSettle, !InjectedInput.isOurs(pressed()) else { return }
        if capture == .app { state.privateApp = app }
        state.captureMode = capture
        close()
        state.acceptDisclosure()
    }

    /// "Later", or Esc: nothing changes, and what waited is given up.
    func later() {
        guard panel != nil else { return }
        close()
        state.putOffDisclosure()
    }

    /// The window goes and nothing is answered: the first minute asks now.
    func close() {
        panel?.orderOut(nil)
        panel = nil
    }

    /// In the middle of the screen the person is on, with the keys.
    private static func bringForward(_ panel: ShowPanel) {
        let mouse = NSEvent.mouseLocation, middle = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main, !panel.isVisible || !screen.frame.contains(middle) {
            let free = screen.visibleFrame
            panel.setFrameOrigin(NSPoint(x: (free.midX - panel.frame.width / 2).rounded(), y: (free.midY - panel.frame.height / 2).rounded()))
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
    }
}

// MARK: - What is to be seen

struct AskToSeeView: View {
    @ObservedObject var question: AskToSee
    @ObservedObject var state: AppState
    /// For a picture: nothing runs by itself.
    var isStill = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let words = question.words, _ = ShowType.isHere  // brings the letters of the title
        BigQuestion(Self.set(words), isOn: question.isPicked, isStill: isStill) { $0 == .press ? question.allow() : question.later() } thing: { AskScene(who: question.whoWants, isStill: isStill) } choice: { choice }
            .frame(maxHeight: .infinity, alignment: .bottom)
            .onChange(of: words) { DispatchQueue.main.async { question.fit() } }
    }

    /// No word stands alone in the last line.
    private static func set(_ words: BigQuestionWords) -> BigQuestionWords {
        func together(_ text: String) -> String {
            let all = text.split(separator: " ")
            return all.dropLast(4).joined(separator: " ") + (all.count > 4 ? " " : "") + all.suffix(4).joined(separator: "\u{A0}")
        }
        var words = words
        (words.news, words.text) = (words.news.map(together), words.text.map(together))
        return words
    }

    private var choice: some View {
        let look: AskToSeeLook = MacLook.current.rows(), choice = look.choice
        return HStack(spacing: 10) {
            ScreenLookSegmentedControl(selection: $question.capture, options: [(CaptureMode.screen, choice.screen), (CaptureMode.app, choice.app)], accessibilityLabel: choice.name)
                .frame(width: choice.wide)
            if question.capture == .app {
                ScreenLookDropdown(selection: $question.app,
                                   options: [ScreenLookDropdownOption(value: "", label: choice.pick)] + question.apps.keeping(question.app).map { ScreenLookDropdownOption(value: $0, label: $0, symbol: "macwindow") },
                                   placeholder: choice.pick, minWidth: choice.appWide, maxWidth: choice.appWide, accessibilityLabel: choice.apps)
                    .transition(.opacity)
            }
        }
        .animation(isStill || reduceMotion ? nil : .smooth(duration: 0.25), value: question.capture)
    }
}

/// The cursor of an AI looks at one window after another, and a soft light goes with it. The windows are nobody's: before the yes nothing of
/// the person's own is known here.
private struct AskScene: View {
    /// The AI that wants to look. Nil: any.
    let who: (name: String, colour: Color)?
    let isStill: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let look = (MacLook.current.rows() as AskToSeeLook).scene, by = look.wide / look.stage, all = CGSize(width: look.stage, height: look.high / by)
        // On this stage the words would begin below the scene, so all of it counts.
        let places = StepsPlaces(stage: ShowStage(size: CGSize(width: all.width, height: all.height * 2), pointer: .zero, windows: look.windows.map(\.frame)))
        TimelineView(.animation(paused: isStill || reduceMotion)) { clock in
            let looks = places.looks(at: isStill || reduceMotion ? look.still : clock.date.timeIntervalSinceReferenceDate), size = look.cursor / by
            let light = RadialGradient(colors: [.white, .white.opacity(0.55), .white.opacity(0.14), .clear], center: .center, startRadius: 0, endRadius: look.far)
            let pool = light.frame(width: look.far * 2, height: look.far * 2).position(looks.at)
            ZStack(alignment: .topLeading) {
                drawn(look, look.dark, all)
                drawn(look, look.lit, all).mask { pool }
                pool.opacity(look.glow)
                CursorWithCard(pointer: CursorPointer(colour: who?.colour ?? tint), card: CursorCard(name: who?.name ?? "", open: who != nil, faceWidth: 0) { EmptyView() }, size: size)
                    .position(x: looks.at.x - 10 * size, y: looks.at.y - 8 * size)
            }
            .frame(width: all.width, height: all.height)
            .scaleEffect(by)
            .frame(width: look.wide, height: look.high)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var tint: Color { StepsApps.tint("claude-code", at: 0, MacLook.current.rows()) }

    /// Plain windows, as strong as this. What stands in them stays unread.
    private func drawn(_ look: AskToSeeLook.Scene, _ strong: Double, _ all: CGSize) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array(look.windows.enumerated()), id: \.offset) { _, window in
                let shape = RoundedRectangle(cornerRadius: 28, style: .continuous)
                VStack(alignment: .leading, spacing: 24) {
                    HStack(spacing: 14) { ForEach(0..<3, id: \.self) { _ in Circle().frame(width: 18, height: 18) } }.padding(.bottom, 8)
                    ForEach(Array(window.lines.enumerated()), id: \.offset) { _, part in Capsule().frame(width: (window.width - 64) * part, height: 14) }
                }
                .foregroundStyle(.white.opacity(strong))
                .padding(32)
                .frame(width: window.width, height: window.height, alignment: .topLeading)
                .background { shape.fill(.white.opacity(strong * 0.45)) }
                .overlay { shape.strokeBorder(.white.opacity(strong * 1.2), lineWidth: 3) }
                .offset(x: window.x, y: window.y)
            }
        }
        .frame(width: all.width, height: all.height, alignment: .topLeading)
    }
}
