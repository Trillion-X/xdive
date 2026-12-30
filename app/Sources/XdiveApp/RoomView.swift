import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// The room you step back into: your own screens in the middle, everybody else's at their sides, and along the lower edge who has
/// none. It is laid out once. Going somewhere only moves the camera.
struct RoomView: View {
    @ObservedObject private var step: StepBack
    @ObservedObject private var desktops: SurfaceViewerController
    @ObservedObject private var screens: OwnScreens
    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @ObservedObject private var lookStore = PopoverLookStore.shared

    init(_ step: StepBack) { (self.step, desktops, screens) = (step, step.desktops, step.screens) }

    var body: some View {
        GeometryReader { space in
            let room = RoomNow(step, in: space.size), camera = room.camera(at: step.place), shade = step.look.light.shade
            ZStack(alignment: .topLeading) {
                RoomLight(light: step.light, colour: step.look.light.colour, shade: scheme == .dark ? shade.dark : shade.light)
                    .contentShape(Rectangle())
                    .onTapGesture { step.back() }
                    .accessibilityHidden(true)
                everybody(room, from: camera)
                    .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
                    .scaleEffect(camera.scale, anchor: .topLeading)
                    .offset(x: camera.offset.x, y: camera.offset.y)
                    .opacity(step.isBetween ? 0 : 1)
                    .highPriorityGesture(pull(in: room), including: isRoom ? .all : .subviews)
                edges(room).opacity(isRoom ? 1 : 0).allowsHitTesting(isRoom)
                if case .with(let id) = step.place, step.hasArrived, let there = room.others.first(where: { $0.id == id }) {
                    with(there, seen: camera.sees(there.place), in: room)
                }
                if let held = step.held { HeldWindow(held: held, frame: held.frame(step.landing == nil ? step.look.lift.size : step.look.lift.over)) }
            }
            .frame(width: space.size.width, height: space.size.height, alignment: .topLeading)
            .animation(step.spring, value: room.plan)
            .onContinuousHover(coordinateSpace: .global) { phase in
                if case .active(let spot) = phase { step.point(at: spot, in: room) } else { step.point(at: nil, in: room) }
            }
            .onChange(of: room.others.map(\.id)) { _, now in
                // Whoever you are with may go.
                if case .with(let id) = step.place, !now.contains(id) { step.back() }
            }
        }
        .ignoresSafeArea()
        .environment(\.macLook, .current)
    }

    private var isRoom: Bool { step.place == .room }

    private func pull(in room: RoomNow) -> some Gesture {
        DragGesture(minimumDistance: step.look.lift.points, coordinateSpace: .global)
            .onChanged { step.pull(from: $0.startLocation, to: $0.location, in: room) }
            .onEnded { _ in step.letGo(in: room) }
    }

    /// What somebody does, or what became of the window you gave them.
    private func words(_ tile: SurfaceTile) -> String? {
        desktops.handOverWords[HandOverTarget(tile)] ?? desktops.handOverWords[.actor(tile.actor.id)] ?? DesktopWall.doing(tile)
    }

    // MARK: The pictures

