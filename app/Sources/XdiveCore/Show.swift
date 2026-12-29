import CoreGraphics
import Foundation

/// A film that plays on the person's own desktop, as rows: who is in it, where they go, what they say and draw, the light, the
/// three living cursors and the hall. Nothing here looks at a clock or a screen: one moment on one stage is always the same picture.
/// Lengths are units (`ShowStage.unit`). Times are seconds from the start.
public struct Show: Codable, Sendable, Equatable {
    /// Somebody in the film: an AI by its product's logo, or a friend by their picture.
    public struct Player: Codable, Sendable, Equatable {
        public var name: String
        public var logo: String?
        public var picture: String?
        public var colour: String
        /// What a friend has on their desktop, painted for the film.
        public var desk: String?
    }

    /// A place. Without `of`, `x` and `y` are shares of the stage. With it they are units from there: "middle", "pointer" (the
    /// person's own), "window" (their front one), "page" or a player. `turn` and `far` put it on a ring around that, 0 degrees being
    /// right; `flat` presses the ring together from above.
    public struct Spot: Codable, Sendable, Equatable {
        public var of: String?
        public var x, y, turn, far, flat: Double?

        public init(of: String? = nil, x: Double? = nil, y: Double? = nil, turn: Double? = nil, far: Double? = nil, flat: Double? = nil) {
            (self.of, self.x, self.y, self.turn, self.far, self.flat) = (of, x, y, turn, far, flat)
        }
    }

    /// A flight. `by`: how far it swings out to the side after a third and after two thirds of the way, as shares of the way.
    /// "you" flies nowhere: the person's own pointer is theirs. It only draws.
    public struct Move: Codable, Sendable, Equatable {
        /// The way is drawn in the colour of whoever flies it. It is gone at `until`; with `into` it runs together there first.
        public struct Ink: Codable, Sendable, Equatable {
            public var until: Double
            public var into: Spot?
            /// How many times as wide as usual.
            public var wide: Double?
        }
        public var who: String
        public var at, takes: Double
        public var from: Spot?
        public var to: Spot
        public var by: [Double]?
        public var ease: ShowEase?
        public var goes: Bool?
        /// Its arrow points at what the place is measured from.
        public var points: Bool?
        /// It goes round that, from one `turn` to the next, instead of straight.
        public var round: Bool?
        public var ink: Ink?
    }

    /// Something a cursor does on the spot: a row of `motions.json`. `ring`: a click's ring goes out from its tip.
    public struct Act: Codable, Sendable, Equatable {
        public var who: String
        public var at: Double
        public var does: String?
        public var much: Double?
        public var ring: Bool?
    }

    /// The card is open. `says`: the words in it, which its voice says; `speaks`: how long the voice is heard.
    public struct Card: Codable, Sendable, Equatable {
        public var who: String
        public var at, until: Double
        public var says: String?
        public var speaks: Double?
    }

    /// One line of the film, in the lower part of the stage.
    public struct Words: Codable, Sendable, Equatable {
        public var at, until: Double
        public var say: String
        public var y: Double
        public var size: Double
        /// It is the product's own name: lowercase, in the brand's type.
        public var brand: Bool?
    }

    /// Where they click, when they haven't after a while: words in the middle of the ring everybody drew around them, and circles that go
    /// out from there. `after`: seconds of waiting. `every`: how often a circle begins, and `far`: how far it goes. `up`: the words stand so
    /// far above the middle, where their own pointer and its card leave room.
    public struct Cue: Codable, Sendable, Equatable {
        public var after, size, up, every, far: Double
        public var say: String

        /// How much of it is there after so long a wait. Nobody waits: nothing.
        public func shown(waited: Double?) -> Double { waited.map { min(max(($0 - after) / 0.4, 0), 1) } ?? 0 }

        /// The circles on their way, each by how far it has come, 0 to 1.
        public func circles(waited: Double) -> [Double] {
            let since = (waited - after) / every
            return since < 0 ? [] : [since, since - 0.5].filter { $0 >= 0 }.map { $0.truncatingRemainder(dividingBy: 1) }
        }
    }

    /// The page everybody works on, and when each part of it is there.
    public struct Page: Codable, Sendable, Equatable {
        public struct Part: Codable, Sendable, Equatable {
            public var at, takes: Double
            public var part: String
        }
        public var at, until: Double
        public var on: Spot
        public var size: [Double]
        public var parts: [Part]
    }

    /// The house lights and the lamp. What a cue leaves out stays as it was.
    public struct Light: Codable, Sendable, Equatable {
        public var at, takes: Double
        public var ease: ShowEase?
        /// How dark the desktop is, how much of that the light takes away again, and how soft the desktop is, all 0 to 1.
        public var dark, lifts, soft: Double?
        /// The beam in the air, the pool it makes, and how wide that is.
        public var beam, pool, wide: Double?
        public var on: Spot?
        /// Where the lamp hangs.
        public var lamp: Spot?
    }

    /// The three living xDive cursors: they circle in dynamically, click each other to initiate each next step, and then perch at the
    /// top of the light beam pointing alive with personality toward what is on stage.
    public struct Trio: Codable, Sendable, Equatable {
        public struct CursorSpec: Codable, Sendable, Equatable {
            public var id: String
            public var colour: String
            public var hi: String
            public var deep: String
            /// Base phase angle on the circle, in degrees.
            public var angle: Double
            /// Depth bias when resting in the top light beam (higher sits in front).
            public var lead: Double?
        }
        public struct Pose: Codable, Sendable, Equatable {
            public var at, takes: Double
            public var ease: ShowEase?
            public var on: Spot
            /// How many units one world unit is. Large: hero triad; small: top light-beam chandelier.
            public var size: Double
        }
        /// A rhythmic circling & mutual click moment that initiates the next step.
        /// `who == "all"`: all three converge and click each other simultaneously.
        /// Otherwise `who` swirls and clicks `target`.
        public struct ClickCue: Codable, Sendable, Equatable {
            public var at, takes: Double
            public var who: String
            public var target: String?
        }
        public var at, takes: Double
        public var cursors: [CursorSpec]
        public var poses: [Pose]
        public var clicks: [ClickCue]
        /// Gentle hero orbital rotation in degrees per second.
        public var orbitSpeed: Double
        public var until: Double
    }

    /// A ring of light that runs over the desktop.
    public struct Ring: Codable, Sendable, Equatable {
        public var at, takes: Double
        public var from: Spot
        public var far, strong: Double
    }

    /// The hall: the desktop steps back, friends' screens stand beside it, and the AIs stand before it.
    public struct Hall: Codable, Sendable, Equatable {
        public struct Screen: Codable, Sendable, Equatable {
            public var who: String
            /// When its light goes on.
            public var at: Double
            /// Its middle, and how wide it is, in widths of the person's own screen.
            public var x, y, z, wide, yaw: Double
        }
        /// Who has no screen of their own there, where they stand, and how many times as big as on the stage they are.
        public struct Face: Codable, Sendable, Equatable {
            public var who: String
            public var at, x, y, z, size: Double
        }
        public var at, back, home, until: Double
        /// Where the camera goes, in widths of the person's own screen: right, up and away from it. And what it looks at: right and up.
        public var camera, looks: [Double]
        /// How much further it drifts while everybody stands there.
        public var drifts: Double
        public var screens: [Screen]
        public var faces: [Face]
    }

    /// When the picture waits for the person. What comes after that comes after their click, up to `ends`.
    public var holds, ends: Double
    /// The film for somebody who wants less motion: from when on which of its moments stands there.
    public var stills: [[Double]]
    /// How many times as big as on the screen everybody's cursor is.
    public var size: Double
    public var cast: [String: Player]
    public var moves: [Move]
    public var acts: [Act]
    public var cards: [Card]
    public var words: [Words]
    public var page: Page
    public var lights: [Light]
    public var trio: Trio
    public var rings: [Ring]
    public var hall: Hall
    /// The one button, and what it says.
    public var button: Words
    public var cue: Cue
}

/// How a thing gets from one place to another: a share of the time in, a share of the way out.
public enum ShowEase: String, Codable, Sendable {
    case linear, glide, out, into, back, kiss, swing

    public func callAsFunction(_ at: Double) -> Double {
        let t = min(max(at, 0), 1)
        switch self {
        case .linear: return t
        case .glide: return Self.curve(0.65, 0, 0.35, 1, t)
        case .out: return Self.curve(0.22, 1, 0.36, 1, t)
        case .into: return Self.curve(0.55, 0, 0.85, 0.25, t)
        case .swing: return Self.curve(0.45, 0.05, 0.2, 1, t)
        case .back: return 1 + 2.4 * pow(t - 1, 3) + 1.4 * pow(t - 1, 2)
        // Comes near, holds its breath, and closes the last bit at once.
        case .kiss: return t < 0.915 ? 0.965 * Self.curve(0.3, 0.1, 0.25, 1, t / 0.915) : 0.965 + 0.035 * pow((t - 0.915) / 0.085, 3)
        }
    }

