import AppKit
import SwiftUI
import XdiveClient

/// Shows the open Settings pane. A pane is built once. After that it stays ready, so going back to it is instant and
/// finds it as it was left.
///
/// Every pane has its own hosting controller, and only the open one is in the window. The others cost no layout, no
/// drawing and no focus, a screen reader never meets them, and `restsWhileUnseen()` holds their updates until they are
/// back.
struct SettingsPaneHost<Page: View>: NSViewControllerRepresentable {
    let pane: SettingsView.Pane
    @ViewBuilder let page: (SettingsView.Pane) -> Page

    func makeNSViewController(context: Context) -> SettingsPaneController {
        SettingsPaneController()
    }

    func updateNSViewController(_ panes: SettingsPaneController, context: Context) {
        panes.show(pane) {
            let host = NSHostingController(rootView: page(pane).restsWhileUnseen())
            host.sizingOptions = [] // The window decides the size, not the pane.
            return host
        }
    }
}

final class SettingsPaneController: NSViewController {
    private var built: [SettingsView.Pane: NSViewController] = [:]
    private var open: SettingsView.Pane?
    /// Panes that were out of the window when the Screen Look changed.
    private var inTheOldLook: Set<SettingsView.Pane> = []

    override func loadView() {
        view = NSView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(lookChanged), name: Theme.lookDidChangeNotification, object: nil
        )
    }

    func show(_ pane: SettingsView.Pane, build: () -> NSViewController) {
        guard pane != open else { return }
        let next = built[pane] ?? build()
        if built.updateValue(next, forKey: pane) == nil { addChild(next) }
        next.view.frame = view.bounds
        next.view.autoresizingMask = [.width, .height]
        view.addSubview(next.view)
        open.flatMap { built[$0] }?.view.removeFromSuperview()
        open = pane
        if inTheOldLook.remove(pane) != nil { Theme.redrawInCurrentLook(next.view) }
    }

    @objc private func lookChanged() {
        inTheOldLook = Set(built.keys).subtracting([open].compactMap { $0 })
    }
}