    private func everybody(_ room: RoomNow, from camera: RoomCamera) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(room.mine) { one in
                YourPicture(screen: one.screen, step: step, size: one.place.size, isHome: step.place == .home, isAllowed: desktops.screenRecordingGranted, isLit: step.landing == .mine)
                    .offset(x: one.place.minX, y: one.place.minY)
            }
            if let over = step.over {
                RoundedRectangle(cornerRadius: Theme.Radius.segment, style: .continuous).strokeBorder(P.canopy, lineWidth: 2)
                    .frame(width: over.place.width, height: over.place.height)
                    .offset(x: over.place.minX, y: over.place.minY)
                    .allowsHitTesting(false)
            }
            ForEach(room.others) { one in
                // However near you are, a corner is as round as it is in the room.
                SomebodysPicture(tile: one.tile, face: room.face(of: one.tile.actor), status: desktops.status(of: one.tile.actor), words: words(one.tile), step: step, size: one.place.size,
                                 corner: Theme.Radius.card / (step.place == .with(one.id) ? camera.scale : 1), isLit: step.landing == .somebody(HandOverTarget(one.tile)), isRoom: isRoom)
                    .offset(x: one.place.minX, y: one.place.minY)
                    .transition(.opacity.combined(with: .scale(scale: Theme.Motion.surfacePreScaleDialog)))
            }
        }
    }

    /// With somebody: their picture is as sharp as it gets and takes your hands. Under it who it is, and the way back.
    @ViewBuilder private func with(_ there: RoomNow.Other, seen: CGRect, in room: RoomNow) -> some View {
        ZStack {
            if there.tile.shared != nil {
                DesktopPicture(tile: there.tile)
            }
            if there.tile.supportsInputRouting {
                StepInOverlay(send: { step.touch($0, at: $1, $2, on: there.tile) })
                if there.tile.shared != nil {
                    DesktopPicture.shape.strokeBorder(
                        SurfaceCanvasRim.controlRim(dark: scheme == .dark, isHouse: (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID),
                        lineWidth: 1.5
                    )
                    .allowsHitTesting(false)
                }
            }
        }
        .frame(width: seen.width, height: seen.height)
        .offset(x: seen.minX, y: seen.minY)
        HStack(spacing: Theme.Space.s20) {
            ScreenLookTactileButton(title: "Back", symbol: "chevron.left") { step.back() }
            Who(tile: there.tile, face: room.face(of: there.tile.actor), status: desktops.status(of: there.tile.actor), words: desktops.lastInputStatus ?? words(there.tile), step: step)
        }
        .padding(.horizontal, Theme.Space.s24)
        .frame(maxWidth: .infinity).frame(height: step.look.visit.foot)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .transition(.opacity)
    }

    // MARK: Along the edges

    private func edges(_ room: RoomNow) -> some View {
        VStack(spacing: Theme.Space.s16) {
            if !desktops.query.isEmpty {
                Label(desktops.query, systemImage: "magnifyingglass")
                    .font(T.title).foregroundStyle(P.ink)
                    .padding(.horizontal, Theme.Space.s16).padding(.vertical, Theme.Space.s8)
                    .floatingSurface(Capsule())
            }
            Spacer(minLength: 0)
            if room.isEmpty { nobody } else { faces(room) }
            if step.showsKeys, !room.isEmpty { keys }
        }
        .padding(.vertical, Theme.Space.s24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Who works without a screen. Press a face to write to them, or let a window go on it.
    private func faces(_ room: RoomNow) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.s20) {
            ForEach(room.faces) { actor in
                let me = HandOverTarget.actor(actor.id)
                FaceInTheRoom(actor: actor, face: room.face(of: actor), status: desktops.status(of: actor), words: desktops.handOverWords[me] ?? ActiveActors.activityLine(for: actor), step: step, isLit: step.landing == .somebody(me))
            }
            if room.more > 0 {
                Text("+\(room.more)").font(T.headline).foregroundStyle(P.ink2).frame(height: step.look.faces.size)
                    .xdiveTooltip("Type a name")
            }
        }
    }

    @ViewBuilder private var nobody: some View {
        EmptyPlace(desktops.query.isEmpty ? "You’ll see everyone who joins your room here." : "Nobody matches “\(desktops.query)”.",
                   symbol: desktops.query.isEmpty ? "person" : "magnifyingglass",
                   press: desktops.query.isEmpty ? "Back to my screen" : "Clear search", isSmall: true) { step.back() }
        if desktops.query.isEmpty, let add = step.addAnAI {
            ScreenLookTactileButton(title: "Add an AI", variant: .secondary, action: add)
        }
    }

    private var keys: some View {
        HStack(spacing: Theme.Space.s6) {
            Text("Next time hold").font(T.body).foregroundStyle(P.ink2)
            ForEach(StepBack.keys.keyCaps, id: \.self) { Keycap(text: $0, raised: true) }
        }
    }
}

