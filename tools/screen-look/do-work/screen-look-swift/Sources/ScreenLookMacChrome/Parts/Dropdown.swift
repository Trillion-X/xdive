import SwiftUI

/// The dropdown's numbers. Row path: `dropdown`. The base rows are the values the dropdown has today; an app's folder overrides what differs.
public struct DropdownLook: LookRows {
    public static var key: String { "dropdown" }
    /// The trigger's words when nothing is chosen and the call gives none.
    public var defaultPlaceholder: String
    public var trigger: DropdownTriggerRows
    public var popover: DropdownPopoverRows
}

public struct DropdownTriggerRows: Codable, Sendable, Equatable {
    public var height: Double
    public var cornerRadius: Double
    public var horizontalPadding: Double
    public var spacing: Double
    /// Space between the label and the chevron.
    public var labelGap: Double
    public var minWidth: Double
    public var maxWidth: Double
    public var dotSize: Double
    public var disabledOpacity: Double
    public var label: FieldFontLook
    public var labelColour: LookColour
    public var placeholderColour: LookColour
    /// The chosen option's symbol, when it has one and no dot.
    public var symbol: FieldIconLook
    public var chevron: FieldSymbolLook
    /// Degrees the chevron turns through when the list opens.
    public var chevronTurn: Double
    public var chevronMotion: AnimationLook
}

public struct DropdownPopoverRows: Codable, Sendable, Equatable {
    public var padding: Double
    /// Narrowest the popover list is, for a dropdown whose call gives none.
    public var minWidth: Double
    /// Narrowest, for a dropdown built from plain (value, label) pairs.
    public var minWidthSimple: Double
    public var maxWidth: Double
    /// The list scrolls when it has more options than this.
    public var scrollAboveOptions: Int
    public var maxHeight: Double
    public var spacing: Double
    /// Typing a word jumps to an option. A pause longer than this starts a new word.
    public var typeAheadSeconds: Double
    public var divider: DropdownDividerRows
    public var group: DropdownGroupRows
    public var search: DropdownSearchRows
}

/// The room around a group's name, and around the words of an empty list.
public struct DropdownGroupRows: Codable, Sendable, Equatable {
    public var horizontalInset: Double
    public var above: Double
    public var below: Double
}

public struct DropdownSearchRows: Codable, Sendable, Equatable {
    /// A list with more options than this has a search field on top.
    public var aboveOptions: Int
    public var prompt: String
    /// What the list says when nothing has the typed words.
    public var nothing: String
}

public struct DropdownDividerRows: Codable, Sendable, Equatable {
    public var colour: LookColour
    public var height: Double
    public var horizontalInset: Double
    public var verticalInset: Double
}

/// One choice in a dropdown. `isDividerBefore` draws a rule above it; `isEnabled` false shows it dimmed and skips it.
/// `group` is the name that stands above the first option of each group.
public struct ScreenLookDropdownOption<Value: Hashable>: Identifiable {
    public let value: Value
    public let label: String
    public var subtitle: String?
    public var symbol: String?
    public var statusDotColor: Color?
    public var group: String?
    public var isDividerBefore: Bool
    public var isEnabled: Bool

    public var id: Value { value }

    public init(
        value: Value,
        label: String,
        subtitle: String? = nil,
        symbol: String? = nil,
        statusDotColor: Color? = nil,
        group: String? = nil,
        isDividerBefore: Bool = false,
        isEnabled: Bool = true
    ) {
        self.value = value
        self.label = label
        self.subtitle = subtitle
        self.symbol = symbol
        self.statusDotColor = statusDotColor
        self.group = group
        self.isDividerBefore = isDividerBefore
        self.isEnabled = isEnabled
    }
}

