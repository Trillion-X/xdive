// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Notices/NoticeCenterView.swift
//
// PURPOSE
//   The notice list for a Mac window or popover: the top line (Notifications, and Mark all as read when something is
//   unread), the filters (All, Unread, Problems, Servers; only those with something in them, All always), what is going
//   on now (needs you, working, uploads), then the rest by day, and the bell with the unread count for a menu bar window.
//   A row leads with a face: their own picture, or the living face their id gives, with a ring for what they do now and the
//   logo of where they are from. What nobody sent leads with a glossy icon tile. Sizes and colours are the look rows.
//
// NON-NEGOTIABLE INVARIANTS
//   1. A press on a row does its main action and marks it read; a press on a grouped row opens its singles under it.
//   2. A row that waits for the person keeps its buttons under its words. Every other row shows its buttons over its
//      right end on hover or keyboard focus, so no row holds an empty line. An action that asks for words opens one field
//      in the row in place of its button: Return sends, Escape closes and gives the button back its focus.
//   3. Every row reads as one sentence to a screen reader: who, what, when, how many times, unread.
//   4. Nothing here draws a button, a chip, a field, a tile or a face: they are the shared parts.
//   5. No letters stand in for a face, and no dot says unread: a row that is new or going on is in full ink, one that was
//      read steps back.

import Foundation
import SwiftUI

public struct NoticeCenterView: View {
    @ObservedWhileSeen var center: NoticeCenter
    private let faces: NoticeFaces
    private let onAction: (NoticeRecord, NoticeAction, String?) -> Void

    @Environment(\.macLook) private var macLook
    @Environment(\.colorScheme) private var scheme
    /// Every size and colour, from the notices rows (read-data/mac-look/notices.json) through MacLook.
    private var style: NoticeListLook { macLook.rows(NoticeListLook.self) }
    @State private var filter: NoticeFilter
    @State private var openGroups: Set<NoticeRowID>
    /// The moment the times are worded from. A timer moves it every 30 seconds, so "2m" keeps up while the list is open.
    @State private var now: Date
    private let ticker = Timer.publish(every: 30, on: .main, in: .common).autoconnect()

    /// `faces` is what the app gives for the faces. `onAction` runs an action the person chose: `text` is what they wrote,
    /// for an action that asks for words.
    public init(center: NoticeCenter, faces: NoticeFaces? = nil,
                onAction: @escaping (NoticeRecord, NoticeAction, String?) -> Void) {
        self.init(center: center, faces: faces ?? NoticeFaces(), filter: .all, open: [], now: Date(), onAction: onAction)
    }

    /// `filter`, `open` and `now` are where the list starts (a picture starts from them).
    init(center: NoticeCenter, faces: NoticeFaces, filter: NoticeFilter, open: Set<NoticeRowID>,
         now: Date, onAction: @escaping (NoticeRecord, NoticeAction, String?) -> Void) {
        self.center = center
        self.faces = faces
        self.onAction = onAction
        _filter = State(initialValue: filter)
        _openGroups = State(initialValue: open)
        _now = State(initialValue: now)
    }

    /// The filter in use; one that has nothing in it any more falls back to All.
    private var active: NoticeFilter {
        center.shownFilters.contains(filter) ? filter : .all
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if center.shownFilters.count > 1 { filters }
            list(now: now)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onReceive(ticker) { now = $0 }
    }

