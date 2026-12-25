import AppKit
import XdiveCore

/// Reads the target app's element table (`ax.elements`) with the same walk
/// `ax.query` uses (`AXSearch`), and re-reads one element before acting.
///
/// Privacy: only the app the capture is bound to (pid plus start time) is
/// read, never another app; password fields and what is under them are never
/// listed; elements whose top-left is not on the frame are skipped.
public enum ElementReader {
    /// Roles the model acts on directly (listed first).
    static let actionable: Set<String> = AXNode.textRoles.union(AXNode.pressRoles).union(["AXCell", "AXRow"])

    /// Gone, or not on screen: nil. The same reading the walk makes, so a thing listed from the walk and read alone are equal.
    public static func snapshot(_ n: AXNode) -> ElementSnapshot? {
        n.facts().flatMap { ElementSnapshot(facts: $0) }
    }

    /// The numbered table for one frame: actionable and enabled first, at most `limit`.
    public static func table(of app: NSRunningApplication?, mapping: Mapping?, limit: Int = ElementOrdering.defaultLimit)
        -> (entries: [ElementEntry<AXNode>], truncated: Bool)
    {
        let found = AXSearch.collect(of: app, mapping: mapping, limit: limit * 3, maxNodes: 4000)
        let entries: [ElementEntry<AXNode>] = found.elements.map { item in
            ElementEntry(info: item.info, actionable: actionable.contains(item.info.role), snapshot: item.snapshot, ref: item.node)
        }
        let (numbered, cut) = ElementOrdering.numbered(entries, limit: limit)
        return (numbered, cut || found.truncated)
    }
}
