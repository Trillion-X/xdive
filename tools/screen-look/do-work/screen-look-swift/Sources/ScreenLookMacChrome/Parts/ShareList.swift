import AppKit
import Combine

/// The Mac's own share list, opened from a view. There is one at a time, and it closes with the window it came from.
@MainActor
public final class ShareList: NSObject, @preconcurrency NSSharingServicePickerDelegate {
    /// Whether one is open, now and from now on. A menu that closes when somebody clicks elsewhere stays while it is: a
    /// click in the list counts as elsewhere.
    public static let isOpen = CurrentValueSubject<Bool, Never>(false)
    /// Kept after it ended too: a pick can come when the window it opened from is gone already.
    private static var newest: ShareList?

    private let picker: NSSharingServicePicker
    private let inFinder: String?
    private var picked: ((NSSharingService) -> Void)?
    private var watching: AnyCancellable?
    private var isUp = true

    init(_ items: [Any], inFinder: String? = nil, picked: ((NSSharingService) -> Void)? = nil) {
        picker = NSSharingServicePicker(items: items)
        self.inFinder = inFinder
        self.picked = picked
        super.init()
        picker.delegate = self
    }

    /// `items`: files, links or words. `inFinder`: the name of a first line that shows the files in the Finder. `picked`:
    /// somebody picked a way, said once, and never when the list is only closed.
    /// Gives the list, so that it can be closed when what it would send is no longer true. Nil: nobody can see the view, so
    /// nothing opened.
    @discardableResult
    public static func open(_ items: [Any], from view: NSView, inFinder: String? = nil, picked: ((NSSharingService) -> Void)? = nil) -> ShareList? {
        guard let window = view.window, window.isVisible else { return nil }
        newest?.close()
        let list = ShareList(items, inFinder: inFinder, picked: picked)
        newest = list
        isOpen.send(true)
        // macOS says nothing when the window under an open list goes away, and the list would stand there for good.
        list.watching = window.publisher(for: \.isVisible).filter { !$0 }.sink { [weak list] _ in MainActor.assumeIsolated { list?.shut() } }
        list.picker.show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        return list
    }

    /// Closes this one, and no other that opened since. A pick that is still on its way doesn't count any more.
    public func close() {
        picked = nil
        shut()
    }

    func shut() {
        guard isUp else { return }
        picker.close()
        ended()
    }

    private func ended() {
        guard isUp else { return }
        isUp = false
        watching = nil
        if Self.newest === self { Self.isOpen.send(false) }
    }

    public func sharingServicePicker(_ picker: NSSharingServicePicker, sharingServicesForItems items: [Any], proposedSharingServices proposed: [NSSharingService]) -> [NSSharingService] {
        let files = items.compactMap { $0 as? URL }.filter(\.isFileURL)
        guard let inFinder, !files.isEmpty else { return proposed }
        let finder = NSWorkspace.shared.icon(forFile: "/System/Library/CoreServices/Finder.app")
        return [NSSharingService(title: inFinder, image: finder, alternateImage: nil) { NSWorkspace.shared.activateFileViewerSelecting(files) }] + proposed
    }

    /// `service` is nil when it closed without a pick.
    public func sharingServicePicker(_ picker: NSSharingServicePicker, didChoose service: NSSharingService?) {
        ended()
        let say = picked
        picked = nil
        if let service { say?(service) }
    }
}
