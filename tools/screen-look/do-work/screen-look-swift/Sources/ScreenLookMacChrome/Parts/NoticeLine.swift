import SwiftUI

/// Family `notice-line`: `read-data/mac-look/notice-line.json`.
public struct NoticeLineLook: LookRows {
    public static var key: String { "notice-line" }

    public struct Tone: Codable, Sendable, Equatable { public var symbol, ground: LookColour }
    public struct Tones: Codable, Sendable, Equatable { public var news, problem: Tone }

    public var cornerRadius, inset, side, gap, minHeight: Double
    public var symbolSize: Double
    public var symbolWeight: String
    public var wordSize: Double
    public var wordWeight: String
    public var lines: Int
    public var ink: LookColour
    public var tones: Tones
}

/// One line that says something happened: its sign, its words, at most one button that does something about it, and a way to close it.
/// It comes and goes as `feeling.json` says, and it is gone before it says that it was closed.
public struct NoticeLine: View {
    private let words, symbol: String, isProblem: Bool, press: String?, act: () -> Void, close: (() -> Void)?

    @State private var isThere = false
    @State private var isClosed = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// - Parameters:
    ///   - isProblem: Something doesn't work. False: it is only new.
    ///   - press: What the button says. Nil: there is nothing to do about it.
    ///   - close: Nil: it goes when what it says is over.
    public init(_ words: String, symbol: String, isProblem: Bool = false, press: String? = nil, act: @escaping () -> Void = {}, close: (() -> Void)? = nil) {
        (self.words, self.symbol, self.isProblem, self.press, self.act, self.close) = (words, symbol, isProblem, press, act, close)
    }

    public var body: some View {
        let rows = look.rows(NoticeLineLook.self), tone = isProblem ? rows.tones.problem : rows.tones.news
        let feeling = look.rows(FeelingLook.self), seconds = look.rows(MotionRows.self).reducedSeconds
        HStack(spacing: rows.gap) {
            Image(systemName: symbol).font(.system(size: rows.symbolSize, weight: .named(rows.symbolWeight))).foregroundStyle(look.colour(tone.symbol, scheme: scheme))
                .accessibilityHidden(true)
            Text(words).font(.system(size: rows.wordSize, weight: .named(rows.wordWeight))).foregroundStyle(look.colour(rows.ink, scheme: scheme))
                .lineLimit(rows.lines).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Spacer(minLength: 0)
            if let press { IconButton(name: press, title: press, action: act) }
            if close != nil { IconButton(name: "Close", symbol: "xmark", variant: .subtle, action: goAway) }
        }
        .padding(.leading, rows.side).padding(.trailing, press == nil && close == nil ? rows.side : rows.inset).padding(.vertical, rows.inset)
        .frame(minHeight: rows.minHeight)
        .background(RoundedRectangle(cornerRadius: rows.cornerRadius, style: .continuous).fill(look.colour(tone.ground, scheme: scheme)))
        .scaleEffect(isThere || reduceMotion ? 1 : isClosed ? feeling.leave.scale : feeling.arrive.scale)
        .opacity(isThere ? 1 : 0)
        .animation((isClosed ? feeling.leave.motion : feeling.arrive.motion).animation(reduceMotion: reduceMotion, reducedSeconds: seconds), value: isThere)
        .onAppear { isThere = true }
        .accessibilityElement(children: .contain)
    }

    private func goAway() {
        guard !isClosed, let close else { return }
        (isClosed, isThere) = (true, false)
        Task {
            try? await Task.sleep(for: .seconds(look.rows(FeelingLook.self).leave.motion.seconds))
            close()
        }
    }
}