/// A dropdown: a tactile trigger that opens a popover list. Arrow keys move, Return chooses, typing jumps, Escape closes.
/// In a long list typing searches instead.
public struct ScreenLookDropdown<Selection: Hashable>: View {
    @Binding public var selection: Selection
    public let options: [ScreenLookDropdownOption<Selection>]
    public var placeholder: String?
    public var minWidth: CGFloat?
    public var maxWidth: CGFloat?
    public var popoverMinWidth: CGFloat?
    public var accessibilityLabel: String
    private var usesSimplePopoverWidth = false

    @State private var isPresented = false
    @State private var highlighted: Selection?
    /// Where the keys moved the highlight. The list scrolls there; the mouse never makes it scroll.
    @State private var moved: Selection?
    @State private var typed = ""
    @State private var typedAt = Date.distantPast
    @FocusState private var listFocused: Bool

    @Environment(\.macLook) private var look

    public init(
        selection: Binding<Selection>,
        options: [ScreenLookDropdownOption<Selection>],
        placeholder: String? = nil,
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat? = nil,
        popoverMinWidth: CGFloat? = nil,
        accessibilityLabel: String = ""
    ) {
        self._selection = selection
        self.options = options
        self.placeholder = placeholder
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.popoverMinWidth = popoverMinWidth
        self.accessibilityLabel = accessibilityLabel
    }

    public init(
        selection: Binding<Selection>,
        simpleOptions: [(value: Selection, label: String)],
        placeholder: String? = nil,
        minWidth: CGFloat? = nil,
        maxWidth: CGFloat? = nil,
        popoverMinWidth: CGFloat? = nil,
        accessibilityLabel: String = ""
    ) {
        self.init(
            selection: selection,
            options: simpleOptions.map { ScreenLookDropdownOption(value: $0.value, label: $0.label) },
            placeholder: placeholder,
            minWidth: minWidth,
            maxWidth: maxWidth,
            popoverMinWidth: popoverMinWidth,
            accessibilityLabel: accessibilityLabel
        )
        usesSimplePopoverWidth = true
    }

    public var body: some View {
        let rows = look.rows(DropdownLook.self)
        let selected = options.first { $0.value == selection }
        let displayLabel = selected?.label ?? placeholder ?? rows.defaultPlaceholder
        let popoverWidth = popoverMinWidth
            ?? CGFloat(usesSimplePopoverWidth ? rows.popover.minWidthSimple : rows.popover.minWidth)

        DropdownTrigger(
            displayLabel: displayLabel,
            isPlaceholder: selected == nil,
            symbol: selected?.symbol,
            dotColor: selected?.statusDotColor,
            expanded: isPresented,
            minWidth: minWidth,
            maxWidth: maxWidth
        ) {
            isPresented.toggle()
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            let searches = options.count > rows.popover.search.aboveOptions
            let shown = searches ? DropdownKeys.found(typed, in: options) : options
            DropdownListFace(
                options: shown,
                selection: selection,
                highlighted: highlighted,
                moved: moved,
                popoverMinWidth: popoverWidth,
                search: searches ? $typed : nil,
                onChoose: choose,
                onHover: hover
            )
            .focusable(!searches)
            .focused($listFocused)
            .focusEffectDisabled()
            .onAppear { listFocused = !searches }
            .onKeyPress(phases: [.down, .repeat]) { press in
                handleKey(press, in: shown, searches: searches, rows.popover)
            }
            .onChange(of: typed) { _, words in
                guard searches else { return }
                move(to: words.isEmpty ? nil : DropdownKeys.moved(from: nil, by: 1, in: shown))
            }
        }
        .accessibilityLabel(accessibilityLabel.isEmpty ? displayLabel : "\(accessibilityLabel): \(displayLabel)")
        .onChange(of: isPresented) { _, open in
            if !open {
                move(to: nil)
                typed = ""
            }
        }
    }

    private func choose(_ value: Selection) {
        selection = value
        isPresented = false
    }

