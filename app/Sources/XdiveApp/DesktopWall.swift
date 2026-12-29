import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Who works where

/// The side the person looks from. Each of them says both: who it is, and on which computer.
enum WallOrder: String, CaseIterable {
    case everyone, computers
    var title: String { self == .everyone ? "Everyone" : "Computers" }
}

/// One place on the wall: a screen, or somebody at work who has none.
struct WallSpot: Identifiable, Equatable {
    let tile: SurfaceTile
    /// Under a computer: everybody who works there.
    var people: [ActorSeen] = []
    /// Beside a name: where that is.
    var on: [String] = []
    var id: String { tile.id }
}

/// Everything on the wall. Screens stand above, and below them who works without one.
struct Wall: Equatable {
    var screens: [WallSpot] = []
    var rest: [WallSpot] = []
    /// There are more than stand here.
    var isMore = false
    var all: [WallSpot] { screens + rest }

    init(_ spots: [WallSpot] = [], most: Int = .max) {
        let here = spots.prefix(most)
        (screens, rest, isMore) = (here.filter(\.tile.hasScreen), here.filter { !$0.tile.hasScreen }, spots.count > here.count)
    }
}

enum DesktopWall {
    /// "Nova on this Mac", or only the computer when it is looked at from there.
    static func name(_ spot: WallSpot, from side: WallOrder) -> (first: String, place: String?) {
        let tile = spot.tile
        guard side == .everyone else { return (tile.desktop?.name ?? (tile.computerID == AIDesktop.thisComputer ? "This Mac" : tile.computerID), nil) }
        // The person is one of them: this Mac's own screen is theirs.
        if tile.isComputer, tile.computerID == AIDesktop.thisComputer { return ("You", "on this Mac") }
        let who = (tile.isComputer ? spot.people : [tile.actor]).map { ActiveActors.shortName(for: $0.name) }
        // Beyond three nobody reads every name here, and where they are would no longer fit.
        return (list(who.count > 3 ? who.prefix(2) + ["\(who.count - 2) others"] : who), spot.on.isEmpty ? nil : "on " + list(spot.on))
    }

    static func list(_ names: [String]) -> String {
        guard names.count > 1, let last = names.last else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }

    static func symbol(_ tile: SurfaceTile) -> String {
        if tile.desktop != nil { return "macwindow" }
        if tile.computerID == AIDesktop.thisComputer { return "laptopcomputer" }
        return tile.hasScreen ? "desktopcomputer" : "server.rack"
    }

    /// Every word typed has to be somewhere in what a person can see about it.
    static func matches(_ query: String, _ seen: [String]) -> Bool {
        let all = seen.joined(separator: " ").lowercased()
        return query.lowercased().split(separator: " ").allSatisfy(all.contains)
    }

    static func words(for spot: WallSpot, from side: WallOrder, status: (ActorSeen) -> ActorAvatarStatus) -> [String] {
        let tile = spot.tile, called = name(spot, from: side)
        let everybody = (tile.isComputer ? [] : [tile.actor]) + spot.people
        let seen = [called.first, called.place ?? "", tile.title] + everybody.flatMap { [$0.name, $0.working_on ?? "", ActiveActors.activityLine(for: $0) ?? "", asked(status($0))] }
        guard tile.isComputer, let computer = tile.computer else { return seen }
        let does = computer.isAtWork ? "working" : computer.state == .answers ? "resting idle" : ""
        return seen + [state(computer) ?? "", does] + (computer.last?.jobs.map(\.what) ?? []) + (computer.last?.programs.map(\.name) ?? [])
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
        let work = ActiveActors.plainActivity(tile.actor.working_on) ?? ""
        return work.isEmpty || work == tile.title ? nil : work
    }

    /// What stands under the name. One at work says it themselves; with several of them only the computer has something to say.
    static func says(_ spot: WallSpot, from side: WallOrder) -> String? {
        guard spot.tile.isComputer, let computer = spot.tile.computer else { return side == .everyone ? doing(spot.tile) : nil }
        if side == .everyone, computer.state == .answers, spot.people.count == 1 { return doing(.fromLocal(actor: spot.people[0], feedState: nil, frame: nil, attachment: nil)) }
        return state(computer, peopled: !spot.people.isEmpty)
    }

    /// Canonical surface key shared by Wall thumbnails, Computer View, and Actor View so drawings
    /// made on "Crokon on Mac 2" and "Mac 2" stay visibly pinned on the same surface.
    static func annotationKey(for tile: SurfaceTile) -> String {
        if let computer = tile.computer { return "computer:\(computer.id)" }
        if let desktop = tile.desktop { return "desktop:\(desktop.id)" }
        if let shared = tile.shared { return "shared:\(shared.id)" }
        return tile.id
    }

    /// True only when a job title is clean human English (never a script filename, path, PID, tool ID, or raw error code).
    static func isPlainHumanJobTitle(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 3, trimmed.contains(" ") else { return false }
        let lower = trimmed.lowercased()
        let bannedFragments = ["/", "\\", ".sh", ".py", ".js", ".mjs", ".ts", ".rs", ".swift", "_", "::", "fail ", "error:", "stderr", "exit ", "pid=", "pid "]
        if bannedFragments.contains(where: { lower.contains($0) }) { return false }
        return true
    }

    /// Calm, plain-English summary for Computer View's right rail — guarantees raw terminal logs,
    /// file paths, shell scripts, PIDs, tool names, and exit codes never leak into the human summary.
    static func humanComputerSummary(_ computer: ComputerNow) -> (headline: String, detail: String?, hasRawDetails: Bool) {
        let hasRaw = computer.last.map { !$0.jobs.isEmpty || !$0.programs.isEmpty || !$0.ready.isEmpty } == true
        if computer.entry.isThisMac {
            return ("This Mac", "Your live desktop", hasRaw)
        }
        guard computer.state != .asking else { return ("Checking in…", nil, false) }
        guard let last = computer.last else { return ("Not answering right now", nil, false) }
        guard computer.state == .answers else {
            return ("No answer since \(last.at.formatted(date: .omitted, time: .shortened))", nil, hasRaw)
        }
        if let plainJob = last.jobs.first(where: { isPlainHumanJobTitle($0.what) }) {
            let duration = plainJob.seconds.map { "Running for \(time($0))" }
            return (plainJob.what, duration, hasRaw)
        }
        if let anyJob = last.jobs.first {
            let headline = last.jobs.count == 1 ? "Working on a task" : "Working on \(last.jobs.count) tasks"
            let duration = anyJob.seconds.map { "Running for \(time($0))" }
            return (headline, duration, hasRaw)
        }
        if !last.programs.isEmpty {
            let count = last.programs.count
            let headline = count == 1 ? "1 app open" : "\(count) apps open"
            let longest = last.programs.map(\.seconds).max().map { "Active for \(time($0))" }
            return (headline, longest, hasRaw)
        }
        return ("Nothing running right now", nil, hasRaw)
    }

