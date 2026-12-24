import AppKit
import XdiveCore

/// The apps a person can choose from: those running with a Dock icon, by the names macOS gives them, without xdive.
enum RunningApps {
    /// macOS looks up every name in another program, which can take a third of a second on a busy Mac. So this never runs
    /// on the main thread, nor while a page is being built.
    static func names() async -> [String] {
        await Task.detached {
            let apps = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
            return AppNotes.choices(running: apps.map(\.localizedName), own: NSRunningApplication.current.localizedName)
        }.value
    }
}

extension [String] {
    /// What somebody chose stays in the list, also while that app isn't running.
    func keeping(_ chosen: String) -> [String] {
        chosen.isEmpty || contains(chosen) ? self : [chosen] + self
    }
}
