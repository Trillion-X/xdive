import AppKit
import Foundation
import QuartzCore
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@Suite(.serialized)
@MainActor
struct HouseTests {
    private static func makeAI(
        _ id: String,
        name: String? = nil,
        working: Bool = false,
        rests: Bool = false,
        speaking: Bool = false,
        needs: Bool = false,
        question: CoordinatorDecisionItem? = nil,
        outcome: String? = nil
    ) -> AIInList {
        var actor = ActorSeen(
            id: id,
            name: name ?? id,
            voice: nil,
            working_on: working ? "Working on task" : nil,
            speaking: speaking,
            provider: "claude",
            on_call: working || needs,
            sessionTitle: "Task for \(id)",
            lifecycle: working ? "active" : "idle_ready",
            atWork: working,
            rests: rests
        )
        actor.activity = outcome.map { AIAtWork(id: id, state: "finished", kind: "done", say: $0) }
        var ai = AIInList(key: "ai:\(id)", actor: actor, face: id)
        ai.question = question
        ai.needs = needs || question != nil
        return ai
    }

    private static func decision(_ id: String, title: String, createdAt: String) -> CoordinatorDecisionItem {
        CoordinatorDecisionItem(
            id: id,
            title: title,
            summary: "",
            status: "pending",
            choices: [CoordinatorDecisionChoice(id: "yes", label: "Approve", kind: "approve", variant: "primary")],
            createdAt: createdAt
        )
    }

    // MARK: Truth & placement

    @Test func windowOpensOnlyWhenSomebodyReallyWorks() {
        let working = Self.makeAI("w1", working: true)
        let speaking = Self.makeAI("s1", speaking: true)
        let resting = Self.makeAI("r1", working: false, rests: true)
        let idle = Self.makeAI("i1", working: false, rests: false)
        let finished = Self.makeAI("f1", working: true, outcome: "Done")
        let asking = Self.makeAI("q1", working: true, needs: true)

        #expect(HouseScene.isWorking(working) == true)
        #expect(HouseScene.isWorking(speaking) == true)
        #expect(HouseScene.isWorking(resting) == false)
        #expect(HouseScene.isWorking(idle) == false)
        #expect(HouseScene.isWorking(finished) == false)
        #expect(HouseScene.isWorking(asking) == false) // stands on pavement instead

        let all = [working, speaking, resting, idle, finished, asking]
        let things = all.map { AIThing.ai($0) }
        let scene = HouseScene.build(things: things, openGroup: nil, width: 548)

        #expect(scene.needing.map(\.id) == ["ai:q1"])
        #expect(scene.workingSlots.allSatisfy { $0.isOpen })
        #expect(scene.workingSlots.count == 2)
        #expect(scene.restingSlots.allSatisfy { !$0.isOpen })
        #expect(scene.restingSlots.count == 3)
    }

    @Test func questionsAreOrderedLongestWaitingFirstAndCollapsePastThree() {
        let qLate = Self.makeAI("a", question: Self.decision("1", title: "Late?", createdAt: "2026-12-29T07:50:00Z"))
        let qOldest = Self.makeAI("b", question: Self.decision("2", title: "Oldest?", createdAt: "2026-12-29T07:10:00Z"))
        let qSecond = Self.makeAI("c", question: Self.decision("3", title: "Second?", createdAt: "2026-12-29T07:20:00Z"))
        let qThird = Self.makeAI("d", question: Self.decision("4", title: "Third?", createdAt: "2026-12-29T07:30:00Z"))
        let qFourth = Self.makeAI("e", question: Self.decision("5", title: "Fourth?", createdAt: "2026-12-29T07:40:00Z"))

        let scene = HouseScene.build(
            things: [qLate, qOldest, qSecond, qThird, qFourth].map(AIThing.ai),
            openGroup: nil,
            width: 548
        )
        #expect(scene.needing.map(\.actor.id) == ["b", "c", "d", "e", "a"])
        #expect(scene.extraAskingCount == 2)
    }

