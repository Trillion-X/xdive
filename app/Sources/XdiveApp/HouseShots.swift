import AppKit
import QuartzCore
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// Off-screen screenshot runner for the optional House popover look.
/// Captures through a real hosted off-screen `NSWindow` (`NSHostingController` + `cacheDisplay`)
/// so native controls, `GivesWay`, scrolling floors, the question strip, and the message field
/// match the live popover layout.
@MainActor enum HouseShots {
    static let scenarios = ["nobody", "1", "3", "5", "12", "45", "resting", "w480", "w700"]

    private static let names = [
        "Ada", "Bram", "Cleo", "Dune", "Echo", "Fern", "Gus", "Halo",
        "Iris", "Juno", "Kit", "Lumen", "Moss", "Nova", "Opal", "Pip",
        "Quinn", "Reed", "Sage", "Tess", "Uma", "Vale", "Wren", "Yuki",
    ]
    private static let tasks = [
        "Updating login screen",
        "Checking build logs",
        "Writing release notes",
        "Reviewing layout tests",
        "Drafting onboarding steps",
        "Organizing image files",
        "Fixing scroll position",
        "Running unit tests",
    ]
    private static let providers = ["claude", "openai", "gemini", "cursor"]

    private final class OffScreenWindow: NSWindow {
        override var occlusionState: NSWindow.OcclusionState { .visible }
        override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
    }

