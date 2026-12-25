// tools/screen-look/do-work/swift/Sources/ScreenLookMacChrome/Parts/FaceTile.swift
//
// PURPOSE
//   A person or an AI as one round face: their own picture, or the living face their id always gives (LivingFace), a ring
//   that says what they do now, and the logo of where they are from at the lower right, cut out of the face.
//   Every number, colour, ring and mood is a row (read-data/mac-look/face.json).
//
// NON-NEGOTIABLE INVARIANTS
//   1. No state and no company is named here. A state word is looked up in the rows; one with no row draws the face at rest.
//   2. The state is the ring and the mood. There is no floating dot.
//   3. The gap around the logo is cut out of the face, so the real surface under it shows.

import SwiftUI

public struct FaceTileLook: LookRows {
    public static var key: String { "face" }

    public struct Shadow: Codable, Sendable, Equatable {
        public var radius: Double
        public var y: Double
        public var colour: LookColour
    }

    public struct Logo: Codable, Sendable, Equatable {
        public var ratio: Double
        public var minimum: Double
        /// The gap between the face and the logo, in points.
        public var cut: Double
        /// How far the logo hangs over the face's edge, as a part of the face's size.
        public var offset: Double
        /// How much of its round ground the logo fills.
        public var fills: Double
        public var ground: LookColour
        /// The colour of a logo that has one colour only.
        public var ink: LookColour
        public var edge: LookColour
        public var edgeWidth: Double
        public var shadow: Shadow
    }

    /// A place or a program as its logo on a tile (PlaceMark), with a dot for how it goes there.
    public struct Place: Codable, Sendable, Equatable {
        /// How much of the tile the logo fills.
        public var fills: Double
        /// The dot's size as a part of the tile's, never under dotMinimum.
        public var dot: Double
        public var dotMinimum: Double
        /// The gap between the tile and the dot, in points.
        public var cut: Double
        /// How far the dot hangs over the tile's edge, as a part of the tile's size.
        public var offset: Double
    }

    public struct Ring: Codable, Sendable, Equatable {
        public var colour: LookColour
        public var width: Double
        /// An arc runs around over a pale ring: somebody is at it now.
        public var turns: Bool
    }

    public struct State: Codable, Sendable, Equatable {
        public var mood: String
        public var lively: Bool
        public var ring: Ring?
    }

    public var size: Double
    public var logo: Logo
    public var place: Place
    /// Between the ring and the face.
    public var ringGap: Double
    public var turnSeconds: Double
    /// The part of the ring the running arc covers.
    public var turnArc: Double
    public var trackOpacity: Double
    public var rest: State
    public var states: [String: State]
    public var moods: [String: LivingFaceMood]

    public func state(_ word: String?) -> State {
        word.flatMap { states[$0] } ?? rest
    }

    public func mood(_ word: String) -> LivingFaceMood {
        moods[word] ?? .calm
    }
}

public struct FaceTile: View {
    public enum Face {
        /// The living face this id always gives.
        case living(id: String)
        /// Their own picture.
        case picture(Image)
        /// The app's own face for them, drawn at the size it is given.
        case own((CGFloat) -> AnyView)
    }

    public var face: Face
    /// What they do now, as a word of the rows (`working`, `needs-you` ...). Nil: at rest, no ring.
    public var doing: String?
    public var logo: LogoMark?
    /// The whole tile's size, ring included. Nil uses the rows' size.
    public var size: CGFloat?

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(_ face: Face, doing: String? = nil, logo: LogoMark? = nil, size: CGFloat? = nil) {
        self.face = face
        self.doing = doing
        self.logo = logo
        self.size = size
    }

    public var body: some View {
        let rows = look.rows(FaceTileLook.self)
        let side = size ?? CGFloat(rows.size)
        let state = rows.state(doing)
        let mark = max(CGFloat(rows.logo.minimum), (side * CGFloat(rows.logo.ratio)).rounded())
        let hang = side * CGFloat(rows.logo.offset)
        ZStack {
            portrait(rows, state: state)
                .padding(state.ring.map { CGFloat($0.width + rows.ringGap) } ?? 0)
            if let ring = state.ring {
                FaceRing(ring: ring, rows: rows)
            }
        }
        .frame(width: side, height: side)
        .mask {
            if logo == nil {
                Rectangle().padding(-4)
            } else {
                CornerCut(centre: side + hang - mark / 2, radius: mark / 2 + CGFloat(rows.logo.cut)).fill(style: FillStyle(eoFill: true))
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if let logo {
                medallion(logo, rows: rows.logo, side: mark).offset(x: hang, y: hang)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func portrait(_ rows: FaceTileLook, state: FaceTileLook.State) -> some View {
        switch face {
        case .living(let id):
            LivingFace(id: id, mood: rows.mood(state.mood), lively: state.lively, hasRing: state.ring != nil)
        case .picture(let picture):
            picture.resizable().scaledToFill().clipShape(Circle())
        case .own(let draw):
            GeometryReader { space in draw(min(space.size.width, space.size.height)) }
        }
    }

    private func medallion(_ logo: LogoMark, rows: FaceTileLook.Logo, side: CGFloat) -> some View {
        ZStack {
            Circle().fill(look.colour(rows.ground, scheme: scheme))
                .shadow(color: look.colour(rows.shadow.colour, scheme: scheme), radius: CGFloat(rows.shadow.radius), y: CGFloat(rows.shadow.y))
            logo.image
                .resizable()
                .renderingMode(logo.oneColour ? .template : .original)
                .scaledToFit()
                .foregroundStyle(look.colour(rows.ink, scheme: scheme))
                .frame(width: side * CGFloat(rows.fills), height: side * CGFloat(rows.fills))
            Circle().strokeBorder(look.colour(rows.edge, scheme: scheme), lineWidth: CGFloat(rows.edgeWidth))
        }
        .frame(width: side, height: side)
    }
}

/// The ring around a face: whole, or an arc that runs around over a pale one while somebody is at it.
private struct FaceRing: View {
    let ring: FaceTileLook.Ring
    let rows: FaceTileLook

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.livingFaceStill) private var still

    var body: some View {
        let colour = look.colour(ring.colour, scheme: scheme)
        let width = CGFloat(ring.width)
        if ring.turns {
            Circle().strokeBorder(colour.opacity(rows.trackOpacity), lineWidth: width)
            if reduceMotion || still {
                Circle()
                    .inset(by: width / 2)
                    .trim(from: 0, to: rows.turnArc)
                    .stroke(
                        AngularGradient(colors: [colour.opacity(0), colour], center: .center, startAngle: .zero, endAngle: .degrees(360 * rows.turnArc)),
                        style: StrokeStyle(lineWidth: width, lineCap: .round)
                    )
            } else {
                TurningRing(stops: [.init(colour.opacity(0), at: 0), .init(colour, at: rows.turnArc)], width: width, arc: rows.turnArc, secondsATurn: rows.turnSeconds)
            }
        } else {
            Circle().strokeBorder(colour, lineWidth: width)
        }
    }
}

/// Everything but a round hole near the lower right corner.
struct CornerCut: Shape {
    let centre: CGFloat
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect.insetBy(dx: -4, dy: -4))
        path.addEllipse(in: CGRect(x: rect.minX + centre - radius, y: rect.minY + centre - radius, width: radius * 2, height: radius * 2))
        return path
    }
}