    /// What stands under a computer's name. Nil when the names of those who work there say it all.
    static func state(_ computer: ComputerNow, peopled: Bool = false) -> String? {
        if computer.entry.isThisMac { return nil }
        guard computer.state != .asking else { return "Asking…" }
        guard let last = computer.last else { return "It doesn't answer" }
        guard computer.state == .answers else { return "No answer since \(last.at.formatted(date: .omitted, time: .shortened))" }
        // The name of a file or raw log line tells a person nothing. Only plain human words stand here.
        if let job = last.jobs.first(where: { isPlainHumanJobTitle($0.what) }) { return [job.what, job.seconds.map(time)].compactMap { $0 }.joined(separator: ", ") }
        return peopled ? nil : computer.isAtWork ? "At work" : "Nothing to do right now"
    }

    static func time(_ seconds: Double) -> String {
        let minutes = Int(min(max(seconds, 0), 1e9) / 60), days = minutes / 1440
        if days > 0 { return days == 1 ? "1 day" : "\(days) days" }
        return minutes >= 60 ? "\(minutes / 60) h" : minutes > 0 ? "\(minutes) min" : "under a minute"
    }

    /// How big a picture stands in its place, whole, or over all of it when only a sliver is lost that way.
    static func size(of picture: CGSize, in place: CGSize, fills: Bool) -> CGSize {
        let (wide, high) = (place.width / max(1, picture.width), place.height / max(1, picture.height))
        let scale = fills && max(wide, high) < min(wide, high) * 1.08 ? max(wide, high) : min(wide, high)
        return CGSize(width: picture.width * scale, height: picture.height * scale)
    }

    /// How much room somebody takes on the board, that wide. Under a computer about one name fits into every 110 points.
    static func size(_ spot: WallSpot, wide: CGFloat) -> CGSize {
        let inRow = max(1, Int(wide / 110)), people = CGFloat((spot.people.count + inRow - 1) / inRow) * 28
        return CGSize(width: wide, height: (spot.tile.hasScreen ? wide / 1.6 + 52 : 56) + people)
    }

    /// Why this window can't be seen where the person looks for it. Nil: it is there like any other.
    static func keptOut(of uses: Set<RecordingWatch.Use>, isShared: Bool, isSeenByAIs: Bool = false) -> KeptOut? {
        let apps = uses.compactMap { use in if case .app(let name) = use { name } else { nil } }.sorted()
        let places = [uses.contains(.stream) ? "your stream" : nil, uses.contains(.recording) ? "your recording" : nil,
                      uses.contains(.camera) ? "your camera picture" : nil, isShared ? "what you share" : nil, isSeenByAIs ? "what your AIs see" : nil, uses.contains(.unknown) ? "OBS" : nil].compactMap { $0 } + apps
        if !places.isEmpty {
            return KeptOut(words: "Kept out of " + list(places), why: "Nobody sees your screens there. Until it ends, your own screenshots don't have this window either.")
        }
        guard uses.contains(.nobodySays) else { return nil }
        return KeptOut(words: "Kept out of screenshots", why: "macOS doesn't tell xDive here who films the screen. So nothing that takes a picture of it gets this window.")
    }
}

struct KeptOut: Equatable {
    let words: String
    let why: String
}

// MARK: - Where everything stands

/// Screens as big as the window lets them be with everybody still in sight, then those who work without one.
struct WallPlan: Equatable {
    enum Kind { case screen, heading, rest }

    static let gap: CGFloat = 24
    /// Narrower, and nobody sees what is on a screen. Wider, and one alone fills the window.
    static let screenWidths: ClosedRange<CGFloat> = 220...560
    static let restWidths: ClosedRange<CGFloat> = 220...320

    private(set) var frames: [CGRect]
    private(set) var size: CGSize

    /// `tall` says how high the one at that place is when it is that wide.
    init(_ kinds: [Kind], in room: CGSize, tall: (_ place: Int, _ wide: CGFloat) -> CGFloat) {
        func rows(_ places: [Int], across: Int, widths: ClosedRange<CGFloat>, between: CGFloat) -> (frames: [(Int, CGRect)], height: CGFloat) {
            let wide = min(widths.upperBound, max(1, (room.width + Self.gap) / CGFloat(across) - Self.gap))
            var found: [(Int, CGRect)] = [], y: CGFloat = 0
            for first in stride(from: 0, to: places.count, by: across) {
                let row = places[first..<min(first + across, places.count)], heights = row.map { tall($0, wide) }
                for (n, place) in row.enumerated() {
                    found.append((place, CGRect(x: CGFloat(n) * (wide + Self.gap), y: y, width: wide, height: heights[n])))
                }
                y += (heights.max() ?? 0) + between
            }
            return (found, max(0, y - between))
        }
        func most(_ widths: ClosedRange<CGFloat>) -> Int { max(1, Int((room.width + Self.gap) / (widths.lowerBound + Self.gap))) }

        let screens = kinds.indices.filter { kinds[$0] == .screen }, headings = kinds.indices.filter { kinds[$0] == .heading }
        let heading = rows(headings, across: 1, widths: 1...max(1, room.width), between: 0)
        let rest = rows(kinds.indices.filter { kinds[$0] == .rest }, across: most(Self.restWidths), widths: Self.restWidths, between: Theme.Space.s16)
        let below = headings.isEmpty ? 0 : Self.gap + heading.height + (rest.height > 0 ? Theme.Space.s12 + rest.height : 0)
        // The fewest side by side that leave everybody in sight are the biggest. When nothing does, the smallest: the wall scrolls.
        var above = rows(screens, across: 1, widths: Self.screenWidths, between: Self.gap)
        for across in stride(from: 2, through: min(screens.count, most(Self.screenWidths)), by: 1) where above.height + below > room.height {
            above = rows(screens, across: across, widths: Self.screenWidths, between: Self.gap)
        }

        frames = Array(repeating: .zero, count: kinds.count)
        for (place, frame) in above.frames { frames[place] = frame }
        var y = screens.isEmpty ? 0 : above.height + Self.gap
        for (place, frame) in heading.frames { frames[place] = frame.offsetBy(dx: 0, dy: y) }
        if !headings.isEmpty { y += heading.height + Theme.Space.s12 }
        for (place, frame) in rest.frames { frames[place] = frame.offsetBy(dx: 0, dy: y) }
        size = CGSize(width: max(0, room.width), height: frames.map(\.maxY).max() ?? 0)
    }
}

private struct WallLayout: Layout {
    let room: CGSize
    struct Kind: LayoutValueKey { static let defaultValue = WallPlan.Kind.screen }

    func makeCache(subviews: Subviews) -> WallPlan? { nil }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout WallPlan?) -> CGSize {
        let plan = plan(subviews)
        cache = plan
        return plan.size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout WallPlan?) {
        for (view, place) in zip(subviews, (cache ?? plan(subviews)).frames) {
            view.place(at: CGPoint(x: bounds.minX + place.minX, y: bounds.minY + place.minY), proposal: ProposedViewSize(place.size))
        }
    }

    private func plan(_ subviews: Subviews) -> WallPlan {
        WallPlan(subviews.map { $0[Kind.self] }, in: room) { place, wide in subviews[place].sizeThatFits(ProposedViewSize(width: wide, height: nil)).height }
    }
}

