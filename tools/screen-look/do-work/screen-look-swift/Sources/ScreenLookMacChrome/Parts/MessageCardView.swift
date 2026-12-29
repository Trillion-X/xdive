import AppKit
import SwiftUI

/// True: the reply box draws its words as text, not in a field. A picture (ImageRenderer) cannot draw a field, so the
/// app's proofs set this; the live card keeps its field.
public extension EnvironmentValues {
    var messageCardStaticWords: Bool {
        get { self[MessageCardStaticWordsKey.self] }
        set { self[MessageCardStaticWordsKey.self] = newValue }
    }
}

private struct MessageCardStaticWordsKey: EnvironmentKey {
    static var defaultValue: Bool { false }
}

/// Where a notice's reply stands. The app sets it: the card shows the box while it is not `composing`.
public enum MessageCardReply: Equatable, Sendable {
    case composing
    case sending
    case sent
    case failed(String)
}

/// What an app adds to one card, for the places the notice cannot say: its own badge, clock and rule label, and a reply box
/// that is already open. Every slot is optional; a card with no slots is the plain card.
public struct MessageCardSlots {
    /// Before the picture and name in the header (the livestream's drag grip and platform badge).
    public var leading: AnyView?
    /// Right after the name in the header, before the chips (the voice toast's session title).
    public var nameTrailing: AnyView?
    /// After the chips, before the dismiss button in the header (the livestream's clock, the voice toast's reply button).
    public var trailing: AnyView?
    /// After the action buttons (the livestream's rule label).
    public var actionTrailing: AnyView?
    /// Under the action buttons, above the reply box (the livestream's mute choices). The app draws it.
    public var belowActions: AnyView?
    /// Before the name in the reply box's top line (the livestream's platform badge).
    public var replyLeading: AnyView?
    /// The reply box is open for this action when the card is first drawn. Nil: it opens when an action asks for words.
    public var openReply: NoticeAction?

    public init(
        leading: AnyView? = nil,
        nameTrailing: AnyView? = nil,
        trailing: AnyView? = nil,
        actionTrailing: AnyView? = nil,
        belowActions: AnyView? = nil,
        replyLeading: AnyView? = nil,
        openReply: NoticeAction? = nil
    ) {
        self.leading = leading
        self.nameTrailing = nameTrailing
        self.trailing = trailing
        self.actionTrailing = actionTrailing
        self.belowActions = belowActions
        self.replyLeading = replyLeading
        self.openReply = openReply
    }
}

/// What a card or stack reports back. The app decides what each report does.
public struct MessageCardActions {
    /// A button or the row was pressed: the notice's id, the action, and the words typed for an action that asks for them ("" otherwise).
    public var onAction: (_ noticeID: String, _ action: NoticeAction, _ words: String) -> Void
    public var onDismiss: (_ noticeID: String) -> Void
    /// The pointer entered (true) or left (false) the stack.
    public var onHoverChanged: (_ hovered: Bool) -> Void
    /// A reply box of this notice opened (true) or closed (false). A panel that must take the keyboard for it reacts to this.
    public var onInteractiveInput: (_ noticeID: String, _ open: Bool) -> Void
    /// Dragging with the Option key held, or the grip, moves the whole stack. Nil: the stack cannot be moved.
    public var onMoveBegan: (() -> Void)?
    public var onMoveMoved: (() -> Void)?
    public var onMoveEnded: (() -> Void)?

    public init(
        onAction: @escaping (_ noticeID: String, _ action: NoticeAction, _ words: String) -> Void,
        onDismiss: @escaping (_ noticeID: String) -> Void,
        onHoverChanged: @escaping (_ hovered: Bool) -> Void = { _ in },
        onInteractiveInput: @escaping (_ noticeID: String, _ open: Bool) -> Void = { _, _ in },
        onMoveBegan: (() -> Void)? = nil,
        onMoveMoved: (() -> Void)? = nil,
        onMoveEnded: (() -> Void)? = nil
    ) {
        self.onAction = onAction
        self.onDismiss = onDismiss
        self.onHoverChanged = onHoverChanged
        self.onInteractiveInput = onInteractiveInput
        self.onMoveBegan = onMoveBegan
        self.onMoveMoved = onMoveMoved
        self.onMoveEnded = onMoveEnded
    }
}