    /// A CSS `cubic-bezier`.
    static func curve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double) -> Double {
        func bezier(_ a: Double, _ b: Double, _ t: Double) -> Double { ((1 - 3 * b + 3 * a) * t + (3 * b - 6 * a)) * t * t + 3 * a * t }
        var low = 0.0, high = 1.0, t = x
        for _ in 0..<24 {
            let found = bezier(x1, x2, t)
            if abs(found - x) < 1e-6 { break }
            if found < x { low = t } else { high = t }
            t = (low + high) / 2
        }
        return bezier(y1, y2, t)
    }
}

/// What the film stands on: the person's screen, their pointer, and their windows from front to back.
public struct ShowStage: Equatable, Sendable {
    public var size: CGSize
    public var pointer: CGPoint
    public var windows: [CGRect]

    public init(size: CGSize, pointer: CGPoint, windows: [CGRect] = []) {
        (self.size, self.pointer, self.windows) = (size, pointer, windows)
    }

    /// The length everything is measured in: a thousandth of the height, and on a tall screen less, so that everybody has room beside
    /// the page.
    public var unit: CGFloat { Self.unit(of: size) }
    public static func unit(of size: CGSize) -> CGFloat { min(size.height / 1000, size.width / 1400) }
    public var middle: CGPoint { CGPoint(x: size.width / 2, y: size.height / 2) }
    /// The nearest place to their pointer that has room for everybody around it.
    public var gather: CGPoint {
        let room = 330 * unit
        return CGPoint(x: min(max(pointer.x, room), size.width - room), y: min(max(pointer.y, room), size.height - room))
    }
    /// Their pointer is in the lower half, where the last words would stand.
    public var isLow: Bool { gather.y > size.height * 0.52 }
}

// MARK: - One moment

public extension Show {
    /// A cursor at one moment.
    struct Seen: Equatable, Sendable {
        public var who: String
        public var tip: CGPoint
        /// Points a second, so that it leans into its way.
        public var speed: CGVector
        /// How far its arrow is turned from how an arrow stands, in degrees.
        public var turn: Double
        /// How many times as big as its player is.
        public var scale = 1.0
        /// 0 to 1: not there yet, there, going.
        public var here: Double
        /// How far its card is open.
        public var open: Double
        public var says: String?
        /// The voice is heard: how far through its words, 0 to 1.
        public var speaks: Double?
        public var act: Act?
        /// Seconds since that began.
        public var since: Double
        /// Seconds since the last ring, if it rings.
        public var ring: Double?
    }

    struct LightNow: Equatable, Sendable {
        public var dark = 0.0, lifts = 1.0, soft = 0.0, beam = 0.0, pool = 0.0, wide = 120.0
        public var on = CGPoint.zero, lamp = CGPoint.zero
        public init() {}
    }

    /// One smooth spotlight over the desktop during the film:
    /// - When `frame` is non-nil (desktop-subject beats: "This is you." pointer and friends drawing on your desktop), `LightOn` opens a
    ///   shape-matched soft-edged spotlight directly to the sharp real desktop while dimming and blurring everything outside it.
    /// - When `frame` is nil (floating stage beats: hero trio, AIs entering/talking, `Friday dinner` card), `LightOn` softly blurs the
    ///   background desktop without punching a harsh bright window hole behind floating stage cards, while `ShowLight.metal`'s volumetric
    ///   follow-spot leads the gaze smoothly from subject to subject.
    struct SpotlightNow: Equatable, Sendable {
        public var frame: CGRect?
        public var corner: Double
        /// 0..1 smooth whole-screen `LightOn` blur strength (independent of desktop cutout open/close).
        public var blur: Double
        /// 0..1 smooth desktop-cutout shade strength when `frame` is non-nil (independent of `blur`).
        public var shade: Double
        /// 0..1 how much the static center daylight shaft yields so this spotlight stays the one light.
        public var yieldsDaylight: Double

        public init(frame: CGRect?, corner: Double = 0, blur: Double, shade: Double = 0, yieldsDaylight: Double = 1) {
            (self.frame, self.corner, self.blur, self.shade, self.yieldsDaylight) = (frame, corner, blur, shade, yieldsDaylight)
        }
    }

    /// How the three cursors move, from `how-they-move.json`, shared with the site: how they rest, fly, blink, and turn in the ring.
    struct LivingMotion: Codable, Sendable, Equatable {
        public struct Rest: Codable, Sendable, Equatable {
            public struct FloatMotion: Codable, Sendable, Equatable { public var far, every: Double }
            /// Where a tip points when nothing happens, in degrees clockwise from straight up.
            public var turn: Double
            /// So far they lean toward whatever they look at, in degrees.
            public var tilt: Double
            /// Gentle idle sway, in degrees.
            public var sway: Double
            public var float: FloatMotion
        }
        public struct Fly: Codable, Sendable, Equatable {
            public struct Lean: Codable, Sendable, Equatable {
                /// Maximum lean into flight, in degrees.
                public var most: Double
                /// Speed in own lengths per second for full lean.
                public var at: Double
            }
            public var lean: Lean
            /// Rubber lag of the feet behind the tip.
            public var bend: Double
            /// Elongation along the way they go.
            public var stretch: Double
        }
        public struct Eyes: Codable, Sendable, Equatable {
            public struct Blink: Codable, Sendable, Equatable {
                public var every: [Double]
                public var close, shut, open: Double
            }
            public var blink: Blink
            public var quick: Double
        }
        public struct Ring: Codable, Sendable, Equatable {
            public struct Sway: Codable, Sendable, Equatable { public var far, every: Double }
            /// Distance they stop before the edge of what lies in the middle, in shares of one cursor.
            public var gap: Double
            /// So far their tips tilt to the middle, in degrees. Faces stay upright.
            public var lean: Double
            public var turn: Double
            public var sway: Sway
        }
        public struct Click: Codable, Sendable, Equatable {
            public var apart, far, there, again: Double
        }

        public var rest: Rest
        public var fly: Fly
        public var eyes: Eyes
        public var ring: Ring
        public var click: Click

        public static let fallback = LivingMotion(
            rest: .init(turn: -36, tilt: 5, sway: 3, float: .init(far: 0.03, every: 2.7)),
            fly: .init(lean: .init(most: 15, at: 8), bend: 0.14, stretch: 0.07),
            eyes: .init(blink: .init(every: [1.6, 5], close: 0.07, shut: 0.05, open: 0.12), quick: 22),
            ring: .init(gap: 0.2, lean: 14, turn: 24, sway: .init(far: 0.03, every: 2.4)),
            click: .init(apart: 0.13, far: 0.27, there: 0.07, again: 2.6)
        )

        /// The first of `urls` that can be read, or `.fallback`.
        public static func load(from urls: [URL] = []) -> LivingMotion {
            for url in urls {
                if let data = try? Data(contentsOf: url), let decoded = try? JSONDecoder().decode(LivingMotion.self, from: data) { return decoded }
            }
            return .fallback
        }
    }

    /// Which face a cursor makes: open, shut for a blink, wide when it clicks, laughing at the person's press.
    enum TrioCursorFace: String, Equatable, Sendable, Codable {
        case open, shut, wide, laugh
    }

    /// One of the three cursors (orange, pink and blue) at one moment.
    struct TrioCursorNow: Equatable, Sendable, Identifiable {
        public var id: String
        public var colour, hi, deep: String
        /// Where its tip is, in stage points.
        public var tip: CGPoint
        /// Points a second, so that a picture of one moment still leans into its way.
        public var speed = CGVector.zero
        /// Where the scene would have it point, in screen degrees (0 right, 90 down). Its face only leans that way.
        public var aimDeg: Double
        /// From its tip to between its feet, in stage points.
        public var tall: CGFloat
        /// Retained for light and ring sizing.
        public var scale: Double
        public var face: TrioCursorFace = .open
        /// What it looks at, if it is told to look at something: whoever is about to click.
        public var lookAt: CGPoint?
        /// Its own clock, for its sway and its eyes.
        public var alive: Double = 0
        /// 0..1 impact energy right at a tip-on-tip click (drives light change & spark).
        public var clickPulse: Double = 0
        /// 0..1 expanding click ripple emitted from this cursor's tip when it clicks another cursor.
        public var ringProgress: Double?
        /// Layer order (higher draws on top).
        public var zOrder: Double = 0
    }

