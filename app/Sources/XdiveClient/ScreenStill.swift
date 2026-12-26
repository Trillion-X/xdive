import AppKit
import XdiveCore

/// What a whole screen shows right now, for a moment in which it stands still or breaks. It goes to the page that plays the moment
/// and nowhere else, and never into a file.
public enum ScreenStill {
    /// As a JPEG, without anything of xDive's and with passwords black. Nil when it may not be taken, or when it can't be known
    /// whether a password shows.
    public static func of(_ display: CGDirectDisplayID) async -> Data? {
        guard let screen = Displays.all().first(where: { $0.id == display }) else { return nil }
        let all = CGRect(x: screen.x, y: screen.y, width: screen.widthPt, height: screen.heightPt)
        let front = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier }
        guard let picture = await HandSight.picture(around: all, of: front, finest: 3456) else { return nil }
        return NSBitmapImageRep(cgImage: picture.image).representation(using: .jpeg, properties: [.compressionFactor: 0.9])
    }
}
