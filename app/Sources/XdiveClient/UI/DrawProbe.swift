#if DEBUG
import SwiftUI

/// Counts for a test what one view draws: how often its rows are built and its faces are drawn, and where each row is.
/// The test hands it to the view it looks at, so nothing that other tests draw meanwhile is in it. A release build has none of it.
public final class DrawProbe: @unchecked Sendable {
    /// The row each build was for.
    public var built: [String] = []
    public var faces = 0
    public var faceSeconds = 0.0
    /// Where a row is on the screen, by its id. Nil once the row is gone.
    public var places: [String: @MainActor () -> CGRect?] = [:]

    public init() {}
}

private struct DrawProbeKey: EnvironmentKey { static let defaultValue: DrawProbe? = nil }

public extension EnvironmentValues {
    var drawProbe: DrawProbe? {
        get { self[DrawProbeKey.self] }
        set { self[DrawProbeKey.self] = newValue }
    }
}
#endif
