import AppKit
import XdiveClient
import XdiveCore
import SwiftUI
import Testing
@testable import XdiveApp

@Suite("Onboarding Voice Trial Stage")
struct OnboardingVoiceTrialTests {

    @Test func defaultTalkShortcutProducesControlAndOptionPhysicalKeycaps() {
        let specs = VoiceTrialKeycapSpec.specs(for: .defaultTalk)
        #expect(specs.count == 2)
        #expect(specs[0].symbol == "⌃")
        #expect(specs[0].label == "control")
        #expect(specs[0].modifier == .control)
        #expect(!specs[0].isSpacebar)

        #expect(specs[1].symbol == "⌥")
        #expect(specs[1].label == "option")
        #expect(specs[1].modifier == .option)
        #expect(!specs[1].isSpacebar)
    }

    @Test func keyComboShortcutIncludesSpacebarOrKeyName() {
        let spaceCombo = Shortcut(keyCode: 49, modifiers: [.control])
        let specs = VoiceTrialKeycapSpec.specs(for: spaceCombo)
        #expect(specs.count == 2)
        #expect(specs[0].symbol == "⌃")
        #expect(specs[0].label == "control")
        #expect(specs[1].symbol == nil)
        #expect(specs[1].label == "space")
        #expect(specs[1].isSpacebar)
    }

