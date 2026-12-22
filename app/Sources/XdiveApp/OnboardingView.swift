import AppKit
import XdiveClient
import XdiveCore
import SwiftUI

/// Exact concentric Screen Look corner geometry for the 1-screen `<12s` Express Onboarding surface.
/// Every nested container obeys `R_outer - inset == R_inner` with equal corner inset (`px == py`).
enum ExpressOnboardingMetrics {
    static let cardRadius: CGFloat = Theme.Radius.card // 12pt
    static let cardInset: CGFloat = 4
    static let rowRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: cardInset) // 8pt
    static let badgeInset: CGFloat = 6
    static let badgeRadius: CGFloat = Theme.Radius.concentricInner(outer: cardRadius, inset: badgeInset) // 6pt
    static let buttonRadius: CGFloat = Theme.Radius.button // 8pt
}

/// Optional granular customization tabs inside the Express Onboarding `"Customize"` drawer.
enum ExpressCustomizeSection: String, CaseIterable, Hashable {
    case permissions
    case voice
    case personalize

    var title: String {
        switch self {
        case .permissions: return "Permissions"
        case .voice: return "Voice"
        case .personalize: return "Personalize"
        }
    }
}

/// First run: full multi-step `OnboardingFlow` wizard by default
/// (Welcome → Agent → Share → Permissions → Voice → Personalize → Practice),
/// with an optional 1-click `"Quick Express Setup"` choice available at any time.
struct OnboardingView: View {
    static let defaultPresentationMode: OnboardingPresentationMode = .customizeWizard

    @ObservedObject var state: AppState
    @StateObject var perms = PermissionsModel()
    @StateObject var mic = MicrophonePermission()
    @StateObject var speech: SpeechModels
    @StateObject var profileSetup: ProfileSetupController
    @ViewState var presentationMode: OnboardingPresentationMode
    @ViewState var expressSnapshot: ExpressOnboardingSnapshot
    @ViewState var expressCustomizeOpen: Bool
    @ViewState var expressCustomizeSection: ExpressCustomizeSection = .permissions
    @ViewState var expressApplying: Bool = false
    @ViewState var expressCopiedPrompt: Bool = false
    @ViewState var expressApplyNote: String? = nil
    @ViewState var expressApplyFailed: Bool = false
    @ViewState var flow: OnboardingFlow
    @ViewState var keyDraft = KeychainDraft()
    @ViewState var keyCheck: KeyCheckPhase = .idle
    @ViewState var manualOpen: Bool?
    @ViewState var activePersonalizeSheet: ProfileSetupKind?
    @ViewState var personalizeFirstName: String = ""
    @ViewState var personalizeLastName: String = ""
    @ViewState var personalizeNickname: String = ""
    @ViewState var personalizeNameLoaded: Bool = false
    @ViewState var personalizeNicknameLoaded: Bool = false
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
    /// Optional injected express snapshot for deterministic static previews & unit tests.
    var previewExpressSnapshot: ExpressOnboardingSnapshot?
    var finish: () -> Void

    static let size = CGSize(width: 720, height: 700)

