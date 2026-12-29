import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// Optional painted House look for the menu-bar popover's AI area.
// Uses the exact same data, status truth, and handlers as AIRooms.
// Every word stays plain. Default popover look remains Standard.

private enum HousePalette {
    static func wallBase(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 0.16, green: 0.21, blue: 0.27, opacity: 1)
            : Color(.sRGB, red: 0.98, green: 0.97, blue: 0.95, opacity: 1)
    }

    static func wallInk(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 0.95, green: 0.96, blue: 0.98, opacity: 1)
            : Color(.sRGB, red: 0.11, green: 0.12, blue: 0.15, opacity: 1)
    }

    static func wallInkSecondary(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 0.79, green: 0.84, blue: 0.89, opacity: 1)
            : Color(.sRGB, red: 0.24, green: 0.27, blue: 0.31, opacity: 1)
    }

    static func sheetSurface(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 0.13, green: 0.17, blue: 0.22, opacity: 0.98)
            : Color(.sRGB, red: 0.98, green: 0.96, blue: 0.91, opacity: 0.98)
    }

    static func sheetBorder(dark: Bool) -> Color {
        dark
            ? Color(.sRGB, red: 0.56, green: 0.64, blue: 0.74, opacity: 0.35)
            : Color(.sRGB, red: 0.45, green: 0.38, blue: 0.28, opacity: 0.28)
    }

    static let warmWindowLight = RadialGradient(
        colors: [
            Color(.sRGB, red: 1.0, green: 0.82, blue: 0.48, opacity: 0.36),
            Color(.sRGB, red: 1.0, green: 0.72, blue: 0.36, opacity: 0.16),
            Color(.sRGB, red: 1.0, green: 0.68, blue: 0.32, opacity: 0.04),
        ],
        center: UnitPoint(x: 0.5, y: 0.46),
        startRadius: 6,
        endRadius: 96
    )

    static let selectionOutline = Color(.sRGB, red: 0.16, green: 0.42, blue: 0.72, opacity: 0.9)
    static let selectionOutlineDark = Color(.sRGB, red: 0.66, green: 0.80, blue: 0.96, opacity: 0.95)
    static let dropHighlight = Color(.sRGB, red: 0.22, green: 0.52, blue: 0.78, opacity: 0.26)
}

private let houseMaxAnimationSeconds: Double = 0.35

private func houseMotion(reduce: Bool, snappy: Bool = true) -> Animation {
    if reduce { return .easeOut(duration: min(0.18, Theme.Motion.reducedDuration)) }
    return snappy ? Theme.Motion.snappy : Theme.Motion.smoothOut(duration: min(0.32, houseMaxAnimationSeconds))
}

/// Snaps the middle scrolling area to whole floors plus at most a thin top-edge peek strip (`<= 14 pt`).
/// Subviews in exact order: `[0] roof`, `[1] floors scroll view`, `[2] pavement`.
private struct HouseViewportLayout: Layout {
    let width: CGFloat
    let floorHeights: [CGFloat]

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 3 else { return .zero }
        let w = proposal.width ?? width
        let roof = subviews[0].sizeThatFits(ProposedViewSize(width: w, height: nil))
        let pavement = subviews[2].sizeThatFits(ProposedViewSize(width: w, height: nil))
        let totalFloors = floorHeights.reduce(0, +)
        let scrollH: CGFloat
        if let maxH = proposal.height, maxH.isFinite {
            let budget = max(0, maxH - roof.height - pavement.height)
            scrollH = HouseLayout.visibleFloorsSlice(floorHeights: floorHeights, maxHeight: budget).height
        } else {
            scrollH = totalFloors
        }
        return CGSize(width: w, height: roof.height + scrollH + pavement.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 3 else { return }
        let w = bounds.width
        let roofSize = subviews[0].sizeThatFits(ProposedViewSize(width: w, height: nil))
        let pavementSize = subviews[2].sizeThatFits(ProposedViewSize(width: w, height: nil))
        let budget = max(0, bounds.height - roofSize.height - pavementSize.height)
        let slice = HouseLayout.visibleFloorsSlice(floorHeights: floorHeights, maxHeight: budget)

        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), proposal: ProposedViewSize(width: w, height: roofSize.height))
        subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + roofSize.height), proposal: ProposedViewSize(width: w, height: slice.height))
        subviews[2].place(at: CGPoint(x: bounds.minX, y: bounds.minY + roofSize.height + slice.height), proposal: ProposedViewSize(width: w, height: pavementSize.height))
    }
}

/// Root House view plugged into `PopoverLookStore`.
/// Top roof stays fixed, pavement sheet ("Needs you") stays pinned and always visible,
/// and only the floors between them scroll, snapping cleanly to whole floors (+ <= 14 pt peek).
struct HouseView: View {
    let context: PopoverLookContext
    @ObservedObject private var list: AIList
    @ViewState private var expandAllQuestions = false
    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(context: PopoverLookContext) {
        self.context = context
        _list = ObservedObject(wrappedValue: context.list)
    }