// MARK: - Where everything is

/// Who stands where now. What you point at is found by the same numbers it is drawn with.
@MainActor struct RoomNow {
    struct Mine: Identifiable {
        let screen: OwnScreen, place: CGRect
        nonisolated var id: CGDirectDisplayID { screen.id }
    }
    struct Other: Identifiable {
        let tile: SurfaceTile, place: CGRect
        var id: String { tile.id }
    }

    let plan: RoomPlan
    let mine: [Mine]
    let others: [Other]
    let faces: [ActorSeen]
    /// Who doesn't fit.
    let more: Int
    var isEmpty: Bool { others.isEmpty && faces.isEmpty && more == 0 }
    private let size: CGSize
    private let visit: StepBackLook.Visit
    private let faceKeys: [String: String]

    init(_ step: StepBack, in size: CGSize) {
        // Friends stand next to you, then the AIs' desktops, then their windows.
        let shown = step.desktops.wallTiles(), tiles = shown.filter { $0.shared != nil } + shown.filter { $0.shared == nil }
        let quiet = step.desktops.quietActors(), screens = step.screens.all, row = quiet.isEmpty && !tiles.isEmpty ? 0 : step.look.faces.row
        plan = RoomPlan(room: CGSize(width: size.width, height: size.height - row), mine: screens.map(\.frame), others: tiles.map(Self.shape), step.look.room)
        mine = zip(screens, plan.mine).map { Mine(screen: $0, place: $1) }
        others = zip(plan.order, plan.others).map { Other(tile: tiles[$0], place: $1) }
        faces = Array(quiet.prefix(step.look.faces.most))
        more = plan.more + quiet.count - faces.count
        faceKeys = PopoverView.distinctAvatarKeys(for: quiet + tiles.map(\.actor))
        (self.size, visit) = (size, step.look.visit)
    }

    func face(of actor: ActorSeen) -> String { faceKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor) }

    func camera(at place: StepBack.Place) -> RoomCamera {
        let all = CGRect(origin: .zero, size: size)
        switch place {
        case .home: return mine.first.map { RoomCamera(on: $0.place, within: all) } ?? RoomCamera()
        case .room: return RoomCamera()
        case .with(let id):
            let left = CGRect(x: visit.edge, y: visit.edge, width: size.width - 2 * visit.edge, height: size.height - visit.edge - visit.foot)
            return others.first { $0.id == id }.map { RoomCamera(on: $0.place, within: left) } ?? RoomCamera()
        }
    }

    // MARK: A window you let go

    /// Who gets it here. `from`: the desktop it comes from.
    func landing(at spot: CGPoint, faces places: [String: CGRect], from desktop: String?) -> StepBack.Landing? {
        if let one = others.first(where: { $0.place.contains(spot) }) {
            return one.tile.shared != nil || (desktop != nil && one.tile.desktop?.id == desktop) ? nil : .somebody(HandOverTarget(one.tile))
        }
        if let one = faces.first(where: { places[$0.id]?.contains(spot) == true }) { return .somebody(.actor(one.id)) }
        return desktop != nil && mine.contains { $0.place.contains(spot) } ? .mine : nil
    }

    /// Where it comes to stand there: in the middle, as big as it will be.
    func place(for it: StepBack.Stands, at there: StepBack.Landing, faces places: [String: CGRect]) -> CGRect? {
        var whole: CGRect?, wide = it.window.frame.width
        switch there {
        case .mine: (whole, wide) = (mine.first?.place, mine.first?.screen.frame.width ?? wide)
        case .somebody(let who):
            if let one = others.first(where: { HandOverTarget($0.tile) == who }) {
                (whole, wide) = (one.place, CGFloat(one.tile.bounds.widthPt))
            } else if case .actor(let id) = who {
                whole = places[id]
            }
        }
        guard let whole, wide > 0 else { return nil }
        let size = min(whole.width / wide, whole.width / max(1, it.window.frame.width), whole.height / max(1, it.window.frame.height))
        let (width, height) = (it.window.frame.width * size, it.window.frame.height * size)
        return CGRect(x: whole.midX - width / 2, y: whole.midY - height / 2, width: width, height: height)
    }

    /// How wide a picture is for its height.
    private static func shape(of tile: SurfaceTile) -> CGFloat {
        let size = tile.frameImage.map { CGSize(width: $0.width, height: $0.height) } ?? tile.shared?.size ?? CGSize(width: tile.bounds.widthPt, height: tile.bounds.heightPt)
        return size.width / max(1, size.height)
    }
}