    init(state: AppState, flow: OnboardingFlow? = nil,
         presentationMode: OnboardingPresentationMode? = nil,
         previewExpressSnapshot: ExpressOnboardingSnapshot? = nil,
         initialCustomizeOpen: Bool = false,
         previewGrants: [Bool]? = nil, speechPreview: SpeechInstall? = nil, keyCheck: KeyCheckPhase = .idle,
         manualOpen: Bool? = nil, previewHarnesses: [HarnessStatus]? = nil,
         previewConnectingAgentIDs: Set<String> = [],
         profilePreview: ProfileSetupController? = nil, finish: @escaping () -> Void = {}) {
        self.state = state
        let resolvedMode: OnboardingPresentationMode = presentationMode ?? Self.defaultPresentationMode
        _presentationMode = State(initialValue: resolvedMode)
        _flow = State(initialValue: flow ?? OnboardingFlow())
        let initialExpress = previewExpressSnapshot ?? (resolvedMode == .express ? ExpressOnboardingEngine.discover() : ExpressOnboardingSnapshot())
        _expressSnapshot = State(initialValue: initialExpress)
        _expressCustomizeOpen = State(initialValue: initialCustomizeOpen)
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
        let savedNickname = profilePreview?.activeProfile.map {
            ProfileNicknameStore.nickname(for: $0.id, defaults: state.defaults)
        } ?? ""
        _personalizeNickname = State(initialValue: savedNickname)
        _personalizeNameLoaded = State(initialValue: !resolvedParts.isEmpty)
        _personalizeNicknameLoaded = State(initialValue: !savedNickname.isEmpty)
        _personalizeNameHydratedFromSystem = State(initialValue: savedParts.isEmpty && !resolvedParts.isEmpty)
        self.previewGrants = previewGrants
        self.previewHarnesses = previewHarnesses
        self.previewExpressSnapshot = previewExpressSnapshot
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
            if presentationMode == .express {
                expressSetupPage
            } else {
                stepPage
                    .id(flow.step)
                    .transition(pageTransition)
            }
        }
        .frame(minWidth: Self.size.width, maxWidth: .infinity, minHeight: Self.size.height, maxHeight: .infinity)
        .background(OB.surface.ignoresSafeArea())
        .onAppear {
            perms.poll()
            mic.refresh()
            state.refreshLaunchAtLogin()
            apps = SettingsView.appChoices(state.privateApp)
            if !isStatic {
                if presentationMode == .express && previewExpressSnapshot == nil {
                    expressSnapshot = ExpressOnboardingEngine.discover()
                }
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
            state.refreshLaunchAtLogin()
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
        let pillRadius = Theme.Radius.concentricInner(outer: Theme.Radius.field, inset: 3)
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
                GlassSurfaceBackground(elevated: true, cornerRadius: pillRadius)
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
            } else if flow.step == .welcome {
                Button {
                    if previewExpressSnapshot == nil {
                        expressSnapshot = ExpressOnboardingEngine.discover()
                    }
                    withAnimation(Theme.Motion.snappy) {
                        presentationMode = .express
                    }
                } label: {
                    Label("Quick Express Setup", systemImage: "bolt.fill")
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(OBTextButton())
                .obControl(
                    "Quick Express Setup",
                    hint: "Switches to the optional one-screen setup flow."
                )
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
        let cardInset: CGFloat = 10
        let iconRadius = Theme.Radius.chip
        let cardRadius = Theme.Radius.concentricOuter(inner: iconRadius, inset: cardInset)
        return HStack(spacing: 14) {
            Image(systemName: p.icon).font(.system(size: 16, weight: .semibold)).foregroundStyle(P.ink)
                .frame(width: 38, height: 38)
                .glassControlFace(elevated: true, cornerRadius: iconRadius)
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
        .padding(cardInset)
        .obGlassCard(selected: current, cornerRadius: cardRadius)
    }

    var micNote: String? {
        switch mic.status {
        case .denied: return "Turn on xdive in Privacy & Security > Microphone."
        case .restricted: return "This computer restricts microphone access."
        default: return nil
        }
    }

    // MARK: - Ready (calm finish)

    struct ReadyChipItem: Identifiable, Equatable {
        let id: String
        let text: String
        let ready: Bool
    }

    static func aiReadyChip(connectedCount: Int) -> ReadyChipItem {
        let aiReady = connectedCount > 0
        let aiText = aiReady
            ? "\(connectedCount) AI \(connectedCount == 1 ? "app" : "apps") ready"
            : "No AI app connected"
        return ReadyChipItem(id: "ai", text: aiText, ready: aiReady)
    }

    private var readyConfirmationItems: [ReadyChipItem] {
        let connectedCount = connectableApps.filter { isAppConnected($0) }.count
        let permsText = grantedCount == 3
            ? "Permissions allowed"
            : "\(grantedCount) of 3 permissions"
        let voiceReady = state.voiceOn || !state.speechModel.isEmpty
        let voiceText = voiceReady ? "Voice ready" : "Voice optional"
        return [
            Self.aiReadyChip(connectedCount: connectedCount),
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

    // MARK: - 1-Screen <12s / 0-Click Screen Look Express Setup

    private var expressSetupPage: some View {
        VStack(spacing: 0) {
            expressTopBar
                .padding(.horizontal, 36)
                .padding(.top, 24)
                .padding(.bottom, 12)

            scrolling {
                VStack(alignment: .leading, spacing: 14) {
                    if expressSnapshot.isZeroClickHandoffReady {
                        expressZeroClickHandoffBanner
                    } else {
                        expressHeader
                    }

                    expressContextPointersCard
                    expressHarnessesCard
                    onboardingStartupRow
                    expressInlineDisclosureBox

                    if expressCustomizeOpen {
                        expressCustomizeDrawer
                            .transition(.opacity.combined(with: .move(edge: .top)))
                    }
                }
                .padding(.horizontal, 36)
                .padding(.top, 6)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Rectangle().fill(P.hairline).frame(height: 1).accessibilityHidden(true)

            expressFooter
                .padding(.horizontal, 36)
                .padding(.vertical, 16)
                .background(OB.surface)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(Theme.Motion.snappy, value: expressCustomizeOpen)
    }

    private var expressTopBar: some View {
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

            HStack(spacing: 6) {
                Circle()
                    .fill(expressSnapshot.isZeroClickHandoffReady ? P.landed : P.canopy)
                    .frame(width: 6, height: 6)
                    .accessibilityHidden(true)
                Text(expressSnapshot.isZeroClickHandoffReady
                     ? "Already locked in"
                     : "Ready in \(max(1, expressSnapshot.discoveryMs)) ms")
                    .font(.system(size: 11.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(
                BorderlessTonalGlassWell(cornerRadius: ExpressOnboardingMetrics.badgeRadius, lifted: true)
            )
            .accessibilityElement(children: .ignore)
            .obLabel(expressSnapshot.isZeroClickHandoffReady ? "Already locked in by your AI" : "Express setup ready")

            Button {
                withAnimation(Theme.Motion.snappy) {
                    presentationMode = .customizeWizard
                }
            } label: {
                Text("Full wizard")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(P.ink2)
                    .padding(.horizontal, 10)
                    .frame(height: 28)
            }
            .buttonStyle(.plain)
            .obControl(
                "Full wizard",
                hint: "Returns to the step-by-step setup wizard."
            )

            Button {
                withAnimation(Theme.Motion.snappy) {
                    expressCustomizeOpen.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11, weight: .semibold))
                    Text(expressCustomizeOpen ? "Hide customize" : "Customize")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(P.ink)
                .padding(.horizontal, 11)
                .frame(height: 28)
                .background(
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: ExpressOnboardingMetrics.buttonRadius)
                )
                .contentShape(RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.buttonRadius, style: .continuous))
            }
            .buttonStyle(TactilePressStyle())
            .obControl(
                expressCustomizeOpen ? "Hide customize" : "Customize",
                hint: "Opens optional permissions, voice, and avatar settings."
            )
        }
    }

    private var expressZeroClickHandoffBanner: some View {
        let connectedCount = expressSnapshot.receipt?.connectedHarnessIDs.count ?? expressSnapshot.harnesses.filter(\.alreadyConnected).count
        let pointerCount = expressSnapshot.contextPointers.count
        let summaryParts: [String] = [
            connectedCount > 0 ? "\(connectedCount) \(connectedCount == 1 ? "AI app" : "AI apps") wired" : nil,
            pointerCount > 0 ? "\(pointerCount) read-only \(pointerCount == 1 ? "pointer" : "pointers") mounted" : nil,
        ].compactMap { $0 }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.rowRadius, style: .continuous)
                        .fill(P.landedSoft)
                        .frame(width: 36, height: 36)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(P.landed)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 3) {
                    Text(ExpressOnboardingSnapshot.readyHandoffTitle)
                        .font(.system(size: 16, weight: .bold))
                        .tracking(-0.3)
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .obLabel(ExpressOnboardingSnapshot.readyHandoffTitle)
                        .accessibilityAddTraits(.isHeader)

                    if !summaryParts.isEmpty {
                        Text(summaryParts.joined(separator: " · "))
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(P.ink2)
                    }
                }
                Spacer(minLength: 8)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: true, cornerRadius: ExpressOnboardingMetrics.cardRadius)
    }

    private var expressHeader: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Lock in your stack")
                .font(.system(size: titleSize, weight: .bold))
                .tracking(-0.55)
                .foregroundStyle(OB.ink)
                .obLabel("Lock in your stack")
                .accessibilityAddTraits(.isHeader)
            Text("Existing rules and skills stay untouched by read-only pointer. Pick which AI apps to connect.")
                .font(.system(size: subtitleSize))
                .foregroundStyle(OB.ink2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var expressContextPointersCard: some View {
        let pointers = expressSnapshot.contextPointers
        let cardInset = ExpressOnboardingMetrics.cardInset
        let rowRadius = ExpressOnboardingMetrics.rowRadius

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("System context")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                Text("Read-only by pointer · zero copy drift")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            if pointers.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(P.ink3)
                        .accessibilityHidden(true)
                    Text("No local AGENTS.md, CLAUDE.md, or skills detected yet — add pointers anytime in Settings.")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(P.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            } else {
                VStack(spacing: 4) {
                    ForEach(pointers.prefix(6)) { pointer in
                        HStack(spacing: 9) {
                            Image(systemName: pointer.isSkillsDirectory ? "folder.fill" : "doc.text.fill")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(P.ink2)
                                .frame(width: 22, height: 22)
                                .background(
                                    BorderlessTonalGlassWell(cornerRadius: ExpressOnboardingMetrics.badgeRadius, lifted: true)
                                )
                                .accessibilityHidden(true)

                            Text(pointer.displayName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer(minLength: 6)

                            if let count = pointer.itemCount, pointer.isSkillsDirectory {
                                Text("\(count) \(count == 1 ? "skill" : "skills")")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(P.ink3)
                            }

                            Text("Pointer")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(P.landed)
                                .padding(.horizontal, 7)
                                .frame(height: 20)
                                .background(
                                    RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.badgeRadius, style: .continuous)
                                        .fill(P.landedSoft)
                                )
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            BorderlessTonalGlassWell(cornerRadius: rowRadius, lifted: true)
                        )
                        .accessibilityElement(children: .ignore)
                        .obLabel("\(pointer.displayName): read-only pointer")
                    }
                    if pointers.count > 6 {
                        Text("+\(pointers.count - 6) more pointers detected")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(P.ink3)
                            .padding(.horizontal, 10)
                            .padding(.top, 2)
                    }
                }
                .padding(cardInset)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: false, cornerRadius: ExpressOnboardingMetrics.cardRadius)
    }

    private var expressHarnessesCard: some View {
        let harnesses = expressSnapshot.harnesses
        let cardInset = ExpressOnboardingMetrics.cardInset
        let rowRadius = ExpressOnboardingMetrics.rowRadius

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Detected AI apps")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer(minLength: 4)
                Text("\(expressSnapshot.selectedHarnessIDs.count) of \(harnesses.count) selected")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink2)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            if harnesses.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(P.ink3)
                        .accessibilityHidden(true)
                    Text("No local AI apps detected yet. Copy the setup prompt below to connect any AI.")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(P.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 6)
            } else {
                VStack(spacing: 4) {
                    ForEach(harnesses) { harness in
                        let isSelected = expressSnapshot.selectedHarnessIDs.contains(harness.id)
                        Button {
                            expressSnapshot.toggleHarness(harness.id)
                        } label: {
                            HStack(spacing: 10) {
                                ProviderLogoView(provider: harness.providerKey, size: 18)
                                    .accessibilityHidden(true)

                                Text(harness.name)
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(P.ink)
                                    .lineLimit(1)

                                if harness.alreadyConnected {
                                    Text("Connected")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(P.landed)
                                        .padding(.horizontal, 7)
                                        .frame(height: 20)
                                        .background(
                                            RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.badgeRadius, style: .continuous)
                                                .fill(P.landedSoft)
                                        )
                                }

                                Spacer(minLength: 6)

                                CanopySwitchTrack(isOn: isSelected)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                BorderlessTonalGlassWell(cornerRadius: rowRadius, lifted: isSelected)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: rowRadius, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityElement(children: .ignore)
                        .obControl(
                            "Connect \(harness.name)",
                            hint: "Toggles native xdive connection for \(harness.name) independently.",
                            value: isSelected ? "On" : "Off"
                        )
                    }
                }
                .padding(.horizontal, cardInset)
            }

            Rectangle()
                .fill(P.hairline)
                .frame(height: 0.5)
                .padding(.horizontal, 10)

            OBSwitch(
                title: ExpressOnboardingSnapshot.unifyRulesLabel,
                detail: ExpressOnboardingSnapshot.unifyRollbackNote,
                isOn: $expressSnapshot.unifyHarnesses,
                hint: "Optional. Off by default so every AI app keeps its own rules untouched."
            )
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: false, cornerRadius: ExpressOnboardingMetrics.cardRadius)
    }

    private var expressInlineDisclosureBox: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(state.disclosureText)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(P.ink)
                .fixedSize(horizontal: false, vertical: true)
                .obLabel(state.disclosureText)
            if !expressSnapshot.disclosureSummary.isEmpty {
                Text(expressSnapshot.disclosureSummary)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            BorderlessTonalGlassWell(cornerRadius: ExpressOnboardingMetrics.cardRadius, lifted: false)
        )
    }

    private var expressCustomizeDrawer: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("Customize")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                Spacer()
                OBSegments(
                    label: "Customize section",
                    options: ExpressCustomizeSection.allCases.map { ($0, $0.title) },
                    selection: $expressCustomizeSection
                )
            }