/// One after the other, and on the next line when there is no room left.
private struct Flowing: Layout {
    private func places(_ subviews: Subviews, wide: CGFloat) -> (spots: [CGPoint], size: CGSize) {
        var spots: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, high: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > wide { (x, y, high) = (0, y + high + Theme.Space.s4, 0) }
            spots.append(CGPoint(x: x, y: y))
            (x, high, widest) = (x + size.width + Theme.Space.s12, max(high, size.height), max(widest, x + size.width))
        }
        return (spots, CGSize(width: min(widest, wide), height: y + high))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { places(subviews, wide: proposal.width ?? .infinity).size }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, spot) in zip(subviews, places(subviews, wide: bounds.width).spots) {
            view.place(at: CGPoint(x: bounds.minX + spot.x, y: bounds.minY + spot.y), proposal: ProposedViewSize(width: min(bounds.width, view.sizeThatFits(.unspecified).width), height: nil))
        }
    }
}

// MARK: - Atmospheric Studio Surface (Warm Obsidian / Warm Paper / Painted House Look)

/// Canonical surface palette & daylight-grounded top wash for the xDive Wall window.
/// Replaces flat `#000000` with warm atmospheric studio depth in dark mode, Warm Paper in light mode,
/// and honors the optional painted `House` look (`PopoverLookStore.houseID`).
struct WallStudioSurface: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic
    @ObservedObject private var lookStore = PopoverLookStore.shared

    private var isDark: Bool { scheme == .dark }
    private var isHouse: Bool { (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID }

    /// Daylight-grounded subtle upper-left studio tint by hour of day (zero loud neon/rainbow glow).
    static func ambientWash(hour: Int, dark: Bool, isHouse: Bool) -> Color {
        if isHouse {
            return dark
                ? Color(.sRGB, red: 1.0, green: 0.82, blue: 0.48, opacity: 0.11)
                : Color(.sRGB, red: 1.0, green: 0.88, blue: 0.64, opacity: 0.24)
        }
        switch hour {
        case 6..<11:
            return dark
                ? Color(.sRGB, red: 1.0, green: 0.86, blue: 0.64, opacity: 0.065)
                : Color(.sRGB, red: 1.0, green: 0.92, blue: 0.76, opacity: 0.26)
        case 11..<17:
            return dark
                ? Color(.sRGB, red: 1.0, green: 0.94, blue: 0.84, opacity: 0.048)
                : Color(.sRGB, red: 1.0, green: 0.98, blue: 0.93, opacity: 0.45)
        case 17..<21:
            return dark
                ? Color(.sRGB, red: 0.98, green: 0.76, blue: 0.48, opacity: 0.07)
                : Color(.sRGB, red: 0.99, green: 0.86, blue: 0.68, opacity: 0.22)
        default:
            return dark
                ? Color(.sRGB, red: 0.86, green: 0.80, blue: 0.72, opacity: 0.045)
                : Color(.sRGB, red: 0.98, green: 0.96, blue: 0.91, opacity: 0.30)
        }
    }

    static func canvasBase(dark: Bool, isHouse: Bool) -> Color {
        if isHouse {
            return dark
                ? Color(.sRGB, red: 0.125, green: 0.16, blue: 0.205, opacity: 1)
                : Color(.sRGB, red: 0.975, green: 0.96, blue: 0.925, opacity: 1)
        }
        return dark
            ? Color(.sRGB, red: 0.078, green: 0.078, blue: 0.086, opacity: 1) // #141416 warm obsidian studio
            : Color(.sRGB, red: 0.957, green: 0.941, blue: 0.910, opacity: 1) // #F4F0E8 warm paper
    }

    private var currentHour: Int {
        shotStatic ? 10 : Calendar.current.component(.hour, from: Date())
    }

    var body: some View {
        let base = Self.canvasBase(dark: isDark, isHouse: isHouse)
        let wash = Self.ambientWash(hour: currentHour, dark: isDark, isHouse: isHouse)
        ZStack(alignment: .topLeading) {
            if !shotStatic && !Theme.Accessibility.reduceTransparency {
                VisualEffectBackdrop(material: .underWindowBackground, blendingMode: .behindWindow, state: .active)
            }
            base.opacity(shotStatic || Theme.Accessibility.reduceTransparency ? 1.0 : (isDark ? 0.92 : 0.94))
            // Soft upper-left daylight wash so the studio feels alive and warm without competing with live screens.
            RadialGradient(
                colors: [wash, wash.opacity(0.35), .clear],
                center: UnitPoint(x: 0.16, y: -0.06),
                startRadius: 24,
                endRadius: 560
            )
            // Gentle top-edge studio catchlight.
            LinearGradient(
                colors: isDark
                    ? [Color.white.opacity(0.045), Color.white.opacity(0.01), .clear]
                    : [Color.white.opacity(0.55), Color.white.opacity(0.14), .clear],
                startPoint: .top,
                endPoint: UnitPoint(x: 0.5, y: 0.22)
            )
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// Calm living light pool for the empty state — breathes gently when motion is enabled, holds still under Reduce Motion.
private struct LivingQuietEmptyState: View {
    let title: String
    let symbol: String
    let press: String?
    let action: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic
    @ViewState private var breathed = false

    var body: some View {
        let dark = scheme == .dark
        let still = reduceMotion || Theme.Motion.reduce || shotStatic
        ZStack {
            Circle()
                .fill(
                    RadialGradient(
                        colors: dark
                            ? [Color(.sRGB, red: 1.0, green: 0.85, blue: 0.62, opacity: breathed ? 0.09 : 0.05), .clear]
                            : [Color(.sRGB, red: 1.0, green: 0.88, blue: 0.66, opacity: breathed ? 0.28 : 0.18), .clear],
                        center: .center,
                        startRadius: 8,
                        endRadius: 150
                    )
                )
                .frame(width: 300, height: 300)
                .scaleEffect(breathed ? 1.06 : 0.96)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            EmptyPlace(title, symbol: symbol, press: press) { action() }
        }
        .onAppear {
            guard !still else { return }
            withAnimation(.easeInOut(duration: 4.2).repeatForever(autoreverses: true)) {
                breathed = true
            }
        }
    }
}

// MARK: - The wall

struct DesktopWallView: View {
    @ObservedObject var controller: SurfaceViewerController
    let avatarKeys: [String: String]
    /// Somebody in the person's hand, and how far they are from their place.
    @ViewState private var lifted: (id: String, by: CGSize)?

    var body: some View {
        let wall = controller.wall()
        GeometryReader { place in
            if controller.isArranged { asTheyPutIt(wall, in: place.size) } else { inOrder(wall, in: place.size) }
        }
        .coordinateSpace(.named(StandsOnTheWall.space))
        .overlay { if wall.all.isEmpty { nothingHere } }
    }

    private func inOrder(_ wall: Wall, in room: CGSize) -> some View {
        ScrollView {
            WallLayout(room: CGSize(width: room.width - 2 * WallPlan.gap, height: room.height - 2 * Theme.Space.s16)) {
                ForEach(wall.all) { spot in
                    let isLifted = lifted?.id == spot.id
                    WallSpotView(spot: spot, side: controller.side, controller: controller, avatarKeys: avatarKeys)
                        .highPriorityGesture(lift(spot, in: room), including: controller.canArrange ? .all : .subviews)
                        .offset(isLifted ? lifted?.by ?? .zero : .zero)
                        .modifier(stands(spot, in: room, among: wall))
                        .zIndex(isLifted ? 1 : 0)
                        .transition(.opacity.combined(with: .scale(scale: Theme.Motion.surfacePreScaleDialog)))
                        .layoutValue(key: WallLayout.Kind.self, value: spot.tile.hasScreen ? .screen : .rest)
                }
                if let heading = heading(wall) {
                    Text(heading)
                        .font(T.headline)
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                        .padding(.top, Theme.Space.s4)
                        .layoutValue(key: WallLayout.Kind.self, value: .heading)
                }
            }
            .padding(.horizontal, WallPlan.gap)
            .padding(.vertical, Theme.Space.s16)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    /// Everybody stays where the person put them, as big as they were then. Whoever comes later is as big as the others.
    private func asTheyPutIt(_ wall: Wall, in room: CGSize) -> some View {
        let board = controller.board, wide = { (spots: [WallSpot]) in spots.compactMap { board.placements[$0.id]?.width } }
        let screens = wide(wall.screens).max() ?? 360, rest = wide(wall.rest).min() ?? 240
        return SpatialCanvasView(items: wall.all, canvasState: board, size: { DesktopWall.size($0, wide: $0.tile.hasScreen ? screens : rest) }, onCleanUp: controller.cleanUp) { spot in
            WallSpotView(spot: spot, side: controller.side, controller: controller, avatarKeys: avatarKeys).modifier(stands(spot, in: room, among: wall))
        }
    }

    private func stands(_ spot: WallSpot, in room: CGSize, among wall: Wall) -> StandsOnTheWall {
        StandsOnTheWall(controller: controller, tile: spot.tile, room: room, bringsMore: wall.isMore && spot.id == wall.all.last?.id)
    }

    /// Let go, it stays there, and so does everybody else.
    private func lift(_ spot: WallSpot, in room: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .global)
            .onChanged { lifted = (spot.id, $0.translation) }
            .onEnded {
                lifted = nil
                controller.arrange(spot.id, by: $0.translation, in: room)
            }
    }

    private func heading(_ wall: Wall) -> String? {
        if !wall.rest.isEmpty { return "Without a screen" }
        return controller.query.isEmpty && controller.side == .everyone && !wall.all.isEmpty && wall.all.allSatisfy(\.tile.isComputer) ? "No AI is here yet" : nil
    }

    @ViewBuilder
    private var nothingHere: some View {
        if controller.query.isEmpty {
            LivingQuietEmptyState(title: "No AI is here yet", symbol: "macwindow", press: controller.canOpenDesktops ? "New desktop" : nil) {
                controller.makingNew = true
            }
        } else {
            EmptyPlace("Nothing matches “\(controller.query)”", symbol: "magnifyingglass")
        }
    }
}

/// Tells where somebody stands, and so whether anybody can see them.
private struct StandsOnTheWall: ViewModifier {
    static let space = "wall"
    let controller: SurfaceViewerController
    let tile: SurfaceTile
    let room: CGSize
    /// The last of those shown, with others waiting behind.
    let bringsMore: Bool
    @ViewState private var view = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(Self.space)) }) { frame in
                controller.stands(tile, at: frame, in: room, by: view)
                if bringsMore, frame.minY < room.height { controller.showMore() }
            }
            .onDisappear { controller.leaves(tile, by: view) }
    }
}

