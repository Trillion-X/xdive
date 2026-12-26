import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - What stands where

/// One computer on the wall, with every desktop and window an AI has on it.
struct WallColumn: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
    var tiles: [SurfaceTile]
}

enum DesktopWall {
    static let gap: CGFloat = 24
    static let smallestTile: CGFloat = 230

    /// One column for each computer, this one first, the others by name.
    static func columns(_ tiles: [SurfaceTile]) -> [WallColumn] {
        var found: [String: WallColumn] = [:]
        for tile in tiles {
            found[tile.computerID, default: WallColumn(id: tile.computerID, title: title(tile), symbol: symbol(tile), tiles: [])].tiles.append(tile)
        }
        let here = found.removeValue(forKey: AIDesktop.thisComputer).map { [$0] } ?? []
        return here + found.values.sorted { ($0.title.lowercased(), $0.id) < ($1.title.lowercased(), $1.id) }
    }

    private static func title(_ tile: SurfaceTile) -> String {
        tile.computerID == AIDesktop.thisComputer ? "This Mac" : tile.computerID
    }

    private static func symbol(_ tile: SurfaceTile) -> String {
        tile.computerID == AIDesktop.thisComputer ? "laptopcomputer" : "desktopcomputer"
    }

    /// How many pictures stand side by side under each computer. Everyone gets one; the rest go where the pictures are most stacked.
    static func widths(_ counts: [Int], slots: Int) -> [Int] {
        var wide = counts.map { _ in 1 }
        for _ in 0..<max(0, slots - counts.count) {
            let stacked = counts.indices.filter { wide[$0] < counts[$0] }
            guard let next = stacked.max(by: { Double(counts[$0]) / Double(wide[$0]) < Double(counts[$1]) / Double(wide[$1]) }) else { break }
            wide[next] += 1
        }
        return wide
    }

    /// Every word typed has to be somewhere in what a person can see about it.
    static func matches(_ query: String, _ seen: [String]) -> Bool {
        let all = seen.joined(separator: " ").lowercased()
        return query.lowercased().split(separator: " ").allSatisfy(all.contains)
    }

    static func words(for tile: SurfaceTile, status: ActorAvatarStatus) -> [String] {
        [tile.title, tile.actor.name, tile.actor.working_on ?? "", title(tile), asked(status)]
    }

    /// A person looking for these types it their own way.
    static func asked(_ status: ActorAvatarStatus) -> String {
        status == .needsYou ? "needs you needs me waiting for me" : says(status)
    }

    static func says(_ status: ActorAvatarStatus) -> String {
        switch status {
        case .speaking: return "speaking"
        case .needsYou: return "needs you"
        case .working: return "working"
        case .idle: return "resting"
        }
    }

    /// What it is doing, in a few words. Nil when there is nothing true to say.
    static func doing(_ tile: SurfaceTile) -> String? {
        if case .failed(let why) = tile.desktop?.state { return why }
        if let activity = ActiveActors.activityLine(for: tile.actor) { return activity }
        let work = tile.actor.working_on?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return work.isEmpty || work == tile.title ? nil : work
    }
}

// MARK: - The wall

struct DesktopWallView: View {
    @ObservedObject var controller: SurfaceViewerController
    let avatarKeys: [String: String]
    let status: (ActorSeen) -> ActorAvatarStatus

    var body: some View {
        let columns = DesktopWall.columns(controller.wallTiles())
        let quiet = controller.quietActors()
        GeometryReader { room in
            let wide = room.size.width - 2 * DesktopWall.gap
            let slots = max(1, Int((wide + DesktopWall.gap) / (DesktopWall.smallestTile + DesktopWall.gap)))
            let widths = DesktopWall.widths(columns.map(\.tiles.count), slots: slots)
            let total = max(1, widths.reduce(0, +))
            // Three across is as big as a picture gets, so one desktop alone doesn't fill the window.
            let tile = min(max(DesktopWall.smallestTile, (wide + DesktopWall.gap) / CGFloat(total) - DesktopWall.gap), 420)
            ScrollView([.vertical, total > slots ? .horizontal : []]) {
                VStack(alignment: .leading, spacing: DesktopWall.gap) {
                    HStack(alignment: .top, spacing: DesktopWall.gap) {
                        ForEach(Array(zip(columns, widths)), id: \.0.id) { column, count in
                            DesktopColumnView(column: column, across: count, tileWidth: tile, controller: controller, avatarKeys: avatarKeys, status: status)
                        }
                    }
                    if !quiet.isEmpty { quietRow(quiet) }
                }
                .padding(.horizontal, DesktopWall.gap)
                .padding(.vertical, Theme.Space.s16)
                .frame(minWidth: room.size.width, alignment: .topLeading)
            }
            .overlay { if columns.isEmpty { nothingHere(nobody: quiet.isEmpty) } }
        }
    }

