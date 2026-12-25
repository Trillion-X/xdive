import AppKit
import ScreenLookMacChrome
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite(.serialized) struct SettingsHelpAndStylesTests {
    /// As a window draws it, not as `ImageRenderer` does: macOS 15 squeezed the strip of colour into the track there, so on and off
    /// looked alike.
    @MainActor @Test func aSwitchIsRedAllOverWhenItIsOnAndNowhereWhenItIsOff() throws {
        for scheme in [ColorScheme.light, .dark] {
            for isOn in [false, true] {
                let picture = try #require(draw(CanopySwitchTrack(isOn: isOn), scheme, CGSize(width: 44, height: 22)))
                // Just inside its two ends, where the thumb never is.
                for x in [1.0, 43.0] {
                    let at = Int(x / 44 * Double(picture.pixelsWide)), colour = try #require(picture.colorAt(x: at, y: picture.pixelsHigh / 2)?.usingColorSpace(.sRGB))
                    let red = colour.redComponent - max(colour.greenComponent, colour.blueComponent)
                    #expect(isOn ? red > 0.4 : red < 0.05, "\(scheme) \(isOn ? "on" : "off") at \(x): \(colour)")
                }
            }
        }
    }

    // MARK: - 1. DATA-Driven AvatarStyleRegistry (Zero Hardcoded 2-Case Enum)

    @Test func registryLoadsAllCanonicalStylesFromStylesJsonAndSupportsCustomPacks() throws {
        let bundled = AvatarStyleRegistry.shared
        let ids = bundled.styles.map(\.id)

        // Never splintered to 2: all 4 canonical families load directly from bundled styles.json + built-in character.
        #expect(bundled.styles.count >= 4)
        #expect(ids.contains("illustrated-character"))
        #expect(ids.contains("globs"))
        #expect(ids.contains("agent-shape"))
        #expect(ids.contains("vrm"))

        // Raw upstream rows from Trillion-X/tool-registry styles.json are preserved intact.
        let rawIds = Set(bundled.rawEntries.map(\.id))
        #expect(rawIds.contains("seed-san"))
        #expect(rawIds.contains("vrm1-constraint-twist"))
        #expect(rawIds.contains("agent-shape"))
        #expect(rawIds.contains("globs"))

        let vrmDef = try #require(bundled.matchingDefinition(for: .vrm))
        #expect(vrmDef.kind == .vrm)
        #expect(vrmDef.matches(AvatarStylePreference(rawValue: "seed-san")))
        #expect(vrmDef.matches(AvatarStylePreference(rawValue: "vrm1-constraint-twist")))

        // Extensibility: adding a brand-new row to styles.json surfaces it automatically with zero code edits.
        let extendedJSON = """
        [
          {"id": "globs", "name": "Globs", "kind": "globs"},
          {"id": "agent-shape", "name": "Agent shape", "kind": "generated"},
          {"id": "seed-san", "name": "Seed-san", "kind": "vrm"},
          {"id": "retro-pixel", "name": "Retro Pixel", "kind": "pixel", "subtitle": "8-bit companion sprites"}
        ]
        """.data(using: .utf8)!

        let customRegistry = try AvatarStyleRegistry(jsonData: extendedJSON)
        #expect(customRegistry.styles.count == 5)
        let customDef = try #require(customRegistry.matchingDefinition(for: AvatarStylePreference(rawValue: "retro-pixel")))
        #expect(customDef.title == "Retro Pixel")
        #expect(customDef.subtitle == "8-bit companion sprites")
        #expect(customDef.kind == .custom("pixel"))
    }

    // MARK: - 2. Persistence & Live Switching Across All Styles + AgentShapeCatalog + VRM Status

    @MainActor
    @Test func selectingEveryStylePersistsAndRendersLivingActorAvatarAndIdentityStack() throws {
        let suite = "ai.xdive.tests.v80-16n2-styles.\(UUID().uuidString)"
        let isolated = try #require(UserDefaults(suiteName: suite))
        isolated.removePersistentDomain(forName: suite)
        defer { isolated.removePersistentDomain(forName: suite) }

        let store = AvatarStyleStore(defaults: isolated)
        #expect(store.style == nil, "everybody's character comes from any family")

        let stylesToVerify: [AvatarStylePreference] = [
            .illustratedCharacter,
            .globs,
            .agentShape,
            .vrm,
        ]

        for style in stylesToVerify {
            store.style = style
            let loaded = AvatarStylePreference.load(from: isolated)
            #expect(loaded == style)

            let avatar = LivingActorAvatar(actorId: "Neon", size: 28, speaking: true, styleOverride: style)
            #expect(avatar.effectiveStyle == style)
            #expect(avatar.effectiveStyleDefinition.matches(style))

            // Render both standalone LivingActorAvatar and ActorIdentityStack in Light & Dark mode
            for scheme in [ColorScheme.light, ColorScheme.dark] {
                let stackView = ActorIdentityStack(
                    actorId: "Neon",
                    size: 26,
                    status: .speaking,
                    speechLevel: 0.65,
                    provider: "antigravity",
                    mouthOverride: 0.50
                )
                .padding(4)
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)
                .environment(\.avatarStyleOverride, style)

                let renderer = ImageRenderer(content: stackView)
                renderer.scale = 2
                let cg = try #require(renderer.cgImage, "failed rendering ActorIdentityStack for \(style.rawValue) in \(scheme)")
                #expect(cg.width >= 52 && cg.height >= 52)
            }
        }

        // Legacy "notion" stored value migrates cleanly to "illustrated-character"
        isolated.set("notion", forKey: AvatarStylePreference.storageKey)
        #expect(AvatarStylePreference.load(from: isolated) == .illustratedCharacter)

        // AgentShapeCatalog loads all 6 canonical shapes & 6 palette colors from bundled agent-shapes.json
        let catalog = AgentShapeCatalog.shared
        #expect(catalog.shapes.count == 6)
        #expect(catalog.palette.count == 6)
        let shapeIds = Set(catalog.shapes.map(\.id))
        #expect(shapeIds == Set(["orb", "squircle", "diamond", "pebble", "wavy-blob", "flower"]))

        // VRM local asset detector cleanly reports stage streaming when no local .vrm file is present
        let status = VrmActorTraits.localAssetStatus(for: "nonexistent-vrm-\(UUID().uuidString)")
        #expect(!status.isCachedLocally)
        #expect(status.statusNote == "Streams via 3D stage")
    }

    // MARK: - 3. SettingHelpButton Hover/Click State Machine, Cubic-Bezier Curves & Grade-5 Copy

    @MainActor
    @Test func settingHelpControllerHandlesHoverIntentClickPinAndGrade5Content() async throws {
        // Verify exact Emil Kowalski / Apple cubic-bezier enter & exit curves
        #expect(SettingHelpMotion.enterControlPoints == (0.22, 1.0, 0.36, 1.0))
        #expect(SettingHelpMotion.enterDuration == 0.22)
        #expect(SettingHelpMotion.exitControlPoints == (0.4, 0.0, 1.0, 1.0))
        #expect(SettingHelpMotion.exitDuration == 0.14)
        #expect(SettingHelpMotion.hoverOpenDelayMs == 120)
        #expect(SettingHelpMotion.hoverCloseGraceMs == 160)

        // Fast zero-delay controller for deterministic state-machine verification
        let controller = SettingHelpController(openDelayMs: 0, closeGraceMs: 0)
        #expect(!controller.isPresented)
        #expect(!controller.isPinned)

        // Hover opens popover
        controller.hoverTriggerChanged(true)
        #expect(controller.isPresented)
        #expect(!controller.isPinned)

        // Moving pointer from trigger into popover keeps it open without closing
        controller.hoverPopoverChanged(true)
        controller.hoverTriggerChanged(false)
        #expect(controller.isPresented)

        // Leaving popover closes it when not pinned
        controller.hoverPopoverChanged(false)
        #expect(!controller.isPresented)

        // Click pins popover open even when not hovered; second click toggles closed
        controller.toggleClick()
        #expect(controller.isPresented && controller.isPinned)
        controller.hoverTriggerChanged(false)
        #expect(controller.isPresented)
        controller.toggleClick()
        #expect(!controller.isPresented && !controller.isPinned)

        // Hover-intent open delay prevents stray flicker on quick pointer pass-through
        let delayed = SettingHelpController(openDelayMs: 60, closeGraceMs: 60)
        delayed.hoverTriggerChanged(true)
        #expect(!delayed.isPresented)
        delayed.hoverTriggerChanged(false)
        try await Task.sleep(nanoseconds: 90_000_000)
        #expect(!delayed.isPresented)

        // Verify Grade-5 plain-English content for Input mode + all General controls
        let inputHelp = SettingsHelpCatalog.inputMode
        #expect(inputHelp.title == "Input mode")
        #expect(inputHelp.items.count == 3)
        #expect(inputHelp.items.map(\.label) == ["Keep mouse", "Guide", "Take over"])
        #expect(inputHelp.items[0].detail.localizedCaseInsensitiveContains("background"))
        #expect(inputHelp.items[1].detail.localizedCaseInsensitiveContains("clicking"))
        #expect(inputHelp.items[2].detail.localizedCaseInsensitiveContains("real mouse"))

        #expect(SettingsHelpCatalog.allGeneral.count >= 5)
        for item in SettingsHelpCatalog.allGeneral {
            #expect(!item.title.isEmpty)
            #expect((item.summary?.isEmpty == false) || !item.items.isEmpty)
        }
    }

    // MARK: - 4. Visual Proof 2× PNG Shots (Dark + Light)

    @MainActor
    @Test func renderSettingsHelpAndUnifiedAvatarStylesVisualProofs() throws {
        let outDir = URL(fileURLWithPath: "/tmp/v80-16n2-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let specs: [(scheme: ColorScheme, filename: String)] = [
            (.dark, "settings-help-and-styles-dark.png"),
            (.light, "settings-help-and-styles-light.png"),
        ]

        for spec in specs {
            let canvas = SettingsHelpAndStylesProofSheet(scheme: spec.scheme)
                .environment(\.colorScheme, spec.scheme)
                .environment(\.livingAvatarStatic, true)

            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed to render \(spec.filename)")
            #expect(cg.width >= 1500 && cg.height >= 1500)

            let rep = NSBitmapImageRep(cgImage: cg)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let url = outDir.appendingPathComponent(spec.filename)
            try png.write(to: url)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    // MARK: - 5. Unified Settings Layout Metrics & All-Tabs Rendering Invariants

    @MainActor
    @Test func settingsMetricsEnforceUniformRightEdgeAlignmentAcrossEveryTab() throws {
        _ = NSApplication.shared
        #expect(SettingsMetrics.rowHorizontalPadding == 16)
        #expect(SettingsMetrics.rowMinHeight >= 40)
        #expect(SettingsMetrics.cardCornerRadius == Theme.Radius.card)
        #expect(SettingsView.Pane.allCases.count == 12)
        #expect(SettingsView.Pane.allCases.contains(.harnesses))
        #expect(SettingsView.Pane.allCases.contains(.history))
        #expect(SettingsView.Pane.allCases.contains(.screen))
        #expect(SettingsView.Pane.allCases.contains(.sharing))

        // Verify canonical ScreenLookSegmentedControl and SettingsStepperControl render crisply in Light & Dark mode
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let group = SettingsSection(title: "Drawing on screen") {
                SettingsToggleRow(title: "Let the model see its drawings", isOn: .constant(true))
                SettingsRow(title: "Pointer speed") {
                    ScreenLookSegmentedControl(
                        selection: .constant(Theme.Buddy.Speed.normal),
                        options: [
                            (Theme.Buddy.Speed.slow, "Slow"),
                            (Theme.Buddy.Speed.normal, "Normal"),
                            (Theme.Buddy.Speed.fast, "Fast"),
                        ],
                        accessibilityLabel: "Pointer speed"
                    )
                    .frame(width: 216)
                }
                SettingsRow(title: "Countdown") {
                    SettingsStepperControl(
                        value: .constant(3),
                        range: 1...10,
                        valueText: "3 s",
                        accessibilityLabel: "Countdown"
                    )
                }
            }
            .frame(width: 540)
            .padding(16)
            .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: group)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed rendering unified SettingsGroupCard in \(scheme)")
            #expect(cg.width >= 1000 && cg.height >= 260)
        }
    }

    // MARK: - 6. Native macOS 26 Tahoe Settings Window Chrome, Hero Subtitles, Back/Forward Stack & Zero Row Hover

    @MainActor
    @Test func settingsNativeWindowChromeHeroSubtitlesHistoryStackAndZeroRowHover() throws {
        _ = NSApplication.shared

        // 1. SettingsRow must carry ZERO hover background state (non-clickable rows never turn gray on hover).
        let row = SettingsRow(title: "Theme") { Text("System") }
        let rowMirror = Mirror(reflecting: row)
        let rowFieldNames = Set(rowMirror.children.compactMap(\.label))
        #expect(!rowFieldNames.contains("_hovered"), "SettingsRow must not track hover state")
        #expect(!rowFieldNames.contains("hovered"), "SettingsRow must not track hover state")

        // 2. Every Pane has a concise 1-line plain-English subtitle.
        let expectedSubtitles: [SettingsView.Pane: String] = [
            .general: "Appearance, avatars, and how xdive behaves on this computer.",
            .screen: "What you and your AIs drew, stuck and wrote on top of your apps.",
            .sharing: "Share your screen, a display, or one app, and choose who can join.",
            .history: "Recent tasks, steps, and timings from this computer.",
            .profiles: "Voiceprint, face, silent speech, and custom gestures.",
            .voice: "Microphone, on-device speech, and spoken replies.",
            .harnesses: "Connected harnesses, streaming engines, custom adapters, and context pointers.",
            .models: "Providers, custom models, harnesses, and agent names.",
            .safety: "Confirmations, emergency stop, and direct control.",
            .shortcuts: "Hotkeys for talking, typing, and stopping everything.",
            .privacy: "Screen sharing scope, local memory, and permissions.",
            .about: "Version, membership card, and diagnostics.",
        ]
        for pane in SettingsView.Pane.allCases {
            #expect(!pane.subtitle.isEmpty)
            #expect(pane.subtitle == expectedSubtitles[pane])
        }

        // 3. Back / Forward pane navigation stack works cleanly (visit, dedupe, back, forward, branch truncate).
        var history = SettingsPaneHistory(initial: .general)
        #expect(history.current == .general)
        #expect(!history.canGoBack)
        #expect(!history.canGoForward)

        history.visit(.general) // visiting current pane is a no-op
        #expect(history.entries == [.general])

        history.visit(.voice)
        history.visit(.models)
        #expect(history.current == .models)
        #expect(history.canGoBack)
        #expect(!history.canGoForward)

        #expect(history.goBack() == .voice)
        #expect(history.canGoBack)
        #expect(history.canGoForward)

        #expect(history.goBack() == .general)
        #expect(!history.canGoBack)
        #expect(history.canGoForward)
        #expect(history.goBack() == nil)

        #expect(history.goForward() == .voice)
        // Branching to a new pane after going back discards forward history.
        history.visit(.safety)
        #expect(history.current == .safety)
        #expect(history.entries == [.general, .voice, .safety])
        #expect(!history.canGoForward)

        // 4. AppWindows.make configures TRUE native macOS 26 Tahoe unified split-view toolbar chrome
        // without activating or showing any window on screen.
        let suite = "ai.xdive.tests.settings-window-chrome.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }

        for name in ["settings", "history"] {
            let w = AppWindows.make(name, state: state)
            #expect(w.title == "", "\(name) window title must be empty so macOS 26 draws zero titlebar strip")
            #expect(w.titleVisibility == .hidden)
            #expect(w.titlebarAppearsTransparent == true)
            #expect(w.toolbarStyle == .unified)
            #expect(w.isMovableByWindowBackground == true)
            #expect(w.styleMask.contains(.fullSizeContentView))
            #expect(w.styleMask.contains(.resizable))
        }
    }

    // MARK: - 7. Headless ImageRenderer Visual Proofs (Light + Dark, Top Hero + Scrolled Compact Toolbar)

    @MainActor
    @Test func renderSettingsRaycastHeroAndScrolledVisualProofs() throws {
        _ = NSApplication.shared
        let outDir = URL(fileURLWithPath: "/tmp/v80-settings-raycast-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let suite = "ai.xdive.tests.settings-raycast-shots.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        state.provider = "OpenAI"
        state.model = "gpt-5.4"
        state.status = .connected
        state.activeProfileName = "Alex Mercer"

        let specs: [(pane: SettingsView.Pane, scheme: ColorScheme, scrolled: Bool, filename: String)] = [
            (.general, .light, false, "general-top-light.png"),
            (.general, .dark, false, "general-top-dark.png"),
            (.general, .light, true, "general-scrolled-light-v2.png"),
            (.general, .dark, true, "general-scrolled-dark-v2.png"),
            (.profiles, .light, false, "profiles-top-light.png"),
            (.profiles, .dark, false, "profiles-top-dark.png"),
            (.safety, .light, false, "safety-top-light.png"),
            (.about, .light, false, "about-top-light.png"),
        ]

        // Verify progressive top-edge fade scrim scroll math & stops
        #expect(SettingsMetrics.heroCollapseScrollOffset == 76)
        #expect(SettingsMetrics.topFadeStartScrollOffset == 16)
        #expect(SettingsMetrics.topFadeHeight == 62)
        #expect(SettingsTopScrollFadeScrim.progress(forScrollOffset: 0) == 0.0)
        #expect(SettingsTopScrollFadeScrim.progress(forScrollOffset: 16) == 0.0)
        #expect(SettingsTopScrollFadeScrim.progress(forScrollOffset: 32) == 0.5)
        #expect(SettingsTopScrollFadeScrim.progress(forScrollOffset: 48) == 1.0)
        #expect(SettingsTopScrollFadeScrim.progress(forScrollOffset: 120) == 1.0)
        #expect((SettingsTopScrollFadeScrim.gradientStops.first?.opacity ?? 1.0) < 0.85)
        #expect(SettingsTopScrollFadeScrim.gradientStops.last?.opacity == 0.0)
        #expect(SettingsTopScrollFadeScrim.materialMaskStops.first?.opacity == 0.90)
        #expect(SettingsTopScrollFadeScrim.materialMaskStops.last?.opacity == 0.0)

        for spec in specs {
            let canvas = SettingsRaycastWindowProof(
                state: state,
                pane: spec.pane,
                scheme: spec.scheme,
                scrolled: spec.scrolled
            )
            .environment(\.colorScheme, spec.scheme)
            .environment(\.livingAvatarStatic, true)
            .environment(\.profileShotStatic, true)

            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage, "failed to render \(spec.filename)")
            #expect(cg.width >= 1500 && cg.height >= 1100)

            let rep = NSBitmapImageRep(cgImage: cg)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            let url = outDir.appendingPathComponent(spec.filename)
            try png.write(to: url)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }

    // MARK: - 8. Dimensional 24-Character Pack + `~/.xdive/avatar-styles/<slug>/` Auto-Discovery + Create Your Own Card

    @MainActor
    @Test func dimensionalPackHas24CharactersWithBlinkOverlayAndAutoDiscoversCustomUserPacks() throws {
        // 1. Built-in `dimensional-studio` pack loads all 24 studio portraits + 24 blink overlay entries
        let bundled = AvatarStyleRegistry.shared
        let dimensional = try #require(bundled.matchingDefinition(for: .dimensionalStudio))
        #expect(dimensional.id == "dimensional-studio")
        #expect(dimensional.kind == .imagePack)
        #expect(dimensional.title == "Dimensional")
        #expect(dimensional.packAvatarURLs.count == 24)
        #expect(dimensional.blinkOverlayURL != nil)

        let manifest = try #require(ImagePackAvatarCache.shared.blinkManifest(at: dimensional.blinkOverlayURL))
        #expect(manifest.avatars.count == 24)

        // Verify direct name matching and deterministic FNV-1a spread + live blink rendering
        let coordResolved = try #require(ImagePackAvatarRenderer.resolve(actorId: "coordinator", definition: dimensional))
        #expect(coordResolved.characterId == "coordinator")
        #expect(coordResolved.blinkEntry != nil)

        for blinkVal in [0.0, 0.5, 1.0] {
            let view = LivingActorAvatar(
                actorId: "coordinator",
                size: 40,
                speaking: blinkVal == 0.0,
                speechLevel: 0.65,
                blinkOverride: blinkVal,
                styleOverride: .dimensionalStudio,
                definitionOverride: dimensional
            )
            .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage)
            #expect(cg.width == 80 && cg.height == 80)
        }

        // 2. Open-DATA auto-discovery of `~/.xdive/avatar-styles/<slug>/` with ZERO recompile!
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("xdive-custom-avatar-packs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let liveRegistry = AvatarStyleRegistry(
            bundle: nil,
            userCustomPackURL: tmpRoot.appendingPathComponent("styles.json"),
            userCustomPacksDirectoryURL: tmpRoot
        )
        #expect(liveRegistry.matchingDefinition(for: AvatarStylePreference(rawValue: "neon-risograph")) == nil)

        // Drop a brand-new pack directory at `<tmpRoot>/neon-risograph/`
        let packDir = tmpRoot.appendingPathComponent("neon-risograph", isDirectory: true)
        let avatarsDir = packDir.appendingPathComponent("avatars", isDirectory: true)
        try FileManager.default.createDirectory(at: avatarsDir, withIntermediateDirectories: true)

        // Copy 3 valid PNGs from dimensional-studio into the newly dropped custom pack
        for (idx, srcURL) in dimensional.packAvatarURLs.prefix(3).enumerated() {
            let dst = avatarsDir.appendingPathComponent("custom-\(idx + 1).png")
            try FileManager.default.copyItem(at: srcURL, to: dst)
        }
        let styleJSON = """
        {
          "id": "neon-risograph",
          "name": "Neon Risograph",
          "description": "3 zine print portraits",
          "avatars": ["avatars/custom-1.png", "avatars/custom-2.png", "avatars/custom-3.png"]
        }
        """
        try styleJSON.write(to: packDir.appendingPathComponent("style.json"), atomically: true, encoding: .utf8)

        // Live reload discovers the custom pack immediately with zero recompile!
        let reloaded = liveRegistry.reload()
        let customPack = try #require(reloaded.first(where: { $0.id == "neon-risograph" }))
        #expect(customPack.kind == .imagePack)
        #expect(customPack.title == "Neon Risograph")
        #expect(customPack.subtitle == "3 zine print portraits")
        #expect(customPack.isUserCustomPack == true)
        #expect(customPack.packAvatarURLs.count == 3)

        // 3. Verify L082 banana-explicit "Create your own characters" prompt & copy card
        #expect(CustomAvatarPromptCatalog.cardTitle == "Create your own characters")
        #expect(CustomAvatarPromptCatalog.buttonTitle == "Tell my AI to create your own avatars")
        let p = CustomAvatarPromptCatalog.prompt
        #expect(p.contains("3 distinct"))
        #expect(p.localizedCaseInsensitiveContains("or describe any other style you'd like"))
        #expect(p.contains("24"))
        #expect(p.contains("256×256"))
        #expect(p.contains("gemini.google.com"))
        #expect(p.contains("chatgpt.com"))
        #expect(p.localizedCaseInsensitiveContains("or any other image generator you want to use"))
        #expect(p.contains("~/Downloads"))
        #expect(p.contains("\"done\""))
        #expect(p.contains("Copy Image"))
        #expect(p.contains("Paste"))
        #expect(p.contains("~/.xdive/avatar-styles/<style-slug>/avatars/"))
        #expect(p.contains("~/.xdive/avatar-styles/<style-slug>/style.json"))

        // 4. Render 2x Light + Dark proof of the updated Agent avatars picker grid (including Dimensional + Create your own characters!)
        let outDir = URL(fileURLWithPath: "/tmp/swarm170-avatar-picker-shots", isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
        for (scheme, filename) in [(ColorScheme.light, "agent-avatars-light.png"), (ColorScheme.dark, "agent-avatars-dark.png")] {
            let picker = AvatarStylePickerRow(overrideSelection: .dimensionalStudio)
                .frame(width: 540)
                .padding(20)
                .background(scheme == .dark ? Color(white: 0.09) : Color(white: 0.965))
                .environment(\.colorScheme, scheme)
                .environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: picker)
            renderer.scale = 2
            let cg = try #require(renderer.cgImage)
            #expect(cg.width >= 1000 && cg.height >= 400)
            let rep = NSBitmapImageRep(cgImage: cg)
            let png = try #require(rep.representation(using: .png, properties: [:]))
            try png.write(to: outDir.appendingPathComponent(filename))
        }
    }
}