    var body: some View {
        let isDark = scheme == .dark
        let things = AIThing.read(list.arrangement, ais: context.ais, name: list.name(of:), hidesEmpty: context.hidesEmpty)
        let openGroup = list.inside.flatMap { AIThing.group($0, in: things) }
        let scene = HouseScene.build(things: things, openGroup: openGroup, width: context.width)
        let _ = context.memory.reads(openGroup?.things ?? things)
        let choices = list.groups

        let roofHeight = HouseLayout.roofHeight(width: context.width)
        let streetHeight = HouseLayout.streetHeight(width: context.width)
        let floorHeights = scene.floors.map { floor in
            HouseLayout.floorHeight(
                kind: floor.kind,
                width: context.width,
                workingCols: scene.workingPerFloor,
                restingCols: scene.restingPerFloor,
                isGround: floor.isGround
            )
        }

        HouseViewportLayout(width: context.width, floorHeights: floorHeights) {
            HouseRoofView(
                width: context.width,
                height: roofHeight,
                openGroup: scene.openGroup,
                workingCount: scene.workingSlots.count,
                isDark: isDark,
                onBack: {
                    if let parent = scene.openGroup?.row.parent {
                        context.hands.enter(parent)
                    } else if let current = scene.openGroup?.id {
                        context.hands.enter(current)
                    }
                }
            )

            ScrollView(.vertical) {
                LazyVStack(spacing: 0) {
                    ForEach(scene.floors) { floor in
                        HouseFloorRowView(
                            floor: floor,
                            width: context.width,
                            workingCols: scene.workingPerFloor,
                            restingCols: scene.restingPerFloor,
                            isDark: isDark,
                            choices: choices,
                            context: context
                        )
                    }
                }
                .scrollTargetLayout()
                .frame(width: context.width)
            }
            .scrollTargetBehavior(.viewAligned(limitBehavior: .automatic))
            .scrollBounceBehavior(.basedOnSize)
            .scrollIndicators(.hidden)
            .background(HousePalette.wallBase(dark: isDark))

            HousePavementView(
                width: context.width,
                streetHeight: streetHeight,
                needing: scene.needing,
                expandAll: $expandAllQuestions,
                isDark: isDark,
                context: context,
                choices: choices
            )
        }
        .frame(width: context.width)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(
                    isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.10),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        )
        .animation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: false), value: scene.needing.map(\.id))
        .onAppear {
            if !shotStatic {
                HouseAssets.prewarm()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(openGroup.map { $0.name } ?? "Your AIs")
    }
}

/// Empty-state House: shows the exact same 5 quick-add choices (4 installed + "More")
/// as open painted windows with their logos inside and names under them, reusing the
/// same actions as `nobodyHere`, plus "Bring in your AI" with "Copy the line" on the pavement.
struct HouseEmptyView: View {
    let context: PopoverEmptyContext
    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverShotStatic) private var shotStatic

    var body: some View {
        let isDark = scheme == .dark
        let width = context.width
        let roofHeight = min(74, (width * HouseLayout.roofAspect * 0.62).rounded(.up))
        let ready = context.readyToJoin
        let showWindows = ready.map { !$0.isEmpty } ?? false
        let roomList = HouseRoomCatalog.shared.rooms

        let winCount = showWindows ? min(ready?.count ?? 0, 4) + 1 : 2
        let inset = width * HouseLayout.floorWallHorizontalInset
        let gap: CGFloat = winCount >= 5 ? 8 : 16
        let usable = width - 2 * inset
        let winW = showWindows
            ? max(68, ((usable - CGFloat(winCount - 1) * gap) / CGFloat(winCount)).rounded(.down))
            : min(100, ((usable - 16) / 2).rounded(.down))
        let winH = (winW * HouseLayout.windowRoomAspect).rounded(.up)
        let floorH = winH + (showWindows ? 34 : 18)

        VStack(spacing: 0) {
            HouseRoofView(
                width: width,
                height: roofHeight,
                openGroup: nil,
                workingCount: 0,
                isDark: isDark,
                onBack: {}
            )

            ZStack {
                HouseWallBackdrop(isGround: true, isDark: isDark)
                    .frame(width: width, height: floorH)

                if showWindows, let items = ready {
                    HStack(alignment: .top, spacing: gap) {
                        ForEach(Array(items.prefix(4).enumerated()), id: \.element.id) { idx, item in
                            let room = roomList[idx % roomList.count]
                            HouseJoinWindow(
                                room: room,
                                title: item.shortName,
                                spoken: "Add \(item.shortName) to the room",
                                windowWidth: winW,
                                windowHeight: winH,
                                isDark: isDark,
                                action: { context.onJoin(item) }
                            ) { size in
                                if context.joiningID == item.id {
                                    WaitRing()
                                } else {
                                    ProviderLogoView(provider: item.id, maker: item.provider, size: size)
                                }
                            }
                        }

                        HouseJoinWindow(
                            room: roomList[min(items.count, 4) % roomList.count],
                            title: "More",
                            spoken: "More apps",
                            windowWidth: winW,
                            windowHeight: winH,
                            isDark: isDark,
                            action: context.onMore
                        ) { size in
                            Image(systemName: "plus")
                                .font(.system(size: min(20, size * 0.65), weight: .semibold))
                                .foregroundStyle(Color(.sRGB, red: 0.14, green: 0.16, blue: 0.20, opacity: 1))
                        }
                    }
                    .padding(.horizontal, inset)
                    .padding(.top, 8)
                } else if ready == nil {
                    WaitRing().frame(maxWidth: .infinity, minHeight: 60)
                } else {
                    HStack(spacing: 16) {
                        ForEach(roomList.prefix(2)) { room in
                            HouseImage(name: room.image, maxPixelSize: 420, contentMode: .fit)
                                .frame(width: winW, height: winH)
                                .brightness(isDark ? -0.18 : 0)
                                .accessibilityHidden(true)
                        }
                    }
                    .padding(.horizontal, inset)
                }
            }
            .frame(width: width, height: floorH)

            ZStack(alignment: .center) {
                HouseStreetBackdrop(width: width, height: 84, isDark: isDark)
                context.bringInRow
                    .background(HouseSheetBackdrop(isDark: isDark))
                    .padding(.horizontal, Theme.Space.s8)
                    .padding(.vertical, 6)
            }
            .frame(width: width)
        }
        .frame(width: width)
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(
                    isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.10),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        )
        .onAppear {
            if !shotStatic { HouseAssets.prewarm() }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Add an AI")
    }
}