    @Test func groupWindowStaysClosedWhenNobodyWorksAndShowsCountWhenSeveralWork() {
        let restingGroup = AIGroupHere(
            row: ListRow(id: "g-rest", isGroup: true, name: "Sleepers"),
            name: "Sleepers",
            things: [.ai(Self.makeAI("r1", rests: true)), .ai(Self.makeAI("r2", rests: true))]
        )
        let workingGroup = AIGroupHere(
            row: ListRow(id: "g-work", isGroup: true, name: "Builders"),
            name: "Builders",
            things: [
                .ai(Self.makeAI("w1", working: true)),
                .ai(Self.makeAI("w2", working: true)),
                .ai(Self.makeAI("w3", working: true)),
                .ai(Self.makeAI("w4", working: true)),
                .ai(Self.makeAI("r3", rests: true)),
            ]
        )

        let scene = HouseScene.build(
            things: [.group(restingGroup), .group(workingGroup)],
            openGroup: nil,
            width: 548
        )
        #expect(scene.restingSlots.count == 1)
        #expect(scene.restingSlots[0].isOpen == false)
        #expect(scene.workingSlots.count == 1)
        #expect(scene.workingSlots[0].isOpen == true)
        if case .group(_, _, let count, let faces) = scene.workingSlots[0] {
            #expect(count == 4)
            #expect(faces.count == 3)
            #expect(faces.allSatisfy { HouseScene.isWorking($0) })
        } else {
            Issue.record("expected working group slot")
        }
        #expect(scene.workingSlots[0].accessibilitySummary.contains("4 at work"))
    }

    @Test func emptySceneStillHasSolidGroundFloorAndNoFakeActivity() {
        let scene = HouseScene.build(things: [], openGroup: nil, width: 548)
        #expect(scene.needing.isEmpty)
        #expect(scene.workingSlots.isEmpty)
        #expect(scene.restingSlots.isEmpty)
        #expect(scene.floors.count == 1)
        #expect(scene.floors[0].isGround == true)
    }

    @Test func growsByWholeFloorsForOneToOneHundredAIs() {
        for count in [1, 3, 12, 45, 100] {
            let ais = (0..<count).map { Self.makeAI("ai-\($0)", working: $0 % 3 != 0, rests: $0 % 3 == 0) }
            let scene = HouseScene.build(things: ais.map(AIThing.ai), openGroup: nil, width: 548)
            let expectedRestingFloors = (scene.restingSlots.count + scene.restingPerFloor - 1) / scene.restingPerFloor
            let expectedWorkingFloors = (scene.workingSlots.count + scene.workingPerFloor - 1) / scene.workingPerFloor
            let expectedTotal = max(1, expectedRestingFloors + expectedWorkingFloors)
            #expect(scene.floors.count == expectedTotal)
            #expect(scene.floors.last?.isGround == true)
            let restingFloorIndices = scene.floors.enumerated().filter { $0.element.kind == .resting }.map(\.offset)
            let workingFloorIndices = scene.floors.enumerated().filter { $0.element.kind == .working }.map(\.offset)
            if let maxW = workingFloorIndices.max(), let minR = restingFloorIndices.min() {
                #expect(maxW < minR, "working floors come first under the roof, resting floors below")
            }
        }
        // Awake-count column rule (resting ones have small windows of their own).
        #expect(HouseScene.columns(for: 548, awakeCount: 1).working == 2)
        #expect(HouseScene.columns(for: 548, awakeCount: 2).working == 2)
        #expect(HouseScene.columns(for: 548, awakeCount: 3).working == 3)
        #expect(HouseScene.columns(for: 548, awakeCount: 18).working == 3)
        #expect(HouseScene.columns(for: 548, awakeCount: 19).working == 4)
        #expect(HouseScene.columns(for: 700, awakeCount: 2).working == 2)
        #expect(HouseScene.columns(for: 700, awakeCount: 3).working == 4)
        #expect(HouseScene.columns(for: 700, awakeCount: 18).working == 4)
        #expect(HouseScene.columns(for: 700, awakeCount: 19).working == 5)
    }