/// One pop-up message card, drawn from one `NoticeRecord`. It knows no app: the notice says what to show, the rows say
/// how it looks, and `tone` (a word such as "info" or "bad") picks its accent colour.
///
/// Its buttons are the notice's actions. An action with an icon is an icon button; one without is a text button, which
/// is primary unless it is `danger` or asks for words. An action that asks for words opens a box for them, and Send runs
/// the action with the words. A notice with `progress` draws a draining ring with the progress label inside it.
/// A notice with a `count` above one shows "×count". A notice whose action is `press` runs it when the card is pressed.
public struct MessageCardView: View {
    public var notice: NoticeRecord
    public var tone: String
    /// True while the stack is fanned out. False: this card may be folded behind the front one.
    public var expanded: Bool
    /// 0 for the front card of a folded stack.
    public var stackIndex: Int
    /// True when the card sits on the right of the screen, so a swipe dismisses to the right.
    public var rightAligned: Bool
    public var reply: MessageCardReply
    public var actions: MessageCardActions
    /// A layer drawn under the card's fill, such as the app's blur. Nil draws nothing.
    public var backdrop: AnyView?
    public var slots: MessageCardSlots

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.messageCardStaticWords) private var staticWords
    @FocusState private var replyFocused: Bool
    @State private var swipeX: CGFloat = 0
    @State private var swiping = false
    @State private var moving = false
    @State private var replyAction: NoticeAction?
    @State private var draft = ""

    public init(
        notice: NoticeRecord,
        tone: String = "info",
        expanded: Bool = false,
        stackIndex: Int = 0,
        rightAligned: Bool = true,
        reply: MessageCardReply = .composing,
        actions: MessageCardActions,
        backdrop: AnyView? = nil,
        slots: MessageCardSlots = MessageCardSlots()
    ) {
        self.notice = notice
        self.tone = tone
        self.expanded = expanded
        self.stackIndex = stackIndex
        self.rightAligned = rightAligned
        self.reply = reply
        self.actions = actions
        self.backdrop = backdrop
        self.slots = slots
        _replyAction = State(initialValue: slots.openReply)
    }

    public var body: some View {
        let rows = look.rows(MessageCardLook.self)
        let folded = !expanded && stackIndex > 0
        let accent = toneColour(tone, rows: rows)
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)

        HStack(spacing: 0) {
            if rows.accent.width > 0 {
                RoundedRectangle(cornerRadius: CGFloat(rows.accent.width) / 2, style: .continuous)
                    .fill(accent)
                    .frame(width: CGFloat(rows.accent.width))
                    .padding(.vertical, CGFloat(rows.accent.vertical))
                    .padding(.leading, CGFloat(rows.accent.leading))
            }
            contentBody(rows: rows, accent: accent)
                .padding(.leading, CGFloat(rows.padding.leading))
                .padding(.trailing, CGFloat(rows.padding.trailing))
                .padding(.vertical, CGFloat(rows.padding.vertical))
                .opacity(folded ? 0 : 1)
                .animation(rows.foldMotion.animation(reduceMotion: reduceMotion, reducedSeconds: motionSeconds), value: folded)
        }
        .frame(width: CGFloat(rows.width), alignment: .leading)
        .background(
            ZStack {
                if rows.surface.material {
                    shape.fill(.ultraThinMaterial)
                }
                if let backdrop {
                    backdrop
                }
                shape.fill(look.colour(rows.surface.glass, scheme: scheme).opacity(rows.surface.glassOpacity))
                shape.fill(LinearGradient(
                    colors: [look.colour(rows.surface.sheen, scheme: scheme), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                ))
            }
            .modifier(ClipOnlyForBackdrop(shape: shape, clip: rows.surface.clipsFill))
            .modifier(CardShadows(shadows: rows.shadows, factor: folded ? rows.backCardShadowFactor : 1,
                                  enabled: rows.surface.shadowsOnBackground))
        )
        .modifier(CardShadows(shadows: rows.shadows, factor: folded ? rows.backCardShadowFactor : 1,
                              enabled: !rows.surface.shadowsOnBackground))
        .offset(x: reduceMotion ? 0 : swipeX)
        .opacity(swipeOpacity(rows.swipe))
        .gesture(swipeGesture(rows: rows))
        .onTapGesture {
            if let press = notice.actions.first(where: { $0.press == true }) {
                run(press)
            }
        }
        .onChange(of: replyAction?.id) { _, id in
            guard id != nil else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(rows.reply.focusDelaySeconds))
                replyFocused = true
            }
        }
        // A reply the app opens or closes (its own Reply key, the newest card's reply) is shown here as well.
        .onChange(of: slots.openReply) { _, open in
            if let open {
                if replyAction?.id != open.id {
                    replyAction = open
                    draft = ""
                }
            } else if replyAction != nil {
                replyAction = nil
                draft = ""
            }
        }
    }

    private var motionSeconds: Double {
        look.rows(MotionRows.self).reducedSeconds
    }

    // MARK: Body

    /// A notice with progress and no face is a timed row (an undo): its ring, title and detail, and its buttons on one line.
    @ViewBuilder
    private func contentBody(rows: MessageCardLook, accent: Color) -> some View {
        if notice.progress != nil && notice.face == nil {
            timedBody(rows: rows)
        } else {
            cardBody(rows: rows, accent: accent)
        }
    }

    @ViewBuilder
    private func cardBody(rows: MessageCardLook, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: CGFloat(rows.gap)) {
            header(rows: rows, accent: accent)

            if notice.face != nil, !notice.title.isEmpty {
                Text(InlineMarkdown.attributed(from: notice.title))
                    .font(font(rows.titleLine))
                    .foregroundStyle(look.colour(rows.titleLine.colour, scheme: scheme))
                    .lineLimit(1)
            }

            if let detail = notice.detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(InlineMarkdown.attributed(from: detail))
                    .font(font(rows.body))
                    .foregroundStyle(look.colour(rows.body.colour, scheme: scheme))
                    .lineLimit(expanded ? rows.bodyLines.expanded : rows.bodyLines.collapsed)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !notice.actions.isEmpty || slots.actionTrailing != nil {
                actionBar(rows: rows)
            }

            if let belowActions = slots.belowActions {
                belowActions
            }

            if replyAction != nil || reply != .composing {
                replyBar(rows: rows)
                    .transition(rows.reply.fadesIn ? AnyTransition.opacity.combined(with: .move(edge: .top)) : AnyTransition.opacity)
            }
        }
    }

    private func header(rows: MessageCardLook, accent: Color) -> some View {
        HStack(spacing: CGFloat(rows.gap)) {
            if let leading = slots.leading {
                leading
            }

            if let progress = notice.progress {
                ring(progress, rows: rows)
            } else if notice.face?.picture != nil {
                picture(rows: rows)
            }

            HStack(spacing: CGFloat(rows.nameSpacing)) {
                Text(notice.face?.name ?? notice.title)
                    .font(font(rows.header))
                    .foregroundStyle(nameColour(rows: rows))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let nameTrailing = slots.nameTrailing {
                    nameTrailing
                }
            }

            ForEach(Array(notice.chips.enumerated()), id: \.offset) { _, chip in
                chipView(chip.text, tone: chip.tone ?? tone, rows: rows)
            }

            if notice.repeats > 1 {
                chipView("\(rows.words.repeatMark)\(notice.repeats)", tone: tone, rows: rows)
            }

            Spacer()

            if let trailing = slots.trailing {
                trailing
            }

            iconButton(symbol: "xmark", label: rows.words.dismiss, ink: nil, rows: rows) {
                actions.onDismiss(notice.id)
            }
        }
    }

    /// The name's colour: the face's tone when it has one (the livestream's VIP names), else the header's ink.
    private func nameColour(rows: MessageCardLook) -> Color {
        if let tone = notice.face?.tone, let pair = rows.accent.tones[tone] {
            return look.colour(pair, scheme: scheme)
        }
        return look.colour(rows.header.colour, scheme: scheme)
    }

    /// The accent of a tone word. A look with no tone at all draws none.
    private func toneColour(_ tone: String, rows: MessageCardLook) -> Color {
        guard let pair = rows.accent.tones[tone] ?? rows.accent.tones["info"] else { return Color.clear }
        return look.colour(pair, scheme: scheme)
    }

    private func chipView(_ text: String, tone: String, rows: MessageCardLook) -> some View {
        let ink = toneColour(tone, rows: rows)
        return Text(text)
            .font(font(rows.chip.text))
            .foregroundStyle(ink)
            .lineLimit(1)
            .padding(.horizontal, CGFloat(rows.chip.horizontalPadding))
            .frame(height: CGFloat(rows.chip.height))
            .background(
                RoundedRectangle(cornerRadius: CGFloat(rows.chip.cornerRadius), style: .continuous)
                    .fill(ink.opacity(rows.chip.fillOpacity))
            )
    }

    /// The face's picture: a web address or a file. While it loads, or when it cannot be read, the space stays empty.
    @ViewBuilder
    private func picture(rows: MessageCardLook) -> some View {
        let size = CGFloat(rows.picture.size)
        if let path = notice.face?.picture, let url = URL(string: path), let urlScheme = url.scheme, urlScheme == "https" || urlScheme == "http" {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.clear
            }
            .frame(width: size, height: size)
            .clipShape(Circle())
        } else if let path = notice.face?.picture, let image = NSImage(contentsOfFile: path) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(Circle())
        } else {
            Color.clear.frame(width: size, height: size)
        }
    }

    private func ring(_ progress: NoticeProgress, rows: MessageCardLook) -> some View {
        let size = CGFloat(rows.ring.size)
        let line = CGFloat(rows.ring.lineWidth)
        let fraction = min(1, max(0, progress.value ?? 0))
        let inset = CGFloat(rows.ring.inset)
        let track = look.colour(rows.ring.track, scheme: scheme)
        let tint = look.colour(rows.ring.tint, scheme: scheme)
        return ZStack {
            Canvas { context, canvas in
                let center = CGPoint(x: canvas.width / 2, y: canvas.height / 2)
                let radius = min(canvas.width, canvas.height) / 2 - inset
                let trackRect = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                let trackPath = Path(ellipseIn: trackRect).strokedPath(StrokeStyle(lineWidth: line, lineCap: .round))
                context.fill(trackPath, with: .color(track))
                if fraction > 0.001 {
                    var arc = Path()
                    arc.addArc(center: center, radius: radius, startAngle: .degrees(-90),
                               endAngle: .degrees(-90 + 360 * fraction), clockwise: false)
                    context.fill(arc.strokedPath(StrokeStyle(lineWidth: line, lineCap: .round)), with: .color(tint))
                }
            }
            .frame(width: size, height: size)
            if let label = progress.label {
                Text(label)
                    .font(font(rows.ring.number).monospacedDigit())
                    .foregroundStyle(look.colour(rows.ring.number.colour, scheme: scheme))
            }
        }
        .frame(width: size, height: size)
    }

    // MARK: Actions

    private func actionBar(rows: MessageCardLook) -> some View {
        HStack(spacing: CGFloat(rows.button.spacing)) {
            actionButtons(rows: rows)

            Spacer(minLength: 4)

            if let actionTrailing = slots.actionTrailing {
                actionTrailing
            }
        }
        .padding(.top, CGFloat(rows.button.topInset))
    }

    /// The notice's buttons. An action that asks for words is hidden while its reply box is open, as the apps do.
    @ViewBuilder
    private func actionButtons(rows: MessageCardLook) -> some View {
        let replying = replyAction != nil || reply != .composing
        ForEach(Array(notice.actions.enumerated()), id: \.offset) { _, action in
            if !(replying && action.input != nil) {
                if let symbol = action.icon {
                    iconButton(symbol: symbol, label: action.label, ink: actionInk(action, rows: rows), rows: rows) {
                        run(action)
                    }
                } else {
                    textButton(action, rows: rows)
                }
            }
        }
    }

    /// An icon button's ink: danger, else its tone (a pinned or open action), else the card's own (nil).
    private func actionInk(_ action: NoticeAction, rows: MessageCardLook) -> LookColour? {
        if action.danger == true { return rows.iconButton.danger }
        return action.tone.flatMap { rows.accent.tones[$0] }
    }

    /// A timed notice's row: the ring, its title and detail, then its buttons, the slot's extra and the dismiss.
    private func timedBody(rows: MessageCardLook) -> some View {
        HStack(spacing: CGFloat(rows.compact.spacing)) {
            if let progress = notice.progress {
                ring(progress, rows: rows)
            }

            VStack(alignment: .leading, spacing: CGFloat(rows.compact.gap)) {
                Text(InlineMarkdown.attributed(from: notice.title))
                    .font(font(rows.compact.title))
                    .foregroundStyle(look.colour(rows.compact.title.colour, scheme: scheme))
                    .lineLimit(1)
                if let detail = notice.detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Text(InlineMarkdown.attributed(from: detail))
                        .font(font(rows.compact.detail))
                        .foregroundStyle(look.colour(rows.compact.detail.colour, scheme: scheme))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            HStack(spacing: CGFloat(rows.compact.buttonSpacing)) {
                actionButtons(rows: rows)
                if let actionTrailing = slots.actionTrailing {
                    actionTrailing
                }
                iconButton(symbol: "xmark", label: rows.words.dismissTimed, ink: nil, rows: rows) {
                    actions.onDismiss(notice.id)
                }
            }
        }
    }

    /// A notice's text action: primary unless it is danger or asks for words.
    private func textButton(_ action: NoticeAction, rows: MessageCardLook) -> some View {
        labelButton(action.label, primary: action.danger != true && action.input == nil, danger: action.danger == true, rows: rows) {
            run(action)
        }
    }

    private func labelButton(
        _ label: String, primary: Bool, danger: Bool = false, rows: MessageCardLook, action: @escaping () -> Void
    ) -> some View {
        let ink: LookColour = primary ? rows.button.ink.primary : (danger ? rows.button.ink.danger : rows.button.ink.secondary)
        return Button(action: action) {
            Text(label)
                .font(font(rows.button.label))
                .foregroundStyle(look.colour(ink, scheme: scheme))
                .lineLimit(1)
                .padding(.horizontal, CGFloat(rows.button.horizontalPadding))
                .frame(height: CGFloat(rows.button.height))
                .background(
                    TactileButtonFace(primary: primary, cornerRadius: CGFloat(rows.button.cornerRadius))
                )
                .modifier(DisabledFade())
        }
        .buttonStyle(TactilePressStyle(isIcon: false))
        .accessibilityLabel(label)
    }

    private func iconButton(symbol: String, label: String, ink: LookColour?, rows: MessageCardLook, action: @escaping () -> Void) -> some View {
        MessageCardIconButton(
            symbol: symbol,
            label: label,
            ink: ink ?? rows.iconButton.ink,
            rows: rows.iconButton,
            action: action
        )
    }

    private func run(_ action: NoticeAction) {
        if action.input != nil {
            replyAction = action
            draft = ""
            actions.onInteractiveInput(notice.id, true)
            return
        }
        actions.onAction(notice.id, action, "")
        if action.dismisses == true {
            actions.onDismiss(notice.id)
        }
    }

    private func closeReply() {
        replyAction = nil
        draft = ""
        replyFocused = false
        actions.onInteractiveInput(notice.id, false)
    }

    private func sendReply() {
        guard let action = replyAction else { return }
        let words = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        actions.onAction(notice.id, action, words)
    }

    // MARK: Reply

    @ViewBuilder
    private func replyBar(rows: MessageCardLook) -> some View {
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.reply.wellCornerRadius), style: .continuous)
        switch reply {
        case .sending:
            statusRow(rows.reply.sending, text: rows.words.sending.replacingOccurrences(of: "{provider}", with: notice.face?.provider ?? ""),
                      rows: rows, fill: rows.reply.wellFill) {
                ProgressView().controlSize(.mini)
            }
        case .sent:
            statusRow(rows.reply.sent, text: rows.words.sent, rows: rows, fill: rows.reply.sentFill) {
                EmptyView()
            }
        case .failed(let message):
            HStack(spacing: CGFloat(rows.reply.failed.spacing)) {
                statusSymbol(rows.reply.failed, rows: rows)
                Text(message)
                    .font(font(rows.reply.failed.text))
                    .foregroundStyle(look.colour(rows.reply.failed.text.colour, scheme: scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                labelButton(rows.words.retry, primary: true, rows: rows) { sendReply() }
                iconButton(symbol: "xmark", label: rows.words.cancelReply, ink: nil, rows: rows) {
                    closeReply()
                }
            }
            .padding(.horizontal, CGFloat(rows.reply.failed.padding))
            .frame(height: CGFloat(rows.reply.statusHeight))
            .background(shape.fill(look.colour(rows.reply.failedFill, scheme: scheme)))
        case .composing:
            VStack(alignment: .leading, spacing: CGFloat(rows.reply.wellSpacing)) {
                HStack(spacing: CGFloat(rows.reply.wellSpacing)) {
                    if let replyLeading = slots.replyLeading {
                        replyLeading
                    }
                    Text(notice.face?.name ?? notice.title)
                        .font(font(rows.reply.name))
                        .foregroundStyle(look.colour(rows.reply.name.colour, scheme: scheme))
                        .lineLimit(1)
                    Spacer()
                    Text(rows.words.escapeHint)
                        .font(font(rows.reply.hint))
                        .foregroundStyle(look.colour(rows.reply.hint.colour, scheme: scheme))
                }
                HStack(spacing: CGFloat(rows.reply.fieldSpacing)) {
                    ZStack(alignment: .leading) {
                        if staticWords {
                            Text(draft.isEmpty ? (replyAction?.input?.placeholder ?? rows.words.send) : draft)
                                .font(font(draft.isEmpty ? rows.reply.placeholder : rows.reply.text))
                                .foregroundStyle(look.colour(draft.isEmpty ? rows.reply.placeholder.colour : rows.reply.text.colour, scheme: scheme))
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        } else {
                            if draft.isEmpty {
                                Text(replyAction?.input?.placeholder ?? rows.words.send)
                                    .font(font(rows.reply.placeholder))
                                    .foregroundStyle(look.colour(rows.reply.placeholder.colour, scheme: scheme))
                                    .lineLimit(1)
                            }
                            TextField("", text: $draft)
                                .textFieldStyle(.plain)
                                .font(font(rows.reply.text))
                                .foregroundStyle(look.colour(rows.reply.text.colour, scheme: scheme))
                                .focused($replyFocused)
                                .onSubmit { sendReply() }
                                .onExitCommand { closeReply() }
                        }
                    }
                    .padding(.horizontal, CGFloat(rows.reply.fieldPadding))
                    .frame(height: CGFloat(rows.reply.fieldHeight))
                    .background(
                        RoundedRectangle(cornerRadius: CGFloat(rows.reply.fieldCornerRadius), style: .continuous)
                            .fill(look.colour(rows.reply.fieldFill, scheme: scheme))
                    )
                    labelButton(replyAction?.input?.button ?? rows.words.send, primary: true, rows: rows) { sendReply() }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(CGFloat(rows.reply.wellPadding))
            .background(shape.fill(look.colour(rows.reply.wellFill, scheme: scheme)))
        }
    }

    private func statusRow<Leading: View>(
        _ row: CardStatusRow,
        text: String,
        rows: MessageCardLook,
        fill: LookColour,
        @ViewBuilder leading: () -> Leading
    ) -> some View {
        HStack(spacing: CGFloat(row.spacing)) {
            leading()
            statusSymbol(row, rows: rows)
            Text(text)
                .font(font(row.text))
                .foregroundStyle(look.colour(row.text.colour, scheme: scheme))
            Spacer()
        }
        .padding(.horizontal, CGFloat(row.padding))
        .frame(height: CGFloat(rows.reply.statusHeight))
        .background(
            RoundedRectangle(cornerRadius: CGFloat(rows.reply.wellCornerRadius), style: .continuous)
                .fill(look.colour(fill, scheme: scheme))
        )
    }

    /// A status line's symbol, in its words' colour. A row with no symbol draws none.
    @ViewBuilder
    private func statusSymbol(_ row: CardStatusRow, rows: MessageCardLook) -> some View {
        if let symbol = row.symbol {
            Image(systemName: symbol)
                .font(.system(size: CGFloat(row.symbolSize), weight: .semibold))
                .foregroundStyle(look.colour(row.text.colour, scheme: scheme))
        }
    }

    private func font(_ text: PartTextLook) -> Font {
        .system(size: CGFloat(text.size), weight: text.weight.value)
    }

    // MARK: Swipe and move

    private var swipeDirection: CGFloat { rightAligned ? 1 : -1 }

    private func swipeOpacity(_ swipe: CardSwipe) -> Double {
        let travel = abs(swipeX)
        guard travel > CGFloat(swipe.fadeStart) else { return 1 }
        let ratio = min(1, Double(travel) / swipe.fadeTravel)
        return max(swipe.fadeFloor, 1 - ratio * (1 - swipe.fadeFloor))
    }

    private func swipeGesture(rows: MessageCardLook) -> some Gesture {
        let swipe = rows.swipe
        return DragGesture(minimumDistance: CGFloat(swipe.minimumDistance), coordinateSpace: .local)
            .onChanged { value in
                if !moving && !swiping {
                    if NSEvent.modifierFlags.contains(.option), let began = actions.onMoveBegan {
                        moving = true
                        began()
                    } else if swipe.enabled,
                              abs(value.translation.width) > abs(value.translation.height) * CGFloat(swipe.axisRatio),
                              replyAction == nil {
                        swiping = true
                    }
                }
                if moving {
                    actions.onMoveMoved?()
                } else if swiping {
                    let raw = value.translation.width
                    let along = raw * swipeDirection
                    if along >= 0 {
                        swipeX = raw
                    } else {
                        // A logarithmic rubber band, capped in the opposite direction.
                        let opposite = abs(along)
                        let damped = CGFloat(swipe.rubberCap) * (1 - exp(-opposite / CGFloat(swipe.rubberScale)))
                        swipeX = -damped * swipeDirection
                    }
                }
            }
            .onEnded { value in
                if moving {
                    moving = false
                    actions.onMoveEnded?()
                    return
                }
                guard swiping else { return }
                swiping = false
                let threshold = min(CGFloat(swipe.commitCap), CGFloat(rows.width) * CGFloat(swipe.commitFraction))
                let projected = value.predictedEndTranslation.width * swipeDirection
                let actual = value.translation.width * swipeDirection
                if actual >= threshold || projected >= CGFloat(swipe.projectedCommit) {
                    withAnimation(swipe.exitMotion.animation(reduceMotion: reduceMotion, reducedSeconds: motionSeconds)) {
                        swipeX = swipeDirection * (CGFloat(rows.width) + CGFloat(swipe.exitExtra))
                    }
                    let id = notice.id
                    let dismiss = actions.onDismiss
                    Task { @MainActor in
                        try? await Task.sleep(for: .seconds(swipe.exitSeconds))
                        dismiss(id)
                    }
                } else {
                    withAnimation(swipe.springBack.animation(reduceMotion: reduceMotion, reducedSeconds: motionSeconds)) {
                        swipeX = 0
                    }
                }
            }
    }
}

/// Clips the card's fills to its shape when the surface says so (the livestream does; the voice toast's corners are not clipped).
private struct ClipOnlyForBackdrop: ViewModifier {
    let shape: RoundedRectangle
    let clip: Bool

    func body(content: Content) -> some View {
        if clip {
            content.clipShape(shape)
        } else {
            content
        }
    }
}

/// A disabled button reads as half-faded, as the apps' compact buttons do.
private struct DisabledFade: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.opacity(isEnabled ? 1 : 0.5)
    }
}