    /// A crisp contact flash right where cursors click each other tip on tip.
    struct TrioSparkNow: Equatable, Sendable {
        public var at: CGPoint
        public var strength: Double
        public var colour: String
    }

    /// The 4th free slot in the ring: a Mac pointer torn out of the dark with our painted sky behind it, waiting for the person's click.
    struct TrioFreeSlotNow: Equatable, Sendable {
        public var tip: CGPoint
        /// Angle in radians pointing inward toward the middle of the ring.
        public var angleRad: Double
        public var seen: Double
    }

    /// The three cursors at one moment: falling out of the torn daylight sky hole into a 4-slot ring (1 slot free for the person),
    /// clicking each other tip on tip, or perched at the torn sky hole looking into the stage.
    struct TrioNow: Equatable, Sendable {
        public var middle = CGPoint.zero
        /// Points for one world unit (`~215 * unit` in hero ring, `~46 * unit` at top sky hole).
        public var size: CGFloat = 0
        public var seen = 0.0
        /// 0 in hero ring mode, 1 when perched at the torn daylight sky hole at the top edge.
        public var lampFactor = 0.0
        /// 0..1.12 how wide the torn cloud wreath at the top edge is open (springs open at start, closes into the menu bar at the end).
        public var holeOpen = 0.0
        /// 0..1 daylight pour progress (1 = full breathing golden daylight shaft on ground).
        public var daylight = 0.0
        /// 0..1 morph from the three painted faces into the canonical faceless three-cursor mark when flying home into the menu bar.
        public var markBlend = 0.0
        /// The opening triple tip-on-tip click has landed.
        public var isWhole = false
        /// Reduce Motion is active: poised ring, clicks are a change of light.
        public var isCalm = false
        /// The 4th free slot torn out of the dark waiting for the person's pointer.
        public var freeSlot: TrioFreeSlotNow?
        public var cursors: [TrioCursorNow] = []
        public var spark: TrioSparkNow?

        public init() {}

        /// Blue (first in), pink and orange. Angles 180°, -90°, 0° occupy 3 of 4 ring slots, leaving +90° (bottom) visibly free for the
        /// person's pointer.
        public static let defaultSpecs: [Trio.CursorSpec] = [
            .init(id: "blue", colour: "#2F9FF8", hi: "#A9DBFF", deep: "#1773D6", angle: 180, lead: 0.2),
            .init(id: "pink", colour: "#F45C7E", hi: "#FFD1DC", deep: "#D93A5E", angle: -90, lead: 0.5),
            .init(id: "orange", colour: "#F59A0C", hi: "#FFE29A", deep: "#E4570A", angle: 0, lead: 1.0),
        ]

        /// Shortest angular interpolation in degrees.
        public static func mixAngle(_ from: Double, _ to: Double, _ part: Double) -> Double {
            let delta = (to - from).remainder(dividingBy: 360)
            return from + delta * part
        }

        /// Natural independent blink check from `how-they-move.json` (`eyes.blink`: never two blinking at the same moment).
        public static func faceFor(index: Int, alive: Double, clickPulse: Double, isExcited: Bool, isCalm: Bool, motion: LivingMotion) -> TrioCursorFace {
            if clickPulse > 0.14 || isExcited { return .wide }
            guard !isCalm else { return .open }
            let blink = motion.eyes.blink
            let lo = blink.every.first ?? 1.6, hi = blink.every.last ?? 5.0
            let total = blink.close + blink.shut + blink.open
            // Distinct non-harmonic periods inside `eyes.blink.every` staggered cleanly so two never blink at once.
            let span = max(hi - lo, 0.5)
            let period = lo + span * [0.52, 0.78, 0.96][index % 3]
            let offset = Double(index) * 1.37 + 0.7
            let phase = (alive + offset).truncatingRemainder(dividingBy: period)
            if phase >= blink.close * 0.5 && phase < blink.close + blink.shut + blink.open * 0.35 && phase < total {
                return .shut
            }
            return .open
        }

        /// Three canonical seats matching `xdive-mark.png`: blue (left), orange (center-front, largest), pink (right).
        /// Positioned so each cursor's body tucks cleanly into the lower rim of the cloud wreath while its face and downward-pointing tip
        /// emerge cleanly into the spotlight beam.
        static func seat(for id: String, fallback idx: Int) -> (x: Double, y: Double, fan: Double, sizeMul: Double, phase: Double, z: Double) {
            switch id {
            case "blue": return (-68, 96, 0, 0.92, 0.0, 0.2)
            case "orange": return (0, 102, 0, 1.08, 1.9, 2.0)
            case "pink": return (68, 94, 0, 0.94, 3.8, 0.9)
            default:
                let defaults: [(Double, Double, Double, Double, Double, Double)] = [
                    (-68, 96, 0, 0.92, 0.0, 0.2),
                    (0, 102, 0, 1.08, 1.9, 2.0),
                    (68, 94, 0, 0.94, 3.8, 0.9),
                ]
                return defaults[idx % defaults.count]
            }
        }

