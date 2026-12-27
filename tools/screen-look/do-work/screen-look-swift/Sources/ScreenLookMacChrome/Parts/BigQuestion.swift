import SwiftUI

/// How something big comes and goes. Family `feeling`: `read-data/mac-look/feeling.json`, the same for the web, the Mac and the phone.
public struct FeelingLook: LookRows {
    public static var key: String { "feeling" }

    public struct Arrive: Codable, Sendable, Equatable {
        public var motion: AnimationLook
        /// Seconds between one piece and the next.
        public var each: Double
        /// How far it rises and how blurred it begins, as parts of its height.
        public var rise, blur: Double
        public var scale: Double
    }
    public struct Leave: Codable, Sendable, Equatable {
        public var motion: AnimationLook
        public var scale: Double
    }

    public var arrive: Arrive
    public var leave: Leave
}

/// Family `big-question`: `read-data/mac-look/big-question.json`.
public struct BigQuestionLook: LookRows {
    public static var key: String { "big-question" }

    public struct Size: Codable, Sendable, Equatable {
        public var title, text, longText, note: Double
        public var wide, longWide: Double
        public var thingGap, textGap, noteGap, choiceGap, buttonsGap, buttonGap, lineSpacing, shadow: Double
    }
    public struct Sizes: Codable, Sendable, Equatable { public var stage, window: Size }
    public struct Card: Codable, Sendable, Equatable {
        public var width, cornerRadius, side, top, bottom: Double
        public var ground, light, pool: LookColour
        /// How high the lamp hangs over the card, how far down its light reaches, and half the width of the cone at the lamp and at its end.
        public var lampHigh, reach, coneTop, coneWide, coneSoft, poolWide: Double
        /// What is left of the lamp and of the thing in it while somebody points at an answer that takes it away.
        public var away: Double
        public var edgeTop, edgeBottom: LookColour
        public var edgeWidth: Double
        public var fieldWidth, fieldHeight, fieldFont, fieldCorner: Double
    }

    public var font: String
    /// Parts of the title's size.
    public var tracking, wordGap, lineGap: Double
    public var long: Int
    public var sizes: Sizes
    public var ink, textInk, noteInk, shade: LookColour
    public var card: Card

    /// The letters of a title, or the system's bold ones in an app that doesn't bring them.
    func titleFont(_ size: CGFloat) -> Font {
        CTFontCopyPostScriptName(CTFontCreateWithName(font as CFString, size, nil)) as String == font ? .custom(font, fixedSize: size) : .system(size: size, weight: .bold)
    }
}

/// What a big question says. Only the title is always there.
public struct BigQuestionWords: Equatable, Sendable {
    public var title: String
    /// What has changed since the person last said yes. It stands out above the text.
    public var news: String?
    public var text: String?
    public var note: String?
    /// The answer that goes on. Return presses it.
    public var press: String?
    /// The quiet answer. Escape presses it.
    public var later: String?
    /// A third way, as a link under the answers.
    public var more: String?
    /// The answer takes something away for good. Then Return presses the quiet answer.
    public var takesAway: Bool

    public init(_ title: String, news: String? = nil, text: String? = nil, note: String? = nil, press: String? = nil, later: String? = nil, more: String? = nil, takesAway: Bool = false) {
        (self.title, self.news, self.text, self.note) = (title, news, text, note)
        (self.press, self.later, self.more, self.takesAway) = (press, later, more, takesAway)
    }
}

/// A line to write in, under the question. It has the cursor from the start.
public struct BigQuestionField {
    public var hint: String
    @Binding public var text: String

    /// `atMost`: it takes no more letters than that.
    public init(_ hint: String, text: Binding<String>, atMost: Int = .max) {
        self.hint = hint
        _text = Binding { text.wrappedValue } set: { text.wrappedValue = String($0.prefix(atMost)) }
    }
}

public enum BigQuestionAnswer: Sendable { case press, later, more }

public enum BigQuestionPlace: Equatable, Sendable {
    /// Over a whole dark screen that somebody else has lit. `unit`: how many times as big as in the rows.
    case stage(unit: CGFloat)
    /// In a card of its own, lit from above.
    case card
}

/// A question with one or two answers, or a first explanation, that feels like the show: the thing it is about in the light, big words
/// under it that rise one after another, and the answers.
public struct BigQuestion<Thing: View, Choice: View>: View {
    private let words: BigQuestionWords, place: BigQuestionPlace, field: BigQuestionField?
    private let isOn, isBusy, isStill: Bool
    private let answer: (BigQuestionAnswer) -> Void
    private let thing: Thing, choice: Choice