/// One open painted window in the empty house acting as a direct quick-add button (`JoinChoice` semantics).
private struct HouseJoinWindow<Icon: View>: View {
    let room: HouseRoomCatalog.Room
    let title: String
    let spoken: String
    let windowWidth: CGFloat
    let windowHeight: CGFloat
    let isDark: Bool
    let action: () -> Void
    @ViewBuilder var icon: (CGFloat) -> Icon
    @ViewState private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let open = room.openingRect
        let openRect = CGRect(
            x: open.minX * windowWidth,
            y: open.minY * windowHeight,
            width: open.width * windowWidth,
            height: open.height * windowHeight
        )
        let logoSize = min(32, min(openRect.width, openRect.height) * 0.56)

        Button(action: action) {
            VStack(spacing: 4) {
                ZStack(alignment: .topLeading) {
                    HouseImage(name: room.image, maxPixelSize: 420, contentMode: .fit)
                        .frame(width: windowWidth, height: windowHeight)
                        .scaleEffect(x: hovered && !reduceMotion ? 1.03 : 1.0, y: 1.0)
                        .brightness(isDark ? -0.10 : 0)
                        .saturation(isDark ? 0.85 : 1)

                    if isDark {
                        Rectangle()
                            .fill(HousePalette.warmWindowLight)
                            .frame(width: openRect.width, height: openRect.height)
                            .offset(x: openRect.minX, y: openRect.minY)
                            .allowsHitTesting(false)
                    }

                    // Soft paper backing keeps logos legible against detailed painted rooms.
                    // Force light colorScheme on the icon so monochrome template marks stay dark ink on cream.
                    icon(logoSize)
                        .environment(\.colorScheme, .light)
                        .frame(width: logoSize + 12, height: logoSize + 12)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color(.sRGB, red: 0.99, green: 0.98, blue: 0.95, opacity: 0.92))
                        )
                        .shadow(color: Color.black.opacity(0.14), radius: 3, y: 1)
                        .frame(width: openRect.width, height: openRect.height, alignment: .center)
                        .offset(x: openRect.minX, y: openRect.minY)
                        .allowsHitTesting(false)
                }
                .frame(width: windowWidth, height: windowHeight)

                Text(title)
                    .font(Theme.Typography.caption.weight(.semibold))
                    .foregroundStyle(HousePalette.wallInk(dark: isDark))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(width: windowWidth)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HousePressStyle())
        .onHover { inside in
            withAnimation(houseMotion(reduce: reduceMotion, snappy: true)) {
                hovered = inside
            }
        }
        .accessibilityLabel(spoken)
    }
}

/// Fixed painted roof on top (never scrolls or jumps). Shows plain Back + group name when inside a group.
private struct HouseRoofView: View {
    let width: CGFloat
    let height: CGFloat
    let openGroup: AIGroupHere?
    let workingCount: Int
    let isDark: Bool
    let onBack: () -> Void