    /// AIs that work without a screen. Click one to talk to it, or to give it a desktop.
    private func quietRow(_ actors: [ActorSeen]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: Theme.Space.s8, alignment: .leading)], alignment: .leading, spacing: Theme.Space.s4) {
            ForEach(actors) { actor in
                let name = ActiveActors.shortName(for: actor.name)
                Button { controller.focusActor(actor) } label: {
                    HStack(spacing: Theme.Space.s8) {
                        ActorIdentityStack(actorId: avatarKeys[actor.id] ?? actor.id, size: 20, status: status(actor), provider: ActiveActors.provider(for: actor))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name).font(T.callout).foregroundStyle(P.ink2).lineLimit(1)
                            if let line = ActiveActors.activityLine(for: actor) { Text(line).font(T.caption).foregroundStyle(P.ink).lineLimit(2) }
                        }
                    }
                    .padding(.vertical, Theme.Space.s4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(TactilePressStyle())
                .accessibilityLabel("\(name), \(DesktopWall.says(status(actor)))")
            }
        }
    }

    @ViewBuilder
    private func nothingHere(nobody: Bool) -> some View {
        if !controller.query.isEmpty {
            if nobody { EmptyPlace("Nothing matches “\(controller.query)”", symbol: "magnifyingglass") }
        } else {
            EmptyPlace(controller.showsOnlyFriends ? "Nobody shares a screen now" : nobody ? "No AI is here yet" : "Nobody has a desktop yet", symbol: "macwindow",
                       press: controller.canOpenDesktops ? "New desktop" : nil) { controller.makingNew = true }
        }
    }
}

private struct DesktopColumnView: View {
    let column: WallColumn
    let across: Int
    let tileWidth: CGFloat
    @ObservedObject var controller: SurfaceViewerController
    let avatarKeys: [String: String]
    let status: (ActorSeen) -> ActorAvatarStatus

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            Label(column.title, systemImage: column.symbol)
                .font(T.title)
                .foregroundStyle(P.ink)
                .lineLimit(1)
            LazyVGrid(columns: Array(repeating: GridItem(.fixed(tileWidth), spacing: DesktopWall.gap, alignment: .top), count: across), alignment: .leading, spacing: Theme.Space.s20) {
                ForEach(column.tiles) { tile in
                    let target = HandOverTarget(tile)
                    DesktopTileView(tile: tile, avatarKey: avatarKeys[tile.actor.id] ?? tile.actor.id, status: status(tile.actor),
                                    lit: controller.landing == target, words: controller.handOverWords[target], cursors: controller.cursors) { controller.focusTile(tile) }
                        .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { controller.wallPlaces[tile.id] = $0 }
                        .onAppear { controller.setSeen(true, tile) }
                        .onDisappear {
                            controller.setSeen(false, tile)
                            controller.wallPlaces[tile.id] = nil
                        }
                        .transition(.opacity.combined(with: .scale(scale: Theme.Motion.surfacePreScaleDialog)))
                }
            }
        }
        .frame(width: CGFloat(across) * (tileWidth + DesktopWall.gap) - DesktopWall.gap, alignment: .leading)
    }
}

/// The picture is the information. Under it: who, and what they're doing.
private struct DesktopTileView: View {
    let tile: SurfaceTile
    let avatarKey: String
    let status: ActorAvatarStatus
    /// The app the person is carrying lands here.
    var lit = false
    var words: String?
    var cursors: LiveCursors?
    let open: () -> Void

    @ViewState private var hovered = false

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                DesktopPicture(tile: tile, cursors: cursors)
                    .allowsHitTesting(false)
                    .aspectRatio(1.6, contentMode: .fit)
                    .landingRing(lit)
                    .overlay { if hovered { DesktopPicture.shape.strokeBorder(P.hairlineStrong, lineWidth: 1) } }
                HStack(spacing: Theme.Space.s8) {
                    ActorIdentityStack(actorId: avatarKey, size: 20, status: status, speechLevel: tile.actor.speaking ? 0.5 : 0, provider: ActiveActors.provider(for: tile.actor))
                    Text(tile.title).font(T.headline).foregroundStyle(P.ink).lineLimit(1).layoutPriority(1)
                    if let doing = words ?? DesktopWall.doing(tile) {
                        Text(doing).font(T.callout).foregroundStyle(P.ink2).lineLimit(2).layoutPriority(2)
                    }
                    Spacer(minLength: 0)
                }
            }
            .contentShape(Rectangle())
            .scaleEffect(lit ? 1.03 : 1)
        }
        .buttonStyle(TactilePressStyle())
        .onHover { hovered = $0 }
        .animation(Theme.Motion.snappy, value: hovered)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([tile.title, DesktopWall.says(status), DesktopWall.doing(tile) ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
        .accessibilityAddTraits(.isButton)
    }
}