        /// Builds the three peeking out of the torn daylight sky hole at the top edge (`StepsView`, film lamp mode, or flying home into the
        /// menu bar). They lean toward `aimAt`, look at the person's `pointer` (they are the one who clicks next), blink, and swirl to click
        /// tip-on-tip on `burstSince`.
        public static func atLamp(
            specs: [Trio.CursorSpec] = defaultSpecs,
            middle: CGPoint,
            size: CGFloat,
            seen: Double,
            aimAt: CGPoint,
            alive: Double,
            unit: CGFloat,
            burstSince: Double? = nil,
            isCalm: Bool = false,
            pointer: CGPoint? = nil,
            motion: LivingMotion = .fallback,
            markBlend: Double = 0
        ) -> TrioNow {
            var now = TrioNow()
            now.middle = middle
            now.size = size
            now.seen = seen
            now.lampFactor = 1
            now.markBlend = min(max(markBlend, 0), 1)
            now.isWhole = true
            now.isCalm = isCalm
            let u = max(unit, 0.25)
            let sizeFactor = max(Double(size / (46 * u)), 0.16)
            // Sky hole closes smoothly into the menu-bar sign as `sizeFactor` shrinks at the last step.
            now.holeOpen = min(max((sizeFactor - 0.28) / 0.72, 0), 1) * seen * (1 - now.markBlend)
            now.daylight = now.holeOpen
            guard seen > 0.001, !specs.isEmpty else { return now }

            // From tip to feet, so that their faces read at the top of the light.
            let baseHeight = 54.0 * Double(u) * sizeFactor
            let baseScale = 1.15 * Double(u) * sizeFactor

            // Aim downward along the live spotlight beam, noticing the person's pointer gently when right beside the cloud.
            var target = aimAt
            var pointerNear = 0.0
            if let pointer, !isCalm {
                let dist = hypot(pointer.x - middle.x, pointer.y - middle.y)
                pointerNear = max(0, 1 - dist / (280 * u))
                target = Show.mix(target, pointer, pointerNear * 0.22)
            }
            let naturalDeg = -90.0 + motion.rest.turn

            // Step-transition / tap swirl-and-click burst (`0..0.88s`). Under Reduce Motion, click is a calm light pulse.
            let burstDur = 0.88
            let burst = burstSince.flatMap { $0 >= 0 && $0 < burstDur ? $0 / burstDur : nil }
            let clickImpact: Double
            let burstRing: Double?
            if let b = burst {
                if isCalm {
                    clickImpact = sin(min(b / 0.5, 1) * .pi)
                    burstRing = nil
                } else {
                    clickImpact = max(0, 1 - abs(b - 0.34) / 0.16)
                    burstRing = b >= 0.32 ? min((b - 0.32) / 0.52, 1) : nil
                }
            } else {
                (clickImpact, burstRing) = (0, nil)
            }

            // Pull the three gently together as they morph into the single canonical mark flying home into the menu bar.
            let pull = 1 - 0.65 * now.markBlend

            func lampPos(idx: Int, spec: Trio.CursorSpec, atAlive: Double, burstFrac: Double?) -> (CGPoint, Double) {
                let s = Self.seat(for: spec.id, fallback: idx)
                let phase = s.phase
                let floatFar = motion.rest.float.far * baseHeight * (1 - now.markBlend)
                let floatRate = 2 * .pi / max(motion.rest.float.every, 0.5)
                let bobX = isCalm ? 0 : sin(atAlive * floatRate * 0.62 + phase) * floatFar
                let bobY = isCalm ? 0 : cos(atAlive * floatRate * 0.8 + phase * 1.3) * floatFar * 0.8
                let swayDeg = isCalm ? 0 : sin(atAlive * 1.65 + phase) * (motion.rest.sway * 0.45) * (1 - now.markBlend)
                let rest = CGPoint(x: middle.x + s.x * Double(u) * sizeFactor * pull + bobX, y: middle.y + s.y * Double(u) * sizeFactor * pull + bobY)
                // Compute each cursor's own angle from its top perch straight to the live spotlight target.
                // Clamp vertical component to >= |dx| * tan(15°) so even targets above the perch stay cleanly in 15°..165° on the matching side.
                let dx = target.x - rest.x
                let dy = max(target.y - rest.y, max(abs(dx) * 0.268, 1))
                let beamAim = atan2(dy, dx) * 180 / .pi
                // Rotate consistently through 180° (left) into 234° (equivalent to natural -126°) on menu-bar fly-home so there is no 180° seam.
                let restingAim = Show.mix(beamAim + swayDeg, naturalDeg + 360, now.markBlend)
                if let bf = burstFrac, !isCalm {
                    let sAng = 360 * ShowEase.swing(min(bf / 0.72, 1))
                    let p = bf < 0.34 ? ShowEase.into(bf / 0.34) : max(0, 1 - ShowEase.out((bf - 0.34) / 0.42))
                    let rad = (spec.angle + sAng) * .pi / 180
                    let r = (34 * (1 - 0.82 * p) + 4) * Double(u) * sizeFactor
                    let orbitPos = CGPoint(x: middle.x + cos(rad) * r, y: middle.y + sin(rad) * r * 0.85)
                    let blend = min(p * 1.4, 1)
                    let pos = Show.mix(rest, orbitPos, blend)
                    // Unwrapped continuous burst rotation: enters shortest arc from `restingAim`, turns a full 360° with the orbit, and unwinds smoothly into `restingAim + 360°`.
                    let inward0 = spec.angle + 180
                    let startDelta = Self.mixAngle(restingAim, inward0, 1) - restingAim
                    let burstAim = restingAim + startDelta * blend + sAng
                    return (pos, burstAim)
                }
                return (rest, restingAim)
            }

            var made: [TrioCursorNow] = []
            for (idx, spec) in specs.prefix(3).enumerated() {
                let s = seat(for: spec.id, fallback: idx)
                let (pos, aim) = lampPos(idx: idx, spec: spec, atAlive: alive, burstFrac: burst)
                let step = 1.0 / 60
                let before = isCalm ? pos : lampPos(idx: idx, spec: spec, atAlive: alive - step, burstFrac: burst.map { max($0 - step / burstDur, 0) }).0
                let squash = (clickImpact > 0 && !isCalm) ? 1 - 0.14 * sin(clickImpact * .pi) : 1.0
                let face = faceFor(index: idx, alive: alive, clickPulse: clickImpact, isExcited: pointerNear > 0.65, isCalm: isCalm, motion: motion)
                made.append(TrioCursorNow(
                    id: spec.id,
                    colour: spec.colour,
                    hi: spec.hi,
                    deep: spec.deep,
                    tip: pos,
                    speed: CGVector(dx: (pos.x - before.x) / step, dy: (pos.y - before.y) / step),
                    aimDeg: aim,
                    tall: CGFloat(baseHeight * s.sizeMul * squash),
                    scale: baseScale * s.sizeMul * squash,
                    face: face,
                    lookAt: burst == nil ? pointer ?? aimAt : middle,
                    alive: alive + s.phase,
                    clickPulse: clickImpact,
                    ringProgress: burstRing,
                    zOrder: s.z
                ))
            }
            now.cursors = made.sorted { $0.zOrder < $1.zOrder }
            if clickImpact > 0.05 {
                now.spark = TrioSparkNow(at: middle, strength: clickImpact, colour: "#FFF8DC")
            }
            return now
        }
    }

    struct PageNow: Equatable, Sendable {
        public var middle: CGPoint
        public var size: CGSize
        public var here, turn: Double
        /// How far each part is there.
        public var parts: [String: Double]
    }

    /// A line somebody has drawn: its points and how much of it is there.
    struct InkNow: Equatable, Sendable {
        public var who: String
        public var points: [CGPoint]
        public var wide, drawn, seen: Double
    }

    func spot(_ spot: Spot, at time: Double, on stage: ShowStage) -> CGPoint {
        var from: CGPoint
        switch spot.of {
        case nil: return CGPoint(x: (spot.x ?? 0.5) * stage.size.width, y: (spot.y ?? 0.5) * stage.size.height)
        case "middle": from = stage.middle
        case "pointer": from = stage.pointer
        case "gather": from = stage.gather
        case "page": from = self.spot(page.on, at: time, on: stage)
        case "window": from = stage.windows.first.map { CGPoint(x: $0.midX, y: $0.midY) } ?? stage.middle
        case let who?: from = place(of: who, at: time, on: stage) ?? stage.middle
        }
        from.x += (spot.x ?? 0) * stage.unit
        from.y += (spot.y ?? 0) * stage.unit
        if let turn = spot.turn, let far = spot.far {
            from.x += cos(turn * .pi / 180) * far * stage.unit
            from.y += sin(turn * .pi / 180) * far * (spot.flat ?? 1) * stage.unit
        }
        return from
    }

    /// Where the tip of somebody's arrow is. Nil: they have not come yet.
    func place(of who: String, at time: Double, on stage: ShowStage) -> CGPoint? {
        place(moves.filter { $0.who == who }.prefix { $0.at <= time }, at: time, on: stage)
    }

    private func place(_ legs: ArraySlice<Move>, at time: Double, on stage: ShowStage) -> CGPoint? {
        guard let leg = legs.last else { return nil }
        let gone = leg.takes > 0 ? min((time - leg.at) / leg.takes, 1) : 1
        return point(of: leg, after: legs.dropLast(), (leg.ease ?? .glide)(gone), at: time, on: stage)
    }

    /// Where a flight is after a share of its way.
    private func point(of leg: Move, after before: ArraySlice<Move>, _ part: Double, at time: Double, on stage: ShowStage) -> CGPoint {
        if leg.round == true, let from = leg.from ?? before.last?.to {
            var now = leg.to
            now.turn = Show.mix(from.turn, leg.to.turn, part)
            now.far = Show.mix(from.far, leg.to.far, part)
            return spot(now, at: time, on: stage)
        }
        let to = spot(leg.to, at: time, on: stage)
        guard part < 1 else { return to }
        return Show.way(leg.from.map { spot($0, at: time, on: stage) } ?? place(before, at: leg.at, on: stage) ?? to, to, leg.by, part)
    }

    private static func mix(_ a: Double?, _ b: Double?, _ part: Double) -> Double? {
        guard let a, let b else { return b ?? a }
        return a + (b - a) * part
    }

    /// A point on a swinging way.
    static func way(_ a: CGPoint, _ b: CGPoint, _ by: [Double]?, _ t: Double) -> CGPoint {
        let (dx, dy) = (b.x - a.x, b.y - a.y), one = CGFloat(by?.first ?? 0), two = CGFloat(by?.last ?? 0)
        let c1 = CGPoint(x: a.x + dx / 3 - dy * one, y: a.y + dy / 3 + dx * one), c2 = CGPoint(x: a.x + dx * 2 / 3 - dy * two, y: a.y + dy * 2 / 3 + dx * two)
        let u = 1 - t, (p, q, r, s) = (u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t)
        return CGPoint(x: a.x * p + c1.x * q + c2.x * r + b.x * s, y: a.y * p + c1.y * q + c2.y * r + b.y * s)
    }