    var body: some View {
        ZStack(alignment: .bottom) {
            HouseImage(name: "house-roof", maxPixelSize: 1320, contentMode: nil)
                .frame(width: width, height: height, alignment: .bottom)
                .overlay(
                    Color(.sRGB, red: 0.12, green: 0.17, blue: 0.24, opacity: isDark ? 0.50 : 0)
                        .allowsHitTesting(false)
                        .mask(HouseImage(name: "house-roof", maxPixelSize: 1320, contentMode: nil))
                )
                .accessibilityHidden(true)

            if let group = openGroup {
                HStack(spacing: Theme.Space.s8) {
                    Button(action: onBack) {
                        HStack(spacing: 4) {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                            Text("All")
                                .font(Theme.Typography.callout.weight(.semibold))
                        }
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .padding(.horizontal, Theme.Space.s8)
                        .frame(minHeight: 24)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(HousePressStyle())
                    .accessibilityLabel("All")

                    Text(group.name)
                        .font(Theme.Typography.callout.weight(.semibold))
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    if workingCount > 1 {
                        Text("\(workingCount) at work")
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(HousePalette.wallInkSecondary(dark: isDark))
                    } else if workingCount == 1 {
                        Text("Working")
                            .font(Theme.Typography.caption.weight(.medium))
                            .foregroundStyle(HousePalette.wallInkSecondary(dark: isDark))
                    }
                }
                .padding(.horizontal, Theme.Space.s12)
                .padding(.vertical, 2)
                .background(HousePalette.wallBase(dark: isDark).opacity(0.95))
                .overlay(alignment: .top) {
                    Rectangle()
                        .fill(isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
                        .frame(height: 0.5)
                }
            }
        }
        .frame(width: width, height: height)
        .background(
            LinearGradient(
                colors: isDark
                    ? [Color(.sRGB, red: 0.11, green: 0.15, blue: 0.21, opacity: 1), Color(.sRGB, red: 0.16, green: 0.22, blue: 0.30, opacity: 1)]
                    : [Color(.sRGB, red: 0.80, green: 0.88, blue: 0.94, opacity: 1), Color(.sRGB, red: 0.90, green: 0.93, blue: 0.96, opacity: 1)],
                startPoint: .top,
                endPoint: .bottom
            )
        )
    }
}

/// One painted wall strip stretched cleanly across the full width so left & right stone corners stay visible at every width.
private struct HouseWallBackdrop: View {
    let isGround: Bool
    let isDark: Bool

    var body: some View {
        HouseImage(name: isGround ? "house-ground" : "house-floor", maxPixelSize: 1320, contentMode: nil)
            .overlay(
                Color(.sRGB, red: 0.14, green: 0.19, blue: 0.27, opacity: isDark ? 0.82 : 0)
                    .allowsHitTesting(false)
            )
            .accessibilityHidden(true)
    }
}

/// One horizontal floor of either working open windows or smaller resting drawn-curtain windows.
private struct HouseFloorRowView: View {
    let floor: HouseFloor
    let width: CGFloat
    let workingCols: Int
    let restingCols: Int
    let isDark: Bool
    let choices: [GroupChoice]
    let context: PopoverLookContext

    var body: some View {
        let floorH = HouseLayout.floorHeight(
            kind: floor.kind,
            width: width,
            workingCols: workingCols,
            restingCols: restingCols,
            isGround: floor.isGround
        )
        let inset = width * HouseLayout.floorWallHorizontalInset

        ZStack(alignment: .center) {
            HouseWallBackdrop(isGround: floor.isGround, isDark: isDark)
                .frame(width: width, height: floorH)

            if floor.kind == .resting {
                let winW = HouseLayout.restingWindowWidth(width: width, cols: restingCols)
                HStack(alignment: .top, spacing: HouseLayout.restingGap(cols: restingCols)) {
                    ForEach(floor.slots) { slot in
                        HouseSlotView(
                            slot: slot,
                            windowWidth: winW,
                            isRestingTier: true,
                            isDark: isDark,
                            choices: choices,
                            context: context
                        )
                    }
                    ForEach(0..<max(0, restingCols - floor.slots.count), id: \.self) { _ in
                        Color.clear.frame(width: winW, height: 1)
                    }
                }
                .padding(.horizontal, inset)
                .padding(.top, 6)
            } else {
                let winW = HouseLayout.workingWindowWidth(width: width, cols: workingCols)
                let padSlots = floor.slots.count == 1 ? 0 : max(0, workingCols - floor.slots.count)
                HStack(alignment: .top, spacing: HouseLayout.workingGap(cols: workingCols)) {
                    ForEach(floor.slots) { slot in
                        HouseSlotView(
                            slot: slot,
                            windowWidth: winW,
                            isRestingTier: false,
                            isDark: isDark,
                            choices: choices,
                            context: context
                        )
                    }
                    ForEach(0..<padSlots, id: \.self) { _ in
                        Color.clear.frame(width: winW, height: 1)
                    }
                }
                .padding(.horizontal, inset)
                .padding(.top, 6)
            }
        }
        .frame(width: width, height: floorH)
        .clipped()
    }
}

/// Dispatches an individual AI or group window slot.
private struct HouseSlotView: View {
    let slot: HouseSlot
    let windowWidth: CGFloat
    let isRestingTier: Bool
    let isDark: Bool
    let choices: [GroupChoice]
    let context: PopoverLookContext

    var body: some View {
        switch slot {
        case .ai(let ai, let room, let isWorking):
            HouseAIWindowView(
                ai: ai,
                room: room,
                isWorking: isWorking,
                isRestingTier: isRestingTier,
                windowWidth: windowWidth,
                isDark: isDark,
                choices: choices,
                context: context
            )
            .accessibilitySortPriority(isWorking ? 2 : 1)
        case .group(let group, let room, let workingCount, let faces):
            HouseGroupWindowView(
                group: group,
                room: room,
                workingCount: workingCount,
                faces: faces,
                isRestingTier: isRestingTier,
                windowWidth: windowWidth,
                isDark: isDark,
                choices: choices,
                context: context
            )
            .accessibilitySortPriority(workingCount > 0 ? 2 : 1)
        }
    }
}

/// One AI standing inside its own open painted window (working) or resting at the smaller drawn-curtain sill.
/// Keeps `AIFace` unmodified with its normal inputs so shared face motion works automatically.
private struct HouseAIWindowView: View {
    let ai: AIInList
    let room: HouseRoomCatalog.Room
    let isWorking: Bool
    let isRestingTier: Bool
    let windowWidth: CGFloat
    let isDark: Bool
    let choices: [GroupChoice]
    let context: PopoverLookContext

    @ViewState private var hovered = false
    @ViewState private var anchor = ActorHoverAnchorBox()
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    private var caption: String {
        ai.question?.displayQuestion ?? ai.title ?? (isWorking ? "Working" : "Resting")
    }

    private var windowHeight: CGFloat {
        (windowWidth * (isWorking && !isRestingTier ? HouseLayout.windowRoomAspect : HouseLayout.sillAspect)).rounded(.up)
    }

    var body: some View {
        #if DEBUG
        probe?.built.append(ai.actor.id)
        probe?.places[ai.actor.id] = { [anchor] in anchor.quartzScreenRect() }
        #endif

        let isOpen = isWorking && !isRestingTier
        let label = [ai.name, caption, ai.needs ? "needs you" : nil].compactMap { $0 }.joined(separator: ", ")

        return Button { context.hands.press(ai) } label: {
            VStack(spacing: 2) {
                ZStack {
                    if isOpen {
                        openWindowArtwork(width: windowWidth, height: windowHeight)
                    } else {
                        restingSillArtwork(width: windowWidth, height: windowHeight)
                    }
                }
                .frame(width: windowWidth, height: windowHeight)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            ai.isPicked ? (isDark ? HousePalette.selectionOutlineDark : HousePalette.selectionOutline) : .clear,
                            lineWidth: ai.isPicked ? 2 : 0
                        )
                        .padding(-2)
                )
                .background {
                    if !shotStatic {
                        ActorHoverAnchorRepresentable(box: anchor).allowsHitTesting(false)
                    }
                }

                VStack(spacing: 0) {
                    Text(ai.name)
                        .font((isOpen ? (windowWidth < 130 ? Theme.Typography.caption : Theme.Typography.callout) : Theme.Typography.caption).weight(.semibold))
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isOpen {
                        Text(caption)
                            .font(.system(size: windowWidth < 118 ? 10 : 11))
                            .foregroundStyle(HousePalette.wallInkSecondary(dark: isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(width: windowWidth, alignment: .center)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HousePressStyle())
        .draggable(ai.id)
        .onHover { inside in
            withAnimation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: true)) {
                hovered = inside
            }
            context.hands.point(ai, inside, anchor)
        }
        .contextMenu {
            AIMenu(list: context.list, ai: ai, groups: choices, hands: context.hands)
            if let toggleMute = context.onToggleMute {
                Divider()
                let isMuted = context.mutedActorIDs.contains(ai.actor.id)
                Button { toggleMute(ai.actor) } label: {
                    Label(isMuted ? "Unmute" : "Mute", systemImage: isMuted ? "speaker.wave.2" : "speaker.slash")
                }
            }
        }
        .accessibilityLabel(label)
        .accessibilityAddTraits(ai.isPicked ? .isSelected : [])
        .accessibilityActions {
            AIListActions(list: context.list, id: ai.id, isPinned: ai.isPinned, isInside: !ai.groups.isEmpty)
        }
    }

    private func openWindowArtwork(width w: CGFloat, height h: CGFloat) -> some View {
        let open = room.openingRect
        let openRect = CGRect(x: open.minX * w, y: open.minY * h, width: open.width * w, height: open.height * h)
        let faceSize = min(openRect.width * 0.58, openRect.height * 0.72)

        return ZStack(alignment: .topLeading) {
            HouseImage(name: room.image, maxPixelSize: 420, contentMode: .fit)
                .frame(width: w, height: h)
                .scaleEffect(x: hovered && !reduceMotion ? 1.03 : 1.0, y: 1.0)
                .brightness(isDark ? -0.10 : 0)
                .saturation(isDark ? 0.85 : 1)

            if isDark {
                Rectangle()
                    .fill(HousePalette.warmWindowLight)
                    .frame(width: openRect.width, height: openRect.height)
                    .offset(x: openRect.minX, y: openRect.minY)
                    .allowsHitTesting(false)
            }

            ZStack(alignment: .bottom) {
                AIFace(ai: ai, size: faceSize)
                    .offset(x: (room.focus_x - 0.5) * openRect.width * 0.42, y: faceSize * 0.14)
            }
            .frame(width: openRect.width, height: openRect.height, alignment: .bottom)
            .clipped()
            .offset(x: openRect.minX, y: openRect.minY)
            .allowsHitTesting(false)
        }
        .animation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: false), value: isWorking)
    }

    private func restingSillArtwork(width w: CGFloat, height h: CGFloat) -> some View {
        let open = HouseRoomCatalog.shared.sillOpeningRect
        let openRect = CGRect(x: open.minX * w, y: open.minY * h, width: open.width * w, height: open.height * h)
        let faceSize = min(openRect.width * 0.42, openRect.height * 0.80)

        return ZStack(alignment: .topLeading) {
            HouseImage(name: HouseRoomCatalog.shared.sill_asleep, maxPixelSize: 360, contentMode: .fit)
                .frame(width: w, height: h)
                .overlay(
                    Color(.sRGB, red: isDark ? 0.12 : 0.70, green: isDark ? 0.16 : 0.75, blue: isDark ? 0.23 : 0.82, opacity: isDark ? 0.58 : 0.22)
                        .allowsHitTesting(false)
                        .mask(HouseImage(name: HouseRoomCatalog.shared.sill_asleep, maxPixelSize: 360, contentMode: .fit))
                )
                .saturation(isDark ? 0.55 : 0.72)

            AIFace(ai: ai, size: faceSize)
                .saturation(0.42)
                .opacity(isDark ? 0.54 : 0.72)
                .environment(\.livingAvatarStatic, true)
                .frame(width: openRect.width, height: openRect.height, alignment: .bottom)
                .offset(x: openRect.minX, y: openRect.minY - h * 0.04)
                .allowsHitTesting(false)
        }
    }
}

/// Group window: shows up to 3 member faces (working first), plain name, and "N at work" when several work.
/// Accepts dragged AIs directly onto the group window.
private struct HouseGroupWindowView: View {
    let group: AIGroupHere
    let room: HouseRoomCatalog.Room
    let workingCount: Int
    let faces: [AIInList]
    let isRestingTier: Bool
    let windowWidth: CGFloat
    let isDark: Bool
    let choices: [GroupChoice]
    let context: PopoverLookContext