/// The live picture, or what stands in its place until there is one.
struct DesktopPicture: View {
    let tile: SurfaceTile
    /// Everybody's cursors, to see each AI at work on its desktop.
    var cursors: LiveCursors?
    var corner = Theme.Radius.card
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous) }

    var body: some View {
        ZStack {
            P.surfaceSunken
            if let shared = tile.shared {
                AnyPicture(make: shared.view).id(shared.id)
            } else if let image = tile.frameImage {
                Image(decorative: image, scale: 1).resizable().interpolation(.high).aspectRatio(contentMode: .fit)
                    .overlay {
                        if let cursors, let displayID = tile.displayID, tile.desktop != nil {
                            CursorsOnPicture(cursors: cursors, screen: CGDisplayBounds(displayID))
                        }
                    }
            } else if case .failed = tile.desktop?.state {
                Image(systemName: "exclamationmark.triangle").font(T.display).foregroundStyle(P.hold)
            } else if tile.desktop?.state == .starting || tile.feedState.status == .waitingForFirstFrame {
                WaitRing()
            } else if case .noAttachedSurface(let why) = tile.feedState.status {
                Text(why).font(T.callout).foregroundStyle(P.ink3).multilineTextAlignment(.center).padding(Theme.Space.s16)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

/// Whatever view somebody hands in. It fills the room there is, and never asks for its own size.
private struct AnyPicture: NSViewRepresentable {
    let make: @MainActor () -> NSView
    func makeNSView(context: Context) -> NSView {
        let room = NSView(), view = make()
        view.translatesAutoresizingMaskIntoConstraints = true
        view.frame = room.bounds
        view.autoresizingMask = [.width, .height]
        room.addSubview(view)
        room.clipsToBounds = true
        return room
    }
    func updateNSView(_ view: NSView, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }
}

// MARK: - New

/// A name, and whose it is. Which computer is asked once there is more than one to choose from.
struct NewDesktopCard: View {
    let actors: [ActorSeen]
    let avatarKeys: [String: String]
    /// Whose it is when the person just presses Create.
    var suggested: String?
    let create: (_ name: String, _ owner: ActorSeen?) -> Void
    let cancel: () -> Void

    @ViewState private var name = ""
    @ViewState private var ownerID: String?

    private var owner: ActorSeen? { actors.first { $0.id == ownerID } }
    private var finalName: String {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? owner.map { ActiveActors.shortName(for: $0.name) } ?? "Desktop" : typed
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.popover, style: .continuous)
        VStack(alignment: .leading, spacing: Theme.Space.s16) {
            Text("New desktop").font(T.title).foregroundStyle(P.ink)
            ScreenLookTextField(placeholder: finalName, text: $name) { create(finalName, owner) }
                .accessibilityLabel("Name")
            if !actors.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    Text("Who works on it").font(T.label).foregroundStyle(P.ink2)
                    ScrollView {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 88), spacing: Theme.Space.s8)], spacing: Theme.Space.s8) {
                            ForEach(actors, content: choice)
                        }
                    }
                    .frame(maxHeight: 200)
                    .fixedSize(horizontal: false, vertical: actors.count <= 8)
                }
            }
            HStack(spacing: Theme.Space.s8) {
                Spacer()
                ScreenLookTactileButton(title: "Cancel", action: cancel).keyboardShortcut(.cancelAction)
                ScreenLookTactileButton(title: "Create", variant: .primary) { create(finalName, owner) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(Theme.Space.s20)
        .frame(width: 420)
        .background(shape.fill(P.surfaceRaised))
        .overlay(shape.strokeBorder(P.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.28), radius: 30, y: 12)
        .onAppear { ownerID = suggested }
    }

    private func choice(_ actor: ActorSeen) -> some View {
        let short = ActiveActors.shortName(for: actor.name), chosen = ownerID == actor.id
        return Button { ownerID = chosen ? nil : actor.id } label: {
            VStack(spacing: Theme.Space.s6) {
                ActorIdentityStack(actorId: avatarKeys[actor.id] ?? actor.id, size: 32, status: .idle, provider: ActiveActors.provider(for: actor))
                Text(short).font(T.callout).foregroundStyle(chosen ? P.ink : P.ink2).lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, Theme.Space.s8)
            .glassControlFace(active: chosen, cornerRadius: Theme.Radius.button)
            .overlay { RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).strokeBorder(chosen ? P.canopy : .clear, lineWidth: 1.5) }
        }
        .buttonStyle(TactilePressStyle())
        .accessibilityLabel(short)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