            switch expressCustomizeSection {
            case .permissions:
                permissionsStep
            case .voice:
                voiceStep
            case .personalize:
                personalizeStep
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassControlFace(elevated: true, cornerRadius: ExpressOnboardingMetrics.cardRadius)
    }

    private var expressFooter: some View {
        let primaryLabel = expressSnapshot.isZeroClickHandoffReady
            ? "Open xdive"
            : ExpressOnboardingSnapshot.primaryConnectCTA
        let promptAvailable = !expressSnapshot.aiSetupPrompt.isEmpty

        return HStack(spacing: 12) {
            Button {
                copyCanonicalSetupPrompt()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: expressCopiedPrompt ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11.5, weight: .semibold))
                    Text(expressCopiedPrompt ? "Copied prompt" : ExpressOnboardingSnapshot.copyPromptCTA)
                        .font(.system(size: 12.5, weight: .semibold))
                }
                .foregroundStyle(expressCopiedPrompt ? P.landed : P.ink)
                .padding(.horizontal, 14)
                .frame(height: 36)
                .background(
                    TactileButtonFace(primary: false, pressed: false, cornerRadius: ExpressOnboardingMetrics.buttonRadius)
                )
                .contentShape(RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.buttonRadius, style: .continuous))
            }
            .buttonStyle(TactilePressStyle())
            .disabled(!promptAvailable)
            .obControl(
                ExpressOnboardingSnapshot.copyPromptCTA,
                hint: "Copies the canonical setup prompt from bootstrap-manifest.json so your AI can set up xdive."
            )

            Spacer(minLength: 8)

            if let note = expressApplyNote {
                Text(note)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(expressApplyFailed ? P.cutaway : P.ink2)
                    .lineLimit(1)
            }

            Button {
                applyExpressSetupAndFinish()
            } label: {
                HStack(spacing: 7) {
                    if expressApplying {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                    }
                    Text(expressApplying ? "Connecting…" : primaryLabel)
                        .font(.system(size: 13.5, weight: .semibold))
                }
                .foregroundStyle(OB.actionText)
                .padding(.horizontal, 18)
                .frame(height: 36)
                .background(
                    TactileButtonFace(primary: true, pressed: false, cornerRadius: ExpressOnboardingMetrics.buttonRadius)
                )
                .contentShape(RoundedRectangle(cornerRadius: ExpressOnboardingMetrics.buttonRadius, style: .continuous))
            }
            .buttonStyle(TactilePressStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(expressApplying)
            .obControl(
                primaryLabel,
                hint: expressSnapshot.isZeroClickHandoffReady
                    ? "Enters xdive immediately using your verified setup."
                    : "Accepts disclosure, connects selected AI apps non-destructively, and locks in your read-only stack pointers."
            )
        }
    }

    private func copyCanonicalSetupPrompt() {
        let prompt = expressSnapshot.aiSetupPrompt.isEmpty
            ? (BootstrapManifestLoader.canonicalSetupPrompt() ?? "")
            : expressSnapshot.aiSetupPrompt
        guard !prompt.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        withAnimation(Theme.Motion.snappy) {
            expressCopiedPrompt = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            withAnimation(Theme.Motion.snappy) {
                expressCopiedPrompt = false
            }
        }
    }

    static func shouldCompleteExpressApply(
        outcome: ExpressOnboardingEngine.ApplyOutcome,
        unifyError: String? = nil,
        permissionsGranted: Bool
    ) -> Bool {
        outcome.ok && unifyError == nil && permissionsGranted
    }

    static func expressApplyStatusNote(
        outcome: ExpressOnboardingEngine.ApplyOutcome,
        unifyError: String? = nil,
        permissionsGranted: Bool
    ) -> (note: String?, failed: Bool) {
        if !outcome.ok {
            return (outcome.note ?? "Could not connect selected AI apps. Try again or use Full wizard.", true)
        }
        if let unifyError, !unifyError.isEmpty {
            return (unifyError, true)
        }
        if !permissionsGranted {
            return ("Allow required permissions to finish.", false)
        }
        return (outcome.note, false)
    }

    private func applyExpressSetupAndFinish() {
        let requiredPermissionsGranted = grantedCount == 3
        if expressSnapshot.isZeroClickHandoffReady {
            if requiredPermissionsGranted {
                state.acceptDisclosure()
                complete()
            } else {
                withAnimation(Theme.Motion.snappy) {
                    expressCustomizeOpen = true
                    expressCustomizeSection = .permissions
                    expressApplyNote = "Allow required permissions to finish."
                    expressApplyFailed = false
                }
            }
            return
        }
        let snapshot = expressSnapshot
        expressApplying = true
        expressApplyNote = nil
        expressApplyFailed = false
        Task.detached(priority: .userInitiated) {
            let outcome = ExpressOnboardingEngine.apply(snapshot: snapshot)
            var unifyError: String?
            if outcome.ok && snapshot.unifyHarnesses {
                // Opt-in only: invoke daemon transactional unification (keeps pre-state backup for rollback).
                let socketPath = await MainActor.run { state.controlSocketPath }
                let send = await MainActor.run { state.controlSocketSend }
                do {
                    let reply = try await send(socketPath, ["op": "context_unify_apply", "harnesses": snapshot.sortedSelectedHarnesses], 6.0)
                    if (reply["ok"] as? Bool) == false {
                        unifyError = (reply["error"] as? String) ?? "Could not unify harness rules."
                    }
                } catch {
                    unifyError = error.localizedDescription
                }
            }
            let resolvedUnifyError = unifyError
            await MainActor.run {
                expressApplying = false
                let permsNow = grantedCount == 3
                let status = Self.expressApplyStatusNote(
                    outcome: outcome,
                    unifyError: resolvedUnifyError,
                    permissionsGranted: permsNow
                )
                expressApplyNote = status.note
                expressApplyFailed = status.failed
                if Self.shouldCompleteExpressApply(
                    outcome: outcome,
                    unifyError: resolvedUnifyError,
                    permissionsGranted: permsNow
                ) {
                    state.acceptDisclosure()
                    complete()
                } else if outcome.ok && resolvedUnifyError == nil && !permsNow {
                    withAnimation(Theme.Motion.snappy) {
                        expressCustomizeOpen = true
                        expressCustomizeSection = .permissions
                    }
                }
            }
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
