import Foundation

/// The first minute with xdive, after its film: one thing at a time. What it asks depends only on what is true here right now, so
/// nothing is asked twice. A beat is over when it really happened, or when the person says "later", and never comes back. The words
/// are rows of `first-minute.json`.
public struct FirstMinute: Equatable, Sendable {
    public enum Beat: String, CaseIterable, Sendable {
        /// The AI apps it found here: shall they come?
        case hello
        /// Nobody is at work here, so one of them is started and comes by itself. One that cannot be started is called with a line to paste.
        case call
        /// Somebody is at work: click their cursor and write.
        case hi
        /// Accessibility: its keys work in every app, and it can click and type.
        case hands
        /// What is sent and to whom, then Screen Recording.
        case eyes
        /// The microphone.
        case ears
        /// How your AI sounds.
        case voice
        /// What your AIs call you.
        case you
        /// Everything is there: the lights go up, and it is your desktop again.
        case ready
        /// Circle something and ask about it.
        case circle
        /// Step back to where everybody is.
        case room
        case bye
    }

    /// What is true here right now.
    public struct Facts: Equatable, Sendable {
        public var somebodyIsHere: Bool
        /// The person agreed to everybody who would get something of theirs.
        public var agreed: Bool
        public var hands: Bool, eyes: Bool, ears: Bool
        /// Voices can be heard on this computer.
        public var hasVoices: Bool
        /// They have just let it hear them, and try that.
        public var isTrying = false
        /// They want to be shown round.
        public var wantsRound = false

        public init(somebodyIsHere: Bool = false, agreed: Bool = false, hands: Bool = false, eyes: Bool = false, ears: Bool = false, hasVoices: Bool = false) {
            (self.somebodyIsHere, self.agreed, self.hands, self.eyes, self.ears, self.hasVoices) = (somebodyIsHere, agreed, hands, eyes, ears, hasVoices)
        }

        func ask(for beat: Beat) -> Bool {
            switch beat {
            case .hello, .you, .ready, .bye: true
            case .call: !somebodyIsHere
            case .hi: somebodyIsHere
            case .hands: !hands
            case .eyes: !agreed || !eyes
            case .ears: !ears || isTrying
            case .voice: hasVoices
            // Its keys work in every app only with hands, and without eyes there is nothing to ask about and nobody to see.
            case .circle: wantsRound && hands && eyes && agreed
            case .room: wantsRound && hands && eyes
            }
        }
    }

    /// Nil: it is over.
    public private(set) var beat: Beat?

    /// `saved`: the beat it stopped at, when xdive was closed in between. macOS closes it for Screen Recording.
    public init(saved: String? = nil, _ facts: Facts) {
        beat = saved.flatMap(Beat.init) ?? .hello
        look(facts)
    }

    /// Something may have changed here. What isn't needed any more is over.
    public mutating func look(_ facts: Facts) {
        if let beat, !facts.ask(for: beat) { self.beat = Self.after(beat, facts) }
    }

    /// It happened, or it waits for later. Too late says nothing.
    public mutating func goOn(from done: Beat, _ facts: Facts) {
        if beat == done { beat = Self.after(done, facts) }
    }

    private static func after(_ beat: Beat, _ facts: Facts) -> Beat? {
        Beat.allCases.drop { $0 != beat }.dropFirst().first(where: facts.ask)
    }
}