    @Test func individualModifiersDepressIndependentlyAndFullChordLightsBoth() {
        let shortcut = Shortcut.defaultTalk
        let specs = VoiceTrialKeycapSpec.specs(for: shortcut)

        // Holding only Control depresses Control without activating the full chord
        let ctrlOnly: Set<Shortcut.Modifier> = [.control]
        let chordWithCtrlOnly = VoiceTrialKeycapSpec.isChordHeld(
            shortcut: shortcut,
            activeModifiers: ctrlOnly,
            activeKeyCodes: []
        )
        #expect(!chordWithCtrlOnly)
        #expect(specs[0].isPressed(activeModifiers: ctrlOnly, activeKeyCodes: [], chordActive: false))
        #expect(!specs[1].isPressed(activeModifiers: ctrlOnly, activeKeyCodes: [], chordActive: false))

        // Holding Control + Option activates the chord and depresses both keycaps
        let both: Set<Shortcut.Modifier> = [.control, .option]
        let chordWithBoth = VoiceTrialKeycapSpec.isChordHeld(
            shortcut: shortcut,
            activeModifiers: both,
            activeKeyCodes: []
        )
        #expect(chordWithBoth)
        #expect(specs[0].isPressed(activeModifiers: both, activeKeyCodes: [], chordActive: true))
        #expect(specs[1].isPressed(activeModifiers: both, activeKeyCodes: [], chordActive: true))

        // Extra Command modifier does not falsely trigger modifier-only chord
        let withExtraCmd: Set<Shortcut.Modifier> = [.control, .option, .cmd]
        #expect(!VoiceTrialKeycapSpec.isChordHeld(
            shortcut: shortcut,
            activeModifiers: withExtraCmd,
            activeKeyCodes: []
        ))
    }

    @Test func displayStateTransitionsFromIdleToListeningToLiveAndRetainedTranscript() {
        let shortcut = Shortcut.defaultTalk

        let idle = VoiceTrialDisplayState.resolve(
            shortcut: shortcut,
            isChordHeld: false,
            isListening: false,
            overlayState: .idle,
            micLevel: 0,
            liveBubble: nil,
            retainedTranscript: ""
        )
        #expect(idle == .idle(placeholder: "Hold ⌃⌥ and say anything to try it out…"))
        #expect(!idle.isActive)

        let listening = VoiceTrialDisplayState.resolve(
            shortcut: shortcut,
            isChordHeld: true,
            isListening: true,
            overlayState: .listening,
            micLevel: 0.25,
            liveBubble: nil,
            retainedTranscript: ""
        )
        #expect(listening == .listening)
        #expect(listening.isActive)
        #expect(listening.text == "Listening…")

        let streaming = VoiceTrialDisplayState.resolve(
            shortcut: shortcut,
            isChordHeld: true,
            isListening: true,
            overlayState: .listening,
            micLevel: 0.42,
            liveBubble: BuddyModel.Bubble(text: "Open Linear and check my inbox", style: .transcript, start: 0),
            retainedTranscript: ""
        )
        #expect(streaming == .transcript(text: "Open Linear and check my inbox", live: true))
        #expect(streaming.isActive)

        // Assistant `.say` bubbles must not overwrite the user's live dictation preview
        let ignoringAssistantSay = VoiceTrialDisplayState.resolve(
            shortcut: shortcut,
            isChordHeld: false,
            isListening: false,
            overlayState: .idle,
            micLevel: 0,
            liveBubble: BuddyModel.Bubble(text: "Opening Linear.", style: .say, start: 0),
            retainedTranscript: "Open Linear and check my inbox"
        )
        #expect(ignoringAssistantSay == .transcript(text: "Open Linear and check my inbox", live: false))
        #expect(!ignoringAssistantSay.isActive)
    }

    @MainActor
    @Test func voiceStepIsCleanWithPickerCardsAndZeroRemovedClutter() async {
        let state = onboardingState()
        state.voiceOn = false
        state.overlay.model.bubble = nil
        state.overlay.model.setMicLevel(0)
        state.overlay.model.set(state: .idle)

        let entries = await spoken(.voice, state)
        let labels = entries.map(\.label)

        #expect(labels.contains { $0.contains("Hold Control and Option to talk, in any app") })
        #expect(labels.contains { $0.contains("Hold ⌃⌥ and say anything to try it out…") })
        #expect(entries.contains { $0.control && $0.label == "On this computer" })
        #expect(entries.contains { $0.control && $0.label == "Cloud" })
        #expect(entries.contains { $0.control && $0.label == "Speak replies" })
        #expect(entries.contains { $0.control && $0.label == "Text only" })

        // Every circled clutter element from Step 4 must be completely gone
        let forbiddenOnVoice = [
            "Choose a specific speech model",
            "Recommended",
            "Set up voice",
            "Voice recognition",
            "Speak replies aloud",
            "Skip",
        ]
        for forbidden in forbiddenOnVoice {
            #expect(!labels.contains { $0.localizedCaseInsensitiveContains(forbidden) },
                    "Forbidden Step 4 element still present: \(forbidden)")
        }

        // Zero legacy "Add mic sample" copy and zero raw sample counts
        for entry in entries {
            let combined = entry.label + " " + (entry.hint ?? "")
            #expect(!combined.localizedCaseInsensitiveContains("add mic sample"),
                    "Forbidden legacy copy found: \(combined)")
            #expect(!combined.localizedCaseInsensitiveContains("sample count"),
                    "Forbidden raw sample count copy found: \(combined)")
            #expect(!combined.localizedCaseInsensitiveContains("samples"),
                    "Forbidden raw samples copy found: \(combined)")
        }
    }

    @MainActor
    @Test func personalizeStepExposesAllFourEqualWeightPillars() async {
        let state = onboardingState()
        state.activeProfileName = ""
        let entries = await spoken(.personalize, state)
        let labels = entries.map(\.label)

        #expect(labels.contains { $0.contains("Step 5 of 5: Personalize") })
        #expect(labels.contains { $0.contains("Personalize xdive") })
        #expect(entries.contains { $0.control && $0.label == "First name" })
        #expect(entries.contains { $0.control && $0.label == "Last name" })

        // Fresh onboarding profile has all 4 pillars pending -> strictly "Set up"
        for pillar in ["Voice: Set up", "Face: Set up", "Silent speech: Set up", "Custom gestures: Set up"] {
            #expect(entries.contains { $0.control && $0.label == pillar },
                    "Missing equal-weight personalization control for \(pillar)")
        }

        // Zero filler copy
        for forbidden in ["Active profile", "Everything stays private", "Ways to interact", "Add voice", "Add face", "Customize", "Review"] {
            #expect(!labels.contains { $0.localizedCaseInsensitiveContains(forbidden) },
                    "Unexpected filler/legacy label on Personalize step: \(forbidden)")
        }

        #expect(!entries.contains { $0.control && $0.label == "Skip" })
        #expect(entries.contains { $0.control && $0.label == "Back" })
        #expect(entries.contains { $0.control && $0.label == "Continue" })

        // With completed pillars in previewSample, completed ones switch strictly to "Update"
        // while pending Silent speech stays "Set up"
        OBAccessibilityLog.entries = []
        OBAccessibilityLog.recording = true
        defer { OBAccessibilityLog.recording = false }
        let previewRenderer = ImageRenderer(
            content: OnboardingView(
                state: state,
                flow: .walked(to: .personalize),
                previewGrants: [true, true, true],
                profilePreview: ProfileSetupController.previewSample()
            )
            .environment(\.onboardingStatic, true)
        )
        previewRenderer.scale = 0.25
        #expect(previewRenderer.cgImage != nil)
        let sampleLabels = OBAccessibilityLog.entries.map(\.label)
        #expect(sampleLabels.contains("Voice: Update"))
        #expect(sampleLabels.contains("Face: Update"))
        #expect(sampleLabels.contains("Silent speech: Set up"))
        #expect(sampleLabels.contains("Custom gestures: Update"))
    }

    @MainActor
    @Test func voiceStepStreamsLiveTranscriptIntoTrialPreview() async {
        let state = onboardingState()
        state.overlay.model.set(state: .listening)
        state.overlay.model.setMicLevel(0.45)
        state.overlay.model.transcript("Check my calendar for tomorrow")
        defer {
            state.overlay.model.bubble = nil
            state.overlay.model.setMicLevel(0)
            state.overlay.model.set(state: .idle)
        }

        let entries = await spoken(.voice, state)
        #expect(entries.contains { $0.label.contains("Check my calendar for tomorrow") })
    }
}