    /// The mouse and the keyboard share one highlight: entering a row highlights it; leaving clears it only if it still is that row.
    private func hover(_ value: Selection, _ over: Bool) {
        if over {
            highlighted = value
        } else if highlighted == value {
            highlighted = nil
        }
    }

    private func move(to value: Selection?) {
        highlighted = value
        moved = value
    }

    private func handleKey(
        _ press: KeyPress, in options: [ScreenLookDropdownOption<Selection>], searches: Bool, _ rows: DropdownPopoverRows
    ) -> KeyPress.Result {
        switch press.key {
        case .downArrow:
            move(to: DropdownKeys.moved(from: highlighted ?? selection, by: 1, in: options))
            return .handled
        case .upArrow:
            move(to: DropdownKeys.moved(from: highlighted ?? selection, by: -1, in: options))
            return .handled
        case .return:
            if let target = highlighted, DropdownKeys.isEnabled(target, in: options) {
                choose(target)
            }
            return .handled
        case .escape:
            isPresented = false
            return .handled
        default:
            guard !searches, DropdownKeys.isTypeable(press) else { return .ignored }
            let now = Date()
            if now.timeIntervalSince(typedAt) > rows.typeAheadSeconds { typed = "" }
            typed += press.characters
            typedAt = now
            if let match = DropdownKeys.typed(typed, in: options) ?? DropdownKeys.typed(press.characters, in: options) {
                move(to: match)
            }
            return .handled
        }
    }
}

/// The trigger: the chosen label (or the prompt), its dot or symbol, and a chevron that turns when the list is open.
struct DropdownTriggerFace: View {
    let displayLabel: String
    var isPlaceholder = false
    var symbol: String?
    var dotColor: Color?
    var expanded = false
    var minWidth: CGFloat?
    var maxWidth: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let rows = look.rows(DropdownLook.self).trigger
        let shape = RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)

        HStack(spacing: CGFloat(rows.spacing)) {
            if let dotColor {
                Circle()
                    .fill(dotColor)
                    .frame(width: CGFloat(rows.dotSize), height: CGFloat(rows.dotSize))
                    .accessibilityHidden(true)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(rows.symbol.font)
                    .foregroundStyle(look.colour(rows.symbol.colour, scheme: scheme))
            }
            Text(displayLabel)
                .font(rows.label.font)
                .foregroundStyle(look.colour(isPlaceholder ? rows.placeholderColour : rows.labelColour, scheme: scheme))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: CGFloat(rows.labelGap))
            Image(systemName: rows.chevron.symbol)
                .font(rows.chevron.font)
                .foregroundStyle(look.colour(rows.chevron.colour, scheme: scheme))
                .rotationEffect(.degrees(expanded ? rows.chevronTurn : 0))
                .animation(look.partAnimation(rows.chevronMotion, reduceMotion: reduceMotion), value: expanded)
        }
        .padding(.horizontal, CGFloat(rows.horizontalPadding))
        .frame(minWidth: minWidth ?? CGFloat(rows.minWidth), maxWidth: maxWidth ?? CGFloat(rows.maxWidth))
        .frame(height: CGFloat(rows.height))
        .background {
            TactileButtonFace(primary: false, pressed: expanded, cornerRadius: CGFloat(rows.cornerRadius))
        }
        .contentShape(shape)
    }
}

/// The trigger as a button: the face, the press style, and the fixed size and disabled dimming the old trigger had.
/// `maxWidth` is never nil in any call, so the fixed size is off on both axes.
struct DropdownTrigger: View {
    let displayLabel: String
    var isPlaceholder = false
    var symbol: String?
    var dotColor: Color?
    var expanded = false
    var minWidth: CGFloat?
    var maxWidth: CGFloat?
    var action: () -> Void

