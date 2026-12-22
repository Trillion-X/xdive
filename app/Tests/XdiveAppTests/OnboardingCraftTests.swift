import AppKit
import CoreGraphics
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

@Suite("Onboarding Craft & Live Feedback Upgrades")
struct OnboardingCraftTests {

    @MainActor
    @Test func layeredSpacesArtRendersCleanlyInDarkAndLightMode() {
        let app = NSApplication.shared
        var renderedImages: [ColorScheme: CGImage] = [:]

        for scheme in [ColorScheme.dark, .light] {
            let appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            app.appearance = appearance

            let view = LayeredSpacesArt()
                .frame(width: 580)
                .padding(12)
                .background(OB.surface)
                .environment(\.onboardingStatic, true)
                .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            var cgImage: CGImage?
            (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                cgImage = renderer.cgImage
            }
            #expect(cgImage != nil, "LayeredSpacesArt must render cleanly in \(scheme) mode")
            if let cgImage {
                #expect(cgImage.width > 400)
                #expect(cgImage.height > 200)
                renderedImages[scheme] = cgImage
            }
        }

        // Verify dark and light mode produce genuinely distinct tonal renderings (Screen Look parity).
        if let darkImg = renderedImages[.dark], let lightImg = renderedImages[.light] {
            let darkLuma = meanLuminance(of: darkImg)
            let lightLuma = meanLuminance(of: lightImg)
            #expect(lightLuma > darkLuma + 0.15,
                    "Light mode (\(lightLuma)) should be measurably brighter than dark mode (\(darkLuma))")
        }
    }

    @Test func layeredSpacesPlanesMatchCanonicalOrderAndNonOverlappingRhythm() {
        let titles = LayeredSpacePlane.topToBottom.map(\.title)
        #expect(titles == ["Unlimited AI Spaces", "Linda AI", "Friends & Coworkers", "Your Desktop"])

        let centers = LayeredSpacePlane.topToBottom.map { LayeredSpacesLayout.centerY(for: $0) }
        for i in 0..<(centers.count - 1) {
            let gap = centers[i + 1] - centers[i]
            #expect(gap >= 50, "Adjacent isometric planes must stay cleanly separated (gap=\(gap))")
        }

        // Verify both animated flow scenarios activate distinct combinations of planes.
        let scenario1 = LayeredSpacesLayout.activePlanes(at: 1.4)
        #expect(scenario1.contains(.yourDesktop))
        #expect(scenario1.contains(.friends))
        #expect(scenario1.contains(.lindaAI))

        let scenario2 = LayeredSpacesLayout.activePlanes(at: 5.4)
        #expect(scenario2.contains(.unlimitedAI))
        #expect(scenario2.contains(.yourDesktop))
    }

    @Test func permissionSubtitlesAreCrispFiveWordPlainStatementsWithZeroEmDashes() {
        #expect(OnboardingView.permissionInfo.count == 3)
        for info in OnboardingView.permissionInfo {
            let words = info.why.split(whereSeparator: { $0.isWhitespace })
            #expect(words.count >= 4 && words.count <= 6,
                    "\(info.name) subtitle should be ~5 crisp words, got \(words.count): '\(info.why)'")
            #expect(!info.why.contains("—"),
                    "\(info.name) subtitle must not contain em dashes: '\(info.why)'")
        }
    }

    @MainActor
    @Test func welcomeStepIncludesLayeredSpacesAndLightspeedInDarkAndLight() async {
        let state = onboardingState()
        let entries = await spoken(.welcome, state)
        let labels = entries.map(\.label)

        #expect(labels.contains("Meet xdive"))
        #expect(labels.contains { $0.contains("Layered spaces: Your Desktop, Friends & Coworkers, Linda AI, and Unlimited AI Spaces") })
        #expect(labels.contains { $0.contains("Lightspeed comparison") })
    }

    @MainActor
    @Test func agentStepShowsExplicitLiveSpinnerForScanningAndConnectingStates() {
        _ = NSApplication.shared
        let state = onboardingState()

        // 1. Scanning state shows explicit scanning indicator (never silent blank screen).
        state.agentAccounts = [.codex: .checking, .claude: .checking, .antigravity: .checking]
        OBAccessibilityLog.entries = []
        OBAccessibilityLog.recording = true
        let scanRenderer = ImageRenderer(
            content: OnboardingView(state: state, flow: .walked(to: .agent))
                .environment(\.onboardingStatic, true)
        )
        scanRenderer.scale = 0.5
        #expect(scanRenderer.cgImage != nil)
        let scanLabels = OBAccessibilityLog.entries.map(\.label)
        OBAccessibilityLog.recording = false
        #expect(scanLabels.contains { $0.contains("Scanning for AI apps") })

        // 2. Active per-app / batch connect shows explicit Connecting indicator on both card and row.
        state.agentAccounts = [.codex: .signedIn, .claude: .signedIn, .antigravity: .missing]
        OBAccessibilityLog.entries = []
        OBAccessibilityLog.recording = true
        let connectRenderer = ImageRenderer(
            content: OnboardingView(
                state: state,
                flow: .walked(to: .agent),
                previewConnectingAgentIDs: ["codex"]
            )
            .environment(\.onboardingStatic, true)
        )
        connectRenderer.scale = 0.5
        #expect(connectRenderer.cgImage != nil)
        let connectLabels = OBAccessibilityLog.entries.map(\.label)
        OBAccessibilityLog.recording = false
        #expect(connectLabels.contains("Connecting AI apps"))
        #expect(connectLabels.contains("ChatGPT / Codex: connecting"))
    }

    @MainActor
    @Test func personalizeAutoHydratesNameFromNSFullUserNameWhenUnsetAndRespectsSavedProfile() {
        // 1. Empty saved profile & state -> hydrates automatically from system full user name.
        let hydrated = OnboardingView.resolvedInitialPersonalizeName(
            profileName: nil,
            savedStateName: "",
            systemFullUserName: { "Jordan Rivera" }
        )
        #expect(hydrated == PersonalizeNameParts(firstName: "Jordan", lastName: "Rivera"))

        // 2. Saved profile takes precedence over NSFullUserName().
        let fromProfile = OnboardingView.resolvedInitialPersonalizeName(
            profileName: "Maya Lin",
            savedStateName: "Old Name",
            systemFullUserName: { "Jordan Rivera" }
        )
        #expect(fromProfile == PersonalizeNameParts(firstName: "Maya", lastName: "Lin"))

        // 3. Persisted AppState.activeProfileName takes precedence over NSFullUserName().
        let fromState = OnboardingView.resolvedInitialPersonalizeName(
            profileName: "Primary Profile",
            savedStateName: "Alec Chen",
            systemFullUserName: { "Jordan Rivera" }
        )
        #expect(fromState == PersonalizeNameParts(firstName: "Alec", lastName: "Chen"))

        // 4. System placeholder account names (root, System Administrator, Guest User) are skipped.
        for placeholder in ["System Administrator", "root", "admin", "Guest User", "   "] {
            let skipped = OnboardingView.resolvedInitialPersonalizeName(
                profileName: nil,
                savedStateName: "",
                systemFullUserName: { placeholder }
            )
            #expect(skipped.isEmpty, "System placeholder '\(placeholder)' must not pre-fill user name")
        }

        // 5. Default parameter actually reads macOS NSFullUserName().
        let realSystemParsed = PersonalizeNameParts.parse(from: NSFullUserName())
        let defaultHydrated = OnboardingView.resolvedInitialPersonalizeName(
            profileName: nil,
            savedStateName: ""
        )
        if !realSystemParsed.isEmpty {
            #expect(defaultHydrated == realSystemParsed)
        }
    }

    @MainActor
    @Test func practiceStepShowsCalmConfirmationStripWithoutClutter() async {
        let state = onboardingState()
        state.voiceOn = true
        let entries = await spoken(.practice, state)
        let labels = entries.map(\.label)

        #expect(labels.contains("You're ready."))
        #expect(labels.contains { $0.contains("Voice ready") })
        #expect(labels.contains { $0.contains("Press Escape twice to stop anytime.") })
    }

    @MainActor
    @Test func launchAtLoginToggleAppearsInOnboardingAndStaysInSyncWithSettings() async throws {
        final class FakeLoginService: LoginItemService {
            var state: LoginItemState = .off
            var calls: [String] = []
            func register() throws { calls.append("register"); state = .on }
            func unregister() throws { calls.append("unregister"); state = .off }
        }

        let suite = "ai.xdive.onboarding-login-sync.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let fakeService = FakeLoginService()
        let state = AppState(store: store, loginItem: LaunchAtLogin(service: fakeService))
        #expect(state.launchAtLoginEnabled == false)

        // Personalize step exposes the Launch-at-Login control with VoiceOver label & hint.
        let entries = await spoken(.personalize, state)
        let loginEntry = try #require(entries.first { $0.control && $0.label == "Open xdive at login" })
        #expect(!(loginEntry.hint ?? "").isEmpty)

        // Turning it on updates SMAppService + AppState's published state shared with Settings > General > Startup.
        #expect(state.setLaunchAtLogin(true))
        #expect(fakeService.calls == ["register"])
        #expect(state.loginItem.isOn == true)
        #expect(state.launchAtLoginEnabled == true)

        let entriesAfterOn = await spoken(.personalize, state)
        let loginEntryAfterOn = try #require(entriesAfterOn.first { $0.control && $0.label == "Open xdive at login" })
        #expect(!(loginEntryAfterOn.hint ?? "").isEmpty)

        // Approval status from System Settings propagates cleanly to both Onboarding & Settings.
        fakeService.state = .needsApproval
        state.refreshLaunchAtLogin()
        #expect(state.launchAtLoginEnabled == true)
        #expect(state.launchAtLoginNote?.contains("Login Items") == true)

        // Turning it off unregisters cleanly.
        #expect(state.setLaunchAtLogin(false))
        #expect(fakeService.calls == ["register", "unregister"])
        #expect(state.launchAtLoginEnabled == false)
    }

    @MainActor
    @Test func personalizeOptionalNicknameRendersAndSyncsWithProfileNicknameStore() async throws {
        let suite = "ai.xdive.onboarding-nickname-sync.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }

        let state = AppState(store: store)
        let entries = await spoken(.personalize, state)
        let nickEntry = try #require(entries.first { $0.control && $0.label == "Nickname (optional)" })
        #expect(!(nickEntry.hint ?? "").isEmpty)

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var last: [String: Any] = [:]
            func set(_ v: [String: Any]) { lock.withLock { last = v } }
            func get() -> [String: Any] { lock.withLock { last } }
        }
        let captured = Box()
        let ctrl = ProfileSetupController(appState: state, transport: { payload in
            let op = (payload["op"] as? String) ?? ""
            if op == "profile_create" {
                captured.set(payload)
                return ["ok": true, "id": "human:jibran-ob"]
            }
            if op == "profile_list" {
                return [
                    "ok": true,
                    "active_profile_id": "human:jibran-ob",
                    "profiles": [
                        ["id": "human:jibran-ob", "name": "Jibran Akhtar", "active": true],
                    ],
                ]
            }
            return ["ok": true]
        })

        // 1. Creating a new profile from Onboarding persists optional nickname cleanly.
        await OnboardingView.persistPersonalizeName(
            firstName: "Jibran",
            lastName: "Akhtar",
            nickname: "Jib",
            state: state,
            profileSetup: ctrl
        )
        #expect(captured.get()["nickname"] as? String == "Jib")
        #expect(ProfileNicknameStore.nickname(for: "human:jibran-ob", defaults: store) == "Jib")

        // 2. Updating nickname on an existing active profile stays in sync with Settings > Profiles.
        await OnboardingView.persistPersonalizeName(
            firstName: "Jibran",
            lastName: "Akhtar",
            nickname: "Jibby",
            state: state,
            profileSetup: ctrl
        )
        #expect(ProfileNicknameStore.nickname(for: "human:jibran-ob", defaults: store) == "Jibby")

        // 3. Clearing the optional nickname removes it cleanly.
        await OnboardingView.persistPersonalizeName(
            firstName: "Jibran",
            lastName: "Akhtar",
            nickname: "",
            state: state,
            profileSetup: ctrl
        )
        #expect(ProfileNicknameStore.nickname(for: "human:jibran-ob", defaults: store).isEmpty)
    }

    // MARK: - Pixel luminance helper for dark/light parity check

    private func meanLuminance(of image: CGImage) -> Double {
        let sampleW = 32
        let sampleH = 32
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: sampleW,
            height: sampleH,
            bitsPerComponent: 8,
            bytesPerRow: sampleW * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return 0
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))
        var total = 0.0
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let r = Double(pixels[i]) / 255.0
            let g = Double(pixels[i + 1]) / 255.0
            let b = Double(pixels[i + 2]) / 255.0
            total += 0.2126 * r + 0.7152 * g + 0.0722 * b
        }
        return total / Double(sampleW * sampleH)
    }
}
