import Foundation

/// `cursor.change`: an AI changes how cursors look, because the person asked it to. What is left out stays as it is.
public struct CursorChange: Codable, Equatable, Sendable {
    public var cmd_id: String
    /// The AI that asks.
    public var by: String
    /// Whose: names, programs, "everyone". Without it, its own. `but`: they stay as they are.
    public var who: [String]?
    public var but: [String]?
    public var show: String?
    public var size: Double?
    public var parts: [String]?
    /// Whether what they put on the screen shows.
    public var things: Bool?
    /// Where they stand from now on: x and y in the picture.
    public var at: [Double]?
    /// They go where they work again.
    public var back: Bool?
    /// Which motion they make when: `{"finished": "jump"}`.
    public var moves: [String: String]?
    /// A motion they make now, once.
    public var play: String?
}

/// What was changed, or why nothing was, in words for the AI. It goes in the `observed` of a command result.
public struct CursorChanged: Codable, Equatable, Sendable {
    public var says: String
    public init(says: String) { self.says = says }
}
