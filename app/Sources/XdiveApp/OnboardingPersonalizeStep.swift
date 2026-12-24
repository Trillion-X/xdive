import SwiftUI
import ScreenLookMacChrome
import TrillionScreens
import XdiveClient
import XdiveCore

/// Step 5, Personalize: real name capture beside the living `PersonalSignatureOrb` plus a
/// 1-row × 4-column horizontal showcase of continuously looping motion graphics (`Voice`,
/// `Face`, `Silent speech`, `Custom gestures`) that smoothly shift to luminous emerald green
/// when completed and open the exact shared setup sheets from `Settings > Profiles`.
extension OnboardingView {
    @ViewBuilder var personalizeStep: some View {
        let profile = profileSetup.activeProfile
        let typedName = PersonalizeNameParts(
            firstName: personalizeFirstName,
            lastName: personalizeLastName
        ).combinedName
        let displayedProfile: PersonProfileSummary? = {
            guard var base = profile else { return nil }
            if !typedName.isEmpty {
                base.name = typedName
            }
            return base
        }()

        VStack(alignment: .leading, spacing: 18) {
            // Top identity bar: living PersonalSignatureOrb + borderless Liquid Glass First / Last name inputs
            HStack(spacing: 16) {
                PersonalSignatureOrb(
                    profile: displayedProfile,
                    fallbackBands: profileSetup.enrollmentBands,
                    size: 60
                )

                HStack(spacing: 10) {
                    PersonalizeInlineNameField(
                        label: "First name",
                        placeholder: "First name",
                        text: $personalizeFirstName,
                        isStatic: isStatic
                    )
                    .obControl(
                        "First name",
                        hint: "Your first name for your xdive profile.",
                        value: personalizeFirstName
                    )

                    PersonalizeInlineNameField(
                        label: "Last name",
                        placeholder: "Last name",
                        text: $personalizeLastName,
                        isStatic: isStatic
                    )
                    .obControl(
                        "Last name",
                        hint: "Your last name for your xdive profile.",
                        value: personalizeLastName
                    )

                    PersonalizeInlineNameField(
                        label: "Nickname",
                        placeholder: "Nickname (optional)",
                        text: $personalizeNickname,
                        isStatic: isStatic
                    )
                    .obControl(
                        "Nickname (optional)",
                        hint: "Optional nickname xdive and connected AIs can call you.",
                        value: personalizeNickname
                    )
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(GlassSurfaceBackground(elevated: false, cornerRadius: Theme.Radius.card))

            // 1-Row × 4-Column horizontal motion-graphics showcase
            HStack(spacing: 12) {
                ForEach(ProfileSetupKind.allCases) { kind in
                    let status = profile?.status(for: kind) ?? .empty
                    PersonalizePillarCard(
                        kind: kind,
                        status: status,
                        hint: personalizeHint(for: kind)
                    ) {
                        activePersonalizeSheet = kind
                        if !isStatic {
                            Task { await profileSetup.refresh() }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity)

            // Startup: Open xdive at login (synced live with Settings > General > Startup & SMAppService.mainApp)
            onboardingStartupRow
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .environment(\.profileShotStatic, isStatic)
        .onAppear {
            guard !isStatic else { return }
            state.refreshLaunchAtLogin()
            Task {
                await profileSetup.refresh()
                hydratePersonalizeNameIfUnset()
            }
        }
        .onChange(of: personalizeFirstName) { _, _ in
            schedulePersonalizeNameSave()
        }
        .onChange(of: personalizeLastName) { _, _ in
            schedulePersonalizeNameSave()
        }
        .onChange(of: personalizeNickname) { _, _ in
            schedulePersonalizeNameSave()
        }
        .sheet(item: $activePersonalizeSheet) { kind in
            kind.setupSheet(controller: profileSetup)
        }
    }

    private static let systemPlaceholderNames: Set<String> = [
        "system administrator",
        "root",
        "admin",
        "administrator",
        "user",
        "guest",
        "guest user",
        "nobody",
        "macos",
    ]

    /// Resolves only explicitly saved profile names (profile record or persisted `AppState`),
    /// returning empty when none is stored yet.
    static func resolvedSavedPersonalizeName(
        profileName: String?,
        savedStateName: String
    ) -> PersonalizeNameParts {
        for candidate in [profileName, savedStateName.isEmpty ? nil : savedStateName] {
            let parsed = PersonalizeNameParts.parse(from: candidate)
            if !parsed.isEmpty {
                return parsed
            }
        }
        return PersonalizeNameParts(firstName: "", lastName: "")
    }

    /// Resolves the initial display name for Personalize in priority order:
    /// 1. Saved profile name
    /// 2. Persisted `AppState.activeProfileName`
    /// 3. macOS account full name (`NSFullUserName()`) so users never have to retype their own name.
    static func resolvedInitialPersonalizeName(
        profileName: String?,
        savedStateName: String,
        systemFullUserName: () -> String = { NSFullUserName() }
    ) -> PersonalizeNameParts {
        let saved = resolvedSavedPersonalizeName(profileName: profileName, savedStateName: savedStateName)
        if !saved.isEmpty {
            return saved
        }
        let systemParsed = PersonalizeNameParts.parse(from: systemFullUserName())
        if !systemParsed.isEmpty,
           !systemPlaceholderNames.contains(systemParsed.combinedName.lowercased()) {
            return systemParsed
        }
        return PersonalizeNameParts(firstName: "", lastName: "")
    }

    private func hydratePersonalizeNameIfUnset() {
        if !personalizeNicknameLoaded,
           personalizeNickname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let activeID = profileSetup.activeProfile?.id ?? profileSetup.activeProfileID {
            let storedNick = ProfileNicknameStore.nickname(for: activeID, defaults: state.defaults)
            if !storedNick.isEmpty {
                personalizeNickname = storedNick
                personalizeNicknameLoaded = true
            }
        }
        let saved = Self.resolvedSavedPersonalizeName(
            profileName: profileSetup.activeProfile?.name,
            savedStateName: state.activeProfileName
        )
        if !saved.isEmpty && (!personalizeNameLoaded || personalizeNameHydratedFromSystem) {
            personalizeFirstName = saved.firstName
            personalizeLastName = saved.lastName
            personalizeNameLoaded = true
            personalizeNameHydratedFromSystem = false
            return
        }
        guard !personalizeNameLoaded,
              personalizeFirstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              personalizeLastName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        let resolved = Self.resolvedInitialPersonalizeName(
            profileName: profileSetup.activeProfile?.name,
            savedStateName: state.activeProfileName
        )
        if !resolved.isEmpty {
            personalizeFirstName = resolved.firstName
            personalizeLastName = resolved.lastName
            personalizeNameLoaded = true
            personalizeNameHydratedFromSystem = true
        }
    }

    private func schedulePersonalizeNameSave() {
        guard !isStatic else { return }
        personalizeNameLoaded = true
        personalizeNicknameLoaded = true
        personalizeNameHydratedFromSystem = false
        let first = personalizeFirstName
        let last = personalizeLastName
        let nickname = personalizeNickname
        let combined = PersonalizeNameParts(firstName: first, lastName: last).combinedName
        if !combined.isEmpty {
            state.activeProfileName = combined
        }
        personalizeNameSaveTask?.cancel()
        personalizeNameSaveTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(260))
            guard !Task.isCancelled else { return }
            await Self.persistPersonalizeName(
                firstName: first,
                lastName: last,
                nickname: nickname,
                state: state,
                profileSetup: profileSetup
            )
        }
    }

    /// Saves the person's typed First + Last name and optional Nickname into `AppState`,
    /// `ProfileNicknameStore` (shared with `Settings > Profiles`), and the active profile.
    @MainActor
    static func persistPersonalizeName(
        firstName: String,
        lastName: String,
        nickname: String = "",
        state: AppState,
        profileSetup: ProfileSetupController
    ) async {
        let combined = PersonalizeNameParts(firstName: firstName, lastName: lastName).combinedName
        let cleanNick = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        if let activeID = profileSetup.activeProfile?.id ?? profileSetup.activeProfileID {
            ProfileNicknameStore.setNickname(cleanNick, for: activeID, defaults: state.defaults)
            if !combined.isEmpty {
                state.activeProfileName = combined
                if profileSetup.activeProfile?.name != combined {
                    await profileSetup.renameProfile(activeID, to: combined)
                }
            }
        } else if !combined.isEmpty {
            state.activeProfileName = combined
            await profileSetup.createProfile(name: combined, nickname: cleanNick)
        }
    }

    @ViewBuilder var onboardingStartupRow: some View {
        OBSwitch(
            title: "Open xdive at login",
            detail: state.launchAtLoginNote ?? "Keep xdive ready in your Mac menu bar after a restart.",
            isOn: Binding(
                get: { state.launchAtLoginEnabled },
                set: { on in state.setLaunchAtLogin(on) }
            ),
            hint: "Opens xdive automatically in your Mac menu bar when you sign in. Syncs with Settings > General > Startup."
        )
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(GlassSurfaceBackground(elevated: false, cornerRadius: Theme.Radius.card))
    }

    private func personalizeHint(for kind: ProfileSetupKind) -> String {
        switch kind {
        case .voiceSignature:
            return "Opens voice setup so xdive recognizes your voice automatically on any mic."
        case .faceRecognition:
            return "Opens face and gaze setup privately on this computer."
        case .silentSpeech:
            return "Opens silent speech setup using AirPods head motion privately on this computer."
        case .customGestures:
            return "Opens custom hand gesture setup so you can customize or practice gestures."
        }
    }
}

// MARK: - Borderless Liquid Glass Inline Name Field

/// Clean borderless Liquid Glass inline input for First name / Last name beside `PersonalSignatureOrb`.
/// Floats a subtle caption label when filled; renders pure SwiftUI text in static screenshot mode
/// so `ImageRenderer` never produces AppKit placeholder boxes.
private struct PersonalizeInlineNameField: View {
    let label: String
    let placeholder: String
    @Binding var text: String
    let isStatic: Bool

    @FocusState private var focused: Bool
    @ViewState private var hovered: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDark = colorScheme == .dark
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.segment, style: .continuous)

        VStack(alignment: .leading, spacing: 1) {
            if hasText {
                Text(label)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(P.ink3)
                    .lineLimit(1)
            }

            if isStatic {
                Text(hasText ? text : placeholder)
                    .font(.system(size: hasText ? 14 : 13.5, weight: hasText ? .semibold : .regular))
                    .foregroundStyle(hasText ? P.ink : P.ink3)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                TextField(
                    "",
                    text: $text,
                    prompt: Text(placeholder).foregroundStyle(P.ink3)
                )
                .textFieldStyle(.plain)
                .font(.system(size: hasText ? 14 : 13.5, weight: hasText ? .semibold : .regular))
                .foregroundStyle(P.ink)
                .focused($focused)
                .lineLimit(1)
            }
        }
        .padding(.horizontal, 12)
        .frame(maxWidth: .infinity, minHeight: 42, maxHeight: 42, alignment: .leading)
        .background {
            shape.fill(
                focused
                    ? (isDark ? Color.white.opacity(0.095) : Color.white.opacity(0.94))
                    : (hovered
                        ? (isDark ? Color.white.opacity(0.075) : Color.white.opacity(0.84))
                        : (isDark ? Color.white.opacity(0.05) : Color.white.opacity(0.70)))
            )
        }
        .overlay {
            if focused {
                shape.strokeBorder(P.focusBorder.opacity(0.45), lineWidth: 1)
            }
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .onTapGesture {
            if !isStatic { focused = true }
        }
        .animation(.easeOut(duration: 0.14), value: focused)
        .animation(.easeOut(duration: 0.14), value: hovered)
    }
}

// MARK: - 4-Column Motion-Graphic Pillar Card

/// Tall equal-width Liquid Glass showcase card for one Personalize pillar:
/// large continuously animated motion graphic (smoothly glowing emerald green when done),
/// crisp centered title + 2–3 word micro-line, and full-width unified `SecondaryButton`
/// strictly labelled `"Set up"` or `"Update"`.
private struct PersonalizePillarCard: View {
    let kind: ProfileSetupKind
    let status: ProfileSetupStatus
    let hint: String
    let action: () -> Void

    @ViewState private var hovered: Bool = false
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let completed = status.completed
        let isDark = colorScheme == .dark
        let buttonTitle = ProfileSetupKind.personalizeButtonTitle(completed: completed)
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)

        VStack(spacing: 0) {
            PersonalizePillarGraphic(
                kind: kind,
                completed: completed,
                size: 92,
                symbolSize: 46
            )
            .padding(.top, 20)

            Text(kind.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(P.ink)
                .lineLimit(1)
                .minimumScaleFactor(0.9)
                .padding(.top, 14)

            Text(kind.personalizeMicroLine)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(P.ink3)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)

            Spacer(minLength: 18)

            Button(action: action) {
                Text(buttonTitle)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryButton())
            .obControl(
                "\(kind.title): \(buttonTitle)",
                hint: hint,
                value: status.displayLabel
            )
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .frame(maxWidth: .infinity, minHeight: 248, maxHeight: 256, alignment: .top)
        .background {
            ZStack {
                GlassSurfaceBackground(elevated: false, hovered: hovered, cornerRadius: Theme.Radius.card)
                if completed {
                    RadialGradient(
                        colors: [
                            P.landed.opacity(isDark ? 0.14 : 0.08),
                            P.landed.opacity(isDark ? 0.04 : 0.02),
                            Color.clear,
                        ],
                        center: UnitPoint(x: 0.5, y: 0.26),
                        startRadius: 4,
                        endRadius: 108
                    )
                }
            }
            .clipShape(shape)
        }
        .contentShape(shape)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.16), value: hovered)
        .animation(Theme.Motion.soft, value: completed)
    }
}

extension ProfileSetupKind {
    /// The sheet that sets this up, in Settings and in onboarding.
    @MainActor func setupSheet(controller: ProfileSetupController) -> some View {
        let screens = ScreenOpener()
        screens.finished("screen:xdive/voice-signature-sheet") { VoiceSignatureEnrollmentSheet(controller: controller) }
        screens.finished("screen:xdive/face-recognition-sheet") { FaceRecognitionSetupSheet(controller: controller) }
        screens.finished("screen:xdive/silent-speech-sheet") { SilentSpeechSetupSheet(controller: controller) }
        screens.finished("screen:xdive/custom-gestures-sheet") { CustomGesturesSetupSheet(controller: controller) }
        return screens.view("screen:xdive/\(rawValue.replacingOccurrences(of: "_", with: "-"))-sheet")
    }
}