/// The card's shadows, one per row, each at the given share of its strength.
private struct CardShadows: ViewModifier {
    let shadows: [CardShadow]
    let factor: Double
    /// False: the modifier draws nothing (the shadows are drawn by the other place the surface asks for them).
    let enabled: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        guard enabled else { return AnyView(content) }
        return shadows.reduce(AnyView(content)) { view, shadow in
            AnyView(view.shadow(
                color: look.colour(shadow.colour, scheme: scheme).opacity(factor),
                radius: CGFloat(shadow.radius),
                x: 0,
                y: CGFloat(shadow.y)
            ))
        }
    }
}

/// One icon button of a card: a rounded well that lifts on hover.
private struct MessageCardIconButton: View {
    let symbol: String
    let label: String
    let ink: LookColour
    let rows: CardIconButton
    let action: () -> Void

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: CGFloat(rows.symbolSize), weight: rows.symbolWeight.value))
                .foregroundStyle(hovered ? look.colour(rows.inkHover, scheme: scheme) : look.colour(ink, scheme: scheme))
                .frame(width: CGFloat(rows.size), height: CGFloat(rows.size))
                .background(
                    RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
                        .fill(look.colour(hovered ? rows.hover : rows.rest, scheme: scheme))
                )
        }
        .buttonStyle(TactilePressStyle(isIcon: true))
        .onHover { hovered = $0 }
        .accessibilityLabel(label)
        .help(label)
    }
}
