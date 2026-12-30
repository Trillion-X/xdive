import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

/// `XdiveApp --shot NAME --out FILE`: draw one screen with sample data into a file, so the design can be checked against
/// the mock. No brain, no microphone, no prompts.
enum Shots {
    static var keep: [AnyObject] = []
    static let suite = "ai.xdive.app.shots"

    /// Sample settings go to a throwaway suite. They used to go to the user's
    /// own settings: a shot of the dry-run page left the real install on the
    /// Demo model, which plans and never acts.
    static func isolateSettings(store given: UserDefaults? = nil) {
        guard let store = given ?? UserDefaults(suiteName: suite) else { exit(2) }
        if given == nil { store.removePersistentDomain(forName: suite) }
        AppState.store = store
        AvatarStyleStore.setDefaults(store)
        HistoryStore.enabled = false
    }

    @MainActor static func run(name: String, argv: [String]) {
        isolateSettings()
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        func option(_ key: String) -> String? {
            argv.firstIndex(of: key).flatMap { $0 + 1 < argv.count ? argv[$0 + 1] : nil }
        }
        guard let out = option("--out").map({ URL(fileURLWithPath: $0) }) else {
            fputs("--shot \(name) needs --out FILE\n", stderr)
            exit(2)
        }
        let isDark = option("--theme") == "dark"
        let scheme: ColorScheme = isDark ? .dark : .light
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if argv.contains("--theme") {
            app.appearance = appearance
        }
        let state = sample()

        func draw(_ screen: some View, scale: CGFloat = 2) -> Never {
            let renderer = ImageRenderer(content: screen.environment(\.colorScheme, scheme))
            renderer.scale = scale
            var drawn: CGImage?
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                drawn = renderer.cgImage
            }
            save(drawn.map(NSBitmapImageRep.init(cgImage:)), to: out)
            exit(0)
        }

