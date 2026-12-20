import AppKit
import XdiveClient
import XdiveCore
import SwiftUI

/// First run: five steps (Welcome, Agent, Permissions, Voice, Personalize), then an optional
/// practice run. XdiveCore `OnboardingFlow` holds the order and the gates.
/// 720 x 700, hidden title bar. The agent, voice, and personalize pages live in
/// OnboardingAgentStep.swift, OnboardingVoiceStep.swift, and OnboardingPersonalizeStep.swift.
///
/// Gates kept from before: nothing is captured or sent before the disclosure
/// is accepted for everyone who would receive data (`AppState.connect()`
/// still refuses on its own), nothing passes the disclosure or permissions
/// gates improperly, and the only thing that can send (a dry run on your own
/// screen) needs the consent at that moment. A first run that is closed or
/// relaunched resumes on the page it left (`OnboardingFlow.resume`).
struct OnboardingView: View {
    @ObservedObject var state: AppState
    @StateObject var perms = PermissionsModel()
    @StateObject var mic = MicrophonePermission()
    @StateObject var speech: SpeechModels
    @StateObject var profileSetup: ProfileSetupController
    @ViewState var flow: OnboardingFlow
    @ViewState var keyDraft = KeychainDraft()
    @ViewState var keyCheck: KeyCheckPhase = .idle
    @ViewState var manualOpen: Bool?
    @ViewState var activePersonalizeSheet: ProfileSetupKind?
    @ViewState var personalizeFirstName: String = ""
    @ViewState var personalizeLastName: String = ""
    @ViewState var personalizeNameLoaded: Bool = false
    @ViewState var personalizeNameHydratedFromSystem: Bool = false
    @ViewState var personalizeNameSaveTask: Task<Void, Never>?
    @ViewState var apps: [String] = []
    @ViewState var detectedHarnesses: [HarnessStatus] = []
    @ViewState var selectedHarnessID: String?
    @ViewState var connectedAgentIDs: Set<String> = []
    @ViewState var connectingAgentIDs: Set<String> = []
    @ViewState var isConnectingAllAgents: Bool = false
    @ViewState var copiedConnectPrompt: Bool = false
    @ViewState var openedPermissionPane: String?
    @ViewState var permissionProgressNote: String?
    @ViewState var permissionPollTask: Task<Void, Never>?
    @ViewState var permissionAutoAdvanceTask: Task<Void, Never>?
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.colorScheme) var scheme
    @Environment(\.onboardingStatic) var isStatic
    @ScaledMetric(relativeTo: .largeTitle) var titleSize: CGFloat = 28
    @ScaledMetric(relativeTo: .title3) var subtitleSize: CGFloat = 15
    /// Screenshots only: Accessibility, Screen Recording, Microphone as shown.
    var previewGrants: [Bool]?
    /// Optional injected harnesses for deterministic static preview renders.
    var previewHarnesses: [HarnessStatus]?
    var finish: () -> Void

    static let size = CGSize(width: 720, height: 700)

    init(state: AppState, flow: OnboardingFlow = OnboardingFlow(),
         previewGrants: [Bool]? = nil, speechPreview: SpeechInstall? = nil, keyCheck: KeyCheckPhase = .idle,
         manualOpen: Bool? = nil, previewHarnesses: [HarnessStatus]? = nil,
         previewConnectingAgentIDs: Set<String> = [],
         profilePreview: ProfileSetupController? = nil, finish: @escaping () -> Void = {}) {
        self.state = state
        _flow = State(initialValue: flow)
        _speech = StateObject(wrappedValue: SpeechModels(preview: speechPreview))
        _profileSetup = StateObject(wrappedValue: profilePreview ?? ProfileSetupController(appState: state))
        _keyCheck = State(initialValue: keyCheck)
        _manualOpen = State(initialValue: manualOpen)
        _detectedHarnesses = State(initialValue: previewHarnesses ?? HarnessCatalog.detectInstalled())
        _connectingAgentIDs = State(initialValue: previewConnectingAgentIDs)
        let savedProfileName = profilePreview?.activeProfile?.name
        let savedParts = Self.resolvedSavedPersonalizeName(
            profileName: savedProfileName,
            savedStateName: state.activeProfileName
        )
        let resolvedParts = Self.resolvedInitialPersonalizeName(
            profileName: savedProfileName,
            savedStateName: state.activeProfileName
        )
        _personalizeFirstName = State(initialValue: resolvedParts.firstName)
        _personalizeLastName = State(initialValue: resolvedParts.lastName)
        _personalizeNameLoaded = State(initialValue: !resolvedParts.isEmpty)
        _personalizeNameHydratedFromSystem = State(initialValue: savedParts.isEmpty && !resolvedParts.isEmpty)
        self.previewGrants = previewGrants
        self.previewHarnesses = previewHarnesses
        self.finish = finish
    }

    var facts: OnboardingFlow.Facts {
        OnboardingFlow.Facts(consentCovered: state.disclosureAccepted, permissionsGranted: grantedCount == 3)
    }

    var body: some View {
        ZStack(alignment: .top) {
            OB.surface
                .ignoresSafeArea()
            prismaticEdgeRefraction
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            stepPage
                .id(flow.step)
                .transition(pageTransition)
        }
        .frame(minWidth: Self.size.width, maxWidth: .infinity, minHeight: Self.size.height, maxHeight: .infinity)
        .background(OB.surface.ignoresSafeArea())
        .onAppear {
            perms.poll()
            mic.refresh()
            apps = SettingsView.appChoices(state.privateApp)
            if !isStatic {
                remember(flow.step)
                syncPermissionFastPolling(for: flow.step)
            }
        }
        .onDisappear {
            perms.stopPolling()
            permissionPollTask?.cancel()
            permissionAutoAdvanceTask?.cancel()
            personalizeNameSaveTask?.cancel()
            state.testVoice?.stop()
        }
        .onChange(of: flow.step) { _, step in
            if !isStatic {
                remember(step)
                permissionAutoAdvanceTask?.cancel()
                permissionProgressNote = nil
                openedPermissionPane = nil
                syncPermissionFastPolling(for: step)
            }
        }
        .onChange(of: grants) { oldGrants, newGrants in
            handlePermissionGrantTransition(from: oldGrants, to: newGrants)
        }
        // Back from System Settings: pick up a switch turned on there.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            mic.refresh()
            perms.refresh()
        }
    }

    /// A first run resumes here after a relaunch (Run onboarding again starts over).
    func remember(_ step: OnboardingStep) {
        if !state.onboarded { state.onboardingResumeStep = step.key }
    }

    var pageTransition: AnyTransition {
        reduceMotion ? .opacity
            : .asymmetric(insertion: .move(edge: .trailing).combined(with: .opacity),
                          removal: .move(edge: .leading).combined(with: .opacity))
    }

    var pageAnimation: Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.5, dampingFraction: 0.88)
    }

    // MARK: - Moves

    func move(_ change: (inout OnboardingFlow) -> Bool) {
        var f = flow
        guard change(&f) else { return }
        if f.finished { complete(); return }
        withAnimation(pageAnimation) { flow = f }
    }

    func primary() {
        if flow.step == .share { state.acceptDisclosure() }
        move { $0.next(facts) }
    }

    func complete() {
        state.testVoice?.stop()
        state.onboarded = true
        state.onboardingResumeStep = nil
        finish()
    }

    var primaryTitle: String {
        switch flow.step {
        case .share: return "I understand"
        case .practice: return "Done"
        default: return "Continue"
        }
    }

    var primaryEnabled: Bool {
        switch flow.step {
        case .share: return !(state.captureMode == .app && state.sharedApp == nil)
        case .practice: return flow.canFinish(facts)
        default: return true
        }
    }

    var primaryHint: String {
        switch flow.step {
        case .share: return "Agrees to what is sent and to whom, then goes on. Nothing is sent before this."
        case .practice: return "Finishes setup. You can change all of this in Settings."
        case .permissions: return "Goes to Voice"
        default:
            var f = flow
            return f.next(facts) ? "Goes to \(f.step.name)" : "Goes to the next step"
        }
    }

    // MARK: - Layout

    /// The sky band with art; welcome, agent, voice, personalize, and ready pages carry none.
    var heroHeight: CGFloat {
        switch flow.step {
        case .welcome, .agent, .voice, .personalize, .practice: return 0
        case .share: return 160
        case .permissions: return 172
        }
    }

    /// Subtle optical Liquid Glass prism refraction along the top edge (matching PopoverView).
    private var prismaticEdgeRefraction: some View {
        ZStack(alignment: .topTrailing) {
            HStack(spacing: -36) {
                Ellipse()
                    .fill(P.prismWarm.opacity(0.68))
                    .frame(width: 190, height: 68)
                    .blur(radius: 38)
                Ellipse()
                    .fill(P.prismCoral.opacity(0.62))
                    .frame(width: 164, height: 64)
                    .blur(radius: 40)
                Ellipse()
                    .fill(P.prismViolet.opacity(0.60))
                    .frame(width: 164, height: 66)
                    .blur(radius: 40)
                Ellipse()
                    .fill(P.prismCobalt.opacity(0.66))
                    .frame(width: 190, height: 70)
                    .blur(radius: 40)
            }
            .offset(x: 32, y: -38)

            LinearGradient(
                colors: [
                    Color.clear,
                    P.prismWarm.opacity(0.45),
                    P.prismCoral.opacity(0.38),
                    P.prismViolet.opacity(0.38),
                    P.prismCobalt.opacity(0.45),
                    Color.clear,
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(height: 1)
            .padding(.horizontal, 40)
        }
        .frame(maxWidth: .infinity, alignment: .top)
    }

    var stepPage: some View {
        let isCompactHeader = flow.step == .voice || flow.step == .personalize
        return VStack(spacing: 0) {
            topBar.padding(.horizontal, 36).padding(.top, 24).padding(.bottom, 12)
            if flow.step == .welcome {
                welcomeStep
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else if flow.step == .practice {
                practiceStep
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                if heroHeight > 0 {
                    hero.frame(height: heroHeight).frame(maxWidth: .infinity).clipped().accessibilityHidden(true)
                }
                scrolling {
                    VStack(alignment: .leading, spacing: 0) {
                        header
                        stepBody.padding(.top, isCompactHeader ? 16 : (flow.step == .agent ? 20 : 18))
                    }
                    .padding(.horizontal, flow.step == .personalize ? 36 : 38)
                    .padding(.top, isCompactHeader ? 8 : 12)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Rectangle().fill(P.hairline).frame(height: 1).accessibilityHidden(true)
            footer
                .padding(.horizontal, 36)
                .padding(.vertical, 16)
                .background(OB.surface)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// A ScrollView in the app (large text never clips); plain in the PNG
    /// renderer, which cannot draw AppKit-backed views.
    @ViewBuilder func scrolling<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        if isStatic {
            content().frame(minHeight: 0, maxHeight: .infinity, alignment: .top).clipped()
        } else {
            ScrollView { content() }.frame(maxHeight: .infinity)
        }
    }

    /// "xdive" brand mark and the three Liquid Glass step segments.
    /// Current step elevates on frosted glass with a subtle red accent dot; finished steps show a check.
    var topBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                XdiveMark(size: 24)
                Text("xdive")
                    .font(.system(size: 16, weight: .semibold))
                    .tracking(-0.3)
                    .foregroundStyle(P.ink)
            }
            .accessibilityHidden(true)
            Spacer()
            HStack(spacing: 3) {
                ForEach(OnboardingTab.allCases, id: \.self) { tab in tabPill(tab) }
            }
            .padding(3)
            .glassControlFace(elevated: false, cornerRadius: Theme.Radius.field)
            .accessibilityElement(children: .ignore)
            .obLabel(progressLabel)
        }
    }

    func tabPill(_ tab: OnboardingTab) -> some View {
        let current = flow.step.tab == tab
        let done = flow.step.tab.map { tab.rawValue < $0.rawValue } ?? true
        return HStack(spacing: 6) {
            if done && !current {
                Image(systemName: "checkmark")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(P.landed)
            } else {
                Text("\(tab.number)")
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .foregroundStyle(current ? P.canopy : P.ink3)
            }
            Text(tab.name)
                .font(.system(size: 12, weight: current ? .semibold : .medium))
                .foregroundStyle(current ? P.ink : P.ink2)
        }
        .padding(.horizontal, 10)
        .frame(minHeight: 28)
        .background {
            if current {
                GlassSurfaceBackground(elevated: true, cornerRadius: Theme.Radius.segment)
            }
        }
    }

    var progressLabel: String {
        guard let tab = flow.step.tab else { return "All five steps done. Ready to start." }
        return "Step \(tab.number) of \(OnboardingFlow.tabCount): \(tab.name)"
            + (flow.step == .share ? ", what is sent" : "")
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(copy.title)
                .font(.system(size: titleSize, weight: .bold)).tracking(-0.55)
                .foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
                .obLabel(copy.title)
                .accessibilityAddTraits(.isHeader)
            if !copy.subtitle.isEmpty {
                Text(copy.subtitle)
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(OB.ink2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var footer: some View {
        HStack(spacing: 14) {
            if flow.canGoBack {
                Button { move { $0.back() } } label: {
                    Label("Back", systemImage: "chevron.left").labelStyle(.titleAndIcon)
                }
                .buttonStyle(OBTextButton())
                .keyboardShortcut(.cancelAction)
                .obControl("Back", hint: "Goes to the previous step. Esc also goes back.")
            }
            Spacer()
            if let note = footerNote {
                Text(note).font(.system(.callout, weight: .medium)).foregroundStyle(OB.ink2)
            }
            Button(primaryTitle) { primary() }
                .buttonStyle(OBPrimaryButton())
                .keyboardShortcut(.defaultAction)
                .disabled(!primaryEnabled)
                .obControl(primaryTitle, hint: primaryHint + ". Return also does this.")
        }
    }

    var footerNote: String? {
        switch flow.step {
        case .permissions: return "\(grantedCount) of 3 allowed"
        case .practice where !flow.canFinish(facts): return "Agree to what is sent first"
        default: return nil
        }
    }

    // MARK: - Copy

    struct Copy { let title, subtitle: String }

    var copy: Copy {
        switch flow.step {
        case .welcome: return Copy(title: "Meet xdive", subtitle: "")
        case .agent: return Copy(title: "Connect any AI", subtitle: "Connect local apps or paste an invite link.")
        case .share: return Copy(title: "What is sent, and to whom", subtitle: "Nothing leaves this computer until you agree.")
        case .permissions:
            return grantedCount == 3
                ? Copy(title: "All allowed", subtitle: "Ready to see, hear, act.")
                : Copy(title: "Let xdive see, hear and act", subtitle: "Allowed permissions fold away automatically.")
        case .voice: return Copy(title: "Talk to it", subtitle: "Private on this computer, or instant in the cloud.")
        case .personalize: return Copy(title: "Personalize xdive", subtitle: "")
        case .practice: return Copy(title: "You're ready.", subtitle: "Press Esc twice to stop anytime.")
        }
    }

    @ViewBuilder var stepBody: some View {
        switch flow.step {
        case .welcome: welcomeStep
        case .agent: agentStep
        case .share: shareStep
        case .permissions: permissionsStep
        case .voice: voiceStep
        case .personalize: personalizeStep
        case .practice: practiceStep
        }
    }

    // MARK: - 1. Welcome (Layered Spaces + Lightspeed)

    @ViewBuilder var welcomeStep: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 14)

            HStack(spacing: 10) {
                XdiveMark(size: 30)
                    .accessibilityHidden(true)
                Text("Meet xdive")
                    .font(.system(size: 28, weight: .bold))
                    .tracking(-0.65)
                    .foregroundStyle(OB.ink)
                    .obLabel("Meet xdive")
                    .accessibilityAddTraits(.isHeader)
            }

            LayeredSpacesArt()
                .frame(maxWidth: 596)
                .padding(.top, 18)
                .padding(.horizontal, 40)

            LightspeedProofView()
                .frame(maxWidth: 596)
                .padding(.top, 18)
                .padding(.horizontal, 44)

            Spacer(minLength: 24)
        }
    }

    // MARK: - 1b. What is sent

    @ViewBuilder var shareStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The disclosure itself, word for word (Disclosure.firstRun).
            Text(state.disclosureText)
                .font(.system(.title3, weight: .medium)).foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .obLabel(state.disclosureText)
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassControlFace(elevated: true, cornerRadius: Theme.Radius.card)
            Text(Disclosure.onDeviceSpeech)
                .font(.callout).foregroundStyle(OB.ink2)
                .fixedSize(horizontal: false, vertical: true)
            if let new = state.disclosureNewLine {
                Label(new, systemImage: "exclamationmark.circle.fill")
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
            }
            HStack(spacing: 12) {
                Text("Share").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
                OBSegments(label: "Share", options: [(CaptureMode.screen, "Whole screen"), (CaptureMode.app, "Private mode: one app")],
                           selection: $state.captureMode)
            }
            if state.captureMode == .app {
                privateAppRow
                Text(state.sendingText + ".").font(.callout).foregroundStyle(OB.ink2)
            } else {
                Text(Disclosure.privateModeHint + " Turn it on here or later in Settings > Privacy.")
                    .font(.callout).foregroundStyle(OB.ink2).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var privateAppRow: some View {
        HStack(spacing: 10) {
            Text("App to share").font(.system(.callout, weight: .semibold)).foregroundStyle(OB.ink2)
            Group {
                if isStatic {
                    OBFieldLook(text: state.privateApp.isEmpty ? "Pick an app" : state.privateApp, placeholder: state.privateApp.isEmpty,
                                menu: true).frame(width: 220)
                } else {
                    Picker("App to share", selection: $state.privateApp) {
                        Text("Pick an app").tag("")
                        ForEach(apps, id: \.self) { Text($0).tag($0) }
                    }
                    .labelsHidden().frame(width: 220)
                }
            }
            .obControl("App to share in Private mode", hint: "Only this app's windows are sent. The rest is blacked out.")
        }
    }

    // MARK: - 2. Permissions

    var axGranted: Bool { previewGrants?[0] ?? perms.accessibility }
    var screenGranted: Bool { previewGrants?[1] ?? perms.screen }
    var micGranted: Bool { previewGrants?[2] ?? (mic.status == .authorized) }
    var grants: [Bool] { [axGranted, screenGranted, micGranted] }
    var grantedCount: Int { grants.filter { $0 }.count }

    struct PermissionInfo {
        let icon, name, why, pane: String
    }

    static let permissionInfo = [
        PermissionInfo(icon: "hand.tap.fill", name: ControlPermission.name(),
                       why: "Click and type when asked.", pane: "Privacy_Accessibility"),
        PermissionInfo(icon: "rectangle.dashed.badge.record", name: "Screen Recording",
                       why: "See windows to point accurately.", pane: "Privacy_ScreenCapture"),
        PermissionInfo(icon: "mic.fill", name: "Microphone",
                       why: "Hear you while holding talk.", pane: "Privacy_Microphone"),
    ]

    @ViewBuilder var permissionsStep: some View {
        let focus = PermissionFocus.rows(grants)
        VStack(alignment: .leading, spacing: 10) {
            if let note = permissionProgressNote {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(P.landed)
                    Text(note)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                        .fill(P.landedSoft)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                        .strokeBorder(P.landed.opacity(0.45), lineWidth: 1)
                )
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            ForEach(0..<3, id: \.self) { i in
                if focus[i] == .done {
                    permissionDone(Self.permissionInfo[i])
                } else {
                    permissionRow(i, current: focus[i] == .current)
                }
            }
        }
        .animation(Theme.Motion.buddy, value: grants)
        if grantedCount < 3 {
            Text("Turn these on later in Settings > Privacy.")
                .font(.callout).foregroundStyle(OB.ink2).padding(.top, 10).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Fast 0.5 s permission check while on the Permissions step so flipping a macOS toggle
    /// side-by-side folds the card and advances the guided cursor immediately.
    func syncPermissionFastPolling(for step: OnboardingStep) {
        permissionPollTask?.cancel()
        guard step == .permissions, !isStatic, previewGrants == nil else { return }
        permissionPollTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard !Task.isCancelled else { break }
                perms.refresh()
                mic.refresh()
            }
        }
    }

    /// Reacts the instant any macOS permission flips ON: surfaces a calm step-advance note and
    /// automatically advances to Voice once all 3 permissions are granted.
    func handlePermissionGrantTransition(from oldGrants: [Bool], to newGrants: [Bool]) {
        guard flow.step == .permissions, !isStatic, previewGrants == nil else { return }
        let oldCount = oldGrants.filter { $0 }.count
        let newCount = newGrants.filter { $0 }.count
        guard newCount > oldCount else { return }

        if newCount == 3 {
            withAnimation(Theme.Motion.snappy) {
                permissionProgressNote = "All 3 allowed. Moving to Voice."
            }
            permissionAutoAdvanceTask?.cancel()
            permissionAutoAdvanceTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(850))
                guard !Task.isCancelled, flow.step == .permissions, grantedCount == 3 else { return }
                move { $0.next(facts) }
            }
        } else if let next = GuidedPermissionLayout.activeTarget(for: newGrants) {
            withAnimation(Theme.Motion.snappy) {
                permissionProgressNote = "Allowed. Next up: \(next.paneTitle)."
                openedPermissionPane = nil
            }
        }
    }

    /// An allowed permission, folded to one line.
    func permissionDone(_ p: PermissionInfo) -> some View {
        HStack(spacing: 12) {
            Image(systemName: p.icon).font(.system(size: 14, weight: .semibold)).foregroundStyle(P.landed)
                .frame(width: 28).accessibilityHidden(true)
            Text(p.name).font(.system(.body, weight: .semibold)).foregroundStyle(P.ink)
            Spacer()
            OBStatusTag(on: true, onText: "Allowed")
        }
        .padding(.horizontal, 14).padding(.vertical, 9)
        .obGlassCard(selected: false, cornerRadius: Theme.Radius.card)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)
                .strokeBorder(P.landed.opacity(0.45), lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .obLabel("\(p.name): allowed")
    }

    func permissionRow(_ i: Int, current: Bool) -> some View {
        let p = Self.permissionInfo[i]
        let isMic = i == 2
        let button = isMic && mic.status == .notDetermined ? "Allow" : "Open Settings"
        return HStack(spacing: 14) {
            Image(systemName: p.icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(P.ink)
                .frame(width: 38, height: 38)
                .glassControlFace(elevated: true, cornerRadius: Theme.Radius.button)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(p.name).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(P.ink)
                Text(p.why).font(.system(size: 12.5)).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                if isMic, let note = micNote { Text(note).font(.system(size: 12, weight: .semibold)).foregroundStyle(P.ink) }
                if i == 0, let note = ControlPermission.note() {
                    Text(note).font(.system(size: 12)).foregroundStyle(P.ink2).fixedSize(horizontal: false, vertical: true)
                }
                if current && openedPermissionPane == p.pane {
                    Text(isMic
                         ? "Click Allow. Advances automatically."
                         : "Turn xdive ON. Advances automatically.")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(OB.accentText)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            OBStatusTag(on: false, onText: "Allowed", offText: current ? "Next" : "Not yet")
                .accessibilityElement(children: .ignore)
                .obLabel("\(p.name): not allowed yet")
            Button(button) {
                openedPermissionPane = p.pane
                if isMic {
                    Task { await mic.resolve { PermissionsModel.open(p.pane) } }
                } else {
                    PermissionsModel.open(p.pane)
                }
            }
            .buttonStyle(current ? AnyButtonStyle(OBPrimaryButton()) : AnyButtonStyle(OBSecondaryButton()))
            .disabled(isMic && mic.requesting)
            .obControl(button == "Allow" ? "Allow \(p.name)" : "Open System Settings for \(p.name)",
                       hint: button == "Allow" ? "macOS asks you once" : "Opens Privacy & Security > \(p.name). Turn on xdive there.")
        }
        .padding(14)
        .obGlassCard(selected: current, cornerRadius: Theme.Radius.card)
    }

    var micNote: String? {
        switch mic.status {
        case .denied: return "Turn on xdive in Privacy & Security > Microphone."
        case .restricted: return "This computer restricts microphone access."
        default: return nil
        }
    }

    // MARK: - Ready (calm finish)

    private struct ReadyChipItem: Identifiable {
        let id: String
        let text: String
        let ready: Bool
    }

    private var readyConfirmationItems: [ReadyChipItem] {
        let connectedCount = connectableApps.filter { isAppConnected($0) }.count
        let aiText = connectedCount > 0
            ? "\(connectedCount) AI \(connectedCount == 1 ? "app" : "apps") ready"
            : "Invite link ready"
        let permsText = grantedCount == 3
            ? "Permissions allowed"
            : "\(grantedCount) of 3 permissions"
        let voiceReady = state.voiceOn || !state.speechModel.isEmpty
        let voiceText = voiceReady ? "Voice ready" : "Voice optional"
        return [
            ReadyChipItem(id: "ai", text: aiText, ready: true),
            ReadyChipItem(id: "perms", text: permsText, ready: grantedCount == 3),
            ReadyChipItem(id: "voice", text: voiceText, ready: voiceReady),
        ]
    }

    @ViewBuilder var practiceStep: some View {
        let chips = readyConfirmationItems
        VStack(spacing: 0) {
            Spacer(minLength: 42)
            VStack(spacing: 20) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 52, weight: .regular))
                    .foregroundStyle(P.landed)
                    .accessibilityHidden(true)

                Text("You're ready.")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.7)
                    .foregroundStyle(OB.ink)
                    .obLabel("You're ready.")
                    .accessibilityAddTraits(.isHeader)

                HStack(spacing: 8) {
                    ForEach(chips) { chip in
                        HStack(spacing: 5) {
                            Image(systemName: chip.ready ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(chip.ready ? P.landed : P.ink3)
                            Text(chip.text)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(chip.ready ? P.ink : P.ink2)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .fill(chip.ready ? P.landedSoft : P.glassWell)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous)
                                .strokeBorder(chip.ready ? P.landed.opacity(0.42) : P.glassBorder, lineWidth: 0.75)
                        )
                    }
                }
                .accessibilityElement(children: .ignore)
                .obLabel(chips.map(\.text).joined(separator: ", "))

                HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                    HStack(spacing: 4) {
                        ScreenLookBadgePill(text: "esc", tone: P.ink2)
                        ScreenLookBadgePill(text: "esc", tone: P.ink2)
                    }
                    .accessibilityHidden(true)
                    Text("Press Esc twice to stop anytime.")
                        .font(.system(size: subtitleSize))
                        .foregroundStyle(OB.ink2)
                }
                .accessibilityElement(children: .ignore)
                .obLabel("Press Escape twice to stop anytime.")
            }
            .padding(.horizontal, 48)
            Spacer(minLength: 68)
        }
    }

    // MARK: - Hero art

    @ViewBuilder var hero: some View {
        ZStack {
            OB.sky(scheme)
            switch flow.step {
            case .welcome, .agent, .voice, .personalize, .practice: EmptyView()
            case .share: ShareArt(recipients: state.shownRecipients, privateApp: state.captureMode == .app ? (state.sharedApp ?? "One app") : nil)
            case .permissions: PermissionsArt(granted: grants)
            }
        }
    }
}