    @ViewState private var hovered = false
    @ViewState private var isDropTargeted = false
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if DEBUG
    @Environment(\.drawProbe) private var probe
    #endif

    private var isOpen: Bool { workingCount > 0 && !isRestingTier }

    private var windowHeight: CGFloat {
        (windowWidth * (isOpen ? HouseLayout.windowRoomAspect : HouseLayout.sillAspect)).rounded(.up)
    }

    private var subtitle: String? {
        if workingCount > 1 { return "\(workingCount) at work" }
        if workingCount == 1 { return "Working" }
        if group.everybody.isEmpty { return "Empty" }
        return "Resting"
    }

    var body: some View {
        #if DEBUG
        probe?.built.append(group.id)
        #endif

        let hasNeeds = group.everybody.contains(where: \.needs)
        let vo = [group.name, subtitle, hasNeeds ? "needs you" : nil].compactMap { $0 }.joined(separator: ", ")

        return Button { context.hands.enter(group.id) } label: {
            VStack(spacing: 2) {
                ZStack(alignment: .topLeading) {
                    if isOpen {
                        openGroupArtwork(width: windowWidth, height: windowHeight)
                    } else {
                        closedGroupArtwork(width: windowWidth, height: windowHeight)
                    }
                    if isDropTargeted {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(HousePalette.dropHighlight)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isDark ? HousePalette.selectionOutlineDark : HousePalette.selectionOutline, lineWidth: 2)
                            )
                    }
                }
                .frame(width: windowWidth, height: windowHeight)

                VStack(spacing: 0) {
                    Text(group.name)
                        .font((isOpen ? (windowWidth < 130 ? Theme.Typography.caption : Theme.Typography.callout) : Theme.Typography.caption).weight(.semibold))
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if isOpen, let subtitle {
                        Text(subtitle)
                            .font(.system(size: windowWidth < 118 ? 10 : 11))
                            .foregroundStyle(HousePalette.wallInkSecondary(dark: isDark))
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }
                .frame(width: windowWidth, alignment: .center)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(HousePressStyle())
        .onHover { inside in
            withAnimation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: true)) {
                hovered = inside
            }
        }
        .dropDestination(for: String.self) { items, _ in
            let valid = items.filter { $0 != group.id }
            guard !valid.isEmpty else { return false }
            context.list.dropped(valid, at: .into(group.id))
            return true
        } isTargeted: { targeted in
            isDropTargeted = targeted
        }
        .contextMenu {
            AIGroupMenu(list: context.list, group: group, groups: context.list.choices(for: group.row, of: choices))
        }
        .accessibilityLabel(vo)
        .accessibilityActions {
            AIListActions(list: context.list, id: group.id, isPinned: group.row.isPinned, isInside: group.row.parent != nil)
        }
    }

