import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Brings one of your AIs in: a line to paste into a chat with it. In Settings, and in xdive's own small window while no AI is here.
struct BringInRow: View {
    let state: AppState, title: String
    /// The line is on the pasteboard.
    @ViewState private var hasCopied = false

    var body: some View {
        SettingsRow(title: title, subtitle: "Paste one line into its chat, and its cursor comes here.") {
            ScreenLookTactileButton(title: hasCopied ? "Copied" : "Copy the line", variant: .secondary) {
                hasCopied = XdiveDataRegistry.callPrompt().map(state.pasteboard.write) ?? false
            }
        }
    }
}
