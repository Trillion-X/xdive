import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@Suite(.serialized)
struct CoordinatorActivityAndSoundCuesTests {

    private func makeIsolatedState() -> AppState {
        let suiteName = "ai.xdive.test.coord-sound.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return AppState(store: defaults, memory: MemoryStore(directory: dir))
    }

    // MARK: - 1. Duplicate Coordinator Message Guard

    @MainActor
    @Test func duplicateCoordinatorMessagesWithin6SecondsNeverRenderTwice() {
        let state = makeIsolatedState()
        let base = Date(timeIntervalSince1970: 1_766_268_000)
        let exactReply = "Hey! Your message got cut off — what were you asking me to check?"

        // 1. Voice `say` records the reply with a local app ID
        state.recordCoordinatorMessage(
            id: "desk:app:assistant:1766268000000",
            role: "assistant",
            text: exactReply,
            partial: false,
            modality: "voice",
            timestamp: base
        )
        #expect(state.coordinatorMessages.count == 1)

        // 2. Daemon WS / `refreshCoordinatorMessages` arrives 2.1s later with a DIFFERENT server ID and extra whitespace
        state.recordCoordinatorMessage(
            id: "desk:42",
            role: "assistant",
            text: "  Hey! Your message   got cut off — what were you asking me to check?  ",
            partial: false,
            modality: "typed",
            timestamp: base.addingTimeInterval(2.1)
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].text == exactReply)