    private func openGroupArtwork(width w: CGFloat, height h: CGFloat) -> some View {
        let open = room.openingRect
        let openRect = CGRect(x: open.minX * w, y: open.minY * h, width: open.width * w, height: open.height * h)
        let count = max(1, faces.count)
        let faceSize = min(openRect.width * (count == 1 ? 0.56 : count == 2 ? 0.44 : 0.36), openRect.height * 0.64)
        let spacing: CGFloat = count == 3 ? -faceSize * 0.16 : 4

        return ZStack(alignment: .topLeading) {
            HouseImage(name: room.image, maxPixelSize: 420, contentMode: .fit)
                .frame(width: w, height: h)
                .scaleEffect(x: hovered && !reduceMotion ? 1.03 : 1.0, y: 1.0)
                .brightness(isDark ? -0.10 : 0)
                .saturation(isDark ? 0.85 : 1)

            if isDark {
                Rectangle()
                    .fill(HousePalette.warmWindowLight)
                    .frame(width: openRect.width, height: openRect.height)
                    .offset(x: openRect.minX, y: openRect.minY)
                    .allowsHitTesting(false)
            }

            HStack(spacing: spacing) {
                ForEach(faces) { ai in
                    AIFace(ai: ai, size: faceSize, isClose: count >= 3)
                }
            }
            .offset(y: faceSize * 0.12)
            .frame(width: openRect.width, height: openRect.height, alignment: .bottom)
            .clipped()
            .offset(x: openRect.minX, y: openRect.minY)
            .allowsHitTesting(false)
        }
    }

