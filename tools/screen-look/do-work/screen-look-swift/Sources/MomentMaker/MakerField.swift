import ScreenLookMacChrome
import SwiftUI

/// The one field: words, the microphone and the arrow, as in the message field of the menu.
struct MakerField: View {
    @Binding var text: String
    let prompt: String
    /// What the arrow does, for a screen reader.
    let goName: String
    let canGo: Bool
    var isBusy = false
    var isListening = false
    /// False while something else on the card is typed in. The keyboard comes back here when that is done.
    var isMain = true
    /// Nil: the app has no dictation, so there is no microphone.
    var listen: (() -> Void)?
    let go: () -> Void

    @FocusState private var focused: Bool
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let maker = look.rows(MomentMakerLook.self)
        let rows = maker.field
        let corner = max(0, rows.cornerRadius - rows.inset)
        HStack(spacing: CGFloat(rows.gap)) {
            TextField("", text: $text)
                .textFieldStyle(.plain)
                .font(rows.font.font)
                .foregroundStyle(look.colour(rows.ink, scheme: scheme))
                .focused($focused)
                .onSubmit(go)
                .accessibilityLabel(prompt)
                // The system draws its own prompt as dark as typed words while the field isn't in use.
                .overlay(alignment: .leading) {
                    if text.isEmpty {
                        Text(prompt)
                            .font(rows.font.font)
                            .foregroundStyle(look.colour(rows.promptInk, scheme: scheme))
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
            if let listen {
                IconButton(name: maker.words.listen, symbol: "mic.fill", variant: .subtle, isActive: isListening, cornerRadius: corner, action: listen)
            }
            IconButton(name: goName, symbol: "arrow.up", variant: canGo ? .primary : .subtle, isBusy: isBusy, cornerRadius: corner, action: go)
                .disabled(!canGo)
        }
        .padding(.leading, CGFloat(rows.leading))
        .padding(.trailing, CGFloat(rows.inset))
        .frame(height: CGFloat(rows.height))
        .background { BorderlessTonalGlassWell(cornerRadius: CGFloat(rows.cornerRadius), focused: focused) }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onAppear { focused = true }
        .onChange(of: isMain) { _, main in
            if main { focused = true }
        }
    }
}

extension View {
    /// Hands the plain keys to the maker. A key held with Command, Option or Control is somebody else's.
    func momentKeys(_ press: @escaping (MomentKey) -> Bool) -> some View {
        onKeyPress(phases: [.down, .repeat]) { pressed in
            guard pressed.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
            let key: MomentKey
            switch pressed.key {
            case .upArrow: key = .up
            case .downArrow: key = .down
            case .leftArrow: key = .left
            case .rightArrow: key = .right
            case .return: key = .take
            case .escape: key = .escape
            case .tab: key = .tab
            default: return .ignored
            }
            return press(key) ? .handled : .ignored
        }
    }
}
