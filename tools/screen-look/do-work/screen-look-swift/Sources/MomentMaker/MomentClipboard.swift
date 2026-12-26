import AppKit

/// The picture a person has copied. `holds` only asks which kinds are there, so the system has no reason to warn them.
/// `read` runs on their own click.
struct MomentClipboard {
    var holds: () -> Bool
    var read: () -> MomentKeep?

    static let system = MomentClipboard(
        holds: { NSPasteboard.general.availableType(from: [.png, .tiff]) != nil },
        read: {
            let board = NSPasteboard.general
            // A file copied in the Finder brings its icon as a picture too, and it is the file that was meant.
            if let file = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first { return .file(file) }
            return (board.data(forType: .png) ?? board.data(forType: .tiff)).map { .picture($0) }
        }
    )

    static let empty = MomentClipboard(holds: { false }, read: { nil })
}