    @FocusState private var isWriting: Bool
    /// The pointer is on the answer that takes the thing away. The lamp follows the hand.
    @State private var isGoing = false
    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - isOn: The answer that goes on can be pressed.
    ///   - isBusy: What was answered is being done.
    ///   - isStill: For a picture: everything is there at once.
    ///   - thing: What it is about: the real thing, not a drawing of it.
    ///   - choice: A quiet choice between the words and the answers.
    public init(_ words: BigQuestionWords, in place: BigQuestionPlace = .card, field: BigQuestionField? = nil, isOn: Bool = true, isBusy: Bool = false, isStill: Bool = false,
                answer: @escaping (BigQuestionAnswer) -> Void, @ViewBuilder thing: () -> Thing, @ViewBuilder choice: () -> Choice) {
        (self.words, self.place, self.field, self.isOn, self.isBusy, self.isStill, self.answer) = (words, place, field, isOn, isBusy, isStill, answer)
        (self.thing, self.choice) = (thing(), choice())
    }

    public var body: some View {
        let rows = look.rows(BigQuestionLook.self), feeling = look.rows(FeelingLook.self)
        Group {
            switch place {
            case .stage(let unit): column(rows, rows.sizes.stage, unit).shadow(color: ink(rows.shade), radius: rows.sizes.stage.shadow * unit)
            case .card:
                column(rows, rows.sizes.window, 1)
                    .padding(EdgeInsets(top: rows.card.top, leading: rows.card.side, bottom: rows.card.bottom, trailing: rows.card.side))
                    .frame(width: rows.card.width)
                    .background { BigQuestionGround(isStill: isStill, lamp: isGoing ? rows.card.away : 1) }
            }
        }
        .environment(\.colorScheme, .dark)
        .animation(reduceMotion ? nil : (isGoing ? feeling.leave.motion : feeling.arrive.motion).animation(), value: isGoing)
        .accessibilityElement(children: .contain)
    }

    private func ink(_ colour: LookColour) -> Color { look.colour(colour, scheme: .dark) }

    private func column(_ rows: BigQuestionLook, _ size: BigQuestionLook.Size, _ unit: CGFloat) -> some View {
        let isLong = (words.text?.count ?? 0) > rows.long, wide = (isLong ? size.longWide : size.wide) * unit
        return VStack(spacing: 0) {
            // A card's lamp is bright, so what stands in it is drawn for a light ground.
            if Thing.self != EmptyView.self {
                thing.environment(\.colorScheme, place == .card ? .light : .dark).colorMultiply(Color(white: isGoing ? rows.card.away : 1)).saturation(isGoing ? rows.card.away : 1)
                    .padding(.bottom, size.thingGap * unit)
            }
            BigWords(words.title, size: size.title * unit, isStill: isStill)
            if let news = words.news {
                EvenLines { Text(news).font(.system(size: size.longText * unit, weight: .semibold)).foregroundStyle(ink(rows.ink)) }.frame(maxWidth: wide).padding(.top, size.textGap * unit)
            }
            if let text = words.text {
                EvenLines { Text(text).font(.system(size: (isLong ? size.longText : size.text) * unit, weight: .medium)).foregroundStyle(ink(rows.textInk)).lineSpacing(size.lineSpacing * unit).textSelection(.enabled) }
                    .frame(maxWidth: wide).padding(.top, (words.news == nil ? size.textGap : size.noteGap) * unit)
            }
            if let note = words.note {
                EvenLines { Text(note).font(.system(size: size.note * unit)).foregroundStyle(ink(rows.noteInk)) }.frame(maxWidth: wide).padding(.top, size.noteGap * unit)
            }
            if let field {
                ScreenLookTextField(placeholder: field.hint, text: field.$text, isStill: isStill, fontSize: rows.card.fieldFont * unit, height: rows.card.fieldHeight * unit, cornerRadius: rows.card.fieldCorner * unit) { go() }
                    .focused($isWriting).frame(width: rows.card.fieldWidth * unit).padding(.top, size.choiceGap * unit).onAppear { isWriting = true }
            }
            if Choice.self != EmptyView.self { choice.padding(.top, size.choiceGap * unit) }
            answers(size, unit).padding(.top, size.buttonsGap * unit)
            if let more = words.more {
                Button(more) { answer(.more) }.buttonStyle(.plain).font(.system(size: size.note * unit, weight: .medium)).foregroundStyle(ink(rows.noteInk)).padding(.top, size.choiceGap * unit)
            }
        }
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Return goes through the field while somebody writes: there it may still belong to a word that is being picked.
    private func answers(_ size: BigQuestionLook.Size, _ unit: CGFloat) -> some View {
        let button: IconButton.Size = place == .card ? .big : .regular
        return HStack(spacing: size.buttonGap * unit) {
            if let press = words.press {
                IconButton(name: press, symbol: words.takesAway ? "trash" : nil, title: press, variant: words.takesAway ? .destructive : .primary, size: button, isBusy: isBusy, action: go)
                    .keyboardShortcut(field == nil && !words.takesAway ? .defaultAction : nil).disabled(!isOn).onHover { isGoing = $0 && words.takesAway }
            }
            if let later = words.later { IconButton(name: later, title: later, variant: .subtle, size: button) { answer(.later) }.keyboardShortcut(words.takesAway ? .defaultAction : .cancelAction) }
        }
    }

    private func go() { if isOn, !isBusy { answer(.press) } }
}

public extension BigQuestion where Thing == EmptyView, Choice == EmptyView {
    /// Nothing but words and answers.
    init(_ words: BigQuestionWords, in place: BigQuestionPlace = .card, field: BigQuestionField? = nil, isOn: Bool = true, isBusy: Bool = false, isStill: Bool = false, answer: @escaping (BigQuestionAnswer) -> Void) {
        self.init(words, in: place, field: field, isOn: isOn, isBusy: isBusy, isStill: isStill, answer: answer, thing: { EmptyView() }, choice: { EmptyView() })
    }
}

/// Big words that rise into place one after another, in as many lines as they need.
public struct BigWords: View {
    private let words: String, size: CGFloat, isStill: Bool