    static func run(outDir: URL) -> Never {
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        HouseAssets.prewarmSync()

        for scenario in scenarios {
            for isDark in [false, true] {
                let theme = isDark ? "dark" : "light"
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                NSApplication.shared.appearance = appearance
                let scheme: ColorScheme = isDark ? .dark : .light
                let (state, width, maxHeight) = buildState(for: scenario)

                let root = PopoverView(
                    state: state,
                    maximumHeight: maxHeight,
                    preferredWidth: width,
                    onToggleDock: {}
                )
                .environment(\.popoverLookOverride, PopoverLookStore.houseID)
                .environment(\.popoverShotStatic, false)
                .environment(\.livingAvatarStatic, true)
                .environment(\.colorScheme, scheme)
                .padding(16)
                .background(isDark ? srgb(0x0B0F15) : srgb(0xE1DCD1))

                let host = NSHostingController(rootView: root)
                let window = OffScreenWindow(contentViewController: host)
                window.styleMask = [.borderless]
                window.isOpaque = true
                window.backgroundColor = isDark
                    ? NSColor(srgbRed: 0x0B / 255.0, green: 0x0F / 255.0, blue: 0x15 / 255.0, alpha: 1)
                    : NSColor(srgbRed: 0xE1 / 255.0, green: 0xDC / 255.0, blue: 0xD1 / 255.0, alpha: 1)
                window.appearance = appearance
                window.setFrameOrigin(NSPoint(x: -30000, y: -30000))

                for _ in 0..<4 {
                    let fit = host.sizeThatFits(in: CGSize(width: width + 32, height: maxHeight + 32))
                    let targetW = width + 32
                    let targetH = min(maxHeight + 32, max(240, ceil(fit.height)))
                    window.setContentSize(NSSize(width: targetW, height: targetH))
                    window.layoutIfNeeded()
                    RunLoop.main.run(until: Date().addingTimeInterval(0.08))
                    window.displayIfNeeded()
                    CATransaction.flush()
                }

                let file = outDir.appendingPathComponent("house-\(scenario)-\(theme).png")
                if let view = window.contentView {
                    view.layoutSubtreeIfNeeded()
                    if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: file)
                            print(file.path)
                        } else {
                            fputs("failed to encode \(file.path)\n", stderr)
                        }
                    } else {
                        fputs("failed to capture \(file.path)\n", stderr)
                    }
                }
                window.orderOut(nil)
                window.contentViewController = nil
            }
        }

        // Capture the Settings → Appearance "Look" row in both light and dark modes.
        for isDark in [false, true] {
            let theme = isDark ? "dark" : "light"
            let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
            NSApplication.shared.appearance = appearance
            let scheme: ColorScheme = isDark ? .dark : .light
            let width: CGFloat = 520

            let root = PopoverLookPickerRow()
                .frame(width: width)
                .padding(16)
                .background(isDark ? srgb(0x16191F) : srgb(0xF5F4F1))
                .environment(\.colorScheme, scheme)

            let host = NSHostingController(rootView: root)
            let window = OffScreenWindow(contentViewController: host)
            window.styleMask = [.borderless]
            window.isOpaque = true
            window.backgroundColor = isDark
                ? NSColor(srgbRed: 0x16 / 255.0, green: 0x19 / 255.0, blue: 0x1F / 255.0, alpha: 1)
                : NSColor(srgbRed: 0xF5 / 255.0, green: 0xF4 / 255.0, blue: 0xF1 / 255.0, alpha: 1)
            window.appearance = appearance
            window.setFrameOrigin(NSPoint(x: -30000, y: -30000))

            for _ in 0..<3 {
                let fit = host.sizeThatFits(in: CGSize(width: width + 32, height: 300))
                window.setContentSize(NSSize(width: width + 32, height: max(80, ceil(fit.height))))
                window.layoutIfNeeded()
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                window.displayIfNeeded()
                CATransaction.flush()
            }

            let file = outDir.appendingPathComponent("settings-look-\(theme).png")
            if let view = window.contentView {
                view.layoutSubtreeIfNeeded()
                if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                    view.cacheDisplay(in: view.bounds, to: rep)
                    if let png = rep.representation(using: .png, properties: [:]) {
                        try? png.write(to: file)
                        print(file.path)
                    } else {
                        fputs("failed to encode \(file.path)\n", stderr)
                    }
                } else {
                    fputs("failed to capture \(file.path)\n", stderr)
                }
            }
            window.orderOut(nil)
            window.contentViewController = nil
        }

        exit(0)
    }

    private static func makeAI(
        index: Int,
        working: Bool,
        rests: Bool = false,
        speaking: Bool = false,
        workText: String? = nil,
        question: String? = nil,
        questionID: String? = nil
    ) -> ActorSeen {
        let base = names[index % names.count]
        let name = index < names.count ? base : "\(base) \(index / names.count + 1)"
        var actor = ActorSeen(
            id: String(format: "sample:%03d", index),
            name: name,
            voice: nil,
            working_on: working ? (workText ?? tasks[index % tasks.count]) : nil,
            speaking: speaking,
            provider: providers[index % providers.count],
            on_call: true,
            sessionTitle: tasks[index % tasks.count],
            lifecycle: working ? "active" : "idle_ready",
            sessionId: "sample-chat-\(index)",
            harnessId: providers[index % providers.count],
            atWork: working,
            rests: rests
        )
        actor.question = question
        actor.questionID = questionID
        return actor
    }

    private static func decision(
        id: String,
        actor: ActorSeen,
        title: String,
        summary: String,
        createdAt: String,
        choices: [(String, String, Bool)]
    ) -> CoordinatorDecisionItem {
        CoordinatorDecisionItem(
            id: id,
            title: title,
            summary: summary,
            madeBy: actor.name,
            actorName: actor.name,
            workerID: actor.id,
            status: "pending",
            choices: choices.map { CoordinatorDecisionChoice(id: $0.0, label: $0.1, kind: $0.2 ? "approve" : "custom", variant: $0.2 ? "primary" : nil) },
            createdAt: createdAt
        )
    }

    private static func baseState() -> AppState {
        let suite = "ai.xdive.house-shots.\(UUID().uuidString)"
        let store = UserDefaults(suiteName: suite) ?? .standard
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
        state.controlSocketSend = { _, _, _ in ["ok": true] }
        state.status = .connected
        state.label = .idle
        state.tasks = []
        state.answer = nil
        state.onSoundCue = { _ in }
        state.overlay.model.micLevel = 0
        return state
    }

    private static func roomOf(_ count: Int, workingCount: Int, asking: Int, state: AppState) {
        let questions = [
            "Run the full test suite?",
            "Use the smaller footer spacing?",
            "Update the changelog draft?",
            "Archive the old branch?",
        ]
        let list = (0..<count).map { i in
            let isAsk = i < asking
            let works = i < workingCount
            return makeAI(
                index: i,
                working: works,
                rests: !works && !isAsk,
                speaking: i == asking && count > 1,
                question: isAsk ? questions[i % questions.count] : nil,
                questionID: isAsk ? "q-\(i)" : nil
            )
        }
        state.actors = list
        if asking > 0 {
            state.pendingDecisions = (0..<min(asking, list.count)).map { i in
                decision(
                    id: "q-\(i)",
                    actor: list[i],
                    title: list[i].question ?? "Needs you",
                    summary: i == 0 ? "Waiting for your answer." : "",
                    createdAt: String(format: "2026-12-29T07:%02d:00Z", 10 + i * 7),
                    choices: [("approve", "Approve", true), ("skip", "Skip", false)]
                )
            }
        }
        state.aiList.know(state.actors)
        state.aiList.go(to: .room("__init__"))
        state.aiList.go(to: .room("main"))
    }

    private static func sampleCatalog() -> PeerCatalogPayload {
        PeerCatalogPayload(groups: [
            PeerCatalogGroup(kind: "cli", label: "CLI", items: [
                PeerCatalogItem(id: "claude-code", name: "Claude Code", harnessKind: "cli", provider: "anthropic", installed: true),
                PeerCatalogItem(id: "codex", name: "Codex", harnessKind: "cli", provider: "openai", installed: true),
                PeerCatalogItem(id: "gemini-cli", name: "Gemini CLI", harnessKind: "cli", provider: "gemini", installed: true),
                PeerCatalogItem(id: "opencode", name: "OpenCode", harnessKind: "cli", provider: "opencode", installed: true),
            ])
        ])
    }

    private static func buildState(for scenario: String) -> (AppState, CGFloat, CGFloat) {
        let state = baseState()
        switch scenario {
        case "nobody":
            state.actors = []
            state.peerCatalog = sampleCatalog()
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "1":
            roomOf(1, workingCount: 1, asking: 0, state: state)
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "3":
            roomOf(3, workingCount: 3, asking: 0, state: state)
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "5":
            // 3 awake, 1 asking, 1 resting -> all 3 awake stand on ONE whole floor.
            roomOf(5, workingCount: 4, asking: 1, state: state)
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "12":
            roomOf(12, workingCount: 9, asking: 1, state: state)
            state.aiList.group([AIList.key(of: state.actors[2]), AIList.key(of: state.actors[3]), AIList.key(of: state.actors[4])])
            if let gid = state.aiList.arrangement.rows.first(where: \.isGroup)?.id {
                state.aiList.rename(gid, "Design")
                state.aiList.naming = nil
            }
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "45":
            roomOf(45, workingCount: 34, asking: 4, state: state)
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "resting":
            roomOf(5, workingCount: 2, asking: 0, state: state)
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)

        case "w480":
            roomOf(12, workingCount: 9, asking: 1, state: state)
            return (state, PopoverView.minWidth, PopoverView.maxListHeight)

        case "w700":
            roomOf(12, workingCount: 9, asking: 1, state: state)
            return (state, PopoverView.maxWidth, PopoverView.maxListHeight)

        default:
            return (state, PopoverView.fixedWidth, PopoverView.maxListHeight)
        }
    }

    private static func srgb(_ hex: UInt32, opacity: Double = 1) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: opacity
        )
    }
}