        // 3. Partial replay of the same message never downgrades `partial` back to true or duplicates
        state.recordCoordinatorMessage(
            id: "desk:43",
            role: "assistant",
            text: exactReply,
            partial: true,
            modality: "voice",
            timestamp: base.addingTimeInterval(3.5)
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].partial == false)

        // 4. Same text from the OTHER role (user quoting it) is distinct and allowed
        state.recordCoordinatorMessage(
            id: "desk:user:1",
            role: "user",
            text: exactReply,
            partial: false,
            modality: "typed",
            timestamp: base.addingTimeInterval(4.0)
        )
        #expect(state.coordinatorMessages.count == 2)

        // 5. Same assistant text AFTER >6 seconds is treated as a fresh turn
        state.recordCoordinatorMessage(
            id: "desk:99",
            role: "assistant",
            text: exactReply,
            partial: false,
            modality: "typed",
            timestamp: base.addingTimeInterval(8.0)
        )
        #expect(state.coordinatorMessages.count == 3)
    }

    @MainActor
    @Test func partialStreamingReplyUpgradesInPlaceWithoutDuplicating() {
        let state = makeIsolatedState()
        let t0 = Date(timeIntervalSince1970: 1_766_268_100)

        state.recordCoordinatorMessage(
            id: "desk:stream:1",
            role: "assistant",
            text: "Checking on teammates",
            partial: true,
            modality: "voice",
            timestamp: t0
        )
        state.recordCoordinatorMessage(
            id: "desk:final:2",
            role: "assistant",
            text: "Checking on teammates — 2 are running cleanly.",
            partial: false,
            modality: "voice",
            timestamp: t0.addingTimeInterval(1.2)
        )

        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].partial == false)
        #expect(state.coordinatorMessages[0].text == "Checking on teammates — 2 are running cleanly.")
    }

    // MARK: - 2. Live Coordinator Working State Transitions & Timeout Fallback

    @MainActor
    @Test func coordinatorWorkingStateTransitionsFromThinkingToStepsToReplyAndTimeout() async throws {
        let state = makeIsolatedState()
        var chimed: [SoundCueEvent] = []
        state.onSoundCue = { chimed.append($0) }

        let t0 = Date(timeIntervalSince1970: 1_766_268_200)

        // Outbound turn enters thinking immediately with zero dead silence
        state.beginCoordinatorThinking(label: "Thinking…", prompt: "Check build status", now: t0)
        #expect(state.coordinatorWorkingState == .thinking(label: "Thinking…", startedAt: t0))
        #expect(chimed.contains(.coordinatorThinking))

        // Incoming WS `coordinator:step` preserves original `startedAt`
        state.handleCoordinatorActivityEvent(
            type: "coordinator:step",
            payload: ["step": "Checking on teammates…"],
            now: t0.addingTimeInterval(0.8)
        )
        #expect(state.coordinatorWorkingState == .working(step: "Checking on teammates…", startedAt: t0))

        // Incoming WS `coordinator:token` transitions to drafting
        state.handleCoordinatorActivityEvent(
            type: "coordinator:token",
            payload: [:],
            now: t0.addingTimeInterval(1.5)
        )
        #expect(state.coordinatorWorkingState == .working(step: "Drafting reply…", startedAt: t0))

        // Incoming WS `coordinator:reply` records deduplicated reply, returns cleanly to `.idle`, and triggers reply cue
        state.handleCoordinatorActivityEvent(
            type: "coordinator:reply",
            payload: ["id": "reply-1", "text": "All teammates are green."],
            now: t0.addingTimeInterval(2.2)
        )
        #expect(state.coordinatorWorkingState == .idle)
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].text == "All teammates are green.")
        #expect(chimed.contains(.coordinatorReply))

        // `actor:update` updates Coordinator step and fires `.agentFinished` when a worker finishes
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: ["id": "coordinator:local", "working_on": "Running tool…"],
            now: t0.addingTimeInterval(5.0)
        )
        #expect(state.coordinatorWorkingState == .working(step: "Running tool…", startedAt: t0.addingTimeInterval(5.0)))

        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: ["id": "worker:codex", "working_on": "Compiling release"],
            now: t0.addingTimeInterval(5.1)
        )
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: ["id": "worker:codex", "working_on": ""],
            now: t0.addingTimeInterval(5.5)
        )
        #expect(chimed.contains(.agentFinished))

        // Safety timeout fallback transitions to `.timedOut(lastPrompt:)` instead of staying dead silently
        state.finishCoordinatorTurn()
        state.coordinatorTurnTimeoutSeconds = 0.06
        state.beginCoordinatorThinking(label: "Thinking…", prompt: "Ping teammates", now: Date())
        let deadline = Date().addingTimeInterval(2.0)
        while state.coordinatorWorkingState != .timedOut(lastPrompt: "Ping teammates") && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(state.coordinatorWorkingState == .timedOut(lastPrompt: "Ping teammates"))
    }

    @MainActor
    @Test func popoverRendersWorkingPillInBothCollapsedHeaderAndExpandedThread() throws {
        _ = NSApplication.shared
        let state = makeIsolatedState()
        state.coordinatorWorkingState = .working(
            step: "Checking on teammates…",
            startedAt: Date().addingTimeInterval(-2.4)
        )
        state.recordCoordinatorMessage(
            id: "u1",
            role: "user",
            text: "What is everyone working on?",
            partial: false,
            modality: "typed"
        )

        for expanded in [false, true] {
            let view = PopoverView(
                state: state,
                initialCoordinatorChatExpanded: expanded
            )
            .environment(\.popoverShotStatic, true)
            .environment(\.colorScheme, .dark)

            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let img = try #require(renderer.cgImage, "PopoverView failed to render with working pill (expanded=\(expanded))")
            #expect(img.width >= 600 && img.height >= 200)
        }
    }

    @MainActor
    @Test func daemonStateHydratesActorsEvenWhenSpeakingFieldIsOmittedAndTracksVerifiedSpeaker() throws {
        let state = makeIsolatedState()
        // Regression guard: real daemon listener rows (e.g. `t3-neon-5bab9ceb#neon`) previously
        // omitted `speaking`, causing `ActorSeen` Codable decode to drop ALL 15 live actors!
        let wsStatePayload: [String: Any] = [
            "state": [
                "actors": [
                    [
                        "id": "t3-neon-5bab9ceb#neon",
                        "name": "Neon",
                        "provider": "antigravity",
                        "on_call": true,
                        "status": "connected",
                    ],
                    [
                        "id": "agy:robbie",
                        "name": "Robbie",
                        "provider": "antigravity",
                        "on_call": true,
                        "speaking": false,
                        "working_on": "Coordinating tasks",
                    ],
                ],
                "active_speaker": [
                    "speaker_id": "alex-rivera",
                    "display_name": "Alex Rivera",
                    "verified_voice_signature": true,
                    "source": "voice-print",
                ],
            ]
        ]

        state.handleCoordinatorActivityEvent(type: "state", payload: wsStatePayload)
        #expect(state.actors.count == 2)
        #expect(state.actors[0].id == "t3-neon-5bab9ceb#neon")
        #expect(state.actors[0].speaking == false)
        #expect(state.actors[1].name == "Robbie")
        #expect(state.activeSpeakerName == "Alex Rivera")
        #expect(state.activeSpeakerVerified == true)

        // Incoming voice desk event carries verified speaker metadata into CoordinatorChatMessage
        state.handleCoordinatorActivityEvent(
            type: "desk:event",
            payload: [
                "event": [
                    "id": "desk:voice:1",
                    "mine": true,
                    "modality": "voice",
                    "text": "Status check on Neon",
                    "partial": false,
                    "speaker_id": "alex-rivera",
                    "speaker_name": "Alex Rivera",
                    "speaker_verified": true,
                ]
            ]
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].speakerName == "Alex Rivera")
        #expect(state.coordinatorMessages[0].speakerVerified == true)

        // Regression guard: "Hold ... to talk" must be permanently removed from PopoverView.swift
        let popoverURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/XdiveApp/PopoverView.swift")
        let popoverSource = try String(contentsOf: popoverURL, encoding: .utf8)
        #expect(!popoverSource.contains("to talk\")"), "PopoverView must never show 'Hold <shortcut> to talk' regression")
    }

    // MARK: - 3. SoundCuePlayer Context Gating, Drop-In Files & Custom Pack Discovery

    @MainActor
    @Test func soundCueContextGatingHonorsChatOpenChatClosedAlwaysAndOff() throws {
        let suiteName = "ai.xdive.test.soundcues.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let player = SoundCuePlayer(defaults: defaults, userSoundsDir: tempRoot)
        var playedEvents: [(SoundCueEvent, SoundCueResolvedSource)] = []
        player.playbackHook = { event, source, _ in
            playedEvents.append((event, source))
            return true
        }

        let chatClosedCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: false)
        let popoverOpenChatCollapsedCtx = SoundCueContext(popoverIsOpen: true, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: true)
        let chatOpenCtx = SoundCueContext(popoverIsOpen: true, coordinatorChatExpanded: true, deskWindowVisible: false, appIsActive: true)
        let deskOpenCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: true, appIsActive: true)

        // Defaults: `coordinator.reply` inherits global `.whenChatClosed`; `coordinator.thinking` defaults `.off`
        #expect(player.effectiveRule(for: .coordinatorReply) == .whenChatClosed)
        #expect(player.effectiveRule(for: .agentFinished) == .whenChatClosed)
        #expect(player.effectiveRule(for: .coordinatorThinking) == .off)

        // When chat is closed (or popover open but chat collapsed), `coordinator.reply` PLAYS
        #expect(player.trigger(.coordinatorReply, contextOverride: chatClosedCtx) == true)
        #expect(player.trigger(.coordinatorReply, contextOverride: popoverOpenChatCollapsedCtx) == true)

        // When chat is open (inline expanded or Desk visible), `coordinator.reply` is SUPPRESSED
        #expect(player.trigger(.coordinatorReply, contextOverride: chatOpenCtx) == false)
        #expect(player.trigger(.coordinatorReply, contextOverride: deskOpenCtx) == false)

        // `coordinator.thinking` is OFF by default
        #expect(player.trigger(.coordinatorThinking, contextOverride: chatClosedCtx) == false)

        // Flip rule to `.whenChatOpen` -> plays ONLY when viewing chat
        player.setRuleSelection(.explicit(.whenChatOpen), for: .coordinatorReply)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatClosedCtx) == false)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatOpenCtx) == true)
        #expect(player.trigger(.coordinatorReply, contextOverride: deskOpenCtx) == true)

        // Flip rule to `.always` -> plays in both states
        player.setRuleSelection(.explicit(.always), for: .coordinatorReply)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatClosedCtx) == true)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatOpenCtx) == true)

        // Flip rule to `.off` -> muted everywhere
        player.setRuleSelection(.explicit(.off), for: .coordinatorReply)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatClosedCtx) == false)
        #expect(player.trigger(.coordinatorReply, contextOverride: chatOpenCtx) == false)

        // Master toggle OFF or `silent` pack mutes everything (even `.always` events)
        player.setRuleSelection(.explicit(.always), for: .decisionNeedsYou)
        player.enabled = false
        #expect(player.trigger(.decisionNeedsYou, contextOverride: chatClosedCtx) == false)
        player.enabled = true
        player.packID = SoundCuePlayer.silentPackID
        #expect(player.trigger(.decisionNeedsYou, contextOverride: chatClosedCtx) == false)
    }

    @MainActor
    @Test func soundCueCustomDropInFilesAndCustomPackDiscoveryWork() throws {
        let suiteName = "ai.xdive.test.soundpacks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        let customPackDir = tempRoot.appendingPathComponent("packs/arcade-custom")
        try FileManager.default.createDirectory(at: customPackDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let tinyWAV = ChimeAudioPreviewPlayer.synthesizeWAV(
            notes: SoundCuePlayer.proceduralNotes(for: .coordinatorReply, packID: "crisp-glass"),
            sampleRate: 24_000,
            volume: 0.4
        )
        #expect(!tinyWAV.isEmpty)

        // Create a custom pack in ~/.xdive/sounds/packs/arcade-custom/
        let packManifest = #"{"id":"arcade-custom","label":"Arcade Custom","description":"My custom pack"}"#
        try packManifest.write(to: customPackDir.appendingPathComponent("pack.json"), atomically: true, encoding: .utf8)
        let packCueURL = customPackDir.appendingPathComponent("coordinator.reply.wav")
        try tinyWAV.write(to: packCueURL)

        let player = SoundCuePlayer(defaults: defaults, userSoundsDir: tempRoot)
        #expect(player.availablePacks.contains(where: { $0.id == "user:arcade-custom" && $0.label == "Arcade Custom" }))

        // Select custom pack -> resolves pack file
        player.packID = "user:arcade-custom"
        #expect(player.resolveSource(for: .coordinatorReply) == .packFile(packID: "user:arcade-custom", url: packCueURL))

        // Drop-in override in ~/.xdive/sounds/coordinator.reply.wav takes precedence over pack
        let dropInURL = tempRoot.appendingPathComponent("coordinator.reply.wav")
        try tinyWAV.write(to: dropInURL)
        #expect(player.resolveSource(for: .coordinatorReply) == .dropInFile(dropInURL))

        // Explicit NSOpenPanel chosen file takes highest precedence
        let explicitURL = tempRoot.appendingPathComponent("my-chosen-chime.wav")
        try tinyWAV.write(to: explicitURL)
        player.setCustomFile(explicitURL, for: .coordinatorReply)
        #expect(player.resolveSource(for: .coordinatorReply) == .customFile(explicitURL))

        // Reset restores default rule and clears explicit custom file
        player.resetEvent(.coordinatorReply)
        #expect(player.customEventFiles[SoundCueEvent.coordinatorReply.rawValue] == nil)
        #expect(player.resolveSource(for: .coordinatorReply) == .dropInFile(dropInURL))
    }

    @MainActor
    @Test func builtinSynthesizedWavPacksExistAndResolveCleanly() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let catalogURL = repoRoot.appendingPathComponent("tools/capture-and-play-live-audio/read-data/sound-design-catalog.json")
        let catalogData = try Data(contentsOf: catalogURL)
        let catalogObj = try #require(try JSONSerialization.jsonObject(with: catalogData) as? [String: Any])
        #expect((catalogObj["schema"] as? String) == "trillion.sound-design-catalog.v2")
        let catalogPacks = try #require(catalogObj["sound_cue_packs"] as? [String: Any])
        #expect(catalogPacks["crisp-glass"] != nil)
        #expect(catalogPacks["soft-tactile"] != nil)
        #expect(catalogPacks["retro-synth"] != nil)
        #expect(catalogPacks["silent"] != nil)

        let packsDir = repoRoot.appendingPathComponent("tools/capture-and-play-live-audio/read-data/sound-packs")
        let suiteName = "ai.xdive.test.builtinpacks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let emptyUserDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)

        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: emptyUserDir, builtInPacksDir: packsDir, catalogURL: catalogURL)
        let coreWavEvents: [SoundCueEventID] = [
            .coordinatorReply,
            .coordinatorThinking,
            .decisionNeedsYou,
            .agentFinished,
            .agentError,
            .voiceSent,
            .stickerPlaced,
        ]
        for packID in ["crisp-glass", "soft-tactile", "retro-synth"] {
            engine.packID = packID
            for event in coreWavEvents {
                let resolved = engine.resolveSource(for: event)
                if case .packFile(let resolvedPack, let url) = resolved {
                    #expect(resolvedPack == packID)
                    #expect(FileManager.default.fileExists(atPath: url.path))
                } else {
                    Issue.record("Expected built-in pack WAV for \(packID)/\(event.rawValue), got \(resolved)")
                }
            }
        }
    }

    @MainActor
    @Test func openDataCustomEventCustomPredicateAndDndGatingWorkWithoutRecompilation() throws {
        let suiteName = "ai.xdive.test.opendata.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Drop a brand-new custom event WAV (`custom.deploy_green.wav`) not hardcoded in any enum
        let wav = SoundFeedbackEngine.synthesizeWAV(
            notes: [ChimeNoteSpec(freq_hz: 660, freq_end_hz: 880, start_ms: 0, duration_ms: 90, gain: 0.6, attack_ms: 2, decay_ms: 45, harmonics: nil)],
            sampleRate: 24_000,
            volume: 0.5
        )
        let dropInURL = tempRoot.appendingPathComponent("custom.deploy_green.wav")
        try wav.write(to: dropInURL)

        let customEvent = SoundCueEventID("custom.deploy_green")
        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: tempRoot)
        var captured: [(SoundCueEventID, SoundCueResolvedSource)] = []
        engine.playbackHook = { ev, src, _ in
            captured.append((ev, src))
            return true
        }

        // Resolves custom drop-in file immediately without any enum case
        #expect(engine.resolveSource(for: customEvent) == .dropInFile(dropInURL))

        // Honors global `when_chat_closed` AND respects DND schedule suppression
        let closedCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: false, dndActive: false)
        let openCtx = SoundCueContext(popoverIsOpen: true, coordinatorChatExpanded: true, deskWindowVisible: false, appIsActive: true, dndActive: false)
        let dndCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: false, dndActive: true)

        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: closedCtx) == true)
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: openCtx) == false)
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: dndCtx) == false)

        // Custom open-DATA predicate (`!ui.app_active && !schedule.dnd_active`) evaluates dynamically
        let inactiveRule = SoundCuePlayRuleDescriptor(
            id: "when_app_backgrounded",
            label: "When backgrounded",
            shortLabel: "Backgrounded",
            description: "Only when xdive is not frontmost",
            symbol: "app.dashed",
            predicate: "!ui.app_active && !schedule.dnd_active"
        )
        #expect(SoundFeedbackEngine.shouldPlay(
            masterEnabled: true,
            packID: "crisp-glass",
            volume: 0.7,
            effectiveRule: inactiveRule.ruleID,
            context: closedCtx,
            playRules: [inactiveRule]
        ) == true)
        #expect(SoundFeedbackEngine.shouldPlay(
            masterEnabled: true,
            packID: "crisp-glass",
            volume: 0.7,
            effectiveRule: inactiveRule.ruleID,
            context: openCtx,
            playRules: [inactiveRule]
        ) == false)
    }

    // MARK: - 4. Separate Mic Mute vs AI Voice+SFX Mixer & Non-Jargon Live Tooltip (Phase 2.4)

    @MainActor
    @Test func micMuteSpeakerMixerSeparationAndNonJargonLiveTooltipWorkCleanly() throws {
        let suiteName = "ai.xdive.test.audio-mixer.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let state = AppState(store: defaults, memory: MemoryStore(directory: dir))
        state.voiceOn = true
        state.liveDetail = "rust-onnx-splash · 1 fps"

        // 1. Live tooltip NEVER exposes raw internal engine jargon like `rust-onnx-splash · 1 fps`.
        let onTip = PopoverView.liveButtonTooltip(isLiveOn: true)
        let offTip = PopoverView.liveButtonTooltip(isLiveOn: false)
        #expect(onTip == "Live mode on — click to stop")
        #expect(offTip == "Talk while xdive watches and acts")
        #expect(!onTip.contains("rust-onnx"))
        #expect(!onTip.contains("fps"))

        // 2. Mic tooltip vs Speaker tooltip are unmistakable and never say "Stop speaking right now".
        #expect(PopoverView.micMuteTooltip(isMicMuted: false) == "Mute your mic")
        #expect(PopoverView.micMuteTooltip(isMicMuted: true) == "Unmute your mic")
        let speakerTip = PopoverView.speakerMixerTooltip(voiceMuted: false, sfxMuted: false)
        #expect(speakerTip == "Adjust AI voice & sound effects")
        #expect(!speakerTip.localizedCaseInsensitiveContains("Stop speaking"))

        // 3. Muting YOUR mic never mutes AI voice playback or Sound Effects.
        #expect(state.isMicMuted == false)
        #expect(state.voiceMuted == false)
        #expect(state.liveVoice == true)
        state.toggleMicMute()
        #expect(state.isMicMuted == true)
        #expect(state.voiceMuted == false)
        #expect(state.liveVoice == true)

        // 4. Muting AI Voice or sliding voice volume to 0 gates spoken replies without touching mic mute, and persists!
        state.voiceMuted = true
        #expect(state.effectiveVoiceGain == 0.0)
        #expect(state.liveVoice == false)
        #expect(state.isMicMuted == true)
        state.voiceMuted = false
        state.voiceVolume = 0.64
        #expect(abs(state.effectiveVoiceGain - 0.64) < 0.001)
        #expect(state.liveVoice == true)

        let reloaded = AppState(store: defaults, memory: MemoryStore(directory: dir))
        #expect(reloaded.voiceMuted == false)
        #expect(abs(reloaded.voiceVolume - 0.64) < 0.001)

        // 5. Per-agent SFX mute suppresses cues for that agent only without silencing other agents.
        var fired: [SoundCueEvent] = []
        state.onSoundCue = { fired.append($0) }
        let priorLevels = ActorAudioPreferencesStore.shared.levels(for: "agent:test-sfx-muted")
        defer { ActorAudioPreferencesStore.shared.setLevels(priorLevels, for: "agent:test-sfx-muted") }
        ActorAudioPreferencesStore.shared.setLevels(
            ActorAudioLevels(voiceMuted: false, voiceVolume: 1.0, sfxMuted: true, sfxVolume: 0.72),
            for: "agent:test-sfx-muted"
        )
        state.triggerSoundCue(.agentFinished, forActorID: "agent:test-sfx-muted")
        #expect(fired.isEmpty)
        state.triggerSoundCue(.agentFinished, forActorID: "agent:test-sfx-unmuted")
        #expect(fired == [.agentFinished])

        // 6. ScreenLookAudioMixerPanel renders cleanly in both light & dark modes.
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let panel = ScreenLookAudioMixerPanel(
                voiceMuted: .constant(false),
                voiceVolume: .constant(0.8),
                sfxMuted: .constant(false),
                sfxVolume: .constant(0.65),
                isSpeakingNow: true,
                onSkipCurrentReply: {}
            )
            .frame(width: 336)
            .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: panel)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width >= 600 && img.height >= 120)
        }
    }

    // MARK: - 5. Phase 1.3: Canonical 11-Event coordinator:event Stream & 6-Surface Consistency

    @MainActor
    @Test func canonicalElevenEventStreamAlignsAllSixSurfacesHeardVoiceVerifiedSpeakerAndRealStopCancel() throws {
        _ = NSApplication.shared
        let state = makeIsolatedState()
        state.status = .connected
        let t0 = Date(timeIntervalSince1970: 1_766_270_000)

        var cancelledTurns: [(String, String)] = []
        state.onCancelCoordinatorTurn = { turnID, reason in
            cancelledTurns.append((turnID, reason))
        }

        // 1. `turn.started` with voice modality + verified speaker aligns ALL 6 surfaces immediately.
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: [
                "event": [
                    "seq": 10,
                    "turn_id": "turn-42",
                    "kind": "turn.started",
                    "payload": [
                        "label": "Thinking…",
                        "prompt": "Check the release pipeline",
                        "modality": "voice",
                        "speaker_name": "Jibran Akhtar",
                        "speaker_verified": true,
                    ],
                ]
            ],
            now: t0
        )

        let s1 = state.sixSurfaceSnapshot
        #expect(s1.menuBarLabel == .thinking)
        #expect(s1.isWorking == true)
        #expect(s1.workingLabel == "Thinking…")
        #expect(s1.activeTurnID == "turn-42")
        #expect(s1.overlayPillState == .thinking)
        #expect(s1.overlayPillLabel == "Thinking…")
        #expect(s1.heardVoiceActive == true)
        #expect(s1.speakerName == "Jibran Akhtar")
        #expect(s1.speakerVerified == true)
        #expect(s1.settingsStatusText == "Thinking…")

        // 2. Stale / replayed `seq <= 10` frame is deterministically dropped.
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: [
                "event": [
                    "seq": 9,
                    "turn_id": "turn-42",
                    "kind": "turn.cancelled",
                    "payload": [:],
                ]
            ],
            now: t0.addingTimeInterval(0.1)
        )
        #expect(state.coordinatorWorkingState.isActive == true)
        #expect(state.activeCoordinatorTurnID == "turn-42")

        // 3. Walk intermediate canonical events (`step.started`, `step.progress`, `tool.call`, `tool.approval_required`,
        // `tool.result`, `text.delta`, `turn.escalated`, `memory.compacted`).
        let transitions: [(UInt64, String, [String: Any], BuddyState, String)] = [
            (11, "step.started", ["step_kind": "tool_batch", "label": "Checking tools…"], .working, "Checking tools…"),
            (12, "step.progress", ["label": "Scanning workspace…"], .working, "Scanning workspace…"),
            (13, "tool.call", ["tool_name": "actors_list", "label": "Checking teammates…"], .working, "Checking teammates…"),
            (14, "tool.approval_required", [:], .working, "Waiting for your approval…"),
            (15, "tool.result", ["label": "Reviewing results…"], .working, "Reviewing results…"),
            (16, "turn.escalated", ["label": "Escalating to frontier…"], .working, "Escalating to frontier…"),
            (17, "text.delta", [:], .working, "Drafting reply…"),
        ]
        for (seq, kind, payload, expectedBuddy, expectedLabel) in transitions {
            state.handleCoordinatorActivityEvent(
                type: "coordinator:event",
                payload: [
                    "event": [
                        "seq": seq,
                        "turn_id": "turn-42",
                        "kind": kind,
                        "payload": payload,
                    ]
                ],
                now: t0.addingTimeInterval(Double(seq - 10) * 0.2)
            )
            let snap = state.sixSurfaceSnapshot
            #expect(snap.menuBarLabel == expectedBuddy, "Menu bar mismatch for \(kind)")
            #expect(snap.workingLabel == expectedLabel, "Working label mismatch for \(kind)")
            #expect(snap.overlayPillState == expectedBuddy, "Overlay pill state mismatch for \(kind)")
            #expect(snap.overlayPillLabel == expectedLabel, "Overlay pill label mismatch for \(kind)")
            #expect(snap.settingsStatusText == expectedLabel, "Settings status mismatch for \(kind)")
            #expect(snap.speakerVerified == true)
        }

        // `memory.compacted` never disrupts the live active step.
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 18, "turn_id": "turn-42", "kind": "memory.compacted", "payload": [:]]],
            now: t0.addingTimeInterval(1.8)
        )
        #expect(state.sixSurfaceSnapshot.workingLabel == "Drafting reply…")

        // 4. Floating Overlay Pill & Popover render cleanly with live step + verified speaker + heard-voice.
        state.overlay.model.visible = true
        let pillRenderer = ImageRenderer(
            content: PillContent(model: state.overlay.model, time: 0.4)
                .padding(8)
                .environment(\.colorScheme, .dark)
        )
        pillRenderer.scale = 2
        let pillImg = try #require(pillRenderer.cgImage, "Floating Overlay Pill must render active coordinator step + verified speaker")
        #expect(pillImg.width > 120 && pillImg.height > 40)

        // 5. Real Stop cancels active `turn-42` via `POST /v1/coordinator/turns/:id/cancel` and returns all 6 surfaces to idle.
        state.stop()
        #expect(cancelledTurns.count == 1)
        #expect(cancelledTurns[0].0 == "turn-42")
        #expect(cancelledTurns[0].1 == "user_stop")
        let afterStop = state.sixSurfaceSnapshot
        #expect(afterStop.isWorking == false)
        #expect(afterStop.activeTurnID == nil)
        #expect(afterStop.overlayPillState == .idle)
        #expect(afterStop.menuBarLabel == .idle)
        #expect(afterStop.heardVoiceActive == false)
        #expect(afterStop.settingsStatusText == "Ready")

        // 6. `turn.completed` records deduplicated reply & clears active turn cleanly.
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: [
                "event": [
                    "seq": 19,
                    "turn_id": "turn-43",
                    "kind": "turn.started",
                    "payload": ["label": "Thinking…"],
                ]
            ],
            now: t0.addingTimeInterval(3.0)
        )
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: [
                "event": [
                    "seq": 20,
                    "turn_id": "turn-43",
                    "kind": "turn.completed",
                    "payload": ["reply": "Release pipeline is green."],
                ]
            ],
            now: t0.addingTimeInterval(3.4)
        )
        #expect(state.sixSurfaceSnapshot.isWorking == false)
        #expect(state.coordinatorMessages.last?.text == "Release pipeline is green.")
    }

    // MARK: - 6. Wave 1B Regression Guards (Typed Chat Voice-OFF, Reopen Dedup, Streaming, Isolation, Silent Ack)

    @MainActor
    @Test func typedChatWhenVoiceIsOffUsesSingleDeskHTTPPathSurfacesErrorsAndNeverDuplicatesOnReopen() async throws {
        let state = makeIsolatedState()
        state.quietSessions = true
        state.status = .off
        state.listening = false
        state.live = false

        var sentRequests: [(URLRequest, [String: Any])] = []
        state.deskEventTransport = { req in
            let bodyObj = (req.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }) ?? [:]
            await MainActor.run {
                sentRequests.append((req, bodyObj))
            }
            let respJSON = #"{"ok":true,"coordinator_dispatched":true,"id":"srv-evt-101"}"#
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(respJSON.utf8), http)
        }

        // Dispatch typed message while voice is completely OFF
        state.ask("Summarize the release status")
        #expect(state.pendingText.isEmpty, "typed chat with voice OFF must NEVER enqueue into pendingText")
        #expect(state.status == .off, "typed chat with voice OFF must NEVER auto-connect voice")
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].text == "Summarize the release status")

        // Wait for async Desk HTTP dispatch to complete
        for _ in 0..<40 where sentRequests.isEmpty {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(sentRequests.count == 1, "must dispatch through ONE deterministic HTTP Desk path")
        #expect((sentRequests[0].1["dispatch_coordinator"] as? Bool) == true)
        #expect(sentRequests[0].0.timeoutInterval == 10.0)
        #expect(state.coordinatorDispatchError == nil)

        // Wait briefly for `reconcilePersistedEventID` main-thread update
        for _ in 0..<20 where state.coordinatorMessages.first?.persistedEventID == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(state.coordinatorMessages.first?.persistedEventID == "srv-evt-101")

        // Simulate closing and reopening popover 90+ seconds later where daemon returns
        // a DIFFERENT server ID and a timestamp shifted forward by 95 seconds.
        let shiftedISO = ISO8601DateFormatter().string(from: Date().addingTimeInterval(95.0))
        state.coordinatorMessagesTransport = { req in
            let payload: [String: Any] = [
                "events": [
                    [
                        "id": "srv-rehydrated-999",
                        "mine": true,
                        "modality": "typed",
                        "text": "Summarize the release status",
                        "partial": false,
                        "ts_iso": shiftedISO,
                    ]
                ]
            ]
            let data = try JSONSerialization.data(withJSONObject: payload)
            let http = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (data, http)
        }
        await state.refreshCoordinatorMessages()
        #expect(state.coordinatorMessages.count == 1, "reopening popover 90+ seconds later must NEVER duplicate user messages")

        // Verify real HTTP error is surfaced cleanly instead of silently failing
        state.deskEventTransport = { req in
            let errJSON = #"{"ok":false,"error":"Coordinator daemon overloaded"}"#
            let http = HTTPURLResponse(url: req.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
            return (Data(errJSON.utf8), http)
        }
        state.ask("Retry check")
        for _ in 0..<40 where state.coordinatorDispatchError == nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(state.coordinatorDispatchError == "Coordinator daemon overloaded")
    }

    @MainActor
    @Test func textDeltaStreamsIntoLivePartialBubbleFinalizesWithoutDupesAndPreservesTokenStability() {
        let state = makeIsolatedState()
        let t0 = Date(timeIntervalSince1970: 1_766_275_000)

        // Token stability check: appending new words never alters already-settled token indices
        let step1 = FluidBlurStreamingText.tokens(from: "All three")
        let step2 = FluidBlurStreamingText.tokens(from: "All three teammates are")
        let step3 = FluidBlurStreamingText.tokens(from: "All three teammates are green now.")
        #expect(step1 == ["All", "three"])
        #expect(Array(step2.prefix(step1.count)) == step1)
        #expect(Array(step3.prefix(step2.count)) == step2)

        // Stream canonical `text.delta` events
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 100, "turn_id": "turn-stream-1", "kind": "turn.started", "payload": ["label": "Thinking…"]]],
            now: t0
        )
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 101, "turn_id": "turn-stream-1", "kind": "text.delta", "payload": ["delta": "All three "]]],
            now: t0.addingTimeInterval(0.1)
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].partial == true)
        #expect(state.coordinatorMessages[0].text == "All three")

        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 102, "turn_id": "turn-stream-1", "kind": "text.delta", "payload": ["delta": "teammates are green now."]]],
            now: t0.addingTimeInterval(0.25)
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].partial == true)
        #expect(state.coordinatorMessages[0].text == "All three teammates are green now.")

        // Finalize on `turn.completed` — upgrades same bubble in place with zero duplication
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 103, "turn_id": "turn-stream-1", "kind": "turn.completed", "payload": ["reply": "All three teammates are green now."]]],
            now: t0.addingTimeInterval(0.4)
        )
        #expect(state.coordinatorMessages.count == 1)
        #expect(state.coordinatorMessages[0].partial == false)
        #expect(state.coordinatorMessages[0].text == "All three teammates are green now.")
        #expect(state.coordinatorWorkingState == .idle)
    }

    @MainActor
    @Test func subagentWorkingOnNeverOverwritesCoordinatorWorkingState() {
        let state = makeIsolatedState()
        let t0 = Date(timeIntervalSince1970: 1_766_276_000)

        // 1. State snapshot containing an Antigravity subagent with a custom name and `working_on`
        //    must NEVER hijack `coordinatorWorkingState` (regression for 9:37 PM "Re-run Rust voice:: tests 50.4s" leak!).
        state.handleCoordinatorActivityEvent(
            type: "state",
            payload: [
                "state": [
                    "actors": [
                        [
                            "id": "agy:subagent-rust-42",
                            "name": "Helium",
                            "provider": "antigravity",
                            "on_call": true,
                            "speaking": false,
                            "working_on": "Re-run Rust voice:: tests",
                        ]
                    ]
                ]
            ],
            now: t0
        )
        #expect(state.coordinatorWorkingState == .idle)

        // 2. Direct `actor:update` from that Antigravity subagent must NOT touch `coordinatorWorkingState`
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: [
                "id": "agy:subagent-rust-42",
                "working_on": "Re-run Rust voice:: tests",
            ],
            now: t0.addingTimeInterval(1.0)
        )
        #expect(state.coordinatorWorkingState == .idle)

        // 3. Explicit `coordinator:local` update DOES update `coordinatorWorkingState`
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: [
                "id": "coordinator:local",
                "working_on": "Checking your request…",
            ],
            now: t0.addingTimeInterval(2.0)
        )
        #expect(state.coordinatorWorkingState == .working(step: "Checking your request…", startedAt: t0.addingTimeInterval(2.0)))

        // 4. Subsequent subagent `actor:update` must NOT overwrite the live Coordinator pill either!
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: [
                "id": "agy:subagent-rust-42",
                "working_on": "Running swift test",
            ],
            now: t0.addingTimeInterval(3.0)
        )
        #expect(state.coordinatorWorkingState == .working(step: "Checking your request…", startedAt: t0.addingTimeInterval(2.0)))
    }

    @MainActor
    @Test func coordinatorSilentAckMarksUserMessageAndShowsQuietReceipt() {
        let state = makeIsolatedState()
        let t0 = Date(timeIntervalSince1970: 1_766_277_000)

        state.recordCoordinatorMessage(
            id: "u-quiet-1",
            role: "user",
            text: "Hold on one second, talking to Sarah",
            partial: false,
            modality: "voice",
            timestamp: t0
        )
        state.beginCoordinatorThinking(label: "Listening…", prompt: nil, now: t0)

        state.handleCoordinatorActivityEvent(
            type: "coordinator:silent_ack",
            payload: ["reason": "stay_quiet"],
            now: t0.addingTimeInterval(0.3)
        )
        #expect(state.coordinatorWorkingState == .idle)
        #expect(state.silentAckActive == true)
        #expect(state.coordinatorMessages.last?.stayedQuiet == true)

        // `stay_quiet` event variant also marks cleanly
        state.recordCoordinatorMessage(
            id: "u-quiet-2",
            role: "user",
            text: "Okay let me grab coffee",
            partial: false,
            modality: "voice",
            timestamp: t0.addingTimeInterval(2.0)
        )
        state.handleCoordinatorActivityEvent(
            type: "coordinator:event",
            payload: ["event": ["seq": 50, "turn_id": "turn-quiet", "kind": "stay_quiet", "payload": [:]]],
            now: t0.addingTimeInterval(2.4)
        )
        #expect(state.coordinatorMessages.last?.stayedQuiet == true)
        #expect(state.silentAckActive == true)
    }
}