    @State private var isIn = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.macLook) private var look

    public init(_ words: String, size: CGFloat, isStill: Bool = false) { (self.words, self.size, self.isStill) = (words, size, isStill) }

    public var body: some View {
        let rows = look.rows(BigQuestionLook.self), arrive = look.rows(FeelingLook.self).arrive, isThere = isIn || isStill || reduceMotion
        WrapLayout(look: look, spacing: size * rows.wordGap, lineSpacing: size * rows.lineGap, isCentred: true) {
            ForEach(Array(words.split(separator: " ").enumerated()), id: \.offset) { at, word in
                Text(word).font(rows.titleFont(size)).tracking(size * rows.tracking).fixedSize()
                    .opacity(isThere ? 1 : 0).blur(radius: isThere ? 0 : size * arrive.blur).offset(y: isThere ? 0 : size * arrive.rise)
                    .animation(arrive.motion.animation().delay(Double(at) * arrive.each), value: isIn)
            }
        }
        .foregroundStyle(look.colour(rows.ink, scheme: .dark))
        .onAppear { isIn = true }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(words)
        .accessibilityAddTraits(.isHeader)
    }
}

/// A piece of the dark stage with the lamp over it: a cone of light in the air, and the pool it throws.
struct BigQuestionGround: View {
    var isStill = false
    /// How much of the lamp's light there is.
    var lamp = 1.0

    @Environment(\.macLook) private var look

    var body: some View {
        let card = look.rows(BigQuestionLook.self).card, shape = RoundedRectangle(cornerRadius: card.cornerRadius, style: .continuous)
        ink(card.ground)
            #if os(macOS)
            .background { if !isStill { VisualEffectBackdrop(material: .hudWindow, dragsWindow: true) } }
            #endif
            .overlay {
                Canvas { air, size in
                    let lamp = CGPoint(x: size.width / 2, y: -card.lampHigh), end = card.reach
                    air.fill(Path(CGRect(origin: .zero, size: size)), with: .radialGradient(Gradient(colors: [ink(card.pool), ink(card.pool).opacity(0)]), center: CGPoint(x: lamp.x, y: end * 0.45), startRadius: 0, endRadius: card.poolWide))
                    air.addFilter(.blur(radius: card.coneSoft))
                    var cone = Path()
                    cone.addLines([CGPoint(x: lamp.x - card.coneTop, y: lamp.y), CGPoint(x: lamp.x + card.coneTop, y: lamp.y), CGPoint(x: lamp.x + card.coneWide, y: end), CGPoint(x: lamp.x - card.coneWide, y: end)])
                    air.fill(cone, with: .linearGradient(Gradient(colors: [ink(card.light), ink(card.light).opacity(0.3), ink(card.light).opacity(0)]), startPoint: lamp, endPoint: CGPoint(x: lamp.x, y: end)))
                }
                .opacity(lamp).allowsHitTesting(false)
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(LinearGradient(colors: [ink(card.edgeTop), ink(card.edgeBottom)], startPoint: .top, endPoint: .bottom), lineWidth: card.edgeWidth) }
    }

