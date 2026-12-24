import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

/// Settings > On your screen: who put what there, and what you put there yourself.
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
            SettingsSection(title: "Here now") {
                ForEach(things.people) { SomebodysThings(one: $0, things: things, isAlone: things.people.count == 1) }
                if !things.showsEverybodys {
                    SettingsRow(title: "Everybody else's things are hidden") {
                        ScreenLookTactileButton(title: "Show them") { things.showEverybodys() }
                    }
                } else if things.people.isEmpty {
                    nothing
                }
            }

            SettingsSection(title: "Drawing") {
                SettingsRow(title: "Draw on the screen", subtitle: "A pen, arrows, shapes and words, on top of every app.") {
                    ScreenLookTactileButton(title: "Draw", symbol: "scribble.variable", shortcut: "⌘⇧D") { state.openDrawingAndLayersToolbar() }
                }
                SettingsToggleRow(title: "Let xdive draw on my screen", help: SettingsHelpCatalog.drawingOn, isOn: $state.drawingOn)
                SettingsToggleRow(title: "Let the model see its drawings", help: SettingsHelpCatalog.modelSeesDrawings, isOn: $state.drawingsVisible)
            }

            SettingsSection(title: "Stickers and pictures") {
                SettingsRow(title: "Paste a picture", subtitle: hasNoPicture ? "Copy a picture or a GIF first." : "Anything you copied, as a sticker.") {
                    ScreenLookTactileButton(title: "Paste", symbol: "doc.on.clipboard", shortcut: "⌘V") { hasNoPicture = !state.stickCopied() }
                }
                ScreenOpener.open("screen:xdive/gifs-and-stickers") {
                    StickerGifMemePickerView(daemonBaseURL: state.daemonHTTPOrigin, onSelectSticker: { state.stick($0) }, onSelectRemoteMedia: { state.stick($0) })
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

    private var nothing: some View {
        VStack(spacing: 12) {
            Text("Nothing here yet. Draw something, or ask an AI to.")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(P.ink)
                .multilineTextAlignment(.center)
            ScreenLookTactileButton(title: "Draw", symbol: "scribble.variable") { state.openDrawingAndLayersToolbar() }
        }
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
                    ScreenLookTactileButton(title: one.isYou ? "Only yours" : "Only \(one.name)'s", variant: .subtle, isActive: !things.showsEverybodys && one.isShown) {
                        things.toggleOnly(one)
                    }
                }
                ScreenLookTactileButton(symbol: one.isShown ? "eye" : "eye.slash", variant: .subtle, isActive: !one.isShown,
                                        tooltip: one.isShown ? "Hide \(whose) things" : "Show \(whose) things") { things.toggle(one) }
                ScreenLookTactileButton(symbol: "eraser", variant: .subtle, tooltip: "Take \(whose) things off the screen") { things.takeOff(one) }
                    .disabled(one.what.isEmpty)
            }
        }
    }

    private var whose: String { one.isYou ? "your" : one.whose }
}
