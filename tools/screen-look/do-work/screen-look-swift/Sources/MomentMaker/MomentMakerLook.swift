import ScreenLookMacChrome

/// Every number and word of the maker, and which picker a kind of word opens. Family `moment-maker`:
/// `read-data/mac-look/moment-maker.json`.
public struct MomentMakerLook: LookRows {
    public static var key: String { "moment-maker" }

    public struct Panel: Codable, Sendable {
        public var width: Double
        public var height: Double
        /// Under this height an open picker takes the place of what isn't needed while choosing.
        public var tight: Double
        public var padding: Double
        public var gap: Double
        public var groupGap: Double
        public var headerGap: Double
        public var cornerRadius: Double
    }

    public struct Field: Codable, Sendable {
        public var height: Double
        public var cornerRadius: Double
        public var leading: Double
        /// Between the buttons and the field's edge. Their corners follow from it.
        public var inset: Double
        public var gap: Double
        public var font: FieldFontLook
        public var ink: LookColour
        public var promptInk: LookColour
    }

    public struct Chip: Codable, Sendable {
        public var text: PartTextLook
        public var picture: Double
        public var pictureRadius: Double
        public var gap: Double
        public var mostWide: Double
    }

    /// The tile that makes what was typed.
    public struct Make: Codable, Sendable {
        public var symbol: String
        public var symbolSize: Double
        public var ink: LookColour
        public var ground: [LookColour]
        public var turnSeconds: Double
    }

    /// The small picture of a desktop. Boxes are left, top, wide and tall, each from 0 to 1.
    public struct Desktop: Codable, Sendable {
        /// Wide by tall: with room to spare, beside a picker that needs room, and the lowest it gets for a long sentence.
        public var tall: Double
        public var low: Double
        public var lowest: Double
        public var cornerRadius: Double
        public var top: LookColour
        public var bottom: LookColour
        public var bar: LookColour
        public var barTall: Double
        public var window: LookColour
        public var windowEdge: LookColour
        public var windows: [[Double]]
        public var windowRadius: Double
        public var dock: LookColour
        public var dockBox: [Double]
        public var edge: LookColour
        public var edgeWidth: Double
    }

    /// The line above the sentence: the icon, the names and the colour.
    public struct Head: Codable, Sendable {
        public var icon: Double
        public var gap: Double
        public var ring: LookColour
        public var ringWidth: Double
        public var ringGap: Double
    }

    public struct Sentence: Codable, Sendable {
        public struct Line: Codable, Sendable {
            public var tall: Double
            public var below: Double
            public var rest: LookColour
            public var hover: LookColour
            public var open: LookColour
        }

        public var size: Double
        public var weight: PartTextWeight
        public var changeWeight: PartTextWeight
        public var ink: LookColour
        public var changeInk: LookColour
        public var space: Double
        public var lineGap: Double
        /// How much room the sentence may take while a picker is open. A longer one scrolls.
        public var mostTall: Double
        public var tightTall: Double
        public var line: Line
    }

    public struct Picker: Codable, Sendable {
        public enum Shape: String, Codable, Sendable {
            case tiles, rows, slider, screen, colours, words, part
        }

        public struct Kind: Codable, Sendable, Equatable {
            public var `as`: Shape
            public var across: Int
            public var titles: Bool?
            public var search: Bool?
            /// The kinds of files a person may bring, as the system names them. Nil: none.
            public var own: [String]?
            /// Every emoji of the system stands after what the host found, as `picture:🌮`.
            public var emoji: Bool?
            /// The symbols of `symbol-colour` stand before it, as `symbol:star.fill`.
            public var symbols: Bool?
            /// It is played softly while the pointer rests on it.
            public var softly: Bool?
            public var symbol: String?
            /// The words at the ends of a slider.
            public var low: String?
            public var high: String?
        }

        public var gap: Double
        public var columnGap: Double
        public var screenWide: Double
        public var area: LookColour
        public var areaEdge: LookColour
        public var sliderText: PartTextLook
        public var kinds: [String: Kind]
        public var other: Kind

        /// The picker for a piece of the sentence: its kind's row, or what the piece itself brings.
        public func kind(of word: MomentWord) -> Kind {
            if let row = word.kind.flatMap({ kinds[$0] }) { return row }
            var kind = other
            if word.least != nil, word.most != nil { kind.as = .slider } else if !word.choices.isEmpty { kind.as = .rows }
            return kind
        }
    }

    public struct Faces: Codable, Sendable {
        public var size: Double
        public var across: Int
        public var gap: Double
        public var lineGap: Double
        public var titleGap: Double
        public var title: PartTextLook
        public var answer: PartTextLook
        public var says: PartTextLook
        public var landed: LookColour
        /// What a face does while something is on its way to it, as a word of the face rows.
        public var going: String
        /// How much of each face the next one of a room covers.
        public var overlap: Double
        /// Behind each face.
        public var under: LookColour
        public var ring: LookColour
        public var ringWidth: Double
    }

    /// Under the faces, as frames of the shape each video has. They share the faces' size and their place in the lines.
    public struct Videos: Codable, Sendable {
        public var cornerRadius: Double
        public var edge: LookColour
        /// The two colours that stand for nothing behind it, and how big each of their squares is.
        public var checks: [LookColour]
        public var checkSide: Double
        /// Over the picture while it is made, and the ring and the stop on it.
        public var veil: LookColour
        public var ink: LookColour
        public var stopSize: Double
        public var kinds: [MomentVideo]
        /// In place of those for a moment that is one video: the video itself.
        public var own: MomentVideo
    }

    public struct Wheel: Codable, Sendable {
        /// From the pointer to the middle of a tile.
        public var reach: Double
        public var tile: Double
        /// Letting go this near the wheel's middle does nothing.
        public var middle: Double
        /// How far the pointer has to go before anything is chosen. A wheel moved in from an edge opens with a tile under it.
        public var stir: Double
        public var most: Int
        public var grows: Double
        public var rim: LookColour
        public var rimWidth: Double
        public var pointedRim: LookColour
        public var shadow: ShadowLook
        public var shadowColour: LookColour
        public var name: PartTextLook
        public var nameGround: LookColour
        public var nameWide: Double
        public var motion: AnimationLook
    }

    public struct Words: Codable, Sendable {
        public var prompt, listen, go, find: String
        public var make, making, madeWrong, nothing: String
        public var love, loved, send, change, stop, stopAll: String
        public var running, escape: String
        public var changePrompt, keep, kept, tryIt, undo, redo, back: String
        public var throwAway, reset, gone, isReset, switchedOn: String
        public var emoji, symbols, then, search, own, paste, takeOut, changeWrong, typeHere: String
        public var sendTo, nobody, invite, sending: String
        public var filmSays, filmReady, filmed, filmIs, filmWrong, inFinder, save, share, notAnAI: String
    }

    public var panel: Panel
    public var field: Field
    public var chip: Chip
    public var hint: PartTextLook
    public var make: Make
    public var desktop: Desktop
    public var head: Head
    public var sentence: Sentence
    public var picker: Picker
    public var faces: Faces
    public var videos: Videos
    public var wheel: Wheel
    public var grow: AnimationLook
    public var words: Words
}