// MARK: - The parts

/// The light in the room is the light of your own screen.
private struct RoomLight: View {
    let light: CGImage?
    let colour: Double
    let shade: Double

    var body: some View {
        ZStack {
            P.surfaceBase
            if let light { Image(decorative: light, scale: 1).resizable().interpolation(.high).saturation(colour).transition(.opacity) }
            P.surfaceBase.opacity(shade)
        }
    }
}

/// One of your own screens. Press it, and you are home, at the window you pressed.
private struct YourPicture: View {
    @ObservedObject var screen: OwnScreen
    let step: StepBack
    let size: CGSize
    let isHome: Bool
    let isAllowed: Bool
    let isLit: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: isHome ? 0 : step.look.corner, style: .continuous)
        Button {
            step.goHome(to: step.over?.window)
            if !isAllowed { PermissionsModel.open("Privacy_ScreenCapture") }
        } label: {
            ZStack {
                P.surfaceSunken
                if screen.isSeen {
                    // At home a cursor is as big as on the screen itself.
                    OwnScreenPicture(screen, cursors: step.overlay.cursors, marks: step.overlay.marks, figure: isHome ? size.width / max(1, screen.frame.width) : step.look.cursor)
                } else if !isAllowed {
                    Text("Allow Screen Recording to see your screen here").font(T.headline).foregroundStyle(P.ink2).multilineTextAlignment(.center).padding(Theme.Space.s24)
                }
            }
            .frame(width: size.width, height: size.height)
            .clipShape(shape)
            .overlay { shape.strokeBorder(isLit ? P.canopy : P.hairline, lineWidth: isHome ? 0 : isLit ? 3 : 1) }
            .contentShape(shape)
        }
        .buttonStyle(TactilePressStyle())
        .shadow(color: .black.opacity(isHome ? 0 : 0.32), radius: 34, y: 16)
        .accessibilityLabel("Your screen")
        .accessibilityHint("Goes back to it")
    }
}

/// An AI's desktop or window, or a friend's screen. Press the picture and you are there; press the face to write to them.
private struct SomebodysPicture: View {
    let tile: SurfaceTile
    let face: String
    let status: ActorAvatarStatus
    let words: String?
    let step: StepBack
    let size: CGSize
    let corner: CGFloat
    /// The window in your hand lands here.
    let isLit: Bool
    let isRoom: Bool

    @ViewState private var isUnder = false

    var body: some View {
        let isUp = isRoom && (isUnder || isLit), shape = RoundedRectangle(cornerRadius: corner, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            Button { step.go(to: .picture(tile.id)) } label: {
                DesktopPicture(tile: tile, cursors: step.overlay.cursors, corner: corner)
                    .allowsHitTesting(false)
                    .frame(width: size.width, height: size.height)
                    .overlay { shape.strokeBorder(isUp ? P.canopy : P.hairline, lineWidth: !isRoom ? 0 : isLit ? 3 : isUp ? 2 : 1) }
                    .contentShape(shape)
            }
            .buttonStyle(TactilePressStyle())
            .shadow(color: .black.opacity(isUp ? 0.34 : 0.22), radius: isUp ? 30 : 18, y: isUp ? 14 : 8)
            .scaleEffect(isUp ? 1.03 : 1)
            .onHover { over in
                isUnder = over
                if over { step.under = .picture(tile.id) } else if step.under == .picture(tile.id) { step.under = nil }
            }
            .accessibilityLabel([tile.title, DesktopWall.says(status), words ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))

            Who(tile: tile, face: face, status: status, words: words, step: step).opacity(isRoom ? 1 : 0)
        }
        .frame(width: size.width, alignment: .topLeading)
        .zIndex(isUp ? 1 : 0)
        .animation(Theme.Motion.snappy, value: isUp)
    }
}

