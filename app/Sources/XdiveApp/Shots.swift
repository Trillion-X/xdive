import AppKit
import XdiveClient
import XdiveCore
import SwiftUI

/// `XdiveApp --shot NAME`: render one window with sample data so the
/// design can be checked against the mock. No brain, no microphone, no prompts.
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

    static func run(name: String, argv: [String]) {
        isolateSettings()
        let app = NSApplication.shared
        let outPath = argv.firstIndex(of: "--out").flatMap { $0 + 1 < argv.count ? argv[$0 + 1] : nil }
        app.setActivationPolicy(outPath != nil ? .prohibited : .accessory)
        let isDark = argv.firstIndex(of: "--theme").flatMap { $0 + 1 < argv.count ? argv[$0 + 1] == "dark" : nil } ?? false
        let scheme: ColorScheme = isDark ? .dark : .light
        let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
        if argv.contains("--theme") {
            app.appearance = appearance
        }
        let state = sample()

        let popoverChatShots: Set<String> = [
            "popover", "popover-demo", "popover-idle", "popover-8-actors",
            "popover-chat-typing", "popover-chat-voice", "popover-chat-working",
        ]
        if let outPath, popoverChatShots.contains(name) {
            configurePopoverShot(name: name, state: state)
            let expandChat = name.hasPrefix("popover-chat-")
            let draft = (name == "popover-chat-typing") ? "Check on @Neon and @Robbie" : ""
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let canvas = popoverPreviewCanvas(
                    state: state,
                    isDark: isDark,
                    coordinatorChatExpanded: expandChat,
                    initialInlineChatDraft: draft
                )
                    .environment(\.colorScheme, scheme)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "triangle-zoom" {
            configurePopoverShot(name: "popover-idle", state: state)
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let canvas = triangleZoomPreviewCanvas(state: state, isDark: isDark)
                    .environment(\.colorScheme, scheme)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 3
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "chips-zoom" {
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let canvas = chipsZoomPreviewCanvas(isDark: isDark)
                    .environment(\.colorScheme, scheme)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 3
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "speech-bubble" {
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let canvas = speechBubblePreviewCanvas(isDark: isDark)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "holo-card" {
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let sampleModel = HoloMembershipCardModel.previewSample()
                let panel = MembershipCardSheet(model: sampleModel, isStatic: true, showCloseButton: false)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.75)
                    )
                    .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 22, y: 12)
                    .padding(24)
                    .background(isDark ? srgb(0x08090C) : srgb(0xE8E2D6))
                    .environment(\.profileShotStatic, true)
                    .environment(\.colorScheme, scheme)

                let renderer = ImageRenderer(content: panel)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "globs-vs-characters" {
            let cgImage: CGImage? = MainActor.assumeIsolated {
                AvatarStyleStore.shared.style = .globs
                state.activeProfileName = "Alex Mercer"
                let canvas = globsVsCharactersPreviewCanvas(state: state, isDark: isDark)
                    .environment(\.colorScheme, scheme)
                    .environment(\.popoverShotStatic, true)
                    .environment(\.livingAvatarStatic, true)
                    .environment(\.profileShotStatic, true)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "profiles" {
            let cgImage: CGImage? = MainActor.assumeIsolated {
                let controller = ProfileSetupController.previewSample()
                let panel = ProfileSetupView(state: state, controller: controller)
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
                    .environment(\.profileShotStatic, true)
                    .environment(\.colorScheme, scheme)

                let renderer = ImageRenderer(content: panel)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "onboarding" || name.hasPrefix("onboarding-") {
            let step = OnboardingRender.step(named: String(name.dropFirst("onboarding".count).drop { $0 == "-" }))
            let cgImage: CGImage? = MainActor.assumeIsolated {
                OnboardingRender.reset(state)
                state.agentAccounts = OnboardingRender.accounts([.codex, .claude, .antigravity])
                state.chatgptSignIn = .chatgpt
                let speechPreview = OnboardingRender.speech(ready: [LocalSpeechModel.defaultID])
                let profilePreview = step == .personalize ? ProfileSetupController.previewSample() : nil
                let view = OnboardingView(
                    state: state,
                    flow: .walked(to: step),
                    previewGrants: [true, false, false],
                    speechPreview: speechPreview,
                    profilePreview: profilePreview
                )
                .environment(\.onboardingStatic, true)
                .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        if let outPath, name == "settings" || name.hasPrefix("settings-") {
            let suffix = name == "settings" ? "general" : String(name.dropFirst("settings-".count))
            let isEmptyHistory = suffix == "history-empty"
            if isEmptyHistory {
                state.tasks = []
            }
            let targetPane: SettingsView.Pane = {
                switch suffix {
                case "history", "history-empty": return .history
                case "profiles": return .profiles
                case "voice": return .voice
                case "models": return .models
                case "safety": return .safety
                case "shortcuts": return .shortcuts
                case "privacy": return .privacy
                case "about": return .about
                default: return .general
                }
            }()
            let customHeight = argv.firstIndex(of: "--height")
                .flatMap { $0 + 1 < argv.count ? Double(argv[$0 + 1]) : nil }
                .map { CGFloat($0) }
            let winHeight = customHeight ?? SettingsMetrics.windowHeight
            let cgImage: CGImage? = MainActor.assumeIsolated {
                state.activeProfileName = "Alex Mercer"
                let canvas = settingsHeadlessPreviewCanvas(
                    state: state,
                    pane: targetPane,
                    isDark: isDark,
                    windowHeight: winHeight
                )
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)
                .environment(\.profileShotStatic, true)
                let renderer = ImageRenderer(content: canvas)
                renderer.scale = 2
                var rendered: CGImage?
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    rendered = renderer.cgImage
                }
                return rendered
            }
            guard let cgImage,
                  let png = NSBitmapImageRep(cgImage: cgImage).representation(using: .png, properties: [:]) else {
                fputs("failed to render headless shot \(name)\n", stderr)
                exit(1)
            }
            let url = URL(fileURLWithPath: outPath)
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            do {
                try png.write(to: url)
                print(url.path)
                exit(0)
            } catch {
                fputs("failed to write \(outPath): \(error)\n", stderr)
                exit(1)
            }
        }

        let w: NSWindow
        switch name {
        case "popover", "popover-demo", "popover-idle", "popover-8-actors":
            configurePopoverShot(name: name, state: state)
            let host = NSHostingView(rootView: PopoverView(state: state)
                .padding(.top, PopoverPlacement.shadowTop)
                .padding(.bottom, PopoverPlacement.shadowBottom)
                .padding(.horizontal, PopoverPlacement.shadowHorizontal)
                .environment(\.colorScheme, scheme))
            let size = host.fittingSize
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = false
            w.backgroundColor = .clear
            w.hasShadow = true
            w.contentView = host
        case "holo-card":
            let sampleModel = MainActor.assumeIsolated { HoloMembershipCardModel.previewSample() }
            let host = NSHostingView(rootView: MembershipCardSheet(model: sampleModel, isStatic: false, showCloseButton: false)
                .environment(\.colorScheme, scheme))
            let size = host.fittingSize
            w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "xdive Membership Card"
            w.contentView = host
        case _ where name == "onboarding" || name.hasPrefix("onboarding-"):
            // onboarding (agent), onboarding-share, -permissions, -voice, -practice (old names still work)
            let step = OnboardingRender.step(named: String(name.dropFirst("onboarding".count).drop { $0 == "-" }))
            w = AppWindows.make("onboarding", state: state)
            w.contentViewController = NSHostingController(rootView: OnboardingView(state: state, flow: .walked(to: step)))
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
        case _ where name == "settings" || name.hasPrefix("settings-"):
            let suffix = name == "settings" ? "general" : String(name.dropFirst("settings-".count))
            let isEmptyHistory = suffix == "history-empty"
            if isEmptyHistory {
                state.tasks = []
            }
            let targetPane: SettingsView.Pane = {
                switch suffix {
                case "history", "history-empty": return .history
                case "profiles": return .profiles
                case "voice": return .voice
                case "models": return .models
                case "safety": return .safety
                case "shortcuts": return .shortcuts
                case "privacy": return .privacy
                case "about": return .about
                default: return .general
                }
            }()
            w = AppWindows.make("settings", state: state)
            let customHeight = argv.firstIndex(of: "--height")
                .flatMap { $0 + 1 < argv.count ? Double(argv[$0 + 1]) : nil }
                .map { CGFloat($0) }
            let winHeight = customHeight ?? SettingsMetrics.windowHeight
            let settingsHost = NSHostingController(rootView: SettingsView(state: state, initialPane: targetPane)
                .environment(\.colorScheme, scheme))
            w.contentViewController = settingsHost
            w.appearance = appearance
            w.setContentSize(NSSize(width: SettingsMetrics.windowWidth, height: winHeight))
            w.titleVisibility = .hidden
            w.titlebarAppearsTransparent = true
        default:
            w = AppWindows.make(name, state: state)
        }
        w.level = .floating
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        w.center()
        w.orderFrontRegardless()
        keep.append(w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            let mainH = CGDisplayBounds(CGMainDisplayID()).height
            let f = w.frame
            let s = String(format: "%.0f,%.0f,%.0f,%.0f", f.minX, mainH - f.maxY, f.width, f.height)
            // Window id for `screencapture -l` (captures only this window).
            if let i = argv.firstIndex(of: "--frame-file"), i + 1 < argv.count {
                try? String(w.windowNumber).write(toFile: argv[i + 1], atomically: true, encoding: .utf8)
            }
            print("window \(w.windowNumber) \(s)")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
        app.run()
    }

    private static func configurePopoverShot(name: String, state: AppState) {
        if name == "popover-demo" {
            state.provider = "Demo"
            state.model = "demo"
            state.status = .off
            state.tasks = []
            state.chatgptSignIn = .chatgpt
            state.keyIsSaved = { _ in false }
            state.overlay.model.micLevel = 0.0
        } else if name == "popover-idle" {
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
                ActorSeen(id: "live:windsurf:7", name: "Windsurf · trillion-workshop", voice: "af_nova", working_on: "Syncing tools", speaking: false, provider: "windsurf"),
                ActorSeen(id: "live:goose:8", name: "Goose · infra", voice: "am_fenrir", working_on: "Watching deploy", speaking: false, provider: "goose"),
            ]
            state.overlay.model.micLevel = 0.35
        } else if name == "popover-chat-typing" || name == "popover-chat-voice" || name == "popover-chat-working" {
            state.label = .idle
            state.tasks = []
            state.answer = nil
            state.answerIsProblem = false
            state.daemonCoordinatorName = "Coordinator"
            state.daemonCoordinatorModel = "mlx-community/Qwen4-35B-A3B-4bit"
            state.daemonCoordinatorProvider = "qwen"
            state.activeSpeakerId = "owner-profile"
            state.activeSpeakerName = "Jibran Akhtar"
            state.activeSpeakerVerified = true
            state.actors = [
                ActorSeen(id: "t3-neon-5bab9ceb#neon", name: "Neon", voice: nil, working_on: "Shipping popover polish", speaking: false, provider: "antigravity", on_call: true),
                ActorSeen(id: "agy:robbie", name: "Robbie", voice: "lewis-george", working_on: "Coordinating swarm", speaking: false, provider: "antigravity", on_call: true),
                ActorSeen(id: "live:codex:3", name: "Codex", voice: "am_adam", working_on: "Running test suite", speaking: false, provider: "openai", on_call: true),
                ActorSeen(id: "live:claude:4", name: "Claude Code", voice: "af_heart", working_on: "Auditing build", speaking: false, provider: "claude", on_call: true),
            ]
            state.coordinatorMessages = [
                CoordinatorChatMessage(
                    id: "shot:u1",
                    isUser: true,
                    senderName: "Jibran Akhtar",
                    text: "Who is active across the workspace right now?",
                    partial: false,
                    modality: "voice",
                    timestamp: Date().addingTimeInterval(-14),
                    speakerId: "jibran-akhtar",
                    speakerName: "Jibran Akhtar",
                    speakerVerified: true
                ),
                CoordinatorChatMessage(
                    id: "shot:a1",
                    isUser: false,
                    senderName: "Coordinator",
                    text: "Neon is shipping popover polish and Robbie is coordinating the swarm. All checks are moving cleanly.",
                    partial: false,
                    modality: "voice",
                    timestamp: Date().addingTimeInterval(-10)
                ),
            ]
            if name == "popover-chat-voice" {
                state.live = true
                state.listening = true
                state.overlay.model.micLevel = 0.52
            } else if name == "popover-chat-working" {
                state.live = false
                state.listening = false
                state.coordinatorWorkingState = .thinking(
                    label: "Thinking…",
                    startedAt: Date().addingTimeInterval(-1.4)
                )
                state.overlay.model.micLevel = 0.0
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
                initialCoordinatorChatExpanded: coordinatorChatExpanded,
                initialInlineChatDraft: initialInlineChatDraft
            )
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.65 : 0.16), radius: 24, y: 12)
                .shadow(color: srgb(0x000000, opacity: isDark ? 0.34 : 0.07), radius: 3, y: 1)
                .padding(.top, 28)
                .padding(.horizontal, 34)
                .padding(.bottom, 38)
        }
        .fixedSize()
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

    /// High-resolution close-up of the overlapping `[Avatar(ring)]⫘[ModelLogo]` chips,
    /// status ring states, and 26pt approval-header stack in dark & light Liquid Glass.
    private static func chipsZoomPreviewCanvas(isDark: Bool) -> some View {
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
            ActorSeen(id: "live:claude:1", name: "Claude Code · ai-command-center", voice: "af_heart", working_on: "Updating avatar ring", speaking: false, provider: "claude"),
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
                        attentionActorID: "ai:claude:ada",
                        showFocusedDetail: false
                    )
                    .frame(width: 328, alignment: .leading)
                }

                Divider().overlay(P.hairline)

                VStack(alignment: .leading, spacing: 10) {
                    Text("STATUS RINGS (NO FLOATING DOTS)")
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
    /// 2. Side-by-side live `ActorIdentityStack` strip comparing Characters vs Globs (status rings + lip-sync + provider overlap).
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
                            SettingsRow(title: "Input mode") {
                                ModeSegments(mode: .constant(.background), driveAllowed: true)
                                    .frame(width: 290)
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
                                        circularFrame: false,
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

    /// 100% headless off-screen `ImageRenderer` stage for every Settings tab (ZERO window activation).
    @MainActor
    private static func settingsHeadlessPreviewCanvas(
        state: AppState,
        pane: SettingsView.Pane,
        isDark: Bool,
        windowHeight: CGFloat
    ) -> some View {
        let windowSurface = isDark ? srgb(0x16171A) : srgb(0xF6F6F7)
        let windowStroke = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
        let settings = SettingsView(state: state, initialPane: pane)
        let profileController = ProfileSetupController.previewSample()

        return ZStack {
            HStack(alignment: .top, spacing: 0) {
                SettingsSidebarColumn(
                    selectedPane: .constant(pane),
                    searchText: .constant(""),
                    profile: settings.sidebarProfileSummary,
                    showTrafficLights: true,
                    cornerRadius: Theme.Radius.tahoeSidebar
                )
                .frame(width: SettingsMetrics.sidebarIdealWidth)
                .padding(.vertical, Theme.Radius.tahoeSidebarInset)
                .padding(.leading, Theme.Radius.tahoeSidebarInset)

                VStack(alignment: .leading, spacing: 0) {
                    SettingsStaticToolbarHeader(
                        title: pane.rawValue,
                        canGoBack: pane != .general,
                        canGoForward: false,
                        showCompactTitle: false
                    )

                    Group {
                        if pane == .profiles {
                            ProfileSetupView(state: state, controller: profileController)
                        } else {
                            settings.detailContent(for: pane)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .toggleStyle(CanopySwitch())
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(width: SettingsMetrics.windowWidth, height: windowHeight)
            .background(windowSurface)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.tahoeWindow, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.tahoeWindow, style: .continuous)
                    .strokeBorder(windowStroke, lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.45 : 0.14), radius: 22, y: 10)
            .padding(24)
        }
        .background(isDark ? srgb(0x0B0C10) : srgb(0xE6E5E3))
        .fixedSize()
    }

    /// Sample tasks shaped like the design mock. Never saved to disk.
    static func sample() -> AppState {
        let s = AppState.shared
        s.keyIsSaved = { _ in true }  // the sample has a working model: no Keychain read, no offer
        s.provider = "OpenAI"
        s.model = "gpt-6-luna"
        s.chatgptSignIn = .missing  // and the Codex CLI is never run for a shot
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
            ActorSeen(id: "ai:antigravity:neon", name: "Neon", voice: "am_michael", working_on: "Reviewing the actor stack", speaking: true, provider: "antigravity"),
            ActorSeen(id: "live:claude:1", name: "Claude Code · ai-command-center", voice: "af_heart", working_on: "Cutting the forehand edit", speaking: false, provider: "claude"),
            ActorSeen(id: "live:t3:2", name: "T3 Code", voice: "af_bella", working_on: "Verifying the release build", speaking: false, provider: "t3-code"),
            ActorSeen(id: "live:codex:3", name: "Codex", voice: "am_adam", working_on: nil, speaking: false, provider: "openai"),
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