    private func closedGroupArtwork(width w: CGFloat, height h: CGFloat) -> some View {
        let open = HouseRoomCatalog.shared.sillOpeningRect
        let openRect = CGRect(x: open.minX * w, y: open.minY * h, width: open.width * w, height: open.height * h)
        let count = max(1, faces.count)
        let faceSize = min(openRect.width * (count == 1 ? 0.42 : 0.30), openRect.height * 0.74)

        return ZStack(alignment: .topLeading) {
            HouseImage(name: HouseRoomCatalog.shared.sill_asleep, maxPixelSize: 360, contentMode: .fit)
                .frame(width: w, height: h)
                .overlay(
                    Color(.sRGB, red: isDark ? 0.12 : 0.70, green: isDark ? 0.16 : 0.75, blue: isDark ? 0.23 : 0.82, opacity: isDark ? 0.58 : 0.22)
                        .allowsHitTesting(false)
                        .mask(HouseImage(name: HouseRoomCatalog.shared.sill_asleep, maxPixelSize: 360, contentMode: .fit))
                )
                .saturation(isDark ? 0.55 : 0.72)

            if !faces.isEmpty {
                HStack(spacing: -faceSize * 0.18) {
                    ForEach(faces) { ai in
                        AIFace(ai: ai, size: faceSize, isClose: count > 1)
                            .saturation(0.42)
                            .opacity(isDark ? 0.54 : 0.72)
                            .environment(\.livingAvatarStatic, true)
                    }
                }
                .frame(width: openRect.width, height: openRect.height, alignment: .bottom)
                .offset(x: openRect.minX, y: openRect.minY - h * 0.04)
                .allowsHitTesting(false)
            }
        }
    }
}

/// Pinned street pavement at the bottom edge (always visible without scrolling).
/// Shows the sheet of paper with real answers when someone needs you, or the resting dog otherwise.
private struct HousePavementView: View {
    let width: CGFloat
    let streetHeight: CGFloat
    let needing: [AIInList]
    @Binding var expandAll: Bool
    let isDark: Bool
    let context: PopoverLookContext
    let choices: [GroupChoice]
    @ViewState private var dogLifted = false
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if needing.isEmpty {
            HouseStreetBackdrop(width: width, height: streetHeight, isDark: isDark)
                .overlay(alignment: .bottomTrailing) {
                    Button {
                        withAnimation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: true)) {
                            dogLifted.toggle()
                        }
                    } label: {
                        HouseImage(name: "collie", maxPixelSize: 360, contentMode: .fit)
                            .frame(width: min(100, width * 0.19))
                            .rotationEffect(
                                .degrees(dogLifted && !reduceMotion ? -6 : 0),
                                anchor: UnitPoint(x: 0.52, y: 0.78)
                            )
                            .offset(y: dogLifted && !reduceMotion ? -2 : 0)
                            .overlay(
                                Color(.sRGB, red: 0.14, green: 0.19, blue: 0.27, opacity: isDark ? 0.34 : 0)
                                    .allowsHitTesting(false)
                                    .mask(HouseImage(name: "collie", maxPixelSize: 360, contentMode: .fit))
                            )
                    }
                    .buttonStyle(HousePressStyle())
                    .padding(.trailing, Theme.Space.s24)
                    .padding(.bottom, 3)
                    .accessibilityLabel("Dog")
                    .accessibilitySortPriority(0)
                }
        } else {
            let shown = expandAll ? needing : Array(needing.prefix(HouseScene.maxShownQuestions))
            let extra = max(0, needing.count - HouseScene.maxShownQuestions)

            ZStack(alignment: .bottom) {
                HouseStreetBackdrop(width: width, height: max(streetHeight, 56), isDark: isDark)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, ai in
                        if index > 0 {
                            Rectangle()
                                .fill(HousePalette.sheetBorder(dark: isDark))
                                .frame(height: 0.5)
                        }
                        HouseQuestionRow(ai: ai, isDark: isDark, context: context, choices: choices)
                            .accessibilitySortPriority(3.0 - Double(index) * 0.01)
                    }

                    if extra > 0 {
                        let moreLabel = extra == 1 ? "1 more question" : "\(extra) more questions"
                        Button {
                            withAnimation(shotStatic ? nil : houseMotion(reduce: reduceMotion, snappy: true)) {
                                expandAll.toggle()
                            }
                        } label: {
                            Text(expandAll ? "Show less" : moreLabel)
                                .font(Theme.Typography.caption.weight(.semibold))
                                .foregroundStyle(HousePalette.wallInk(dark: isDark))
                                .frame(minHeight: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(HousePressStyle())
                        .accessibilityLabel(expandAll ? "Show less" : moreLabel)
                        .accessibilitySortPriority(2.9)
                    }
                }
                .padding(.horizontal, Theme.Space.s12)
                .padding(.vertical, 7)
                .frame(width: width, alignment: .leading)
                .background(HouseSheetBackdrop(isDark: isDark))
                .padding(.bottom, 5)
                .transition(.opacity)
            }
            .frame(width: width, alignment: .bottom)
            .background(HousePalette.wallBase(dark: isDark))
        }
    }
}