    private func ink(_ colour: LookColour) -> Color { look.colour(colour, scheme: .dark) }
}

#if os(macOS)
import AppKit

/// Asks a big question in a window of its own, alone or over another one, and waits for the answer.
@MainActor public enum BigQuestionWindow {
    private static var open: [String: NSWindow] = [:]

    /// The same question is never open twice: asked again, the open one comes forward, and the second asking is answered with `later`.
    /// - Parameters:
    ///   - field: With a hint there is a line to write in. `text` is what stands in it, and it takes no more than `atMost` letters.
    ///   - window: The window it belongs to. When that closes, the answer is `later`. Nil: it stands alone in the middle of the screen.
    public static func ask(_ words: BigQuestionWords, field hint: String? = nil, text: String = "", atMost: Int = .max, over window: NSWindow? = nil,
                           @ViewBuilder thing: @MainActor () -> some View = { EmptyView() }) async -> (answer: BigQuestionAnswer, text: String) {
        if let already = open[words.title] {
            already.makeKeyAndOrderFront(nil)
            return (.later, text)
        }
        // In front of whatever it is asked from, also a menu.
        let front = NSWindow.Level(max(NSWindow.Level.modalPanel.rawValue, (NSApp.keyWindow?.level.rawValue ?? 0) + 1))
        let panel = Asking(contentRect: .zero, floatingLevel: front, resizable: false), thing = thing()
        (panel.isOpaque, panel.backgroundColor, panel.hasShadow, panel.isMovableByWindowBackground) = (false, .clear, true, true)
        panel.setAccessibilityLabel(words.title)
        open[words.title] = panel
        let closing = window.map { NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: $0, queue: .main) { _ in MainActor.assumeIsolated { panel.escape() } } }
        let given = await withCheckedContinuation { given in
            let host = ClickThroughHostingView(rootView: Asked(words: words, hint: hint, text: text, atMost: atMost, thing: thing, window: panel) { given.resume(returning: $0) })
            panel.contentView = host
            panel.setContentSize(host.fittingSize)
            if let room = window?.frame ?? NSScreen.main?.visibleFrame { panel.setFrameOrigin(NSPoint(x: room.midX - panel.frame.width / 2, y: room.midY - panel.frame.height * (window == nil ? 0.4 : 0.5))) }
            // Not a sheet: macOS lays a plate of its own under one, and its corners look out behind the card's rounder ones.
            if let window {
                panel.level = window.level
                window.addChildWindow(panel, ordered: .above)
            }
            panel.makeKeyAndOrderFront(nil)
        }
        closing.map(NotificationCenter.default.removeObserver)
        window?.removeChildWindow(panel)
        panel.orderOut(nil)
        (panel.escape, open[words.title]) = ({}, nil)
        return given
    }

    /// Escape is the quiet answer, whether or not there's a button for it and whatever has the cursor.
    private final class Asking: KeyablePanel {
        var escape: () -> Void = {}
        override func cancelOperation(_ sender: Any?) { escape() }
    }

    /// It comes, waits for one answer and goes. Only then the answer is given.
    private struct Asked<Thing: View>: View {
        let words: BigQuestionWords, hint: String?
        @State var text: String
        let atMost: Int, thing: Thing, window: Asking
        let given: ((answer: BigQuestionAnswer, text: String)) -> Void

        @State private var isThere = false
        @State private var isAnswered = false
        @Environment(\.macLook) private var look
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            let feeling = look.rows(FeelingLook.self), seconds = look.rows(MotionRows.self).reducedSeconds
            BigQuestion(words, field: hint.map { BigQuestionField($0, text: $text, atMost: atMost) }, answer: answer, thing: { thing }, choice: { EmptyView() })
                .scaleEffect(isThere || reduceMotion ? 1 : isAnswered ? feeling.leave.scale : feeling.arrive.scale)
                .opacity(isThere ? 1 : 0)
                .animation((isAnswered ? feeling.leave.motion : feeling.arrive.motion).animation(reduceMotion: reduceMotion, reducedSeconds: seconds), value: isThere)
                .onAppear { (isThere, window.escape) = (true, { answer(.later) }) }
        }

        private func answer(_ which: BigQuestionAnswer) {
            guard !isAnswered else { return }
            (isAnswered, isThere) = (true, false)
            Task {
                try? await Task.sleep(for: .seconds(look.rows(FeelingLook.self).leave.motion.seconds))
                given((which, text))
            }
        }
    }
}
#endif
