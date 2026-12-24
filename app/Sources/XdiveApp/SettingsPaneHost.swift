import AppKit
import SwiftUI
import XdiveClient

/// Shows the open Settings pane. A pane is built once. After that it stays ready, so going back to it is instant and
/// finds it as it was left. The first time, the clicked row lights up before the pane is built, so a click is answered at
/// once on a busy Mac too.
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
    /// The pane that was asked for, and the one that is there. They differ while a pane is being built.
    private var wanted: SettingsView.Pane?
    private var open: SettingsView.Pane?
    /// Panes that were out of the window when the Screen Look changed.
    private var inTheOldLook: Set<SettingsView.Pane> = []

    override func loadView() {
        view = NSView()
        NotificationCenter.default.addObserver(
            self, selector: #selector(lookChanged), name: Theme.lookDidChangeNotification, object: nil
        )
    }

    func show(_ pane: SettingsView.Pane, build: @escaping () -> NSViewController) {
        guard pane != wanted else { return }
        let isFirst = wanted == nil
        wanted = pane
        if isFirst || built[pane] != nil { return put(pane, build) }
        DispatchQueue.main.async { [weak self] in
            guard let self, wanted == pane else { return }
            view.window?.displayIfNeeded()
            CATransaction.flush()
            put(pane, build)
        }
    }

    private func put(_ pane: SettingsView.Pane, _ build: () -> NSViewController) {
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