/// A button style chosen at run time (the current permission is the primary one).
struct AnyButtonStyle: ButtonStyle {
    private let make: (Configuration) -> AnyView
    init<S: ButtonStyle>(_ style: S) { make = { AnyView(style.makeBody(configuration: $0)) } }
    func makeBody(configuration: Configuration) -> some View { make(configuration) }
}

// MARK: - Environment

private struct OnboardingStaticKey: EnvironmentKey { static let defaultValue = false }

extension EnvironmentValues {
    /// True while rendering onboarding to PNG: AppKit-backed controls are
    /// drawn as lookalikes, which ImageRenderer can draw.
    var onboardingStatic: Bool {
        get { self[OnboardingStaticKey.self] }
        set { self[OnboardingStaticKey.self] = newValue }
    }
}

/// A text field or menu drawn in SwiftUI (PNG renderer only).
struct OBFieldLook: View {
    let text: String
    var placeholder = false
    var mono = false
    var menu = false
    var body: some View {
        HStack {
            Text(text).font(mono ? .system(.body, design: .monospaced) : .body)
                .foregroundStyle(placeholder ? OB.ink2 : OB.ink).lineLimit(1)
            Spacer(minLength: 4)
            if menu { Image(systemName: "chevron.up.chevron.down").font(.system(size: 10, weight: .semibold)).foregroundStyle(OB.ink2) }
        }
        .padding(.horizontal, 8).frame(height: 26)
        .background(RoundedRectangle(cornerRadius: 6).fill(OB.surface))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(OB.line, lineWidth: 1))
    }
}
