import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// Settings > "Drawings and stickers": who put what there, and what you put there yourself.
struct OnYourScreenPane: View {
    @ObservedWhileSeen var state: AppState
    @ObservedWhileSeen private var things: WhoseThings
    private let onCompactTitleChange: ((Bool) -> Void)?
    /// You wanted to paste, and nothing you copied is a picture.
    @ViewState private var hasNoPicture = false

    init(state: AppState, onCompactTitleChange: ((Bool) -> Void)? = nil) {
        (self.state, things, self.onCompactTitleChange) = (state, state.overlay.things, onCompactTitleChange)
    }

    var body: some View {
        SettingsPaneScroll(pane: .screen, onCompactTitleChange: onCompactTitleChange) {
            SettingsSection(title: "Drawings and stickers on screen") {
                ForEach(things.people) { SomebodysThings(one: $0, things: things, isAlone: things.people.count == 1) }
                if !things.showsEverybodys {
                    SettingsRow(title: "Some drawings and stickers are hidden") {
                        ScreenLookTactileButton(title: "Show all drawings and stickers") { things.showEverybodys() }
                    }
                } else if things.people.isEmpty {
                    nothing
                }
            }

            SettingsSection(title: "Drawing") {
                SettingsRow(title: "Draw on the screen") {
                    ScreenLookTactileButton(title: "Draw", symbol: "scribble.variable", shortcut: "⌘⇧D") { state.openDrawingAndLayersToolbar() }
                }
                SettingsToggleRow(title: "Let xdive draw on my screen", help: SettingsHelpCatalog.drawingOn, isOn: $state.drawingOn)
                SettingsToggleRow(title: "Let AIs see their own drawings", help: SettingsHelpCatalog.modelSeesDrawings, isOn: $state.drawingsVisible)
            }

            SettingsSection(title: "Stickers and pictures") {
                SettingsRow(title: "Paste a picture", subtitle: hasNoPicture ? "Copy a picture or a GIF first." : nil) {
                    ScreenLookTactileButton(title: "Paste", symbol: "doc.on.clipboard", shortcut: "⌘V") { hasNoPicture = !state.stickCopied() }
                }
                ScreenOpener.open("screen:xdive/gifs-and-stickers") {
                    StickerGifMemePickerView(serviceBaseURL: state.serviceHTTPOrigin, onSelectSticker: { state.stick($0) }, onSelectRemoteMedia: { state.stick($0) })
                }
                .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
                .padding(.bottom, ScreenLookMetrics.rowVerticalPadding)
            }
        }
        .refreshesWhenSeen {
            while !Task.isCancelled {
                await things.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The Draw button is right below it.
    private var nothing: some View {
        Text("Nothing here yet. Draw something, or ask an AI to.")
            .font(.system(size: 13.5, weight: .semibold))
            .foregroundStyle(P.ink)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 24)
    }
}

/// One person or AI: their face, how much of theirs is there, and what you can do with it.
private struct SomebodysThings: View {
    let one: WhoseThings.Somebody
    let things: WhoseThings
    let isAlone: Bool

    var body: some View {
        MacSettingsRow(
            title: one.name, subtitle: (one.isShown ? [one.what] : ["Hidden", one.what]).filter { !$0.isEmpty }.joined(separator: " · "),
            leading: AnyView(ActorIdentityStack(actorId: one.face, size: 26, provider: one.actor?.provider, showsLogos: one.actor != nil))
        ) {
            HStack(spacing: ScreenLookControlMetrics.gap) {
                if !isAlone || !things.showsEverybodys {
                    ScreenLookTactileButton(title: things.showsEverybodys ? (one.isYou ? "Show only my drawings and stickers" : "Show only \(one.name)’s drawings and stickers") : "Show everyone’s drawings and stickers", variant: .subtle, isActive: !things.showsEverybodys && one.isShown) {
                        things.toggleOnly(one)
                    }
                }
                ScreenLookTactileButton(symbol: one.isShown ? "eye" : "eye.slash", variant: .subtle, isActive: !one.isShown,
                                        tooltip: one.isShown ? "Hide \(whose) drawings and stickers" : "Show \(whose) drawings and stickers") { things.toggle(one) }
                ScreenLookTactileButton(symbol: "eraser", variant: .subtle, tooltip: "Take \(whose) drawings and stickers off the screen") { things.takeOff(one) }
                    .disabled(one.what.isEmpty)
            }
        }
    }

    private var whose: String { one.isYou ? "your" : one.whose }
}
