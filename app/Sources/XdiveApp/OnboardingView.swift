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
    @ViewState var personalizeNameSaveTask: Task<Void, Never>?
    @ViewState var apps: [String] = []
    @ViewState var guide: GuidePhase
    @ViewState var guideTask: Task<Void, Never>?
    @ViewState var launchAtLogin = false
    @ViewState var launchNote: String?
    @ViewState var detectedHarnesses: [HarnessStatus] = []
    @ViewState var selectedHarnessID: String?
    @ViewState var connectedAgentIDs: Set<String> = []
    @ViewState var copiedConnectPrompt: Bool = false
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
    /// The practice stage's height (PracticeStage coordinates).
    static let practiceHeight: CGFloat = 168

    init(state: AppState, flow: OnboardingFlow = OnboardingFlow(), guide: GuidePhase = .idle,
         previewGrants: [Bool]? = nil, speechPreview: SpeechInstall? = nil, keyCheck: KeyCheckPhase = .idle,
         manualOpen: Bool? = nil, previewHarnesses: [HarnessStatus]? = nil,
         profilePreview: ProfileSetupController? = nil, finish: @escaping () -> Void = {}) {
        self.state = state
        _flow = State(initialValue: flow)
        _guide = State(initialValue: guide)
        _speech = StateObject(wrappedValue: SpeechModels(preview: speechPreview))
        _profileSetup = StateObject(wrappedValue: profilePreview ?? ProfileSetupController(appState: state))
        _keyCheck = State(initialValue: keyCheck)
        _manualOpen = State(initialValue: manualOpen)
        _detectedHarnesses = State(initialValue: previewHarnesses ?? HarnessCatalog.detectInstalled())
        let initialNameSource = profilePreview?.activeProfile?.name
            ?? (state.activeProfileName.isEmpty ? nil : state.activeProfileName)
        let initialNameParts = PersonalizeNameParts.parse(from: initialNameSource)
        _personalizeFirstName = State(initialValue: initialNameParts.firstName)
        _personalizeLastName = State(initialValue: initialNameParts.lastName)
        _personalizeNameLoaded = State(initialValue: !initialNameParts.isEmpty)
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
            // The login-item query is a macOS call that can block; a static render (--render-onboarding) skips it.
            if !isStatic {
                launchAtLogin = state.loginItem.isOn
                launchNote = state.loginItem.note
                remember(flow.step)
            }
        }
        .onDisappear {
            perms.stopPolling()
            guideTask?.cancel()
            personalizeNameSaveTask?.cancel()
            state.testVoice?.stop()
        }
        .onChange(of: flow.step) { _, step in if !isStatic { remember(step) } }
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
        guideTask?.cancel()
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
        case .permissions: return 132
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
        case .agent: return Copy(title: "Connect any AI", subtitle: "Bring as many AIs as you want. Paste one link into any chat you already use.")
        case .share: return Copy(title: "What is sent, and to whom", subtitle: "Nothing leaves your Mac until you agree.")
        case .permissions:
            return grantedCount == 3
                ? Copy(title: "All allowed", subtitle: "xdive can see, hear and act. Nothing more to do here.")
                : Copy(title: "Let xdive see, hear and act", subtitle: "Allowed ones fold away. Each button opens the right page in System Settings.")
        case .voice: return Copy(title: "Talk to it", subtitle: "Private on this Mac, or instant in the cloud.")
        case .personalize: return Copy(title: "Personalize xdive", subtitle: "")
        case .practice: return Copy(title: "You're ready.", subtitle: "Press Esc twice anytime to stop. xdive always asks before sending, deleting, or paying.")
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

    // MARK: - 1. Welcome (Lightspeed)

    @ViewBuilder var welcomeStep: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 32)
            VStack(spacing: 18) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [P.prismWarm.opacity(0.32), P.prismCoral.opacity(0.18), Color.clear],
                                center: .center,
                                startRadius: 6,
                                endRadius: 56
                            )
                        )
                        .frame(width: 112, height: 112)
                        .blur(radius: 12)
                        .accessibilityHidden(true)
                    XdiveMark(size: 56)
                }

                Text("Meet xdive")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.7)
                    .foregroundStyle(OB.ink)
                    .obLabel("Meet xdive")
                    .accessibilityAddTraits(.isHeader)
            }

            LightspeedProofView()
                .frame(maxWidth: 540)
                .padding(.top, 44)
                .padding(.horizontal, 48)

            Spacer(minLength: 56)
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
                       why: "Press buttons and type for you. Stops the moment you touch the mouse.", pane: "Privacy_Accessibility"),
        PermissionInfo(icon: "rectangle.dashed.badge.record", name: "Screen Recording",
                       why: "See your screen, so it knows where to click.", pane: "Privacy_ScreenCapture"),
        PermissionInfo(icon: "mic.fill", name: "Microphone",
                       why: "Hear you while you hold the talk keys.", pane: "Privacy_Microphone"),
    ]

    @ViewBuilder var permissionsStep: some View {
        let focus = PermissionFocus.rows(grants)
        VStack(spacing: 10) {
            ForEach(0..<3, id: \.self) { i in
                if focus[i] == .done {
                    permissionDone(Self.permissionInfo[i])
                } else {
                    permissionRow(i, current: focus[i] == .current)
                }
            }
        }
        if grantedCount < 3 {
            Text("Not now? Continue, and turn them on later in Settings > Privacy. If macOS asks to quit and reopen, setup comes back here.")
                .font(.callout).foregroundStyle(OB.ink2).padding(.top, 12).fixedSize(horizontal: false, vertical: true)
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
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            OBStatusTag(on: false, onText: "Allowed", offText: current ? "Next" : "Not yet")
                .accessibilityElement(children: .ignore)
                .obLabel("\(p.name): not allowed yet")
            Button(button) {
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
        case .restricted: return "Your Mac restricts microphone access."
        default: return nil
        }
    }

    // MARK: - Ready (calm finish)

    @ViewBuilder var practiceStep: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 48)
            VStack(spacing: 20) {
                ZStack {
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [P.landed.opacity(0.24), P.prismCobalt.opacity(0.10), Color.clear],
                                center: .center,
                                startRadius: 6,
                                endRadius: 56
                            )
                        )
                        .frame(width: 112, height: 112)
                        .blur(radius: 12)
                        .accessibilityHidden(true)
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 52, weight: .regular))
                        .foregroundStyle(P.landed)
                        .accessibilityHidden(true)
                }

                Text("You're ready.")
                    .font(.system(size: 32, weight: .bold))
                    .tracking(-0.7)
                    .foregroundStyle(OB.ink)
                    .obLabel("You're ready.")
                    .accessibilityAddTraits(.isHeader)

                Text("Press Esc twice anytime to stop. xdive always asks before sending, deleting, or paying.")
                    .font(.system(size: subtitleSize))
                    .foregroundStyle(OB.ink2)
                    .multilineTextAlignment(.center)
                    .lineSpacing(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 440)
                    .obLabel("Press Escape twice anytime to stop. xdive always asks before sending, deleting, or paying.")
            }
            .padding(.horizontal, 48)
            Spacer(minLength: 72)
        }
    }

    func safetyRow<Lead: View>(lead: Lead, text: String, spoken: String? = nil) -> some View {
        HStack(spacing: 12) {
            lead.frame(width: 78, alignment: .leading).accessibilityHidden(true)
            Text(text).font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .ignore)
        .obLabel(spoken ?? text)
    }

    /// How to open the command box later, also when the menu-bar icon hides behind the notch.
    /// Only a shortcut that works on this Mac is offered; a clash is said plainly.
    var openLine: some View {
        let open = state.workingOpenShortcut
        let fallback = "Open xdive any time from its menu-bar icon, or open the app again from Finder."
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                if let open { OBKeycap(text: open.display) }
                Text(open == nil ? fallback : "opens xdive from any app, even when its menu-bar icon is hidden.")
                    .font(.system(.body, weight: .semibold)).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let note = state.openShortcutNote {
                Label(note, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(OB.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityElement(children: .ignore)
        .obLabel((open.map { "Press \($0.words) to open xdive from any app, even when its menu-bar icon is hidden." }
                  ?? fallback) + (state.openShortcutNote.map { " " + $0 } ?? ""))
    }

    var demoLine: String? {
        switch state.demo {
        case .idle: return nil
        case .running: return state.brainNote ?? "Planning on your screen"
        case .done(let n, _): return state.demoInstant ? "Ran instantly. Dry run, nothing moved." : "Planned \(n) step\(n == 1 ? "" : "s"). Nothing was clicked."
        case .failed(let why): return why
        }
    }

    func runGuide() {
        guideTask?.cancel()
        guideTask = Task { @MainActor in
            for phase in GuidePhase.script {
                withAnimation(reduceMotion ? nil : .spring(response: 0.6, dampingFraction: 0.8)) { guide = phase }
                AccessibilityNotification.Announcement(phase.caption).post()
                do { try await Task.sleep(for: .milliseconds(reduceMotion ? 700 : 1100)) } catch { return }
            }
            if state.voiceOn { state.playTestReply("Found one result: Jev Lindqvist.") }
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

// MARK: - The practice run

/// The scripted first try: Background mode on a practice directory drawn in
/// the window. No model, no capture, no event is posted.
enum GuidePhase: Int, CaseIterable {
    case idle, asked, clickField, typing, pressSearch, done

    static let script: [GuidePhase] = [.asked, .clickField, .typing, .pressSearch, .done]

    var running: Bool { self != .idle && self != .done }

    var caption: String {
        switch self {
        case .idle: return "Watch it search a practice app."
        case .asked: return "You said: search the directory for Jev."
        case .clickField: return "Clicking the search field"
        case .typing: return "Typing Jev"
        case .pressSearch: return "Pressing Search"
        case .done: return "Done. Your pointer never moved."
        }
    }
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
