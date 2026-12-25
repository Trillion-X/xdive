import AppKit
import XdiveClient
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

    /// The icon of the app with this name, also while it isn't running. The system's empty one when there is no such app.
    static func icon(of name: String) -> NSImage {
        let paths = ["/Applications", "/System/Applications", "/System/Applications/Utilities"].map { "\($0)/\(name).app" }
        if let path = paths.first(where: FileManager.default.fileExists) { return AppIcons.icon(ofAppAt: path) }
        return NSWorkspace.shared.runningApplications.first { $0.localizedName == name }?.icon ?? NSWorkspace.shared.icon(for: .application)
    }
}

extension [String] {
    /// What somebody chose stays in the list, also while that app isn't running.
    func keeping(_ chosen: String) -> [String] {
        chosen.isEmpty || contains(chosen) ? self : [chosen] + self
    }
}
