import SwiftUI

/// The pop-up cards as one stack. Collapsed, the first `peek.maxVisible` notices sit in a fan behind the front card and
/// the front card takes the pointer. Expanded, every shown card is listed with `stackSpacing` between them. The rest of
/// the notices stay in the app; the stack only draws the ones it is given.
public struct MessageCardStack: View {
    public var notices: [NoticeRecord]
    public var expanded: Bool
    /// True when the stack grows down from its top edge (a stack placed at the top of the screen), false when it grows up.
    public var growsDown: Bool
    public var rightAligned: Bool
    /// The tone word for each notice. Unset notices get `info`.
    public var tone: (NoticeRecord) -> String
    /// Where each notice's reply stands.
    public var reply: (NoticeRecord) -> MessageCardReply
    public var backdrop: AnyView?
    /// What the app adds to each notice's card. Unset notices get no slots.
    public var slots: (NoticeRecord) -> MessageCardSlots
    public var actions: MessageCardActions

    @Environment(\.macLook) private var look
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(
        notices: [NoticeRecord],
        expanded: Bool = false,
        growsDown: Bool = true,
        rightAligned: Bool = true,
        tone: @escaping (NoticeRecord) -> String = { _ in "info" },
        reply: @escaping (NoticeRecord) -> MessageCardReply = { _ in .composing },
        backdrop: AnyView? = nil,
        slots: @escaping (NoticeRecord) -> MessageCardSlots = { _ in MessageCardSlots() },
        actions: MessageCardActions
    ) {
        self.notices = notices
        self.expanded = expanded
        self.growsDown = growsDown
        self.rightAligned = rightAligned
        self.tone = tone
        self.reply = reply
        self.backdrop = backdrop
        self.slots = slots
        self.actions = actions
    }

    /// How many of `total` notices the stack draws: all of them up to `maxVisible`, and at least one when there is any.
    public static func visibleCount(total: Int, maxVisible: Int) -> Int {
        guard total > 0 else { return 0 }
        return min(total, max(1, maxVisible))
    }

    public var body: some View {
        let rows = look.rows(MessageCardLook.self)
        let count = Self.visibleCount(total: notices.count, maxVisible: rows.peek.maxVisible)
        let visible = Array(notices.prefix(count))
        let reduced = reduceMotion
        let motion = rows.stackMotion.animation(reduceMotion: reduced, reducedSeconds: look.rows(MotionRows.self).reducedSeconds)

        Group {
            if expanded {
                VStack(spacing: CGFloat(rows.stackSpacing)) {
                    let ordered = growsDown ? visible : Array(visible.reversed())
                    ForEach(ordered, id: \.id) { notice in
                        card(notice, index: 0, expanded: true)
                    }
                }
                .contentShape(Rectangle())
            } else if !visible.isEmpty {
                let peekAllowance = CGFloat(max(0, visible.count - 1)) * CGFloat(rows.peek.offset)
                ZStack(alignment: growsDown ? .top : .bottom) {
                    ForEach(Array(visible.enumerated()).reversed(), id: \.element.id) { index, notice in
                        card(notice, index: index, expanded: false)
                            .scaleEffect(
                                reduced ? 1 : max(CGFloat(rows.peek.minScale), 1 - CGFloat(index) * CGFloat(rows.peek.scaleStep)),
                                anchor: growsDown ? .bottom : .top
                            )
                            .offset(y: reduced ? 0 : CGFloat(index) * CGFloat(rows.peek.offset) * (growsDown ? 1 : -1))
                            .opacity(opacity(index, rows.peek.opacities))
                            .zIndex(Double(visible.count - index))
                            .allowsHitTesting(index == 0)
                    }
                }
                .padding(growsDown ? .bottom : .top, reduced ? 0 : peekAllowance)
                .contentShape(Rectangle())
            }
        }
        .animation(motion, value: expanded)
        .animation(rows.enter.motion.animation(reduceMotion: reduced, reducedSeconds: look.rows(MotionRows.self).reducedSeconds), value: visible.map(\.id))
        .onHover { actions.onHoverChanged($0) }
    }

    /// A card comes in from its side and grows to full size, and goes out by fading. Reduce Motion: only the fade.
    private func card(_ notice: NoticeRecord, index: Int, expanded: Bool) -> some View {
        let rows = look.rows(MessageCardLook.self)
        let direction: CGFloat = rightAligned ? 1 : -1
        return MessageCardView(
            notice: notice,
            tone: tone(notice),
            expanded: expanded,
            stackIndex: index,
            rightAligned: rightAligned,
            reply: reply(notice),
            actions: actions,
            backdrop: backdrop,
            slots: slots(notice)
        )
        .transition(reduceMotion ? .opacity : .asymmetric(
            insertion: .offset(x: direction * CGFloat(rows.enter.offsetX))
                .combined(with: .scale(scale: CGFloat(rows.enter.scale)))
                .combined(with: .opacity),
            removal: .opacity
        ))
    }

    private func opacity(_ index: Int, _ opacities: [Double]) -> Double {
        guard !opacities.isEmpty else { return 1 }
        return opacities[min(index, opacities.count - 1)]
    }
}
