import AppKit
import AVFoundation
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

@Suite(.serialized)
struct CoordinatorActivityAndSoundCuesTests {

    @MainActor private func makeIsolatedState() -> AppState {
        let suiteName = "ai.xdive.test.coord-sound.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return AppState(store: defaults)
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

        // 2. Service WS / `refreshCoordinatorMessages` arrives 2.1s later with a DIFFERENT server ID and extra whitespace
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

    // MARK: - 2. Peer Activity Hydration (zero embedded Coordinator working state)

    @MainActor
    @Test func serviceStateHydratesActorsEvenWhenSpeakingFieldIsOmittedAndTracksVerifiedSpeaker() throws {
        let state = makeIsolatedState()
        // Regression guard: real service listener rows (e.g. `t3-neon-5bab9ceb#neon`) previously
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

    /// What an AI says stands beside its cursor. Only what you wouldn't see there comes in the corner, and once.
    @MainActor
    @Test func aLineIsShownInOnePlace() async throws {
        let state = makeIsolatedState()
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }  // no service is asked who is here
        state.actors = [ActorSeen(id: "mcp_rust_1_2", name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "codex", on_call: true, lifecycle: "active")]
        var corner: [String] = []
        state.onPeerMessageToast = { _, name, _, _, _, _, words in corner.append("\(name): \(words)") }
        for (id, name, words) in [("mcp_rust_1_2", "Juno", "Hi Sam!"), ("person:kai", "Kai", "Hello")] {
            let line: [String: Any] = ["id": "say:\(name)", "mine": false, "actor_id": id, "speaker_id": id, "speaker_name": name, "text": words, "modality": "voice", "partial": false]
            state.handleCoordinatorActivityEvent(type: "desk:event", payload: ["event": line])
        }
        for _ in 0 ..< 400 where corner.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        #expect(corner == ["Kai: Hello"])
    }

    /// Two AIs can have one name. What one says over an earlier connection of its chat stands at its own cursor, and what neither of them said at nobody's.
    @MainActor
    @Test func ofTwoWithOneNameTheOneWhoSaidItIsMeant() async throws {
        let state = makeIsolatedState(), cursors = state.overlay.cursors, screen = CGRect(x: 0, y: 0, width: 1470, height: 956)
        state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }  // no service is asked who is here
        cursors.saw(CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: []), now: BuddyModel.now)
        state.actors = ["b": ["b1"], "a": ["a2", "a1"]].sorted { $0.key > $1.key }.map { chat, connections in
            ActorSeen(id: connections[0], name: "Juno", voice: nil, working_on: nil, speaking: false, provider: "gemini", on_call: true, canonicalKey: "session:\(chat)", lifecycle: "active", sessionId: chat, connections: connections)
        }
        var corner: [String] = []
        state.onPeerMessageToast = { _, _, _, _, _, _, words in corner.append(words) }
        for (id, words) in [("a1", "From a"), ("b1", "From b"), ("c1", "From somebody else")] {
            state.handleCoordinatorActivityEvent(type: "desk:event", payload: ["event": ["id": words, "mine": false, "speaker_id": id, "speaker_name": "Juno", "text": words, "modality": "voice", "partial": false]])
        }
        for _ in 0 ..< 400 where corner.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        cursors.step(pointer: .zero, now: BuddyModel.now)
        #expect(corner == ["From somebody else"])
        #expect(Dictionary(uniqueKeysWithValues: cursors.shown.map { ($0.actor.id, $0.says) }) == ["a2": "From a", "b1": "From b"])
    }

    // MARK: - 3. Sound Context Gating, Drop-In Files & Custom Pack Discovery (answered by the shared player, no sound made)

    @MainActor @Test func theBrushFollowsThePlayerAndLeavesTheMicrophoneClear() throws {
        let suite = "ai.xdive.test.brush.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defaults.set(["voice.sent": "off"], forKey: "soundCues.eventRuleOverrides")
        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: dir)
        engine.checkOnly = true
        engine.volume = 0.63
        func level(held: Bool = false, listening: Bool = false, live: Bool = false, headphones: Bool = false) -> Double {
            engine.brushLoudness(held: held, listening: listening, live: live, headphones: headphones)
        }
        #expect(engine.effectiveRule(for: .voiceSent) == .off)
        #expect(engine.ruleSelection(for: .drawingBrush) == .explicit(.always))
        #expect(level() == 0.63)
        #expect(level(held: true, headphones: true) == 0)
        #expect(level() == 0.63)
        #expect(level(listening: true) == 0)
        #expect(level(listening: true, headphones: true) == 0.63)
        #expect(level(live: true, headphones: true) == 0)
        #expect(level() == 0.63)
        engine.headphonesOnly = true
        #expect(level() == 0)
        #expect(level(headphones: true) == 0.63)
        engine.headphonesOnly = false
        #expect(level() == 0.63)
        engine.enabled = false
        #expect(level() == 0)
        engine.enabled = true
        #expect(level() == 0.63)
        engine.volume = 0
        #expect(level() == 0)
        engine.volume = 0.45
        #expect(level() == 0.45)
        engine.packID = "silent"
        #expect(level() == 0)
        engine.packID = "retro-synth"
        #expect(level() == 0.45)
        engine.context = SoundCueContext(dndActive: true)
        #expect(level() == 0)
        engine.context = SoundCueContext(deskWindowVisible: true)
        #expect(level() == 0.45)
        engine.setRuleSelection(.explicit(.off), for: .drawingBrush)
        #expect(level() == 0)
        #expect(engine.preview(.drawingBrush))
        let path = try #require(answeredFile(engine.lastAnswer))
        #expect(path.hasSuffix("/crisp-glass/drawing.brush.wav"))
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        #expect(file.processingFormat.sampleRate == 48000 && file.length == 33600)
        engine.resetEvent(.drawingBrush)
        #expect(level() == 0.45)
        engine.setRuleSelection(.inheritGlobal, for: .drawingBrush)
        #expect(level() == 0)
        engine.context = SoundCueContext()
        #expect(level() == 0.45)
        let again = SoundFeedbackEngine(defaults: defaults, userSoundsDir: dir)
        #expect(again.ruleSelection(for: .drawingBrush) == .inheritGlobal)
    }

    @MainActor @Test func aStrokeAlreadyUnderWayHearsChangesAndTheEndOfASnooze() async throws {
        let state = makeIsolatedState()
        let engine = SoundFeedbackEngine(defaults: state.defaults, userSoundsDir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        engine.volume = 0.42
        var heard: [Double] = []
        let store = ChimesAndSchedulesStore(fileURL: engine.userSoundsDir.appendingPathComponent("hours.json"))
        var now = Calendar.current.startOfDay(for: Date()).addingTimeInterval(12 * 3600)
        let watch = engine.followBrush(held: state.overlay.hand.$isHeld, listening: state.$listening, live: state.$live,
                                       inRoom: state.$isHeardInRoom, schedules: store, now: { now }) { heard.append($0) }
        defer { watch.cancel() }
        func expectNext(_ value: Double) async throws {
            for _ in 0..<300 where heard.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(heard.first == value)
            if !heard.isEmpty { heard.removeFirst() }
        }
        try await expectNext(0.42)
        state.overlay.hand.hold()
        try await expectNext(0)
        state.overlay.hand.drop()
        try await expectNext(0.42)
        state.live = true
        try await expectNext(0)
        state.live = false
        try await expectNext(0.42)
        state.isHeardInRoom = true
        try await expectNext(0)
        state.isHeardInRoom = false
        try await expectNext(0.42)
        state.isHeardInRoom = true
        try await expectNext(0)
        state.live = true
        state.isHeardInRoom = false
        state.live = false
        try await expectNext(0.42)
        let hour = Calendar.current.component(.hour, from: now)
        let quiet = AvailabilityScheduleWindow(label: "Quiet", days: ["mon", "tue", "wed", "thu", "fri", "sat", "sun"],
                                               start_hhmm: "\(hour):00", end_hhmm: "\(hour + 1):00")
        store.schedules = [quiet]
        try await expectNext(0)
        engine.context = SoundCueContext(popoverIsOpen: true)
        engine.volume = 0.35
        try await Task.sleep(for: .milliseconds(50))
        #expect(heard.isEmpty)
        now.addTimeInterval(3600)
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        try await expectNext(0.35)
        engine.context = SoundCueContext(dndActive: true)
        engine.volume = 0.42
        try await expectNext(0.42)
        now.addTimeInterval(-3600)
        NotificationCenter.default.post(name: .NSSystemClockDidChange, object: nil)
        try await expectNext(0)
        store.schedules = []
        try await expectNext(0.42)
        engine.setRuleSelection(.explicit(.off), for: .drawingBrush)
        try await expectNext(0)
        engine.resetEvent(.drawingBrush)
        try await expectNext(0.42)
        engine.volume = 0.23
        try await expectNext(0.23)
        engine.snooze(for: 0.2)
        try await expectNext(0)
        try await expectNext(0.23)
    }

    @MainActor @Test func quietHoursStartAndEndWithoutAnotherSound() async throws {
        let state = makeIsolatedState()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = ChimesAndSchedulesStore(fileURL: dir.appendingPathComponent("hours.json"))
        let engine = SoundFeedbackEngine(defaults: state.defaults, userSoundsDir: dir)
        engine.volume = 0.5
        let noon = try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date()))
        store.schedules = [AvailabilityScheduleWindow(label: "Quiet", days: ["sun", "mon", "tue", "wed", "thu", "fri", "sat"],
                                                       start_hhmm: "12:00", end_hhmm: "13:00")]
        for (boundary, levels) in [(noon, [0.5, 0.0]), (noon.addingTimeInterval(3600), [0.0, 0.5])] {
            let start = Date()
            var heard: [Double] = []
            let watch = engine.followBrush(held: state.overlay.hand.$isHeld, listening: state.$listening, live: state.$live,
                                           inRoom: state.$isHeardInRoom, schedules: store,
                                           now: { boundary.addingTimeInterval(Date().timeIntervalSince(start) - 0.3) }) { heard.append($0) }
            defer { watch.cancel() }
            for _ in 0..<300 where heard.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
            #expect(heard == levels)
        }
    }

    @MainActor
    @Test func soundCueContextGatingHonorsChatOpenChatClosedAlwaysAndOff() throws {
        let suiteName = "ai.xdive.test.soundcues.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let player = SoundFeedbackEngine(defaults: defaults, userSoundsDir: tempRoot)
        player.checkOnly = true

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
        player.packID = SoundFeedbackEngine.silentPackID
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

        // Created sound files: a real WAV, so the shared player can read it.
        let packManifest = #"{"id":"arcade-custom","label":"Arcade Custom","description":"My custom pack"}"#
        try packManifest.write(to: customPackDir.appendingPathComponent("pack.json"), atomically: true, encoding: .utf8)
        let packCueURL = customPackDir.appendingPathComponent("coordinator.reply.wav")
        try writeSilentWAV(to: packCueURL)

        let player = SoundFeedbackEngine(defaults: defaults, userSoundsDir: tempRoot)
        player.checkOnly = true
        #expect(player.availablePacks.contains(where: { $0.id == "user:arcade-custom" && $0.label == "Arcade Custom" }))

        // Select custom pack -> the pack's file is the sound
        player.packID = "user:arcade-custom"
        _ = player.preview(.coordinatorReply)
        #expect(answeredFile(player.lastAnswer) == packCueURL.path)

        // Drop-in override in ~/.xdive/sounds/coordinator.reply.wav takes precedence over pack
        let dropInURL = tempRoot.appendingPathComponent("coordinator.reply.wav")
        try writeSilentWAV(to: dropInURL)
        _ = player.preview(.coordinatorReply)
        #expect(answeredFile(player.lastAnswer) == dropInURL.path)

        // Explicit NSOpenPanel chosen file takes highest precedence
        let explicitURL = tempRoot.appendingPathComponent("my-chosen-chime.wav")
        try writeSilentWAV(to: explicitURL)
        player.setCustomFile(explicitURL, for: .coordinatorReply)
        _ = player.preview(.coordinatorReply)
        #expect(answeredFile(player.lastAnswer) == explicitURL.path)

        // Reset restores default rule and clears explicit custom file
        player.resetEvent(.coordinatorReply)
        #expect(player.customEventFiles[SoundCueEvent.coordinatorReply.rawValue] == nil)
        _ = player.preview(.coordinatorReply)
        #expect(answeredFile(player.lastAnswer) == dropInURL.path)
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

        let suiteName = "ai.xdive.test.builtinpacks.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let emptyUserDir = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)

        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: emptyUserDir, catalogURL: catalogURL)
        engine.checkOnly = true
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
                _ = engine.preview(event)
                if let file = answeredFile(engine.lastAnswer) {
                    #expect(file.contains("/sound-packs/\(packID)/"))
                    #expect(FileManager.default.fileExists(atPath: file))
                } else {
                    Issue.record("Expected built-in pack WAV for \(packID)/\(event.rawValue), got \(String(describing: engine.lastAnswer))")
                }
            }
        }
    }

    @MainActor
    @Test func openDataCustomEventAndDndGatingWorkWithoutRecompilation() throws {
        let suiteName = "ai.xdive.test.opendata.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suiteName)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Drop a brand-new custom event WAV (`custom.deploy_green.wav`) not hardcoded in any enum
        let dropInURL = tempRoot.appendingPathComponent("custom.deploy_green.wav")
        try writeSilentWAV(to: dropInURL)

        let customEvent = SoundCueEventID("custom.deploy_green")
        let engine = SoundFeedbackEngine(defaults: defaults, userSoundsDir: tempRoot)
        engine.checkOnly = true

        // Resolves the custom drop-in file immediately without any enum case
        _ = engine.preview(customEvent)
        #expect(answeredFile(engine.lastAnswer) == dropInURL.path)

        // Honors global `when_chat_closed` AND respects DND schedule suppression
        let closedCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: false, dndActive: false)
        let openCtx = SoundCueContext(popoverIsOpen: true, coordinatorChatExpanded: true, deskWindowVisible: false, appIsActive: true, dndActive: false)
        let dndCtx = SoundCueContext(popoverIsOpen: false, coordinatorChatExpanded: false, deskWindowVisible: false, appIsActive: false, dndActive: true)

        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: closedCtx) == true)
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: openCtx) == false)
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: dndCtx) == false)

        // The screen's words decide: "always" plays with chat open, and still stops in do-not-disturb
        engine.globalPlayRule = .always
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: openCtx) == true)
        #expect(engine.trigger(eventID: "custom.deploy_green", contextOverride: dndCtx) == false)
    }

    // MARK: - 4. Separate Mic Mute vs AI Voice+SFX Mixer & Non-Jargon Live Tooltip (Phase 2.4)

    @MainActor
    @Test func aMuteThatDidNotReachTheServiceSaysSoAndGoesBack() async throws {
        let suite = "ai.xdive.test.failed-mute"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        let bot = ActorSeen(id: "agent:test-failed-mute", name: "Bo", voice: nil, working_on: nil, speaking: false)
        state.toggleMute(for: bot)
        #expect(state.mutedActorIDs.contains(bot.id))
        // A test's state cannot reach the service. The answer can take a while on a busy Mac.
        for _ in 0..<500 where state.openInToast == nil { try await Task.sleep(for: .milliseconds(20)) }
        #expect(!state.mutedActorIDs.contains(bot.id))
        #expect(state.openInToast == "Couldn't mute Bo. Try again.")

        final class Sent: @unchecked Sendable { var count = 0 }
        let asked = Sent()
        state.controlSocketSend = { _, _, _ in asked.count += 1; return ["ok": true] }
        state.showOpenInToast(nil)
        state.toggleMute(for: bot)
        for _ in 0..<500 where asked.count == 0 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(state.mutedActorIDs.contains(bot.id) && state.openInToast == nil)
    }

    @MainActor
    @Test func micMuteSpeakerMixerSeparationAndNonJargonLiveTooltipWorkCleanly() async throws {
        let suiteName = "ai.xdive.test.audio-mixer.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let state = AppState(store: defaults)
        state.voiceOn = true
        state.liveDetail = "rust-onnx-splash · 1 fps"

        // 1. Live tooltip NEVER exposes raw internal engine jargon like `rust-onnx-splash · 1 fps`.
        let onTip = PopoverView.liveButtonTooltip(isLiveOn: true)
        let offTip = PopoverView.liveButtonTooltip(isLiveOn: false)
        #expect(onTip == "Live is on. Click to stop.")
        #expect(offTip == "Talk live while xdive watches and acts")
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

        let reloaded = AppState(store: defaults)
        #expect(reloaded.voiceMuted == false)
        #expect(abs(reloaded.voiceVolume - 0.64) < 0.001)

        // 5. Per-agent SFX mute suppresses cues for that agent only without silencing other agents.
        var fired: [SoundCueEvent] = []
        state.onSoundCue = { fired.append($0) }
        var sent: [[String: Any]] = []
        state.controlSocketSend = { _, payload, _ in sent.append(payload); return ["ok": true] }
        for volume in [0.9, 0.3, 0.5] { state.voiceVolume = volume }  // one drag: only its end is sent
        try await Task.sleep(for: .milliseconds(200))
        #expect(sent.map { $0["op"] as? String } == ["voice_volume_set"])
        #expect(sent.first?["volume"] as? Double == 0.5)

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
                speaker: "Ada"
            )
            .frame(width: 336)
            .environment(\.colorScheme, scheme)

            let renderer = ImageRenderer(content: panel)
            renderer.scale = 2.0
            let img = try #require(renderer.cgImage)
            #expect(img.width >= 600 && img.height >= 120)
        }
    }

    @MainActor
    @Test func fluidBlurStreamingTokensPreserveStability() {
        let step1 = FluidBlurStreamingText.tokens(from: "All three")
        let step2 = FluidBlurStreamingText.tokens(from: "All three peers are")
        let step3 = FluidBlurStreamingText.tokens(from: "All three peers are green now.")
        #expect(step1 == ["All", "three"])
        #expect(Array(step2.prefix(step1.count)) == step1)
        #expect(Array(step3.prefix(step2.count)) == step2)
    }

    @MainActor
    @Test func actorUpdateFiresAgentFinishedWithoutHijackingRoomState() {
        let state = makeIsolatedState()
        var chimed: [SoundCueEvent] = []
        state.onSoundCue = { chimed.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_766_276_000)

        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: ["id": "worker:codex", "working_on": "Compiling release"],
            now: t0
        )
        state.handleCoordinatorActivityEvent(
            type: "actor:update",
            payload: ["id": "worker:codex", "working_on": ""],
            now: t0.addingTimeInterval(0.4)
        )
        #expect(chimed.contains(.agentFinished))
    }
}


/// The file a checked answer would play, or nil when it is held or made up.
private func answeredFile(_ answer: SoundAnswer?) -> String? {
    if case .wouldPlay(_, let file, _)? = answer { return file }
    return nil
}

/// A silent, valid WAV file, to stand in for a sound the person put in their folder.
private func writeSilentWAV(to url: URL) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 2_400)!
    buffer.frameLength = 2_400
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    do {
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
