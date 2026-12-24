import CoreGraphics

/// What the list's tests count in a debug build: how often rows are built and faces are drawn, and where each row is.
/// A release build has none of it.
public enum DrawProbe {
    #if DEBUG
    /// The row each build was for.
    public nonisolated(unsafe) static var built: [String] = []
    public nonisolated(unsafe) static var faces = 0
    public nonisolated(unsafe) static var faceSeconds = 0.0
    /// Where a row is on the screen, by its id. Nil once the row is gone.
    public nonisolated(unsafe) static var places: [String: @MainActor () -> CGRect?] = [:]
    #endif
}