    /// Everybody who is on the stage, in a steady order. `alive`: the seconds they have been breathing, which go on while the film waits.
    func seen(at time: Double, alive: Double, on stage: ShowStage) -> [Seen] {
        cast.keys.sorted().compactMap { who in
            let own = moves.filter { $0.who == who }
            guard let tip = place(of: who, at: time, on: stage), let first = own.first, let last = own.last else { return nil }
            let step = 1.0 / 90, before = place(of: who, at: time - step, on: stage) ?? tip
            let going = last.goes == true ? min(max((last.at + last.takes - time) / 0.25, 0), 1) : 1
            guard going > 0 else { return nil }
            let card = cards.last { $0.who == who && $0.at <= time && time < $0.until + 0.3 }
            let act = acts.last { $0.who == who && $0.at <= time && $0.does != nil }, ring = acts.last { $0.who == who && $0.at <= time && $0.ring == true }
            // It breathes while it stands, each in its own time.
            let still = Show.stillness(own, at: time), pace = Double(who.unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) % 997 })
            let sway = CGPoint(x: sin(alive * 1.13 + pace) * 5 * still, y: cos(alive * 0.87 + pace * 1.7) * 4 * still)
            return Seen(who: who, tip: CGPoint(x: tip.x + sway.x * stage.unit, y: tip.y + sway.y * stage.unit),
                        speed: CGVector(dx: (tip.x - before.x) / step, dy: (tip.y - before.y) / step),
                        turn: Show.turn(own.prefix { $0.at <= time }, at: time),
                        here: min(max((time - first.at) / 0.18, 0), 1) * going,
                        open: card.map { Show.open(since: time - $0.at, left: $0.until - time) } ?? 0,
                        says: card?.says, speaks: card.flatMap { c in c.speaks.flatMap { time < c.at + $0 ? (time - c.at) / $0 : nil } },
                        act: act, since: act.map { time - $0.at } ?? 0, ring: ring.map { time - $0.at })
        }
    }

    /// An arrow stands with its body 62 degrees below its tip, to the right.
    private static func turn(_ legs: ArraySlice<Move>, at time: Double) -> Double {
        guard let leg = legs.last, leg.points == true, let to = leg.to.turn else { return 0 }
        func outward(_ turn: Double) -> Double { (turn - 62).remainder(dividingBy: 360) }
        let part = (leg.ease ?? .glide)(leg.takes > 0 ? (time - leg.at) / leg.takes : 1)
        if leg.round == true, let from = (leg.from ?? legs.dropLast().last?.to)?.turn { return outward(from + (to - from) * part) }
        return outward(to) * part
    }

    private static func stillness(_ legs: [Move], at time: Double) -> Double {
        guard let leg = legs.last(where: { $0.at <= time }) else { return 0 }
        let next = legs.first { $0.at > time }.map { min(max(($0.at - time) / 0.3, 0), 1) } ?? 1
        return min(max((time - leg.at - leg.takes) / 0.6, 0), 1) * next
    }

    /// On which side of the arrow somebody's card hangs: 0 is the right, 1 the left. Where one of the cards of a stay has no room on the
    /// right, they stand with it on the left from the beginning. `wide`: the room a card needs from the tip on.
    func side(of who: String, at time: Double, on stage: ShowStage, wide: (Card) -> CGFloat) -> Double {
        let own = moves.filter { $0.who == who }, near = 14 * stage.unit
        guard let now = own.lastIndex(where: { $0.at <= time }) else { return 0 }
        func isLeft(_ at: Int) -> Bool {
            let leg = own[at], ends = own.indices.contains(at + 1) ? own[at + 1].at : .infinity, x = spot(leg.to, at: leg.at + leg.takes, on: stage).x
            return cards.contains { $0.who == who && $0.at < ends && $0.until > leg.at && x + wide($0) > stage.size.width - near && x - wide($0) > near }
        }
        let to = isLeft(now) ? 1.0 : 0, from = now > 0 && isLeft(now - 1) ? 1.0 : 0
        return now == 0 ? to : Show.mix(from, to, ShowEase.glide((time - own[now].at) / 0.35))
    }

    /// Opens with a little spring, closes plainly.
    static func open(since: Double, left: Double) -> Double {
        let t = min(max(since / 0.55, 0), 1)
        return (1 - exp(-6.5 * t) * cos(9 * t)) / (1 - exp(-6.5) * cos(9)) * min(max(left / 0.22 + 1, 0), 1)
    }

    /// The picture that stands at a moment of the calm film, and how much of it is gone while one gives way to the next.
    func still(at time: Double, veil: Double = 0) -> (Double, veil: Double) {
        guard time < holds, let now = stills.last(where: { $0[0] <= time }) else { return (time, veil) }
        let next = stills.first { $0[0] > time }?[0] ?? .infinity
        return (now[1], max(veil, 1 - (time - now[0]) / 0.5, 1 - (next - time) / 0.3, 0))
    }

    /// How far a line of words is there: 0 to 1 and back.
    static func shown(_ words: Words, at time: Double) -> Double {
        min(max((time - words.at) / 0.45, 0), 1) * min(max((words.until - time) / 0.35, 0), 1)
    }

    func light(at time: Double, on stage: ShowStage) -> LightNow {
        var now = LightNow()
        (now.on, now.lamp) = (stage.pointer, CGPoint(x: stage.size.width / 2, y: -60 * stage.unit))
        func toward(_ from: Double, _ to: Double?, _ part: Double) -> Double { to.map { from + ($0 - from) * part } ?? from }
        for cue in lights where cue.at <= time {
            let part = (cue.ease ?? .glide)(cue.takes > 0 ? (time - cue.at) / cue.takes : 1)
            now.dark = toward(now.dark, cue.dark, part)
            now.lifts = toward(now.lifts, cue.lifts, part)
            now.soft = toward(now.soft, cue.soft, part)
            now.beam = toward(now.beam, cue.beam, part)
            now.pool = toward(now.pool, cue.pool, part)
            now.wide = toward(now.wide, cue.wide, part)
            if let on = cue.on { now.on = Show.mix(now.on, spot(on, at: time, on: stage), part) }
            if let lamp = cue.lamp { now.lamp = Show.mix(now.lamp, spot(lamp, at: time, on: stage), part) }
        }
        return now
    }

    static func mix(_ a: Double, _ b: Double, _ part: Double) -> Double { a + (b - a) * part }
    static func mix(_ a: CGPoint, _ b: CGPoint, _ part: Double) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * part, y: a.y + (b.y - a.y) * part) }

    /// Computes the three cursors' ring/lamp state at `time` (film time) and `alive` (continuous breathing clock). Reads motion numbers
    /// from `LivingMotion` (`how-they-move.json`). Right after the person's press all three laugh.
    func trio(at time: Double, alive: Double, on stage: ShowStage, light: LightNow? = nil, isCalm: Bool = false, motion: LivingMotion = .fallback, pointer: CGPoint? = nil) -> TrioNow {
        var now = TrioNow()
        now.isCalm = isCalm
        guard time >= trio.at, time < trio.until else { return now }
        let unit = stage.unit
        let raw = (time - trio.at) / max(trio.takes, 0.001)
        now.isWhole = raw >= 1
        now.seen = min(max((time - trio.at) / 0.35, 0), 1) * min(max((trio.until - time) / 0.4, 0), 1)

        // Interpolate cluster center & world size across poses (hero ring -> top daylight sky hole).
        for (at, pose) in trio.poses.enumerated() where pose.at <= time || at == 0 {
            let part = at == 0 ? 1 : (pose.ease ?? .glide)(pose.takes > 0 ? (time - pose.at) / pose.takes : 1)
            now.middle = Show.mix(now.middle, spot(pose.on, at: time, on: stage), part)
            now.size += (pose.size * unit - now.size) * part
        }

        let sizeUnits = Double(now.size / max(unit, 0.001))
        let lampFactor = min(max((135.0 - sizeUnits) / (135.0 - 54.0), 0), 1)
        now.lampFactor = lampFactor
        // Torn sky hole springs open at the start of the hero sequence (`first-start.mp4`: 0.5s spring) and stays open through the show.
        let sinceOpen = max(time - trio.at, 0)
        now.holeOpen = isCalm ? now.seen : min(max(1 - exp(-sinceOpen * 6.2) * cos(sinceOpen * 9.0), 0), 1.12) * now.seen
        // Daylight pours down in 1.2s like water and brightens as the three arrive.
        let down = min(max(sinceOpen / 1.2, 0), 1)
        let arrived = min(max((sinceOpen - 1.1) / 0.7, 0), 1)
        now.daylight = (down * down * (3 - 2 * down)) * (0.64 + 0.36 * arrived) * now.seen

        let specs = trio.cursors.isEmpty ? TrioNow.defaultSpecs : trio.cursors
        let aimTarget = light?.on ?? CGPoint(x: stage.size.width / 2, y: stage.size.height * 0.45)

        // Pure top daylight sky-hole mode once perched at the top edge.
        // Whoever is about to click is the person: the three look at their pointer. At their press, everybody laughs.
        let person = pointer ?? stage.pointer
        func laughs(_ now: TrioNow) -> TrioNow {
            guard time > holds, time < holds + 1.4 else { return now }
            var now = now
            for at in now.cursors.indices { now.cursors[at].face = .laugh }
            return now
        }
        if lampFactor >= 0.999 {
            return laughs(TrioNow.atLamp(specs: specs, middle: now.middle, size: now.size, seen: now.seen, aimAt: aimTarget, alive: alive, unit: unit, isCalm: isCalm, pointer: person, motion: motion))
        }

        let skyHole = CGPoint(x: stage.size.width / 2, y: stage.size.height * 0.015)
        let orbitSpeed = motion.ring.turn
        let baseRingRadius = 0.32 + motion.ring.gap * Self.heroTall
        let swayFar = motion.ring.sway.far * Self.heroTall
        let swayEvery = max(motion.ring.sway.every, 0.5)
        let pullback = motion.click.far * 0.6

        // Hero ring + sequential tip-on-tip clicking kinematics at any moment `sampleTime`.
        func heroState(at sampleTime: Double, sampleAlive: Double) -> (tips: [CGPoint], aims: [Double], heights: [CGFloat], scales: [Double], pulses: [Double], rings: [Double?], faces: [TrioCursorFace], zOrders: [Double], looks: [CGPoint?], spark: TrioSparkNow?) {
            let sRaw = (sampleTime - trio.at) / max(trio.takes, 0.001)
            let clamped = min(max(sRaw, 0), 1)

            // Under Reduce Motion, the three stand poised in their 4-slot ring (tips inward) and clicks are a change of light.
            if isCalm {
                let heroH = CGFloat(Double(now.size) * Self.heroTall)
                let ringR = baseRingRadius * Double(now.size)
                var tips: [CGPoint] = [], aims: [Double] = [], heights: [CGFloat] = [], scales: [Double] = [], pulses: [Double] = [], rings: [Double?] = [], faces: [TrioCursorFace] = [], zOrders: [Double] = []
                let anyClick = trio.clicks.first { abs(sampleTime - $0.at) < 0.35 }
                let clickGlow = anyClick.map { max(0, 1 - abs(sampleTime - $0.at) / 0.35) } ?? 0
                for (idx, spec) in specs.prefix(3).enumerated() {
                    let rad = spec.angle * .pi / 180
                    let tip = CGPoint(x: now.middle.x + cos(rad) * ringR, y: now.middle.y + sin(rad) * ringR * 0.88)
                    tips.append(tip)
                    aims.append(atan2(now.middle.y - tip.y, now.middle.x - tip.x) * 180 / .pi)
                    heights.append(heroH)
                    scales.append(Double(now.size) / 215.0 * 3.8)
                    pulses.append(clickGlow)
                    rings.append(nil)
                    faces.append(clickGlow > 0.25 ? .wide : .open)
                    zOrders.append(spec.lead ?? Double(idx))
                }
                let spark = clickGlow > 0.1 ? TrioSparkNow(at: now.middle, strength: clickGlow * 0.75, colour: "#FFF8DC") : nil
                return (tips, aims, heights, scales, pulses, rings, faces, zOrders, Array(repeating: nil, count: tips.count), spark)
            }

            // Phase 1 (5.0 .. 7.2): the three dive out of the torn daylight sky hole at the top edge into the 4-slot ring!
            // Phase 2 (7.2 .. 10.0): They circle dynamically in the ring (tips to the middle, 1 free slot!) and click tip-on-tip: blue->pink (8.75), pink->orange (9.375), all three (10.0)!
            // Phase 3 (10.0 .. 21.9): Circle smoothly above "xdive" and click tip-on-tip to initiate Claude (15.18), Codex (17.68), Gemini (20.18)!
            let fallEnd = 0.44 // 5.0 + 2.2s = 7.2s
            var orbitDeg: Double
            var radius: Double

            if sRaw < fallEnd {
                let f = clamped / fallEnd
                orbitDeg = 130.0 * ShowEase.out(f)
                radius = Show.mix(0.68, baseRingRadius, ShowEase.out(f))
            } else if sRaw < 1.0 {
                let p = (clamped - fallEnd) / (1.0 - fallEnd)
                orbitDeg = 130.0 + 240.0 * ShowEase.curve(0.32, 0.06, 0.25, 1.0, p)
                if p < 0.86 {
                    radius = baseRingRadius
                } else if p < 0.94 {
                    // Anticipation pull-back before the big triple tip-on-tip click at 10.0.
                    let back = ShowEase.glide((p - 0.86) / 0.08)
                    radius = Show.mix(baseRingRadius, baseRingRadius * 1.18, back)
                } else {
                    // Snap inward tip-on-tip at center!
                    let snap = pow((p - 0.94) / 0.06, 2.0)
                    radius = Show.mix(baseRingRadius * 1.18, 0.05, snap)
                }
            } else {
                let after = max(sampleTime - (trio.at + trio.takes), 0)
                let aliveAfter = max(sampleAlive - (trio.at + trio.takes), 0)
                let recoil = ShowEase.back(min(after / 0.50, 1))
                radius = Show.mix(0.05, baseRingRadius, recoil)
                orbitDeg = 370.0 + aliveAfter * orbitSpeed
            }

            // Accumulate brisk 90° ring turns on each sequential pair click cue (moving around the 4-slot ring!).
            var extraSwirl = 0.0
            var activePair: (cue: Trio.ClickCue, dt: Double)?
            for cue in trio.clicks where cue.who != "all" {
                let windup = min(0.42, cue.takes * 0.5)
                let start = cue.at - windup
                if sampleTime >= start {
                    let spinPart = min(max((sampleTime - start) / 0.50, 0), 1)
                    extraSwirl += 90.0 * ShowEase.swing(spinPart)
                }
                let dt = sampleTime - cue.at
                if dt >= -windup && dt < cue.takes {
                    activePair = (cue, dt)
                }
            }
            orbitDeg += extraSwirl

            let tripleCue = trio.clicks.first { $0.who == "all" }
            let tripleDt = tripleCue.map { sampleTime - $0.at }

            let heroHeight = Double(now.size) * Self.heroTall
            let baseScale = Double(now.size) / 215.0 * 3.8

            var tips: [CGPoint] = [], aims: [Double] = [], heights: [CGFloat] = [], scales: [Double] = [], pulses: [Double] = [], rings: [Double?] = [], excited: [Bool] = [], zOrders: [Double] = []

            for (idx, spec) in specs.prefix(3).enumerated() {
                // Staggered emergence from the torn daylight sky hole: blue first (0.0), pink (0.08), orange (0.16).
                let stagger = Double(idx) * 0.08
                let fallPart = min(max((sRaw - stagger) / max(fallEnd - stagger, 0.01), 0), 1)
                let phaseRad = (spec.angle + orbitDeg) * .pi / 180
                // `ring.sway`: in and out, each one a third of a beat after the one before it.
                let breath = sRaw >= 1 ? sin(sampleAlive * 2 * .pi / swayEvery - Double(idx) * 2 * .pi / 3) * swayFar : 0
                let r = (radius + breath) * Double(now.size)
                let ringTip = CGPoint(x: now.middle.x + cos(phaseRad) * r, y: now.middle.y + sin(phaseRad) * r * 0.88)

                // Arc out of the torn daylight sky hole into the ring!
                let tip: CGPoint
                if fallPart < 1 {
                    let ease = ShowEase.swing(fallPart)
                    let swingSide = (Double(idx) - 1.0) * 165.0 * Double(unit)
                    let ctrl1 = CGPoint(x: skyHole.x + swingSide, y: skyHole.y + 140 * unit)
                    let ctrl2 = CGPoint(x: ringTip.x + swingSide * 0.45, y: ringTip.y - 70 * unit)
                    // Four weights of a cubic curve, one by one: as one expression it takes Swift's compiler too long.
                    let u = 1 - ease
                    let first = u * u * u, second = 3 * u * u * ease, third = 3 * u * ease * ease, last = ease * ease * ease
                    let x: Double = skyHole.x * first + ctrl1.x * second + ctrl2.x * third + ringTip.x * last
                    let y: Double = skyHole.y * first + ctrl1.y * second + ctrl2.y * third + ringTip.y * last
                    tip = CGPoint(x: x, y: y)
                } else {
                    tip = ringTip
                }

                // Continuously point each cursor's tip radially inward at the circle center as they orbit and punch together.
                let inwardDeg = atan2(now.middle.y - tip.y, now.middle.x - tip.x) * 180 / .pi
                var aim = inwardDeg
                if fallPart < 0.85 {
                    let diveAim = atan2(ringTip.y - skyHole.y, ringTip.x - skyHole.x) * 180 / .pi
                    aim = TrioNow.mixAngle(diveAim, inwardDeg, ShowEase.glide(fallPart / 0.85))
                }

                let enterScale = fallPart < 0.25 ? Show.mix(0.32, 1.0, ShowEase.out(fallPart / 0.25)) : 1.0
                let depthScale = 1.0 + 0.05 * sin(phaseRad)

                tips.append(tip)
                aims.append(aim)
                heights.append(CGFloat(heroHeight * enterScale * depthScale))
                scales.append(baseScale * enterScale * depthScale)
                pulses.append(0)
                rings.append(nil)
                excited.append(false)
                zOrders.append(sin(phaseRad) + (spec.lead ?? 0) * 0.1)
            }

            var spark: TrioSparkNow?

            // Triple simultaneous tip-on-tip click at t = 10.0.
            if let dt = tripleDt, dt >= -0.08 && dt < (tripleCue?.takes ?? 0.9) {
                let impact = max(0, 1 - abs(dt) / 0.16)
                let ringP: Double? = dt >= 0 ? min(dt / 0.68, 1) : nil
                for i in 0..<tips.count {
                    pulses[i] = max(pulses[i], impact)
                    if dt >= -0.06 && dt < 0.48 { excited[i] = true }
                    let squash = dt >= 0 && dt < 0.24 ? (1 - 0.12 * sin((dt / 0.24) * .pi)) : 1.0
                    heights[i] *= squash
                    scales[i] *= squash
                    if let ringP { rings[i] = ringP }
                }
                if impact > 0.05 {
                    spark = TrioSparkNow(at: now.middle, strength: impact, colour: "#FFF8DC")
                }
            }

            // Sequential tip-on-tip pair click: clicker and target lean in so their TIPS physically kiss at `meetPoint`!
            if let (cue, dt) = activePair,
               let clickerIdx = specs.firstIndex(where: { $0.id == cue.who }),
               let targetIdx = specs.firstIndex(where: { $0.id == (cue.target ?? "") }),
               clickerIdx < tips.count, targetIdx < tips.count {
                let clickerRest = tips[clickerIdx]
                let targetRest = tips[targetIdx]
                // True tip-on-tip meeting point halfway between them, drawn slightly toward the ring center!
                let midpoint = Show.mix(clickerRest, targetRest, 0.5)
                let meetPoint = Show.mix(midpoint, now.middle, 0.42)
                let windup = min(0.42, cue.takes * 0.5)

                if dt < 0 {
                    let p = (dt + windup) / max(windup, 0.01)
                    if p < 0.52 {
                        let back = ShowEase.glide(p / 0.52)
                        let away = CGPoint(x: clickerRest.x - meetPoint.x, y: clickerRest.y - meetPoint.y)
                        tips[clickerIdx] = CGPoint(x: clickerRest.x + away.x * pullback * back, y: clickerRest.y + away.y * pullback * back)
                        let lockAim = atan2(meetPoint.y - tips[clickerIdx].y, meetPoint.x - tips[clickerIdx].x) * 180 / .pi
                        aims[clickerIdx] = TrioNow.mixAngle(aims[clickerIdx], lockAim, back)
                    } else {
                        let strike = ShowEase.into((p - 0.52) / 0.48)
                        let away = CGPoint(x: clickerRest.x - meetPoint.x, y: clickerRest.y - meetPoint.y)
                        let cocked = CGPoint(x: clickerRest.x + away.x * pullback, y: clickerRest.y + away.y * pullback)
                        tips[clickerIdx] = Show.mix(cocked, meetPoint, strike)
                        tips[targetIdx] = Show.mix(targetRest, meetPoint, strike * 0.72)
                        aims[clickerIdx] = atan2(meetPoint.y - cocked.y, meetPoint.x - cocked.x) * 180 / .pi
                        aims[targetIdx] = atan2(meetPoint.y - targetRest.y, meetPoint.x - targetRest.x) * 180 / .pi
                        if strike > 0.6 { excited[clickerIdx] = true; excited[targetIdx] = true }
                    }
                    zOrders[clickerIdx] += 2.0
                } else {
                    let impact = max(0, 1 - dt / 0.18)
                    let back = ShowEase.back(min(dt / 0.44, 1))
                    tips[clickerIdx] = Show.mix(meetPoint, clickerRest, back)
                    tips[targetIdx] = Show.mix(Show.mix(targetRest, meetPoint, 0.72), targetRest, back)
                    let clickAim = atan2(meetPoint.y - clickerRest.y, meetPoint.x - clickerRest.x) * 180 / .pi
                    let targAim = atan2(meetPoint.y - targetRest.y, meetPoint.x - targetRest.x) * 180 / .pi
                    aims[clickerIdx] = TrioNow.mixAngle(clickAim, aims[clickerIdx], min(dt / 0.36, 1))
                    aims[targetIdx] = TrioNow.mixAngle(targAim, aims[targetIdx], min(dt / 0.36, 1))
                    pulses[clickerIdx] = max(pulses[clickerIdx], impact)
                    pulses[targetIdx] = max(pulses[targetIdx], impact * 0.9)
                    if dt < 0.40 { excited[clickerIdx] = true; excited[targetIdx] = true }
                    let cSquash = 1 - 0.13 * sin(min(dt / 0.22, 1) * .pi)
                    let tPop = 1 + 0.11 * sin(min(dt / 0.26, 1) * .pi)
                    heights[clickerIdx] *= cSquash; scales[clickerIdx] *= cSquash
                    heights[targetIdx] *= tPop; scales[targetIdx] *= tPop
                    rings[clickerIdx] = min(dt / 0.56, 1)
                    zOrders[clickerIdx] += 2.0
                    if impact > 0.05 {
                        spark = TrioSparkNow(at: meetPoint, strength: impact, colour: specs[clickerIdx].colour)
                    }
                }
            }

            let faces = (0..<tips.count).map { idx in
                TrioNow.faceFor(index: idx, alive: sampleAlive, clickPulse: pulses[idx], isExcited: excited[idx], isCalm: false, motion: motion)
            }
            // The others look at whoever is about to click: at the one who clicks next, and when all three click, at the middle.
            var looks = [CGPoint?](repeating: nil, count: tips.count)
            for cue in trio.clicks where cue.at - 0.9 <= sampleTime && sampleTime < cue.at + 0.15 {
                let clicker = specs.prefix(tips.count).firstIndex { $0.id == cue.who }
                for at in looks.indices where at != clicker { looks[at] = clicker.map { tips[$0] } ?? now.middle }
            }
            return (tips, aims, heights, scales, pulses, rings, faces, zOrders, looks, spark)
        }

        let current = heroState(at: time, sampleAlive: alive)

        // Compute the 4th free slot in the hero ring (at +90° + current orbit, opposite pink) for the torn-sky pointer cutout!
        // Fades cleanly out during active tip-on-tip lunge/triple clicks so it never overlaps a lunging cursor.
        if lampFactor < 0.25 {
            let maxPulse = current.pulses.max() ?? 0
            let clickClear = max(0, 1 - maxPulse * 2.2)
            let slotFade = (isCalm ? now.seen : min(max((time - (trio.at + 2.4)) / 0.55, 0), 1) * (1 - lampFactor * 4) * clickClear)
            if slotFade > 0.01 {
                let sRawNow = (time - trio.at) / max(trio.takes, 0.001)
                let fallEnd = 0.44
                var orbitNow: Double
                if isCalm {
                    orbitNow = 0
                } else if sRawNow < fallEnd {
                    orbitNow = 130.0 * ShowEase.out(min(max(sRawNow / fallEnd, 0), 1))
                } else if sRawNow < 1.0 {
                    orbitNow = 130.0 + 240.0 * ShowEase.curve(0.32, 0.06, 0.25, 1.0, (sRawNow - fallEnd) / (1 - fallEnd))
                } else {
                    orbitNow = 370.0 + max(alive - (trio.at + trio.takes), 0) * orbitSpeed
                }
                if !isCalm {
                    for cue in trio.clicks where cue.who != "all" {
                        let start = cue.at - min(0.42, cue.takes * 0.5)
                        if time >= start { orbitNow += 90.0 * ShowEase.swing(min(max((time - start) / 0.50, 0), 1)) }
                    }
                }
                let freeRad = (90.0 + orbitNow) * .pi / 180.0
                let ringR = baseRingRadius * Double(now.size)
                let freeTip = CGPoint(x: now.middle.x + cos(freeRad) * ringR, y: now.middle.y + sin(freeRad) * ringR * 0.88)
                now.freeSlot = TrioFreeSlotNow(tip: freeTip, angleRad: freeRad, seen: slotFade * now.seen)
            }
        }

        // How fast each tip goes, so that a picture of one moment still leans into its way.
        let step = 1.0 / 60
        let before = isCalm || time - step < trio.at ? current.tips : heroState(at: time - step, sampleAlive: alive - step).tips

        // Smooth blend when rising from hero ring up into the torn daylight sky hole at t = 21.9 .. 23.4.
        let lamp = lampFactor > 0.001 ? TrioNow.atLamp(specs: specs, middle: now.middle, size: now.size, seen: now.seen, aimAt: aimTarget, alive: alive, unit: unit, isCalm: isCalm, pointer: person, motion: motion) : nil

        var made: [TrioCursorNow] = []
        for (idx, spec) in specs.prefix(3).enumerated() {
            var tip = current.tips[idx]
            var speed = CGVector(dx: (tip.x - before[idx].x) / step, dy: (tip.y - before[idx].y) / step)
            var aim = current.aims[idx]
            var tall = current.heights[idx]
            var scale = current.scales[idx]
            var face = current.faces[idx]
            var zOrder = current.zOrders[idx]
            var look = current.looks[idx]
            if let lamp, let lc = lamp.cursors.first(where: { $0.id == spec.id }) {
                tip = Show.mix(tip, lc.tip, lampFactor)
                // Clean three-lane fan during the ascent (`t = 21.9..23.4`) so blue, orange, and pink never cross over each other.
                let arc = sin(lampFactor * .pi)
                if arc > 0.001, !isCalm {
                    let lane: CGPoint = switch spec.id {
                    case "blue": CGPoint(x: CGFloat(-74 * arc) * unit, y: 0)
                    case "orange": CGPoint(x: 0, y: CGFloat(24 * arc) * unit)
                    case "pink": CGPoint(x: CGFloat(74 * arc) * unit, y: CGFloat(-10 * arc) * unit)
                    default: .zero
                    }
                    tip = CGPoint(x: tip.x + lane.x, y: tip.y + lane.y)
                }
                speed = CGVector(dx: Show.mix(speed.dx, lc.speed.dx, lampFactor), dy: Show.mix(speed.dy, lc.speed.dy, lampFactor))
                aim = TrioNow.mixAngle(aim, lc.aimDeg, lampFactor)
                tall = CGFloat(Show.mix(Double(tall), Double(lc.tall), lampFactor))
                scale = Show.mix(scale, lc.scale, lampFactor)
                if lampFactor > 0.5 { (face, look) = (lc.face, lc.lookAt) }
                zOrder = Show.mix(zOrder, lc.zOrder, lampFactor)
            }
            let seat = TrioNow.seat(for: spec.id, fallback: idx)
            made.append(TrioCursorNow(
                id: spec.id,
                colour: spec.colour,
                hi: spec.hi,
                deep: spec.deep,
                tip: tip,
                speed: speed,
                aimDeg: aim,
                tall: tall,
                scale: scale,
                face: face,
                lookAt: look,
                alive: alive + seat.phase,
                clickPulse: current.pulses[idx] * (1 - lampFactor),
                ringProgress: current.rings[idx],
                zOrder: zOrder
            ))
        }
        now.cursors = made.sorted { $0.zOrder < $1.zOrder }
        now.spark = lampFactor < 0.5 ? current.spark : nil
        return laughs(now)
    }

    /// In the ring, each one is so many world units from its tip to between its feet.
    static let heroTall = 0.5

    /// The rings on their way: where from, how far they are, and how strong they still are.
    func rings(at time: Double, on stage: ShowStage) -> [(from: CGPoint, far: CGFloat, strong: Double)] {
        rings.filter { $0.at <= time && time < $0.at + $0.takes }.map {
            let gone = (time - $0.at) / $0.takes
            return (spot($0.from, at: time, on: stage), ShowEase.out(gone) * $0.far * stage.unit, $0.strong * pow(1 - gone, 1.4))
        }
    }

    func page(at time: Double, on stage: ShowStage) -> PageNow? {
        guard time >= page.at, time < page.until else { return nil }
        // It swings out where it opens.
        let since = time - page.at
        return PageNow(middle: spot(page.on, at: time, on: stage), size: CGSize(width: page.size[0] * stage.unit, height: page.size[1] * stage.unit),
                       here: Show.open(since: since, left: page.until - time), turn: sin(since * 9) * 6 * exp(-since * 3.6),
                       parts: Dictionary(page.parts.filter { $0.at <= time }.map { ($0.part, min((time - $0.at) / $0.takes, 1)) }, uniquingKeysWith: max))
    }

    /// The lines everybody has drawn so far, each in the colour of whoever drew it.
    func ink(at time: Double, on stage: ShowStage) -> [InkNow] {
        moves.enumerated().compactMap { index, leg in
            guard let ink = leg.ink, leg.at <= time, time < ink.until else { return nil }
            let before = moves[..<index].filter { $0.who == leg.who }[...], left = ink.until - time
            var points = (0...64).map { point(of: leg, after: before, Double($0) / 64, at: time, on: stage) }
            if let into = ink.into {
                let there = spot(into, at: time, on: stage), part = ShowEase.into(1 - left / 0.45)
                points = points.map { Show.mix($0, there, part) }
            }
            return InkNow(who: leg.who, points: points, wide: ink.wide ?? 1, drawn: (leg.ease ?? .glide)((time - leg.at) / leg.takes), seen: min(left / (ink.into == nil ? 0.3 : 0.06), 1))
        }
    }

    /// One smooth spotlight leading the gaze across the film:
    /// - `0.35..5.1` ("This is you."): shaped `LightOn` spotlight over the person's own pointer on their real desktop.
    /// - `5.1..29.9` (hero trio + AIs entering/talking): soft blurred dark backdrop while `ShowLight.metal`'s volumetric beam glides from
    ///   hero -> Claude -> Codex -> Gemini -> Claude/Codex/Gemini talking (`daylightGround` yields cleanly from `15.2` onward).
    /// - `29.9..35.0` (friends drawing across your desktop): wide rounded `LightOn` spotlight reveals the sharp desktop drawing canvas.
    /// - `35.0..44.4` (`Friday dinner` paper card): soft blurred dark backdrop + volumetric spotlight cleanly framing the opaque card.
    /// - `44.9+`: yields cleanly to the 3D hall and waiting ring (`show.json` `soft: 1`).
    func spotlight(at time: Double, on stage: ShowStage) -> SpotlightNow? {
        guard time >= 0.35, time < 44.95 else { return nil }
        let u = stage.unit
        let arrive = ShowEase.glide((time - 0.35) / 1.5)
        let leave = time >= 44.15 ? 1 - ShowEase.glide((time - 44.15) / 0.75) : 1
        let blur = min(max(arrive * leave, 0), 1)
        guard blur > 0.002 else { return nil }

        // Beat 1: Real desktop spotlight under the person's own pointer ("This is you.").
        if time < 5.15 {
            let r = 175 * u
            let frame = CGRect(x: stage.pointer.x - r, y: stage.pointer.y - r, width: r * 2, height: r * 2)
            let fadeOut = time >= 4.4 ? 1 - ShowEase.glide((time - 4.4) / 0.75) : 1
            let cutShade = blur * fadeOut
            return SpotlightNow(frame: cutShade > 0.002 ? frame : nil, corner: Double(r), blur: blur, shade: cutShade, yieldsDaylight: fadeOut)
        }

        // Beat 2: Friends drawing across the person's real desktop (`t = 29.9..35.0`).
        if time >= 29.9, time < 35.0 {
            let pageMid = spot(page.on, at: time, on: stage)
            let w = 780 * u, h = 510 * u
            let frame = CGRect(x: pageMid.x - w / 2, y: pageMid.y - h / 2, width: w, height: h)
            let openIn = ShowEase.glide((time - 29.9) / 0.95)
            let closeOut = time >= 34.2 ? 1 - ShowEase.glide((time - 34.2) / 0.75) : 1
            let cutShade = blur * openIn * closeOut
            return SpotlightNow(frame: cutShade > 0.002 ? frame : nil, corner: Double(68 * u), blur: blur, shade: cutShade, yieldsDaylight: 1)
        }

        // Floating stage beats (`hero`, AIs entering/talking, `Friday dinner` card): softly blur background without exposing harsh white windows.
        let yieldsDaylight: Double
        if time < 15.2 {
            yieldsDaylight = 0
        } else if time < 16.2 {
            yieldsDaylight = ShowEase.glide((time - 15.2) / 1.0)
        } else {
            yieldsDaylight = 1
        }
        return SpotlightNow(frame: nil, blur: blur, shade: 0, yieldsDaylight: yieldsDaylight)
    }

    /// How far the camera is from the person's own screen: 0 is home, 1 is where the hall is seen. Nil: there is no hall now.
    func back(at time: Double) -> Double? {
        guard time >= hall.at, time < hall.until else { return nil }
        let out = ShowEase.swing((time - hall.at) / hall.back), home = ShowEase.glide((time - hall.home) / (hall.until - hall.home - 0.4))
        let drift = min(max((time - hall.at - hall.back) / (hall.home - hall.at - hall.back), 0), 1) * hall.drifts
        return max((out + drift) * (1 - home), 0)
    }
}