/// The picture is the information. Under it, or in a tactile studio card when there is none: who it is, where, and what is done there.
/// Hovering any actor without a screen opens the ONE canonical `ActorHoverGlanceCard` popover.
struct WallSpotView: View {
    let spot: WallSpot
    let side: WallOrder
    @ObservedObject var controller: SurfaceViewerController
    let avatarKeys: [String: String]

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.popoverShotStatic) private var shotStatic
    @ObservedObject private var lookStore = PopoverLookStore.shared
    @ViewState private var hovered = false
    @ViewState private var anchor = ActorHoverAnchorBox()

    private var tile: SurfaceTile { spot.tile }
    private var target: HandOverTarget? { tile.isComputer || tile.shared != nil || tile.isFriendWithoutScreen ? nil : HandOverTarget(tile) }
    /// The app the person is carrying lands here.
    private var lit: Bool { target != nil && controller.landing == target }
    private var isDark: Bool { scheme == .dark }
    private var isHouse: Bool { (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID }
    private var canHoverGlance: Bool { !tile.isComputer && !tile.isFriendWithoutScreen }
    private var actorStatus: ActorAvatarStatus { tile.isComputer ? .idle : controller.status(of: tile.actor) }
    private var isActivelyWorking: Bool { !tile.isComputer && actorStatus != .idle }

    var body: some View {
        let called = DesktopWall.name(spot, from: side)
        let does = target.flatMap { controller.handOverWords[$0] } ?? DesktopWall.says(spot, from: side)
        let motion = (reduceMotion || Theme.Motion.reduce) ? nil : Theme.Motion.snappy

        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            Button {
                controller.dismissHoverGlance()
                controller.open(spot)
            } label: {
                if tile.hasScreen {
                    screenSpotBody(called: called, does: does)
                } else {
                    quietSpotBody(called: called, does: does)
                }
            }
            .buttonStyle(TactilePressStyle())
            .background {
                if canHoverGlance && !tile.hasScreen {
                    ActorHoverAnchorRepresentable(box: anchor)
                }
            }
            .onHover { inside in
                hovered = inside
                if canHoverGlance && !tile.hasScreen && !shotStatic {
                    let key = avatarKeys[tile.actor.id] ?? tile.actor.id
                    controller.hoverActor(tile.actor, avatarKey: key, inside: inside, anchor: anchor)
                }
            }
            .contextMenu {
                if canHoverGlance {
                    Button("Open") {
                        controller.dismissHoverGlance()
                        controller.open(spot)
                    }
                    Button("Quick actions") {
                        let key = avatarKeys[tile.actor.id] ?? tile.actor.id
                        controller.presentHoverGlance(for: tile.actor, avatarKey: key, anchor: anchor)
                    }
                }
            }
            .animation(motion, value: hovered)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel([called.first + (called.place.map { " " + $0 } ?? ""), tile.isComputer ? "" : DesktopWall.says(actorStatus), does ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
            .accessibilityAddTraits(.isButton)
            if side == .computers, !spot.people.isEmpty { everybody.padding(.leading, 28 + (tile.hasScreen ? 0 : Theme.Space.s8)) }
        }
    }

    private func screenSpotBody(called: (first: String, place: String?), does: String?) -> some View {
        let liftScale: CGFloat = lit ? 1.03 : (hovered && !reduceMotion && !Theme.Motion.reduce ? 1.008 : 1.0)
        return VStack(alignment: .leading, spacing: Theme.Space.s12) {
            DesktopPicture(
                tile: tile,
                cursors: controller.cursors,
                screens: controller.ownScreens,
                marks: controller.marks,
                fills: true,
                pinnedDrawings: controller.drawings(for: tile),
                showsAuthorTags: false
            )
            .allowsHitTesting(false)
                .aspectRatio(1.6, contentMode: .fit)
                .landingRing(lit)
                .overlay {
                    DesktopPicture.shape.strokeBorder(
                        hovered
                            ? (isDark ? Color.white.opacity(0.24) : Color.black.opacity(0.16))
                            : (isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)),
                        lineWidth: hovered ? 1.0 : 0.5
                    )
                }
                .shadow(
                    color: .black.opacity(isDark ? (hovered ? 0.52 : 0.38) : (hovered ? 0.16 : 0.10)),
                    radius: hovered ? 22 : 14,
                    y: hovered ? 9 : 5
                )
            HStack(spacing: Theme.Space.s8) {
                sign.frame(minWidth: 20)
                VStack(alignment: .leading, spacing: 2) {
                    (Text(called.first).font(T.headline).foregroundStyle(P.ink) + Text(called.place.map { " " + $0 } ?? "").font(T.body).foregroundStyle(P.ink3)).lineLimit(1)
                    if let does { Text(does).font(T.callout).foregroundStyle(P.ink2).lineLimit(1) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 20)
        }
        .contentShape(Rectangle())
        .scaleEffect(liftScale)
    }

    /// Lifted tactile studio tile for an actor or server without a screen (`nested-corners` + `lifted-not-boxed`).
    /// Active warm light cue appears ONLY on actors actively working, speaking, or needing you.
    private func quietSpotBody(called: (first: String, place: String?), does: String?) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let cardFill: Color = {
            if isHouse {
                if isDark {
                    return hovered
                        ? Color(.sRGB, red: 0.21, green: 0.27, blue: 0.34, opacity: 0.96)
                        : Color(.sRGB, red: 0.165, green: 0.215, blue: 0.275, opacity: 0.92)
                }
                return hovered
                    ? Color(.sRGB, red: 1.0, green: 0.99, blue: 0.96, opacity: 1)
                    : Color(.sRGB, red: 0.99, green: 0.975, blue: 0.94, opacity: 0.94)
            }
            if isDark {
                return hovered ? Color.white.opacity(0.095) : Color.white.opacity(0.052)
            }
            return hovered ? P.surfaceRaised : P.surface.opacity(0.88)
        }()
        let rimColor: Color = {
            if actorStatus == .needsYou { return P.hold.opacity(hovered ? 0.55 : 0.36) }
            if hovered { return isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.14) }
            return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        }()
        return HStack(spacing: Theme.Space.s12) {
            sign.frame(minWidth: 28)
            VStack(alignment: .leading, spacing: 2) {
                (Text(called.first).font(T.headline).foregroundStyle(P.ink) + Text(called.place.map { " " + $0 } ?? "").font(T.body).foregroundStyle(P.ink3)).lineLimit(1)
                if let does {
                    Text(does)
                        .font(T.callout)
                        .foregroundStyle(actorStatus == .needsYou ? P.ink : P.ink2)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 10)
        .frame(minHeight: 52)
        .background {
            ZStack(alignment: .leading) {
                shape.fill(cardFill)
                // Active-light cue ONLY on actors actively working, speaking, or needing you.
                if isActivelyWorking {
                    let glowTint = actorStatus == .needsYou
                        ? P.hold.opacity(isDark ? 0.14 : 0.11)
                        : Color(.sRGB, red: 1.0, green: 0.86, blue: 0.58, opacity: isDark ? 0.065 : 0.12)
                    LinearGradient(
                        colors: [glowTint, .clear],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .clipShape(shape)
                }
            }
        }
        .overlay {
            shape.strokeBorder(rimColor, lineWidth: hovered || actorStatus == .needsYou ? 0.85 : 0.5)
        }
        .shadow(
            color: .black.opacity(isDark ? (hovered ? 0.34 : 0.18) : (hovered ? 0.11 : 0.06)),
            radius: hovered ? 12 : 6,
            y: hovered ? 4 : 2
        )
        .contentShape(shape)
        .scaleEffect(lit ? 1.03 : 1.0)
    }

    /// A computer has no face, and yours isn't one of the AIs'.
    @ViewBuilder
    private var sign: some View {
        let who = tile.isComputer ? spot.people : [tile.actor]
        if side == .everyone, !who.isEmpty {
            HStack(spacing: who.count > 1 ? -Theme.Space.s4 : 0) { ForEach(who.prefix(3)) { face($0, size: tile.hasScreen ? 20 : 28, alone: who.count == 1) } }
        } else {
            Image(systemName: side == .everyone ? "person.crop.circle.fill" : DesktopWall.symbol(tile)).font(T.title).foregroundStyle(tile.computer?.state == .silent ? P.hold : P.ink2)
        }
    }

    /// Several beside each other are only faces: their logos would stand between them.
    private func face(_ actor: ActorSeen, size: CGFloat, alone: Bool = true) -> some View {
        ActorIdentityStack(actorId: avatarKeys[actor.id] ?? actor.id, size: size, status: controller.status(of: actor), speechLevel: actor.speaking ? 0.5 : 0, provider: ActiveActors.provider(for: actor), showsLogos: alone)
    }

    /// Everybody who works on this computer, by name.
    private var everybody: some View {
        Flowing {
            ForEach(spot.people) { actor in
                WallComputerPersonChip(
                    actor: actor,
                    avatarKey: avatarKeys[actor.id] ?? actor.id,
                    tile: tile,
                    controller: controller
                )
            }
        }
    }
}

/// One actor chip under a computer column, wired to the same canonical `ActorHoverGlanceCard` hover popover.
private struct WallComputerPersonChip: View {
    let actor: ActorSeen
    let avatarKey: String
    let tile: SurfaceTile
    @ObservedObject var controller: SurfaceViewerController
    @Environment(\.popoverShotStatic) private var shotStatic
    @ViewState private var anchor = ActorHoverAnchorBox()
    @ViewState private var hovered = false

    var body: some View {
        let name = ActiveActors.shortName(for: actor.name), does = ActiveActors.activityLine(for: actor)
        Button {
            controller.dismissHoverGlance()
            tile.shared == nil ? controller.focusActor(actor) : controller.focusTile(tile)
        } label: {
            HStack(spacing: Theme.Space.s4) {
                ActorIdentityStack(actorId: avatarKey, size: 20, status: controller.status(of: actor), speechLevel: actor.speaking ? 0.5 : 0, provider: ActiveActors.provider(for: actor))
                Text(name).font(T.callout).foregroundStyle(P.ink).lineLimit(1)
            }
            .padding(.horizontal, Theme.Space.s6)
            .frame(height: 26)
            .background {
                if hovered {
                    RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(P.glassHover)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(TactilePressStyle())
        .background(ActorHoverAnchorRepresentable(box: anchor))
        .onHover { inside in
            hovered = inside
            if !shotStatic {
                controller.hoverActor(actor, avatarKey: avatarKey, inside: inside, anchor: anchor)
            }
        }
        .accessibilityLabel([name, DesktopWall.says(controller.status(of: actor)), does ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
    }
}

/// The live picture, or what stands in its place until there is one.
struct DesktopPicture: View {
    let tile: SurfaceTile
    /// Everybody's cursors, to see each AI at work on its desktop.
    var cursors: LiveCursors?
    var corner = Theme.Radius.card
    /// This Mac's own, for the place that shows them.
    var screens: OwnScreens?
    var marks: LiveMarks?
    /// One that nearly has the shape of its place fills it. What is cut off is less than the bars beside it would show.
    var fills = false
    /// Sent drawings pinned on this surface. Wall thumbnails show clean strokes only (`showsAuthorTags = false`).
    var pinnedDrawings: [PinnedSurfaceDrawing] = []
    var showsAuthorTags = false
    var onClearDrawing: ((UUID) -> Void)? = nil
    static var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous) }

    var body: some View {
        ZStack {
            P.surfaceSunken
            if let shared = tile.shared {
                AnyPicture(make: shared.view).id(shared.id)
            } else if tile.frameImage != nil {
                Group { if let live = tile.live { MovingPicture(live: live, fills: fills) } else if let image = tile.frameImage { StillPicture(image: image, fills: fills) } }
                    .opacity(tile.isOld ? 0.45 : 1)
                    .overlay {
                        if let cursors, let displayID = tile.displayID, tile.desktop != nil, let image = tile.frameImage {
                            GeometryReader { place in
                                let size = DesktopWall.size(of: CGSize(width: image.width, height: image.height), in: place.size, fills: fills)
                                CursorsOnPicture(cursors: cursors, screen: CGDisplayBounds(displayID)).frame(width: size.width, height: size.height)
                                    .position(x: place.size.width / 2, y: place.size.height / 2)
                            }
                        }
                    }
            } else if let computer = tile.computer {
                if computer.entry.isThisMac {
                    if let screens, let cursors, let marks { ThisMacPicture(screens: screens, cursors: cursors, marks: marks, fills: fills) }
                } else if let picture = computer.last?.picture {
                    // What it showed last stays, but nobody takes it for now: it's only clear while the computer answers.
                    StillPicture(image: picture, fills: fills).opacity(computer.state == .answers ? 1 : 0.45)
                } else if computer.state == .asking {
                    WaitRing()
                } else {
                    Image(systemName: "display").font(T.display).foregroundStyle(P.ink3)
                }
            } else if case .failed = tile.desktop?.state {
                Image(systemName: "exclamationmark.triangle").font(T.display).foregroundStyle(P.hold)
            } else if tile.desktop?.state == .starting || tile.feedState.status == .waitingForFirstFrame {
                WaitRing()
            } else if case .noAttachedSurface(let why) = tile.feedState.status {
                Text(why).font(T.callout).foregroundStyle(P.ink3).multilineTextAlignment(.center).padding(Theme.Space.s16)
            }

            if !pinnedDrawings.isEmpty {
                SurfacePinnedDrawingsView(
                    drawings: pinnedDrawings,
                    showsAuthorTags: showsAuthorTags,
                    lineScale: showsAuthorTags ? 1.0 : 0.75,
                    onClearDrawing: onClearDrawing
                )
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
    }
}

private struct StillPicture: View {
    let image: CGImage
    var fills = false
    var body: some View {
        GeometryReader { place in
            let size = DesktopWall.size(of: CGSize(width: image.width, height: image.height), in: place.size, fills: fills)
            Image(decorative: image, scale: 1).resizable().interpolation(.high).frame(width: size.width, height: size.height).position(x: place.size.width / 2, y: place.size.height / 2)
        }
    }
}

private struct MovingPicture: View {
    @ObservedObject var live: LivePicture
    var fills = false
    var body: some View { StillPicture(image: live.image, fills: fills) }
}

/// Every screen of this Mac as it stands beside the others, live, with everybody's cursors on it.
private struct ThisMacPicture: View {
    @ObservedObject var screens: OwnScreens
    let cursors: LiveCursors
    let marks: LiveMarks
    var fills = false

    var body: some View {
        let whole = screens.all.map(\.frame).reduce(CGRect.null) { $0.union($1) }
        GeometryReader { place in
            let scale = DesktopWall.size(of: whole.size, in: place.size, fills: fills).width / max(1, whole.width)
            let left = (place.size.width - whole.width * scale) / 2, top = (place.size.height - whole.height * scale) / 2
            ForEach(screens.all) { screen in
                OwnScreenPicture(screen, cursors: cursors, marks: marks, figure: max(scale, 0.45))
                    .frame(width: screen.frame.width * scale, height: screen.frame.height * scale)
                    .offset(x: left + (screen.frame.minX - whole.minX) * scale, y: top + (screen.frame.minY - whole.minY) * scale)
            }
        }
        .overlay {
            if !screens.all.isEmpty, screens.all.allSatisfy(\.isBlank) {
                Text("Allow Screen Recording to see this").font(T.callout).foregroundStyle(P.ink2).multilineTextAlignment(.center).padding(Theme.Space.s16)
            }
        }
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

// MARK: - One computer, opened

/// What an open computer does, word for word. Dark in both looks, as a terminal is.
private struct ComputerTerminal: View {
    let computer: ComputerNow

    var body: some View {
        ScrollView { text.textSelection(.enabled) }
            .background(P.stratos)
            .clipShape(DesktopPicture.shape)
            .opacity(computer.state == .answers ? 1 : 0.45)
    }

    private var text: some View {
        let jobs = computer.last?.jobs ?? [], programs = (computer.last?.programs ?? []).prefix(20), ready = computer.last?.ready ?? []
        return VStack(alignment: .leading, spacing: Theme.Space.s8) {
            ForEach(Array(jobs.enumerated()), id: \.offset) { _, job in
                VStack(alignment: .leading, spacing: 2) {
                    row(job.what, job.seconds.map(DesktopWall.time) ?? "", T.monoStrong)
                    ForEach(Array(job.lines.suffix(20).enumerated()), id: \.offset) { _, line in quiet(line) }
                }
            }
            if !programs.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(programs.enumerated()), id: \.offset) { _, program in row(program.name, "\(program.share)%", T.mono) }
                }
            }
            if !ready.isEmpty { quiet("Ready: " + ready.joined(separator: ", ")) }
            if jobs.isEmpty, programs.isEmpty, ready.isEmpty { quiet("Nothing to do right now") }
        }
        .padding(Theme.Space.s12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func row(_ what: String, _ much: String, _ font: Font) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s8) {
            Text(what).font(font.monospaced()).foregroundStyle(P.emblemInk).frame(maxWidth: .infinity, alignment: .leading)
            Text(much).font(T.mono.monospaced()).foregroundStyle(P.emblemInk.opacity(0.65)).lineLimit(1).fixedSize()
        }
    }

    private func quiet(_ line: String) -> some View {
        Text(line).font(T.mono.monospaced()).foregroundStyle(P.emblemInk.opacity(0.65))
    }
}

/// One of the person's computers, opened: live interactive screen (Knock / Draw / Talk),
/// calm plain-English activity card, people working there, and collapsed technical details disclosure.
struct ComputerCard: View {
    let spot: WallSpot
    let computer: ComputerNow
    let state: AppState
    @ObservedObject var controller: SurfaceViewerController
    let avatarKeys: [String: String]
    var initialDrawing: Bool = false
    var initialDraftStrokes: [SurfaceDrawingStroke] = []

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverLookOverride) private var lookOverride
    @Environment(\.popoverShotStatic) private var shotStatic
    @ObservedObject private var lookStore = PopoverLookStore.shared

    @ViewState private var showDetails = false
    @ViewState private var knockedRecently = false
    @ViewState private var isDrawingOnSurface = false
    @ViewState private var drawingState = SurfaceDrawingState()
    @ViewState private var talking = false
    @ViewState private var selectedActorID: String? = nil
    @ViewState private var draftText = ""
    @ViewState private var attachedImageData: Data? = nil
    @ViewState private var attachedImagePreview: NSImage? = nil
    @ViewState private var sending = false
    @ViewState private var flashNote: String? = nil
    @ViewState private var flashIsError = false
    @ViewState private var seededInitial = false
    @ViewState private var escMonitor: Any? = nil

    private var isDark: Bool { scheme == .dark }
    private var isHouse: Bool { (lookOverride ?? lookStore.selectedID) == PopoverLookStore.houseID }
    private var pinnedDrawings: [PinnedSurfaceDrawing] { controller.drawings(for: spot.tile) }
    private var targetActor: ActorSeen? {
        if let selectedActorID, let match = spot.people.first(where: { $0.id == selectedActorID }) { return match }
        return spot.people.first
    }

    var body: some View {
        let hasScreen = computer.entry.hasScreen
        let summary = DesktopWall.humanComputerSummary(computer)

        HStack(alignment: .top, spacing: Theme.Space.s20) {
            if hasScreen {
                VStack(alignment: .leading, spacing: Theme.Space.s12) {
                    ZStack {
                        DesktopPicture(
                            tile: spot.tile,
                            cursors: controller.cursors,
                            screens: controller.ownScreens,
                            marks: controller.marks,
                            pinnedDrawings: pinnedDrawings,
                            showsAuthorTags: true,
                            onClearDrawing: { id in controller.clearDrawing(id: id, for: spot.tile) }
                        )
                        .allowsHitTesting(!isDrawingOnSurface)

                        if drawingState.hasStrokes {
                            SurfaceStrokesCanvas(strokes: drawingState.allStrokes)
                                .allowsHitTesting(false)
                        }

                        if isDrawingOnSurface && !shotStatic {
                            SurfaceDrawInputOverlay(
                                onBegin: { pt in drawingState.beginStroke(at: pt) },
                                onDrag: { pt in drawingState.appendPoint(pt) },
                                onEnd: { drawingState.finishStroke() },
                                onEscape: { cancelDrawingMode() }
                            )
                        }

                        if isDrawingOnSurface {
                            SurfaceDrawDockBar(
                                drawingState: $drawingState,
                                sending: sending,
                                onCancel: { cancelDrawingMode() },
                                onSend: { submitDrawing() }
                            )
                            .padding(10)
                            .frame(maxHeight: .infinity, alignment: .bottom)
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                        }
                    }
                    .aspectRatio(shape, contentMode: .fit)
                    .overlay {
                        DesktopPicture.shape.strokeBorder(
                            isDrawingOnSurface
                                ? Color(.sRGB, red: 1.0, green: 0.776, blue: 0.161, opacity: isDark ? 0.58 : 0.76)
                                : (isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.07)),
                            lineWidth: isDrawingOnSurface ? 1.5 : 0.5
                        )
                        .allowsHitTesting(false)
                    }
                    .clipShape(DesktopPicture.shape)
                    .shadow(color: .black.opacity(isDark ? 0.42 : 0.12), radius: 18, y: 7)

                    footerBar(summary: summary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            rightRail(summary: summary, hasScreen: hasScreen)
                .frame(maxWidth: hasScreen ? 268 : .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onAppear {
            if !seededInitial {
                seededInitial = true
                if initialDrawing { isDrawingOnSurface = true }
                if !initialDraftStrokes.isEmpty { drawingState.strokes = initialDraftStrokes }
            }
        }
        .onDisappear {
            removeEscMonitor()
        }
    }

    private func footerBar(summary: (headline: String, detail: String?, hasRawDetails: Bool)) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            HStack(spacing: Theme.Space.s8) {
                computerIdentity(summary: summary)
                Spacer(minLength: Theme.Space.s8)
                actionControls
                    .fixedSize(horizontal: true, vertical: false)
            }

            if talking {
                if spot.people.count > 1 {
                    HStack(spacing: Theme.Space.s6) {
                        ForEach(spot.people) { person in
                            let chosen = targetActor?.id == person.id
                            ScreenLookTactileButton(
                                title: ActiveActors.shortName(for: person.name),
                                variant: .subtle,
                                isActive: chosen
                            ) {
                                selectedActorID = person.id
                            }
                        }
                    }
                }
                let recipient = targetActor.map { ActiveActors.shortName(for: $0.name) } ?? computer.entry.name
                SurfaceTalkComposerRow(
                    prompt: "Write to \(recipient)…",
                    text: $draftText,
                    attachedImageData: $attachedImageData,
                    attachedImagePreview: $attachedImagePreview,
                    sending: sending,
                    allowsPhoto: targetActor != nil,
                    onSend: { submitTalk() }
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

            if let flashNote {
                HStack(spacing: 5) {
                    Image(systemName: flashIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                    Text(flashNote)
                        .font(T.caption)
                        .lineLimit(1)
                }
                .foregroundStyle(flashIsError ? P.hold : P.landed)
                .transition(.opacity)
            }
        }
    }

    private var actionControls: some View {
        HStack(spacing: Theme.Space.s6) {
            if !pinnedDrawings.isEmpty {
                Menu {
                    Button("Clear drawings", role: .destructive) {
                        controller.clearAllDrawings(for: spot.tile)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .frame(width: ScreenLookControlMetrics.height, height: ScreenLookControlMetrics.height)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityLabel("More for \(computer.entry.name)")
            }

            if !computer.entry.isThisMac {
                ScreenLookTactileButton(
                    title: knockedRecently ? "Knocked" : "Knock",
                    symbol: knockedRecently ? "checkmark" : "hand.raised",
                    variant: .subtle,
                    isActive: knockedRecently,
                    tint: knockedRecently ? P.landed : nil,
                    tooltip: "Knock on \(computer.entry.name)",
                    accessibilityLabelText: knockedRecently ? "Knocked on \(computer.entry.name)" : "Knock on \(computer.entry.name)"
                ) {
                    performKnock()
                }
            }

            if computer.entry.hasScreen {
                ScreenLookTactileButton(
                    title: "Draw",
                    symbol: "pencil.tip",
                    variant: .subtle,
                    isActive: isDrawingOnSurface,
                    tooltip: isDrawingOnSurface
                        ? "Drawing on \(computer.entry.name)"
                        : "Draw on \(computer.entry.name)",
                    accessibilityLabelText: "Draw on \(computer.entry.name)"
                ) {
                    if isDrawingOnSurface {
                        cancelDrawingMode()
                    } else {
                        enterDrawingMode()
                    }
                }
            }

            if !spot.people.isEmpty {
                ScreenLookTactileButton(
                    title: "Talk",
                    symbol: "bubble.left",
                    variant: .subtle,
                    isActive: talking,
                    tooltip: "Write to who is on \(computer.entry.name)",
                    accessibilityLabelText: "Talk on \(computer.entry.name)"
                ) {
                    withAnimation(Theme.Motion.snappy) {
                        if talking {
                            talking = false
                        } else {
                            if isDrawingOnSurface { cancelDrawingMode() }
                            talking = true
                        }
                    }
                }
            }
        }
    }

    private func rightRail(summary: (headline: String, detail: String?, hasRawDetails: Bool), hasScreen: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s16) {
            if !hasScreen {
                footerBar(summary: summary)
            }

            calmActivityCard(summary: summary)

            if !spot.people.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    Text("Working here")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                    ViewThatFits(in: .vertical) {
                        people
                        ScrollView { people }
                    }
                }
            }

            Spacer(minLength: 0)

            if summary.hasRawDetails {
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    if showDetails {
                        ComputerTerminal(computer: computer)
                            .frame(maxHeight: 240)
                            .transition(.opacity)
                    }

                    Button {
                        withAnimation(Theme.Motion.snappy) { showDetails.toggle() }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showDetails ? "chevron.down" : "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                            Text(showDetails ? "Hide details" : "Show details")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .foregroundStyle(P.ink2)
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(showDetails ? "Hide technical details" : "Show technical details")
                }
            }
        }
    }

    private func calmActivityCard(summary: (headline: String, detail: String?, hasRawDetails: Bool)) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
        let cardFill: Color = {
            if isHouse {
                return isDark
                    ? Color(.sRGB, red: 0.165, green: 0.215, blue: 0.275, opacity: 0.92)
                    : Color(.sRGB, red: 0.99, green: 0.975, blue: 0.94, opacity: 0.94)
            }
            return isDark ? Color.white.opacity(0.052) : P.surface.opacity(0.90)
        }()
        let rim = isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
        let isWorking = computer.state == .answers && computer.isAtWork
        let statusColor: Color = computer.state == .silent ? P.hold : isWorking ? P.landed : P.ink3

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: Theme.Space.s8) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                Text(summary.headline)
                    .font(T.headline)
                    .foregroundStyle(P.ink)
                    .lineLimit(2)
            }
            if let detail = summary.detail {
                Text(detail)
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
                    .padding(.leading, 15)
            }
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(shape.fill(cardFill))
        .overlay(shape.strokeBorder(rim, lineWidth: 0.5))
        .shadow(color: .black.opacity(isDark ? 0.18 : 0.06), radius: 6, y: 2)
    }

    /// As wide against its height as the screen itself, so nothing empty stands around it.
    private var shape: CGFloat {
        let whole = computer.entry.isThisMac ? controller.ownScreens.all.map(\.frame).reduce(CGRect.null) { $0.union($1) }.size
            : computer.last?.picture.map { CGSize(width: $0.width, height: $0.height) } ?? .zero
        return whole.width > 0 && whole.height > 0 ? whole.width / whole.height : 1.6
    }

    private var people: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s8) {
            ForEach(spot.people) { WallSpotView(spot: WallSpot(tile: .fromLocal(actor: $0, feedState: nil, frame: nil, attachment: nil)), side: .everyone, controller: controller, avatarKeys: avatarKeys) }
        }
    }

    private func computerIdentity(summary: (headline: String, detail: String?, hasRawDetails: Bool)) -> some View {
        HStack(spacing: Theme.Space.s8) {
            Image(systemName: DesktopWall.symbol(spot.tile)).font(T.title).foregroundStyle(computer.state == .silent ? P.hold : P.ink2)
            VStack(alignment: .leading, spacing: 2) {
                Text(DesktopWall.name(spot, from: .computers).first).font(T.headline).foregroundStyle(P.ink).lineLimit(1)
                if !computer.entry.isThisMac {
                    Text(summary.headline).font(T.callout).foregroundStyle(P.ink2).lineLimit(1)
                }
            }
        }
    }

    private func enterDrawingMode() {
        withAnimation(Theme.Motion.snappy) {
            talking = false
            isDrawingOnSurface = true
        }
        installEscMonitor()
    }

    private func cancelDrawingMode() {
        removeEscMonitor()
        drawingState.clear()
        withAnimation(Theme.Motion.snappy) {
            isDrawingOnSurface = false
        }
    }

    private func installEscMonitor() {
        guard !shotStatic, escMonitor == nil else { return }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.keyCode == 53 {
                DispatchQueue.main.async { self.cancelDrawingMode() }
                return nil
            }
            return event
        }
    }

    private func removeEscMonitor() {
        if let monitor = escMonitor {
            NSEvent.removeMonitor(monitor)
            escMonitor = nil
        }
    }

    private func performKnock() {
        Task { @MainActor in
            _ = await state.knockOnComputer(computer, people: spot.people)
            withAnimation(Theme.Motion.snappy) { knockedRecently = true }
            try? await Task.sleep(for: .milliseconds(2000))
            withAnimation(Theme.Motion.snappy) { knockedRecently = false }
        }
    }

    private func submitDrawing() {
        drawingState.finishStroke()
        let strokes = drawingState.allStrokes
        guard !sending, !strokes.isEmpty else { return }
        removeEscMonitor()
        sending = true
        flashIsError = false
        controller.pinDrawing(for: spot.tile, strokes: strokes)
        let serialized = strokes.map { $0.serialized(authorID: controller.localAuthorID, authorName: controller.localAuthorName) }

        Task { @MainActor in
            let ok = await state.sendComputerDrawing(on: computer, people: spot.people, strokes: serialized)
            sending = false
            drawingState.clear()
            withAnimation(Theme.Motion.snappy) { isDrawingOnSurface = false }
            flashIsError = !ok
            flashNote = ok ? "Drawing sent" : "Pinned on \(computer.entry.name)"
            try? await Task.sleep(for: .milliseconds(2000))
            flashNote = nil
            flashIsError = false
        }
    }

    private func submitTalk() {
        guard let target = targetActor else { return }
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        let imagePayload = attachedImageData
        let hasImage = (imagePayload?.isEmpty == false)
        guard !sending, (!trimmed.isEmpty || hasImage) else { return }
        sending = true
        flashIsError = false

        Task { @MainActor in
            let ok: Bool
            if let imagePayload, hasImage {
                ok = await state.sendQuickDrop(to: target, text: trimmed, strokes: [], imageData: imagePayload)
            } else {
                ok = await state.steerActor(target, text: trimmed)
            }
            sending = false
            let spoken = ActiveActors.shortName(for: target.name)
            if ok {
                draftText = ""
                attachedImageData = nil
                attachedImagePreview = nil
                talking = false
                flashIsError = false
                flashNote = hasImage ? "Sent photo to \(spoken)" : "Sent to \(spoken)"
            } else {
                flashIsError = true
                flashNote = "Could not reach \(spoken) — try again"
            }
            try? await Task.sleep(for: .milliseconds(2000))
            flashNote = nil
            flashIsError = false
        }
    }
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
        .background(shape.fill(P.surfaceRaised).shadow(color: .black.opacity(0.28), radius: 30, y: 12))
        .overlay(shape.strokeBorder(P.hairline, lineWidth: 1))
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