/// Compact row for an AI asking on the pavement sheet, with every real answer button wired to `hands.answer`.
private struct HouseQuestionRow: View {
    let ai: AIInList
    let isDark: Bool
    let context: PopoverLookContext
    let choices: [GroupChoice]
    @ViewState private var anchor = ActorHoverAnchorBox()
    @Environment(\.popoverShotStatic) private var shotStatic
    @Environment(\.openURL) private var openURL
    @Environment(\.macLook) private var look

    var body: some View {
        let questionText = ai.question?.displayQuestion ?? ai.activityLine ?? "Needs you"
        let vo = [ai.name, questionText, "needs you"].joined(separator: ", ")

        HStack(alignment: .center, spacing: Theme.Space.s8) {
            Button { context.hands.press(ai) } label: {
                AIFace(ai: ai, size: 28)
                    .background {
                        if !shotStatic { ActorHoverAnchorRepresentable(box: anchor).allowsHitTesting(false) }
                    }
            }
            .buttonStyle(HousePressStyle())
            .onHover { inside in context.hands.point(ai, inside, anchor) }
            .contextMenu { AIMenu(list: context.list, ai: ai, groups: choices, hands: context.hands) }
            .accessibilityLabel(vo)

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Text(ai.name)
                        .font(Theme.Typography.callout.weight(.semibold))
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .lineLimit(1)
                    Text(questionText)
                        .font(Theme.Typography.callout)
                        .foregroundStyle(HousePalette.wallInk(dark: isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                if let more = ai.question?.distinctSummary {
                    Text(more)
                        .font(Theme.Typography.caption)
                        .foregroundStyle(HousePalette.wallInkSecondary(dark: isDark))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

            Spacer(minLength: 4)

            if let question = ai.question {
                if question.quickActions.count <= 2 && question.proofURL == nil {
                    HStack(spacing: Theme.Space.s4) {
                        ForEach(question.quickActions) { choice in
                            ScreenLookTactileButton(
                                title: choice.label,
                                variant: choice.isPrimaryAction ? .primary : .subtle
                            ) {
                                context.hands.answer?(question, choice.id)
                            }
                            .accessibilityLabel("\(choice.label): \(question.title)")
                        }
                    }
                    .fixedSize(horizontal: true, vertical: false)
                } else {
                    WrapLayout(look: look, spacing: Double(Theme.Space.s4)) {
                        ForEach(question.quickActions) { choice in
                            ScreenLookTactileButton(
                                title: choice.label,
                                variant: choice.isPrimaryAction ? .primary : .subtle
                            ) {
                                context.hands.answer?(question, choice.id)
                            }
                            .accessibilityLabel("\(choice.label): \(question.title)")
                        }
                        if let proof = question.proofURL {
                            ScreenLookTactileButton(title: "Proof", symbol: "arrow.up.right.square", variant: .subtle) {
                                openURL(proof)
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct HouseStreetBackdrop: View {
    let width: CGFloat
    let height: CGFloat
    let isDark: Bool

    var body: some View {
        HouseImage(name: "street", maxPixelSize: 1320, contentMode: nil)
            .frame(width: width, height: height)
            .overlay(
                Color(.sRGB, red: 0.13, green: 0.17, blue: 0.24, opacity: isDark ? 0.68 : 0)
                    .allowsHitTesting(false)
            )
            .accessibilityHidden(true)
    }
}

private struct HouseSheetBackdrop: View {
    let isDark: Bool

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
        shape.fill(HousePalette.sheetSurface(dark: isDark))
            .overlay {
                if !isDark {
                    HouseImage(name: "cloth", maxPixelSize: 900, contentMode: .fill)
                        .opacity(0.24)
                        .allowsHitTesting(false)
                }
            }
            .clipShape(shape)
            .overlay(
                shape.strokeBorder(HousePalette.sheetBorder(dark: isDark), lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.36 : 0.14), radius: 8, y: 3)
    }
}

/// Tactile press style that sinks slightly by 1.5 pt without delaying taps.
private struct HousePressStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .offset(y: configuration.isPressed && !reduceMotion ? 1.5 : 0)
            .opacity(configuration.isPressed && reduceMotion ? 0.85 : 1)
            .animation(.easeOut(duration: 0.10), value: configuration.isPressed)
    }
}