        let w: NSWindow
        switch name {
        case "popover", "popover-idle", "popover-8-actors",
             "popover-chat-typing", "popover-chat-voice", "popover-chat-working":
            configurePopoverShot(name: name, state: state)
            let live = argv.contains("--live")
            if live { useLiveRoom(state, option: option) }
            draw(popoverPreviewCanvas(
                state: state,
                isDark: isDark,
                isSample: !live,
                coordinatorChatExpanded: name.hasPrefix("popover-chat-"),
                initialInlineChatDraft: name == "popover-chat-typing" ? "Check on @Neon and @Robbie" : ""
            )
            .environment(\.popoverShotStatic, true)
            .environment(\.livingAvatarStatic, true))
        case "popover-notices":
            // A hosting view that no window shows: a scroll view's rows are drawn too (ImageRenderer leaves them out).
            let host = NSHostingView(rootView: noticesPreviewCanvas(isDark: isDark).environment(\.colorScheme, scheme))
            host.appearance = appearance
            host.frame = NSRect(x: 0, y: 0, width: 364, height: 444)
            host.layoutSubtreeIfNeeded()
            let picture = host.bitmapImageRepForCachingDisplay(in: host.bounds)
            picture.map { host.cacheDisplay(in: host.bounds, to: $0) }
            save(picture, to: out)
            exit(0)
        case "triangle-zoom":
            configurePopoverShot(name: "popover-idle", state: state)
            draw(triangleZoomPreviewCanvas(state: state, isDark: isDark)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true), scale: 3)
        case "chips-zoom":
            draw(chipsZoomPreviewCanvas(isDark: isDark)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true), scale: 3)
        case "speech-bubble":
            draw(speechBubblePreviewCanvas(isDark: isDark))
        case "holo-card":
            draw(MembershipCardSheet(model: .previewSample(), isStatic: true, showCloseButton: false)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 22, y: 12)
                .padding(24)
                .background(isDark ? srgb(0x08090C) : srgb(0xE8E2D6))
                .environment(\.profileShotStatic, true))
        case "globs-vs-characters":
            AvatarStyleStore.shared.style = .globs
            state.activeProfileName = "Alex Mercer"
            draw(globsVsCharactersPreviewCanvas(state: state, isDark: isDark)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
                .environment(\.profileShotStatic, true))
        case "profiles":
            draw(ProfileSetupView(state: state, controller: .previewSample())
                .frame(width: 560, alignment: .topLeading)
                .background(isDark ? srgb(0x141414) : srgb(0xFFFDF8))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 20, y: 10)
                .padding(24)
                .background(isDark ? srgb(0x08090C) : srgb(0xE8E2D6))
                .environment(\.profileShotStatic, true))
        case "gestures-studio", "gestures-walkthrough-rep1", "gestures-walkthrough-done":
            let shotDir = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-shot-gestures-\(UUID().uuidString)")
            try? FileManager.default.createDirectory(at: shotDir, withIntermediateDirectories: true)
            let shotCatalog = GesturePoolCatalog(xdiveDir: shotDir)
            let shotHabits = GestureHabitStore(fileURL: shotDir.appendingPathComponent("gesture-habits.json"))
            shotHabits.recordPracticeCompletion(templateId: "desk_knock", reps: 2, targetReps: 2, isReal: true)
            if name == "gestures-walkthrough-done" {
                shotHabits.recordPracticeCompletion(templateId: "whistle_up", reps: 2, targetReps: 2, isReal: true)
            }
            let shotTriggers = ProfileTriggersStore(fileURL: shotDir.appendingPathComponent("profile-triggers.json"))
            let shotLesson = SoundLesson(ask: { _ in [:] }, listen: { _, _ in {} }, mayListen: { true })
            let initialPhase: GestureWalkthroughPhase = {
                switch name {
                case "gestures-walkthrough-rep1":
                    return .practicing(rep: 1, target: 2, feedback: "Got it. One more time, your own way.")
                case "gestures-walkthrough-done":
                    return .completed(realReps: 2)
                default:
                    return .browsing
                }
            }()
            let shotSession = GestureWalkthroughSession(
                catalog: shotCatalog,
                habits: shotHabits,
                triggers: shotTriggers,
                soundLesson: shotLesson,
                askService: { _ in [:] },
                listenMic: { _, _ in {} },
                initialTemplateID: "whistle_up",
                initialPhase: initialPhase,
                isHeadlessStatic: true
            )
            if name == "gestures-walkthrough-rep1" {
                shotSession.liveSignalLevel = 0.62
            }
            draw(GesturePoolStudioView(session: shotSession, onClose: {})
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 22, y: 12)
                .padding(24)
                .background(isDark ? srgb(0x08090C) : srgb(0xE8E2D6))
                .environment(\.profileShotStatic, true))
        case _ where name == "first-minute" || name.hasPrefix("first-minute-"):
            // One card of `first-minute.json`: first-minute (hello), first-minute-eyes, first-minute-hands-on, … -hands-yes and -eyes-yes are the
            // moment after "Allow", before macOS asks, `--after` so many seconds. first-minute-all draws them all into the folder `--out`.
            // `--desk`: a picture of a desktop to stand on, `--size`: how big it is.
            let card = name == "first-minute" ? "hello" : String(name.dropFirst("first-minute-".count)), sides = option("--size")?.split(separator: "x").compactMap { Double($0) } ?? [1470, 956]
            let desk = option("--desk").flatMap { NSImage(contentsOfFile: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }, size = CGSize(width: sides[0], height: sides[1])
            let look: FirstMinuteLook = MacLook.current.rows()
            for one in card == "all" ? look.cards.keys.sorted().filter({ look.cards[$0]?.title != "" }) + ["hands-yes", "eyes-yes", "hi-asks"] : [card] {
                let picture = SampleFirstMinute.picture(showing: one, after: option("--after").flatMap(Double.init), on: size, desk: desk, isDark: isDark)
                save(picture.map(NSBitmapImageRep.init(cgImage:)), to: card == "all" ? out.appendingPathComponent("\(one).png") : out)
            }
            exit(0)
        case "show":
            // Moments of the film before the steps, into the folder `--out`: `--at 43,60`. `--waited 2`: so long it has waited there for their click. `--desk` and `--size` as above.
            let sides = option("--size")?.split(separator: "x").compactMap { Double($0) } ?? [1470, 956]
            let desk = option("--desk").flatMap { NSImage(contentsOfFile: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }
            for time in option("--at")?.split(separator: ",").compactMap({ Double($0) }) ?? [] {
                let picture = SampleFirstMinute.film(at: time, waited: option("--waited").flatMap(Double.init), on: CGSize(width: sides[0], height: sides[1]), desk: desk, isDark: isDark, scale: option("--scale").flatMap(Double.init) ?? 1)
                save(picture.map(NSBitmapImageRep.init(cgImage:)), to: out.appendingPathComponent("show-\(time).png"))
            }
            exit(0)
        case _ where name.hasPrefix("ask-to-see"):
            // The question in small: ask-to-see (the first time), -new (one more company), -app (only one app, none picked), -picked,
            // -long (everything goes somewhere) and -wants (an AI wants to look).
            let how = name.dropFirst("ask-to-see".count)
            state.status = .off
            state.consent = .init(accepted: how == "-new" ? ["OpenAI"] : how == "-long" ? [] : nil)
            state.brainGoesTo = how == "-new" ? ["words": "Anthropic"]
                : how == "-long" ? ["words": "Anthropic", "pictures": "your server at studio.example.com", "speech": "OpenAI", "voice": "OpenAI"] : [:]
            let question = AskToSee(state: state)
            if how == "-wants" {
                state.handleCoordinatorActivityEvent(type: "actors:updated", payload: ["actors": [["id": "juno", "name": "Juno", "provider": "claude"]]])
                state.aiWantsToLook("juno")
            }
            if ["-app", "-picked"].contains(how) { (question.capture, question.app) = (.app, how == "-picked" ? "Safari" : "") }
            draw(AskToSeeView(question: question, state: state, isStill: true)
                .shadow(color: .black.opacity(0.45), radius: 30, y: 16).padding(64).background(isDark ? srgb(0x1B1D22) : srgb(0xC9D3DE)))
        case "an-ai-asks", "an-ai-asks-long":
            // What an AI wants to do, on the small card. -long: what would happen takes more than eight lines.
            let long = (1...24).map { "rm ~/Downloads/holiday-\($0).zip" }.joined(separator: "\n")
            w = NSWindow(contentViewController: NSHostingController(rootView: ConfirmPill(
                summary: name.hasSuffix("long") ? "Juno wants to tidy up Downloads." : "Juno wants to list files in Downloads.", exactly: name.hasSuffix("long") ? long : "ls -lt ~/Downloads",
                remaining: 104, who: "Juno", onApprove: { _ in }, onCancel: {}
            ).padding(40).background(isDark ? srgb(0x1B1D22) : srgb(0xC9D3DE)).environment(\.colorScheme, scheme)))
            w.styleMask = [.borderless]
            w.appearance = appearance
        case "tours":
            // Every step of the tours in `--rows` (crates/xdive-service/read-data/tours.json), into the folder `--out`. `--only`: the end of a
            // step's name. `--at 1.2,2.4`: so many seconds after it began. `--later`: for somebody who said Later to the screen question.
            if argv.contains("--later") {
                state.ensureBrain = { _, done in done(.started) }  // no real service
                state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
                state.status = .off
                state.serveOnly()
            }
            let only = option("--only") ?? "", moments: [Double?] = option("--at")?.split(separator: ",").map { Double($0) } ?? [nil]
            let rows = option("--rows").flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["tours"] as? [[String: Any]] ?? []
            let desk = option("--desk").flatMap { NSImage(contentsOfFile: $0)?.cgImage(forProposedRect: nil, context: nil, hints: nil) }, sides = option("--size")?.split(separator: "x").compactMap { Double($0) } ?? [1470, 956], everybody = state.actors
            Task { @MainActor in
                for tour in rows {
                    let id = (tour["id"] as? String ?? "").replacingOccurrences(of: "tour:", with: "")
                    for (at, step) in (tour["steps"] as? [[String: Any]] ?? []).enumerated() {
                        let name = "\(id)-\(at + 1)-\(step["id"] as? String ?? "")"
                        for moment in name.hasSuffix(only) || only.isEmpty ? moments : [] {
                            let picture = await SampleTour.picture(tour, step: at, at: moment, on: CGSize(width: sides[0], height: sides[1]), desk: desk, state: state, everybody: everybody, isDark: isDark)
                            save(picture.map(NSBitmapImageRep.init(cgImage:)), to: out.appendingPathComponent("\(name)\(moment.map { "-\($0)" } ?? "").png"))
                        }
                    }
                }
                exit(0)
            }
            return app.run()
        case "house-all":
            HouseShots.run(outDir: out)
        case _ where name.hasPrefix("moments-"): w = MomentShots.window(name, state: state, appearance: appearance)
        case "settings-speed":
            app.setActivationPolicy(.accessory) // Gets the processor as soon as the app itself would. Still nothing shows.
            Task { await settingsSpeed(state: state, appearance: appearance, folder: out) }
            return app.run()
        case _ where name == "settings" || name.hasPrefix("settings-"):
            let suffix = name == "settings" ? "general" : String(name.dropFirst("settings-".count))
            if suffix == "history-empty" {
                state.tasks = []
            }
            let targetPane = SettingsView.Pane.allCases.first { suffix.hasPrefix($0.address.components(separatedBy: "pane-")[1]) } ?? .general
            if suffix == "on-your-screen" {
                // Somebody has a lot there, somebody a little, somebody is hidden, and you too have something.
                let made = [("actor:me", "note"), ("actor:me", "sticker")] + state.actors.prefix(3).enumerated().flatMap { index, actor in
                    Array(repeating: (actor.id, "mark"), count: 3 - index) + (index == 0 ? [(actor.id, "sticker")] : [])
                }
                state.overlay.things.look = { made.enumerated().map { .init(id: "\($0.offset)", by: $0.element.0, kind: $0.element.1) } }
                state.actors.dropFirst().first.map { state.overlay.cursors.settings.lay([$0.id: .init(things: false)], by: "shot") }
            }
            w = AppWindows.settings(state: state, navigation: SettingsNavigationState(selectedPane: targetPane))
            w.appearance = appearance
            let width = option("--width").flatMap(Double.init), height = option("--height").flatMap(Double.init)
            if width != nil || height != nil { w.setContentSize(NSSize(width: width ?? SettingsMetrics.windowWidth, height: height ?? SettingsMetrics.windowHeight)) }
        default:
            fputs("--shot: there's no picture called \(name)\n", stderr)
            exit(2)
        }
        keep.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            save(picture(of: w), to: out)
            exit(0)
        }
        app.run()
    }

    /// `--shot settings-speed --out FOLDER`: opens Settings, clicks every page in the sidebar, then goes back to each.
    /// Prints how long it took until the clicked row lit up and until its page was drawn, and saves the page as it looked
    /// right then.
    @MainActor private static func settingsSpeed(state: AppState, appearance: NSAppearance?, folder: URL) async {
        let navigation = SettingsNavigationState()
        var window: NSWindow?
        var clicks = 0
        func click(_ name: String, _ open: () -> Void) async {
            let start = ContinuousClock.now
            func drawn() -> Double {
                window?.contentView?.layoutSubtreeIfNeeded()
                window?.displayIfNeeded()
                CATransaction.flush()
                return (ContinuousClock.now - start) / .milliseconds(1)
            }
            open()
            let row = drawn()
            await withCheckedContinuation { next in DispatchQueue.main.async { next.resume() } } // A new page is built now.
            print(String(format: "row %4.0f ms, page %4.0f ms: %@", row, drawn(), name))
            clicks += 1
            save(window.flatMap(picture), to: folder.appendingPathComponent(String(format: "%02d %@.png", clicks, name)))
            try? await Task.sleep(for: .seconds(1)) // A person looks at a page for at least as long.
        }
        await click("Settings") {
            window = AppWindows.settings(state: state, navigation: navigation)
            window?.appearance = appearance
        }
        for visit in ["first", "back"] {
            for pane in SettingsView.Pane.allCases where pane != navigation.selectedPane {
                await click("\(pane.rawValue) \(visit)") { navigation.open(pane) }
            }
        }
        exit(0)
    }

    /// A window is laid out and drawn into a file but never ordered in, so a capture can
    /// never cover, flash on, or take focus from the person's screen.
    @MainActor private static func picture(of window: NSWindow) -> NSBitmapImageRep? {
        guard let view = window.contentView?.superview ?? window.contentView else { return nil }
        view.layoutSubtreeIfNeeded()
        let picture = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        if let picture { view.cacheDisplay(in: view.bounds, to: picture) }
        return picture
    }

    private static func save(_ picture: NSBitmapImageRep?, to file: URL) {
        guard let png = picture?.representation(using: .png, properties: [:]) else {
            fputs("failed to draw \(file.path)\n", stderr)
            exit(1)
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try png.write(to: file)
            print(file.path)
        } catch {
            fputs("failed to write \(file.path): \(error)\n", stderr)
            exit(1)
        }
    }

    private static func configurePopoverShot(name: String, state: AppState) {
        if name == "popover-idle" {
            state.label = .idle
            state.tasks = state.tasks.filter { $0.state != "active" }
            state.overlay.model.micLevel = 0.0
        } else if name == "popover-8-actors" {
            state.label = .idle
            state.tasks = []
            state.answer = "You have 8 active agents across ai-command-center, xdive, and trillion-workshop. Claude Code is finishing the popover overflow fix while Codex and Neon verify the macOS release build."
            state.answerIsProblem = false
            state.actors = [
                ActorSeen(id: "live:claude:1", name: "Claude Code · ai-command-center", voice: "af_heart", working_on: "Fixing popover overflow & contrast", speaking: true, provider: "claude"),
                ActorSeen(id: "live:antigravity:2", name: "Antigravity · 7540c7ed", voice: "bf_emma", working_on: "Reviewing screenshot proof", speaking: false, provider: "antigravity"),
                ActorSeen(id: "live:codex:3", name: "Codex", voice: "am_adam", working_on: "Running swift test suite", speaking: false, provider: "openai"),
                ActorSeen(id: "live:neon:4", name: "Neon", voice: "am_michael", working_on: "Checking Liquid Glass contrast", speaking: false, provider: "gemini"),
                ActorSeen(id: "live:t3:5", name: "T3 Code", voice: "af_bella", working_on: "Drafting release notes", speaking: false, provider: "t3-code"),
                ActorSeen(id: "live:cursor:6", name: "Cursor · xdive", voice: "am_echo", working_on: "Updating docs", speaking: false, provider: "cursor"),
                ActorSeen(id: "live:windsurf:7", name: "Devin Desktop · trillion-workshop", voice: "af_nova", working_on: "Syncing tools", speaking: false, provider: "windsurf"),
                ActorSeen(id: "live:goose:8", name: "Goose · infra", voice: "am_fenrir", working_on: "Watching deploy", speaking: false, provider: "goose"),
            ]
            state.overlay.model.micLevel = 0.35
        } else if name == "popover-chat-typing" || name == "popover-chat-voice" || name == "popover-chat-working" {
            state.label = .idle
            state.tasks = []
            state.answer = nil
            state.answerIsProblem = false
            state.activeSpeakerId = "owner-profile"
            state.activeSpeakerName = "Jibran Akhtar"
            state.activeSpeakerVerified = true
            state.actors = [
                ActorSeen(id: "agy:install-fresh", name: "Install Fresh", voice: nil, working_on: "Reviewing popover", speaking: false, provider: "antigravity", on_call: true),
                ActorSeen(id: "live:claude:4", name: "Claude Code", voice: "af_heart", working_on: "Running checks", speaking: false, provider: "claude", on_call: true),
            ]
            state.coordinatorMessages = []
            if name == "popover-chat-voice" {
                state.live = true
                state.listening = true
                state.overlay.model.micLevel = 0.52
            } else {
                state.live = false
                state.listening = false
                state.overlay.model.micLevel = 0.0
            }
        } else {
            state.overlay.model.micLevel = 0.45
        }
    }

    private static func srgb(_ hex: UInt32, opacity: Double = 1) -> Color {
        Color(.sRGB,
              red: Double((hex >> 16) & 0xFF) / 255,
              green: Double((hex >> 8) & 0xFF) / 255,
              blue: Double(hex & 0xFF) / 255,
              opacity: opacity)
    }

    /// Liquid Glass preview stage for `--out` PNG renders: renders `PopoverView`
    /// inside its single unified `PopoverBubbleShape` (seamless gradient triangle
    /// caret, continuous prism refraction, crisp hairline border, and ambient shadow).
    private static func popoverPreviewCanvas(
        state: AppState,
        isDark: Bool,
        isSample: Bool = true,
        coordinatorChatExpanded: Bool = false,
        initialInlineChatDraft: String = ""
    ) -> some View {
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x06070A), srgb(0x0B0D14), srgb(0x121520)]
                : [srgb(0xDAD3C5), srgb(0xE8E2D6), srgb(0xDFD8CB)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )

        return ZStack {
            backdrop
            // Optical prism light refraction behind the frosted Liquid Glass card
            // (champagne -> coral -> violet -> cobalt, diffused softly through glass).
            Circle()
                .fill(isDark ? srgb(0xFFE4A3, opacity: 0.16) : srgb(0xF5D08A, opacity: 0.22))
                .frame(width: 210, height: 210)
                .blur(radius: 62)
                .offset(x: -110, y: 112)
            Circle()
                .fill(isDark ? srgb(0xFF2D20, opacity: 0.16) : srgb(0xFF1D1D, opacity: 0.08))
                .frame(width: 220, height: 220)
                .blur(radius: 68)
                .offset(x: -20, y: 120)
            Circle()
                .fill(isDark ? srgb(0x7C4DFF, opacity: 0.18) : srgb(0x7C4DFF, opacity: 0.09))
                .frame(width: 230, height: 230)
                .blur(radius: 66)
                .offset(x: 92, y: 98)
            Circle()
                .fill(isDark ? srgb(0x2563EB, opacity: 0.22) : srgb(0x2563EB, opacity: 0.12))
                .frame(width: 250, height: 250)
                .blur(radius: 68)
                .offset(x: 118, y: -96)

            PopoverView(
                state: state,
                initialRoomChatExpanded: coordinatorChatExpanded,
                initialInlineChatDraft: initialInlineChatDraft,
                onToggleDock: {}
            )
                // Only around the panel, as its window draws it: under the glass every face would have a gray cloud.
                .background {
                    let shape = RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                    ZStack {
                        shape.shadow(color: srgb(0x000000, opacity: isDark ? 0.65 : 0.16), radius: 24, y: 12)
                            .shadow(color: srgb(0x000000, opacity: isDark ? 0.34 : 0.07), radius: 3, y: 1)
                        shape.blendMode(.destinationOut)
                    }
                    .padding(.top, 8)
                    .compositingGroup()
                }
                .padding(.top, 28)
                .padding(.horizontal, 34)
                .padding(.bottom, 38)
                .overlay(alignment: .bottom) {
                    if isSample {
                        Text("Sample room. Add --live for the one on this Mac.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(isDark ? Color.white.opacity(0.6) : Color.black.opacity(0.6))
                            .padding(.bottom, 10)
                    }
                }
        }
        .fixedSize()
    }

    /// Fills the state with the peers connected to this Mac's running service, through the same
    /// parser and naming the app uses. Exits when the service does not answer: never falls back to samples.
    /// `--actors FILE` takes other peers, with what they ask, and `--list FILE` another order, both as the service would
    /// say them. `--inside`, `--picked`, `--finds` and `--speaks` are what somebody could have pressed, typed or said.
    @MainActor private static func useLiveRoom(_ state: AppState, option: (String) -> String?) {
        func read(_ url: URL) -> [String: Any] {
            guard let data = try? Data(contentsOf: url), let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                fputs("--live: no answer from \(url)\n", stderr)
                exit(1)
            }
            return root
        }
        let root = read(option("--actors").map { URL(fileURLWithPath: $0) } ?? ScreenLayerHostController.serviceURL().appendingPathComponent("api/actors"))
        let metadata = HarnessSessionMetadataResolver.shared.refreshSync()
        let speaks = option("--speaks")
        state.actors = ActiveActors.presentable(AppState.parseActors(from: root["actors"] as? [[String: Any]] ?? []), metadata: metadata).map { actor in
            var actor = actor
            if ActiveActors.shortName(for: actor.name) == speaks { actor.speaking = true }
            return actor
        }
        state.pendingDecisions = (root["decisions"] as? [[String: Any]] ?? []).compactMap(CoordinatorDecisionItem.parse)
        state.status = .connected
        state.label = .idle
        state.tasks = []
        state.answer = nil
        state.overlay.model.micLevel = 0
        // The person's own order, groups and pins, read the way the menu reads them.
        if let file = option("--list") {
            let reply = read(URL(fileURLWithPath: file))
            state.controlSocketSend = { _, _, _ in reply }
        }
        let list = state.aiList
        list.know(state.actors)
        list.open()
        var isRead = false
        Task { @MainActor in
            await list.settled()
            isRead = true
        }
        let end = Date(timeIntervalSinceNow: 5)
        while !isRead, Date() < end { RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02)) }
        // Nothing reaches the service from here on: what is pressed for a picture stays as it was for the person.
        state.controlSocketSend = { _, _, _ in throw URLError(.cannotConnectToHost) }
        if let group = list.groups.first(where: { $0.name == option("--inside") }) { list.press(group: group.id) }
        let picked = option("--picked")?.components(separatedBy: ",") ?? []
        for actor in state.actors where picked.contains(ActiveActors.shortName(for: actor.name)) { list.press(ai: AIList.key(of: actor), adding: true) }
        list.search = option("--finds")
    }

    /// High-resolution 3x close-up of the top-center popover region:
    /// rounded triangle caret tip -> `[X] xdive` header -> aurora wave, proving
    /// continuous gradient flow into the tip and zero horizontal cut below the header.
    private static func triangleZoomPreviewCanvas(state: AppState, isDark: Bool) -> some View {
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x06070A), srgb(0x0B0D14), srgb(0x121520)]
                : [srgb(0xDAD3C5), srgb(0xE8E2D6), srgb(0xDFD8CB)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        return ZStack(alignment: .top) {
            backdrop
            PopoverView(state: state)
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.65 : 0.16), radius: 24, y: 12)
                .padding(.top, 20)
        }
        .frame(width: 392, height: 156, alignment: .top)
        .clipped()
    }

    /// The list in its popover: made-up names only. One AI working, one finished, one that needs an answer, two messages
    /// from one person, one file.
    @MainActor private static func noticesPreviewCanvas(isDark: Bool) -> some View {
        let feed = NoticeFeed()
        func ai(_ id: String, _ title: String, _ provider: String, _ state: String, _ say: String) -> AIAtWork {
            AIAtWork(id: id, title: title, provider: provider, state: state, say: say)
        }
        feed.aisAtWork([ai("atlas", "Plan the launch week", "claude", "working", "Running tests"), ai("juno", "Fix the login page", "openai", "working", "Editing code")])
        feed.aisAtWork([ai("atlas", "Plan the launch week", "claude", "working", "Running tests"), ai("juno", "Fix the login page", "openai", "finished", "Done")])
        feed.decisionsPending([CoordinatorDecisionItem(
            id: "decision:kestrel", title: "Kestrel asks", summary: "Keep the old API for one more release?", actorName: "Kestrel",
            choices: [CoordinatorDecisionChoice(id: "yes", label: "Yes", kind: "choose"), CoordinatorDecisionChoice(id: "no", label: "No", kind: "choose")])])
        feed.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "Can you look at the drop notes?")
        feed.personSaid(id: "person:sam", name: "Sam", provider: nil, text: "Also the tray count.")
        feed.dropsInbox([LocketDropItem(id: "drop:ren", fromActorID: "person:ren", toActorID: "actor:local", payloadKind: "text",
                                        text: "Notes for review", hasImage: false, strokeCount: 0, deliveredChannel: "xdive",
                                        acked: false, createdAt: nil)])
        return NoticeCenterView(center: feed.center, faces: .xdive, onAction: { _, _, _ in })
            .environment(\.livingFaceStill, true)
            .frame(width: 340, height: 420)
            .padding(12)
            .background(isDark ? srgb(0x121520) : srgb(0xE8E2D6))
    }

    /// High-resolution close-up of the faces and logos,
    /// status outlines, and 26pt approval-header stack in dark & light Liquid Glass.
    @MainActor private static func chipsZoomPreviewCanvas(isDark: Bool) -> some View {
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x06070A), srgb(0x0B0D14), srgb(0x121520)]
                : [srgb(0xDAD3C5), srgb(0xE8E2D6), srgb(0xDFD8CB)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        let glassFill = LinearGradient(
            colors: isDark
                ? [srgb(0x1A1B20, opacity: 0.92), srgb(0x121317, opacity: 0.96)]
                : [srgb(0xFFFDF9, opacity: 0.94), srgb(0xFAF7F1, opacity: 0.98)],
            startPoint: .top, endPoint: .bottom
        )
        let outerStroke = isDark
            ? Color.white.opacity(0.11)
            : srgb(0x191919, opacity: 0.10)

        let sampleActors: [ActorSeen] = [
            ActorSeen(id: "ai:antigravity:neon", name: "Neon", voice: "am_michael", working_on: "Reviewing actor stack", speaking: true, provider: "antigravity"),
            ActorSeen(id: "live:claude:1", name: "Claude Code · ai-command-center", voice: "af_heart", working_on: "Updating avatar outline", speaking: false, provider: "claude"),
            ActorSeen(id: "live:t3:2", name: "T3 Code", voice: "af_bella", working_on: "Building release", speaking: false, provider: "t3-code"),
            ActorSeen(id: "live:codex:3", name: "Codex", voice: "am_adam", working_on: nil, speaking: false, provider: "openai"),
            ActorSeen(id: "ai:claude:ada", name: "Ada", voice: "bf_emma", working_on: "Waiting on Press Search", speaking: false, provider: "claude"),
        ]

        return ZStack {
            backdrop
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    Text("FOOTER STRIP (22PT STACK · ICON-ONLY FOR UNNAMED HARNESSES)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(P.ink3)
                    TeammatesView(
                        actors: sampleActors,
                        connectedNames: Set(sampleActors.map(\.name)),
                        speechLevel: 0.55,
                        attentionActorID: "ai:claude:ada"
                    )
                    .frame(width: 328, alignment: .leading)
                }

                Divider().overlay(P.hairline)

                VStack(alignment: .leading, spacing: 10) {
                    Text("STATUS OUTLINES")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(P.ink3)
                    HStack(spacing: 16) {
                        statusSpecimen(name: "Neon", provider: "antigravity", status: .speaking, caption: "Speaking")
                        statusSpecimen(name: "Ada", provider: "claude", status: .needsYou, caption: "Needs you")
                        statusSpecimen(name: "Claude Code", provider: "claude", status: .working, caption: "Working")
                        statusSpecimen(name: "Codex", provider: "openai", status: .idle, caption: "Idle")
                    }
                }

                Divider().overlay(P.hairline)

                VStack(alignment: .leading, spacing: 8) {
                    Text("APPROVAL HEADER (26PT STACK)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .tracking(0.6)
                        .foregroundStyle(P.ink3)
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: "Ada",
                            size: 26,
                            status: .needsYou,
                            speechLevel: 0,
                            provider: "claude"
                        )
                        Text("Ada")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                        Spacer()
                        Text("in 3 s")
                            .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(P.hold)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .glassControlFace(elevated: false, cornerRadius: Theme.Radius.card)
                }
            }
            .padding(20)
            .frame(width: 368)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.popover, style: .continuous)
                    .fill(glassFill)
            )
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.popover, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.popover, style: .continuous)
                    .stroke(outerStroke, lineWidth: 0.5)
            )
            .shadow(color: srgb(0x000000, opacity: isDark ? 0.65 : 0.14), radius: 22, y: 10)
            .padding(24)
        }
        .fixedSize()
    }

    private static func statusSpecimen(
        name: String,
        provider: String,
        status: ActorAvatarStatus,
        caption: String
    ) -> some View {
        VStack(spacing: 6) {
            ActorIdentityStack(
                actorId: name,
                size: 26,
                status: status,
                speechLevel: status == .speaking ? 0.55 : 0,
                provider: provider
            )
            Text(caption)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(P.ink2)
        }
    }

    /// Cursor-anchored `SpeechBubble` showcase showing multi-line `.say`, multi-line live
    /// `.transcript` (with inline baseline dot), and compact single-line `.say` over dark/light surfaces.
    private static func speechBubblePreviewCanvas(isDark: Bool) -> some View {
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x080A0F), srgb(0x10131C), srgb(0x151926)]
                : [srgb(0xDCD6CA), srgb(0xEAE5DA), srgb(0xE2DDD2)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        let sayBubble = BuddyModel.Bubble(
            text: "Claude Code finished the popover layout fix while Codex verified the macOS build.",
            style: .say,
            start: 0
        )
        let transcriptBubble = BuddyModel.Bubble(
            text: "Check that the floating text bubble next to the cursor reads cleanly across light and dark surfaces",
            style: .transcript,
            start: 0
        )
        let shortBubble = BuddyModel.Bubble(
            text: "Opened Slack.",
            style: .say,
            start: 0
        )

        return ZStack {
            backdrop
            Circle()
                .fill(isDark ? srgb(0xFFE4A3, opacity: 0.12) : srgb(0xF5D08A, opacity: 0.18))
                .frame(width: 240, height: 240)
                .blur(radius: 64)
                .offset(x: -110, y: -90)
            Circle()
                .fill(isDark ? srgb(0x2563EB, opacity: 0.18) : srgb(0x2563EB, opacity: 0.10))
                .frame(width: 260, height: 260)
                .blur(radius: 70)
                .offset(x: 120, y: 90)

            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 14) {
                    cursorCompanionCluster(state: .idle, micLevel: 0)
                    SpeechBubble(bubble: sayBubble, time: 2.0, tailOnLeft: true)
                }
                HStack(alignment: .top, spacing: 14) {
                    cursorCompanionCluster(state: .listening, micLevel: 0.48)
                    SpeechBubble(bubble: transcriptBubble, time: 0.0, tailOnLeft: true)
                }
                HStack(alignment: .top, spacing: 14) {
                    cursorCompanionCluster(state: .done, micLevel: 0)
                    SpeechBubble(bubble: shortBubble, time: 2.0, tailOnLeft: true)
                }
            }
            .padding(36)
        }
        .fixedSize()
    }

    private static func cursorCompanionCluster(state: BuddyState, micLevel: Double) -> some View {
        ZStack(alignment: .topLeading) {
            Image(systemName: "cursorarrow")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(P.ink)
                .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                .offset(x: -8, y: -4)
            BuddyView(state: state, micLevel: micLevel, time: 1.45)
                .offset(x: 8, y: 8)
        }
        .frame(width: 44, height: 44)
    }

    /// Visual proof showcase for V80-16M:
    /// 1. Raycast-craft Settings window (`Search settings…` + Active Profile row + 2-card `Characters` vs `Globs` picker).
    /// 2. Side-by-side live `ActorIdentityStack` strip comparing Characters vs Globs (status outlines, speech and logos).
    /// 3. Native Kliourr Globs silhouettes & expressive eye emotions strip.
    private static func globsVsCharactersPreviewCanvas(state: AppState, isDark: Bool) -> some View {
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x06070A), srgb(0x0B0D14), srgb(0x121520)]
                : [srgb(0xDAD3C5), srgb(0xE8E2D6), srgb(0xDFD8CB)],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        let windowSurface = isDark ? srgb(0x16171B) : srgb(0xFAF9F6)
        let cardSurface = isDark ? srgb(0x1A1B20, opacity: 0.94) : srgb(0xFFFDF9, opacity: 0.96)
        let outerStroke = isDark ? Color.white.opacity(0.11) : srgb(0x191919, opacity: 0.11)

        let profile = PersonProfileSummary(
            id: "human:alex-mercer",
            name: "Alex Mercer",
            actorKind: "human",
            active: true,
            voiceSamplesCount: 1,
            faceSamplesCount: 1,
            voiceSignature: .ready,
            faceRecognition: .ready,
            silentSpeech: .empty,
            customGestures: ProfileSetupStatus(completed: true, summary: "Ready", count: 5),
            gestures: PersonProfileSummary.defaultGestures(),
            voiceBands: [0.42, 0.72, 0.88, 0.76, 0.61, 0.54, 0.68, 0.44, 0.37, 0.29, 0.24, 0.19]
        )

        let roster: [(id: String, name: String, provider: String, status: ActorAvatarStatus)] = [
            ("ai:antigravity:neon", "Neon", "antigravity", .speaking),
            ("ai:claude:ada", "Ada", "claude", .needsYou),
            ("live:claude:1", "Claude Code", "claude", .working),
            ("live:codex:3", "Codex", "openai", .idle),
            ("live:t3:2", "T3 Code", "t3-code", .working),
        ]

        let emotionStrip: [(kind: GlobCharacterKind, emotion: GlobEmotion, caption: String, speaking: Bool)] = [
            (.nimbus, .neutral, "Nimbus", false),
            (.nimbus, .happy, "Happy", true),
            (.nimbus, .love, "Love", false),
            (.nimbus, .wink, "Wink", false),
            (.nimbus, .surprised, "Surprised", false),
            (.peak, .neutral, "Peak", false),
            (.clover, .happy, "Clover", false),
            (.orb, .laughing, "Orb", false),
            (.boo, .confused, "Boo", false),
            (.cub, .sleepy, "Cub", false),
            (.zorp, .neutral, "Zorp", false),
            (.bolt, .suspicious, "Bolt", false),
        ]

        return ZStack {
            backdrop
            VStack(alignment: .leading, spacing: 20) {
                // 1. Raycast-craft Settings Window (Sidebar + Appearance Picker + Behaviour)
                HStack(spacing: 0) {
                    SettingsSidebarColumn(
                        selectedPane: .constant(.general),
                        searchText: .constant(""),
                        profile: profile,
                        cornerRadius: 0
                    )
                    .frame(width: 204)

                    Rectangle()
                        .fill(P.hairline)
                        .frame(width: 1)

                    VStack(alignment: .leading, spacing: 16) {
                        Text("General")
                            .font(T.title)
                            .foregroundStyle(P.ink)

                        VStack(alignment: .leading, spacing: 10) {
                            Text("Appearance")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(P.ink3)
                            AvatarStylePickerRow(overrideSelection: .globs)
                        }

                        SettingsSection(title: "Behavior") {
                            SettingsRow(title: "How they click and type") {
                                ModeSegments(mode: .constant(.background), driveAllowed: true)
                            }
                            SettingsToggleRow(title: "Show the buddy", isOn: .constant(true))
                            SettingsToggleRow(title: "Follow my cursor when idle", isOn: .constant(true))
                        }

                        Spacer(minLength: 0)
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(windowSurface)
                }
                .frame(width: 720, height: 492)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(outerStroke, lineWidth: 0.75)
                )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 22, y: 10)

                // 2. Side-by-side Characters vs Globs Live Stack & Family Showcase
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 24) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("CHARACTERS · LIVING INK PORTRAITS")
                                .font(.system(size: 9.5, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(P.ink3)
                            HStack(spacing: 14) {
                                ForEach(roster, id: \.id) { item in
                                    VStack(spacing: 4) {
                                        ActorIdentityStack(
                                            actorId: item.name,
                                            size: 28,
                                            status: item.status,
                                            speechLevel: item.status == .speaking ? 0.65 : 0,
                                            provider: item.provider,
                                            mouthOverride: item.status == .speaking ? 0.52 : nil
                                        )
                                        .environment(\.avatarStyleOverride, .notion)
                                        Text(item.name)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(P.ink2)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }

                        Divider().frame(height: 54).overlay(P.hairline)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("GLOBS · EXPRESSIVE SOFT BLOBS (STYLE #2)")
                                .font(.system(size: 9.5, weight: .semibold))
                                .tracking(0.6)
                                .foregroundStyle(P.ink3)
                            HStack(spacing: 14) {
                                ForEach(roster, id: \.id) { item in
                                    VStack(spacing: 4) {
                                        ActorIdentityStack(
                                            actorId: item.name,
                                            size: 28,
                                            status: item.status,
                                            speechLevel: item.status == .speaking ? 0.65 : 0,
                                            provider: item.provider,
                                            mouthOverride: item.status == .speaking ? 0.52 : nil
                                        )
                                        .environment(\.avatarStyleOverride, .globs)
                                        Text(item.name)
                                            .font(.system(size: 9.5, weight: .medium))
                                            .foregroundStyle(P.ink2)
                                            .lineLimit(1)
                                    }
                                }
                            }
                        }
                    }

                    Divider().overlay(P.hairline)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("NATIVE GLOBS FAMILY & EXPRESSIONS (60FPS GAZE · BLINK · SPEECH LIP-SYNC)")
                            .font(.system(size: 9.5, weight: .semibold))
                            .tracking(0.6)
                            .foregroundStyle(P.ink3)
                        HStack(spacing: 12) {
                            ForEach(Array(emotionStrip.enumerated()), id: \.offset) { _, spec in
                                VStack(spacing: 4) {
                                    GlobsAvatarView(
                                        actorId: spec.caption,
                                        kindOverride: spec.kind,
                                        emotion: spec.emotion,
                                        size: 42,
                                        speaking: spec.speaking,
                                        speechLevel: spec.speaking ? 0.7 : 0,
                                        lookOverride: CGPoint(x: 0.25, y: -0.05),
                                        mouthOverride: spec.speaking ? 0.55 : nil
                                    )
                                    Text(spec.caption)
                                        .font(.system(size: 9.5, weight: .medium))
                                        .foregroundStyle(P.ink2)
                                }
                            }
                        }
                    }
                }
                .padding(18)
                .frame(width: 720, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .fill(cardSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(outerStroke, lineWidth: 0.75)
                )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.50 : 0.12), radius: 18, y: 8)
            }
            .padding(24)
        }
        .fixedSize()
    }

    /// Sample tasks shaped like the design mock. Never saved to disk.
    static func sample() -> AppState {
        let s = AppState.shared
        s.keyIsSaved = { _ in true }  // no Keychain read
        s.status = .connected
        s.label = .waiting
        s.mode = .background
        let now = Date()
        func step(_ id: String, _ line: String, _ text: String, _ st: Step.Status, _ c: [Double], waited: Double? = nil) -> Step {
            var x = Step(id: id, line: line, text: text, status: st)
            if c.count == 6 { (x.see, x.send, x.think, x.act, x.app, x.check) = (c[0], c[1], c[2], c[3], c[4], c[5]) }
            x.waitedMs = waited
            return x
        }
        var current = TaskRecord(id: "9", title: "Search for Jev", state: "active", started: now.addingTimeInterval(-6), mode: "background")
        current.steps = [
            step("c1", "say \"search for Jev\"", "Heard \"search for Jev\"", .done, [120, 60, 520, 40, 80, 80]),
            step("c2", "click search field", "Clicked the search field", .done, [90, 40, 610, 60, 210, 130]),
            step("c3", "type \"Jev\"", "Typed \"Jev\"", .done, [80, 40, 430, 90, 120, 80]),
            step("c4", "press Search", "Press Search", .waiting, []),
            step("c5", "done \"Check the results\"", "Check the results", .todo, []),
        ]
        var t1 = TaskRecord(id: "8", title: "Search for Jev", state: "done", started: now.addingTimeInterval(-600), ended: now.addingTimeInterval(-591.6), mode: "background",
                            notes: ["Typed Jev in Directory and pressed Search after the 3 s confirm. One result, Jev Lindqvist."])
        t1.steps = [
            step("a1", "click search field", "Clicked the search field", .done, [90, 40, 610, 120, 180, 100]),
            step("a2", "type \"Jev\"", "Typed into the field", .done, [80, 40, 430, 90, 120, 80]),
            step("a3", "press Search", "Pressed Search", .done, [90, 40, 410, 3260, 120, 100], waited: 3000),
            step("a4", "check \"Results for Jev\"", "Confirmed one result", .done, [60, 30, 300, 0, 0, 70]),
        ]
        let t2 = TaskRecord(id: "7", title: "Rename the Q4 deck in Finder", state: "done", started: now.addingTimeInterval(-7200), ended: now.addingTimeInterval(-7186), mode: "background")
        let t3 = TaskRecord(id: "6", title: "Find the Kitehouse invoice in Mail", state: "done", started: now.addingTimeInterval(-14400), ended: now.addingTimeInterval(-14378), mode: "dry-run")
        let t4 = TaskRecord(id: "5", title: "Book Thursday 3 pm with Sam", state: "stopped", started: now.addingTimeInterval(-90000), ended: now.addingTimeInterval(-89991), mode: "background")
        s.tasks = [current, t1, t2, t3, t4]
        s.actors = [
            ActorSeen(id: "live:1", name: "Ada", voice: "am_michael", working_on: "Cutting the edit", speaking: true, provider: "t3-code", on_call: true, model: "claude-opus-5-6", sessionTitle: "Cut the forehand edit", harnessId: "t3-code"),
            ActorSeen(id: "live:2", name: "Theo", voice: "af_heart", working_on: nil, speaking: false, provider: "t3-code", on_call: true, model: "gpt-6-luna", sessionTitle: "Check the release build", harnessId: "t3-code"),
            ActorSeen(id: "live:3", name: "Mina", voice: "af_bella", working_on: nil, speaking: false, provider: "t3-code", on_call: true, model: "gemini-4-pro", sessionTitle: "Plan the launch week", harnessId: "t3-code"),
        ] + (1...24).map { i in
            ActorSeen(id: "actor:claude:hist-\(i)", name: i.isMultiple(of: 2) ? "Claude Code in pf-work" : "Claude Code in brianakhtar",
                      voice: nil, working_on: "Historical transcript snippet #\(i)", speaking: false)
        }
        return s
    }
}

struct VisualEffect: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = material
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}