/// Who it is, and what they do. Press it to write to them.
private struct Who: View {
    let tile: SurfaceTile
    let face: String
    let status: ActorAvatarStatus
    let words: String?
    let step: StepBack

    @ViewState private var at = CGRect.zero

    var body: some View {
        let name = Text(tile.title).font(T.headline).foregroundStyle(P.ink).lineLimit(1)
        Button { step.talk(to: tile.actor, at: at) } label: {
            HStack(spacing: Theme.Space.s8) {
                ActorIdentityStack(actorId: face, size: 22, status: status, speechLevel: tile.actor.speaking ? 0.5 : 0, provider: ActiveActors.provider(for: tile.actor))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.s8) {
                        name
                        if let words { Text(words).font(T.callout).foregroundStyle(P.ink2).lineLimit(1) }
                    }
                    if let words { Text(words).font(T.callout).foregroundStyle(P.ink).lineLimit(1) } else { name }
                }
            }
            .frame(height: step.look.room.words)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .disabled(tile.shared != nil)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { at = $0 }
        .accessibilityLabel("Write to \(ActiveActors.shortName(for: tile.actor.name))")
        .accessibilityHidden(tile.shared != nil)
    }
}

private struct FaceInTheRoom: View {
    let actor: ActorSeen
    let face: String
    let status: ActorAvatarStatus
    let words: String?
    let step: StepBack
    let isLit: Bool

    @ViewState private var isUnder = false

    private var at: CGRect { step.faces[actor.id] ?? .zero }

    var body: some View {
        let name = ActiveActors.shortName(for: actor.name), isUp = isUnder || isLit
        Button { step.talk(to: actor, at: at) } label: {
            VStack(spacing: Theme.Space.s6) {
                ActorIdentityStack(actorId: face, size: step.look.faces.size, status: status, speechLevel: actor.speaking ? 0.5 : 0, provider: ActiveActors.provider(for: actor))
                Text(words ?? name).font(T.callout).foregroundStyle(isUp ? P.ink : P.ink2).lineLimit(1)
            }
            .contentShape(Rectangle())
            .scaleEffect(isUp ? 1.12 : 1, anchor: .bottom)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { over in
            isUnder = over
            if over { step.under = .face(actor, at) } else if case .face(actor, _) = step.under { step.under = nil }
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { step.faces[actor.id] = $0 }
        .onDisappear { step.faces[actor.id] = nil }
        .animation(Theme.Motion.snappy, value: isUp)
        .accessibilityLabel("\(name), \(DesktopWall.says(status))")
    }
}

/// The window in your hand.
private struct HeldWindow: View {
    let held: StepBack.Held
    let frame: CGRect

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.segment, style: .continuous)
        ZStack {
            P.surfaceSunken
            if let picture = held.picture { Image(decorative: picture, scale: 1).resizable().interpolation(.high) }
        }
        .clipShape(shape)
        .overlay { shape.strokeBorder(P.hairline, lineWidth: 1) }
        .shadow(color: .black.opacity(held.goes == nil ? 0.4 : 0), radius: 26, y: 14)
        .opacity(held.isGiven ? 0 : 1)
        .frame(width: frame.width, height: frame.height)
        .offset(x: frame.minX, y: frame.minY)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