    private var header: some View {
        HStack(spacing: 8) {
            Text("Notifications")
                .font(style.header.font)
                .foregroundStyle(colour(style.colours.ink))
            Spacer(minLength: 8)
            if center.unreadCount > 0 {
                IconButton(name: "Mark all as read", symbol: "checkmark", variant: .secondary, size: .large, help: "Mark all as read") {
                    center.markAllRead()
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var filters: some View {
        HStack(spacing: 2) {
            ForEach(center.shownFilters, id: \.self) { item in
                Button(Self.label(item)) { filter = item }
                    .buttonStyle(ChipFilterStyle(chosen: item == active))
                    .accessibilityAddTraits(item == active ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private func list(now: Date) -> some View {
        let rows = center.rows(for: active)
        if rows.isEmpty {
            EmptyPlace("Nothing new", symbol: "bell", isSmall: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let live = NoticeListing.now(rows)
            let days = NoticeListing.days(rows, now: now)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: style.row.lineGap) {
                    ForEach(live, id: \.part) { group in
                        ForEach(group.rows) { row in
                            rowBlock(row, now: now)
                        }
                    }
                    ForEach(days, id: \.label) { day in
                        Text(day.label)
                            .font(style.section.font)
                            .foregroundStyle(colour(style.colours.inkTertiary))
                            .padding(.horizontal, style.row.padding)
                            .padding(.top, style.row.sectionGap)
                            .accessibilityAddTraits(.isHeader)
                            .padding(.bottom, 2)
                        ForEach(day.rows) { row in
                            rowBlock(row, now: now)
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 12)
            }
            .modifier(ChatStreamScrollFadeModifier())
        }
    }

    /// One row: a single notice, or a group with its singles under it when it is open.
    @ViewBuilder
    private func rowBlock(_ row: NoticeRow, now: Date) -> some View {
        let grouped = Self.isGroup(row)
        let open = openGroups.contains(row.id)
        VStack(alignment: .leading, spacing: style.row.lineGap) {
            NoticeRowView(
                record: row.latest,
                kind: row.look,
                count: row.count,
                unread: row.unread,
                grouped: grouped,
                open: open,
                indented: false,
                now: now,
                style: style,
                faces: faces,
                symbol: center.actionSymbol(forIcon:),
                onPress: {
                    if grouped {
                        if open { openGroups.remove(row.id) } else { openGroups.insert(row.id) }
                    } else {
                        press(row.latest)
                    }
                },
                onAction: { action, text in onAction(row.latest, action, text) }
            )
            if grouped && open {
                ForEach(row.members) { member in
                    NoticeRowView(
                        record: member,
                        kind: row.look,
                        count: member.repeats,
                        unread: !member.read && !row.look.quiet,
                        grouped: false,
                        open: false,
                        indented: true,
                        now: now,
                        style: style,
                        faces: faces,
                        symbol: center.actionSymbol(forIcon:),
                        onPress: { press(member) },
                        onAction: { action, text in onAction(member, action, text) }
                    )
                }
            }
        }
    }

    /// A single notice's press: read it, then run its own press action.
    private func press(_ record: NoticeRecord) {
        center.setRead(record.id, true)
        if let action = record.actions.first(where: { $0.press == true }) {
            onAction(record, action, nil)
        }
    }

    private func colour(_ pair: LookColour) -> Color {
        macLook.colour(pair, scheme: scheme)
    }

    static func label(_ filter: NoticeFilter) -> String {
        switch filter {
        case .all: return "All"
        case .unread: return "Unread"
        case .problems: return "Problems"
        case .servers: return "Servers"
        }
    }

    static func isGroup(_ row: NoticeRow) -> Bool {
        if case .group = row.id { return true }
        return false
    }
}

/// What an app gives for the faces of a list. Every answer may be nil: then the face is the living one their id gives.
public struct NoticeFaces {
    /// Their own picture.
    public var picture: (NoticeFace) -> Image?
    /// The app's own face for them, drawn at the size it is given.
    public var own: (NoticeFace) -> ((CGFloat) -> AnyView)?
    /// The logo of where they are from.
    public var logo: (NoticeFace) -> LogoMark?

    @MainActor
    public init(picture: @escaping (NoticeFace) -> Image? = { _ in nil },
                own: @escaping (NoticeFace) -> ((CGFloat) -> AnyView)? = { _ in nil },
                logo: ((NoticeFace) -> LogoMark?)? = nil) {
        self.picture = picture
        self.own = own
        self.logo = logo ?? { LogoMarks.current.mark(for: $0.provider) }
    }
}

/// One notice as a row. Its press is `onPress`; its other actions are small buttons (invariant 2 says where they show).
struct NoticeRowView: View {
    let record: NoticeRecord
    let kind: NoticeLook
    let count: Int
    let unread: Bool
    let grouped: Bool
    let open: Bool
    let indented: Bool
    let now: Date
    let style: NoticeListLook
    let faces: NoticeFaces
    /// The SF Symbol for an action's icon name. Nil: the button shows its words alone.
    let symbol: (String) -> String?
    let onPress: () -> Void
    let onAction: (NoticeAction, String?) -> Void

    @Environment(\.macLook) private var macLook
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingFaceStill) private var still
    @FocusState private var focus: RowFocus?
    @State private var hovered = false
    @State private var buttonsWidth: CGFloat = 0
    /// The id of the action whose field is open, if one is.
    @State private var replying: String?
    @State private var draft = ""

    enum RowFocus: Hashable {
        case press
        case action(String)
        case words
    }

    init(record: NoticeRecord, kind: NoticeLook, count: Int, unread: Bool, grouped: Bool, open: Bool, indented: Bool, now: Date,
         style: NoticeListLook, faces: NoticeFaces, symbol: @escaping (String) -> String? = { _ in nil }, onPress: @escaping () -> Void,
         onAction: @escaping (NoticeAction, String?) -> Void, replying: String? = nil, hovered: Bool = false) {
        self.record = record
        self.kind = kind
        self.count = count
        self.unread = unread
        self.grouped = grouped
        self.open = open
        self.indented = indented
        self.now = now
        self.style = style
        self.faces = faces
        self.symbol = symbol
        self.onPress = onPress
        self.onAction = onAction
        _replying = State(initialValue: replying)
        _hovered = State(initialValue: hovered)
    }

    private var title: String { record.title.isEmpty ? NoticeKinds.untitled : record.title }
    private var subtitle: String? {
        if let detail = record.detail, !detail.isEmpty { return detail }
        if let label = record.progress?.label, !label.isEmpty { return label }
        return nil
    }
    private var when: String { NoticeListing.ageWords(at: record.at, now: now) }
    private var sayable: String {
        NoticeListing.sentence(who: record.face?.name, title: ([record.title] + record.chips.map(\.text)).joined(separator: " "), detail: record.detail,
                               when: when, count: count, unread: unread)
    }
    /// The actions as buttons: every action but the press.
    private var buttons: [NoticeAction] { record.actions.filter { $0.press != true } }
    /// The buttons drawn now: an action whose field is open shows its field instead of its button.
    private var shownButtons: [NoticeAction] { buttons.filter { $0.id != replying } }
    private var revealed: Bool { hovered || focus != nil }
    /// It asks the person for something and has no answer yet.
    private var waits: Bool { kind.needs && (record.running || unread) }
    /// New, or going on now. Everything else steps back.
    private var fresh: Bool { unread || record.running || waits }
    private var raised: Bool { waits || hovered || replying != nil || focus == .press }
    private var showsButtonsOver: Bool { !waits && replying == nil && revealed && !shownButtons.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: onPress) {
                line
                    .padding(style.row.padding)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(RoundedRectangle(cornerRadius: style.row.radius, style: .continuous))
            }
            .buttonStyle(TactilePressStyle())
            .focused($focus, equals: .press)
            .overlay(alignment: .trailing) {
                if !waits, replying == nil, !shownButtons.isEmpty {
                    actions
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { buttonsWidth = $0 }
                        .padding(.trailing, style.row.padding)
                        .opacity(revealed ? 1 : 0)
                        .offset(x: revealed || reduceMotion ? 0 : 6)
                        .allowsHitTesting(revealed)
                }
            }
            .accessibilityLabel(sayable)
            .accessibilityHint(grouped ? (open ? "Hides the notices under it" : "Shows the notices under it") : "")
            .accessibilityValue(grouped ? (open ? "Open" : "Closed") : "")
            .contextMenu {
                if let name = record.face?.name, !name.isEmpty {
                    Button("Mute \(name)") {
                        onAction(NoticeAction(id: "mute", label: "Mute \(name)", icon: nil, danger: nil, input: nil,
                                              dismisses: nil, press: nil), nil)
                    }
                }
            }

            if let words = record.expandedText {
                Text(verbatim: words)
                    .font(style.detail.font)
                    .foregroundStyle(colour(style.colours.ink))
                    .multilineTextAlignment(.leading)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, wordsLeft)
                    .padding([.trailing, .bottom], style.row.padding)
            }
            if waits, !shownButtons.isEmpty {
                actions
                    .padding(.leading, wordsLeft)
                    .padding([.trailing, .bottom], style.row.padding)
            }
            if let reply = buttons.first(where: { $0.input != nil && $0.id == replying }) {
                replyField(reply)
                    .padding(.leading, wordsLeft)
                    .padding([.trailing, .bottom], style.row.padding)
            }
        }
        .background {
            if raised {
                TactileButtonFace(hovered: hovered && !waits, cornerRadius: style.row.radius)
                    .transition(.opacity)
            }
        }
        .onHover { hovered = $0 }
        .animation(reduceMotion || still ? nil : .easeOut(duration: 0.14), value: raised)
        .animation(reduceMotion || still ? nil : .easeOut(duration: 0.14), value: revealed)
        .padding(.leading, indented ? style.row.indent : 0)
    }

    /// The words' left edge: the tile and its gap, from the row's padding.
    private var wordsLeft: CGFloat { CGFloat(style.row.padding + style.tile.size + style.row.gap) }

    private var line: some View {
        HStack(alignment: .top, spacing: style.row.gap) {
            tile
            VStack(alignment: .leading, spacing: style.row.lineGap) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    titleLine
                    Spacer(minLength: 4)
                    trailing
                }
                if let subtitle {
                    Text(InlineMarkdown.attributed(from: subtitle))
                        .font(style.detail.font)
                        .foregroundStyle(colour(style.colours.inkSecondary))
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }
            }
            .frame(minHeight: CGFloat(style.tile.size), alignment: subtitle == nil ? .center : .top)
            // The words alone, not the face: a masked part is drawn again as a whole whenever anything in it moves
            .mask { WordsGiveWay(to: showsButtonsOver ? buttonsWidth : 0) }
        }
    }

    /// The name, then the word for what they do now, in its colour. A long name is cut before the word; the word never wraps.
    private var titleLine: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: style.title.size, weight: NoticeTextLook.weightOf(fresh ? style.title.weight : style.read.weight)))
                .foregroundStyle(colour(fresh ? style.colours.ink : style.read.ink))
                .lineLimit(record.chips.isEmpty ? 2 : 1)
                .truncationMode(.tail)
                .multilineTextAlignment(.leading)
                .layoutPriority(0)
            ForEach(Array(record.chips.enumerated()), id: \.offset) { _, chip in
                Text(chip.text)
                    .font(style.state.font)
                    .foregroundStyle(colour(chip.tone.map { style.tone($0).ink } ?? style.colours.inkTertiary))
                    .lineLimit(1)
                    .fixedSize()
                    .layoutPriority(1)
            }
        }
    }

    /// When it happened and how many of it, or how far it is.
    @ViewBuilder
    private var trailing: some View {
        if let value = record.progress?.value {
            Text("\(Int((value * 100).rounded()))%")
                .font(style.time.font.monospacedDigit())
                .foregroundStyle(colour(style.colours.inkSecondary))
                .fixedSize()
        } else {
            HStack(spacing: 6) {
                if count > 1 {
                    let tone = style.tone(kind.rawTone)
                    Text("×\(count)")
                        .font(style.count.font.monospacedDigit())
                        .foregroundStyle(colour(tone.ink))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(colour(tone.fill)))
                }
                Text(when)
                    .font(style.time.font.monospacedDigit())
                    .foregroundStyle(colour(fresh ? style.colours.inkSecondary : style.colours.inkTertiary))
            }
            .lineLimit(1)
            .fixedSize()
        }
    }

    /// Who it is from, as a face with a ring for what they do now; or what it is, as a glossy icon tile.
    private var tile: some View {
        let side = CGFloat(style.tile.size)
        return Group {
            if let face = record.face, let place = place(face) {
                PlaceMark(place, size: side)
            } else if let face = record.face {
                FaceTile(portrait(face), doing: kind.doing, logo: faces.logo(face), size: side)
            } else {
                BadgeIcon(.symbol(kind.symbol), fill: .tone(style.tile.tones[kind.rawTone] ?? style.tile.otherTone), size: side)
                    .symbolVariant(.fill)
            }
        }
        .opacity(fresh ? 1 : style.read.tileOpacity)
    }

    /// The logo of a place or a program that is the sender itself (a face named as its own provider), not somebody there.
    private func place(_ face: NoticeFace) -> LogoMark? {
        guard face.picture == nil, face.id == nil, face.provider.map({ LogoMarks.plain($0) == LogoMarks.plain(face.name) }) ?? true else { return nil }
        return faces.logo(NoticeFace(name: face.name, provider: face.name))
    }

    private func portrait(_ face: NoticeFace) -> FaceTile.Face {
        if let picture = faces.picture(face) { return .picture(picture) }
        if let own = faces.own(face) { return .own(own) }
        return .living(id: face.id ?? face.name)
    }

    private var actions: some View {
        HStack(spacing: 6) {
            ForEach(shownButtons, id: \.id) { action in
                IconButton(
                    name: action.label,
                    symbol: action.icon.flatMap(symbol),
                    title: action.label,
                    variant: action.danger == true ? .destructive : .secondary
                ) {
                    if action.input != nil {
                        replying = action.id
                        draft = ""
                        focus = .words
                    } else {
                        onAction(action, nil)
                    }
                }
                .focused($focus, equals: .action(action.id))
            }
        }
    }

    /// The field that stands in for an action with `input`. Return sends; Escape closes and gives the action's button
    /// back its focus.
    private func replyField(_ action: NoticeAction) -> some View {
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let send = {
            guard !words.isEmpty else { return }
            onAction(action, words)
            close(returnTo: action.id)
        }
        return HStack(spacing: 6) {
            ScreenLookTextField(placeholder: action.input?.placeholder ?? action.label, text: $draft, isStill: still, onSubmit: send)
                .focused($focus, equals: .words)
                .onExitCommand { close(returnTo: action.id) }
                .accessibilityLabel(action.label)
            IconButton(name: action.input?.button ?? action.label, symbol: "arrow.up", variant: .primary, action: send)
                .disabled(words.isEmpty)
        }
    }

    /// Closes the field and gives focus back to the button it replaced (once that button is drawn again).
    private func close(returnTo id: String) {
        replying = nil
        draft = ""
        DispatchQueue.main.async { focus = .action(id) }
    }

    private func colour(_ pair: LookColour) -> Color {
        macLook.colour(pair, scheme: scheme)
    }
}