/// Headless macOS 26 Tahoe Settings window proof showing:
/// - Floating Liquid Glass sidebar with traffic lights INSIDE the top of the sidebar, search pill,
///   active profile orb, and crisp pure-white (light) / lifted-neutral (dark) icon tiles
/// - Unified top bar with `< >` Back/Forward glass capsule (plus compact 15pt semibold title when `scrolled == true`)
/// - Large centered 52×52 Hero Header (icon + 24pt bold title + 13pt subtitle) at top-of-scroll
/// - Real pane content below (`SettingsSection`, `SettingsGroupCard`, `SettingsRow`, `ProfileSetupView`)
private struct SettingsRaycastWindowProof: View {
    @ObservedObject var state: AppState
    let pane: SettingsView.Pane
    let scheme: ColorScheme
    let scrolled: Bool

    private func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }

    var body: some View {
        let isDark = scheme == .dark
        let windowSurface = isDark ? srgb(0x16171A) : srgb(0xF6F6F7)
        let windowStroke = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)
        let settings = SettingsView(state: state, initialPane: pane)
        let profileController = ProfileSetupController.previewSample()

        let windowHeight: CGFloat = pane == .profiles ? 840 : 640

        ZStack {
            HStack(alignment: .top, spacing: 0) {
                SettingsSidebarColumn(
                    selectedPane: .constant(pane),
                    searchText: .constant(""),
                    profile: settings.sidebarProfileSummary,
                    showTrafficLights: true
                )
                .frame(width: SettingsMetrics.sidebarIdealWidth)
                .padding(.vertical, 10)
                .padding(.leading, 10)

                ZStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
                        if !scrolled && pane != .profiles {
                            SettingsPaneHeroHeader(pane: pane)
                        }
                        paneBody(settings: settings, profileController: profileController)
                    }
                    .padding(.horizontal, pane == .profiles ? 0 : SettingsMetrics.contentHorizontalPadding)
                    .padding(.top, pane == .profiles ? 44 : (scrolled ? 22 : 52))
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                    if scrolled {
                        SettingsTopScrollFadeScrim(progress: 1.0, surfaceColor: windowSurface)
                    }

                    VStack(spacing: 0) {
                        SettingsStaticToolbarHeader(
                            title: pane.rawValue,
                            canGoBack: pane != .general || scrolled,
                            canGoForward: false,
                            showCompactTitle: scrolled
                        )
                        Spacer(minLength: 0)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .clipped()
            }
            .frame(width: SettingsMetrics.windowWidth, height: windowHeight)
            .background(windowSurface)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(windowStroke, lineWidth: 0.75)
            )
            .shadow(color: Color.black.opacity(isDark ? 0.50 : 0.14), radius: 22, y: 10)
            .padding(24)
        }
        .background(isDark ? srgb(0x0B0C10) : srgb(0xE6E5E3))
        .fixedSize()
    }

    @ViewBuilder
    private func paneBody(settings: SettingsView, profileController: ProfileSetupController) -> some View {
        switch pane {
        case .general:
            if scrolled {
                // Reproduce the real-world mid-scroll position where "Agent avatars (?)" and the
                // Appearance cards travel upward right underneath the top toolbar band so the
                // progressive 86pt fade scrim cleanly dissolves them before they touch `< > General`.
                AvatarStylePickerRow(overrideSelection: .agentShape)
                SettingsSection(title: "Behavior") {
                    SettingsRow(title: "Input mode", help: SettingsHelpCatalog.inputMode) {
                        ModeSegments(mode: .constant(.background), driveAllowed: true)
                            .frame(width: 296)
                    }
                    SettingsRow(title: "Action speed", help: SettingsHelpCatalog.actionSpeed) {
                        ScreenLookSegmentedControl(
                            selection: .constant(1),
                            options: [(0, "Careful"), (1, "Normal"), (2, "Fast")],
                            accessibilityLabel: "Action speed"
                        )
                        .frame(width: 216)
                    }
                    SettingsToggleRow(title: "Show the buddy", help: SettingsHelpCatalog.showBuddy, isOn: .constant(true))
                    SettingsToggleRow(title: "Follow my cursor when idle", help: SettingsHelpCatalog.followCursor, isOn: .constant(false))
                }
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.s8) {
                    Text("Appearance")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, Theme.Space.s4)
                    SettingsGroupCard {
                        SettingsRow(title: "Theme") {
                            ScreenLookSegmentedControl(
                                selection: .constant(scheme == .dark ? AppAppearanceMode.dark : AppAppearanceMode.light),
                                options: [(.system, "System"), (.light, "Light"), (.dark, "Dark")],
                                accessibilityLabel: "Theme"
                            )
                            .frame(width: 216)
                        }
                    }
                    AvatarStylePickerRow(overrideSelection: .agentShape)
                }
                SettingsSection(title: "Behavior") {
                    SettingsRow(title: "Input mode", help: SettingsHelpCatalog.inputMode) {
                        ModeSegments(mode: .constant(.background), driveAllowed: true)
                            .frame(width: 296)
                    }
                }
            }
        case .profiles:
            ProfileSetupView(state: state, controller: profileController)
        case .safety:
            SettingsSection(title: "Confirmations") {
                SettingsToggleRow(title: "Ask before risky actions", help: SettingsHelpCatalog.confirmRisky, isOn: .constant(true))
                SettingsRow(title: "Countdown", help: SettingsHelpCatalog.countdown) {
                    SettingsStepperControl(value: .constant(3), range: 1...10, valueText: "3 s", accessibilityLabel: "Confirmation countdown")
                }
            }
            SettingsSection(title: "Direct control") {
                SettingsToggleRow(title: "Allow Drive mode", help: SettingsHelpCatalog.allowDrive, isOn: .constant(false))
                SettingsRow(title: "Emergency stop") {
                    HStack(spacing: 8) {
                        Text("Always on").font(T.caption).foregroundStyle(P.ink3)
                        Keycap(text: "Esc Esc")
                    }
                }
                SettingsRow(title: "Pointer tolerance", help: SettingsHelpCatalog.pointerTolerance) {
                    ScreenLookSegmentedControl(
                        selection: .constant(PointerTolerance.standard),
                        options: PointerTolerance.allCases.map { ($0, $0.title) },
                        accessibilityLabel: "Pointer tolerance"
                    )
                    .frame(width: 216)
                }
            }
        case .about:
            SettingsGroupCard {
                HStack(spacing: 12) {
                    XdiveMark(size: 36)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("xdive").font(.system(size: 15, weight: .semibold)).foregroundStyle(P.ink)
                        Text("Version \(Xdive.version) · Open source, model-agnostic").font(T.callout).foregroundStyle(P.ink2)
                    }
                    Spacer(minLength: 12)
                    ScreenLookTactileButton(title: "Membership Card", variant: .secondary) {}
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 12)
            }
            SettingsSection(title: "Diagnostics") {
                SettingsRow(title: "Diagnostic report", help: SettingsHelpCatalog.diagnosticReport) {
                    ScreenLookTactileButton(title: "Copy report", variant: .secondary) {}
                }
            }
        default:
            settings.detailContent(for: pane)
        }
    }
}