    @Environment(\.macLook) private var look
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        let rows = look.rows(DropdownLook.self).trigger
        Button(action: action) {
            DropdownTriggerFace(
                displayLabel: displayLabel,
                isPlaceholder: isPlaceholder,
                symbol: symbol,
                dotColor: dotColor,
                expanded: expanded,
                minWidth: minWidth,
                maxWidth: maxWidth
            )
        }
        .buttonStyle(TactilePressStyle())
        .fixedSize(horizontal: false, vertical: false)
        .opacity(isEnabled ? 1.0 : rows.disabledOpacity)
    }
}

/// The popover's list: one menu row per option, each group's name above it, a rule before the marked ones, and a scroll above the
/// row-set count. With `search` there is a field on top, and the list keeps its height while the words change.
struct DropdownListFace<Value: Hashable>: View {
    let options: [ScreenLookDropdownOption<Value>]
    let selection: Value
    let highlighted: Value?
    var moved: Value?
    let popoverMinWidth: CGFloat
    var search: Binding<String>?
    var onChoose: (Value) -> Void
    var onHover: (Value, Bool) -> Void

    @FocusState private var searchFocused: Bool
    /// The option the list stands at.
    @State private var place: Int?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let rows = look.rows(DropdownLook.self).popover

        VStack(spacing: CGFloat(rows.padding)) {
            if let search {
                ScreenLookSearchField(prompt: rows.search.prompt, text: search)
                    .focused($searchFocused)
                    .onAppear { searchFocused = true }
            }
            if search != nil || options.count > rows.scrollAboveOptions {
                ScrollView(.vertical, showsIndicators: true) {
                    // Hundreds of options: each is made when it comes into sight.
                    LazyVStack(alignment: .leading, spacing: CGFloat(rows.spacing)) { menu(rows) }
                        .scrollTargetLayout()
                }
                .scrollPosition(id: $place, anchor: moved == nil ? .center : nil)
                .frame(minHeight: search == nil ? nil : CGFloat(rows.maxHeight), maxHeight: CGFloat(rows.maxHeight))
                .onAppear { place = index(of: selection) }
                .onChange(of: moved) { _, value in place = index(of: value) ?? place }
            } else {
                VStack(alignment: .leading, spacing: CGFloat(rows.spacing)) { menu(rows) }
            }
        }
        .padding(CGFloat(rows.padding))
        .frame(minWidth: popoverMinWidth, maxWidth: CGFloat(rows.maxWidth))
    }

    private func index(of value: Value?) -> Int? { options.firstIndex { $0.value == value } }

    @ViewBuilder private func menu(_ rows: DropdownPopoverRows) -> some View {
        ForEach(Array(options.enumerated()), id: \.offset) { at, option in
            VStack(alignment: .leading, spacing: CGFloat(rows.spacing)) {
                if option.isDividerBefore {
                    divider(rows.divider)
                }
                if let group = option.group, at == 0 || options[at - 1].group != group {
                    words(group, rows.group)
                }
                ScreenLookMenuRow(
                    label: option.label,
                    subtitle: option.subtitle,
                    dotColor: option.statusDotColor,
                    symbol: option.symbol,
                    isSelected: option.value == selection,
                    isHighlighted: highlighted == option.value
                ) {
                    onChoose(option.value)
                }
                .disabled(!option.isEnabled)
                .onHover { over in onHover(option.value, over && option.isEnabled) }
            }
        }
        if options.isEmpty {
            words(rows.search.nothing, rows.group)
        }
    }

    private func words(_ text: String, _ rows: DropdownGroupRows) -> some View {
        SectionHeader(text: text)
            .padding(.horizontal, CGFloat(rows.horizontalInset))
            .padding(.top, CGFloat(rows.above))
            .padding(.bottom, CGFloat(rows.below))
    }

    private func divider(_ rows: DropdownDividerRows) -> some View {
        Rectangle()
            .fill(look.colour(rows.colour, scheme: scheme))
            .frame(height: CGFloat(rows.height))
            .padding(.horizontal, CGFloat(rows.horizontalInset))
            .padding(.vertical, CGFloat(rows.verticalInset))
    }
}