/// The words of a row fade out before the buttons that lie over their right end.
private struct WordsGiveWay: View {
    let to: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Rectangle()
            if to > 0 {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 20)
                Color.clear.frame(width: to)
            }
        }
        .padding(-3)
    }
}

/// The bell for a menu bar window's top line: the number of rows with a dot, 99+ at most. It moves when that number grows.
public struct NoticeBell: View {
    @ObservedWhileSeen var center: NoticeCenter
    private let isOpen: Bool
    private let onOpen: () -> Void

    @Environment(\.macLook) private var macLook
    @Environment(\.colorScheme) private var scheme

    /// - Parameter isOpen: the list it opens is showing.
    public init(center: NoticeCenter, isOpen: Bool = false, onOpen: @escaping () -> Void) {
        self.center = center
        self.isOpen = isOpen
        self.onOpen = onOpen
    }

    public var body: some View {
        let style = macLook.rows(NoticeListLook.self)
        let badge = NoticeListing.bellBadge(unread: center.unreadCount)
        IconButton(
            name: badge.map { "Notifications, \($0) unread" } ?? "Notifications",
            symbol: "bell",
            variant: .subtle,
            size: .compact,
            isOpen: isOpen,
            news: center.unreadCount,
            iconSize: style.bell.size,
            action: onOpen
        )
        .overlay(alignment: .topTrailing) {
            if let badge {
                Text(badge)
                    .font(style.badge.font.monospacedDigit())
                    .contentTransition(.numericText())
                    .foregroundStyle(macLook.colour(style.colours.badge.ink, scheme: scheme))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(macLook.colour(style.colours.badge.fill, scheme: scheme)))
                    .fixedSize()
                    .offset(x: 4, y: -4)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
    }
}