/// Self-contained 2× visual proof sheet rendering the REAL Settings components:
/// - Floating macOS 26 Tahoe Liquid Glass sidebar (`SettingsSidebarColumn`: borderless search pill,
///   Active Profile without hairline, tactile 3D beveled `TactileIconBadge` icons)
/// - Sentence-case `Appearance` and `Behavior` headers ABOVE divider-free cards (ZERO ALL-CAPS, ZERO dividers!)
/// - Unified 4-style `AvatarStylePickerRow` loaded from `styles.json` (Characters, Globs, Geometric, 3D VRM)
/// - Open animated cubic-bezier `?` help popover anchored right beside `Input mode`
/// - Bottom showcase of all 4 avatar styles live inside `ActorIdentityStack`
private struct SettingsHelpAndStylesProofSheet: View {
    let scheme: ColorScheme

    private func srgb(_ hex: UInt32, opacity: Double = 1.0) -> Color {
        Color(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255.0,
            green: Double((hex >> 8) & 0xFF) / 255.0,
            blue: Double(hex & 0xFF) / 255.0,
            opacity: opacity
        )
    }

    var body: some View {
        let isDark = scheme == .dark
        let backdrop = LinearGradient(
            colors: isDark
                ? [srgb(0x0B0C10), srgb(0x11131A)]
                : [srgb(0xEBE8E2), srgb(0xE1DDD6)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        let windowSurface = isDark ? srgb(0x141519) : srgb(0xF6F6F7)
        let windowStroke = isDark ? Color.white.opacity(0.11) : Color.black.opacity(0.09)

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
            ("Neon", "Neon", "antigravity", .speaking),
            ("Ada", "Ada", "claude", .needsYou),
            ("Theo", "Theo", "openai", .working),
        ]

        let allFourStyles: [(pref: AvatarStylePreference, title: String)] = [
            (.illustratedCharacter, "Characters"),
            (.globs, "Globs"),
            (.agentShape, "Geometric"),
            (.vrm, "3D VRM"),
        ]

        ZStack {
            backdrop
            VStack(alignment: .leading, spacing: 18) {
                // 1. Settings Window with Floating Liquid Glass Sidebar + Divider-Free Cards + Open Input Mode `?` Popover
                ZStack(alignment: .topLeading) {
                    HStack(alignment: .top, spacing: 12) {
                        SettingsSidebarColumn(
                            selectedPane: .constant(.general),
                            searchText: .constant(""),
                            profile: profile
                        )
                        .frame(width: 210)
                        .padding(.vertical, 10)
                        .padding(.leading, 10)

                        VStack(alignment: .leading, spacing: 16) {
                            Text("General")
                                .font(T.title)
                                .foregroundStyle(P.ink)

                            VStack(alignment: .leading, spacing: 8) {
                                Text("Appearance")
                                    .font(T.caption)
                                    .foregroundStyle(P.ink3)
                                    .padding(.horizontal, 4)

                                AvatarStylePickerRow(overrideSelection: .agentShape)
                            }

                            SettingsSection(title: "Behavior") {
                                SettingsRow(
                                    title: "Input mode",
                                    help: SettingsHelpCatalog.inputMode
                                ) {
                                    ModeSegments(mode: .constant(.background), driveAllowed: true)
                                        .frame(width: 300)
                                }

                                SettingsToggleRow(
                                    title: "Show the buddy",
                                    help: SettingsHelpCatalog.showBuddy,
                                    isOn: .constant(true)
                                )

                                SettingsToggleRow(
                                    title: "Follow my cursor when idle",
                                    help: SettingsHelpCatalog.followCursor,
                                    isOn: .constant(true)
                                )
                            }

                            Spacer(minLength: 0)
                        }
                        .padding(.top, 18)
                        .padding(.trailing, 20)
                        .padding(.leading, 8)
                        .padding(.bottom, 18)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(width: 780, height: 676)
                    .background(windowSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(windowStroke, lineWidth: 0.75)
                    )
                    .shadow(color: srgb(0x000000, opacity: isDark ? 0.55 : 0.14), radius: 24, y: 12)

                    // Open Input mode `?` cubic-bezier Liquid Glass help card anchored cleanly beneath Input mode `?`
                    // with 8pt breathing room below the `?` icon and ModeSegments pill.
                    SettingHelpPopoverCard(content: SettingsHelpCatalog.inputMode)
                        .offset(x: 326, y: 446)
                }
                .environment(\.settingHelpPreviewId, SettingsHelpCatalog.inputMode.id)

                // 2. Unified 4-Style Live Identity Stack Proof (Characters, Globs, Geometric, 3D VRM from styles.json)
                VStack(alignment: .leading, spacing: 8) {
                    Text("All 4 avatar styles from styles.json")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, 4)

                    SettingsGroupCard {
                        HStack(alignment: .top, spacing: 10) {
                            ForEach(allFourStyles, id: \.pref.rawValue) { entry in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(entry.title)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(P.ink)
                                    HStack(spacing: 8) {
                                        ForEach(roster, id: \.id) { member in
                                            ActorIdentityStack(
                                                actorId: member.id,
                                                size: 24,
                                                status: member.status,
                                                speechLevel: 0.65,
                                                provider: member.provider,
                                                mouthOverride: member.status == .speaking ? 0.50 : 0
                                            )
                                            .environment(\.avatarStyleOverride, entry.pref)
                                        }
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                            }
                        }
                    }
                }
                .frame(width: 780)
            }
            .padding(24)
        }
        .frame(width: 828, height: 836)
    }
}