    @Test func visibleFloorsAlwaysEndOnWholeFloorPlusThinPeekAcrossAllSizes() {
        let awakeCounts = [1, 2, 3, 4, 5, 7, 12, 45]
        let widths: [CGFloat] = [480, 580, 700]
        let askingCounts = [0, 1, 3]
        // Same ceiling math as PopoverView.adaptiveMiddleSection (maxListHeight 700 - top row 62 - composer 108 - pad 16).
        let maxMiddle: CGFloat = 514

        for awake in awakeCounts {
            for width in widths {
                for asking in askingCounts {
                    var things: [AIThing] = []
                    for i in 0..<asking {
                        let q = Self.decision("q-\(i)", title: "Question \(i)?", createdAt: String(format: "2026-12-29T07:%02d:00Z", 10 + i))
                        things.append(.ai(Self.makeAI("q-\(i)", working: false, question: q)))
                    }
                    for i in 0..<awake {
                        things.append(.ai(Self.makeAI("w-\(i)", working: true)))
                    }
                    // Include resting AIs too so resting floors below working floors are exercised.
                    for i in 0..<4 {
                        things.append(.ai(Self.makeAI("r-\(i)", rests: true)))
                    }

                    let scene = HouseScene.build(things: things, openGroup: nil, width: width)
                    let roofH = HouseLayout.roofHeight(width: width)
                    let pavementH = HouseLayout.pavementHeight(
                        width: width,
                        askingSummaries: Array(repeating: false, count: asking),
                        hasExtra: false
                    )
                    let budget = maxMiddle - roofH - pavementH
                    let floorHeights = scene.floors.map { floor in
                        HouseLayout.floorHeight(
                            kind: floor.kind,
                            width: width,
                            workingCols: scene.workingPerFloor,
                            restingCols: scene.restingPerFloor,
                            isGround: floor.isGround
                        )
                    }
                    let slice = HouseLayout.visibleFloorsSlice(floorHeights: floorHeights, maxHeight: budget)
                    let wholeSum = floorHeights.prefix(slice.wholeFloors).reduce(0, +)

                    #expect(slice.wholeFloors >= 1, "awake=\(awake) width=\(width) asking=\(asking): first floor must fit whole")
                    #expect(slice.height <= budget + 0.5, "awake=\(awake) width=\(width) asking=\(asking): exceeded budget")
                    if slice.isClipped {
                        #expect(slice.peek >= 0 && slice.peek <= HouseLayout.maxPeekStrip,
                                "awake=\(awake) width=\(width) asking=\(asking): peek \(slice.peek) must be <= \(HouseLayout.maxPeekStrip)")
                        #expect(abs(slice.height - (wholeSum + slice.peek)) < 0.5)
                    } else {
                        #expect(slice.wholeFloors == floorHeights.count)
                        #expect(slice.peek == 0)
                        #expect(abs(slice.height - wholeSum) < 0.5)
                    }
                }
            }
        }
    }

    @Test func roomAssignmentIsStableAndComesFromDataFile() {
        let catalog = HouseRoomCatalog.shared
        #expect(catalog.rooms.count == 6)
        let first = catalog.room(for: "custom-team-alpha")
        let second = catalog.room(for: "custom-team-alpha")
        #expect(first == second)
        if let favoritesAssigned = catalog.assignments["favorites"] {
            #expect(catalog.room(for: "favorites").id == favoritesAssigned)
        }
    }

    @Test func voiceOverSummaryMatchesPlainFormat() {
        let working = HouseSlot.ai(Self.makeAI("w1", name: "Ada", working: true), room: HouseRoomCatalog.shared.rooms[0], isWorking: true)
        #expect(working.accessibilitySummary == "Ada, Working on task")

        var restingActor = Self.makeAI("r1", name: "Cleo", rests: true)
        restingActor = AIInList(key: restingActor.key, actor: {
            var a = restingActor.actor
            a.sessionTitle = nil
            return a
        }(), face: restingActor.face)
        let resting = HouseSlot.ai(restingActor, room: HouseRoomCatalog.shared.rooms[0], isWorking: false)
        #expect(resting.accessibilitySummary == "Cleo, Resting")
    }

    // MARK: Optional look seam

    @Test func standardIsDefaultAndRememberedAndMissingFallsBackToStandard() throws {
        let suite = "ai.xdive.popover-look-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PopoverLookStore(store: defaults)
        #expect(store.selectedID == PopoverLookStore.standardID)
        #expect(store.activeLook().name == "Standard")

        // Switch to House and verify persistence.
        store.selectedID = PopoverLookStore.houseID
        let reloaded = PopoverLookStore(store: defaults)
        #expect(reloaded.selectedID == PopoverLookStore.houseID)

        // Missing look ID falls back to Standard.
        defaults.set("nonexistent-look", forKey: PopoverLookStore.storageKey)
        let fallback = PopoverLookStore(store: defaults)
        #expect(fallback.selectedID == PopoverLookStore.standardID)

        // Third look registers without touching PopoverView.
        reloaded.register(PopoverLookDefinition(id: "compact", name: "Compact", makeView: { ctx in AnyView(EmptyView()) }))
        reloaded.selectedID = "compact"
        #expect(reloaded.activeLook().name == "Compact")

        // Searching always forces Standard list.
        #expect(reloaded.activeLook(forcingStandard: true).id == PopoverLookStore.standardID)
    }

    @Test func emptyHouseExposesQuickAddChoicesAndBringInRow() {
        let catalog = PeerCatalogPayload(groups: [
            PeerCatalogGroup(kind: "cli", label: "CLI", items: [
                PeerCatalogItem(id: "claude-code", name: "Claude Code", harnessKind: "cli", provider: "anthropic", installed: true),
                PeerCatalogItem(id: "codex", name: "Codex", harnessKind: "cli", provider: "openai", installed: true),
                PeerCatalogItem(id: "gemini-cli", name: "Gemini CLI", harnessKind: "cli", provider: "gemini", installed: true),
                PeerCatalogItem(id: "opencode", name: "OpenCode", harnessKind: "cli", provider: "opencode", installed: true),
            ])
        ])
        var joinedID: String?
        var morePressed = false
        let ctx = PopoverEmptyContext(
            width: 548,
            readyToJoin: catalog.readyToJoin,
            joiningID: nil,
            onJoin: { joinedID = $0.id },
            onMore: { morePressed = true },
            bringInRow: AnyView(Text("Bring in your AI")),
            fallback: AnyView(Text("Fallback"))
        )
        let view = HouseEmptyView(context: ctx)
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true)
        #expect(ImageRenderer(content: view).cgImage != nil)
        ctx.onJoin(catalog.readyToJoin[0])
        #expect(joinedID == "claude-code")
        ctx.onMore()
        #expect(morePressed == true)
    }

    @Test func standardLookDecodesZeroHouseImages() {
        HouseAssets.clearCache()
        let suite = "ai.xdive.house-zero-cost.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defer { defaults.removePersistentDomain(forName: suite) }

        let lookStore = PopoverLookStore(store: defaults)
        #expect(lookStore.selectedID == PopoverLookStore.standardID)
        let list = AIList(store: defaults)
        let memory = ListMemory()
        let ctx = PopoverLookContext(list: list, ais: [Self.makeAI("a1", working: true)], width: 548, memory: memory, hands: AIHands())
        let view = lookStore.view(context: ctx)
        let renderer = ImageRenderer(content: view.environment(\.popoverShotStatic, true).environment(\.livingAvatarStatic, true))
        _ = renderer.cgImage
        #expect(HouseAssets.decodedCount == 0)
    }

    /// The wall and a window can ask for the same picture almost at once, and the picture can be there before a part of the house appears.
    @Test func aPictureReachesEveryPartOfTheHouseThatWaitsForIt() async throws {
        HouseAssets.clearCache()
        var got: [String] = []
        HouseAssets.prewarm(["cloth"])
        HouseAssets.loadAsync(named: "cloth") { if $0 != nil { got.append("first") } }
        HouseAssets.loadAsync(named: "cloth") { if $0 != nil { got.append("second") } }
        for _ in 0..<300 where got.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(got == ["first", "second"])
        HouseAssets.loadAsync(named: "cloth") { if $0 != nil { got.append("later") } }
        #expect(got.last == "later")
    }

    @Test func speedComparisonStandardVsHouse() {
        func measure(lookID: String, count: Int) -> Double {
            let suite = "ai.xdive.house-speed.\(UUID().uuidString)"
            let defaults = UserDefaults(suiteName: suite) ?? .standard
            defer { defaults.removePersistentDomain(forName: suite) }
            let list = AIList(store: defaults)
            let ais = (0..<count).map { Self.makeAI("ai-\($0)", name: "AI \($0)", working: $0 % 3 != 0, rests: $0 % 3 == 0) }
            list.know(ais.map(\.actor))
            let memory = ListMemory()
            let ctx = PopoverLookContext(list: list, ais: ais, width: 548, memory: memory, hands: AIHands())
            let lookStore = PopoverLookStore(store: defaults)
            let view = lookStore.view(context: ctx, overrideID: lookID)
                .environment(\.popoverLookOverride, lookID)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
                .frame(width: 548, height: 600)
            let start = ContinuousClock.now
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            _ = renderer.cgImage
            let elapsed = ContinuousClock.now - start
            return Double(elapsed.components.seconds) * 1000.0 + Double(elapsed.components.attoseconds) / 1e15
        }

        for count in [45, 100] {
            let stdMs = measure(lookID: PopoverLookStore.standardID, count: count)
            let houseMs = measure(lookID: PopoverLookStore.houseID, count: count)
            print(String(format: "HOUSE_SPEED count=%d standard_ms=%.1f house_ms=%.1f", count, stdMs, houseMs))
        }
    }

    @Test func houseScrolls45AIsInOffScreenPopover() async throws {
        let suite = "ai.xdive.house-scroll-45.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        state.keyIsSaved = { _ in true }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.status = .connected
        state.onSoundCue = { _ in }
        state.actors = (0..<45).map { i in
            let works = i < 34
            return ActorSeen(
                id: String(format: "seat:%03d", i),
                name: "AI \(i)",
                voice: nil,
                working_on: works ? "Working on task \(i)" : nil,
                speaking: false,
                provider: ["claude", "openai", "gemini"][i % 3],
                on_call: false,
                sessionTitle: "Task \(i)",
                lifecycle: works ? "active" : "idle_ready",
                atWork: works
            )
        }
        state.aiList.know(state.actors)
        state.aiList.go(to: .room("__init__"))
        state.aiList.go(to: .room("main"))
        #expect(OrganizedActorsView.available(state.liveAgents).count == 45)

        final class QuietWindow: NSWindow {
            override var occlusionState: NSWindow.OcclusionState { .visible }
            override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
        }
        let openStart = ContinuousClock.now
        let view = PopoverView(state: state, preferredWidth: PopoverView.fixedWidth).peopleHoverPopoverView
            .frame(maxHeight: PopoverView.maxListHeight)
            .environment(\.popoverLookOverride, PopoverLookStore.houseID)
            .environment(\.livingAvatarStatic, true)
        let host = NSHostingController(rootView: view)
        host.sizingOptions = [.preferredContentSize]
        let window = QuietWindow(contentViewController: host)
        defer {
            window.orderOut(nil)
            window.contentViewController = nil
        }
        window.styleMask = [.borderless]
        window.setFrameOrigin(NSPoint(x: -30000, y: -30000))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        CATransaction.flush()
        let openElapsed = ContinuousClock.now - openStart
        let openMs = Double(openElapsed.components.seconds) * 1000.0 + Double(openElapsed.components.attoseconds) / 1e15

        // Find the House vertical ScrollView.
        func findScroll(_ v: NSView?) -> NSScrollView? {
            guard let v else { return nil }
            if let sv = v as? NSScrollView, sv.hasVerticalScroller || (sv.documentView?.frame.height ?? 0) > sv.contentSize.height + 10 {
                return sv
            }
            for sub in v.subviews {
                if let found = findScroll(sub) { return found }
            }
            return nil
        }
        try await Task.sleep(for: .milliseconds(250))
        window.layoutIfNeeded()
        window.displayIfNeeded()
        try await withAScreenReader {
            try await settle(window)
            try #require(labels(in: window.contentView).contains("Dog"), "People must display House when that look is selected")
        }
        let scroll = findScroll(window.contentView)
        var stepTimes: [Double] = []
        if let scroll {
            let maxY = max(0, (scroll.documentView?.frame.height ?? 0) - scroll.contentSize.height)
            for step in 0..<20 {
                let y = min(maxY, CGFloat(step) * 24)
                let t0 = ContinuousClock.now
                scroll.contentView.scroll(to: NSPoint(x: 0, y: y))
                scroll.reflectScrolledClipView(scroll.contentView)
                window.layoutIfNeeded()
                window.displayIfNeeded()
                CATransaction.flush()
                let dt = ContinuousClock.now - t0
                stepTimes.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)
            }
            print(String(format: "HOUSE_SCROLL_45 open_ms=%.1f content_h=%.0f view_h=%.0f max_y=%.0f step_avg_ms=%.2f step_max_ms=%.2f",
                         openMs, scroll.documentView?.frame.height ?? 0, scroll.contentSize.height, maxY,
                         stepTimes.reduce(0, +) / Double(max(1, stepTimes.count)),
                         stepTimes.max() ?? 0))
            #expect(maxY > 0, "45 AIs in House must scroll")
        } else {
            print(String(format: "HOUSE_SCROLL_45 open_ms=%.1f scroll_view=not_found", openMs))
            Issue.record("House vertical NSScrollView not found")
        }
    }
}
