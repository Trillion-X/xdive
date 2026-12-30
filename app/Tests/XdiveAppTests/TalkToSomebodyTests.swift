import AppKit
import SwiftUI
import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Click an AI, talk, and see that it has your words. What the panel draws for it is in `AIListScreenTests`.
@MainActor @Suite struct TalkToSomebodyTests {
    private final class StillMic: MicrophoneStreaming {
        struct Broken: Error {}
        var onChunk: ((Data) -> Void)?
        var onLevel: ((Double) -> Void)?
        var deviceID: UInt32?
        var opens = true
        var isOpen = false
        func start() throws {
            guard opens else { throw Broken() }
            isOpen = true
        }
        func stop() { isOpen = false }
    }

    private struct TalkingRoom: RoomVideoRoomTransport {
        private let member = ["actor_id": "guest", "acl_mode": "draw", "session_id": "visit-1"]

        func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
            path.hasSuffix("/join") ? ["peer": member] : [:]
        }

        func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                        onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
            onOpen()
            onEvent("room.snapshot", ["peers": [member]])
            try await Task.sleep(for: .seconds(3600))
        }
    }

    private final class Desk {
        let state: AppState
        let mic = StillMic()
        var sent: [Envelope] = []
        var cues: [SoundCueEvent] = []
        var now = 100.0
        var microphone = InputReadiness.Microphone.allowed, screen = true
        private let suite = "ai.xdive.test.talk-to-somebody.\(UUID().uuidString)"
        private let store: UserDefaults

        @MainActor init(_ modes: [TalkMode]) {
            _ = NSApplication.shared
            store = UserDefaults(suiteName: suite)!
            state = AppState(store: store, mic: mic)
            state.keyIsSaved = { _ in true }
            state.consent = Disclosure.Consent(accepted: Set(state.recipients))
            state.startAudioWatch = { _ in {} }
            state.decisionsTransport = { _ in throw URLError(.cannotConnectToHost) }
            state.controlSocketSend = { _, _, _ in ["ok": true] }
            state.readPermissions = { [weak self] in
                .init(screenRecording: self?.screen ?? true, accessibility: self?.screen ?? true, microphone: self?.microphone ?? .allowed)
            }
            state.recordReadiness = { _ in }
            state.schedulePermissionCheck = { _ in }
            state.overlay.opensWindows = false
            state.isReplayedInput = { false }  // other tests run beside these, and there an AI may be pressing
            state.talkModes = modes
            state.onSoundCue = { [weak self] in self?.cues.append($0) }
            state.audioClock = { [weak self] in self?.now ?? 0 }
            state.actors = [("ada", "Ada"), ("kai", "Kai"), ("juno", "Juno")].map {
                ActorSeen(id: $0.0, name: $0.1, voice: nil, working_on: nil, speaking: false, provider: "anthropic", on_call: true)
            }
            connects()
        }
        deinit { store.removePersistentDomain(forName: suite) }

        @MainActor func connects() {
            let session = ClientSession(config: SessionConfig(), overlay: state.overlay)
            state.session = session
            state.wire(session)
            session.connection.sentTap = { [weak self] in self?.sent.append($0) }
            session.events.connected(SessionCreated(session: UUID().uuidString))
            session.handle(Envelope(type: EventType.micState, ts: 0, data: ["state": .string("open"), "how": .string("session.create")]))
        }

        @MainActor func joinFriendsRoom() async throws -> RoomVideoSender {
            let room = RoomVideoSender(room: TalkingRoom())
            let share = LiveSurfaceShareController(
                appState: state, guestRoom: room, mayHearMe: { true },
                transport: { _ in [:] }, defaults: store, openURL: { _ in false }
            )
            state.surfaceShare = share
            let key = String(repeating: "A", count: 43)
            share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(key)"
            try #require(share.joinSharedScreen())
            for _ in 0..<200 where !room.ready { try await Task.sleep(for: .milliseconds(25)) }
            try #require(room.ready)
            return room
        }

        // What the service says.
        @MainActor func takes(_ row: String, ready: Bool = true) {
            state.handleRawSessionEnvelope(Envelope(type: "audio.mode.updated", ts: 0, data: ["mode": .string(row), "ready": .bool(ready)]))
        }
        @MainActor func hears(_ words: String, isAll: Bool = false) {
            state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 0, data: ["role": "user", "text": .string(words), "partial": .bool(!isAll), "final": .bool(isAll)]))
        }
        @MainActor func hasWhatYouSaid(_ words: String) {
            state.handleRawSessionEnvelope(Envelope(type: "input.audio.heard", ts: 0, data: ["text": .string(words)]))
        }
        @MainActor func thoughtIsOver() { state.session?.handle(Envelope(type: EventType.inputAudioEnded, ts: 0, data: [:])) }
        @MainActor func label(_ label: String) {
            state.session?.handle(Envelope(type: EventType.labelUpdated, ts: 0, data: ["label": .string(label)]))
        }
        @MainActor func stops(_ data: JSONValue) { state.session?.handle(Envelope(type: EventType.liveState, ts: 0, data: data)) }
        @MainActor func delivers(_ words: String, to targets: [String], error: String? = nil) {
            state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: [
                "text": words, "modality": "voice", "targets": targets, "target_count": targets.count,
                "delivered": !targets.isEmpty && error == nil, "error": error as Any? ?? NSNull(),
            ])
        }

        /// The service has heard a name.
        @MainActor func tells(_ news: String, _ ids: [String], ago: Int = 0) { state.handleCoordinatorActivityEvent(type: news, payload: ["actor_ids": ids, "ago_ms": ago]) }

        var types: [String] { sent.map(\.type) }
        /// The modes the app asked for.
        var modes: [String] { sent.filter { $0.type == "audio.mode.set" }.compactMap { $0.data["mode"]?.string } }
        var isListening: Bool { state.live && mic.isOpen }
        /// Its end comes after `live.stop`, because that drops whatever still waits.
        var lastWordsAreSafe: Bool {
            guard let stop = types.lastIndex(of: EventType.liveStop) else { return false }
            return types[stop...].filter { $0 == EventType.inputAudioEnd }.count == 1 && !types[..<stop].contains(EventType.inputAudioEnd)
        }
    }

    private static let hold = TalkMode(id: "hold", name: "Hold to talk", starts: [.keyDown], stops: [.keyUp])
    private static let always = TalkMode(id: "always", name: "Always listening", starts: [.connected, .keyDown, .woke], stops: [.keyDown],
                                         end_on_silence_ms: 800, keeps_listening: true, default: true)

    private func desk(_ mode: TalkMode? = nil, clicked ids: [String] = ["ada"]) -> Desk {
        let desk = Desk([mode ?? Self.hold])
        if !ids.isEmpty { desk.state.talk(with: ids) }
        return desk
    }

    @Test func aNewRecipientDropsEvenUnfinishedAndQueuedSpeech() {
        for begin in [{ $0.startListening() }, { $0.startTurnDictation() }, { $0.setLive(true) }] as [(AppState) -> Void] {
            let desk = desk(clicked: [])
            let state = desk.state
            state.showDisclosure = {}
            begin(state)
            #expect(desk.mic.isOpen)
            let late = desk.mic.onChunk
            late?(Data([1, 2]))
            state.session?.events.connected(SessionCreated(session: "new", goes_to: ["voice": "Another company"]))
            late?(Data([3, 4]))
            #expect(!desk.mic.isOpen && !state.listening && !state.live)
            #expect(state.voiceCaptureMode == .idle && state.needsDisclosure)
            #expect(!state.recovery.open && state.recovery.snapshot().isEmpty)
            state.consent.accept(state.recipients)
            desk.connects()
            #expect(!desk.types.contains(EventType.inputAudioEnd))
        }
    }

    @Test func liveUsesTheDisclosedAdapterOnStartAndReconnect() throws {
        let desk = desk(clicked: [])
        let created = try JSONDecoder().decode(SessionCreated.self, from: Data(#"{"session":"one","voice_local":true,"live_adapter":"picked"}"#.utf8))
        desk.state.session?.events.connected(created)
        desk.state.setLive(true)
        desk.state.session?.events.connected(created)
        let starts = desk.sent.filter { $0.type == EventType.liveStart }
        #expect(starts.count == 2 && starts.allSatisfy { $0.data["provider"]?.string == "picked" })
    }

    // MARK: The click

    @Test func rapidPicksSendOnlyTheNewestWaitingAudience() async throws {
        let desk = desk(clicked: [])
        let state = desk.state
        @MainActor final class Picks {
            var started = [[String]](), finished = [[String]]()
            var release: CheckedContinuation<Void, Never>?
            func send(_ ids: [String]) async {
                started.append(ids)
                if ids == ["first"] { await withCheckedContinuation { release = $0 } }
                finished.append(ids)
            }
        }
        let picks = Picks()
        state.controlSocketSend = { _, request, _ in
            if let ids = request["targeted_actor_ids"] as? [String] { await picks.send(ids) }
            return ["ok": true]
        }
        PopoverView(state: state).syncTargetedActorsToBrain(["first"])
        for _ in 0..<200 where picks.release == nil { try await Task.sleep(for: .milliseconds(5)) }
        let first = try #require(picks.release)
        let panel = PopoverView(state: state)
        panel.syncTargetedActorsToBrain(["middle"])
        panel.syncTargetedActorsToBrain([])
        try await Task.sleep(for: .milliseconds(50))
        #expect(picks.started == [["first"]])
        first.resume()
        for _ in 0..<200 where picks.finished.count < 2 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(picks.finished == [["first"], []])
    }

    @Test func aClickOpensTheMicrophoneAndTheServiceDecidesTheRest() {
        let desk = desk()
        #expect(desk.isListening && desk.modes == ["live"] && desk.types.contains(EventType.liveStart))
        #expect(desk.state.voiceCaptureMode == .turnTalk, "nobody is thrown out before the service has spoken")
        for (row, mode) in [("turn_talk", .turnTalk), ("live_duplex", .liveDuplex), ("turn_talk", .turnTalk), ("new", .turnTalk)] as [(String, VoiceCaptureMode)] {
            desk.takes(row)
            #expect(desk.state.voiceCaptureMode == mode && desk.isListening, "\(row)")
        }
        desk.state.setLive(false)
        desk.takes("live_duplex")
        #expect(desk.state.voiceCaptureMode == .idle && !desk.mic.isOpen, "Live is off, so it changes nothing")
    }

    /// Whoever was picked when xDive closed is picked when it opens again. The first press let them go, and nobody heard a word.
    @Test func aPressOnSomebodyWhoIsPickedOpensAClosedMicrophone() {
        let desk = desk(clicked: []), list = desk.state.aiList
        func press() {
            list.press(ai: "ai:ada", opens: desk.state.aPressOpensTheMicrophone)
            desk.state.talk(with: list.picked.isEmpty ? [] : ["ada"])
        }
        list.hears(["ai:ada"])
        press()
        #expect(list.picked == ["ai:ada"] && desk.isListening, "the first press after xDive opened")
        press()
        #expect(list.picked.isEmpty && !desk.mic.isOpen, "the next one lets her go")
        press()
        desk.state.setLive(false)
        press()
        #expect(list.picked == ["ai:ada"] && desk.isListening, "it was closed with Stop, and she was still picked")
        press()
        desk.microphone = .denied
        press()
        #expect(list.picked == ["ai:ada"] && !desk.mic.isOpen, "it may not open")
        press()
        #expect(list.picked.isEmpty, "and that keeps nobody picked for good")
        desk.microphone = .allowed
        desk.state.isReplayedInput = { true }
        #expect(!desk.state.aPressOpensTheMicrophone, "an AI's press opens nothing")
    }

    /// "xDive can't listen until you turn on Screen Recording", it told somebody who only wanted to say hello to one of their AIs.
    @Test func talkingToAnAITakesAMicrophoneAndNothingElse() {
        let ways: [(String, (AppState) -> Void)] = [
            ("a face", { $0.talk(with: ["ada"]) }), ("Live", { $0.setLive(true) }), ("the keys", { $0.startListening() }), ("the message box", { $0.startTurnDictation() }),
        ]
        for (way, talks) in ways {
            for staysHere in [true, false] {
                let desk = desk(clicked: [])
                desk.screen = false
                if staysHere { desk.state.brainReportsVoiceLocal = true } else { desk.state.aiList.press(ai: "ai:ada") }
                talks(desk.state)
                #expect(desk.mic.isOpen && desk.state.peerDispatchError == nil && !desk.state.answerIsProblem, "\(way), the voice stays here: \(staysHere)")
            }
        }
        let own = desk(clicked: [])
        own.screen = false
        own.state.setLive(true)
        #expect(!own.mic.isOpen && own.state.peerDispatchError?.contains("Screen Recording") == true, "xdive's own AI works on the screen")
    }

    /// On a new Mac nothing hears yet, and nobody would have found that in Settings.
    @Test func openingTheMicrophoneFetchesWhatHearsThem() async throws {
        let desk = desk(clicked: []), tool = FileManager.default.temporaryDirectory.appendingPathComponent("ears-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tool) }
        try "#!/bin/sh\necho 'parakeet:v3:speech to text 700000000'\n".write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        desk.state.speech.tool = { (tool.path, $0) }
        desk.state.speech.internet = { tell in DispatchQueue.main.async { tell(.somebodysPhone) }; return NSObject() }
        desk.state.speech.mayFetch = true
        try? await Task.sleep(nanoseconds: 100_000_000)
        #expect(desk.state.hearsSoon == nil, "nobody wants to talk yet")
        desk.state.talk(with: ["ada"])
        for _ in 0..<250 where desk.state.hearsSoon == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        #expect(desk.mic.isOpen && desk.state.hearsSoon == "To hear you, xdive needs Wi-Fi once. Or type…")
    }

    @Test func itKnowsWhenTheServiceIsStillGettingReadyToHear() {
        let desk = desk()
        #expect(!desk.state.getsReadyToHear)
        for ready in [false, true] {
            desk.takes("turn_talk", ready: ready)
            #expect(desk.state.getsReadyToHear == !ready && desk.isListening)
        }
    }

    @Test func nobodyChosenClosesItAndSeveralChangeNothing() {
        let one = desk()
        one.state.talk(with: ["ada", "kai"])
        #expect(one.isListening && one.modes == ["live"])
        let group = desk(clicked: [])
        group.state.talk(with: ["kai"], pressedAFace: false)
        #expect(!group.isListening && group.modes.isEmpty, "a group only chooses, also when just one AI is in it")
        one.state.talk(with: ["kai"])
        #expect(one.isListening && one.modes == ["live"], "it is on already")
        one.state.talk(with: [])
        #expect(!one.state.live && !one.mic.isOpen && one.state.voiceCaptureMode == .idle)

        let two = desk(clicked: ["ada", "kai"])
        #expect(!two.state.live && !two.mic.isOpen && two.modes.isEmpty && !two.types.contains(EventType.liveStart))
        #expect(!two.state.voiceOn)
        two.state.setLive(true)
        #expect(two.isListening && two.state.voiceCaptureMode == .turnTalk, "the Live button opens it for several")
        #expect(two.state.voiceOn, "and whoever never said otherwise hears the answers")

        let both = desk()
        both.takes("live_duplex")
        both.state.talk(with: [])
        #expect(!both.state.live && !both.mic.isOpen, "a second click closes it in the other mode too")
    }

    @Test func anOldProblemGoesAway() {
        let desk = desk(clicked: [])
        desk.state.peerDispatchError = "Kai disconnected."
        desk.state.talk(with: ["ada"])
        #expect(desk.state.peerDispatchError == nil && desk.isListening)
    }

    @Test func whoeverTurnedItOffTurnsItOnAgain() {
        let off = "You turned the microphone off, so nobody hears you."
        for mode in [Self.hold, Self.always] {
            for turnsOff in [{ $0.setMicMuted(true) }, { $0.session?.onMicState?(true) }] as [(AppState) -> Void] {
                let desk = desk(mode, clicked: [])
                turnsOff(desk.state)
                desk.state.cancelListening()
                let muted = desk.state.isMicMuted
                desk.state.talk(with: ["ada"])
                #expect(!desk.state.live && !desk.mic.isOpen && desk.state.isMicMuted == muted && desk.state.listeningOff)
                #expect(desk.state.peerDispatchError == off)
                desk.state.turnMicrophoneOn()
                #expect(desk.isListening && !desk.state.isMicMuted && !desk.state.listeningOff && desk.state.peerDispatchError == nil)
            }
        }
        let talks = desk()
        talks.state.setMicMuted(true)
        talks.state.talk(with: ["kai"])
        #expect(talks.state.live && talks.state.isMicMuted && talks.state.peerDispatchError == off)
        talks.state.turnMicrophoneOn()
        #expect(talks.isListening && !talks.state.isMicMuted && talks.state.peerDispatchError == nil)
    }

    /// A gesture closes the microphone, and the words they've set for it open it again: only this Mac listens for those. When they mute it
    /// themselves, nothing listens, whatever a gesture does then.
    @Test func afterAGestureTheirOwnWordsOpenTheMicrophoneAgain() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-pause-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        for (words, theyMute, closes) in [("wake up", false, "pause_mic"), ("wake up", false, "call_mic"), ("", false, "pause_mic"), ("wake up", true, "pause_mic")] {
            let state = desk().state
            state.profileTriggers = ProfileTriggersStore(fileURL: folder.appendingPathComponent("\(UUID().uuidString).json"))
            if !words.isEmpty { state.profileTriggers.keep(ProfileTriggerBinding(label: words, modality: "voice_phrase", match_key: words, operation: "unmute_mic")) }
            if theyMute { state.setMicMuted(true) }
            state.runTrigger(closes)
            let session = try #require(state.session)
            // A paused session gives what the microphone hears only to whoever listens for those words. From a muted one it gets nothing.
            #expect(session.micPaused && state.listeningOff && state.isMicMuted == (words.isEmpty || theyMute), "\(words) \(theyMute) \(closes)")
            guard !state.isMicMuted else { continue }
            session.spotter.onMatchPhrase?(words)
            #expect(!session.micPaused && !state.listeningOff && !state.isMicMuted)
            state.runTrigger(closes)
            #expect(state.isMicOff)
            state.toggleMicMute()
            #expect(!session.micPaused && !state.isMicOff, "one press on the button opens it too")
        }
    }

    @Test func anAIsPressIsToldFromAPersonsOwn() throws {
        func press(isTagged: Bool = false) throws -> NSEvent {
            let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseUp, mouseCursorPosition: .zero, mouseButton: .left))
            if isTagged { event.setIntegerValueField(.eventSourceUserData, value: Xdive.eventTag) }
            return try #require(NSEvent(cgEvent: event))
        }
        let tagged = try press(isTagged: true), own = try press()
        #expect(InjectedInput.pressed(tagged, posting: false) && InjectedInput.pressed(tagged, posting: true))
        #expect(InjectedInput.pressed(nil, posting: true), "a press through Accessibility has no event")
        #expect(!InjectedInput.pressed(nil, posting: false), "a screen reader presses for a person")
        #expect(!InjectedInput.pressed(own, posting: true, now: own.timestamp + 0.01), "a person may press while an AI works")
        #expect(InjectedInput.pressed(own, posting: true, now: own.timestamp + 1), "that was another press, long ago")
    }

    @Test func aMessageBeingDictatedGoesOn() {
        let desk = desk(clicked: [])
        desk.state.startTurnDictation()
        desk.state.talk(with: ["ada"])
        #expect(desk.state.voiceCaptureMode == .turnDictate && desk.state.listening && !desk.state.live)
        #expect(!desk.types.contains("input.audio.cancel"))
    }

    @Test func whatYouDoFirstDecides() {
        let writes = desk()
        writes.state.startsToWrite()
        #expect(!writes.state.live && !writes.mic.isOpen)
        #expect(!writes.types.contains(EventType.inputAudioEnd) && writes.types.last == "input.audio.cancel", "nothing was said, so nothing is sent")

        let talks = desk()
        talks.hears("Can you")
        talks.state.startsToWrite()
        #expect(talks.isListening)
        talks.hears("Can you help?", isAll: true)
        talks.state.startsToWrite()
        #expect(talks.isListening)

        let button = desk(clicked: [])
        button.state.setLive(true)
        button.state.startsToWrite()
        #expect(button.isListening, "whoever presses Live asked for the microphone itself")
    }

    @Test func whoeverAlwaysListensGoesOnAsBefore() {
        for ends in [{ $0.talk(with: []) }, { $0.startsToWrite() }] as [(AppState) -> Void] {
            let desk = desk(Self.always, clicked: [])
            #expect(desk.state.listening && desk.cues.isEmpty)
            desk.state.talk(with: ["ada"])
            #expect(desk.isListening && !desk.state.listening && desk.cues.isEmpty, "a click is no word that was sent")
            ends(desk.state)
            #expect(!desk.state.live && desk.state.listening && desk.mic.isOpen && desk.state.handsFree)
        }
    }

    @Test func afterAReconnectTheModeIsSentAgain() throws {
        let desk = desk()
        desk.sent = []
        desk.connects()
        let mode = try #require(desk.types.firstIndex(of: "audio.mode.set")), start = try #require(desk.types.firstIndex(of: EventType.liveStart))
        #expect(desk.isListening && desk.modes == ["live"] && mode < start)
    }

    // MARK: What you hear and see

    @Test func itSoundsWhenTheServiceHasWhatYouSaid() {
        let desk = desk()
        desk.thoughtIsOver()
        #expect(desk.cues.isEmpty, "a cough makes no sound")
        desk.hears("I looked at it.")
        desk.hasWhatYouSaid("I looked at it.")
        #expect(desk.cues == [.voiceSent] && desk.state.liveVoicePartialText == "I looked at it." && desk.state.whoGotIt == nil, "you may go on")
        desk.hears("I looked at it. Can you help?")
        desk.hasWhatYouSaid("I looked at it. Can you help?")
        #expect(desk.cues == [.voiceSent, .voiceSent])
        desk.thoughtIsOver()
        desk.hears("I looked at it. Can you help?", isAll: true)
        desk.delivers("I looked at it. Can you help?", to: ["ada"])
        #expect(desk.cues == [.voiceSent, .voiceSent], "the end of the thought makes no sound of its own")
        #expect(desk.state.whoGotIt == "Ada got it: I looked at it. Can you help?")
        desk.takes("live_duplex")
        desk.thoughtIsOver()
        desk.hears("Now", isAll: true)
        #expect(desk.cues == [.voiceSent, .voiceSent, .voiceSent], "the other mode sounds when the thought ends, as before")
    }

    @Test func thePanelSaysWhoGotItOrWhyNobodyDid() {
        let desk = desk()
        desk.hears("Can you help?", isAll: true)
        desk.delivers("Can you help?", to: ["ada"])
        #expect(desk.state.whoGotIt == "Ada got it: Can you help?" && desk.state.peerDispatchError == nil)
        desk.hears("And")
        #expect(desk.state.whoGotIt == nil && desk.state.liveVoicePartialText == "And")
        desk.delivers("And you?", to: ["ada", "kai"])
        #expect(desk.state.whoGotIt == "Ada and Kai got it: And you?")
        desk.delivers("All of you", to: ["ada", "kai", "juno"])
        #expect(desk.state.whoGotIt == "3 AIs got it: All of you")
        desk.delivers("Hello?", to: ["ada"], error: "Ada didn't get this: it has no command to run.")
        #expect(desk.state.whoGotIt == nil && desk.state.peerDispatchError == "Ada didn't get this: it has no command to run.")
        desk.delivers("Hello?", to: [])
        #expect(desk.state.whoGotIt == nil && desk.state.peerDispatchError == "Nobody got that. Say a name, or click somebody.")
        desk.state.handleCoordinatorActivityEvent(type: "room:message_delivered", payload: ["text": "Typed", "modality": "typed", "targets": ["ada"], "delivered": true])
        #expect(desk.state.whoGotIt == nil, "only what was said out loud")
    }

    @Test func whoeverYouCallListensBeforeTheSentenceIsOverAndIsTheOneAfterIt() {
        let desk = desk()
        let list = desk.state.aiList
        list.know(desk.state.actors)
        list.hears(["ai:ada"])
        desk.tells("room:listens", ["ada"])
        #expect(list.listening.isEmpty && list.isLit("ai:ada"), "whoever hears you anyway looks as before")
        desk.tells("room:listens", ["kai"])
        #expect(list.isLit("ai:kai") && !list.isLit("ai:ada") && list.picked == ["ai:ada"])
        desk.tells("room:listens", [])
        #expect(!list.isLit("ai:kai") && list.isLit("ai:ada"), "nothing came of it")
        desk.tells("room:listens", ["kai", "juno"])
        desk.tells("room:talks_with", ["kai", "juno"])
        #expect(list.picked == ["ai:kai", "ai:juno"] && list.listening.isEmpty)
        desk.tells("room:talks_with", ["somebody who isn't here"])
        #expect(list.picked == ["ai:kai", "ai:juno"], "nobody would be everybody")
        desk.tells("room:listens", ["ada"])
        desk.state.setLive(false)
        #expect(list.listening.isEmpty && desk.isListening == false)
    }

    /// Once picked, always there: the service keeps whom they picked, and the app asks for it when it starts.
    @Test func whoeverWasPickedIsStillPickedWhenXdiveStartsAgain() async throws {
        func starts(keeping picked: [String], pressing key: String? = nil) async throws -> (list: AIList, told: [[String]], sent: [Envelope]) {
            let desk = desk(), list = desk.state.aiList
            var told: [[String]] = [], isAsked = false
            desk.state.controlSocketSend = { _, request, _ in
                if let ids = request["targeted_actor_ids"] as? [String] { told.append(ids) }
                guard request["op"] as? String == "get_targeted_actors" else { return ["ok": true] }
                isAsked = true
                return ["ok": true, "picked": picked]
            }
            if let key { list.press(ai: key) }
            desk.sent = []
            desk.connects()
            for one in desk.sent where one.type == "audience.set" { told.append((one.data["targeted_actor_ids"]?.array ?? []).compactMap(\.string)) }
            // On a busy Mac it takes a while until the app has asked and has done something with the answer.
            func isThere() -> Bool { key != nil || picked == ["nobody"] ? !told.isEmpty : isAsked && (picked.isEmpty || !list.picked.isEmpty) }
            for _ in 0 ..< 1000 where !isThere() { try await Task.sleep(for: .milliseconds(10)) }
            try await Task.sleep(for: .milliseconds(50))
            return (list, told, desk.sent)
        }
        #expect(try await starts(keeping: ["t3:ada"]).list.picked == ["ai:t3:ada"], "she may still be asleep, or not here yet")
        #expect(try await starts(keeping: []).list.whoHears == .everybody)
        let pressed = try await starts(keeping: ["t3:ada"], pressing: "ai:kai")
        #expect(pressed.list.picked == ["ai:kai"] && pressed.told.last == ["kai"], "what they press counts more, and the service hears of it")
        #expect(pressed.sent.first?.type == "audience.set", "before any word or sound, so nothing they say in that moment goes to Ada")
        let gone = try await starts(keeping: ["nobody"])
        #expect(gone.list.whoHears == .everybody && Set(gone.told) == [[]], "the list says everybody, and so does the service")
    }

    @Test func aChoiceTheServiceMovedIsMovedInTheListToo() {
        let desk = desk(), list = desk.state.aiList
        list.know(desk.state.actors)
        list.hears(["ai:ada"])
        func moves(to keys: [String]) { desk.state.handleCoordinatorActivityEvent(type: "picked:changed", payload: ["picked": keys]) }
        moves(to: ["t3:new"])
        #expect(list.picked == ["ai:t3:new"], "the chat that goes on where Ada left off, also before its row is here")
        moves(to: [])
        #expect(list.picked == ["ai:t3:new"], "nobody would be everybody")
        list.press(ai: "ai:kai")
        moves(to: ["t3:new"])
        #expect(list.picked == ["ai:kai"], "they have just pressed somebody else")
    }

    @Test func oneThatRestsIsNotAmongEverybody() async throws {
        let desk = desk(), state = desk.state
        let rows: [[String: Any]] = [["id": "t3:ada", "name": "Ada", "canonical_key": "t3:ada", "rests": true, "at_work": false], ["id": "kai", "name": "Kai", "on_call": true]]
        state.actors = AppState.parseActors(from: rows)
        #expect(state.actors.map(\.rests) == [true, nil])
        func says(_ hears: BuddyModel.Hears?, at: SourceLocation = #_sourceLocation) async throws {
            for _ in 0 ..< 100 where state.overlay.model.hears != hears { try await Task.sleep(for: .milliseconds(10)) }
            #expect(state.overlay.model.hears == hears, sourceLocation: at)
        }
        state.aiList.hears(["ai:t3:ada"])
        try await says(.init(who: ["t3:ada"], words: "Ada hears you"))
        state.aiList.letGo()
        try await says(.init(who: ["kai"], words: "Kai hears you"))
    }

    @Test func whoHearsYouStandsOnTheScreenForAsLongAsTheMicrophoneIsOpen() async throws {
        let desk = desk()
        let state = desk.state, list = state.aiList, pill = state.overlay.model
        desk.tells("room:talks_with", ["ada"])
        #expect(!state.showFloatingVoiceOrb && list.hearers.isEmpty, "everything else of xDive's is hidden, and the menu was never open")
        func says(_ hears: BuddyModel.Hears?, _ why: Comment? = nil, at: SourceLocation = #_sourceLocation) async throws {
            for _ in 0 ..< 100 where pill.hears != hears { try await Task.sleep(for: .milliseconds(10)) }
            let expectsPill = hears.map { pill.isPenOut || $0.reach != .open } ?? false
            #expect(pill.hears == hears && pill.showsPill == expectsPill, why, sourceLocation: at)
        }
        try await says(.init(who: ["ada"], words: "Ada hears you"))
        #expect(state.overlay.cursors.hear == ["ada"], "she stays where they can see her")
        desk.tells("room:listens", ["kai", "juno"])
        try await says(.init(who: ["kai", "juno"], words: "Kai and Juno hear you"), "they called two others, and are still talking")
        #expect(state.overlay.cursors.hear == ["kai", "juno"])
        desk.tells("room:listens", [])
        list.letGo()
        try await says(.init(words: "Say a name"))
        state.session?.setMicPaused(true)
        try await says(.init(words: "Nobody hears you", isOpen: false), "paused, nothing leaves the app")
        pill.onTalk?()
        try await says(.init(words: "Say a name"))
        pill.isPenOut = true
        try await says(.init(words: "Say a name"), "drawing changes nothing while somebody hears them")
        state.setLive(false)
        try await says(.init(words: "Nobody hears you", isOpen: false), "they draw, and the microphone is closed")
        state.isReplayedInput = { true }
        pill.onTalk?()
        #expect(!desk.isListening, "an AI never opens it")
        state.isReplayedInput = { false }
        list.hears(["ai:ada"])
        pill.onTalk?()
        try await says(.init(who: ["ada"], words: "Ada hears you"))
        pill.isPenOut = false
        pill.onHangUp?()
        #expect(!desk.isListening)
        try await says(nil, "nothing stands on the screen while they don't talk")
    }

    @Test func aChoiceWithNobodyInItIsForNobody() {
        let desk = desk(clicked: [])
        let state = desk.state, pill = state.overlay.model
        state.actors = Array(state.actors.prefix(1))
        state.setLive(true)
        desk.takes("turn_talk")
        state.showWhoHears()
        #expect(pill.hears == .init(who: ["ada"], words: "Ada hears you"), "the only one there is")
        state.aiList.hears(["ai:gone"])
        state.showWhoHears()
        #expect(pill.hears == .init(words: "Say a name"))
    }

    @Test func whoeverDrawsCanTalkUnlessTheyAreOnACall() {
        let desk = desk(clicked: [])
        let state = desk.state, pill = state.overlay.model, pen = state.overlay.screenLayer
        func takesThePen() { pen.setInteractive(true); state.tookThePenOut() }
        func putsItAway() { pen.setInteractive(false) }
        state.microphoneIsTaken = { true }
        takesThePen()
        #expect(!desk.isListening, "they may be on a call")
        putsItAway()
        state.microphoneIsTaken = { false }
        state.isReplayedInput = { true }
        takesThePen()
        #expect(!desk.isListening, "an AI never opens it")
        putsItAway()
        state.isReplayedInput = { false }
        takesThePen()
        #expect(desk.isListening)
        putsItAway()
        #expect(!desk.isListening, "it goes with the pen, however short that was out")
        for closes in [{ pill.onHangUp?() }, { state.setLive(false) }, { state.talk(with: []) }, { state.stopDeskVoice() }, { state.cancelDeskVoice() }] as [() -> Void] {
            takesThePen()
            #expect(desk.isListening)
            closes()
            #expect(!desk.isListening)
            putsItAway()
            takesThePen()
            #expect(!desk.isListening, "whoever closed it while drawing has it closed the next time, too")
            pill.onTalk?()
            #expect(desk.isListening)
            putsItAway()
            #expect(!desk.isListening)
        }
        state.setMicMuted(true)
        takesThePen()
        #expect(!desk.isListening, "off stays off")
    }

    @Test func whoeverTalkedAlreadyGoesOnWhenThePenIsPutAway() {
        let desk = desk()
        desk.state.overlay.screenLayer.setInteractive(true)
        desk.state.tookThePenOut()
        desk.state.setMicMuted(true)
        desk.state.overlay.model.onTalk?()
        desk.state.overlay.screenLayer.setInteractive(false)
        #expect(desk.isListening)
    }

    @Test func whoeverHadItOffBeforeTheyDrewHasItOffAfterwards() {
        let desk = desk()
        desk.state.setMicMuted(true)
        desk.state.overlay.screenLayer.setInteractive(true)
        desk.state.tookThePenOut()
        desk.state.overlay.model.onTalk?()
        #expect(desk.isListening && !desk.state.isMicMuted)
        desk.state.overlay.screenLayer.setInteractive(false)
        #expect(!desk.isListening, "what they opened for the drawing goes with it")
    }

    /// Nothing but the panel shows that it writes down what they say.
    @Test func dictatingStopsWithThePanel() {
        let desk = desk(clicked: [])
        let state = desk.state
        state.setPopoverOpen(true)
        state.startTurnDictation()
        #expect(desk.mic.isOpen)
        state.setPopoverOpen(false)
        #expect(!desk.mic.isOpen && !state.listening && state.voiceCaptureMode == .idle)
        #expect(desk.types.last == EventType.inputAudioEnd, "what they had said until then is still written down")
        #expect(state.takeWhatWasLeft() == nil)
        state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": "Make it blue.", "auto_send": .bool(false)]))
        #expect(state.takeWhatWasLeft() == "Make it blue.", "and is in the box when the panel opens again")
        #expect(state.takeWhatWasLeft() == nil && !desk.mic.isOpen)
    }

    /// Hidden with xdive, or left behind on another desktop, a panel isn't closed. It shows nothing either.
    @Test func dictatingStopsWhenNoPanelCanBeSeen() {
        let desk = desk(clicked: []), state = desk.state
        let panel = NSPanel(), box = NSPanel(), other = NSPanel()
        nonisolated(unsafe) var seen: [NSWindow] = [panel]
        state.endsDictating(whenNobodySees: { [panel, box, nil] }, isSeen: { seen.contains($0) })
        func changes(_ window: NSWindow) { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: window) }
        state.setPopoverOpen(true)
        state.startTurnDictation()
        for window in [panel, box, other] { changes(window) }
        #expect(desk.mic.isOpen, "one of them can be seen")
        seen = []
        changes(other)
        #expect(desk.mic.isOpen, "another window says nothing about it")
        changes(panel)
        #expect(!desk.mic.isOpen && state.voiceCaptureMode == .idle)
        #expect(desk.types.last == EventType.inputAudioEnd, "what they had said until then is still written down")
    }

    @Test func dictatingStopsWithARealWindowThatGoesOffTheScreen() async throws {
        let desk = desk(clicked: []), state = desk.state
        let panel = NSPanel(contentRect: CGRect(x: 60, y: 60, width: 40, height: 40), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.level = .popUpMenu
        panel.center()
        defer { panel.close() }
        func comes(_ what: () -> Bool) async throws { for _ in 0..<200 where !what() { try await Task.sleep(for: .milliseconds(20)) } }
        panel.orderFrontRegardless()
        try await comes { panel.occlusionState.contains(.visible) }
        let hasVisibleDesktop = panel.occlusionState.contains(.visible)
        if hasVisibleDesktop {
            state.endsDictating(whenNobodySees: { [panel] })
        } else {
            // A locked or unattended WindowServer never reports the panel as unoccluded.
            state.endsDictating(whenNobodySees: { [panel] }, isSeen: { $0.isVisible })
        }
        try #require(panel.isVisible)
        state.startTurnDictation()
        try #require(desk.mic.isOpen)
        panel.orderOut(nil)
        #expect(!panel.isVisible)
        if !hasVisibleDesktop {
            NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        }
        try await comes { !desk.mic.isOpen }
        #expect(!desk.mic.isOpen && state.voiceCaptureMode == .idle)
    }

    /// The words arrive after the panel went out of sight. It may be a new panel that shows them.
    @Test func whatWasSaidIsKeptUntilTheySeeIt() {
        let desk = desk(clicked: []), state = desk.state, panel = NSPanel()
        nonisolated(unsafe) var isSeen = true
        state.endsDictating(whenNobodySees: { [panel] }, isSeen: { _ in isSeen })
        state.startTurnDictation()
        isSeen = false
        NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: panel)
        state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": "Make it blue.", "auto_send": .bool(false)]))
        state.boxShowsWhatWasSaid()
        #expect(state.takeWhatWasLeft() == "Make it blue.", "nobody has seen it yet")
        state.startTurnDictation()
        state.setPopoverOpen(true)
        state.setPopoverOpen(false)
        state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": "And green.", "auto_send": .bool(false)]))
        isSeen = true
        state.boxShowsWhatWasSaid()
        #expect(state.takeWhatWasLeft() == nil, "it stands in front of them")
    }

    /// Something an AI begins to do must not take away the only sign that they dictate.
    @Test func theBoxStaysWhileTheyDictate() {
        let desk = desk(clicked: []), state = desk.state, view = PopoverView(state: state)
        #expect(view.showsBox)
        state.tasks = [TaskRecord(id: "t", title: "Cut the film", state: "active", started: Date(), mode: "drive")]
        #expect(state.current != nil && !view.showsBox)
        state.startTurnDictation()
        #expect(view.showsBox)
        state.finishTurnDictation(autoSend: false)
        #expect(PopoverView(state: state, initialInlineChatDraft: "Make it blue.").showsBox, "what they said waits there to be sent")
    }

    @Test func aFriendsRoomThatHearsThemIsShownUntilTheyCloseIt() async throws {
        let desk = desk(clicked: []), state = desk.state
        let room = try await desk.joinFriendsRoom()
        defer { state.surfaceShare.leaveRoom() }
        state.showWhoHears()
        #expect(state.overlay.model.hears == nil)
        await state.surfaceShare.talkInRoom(host: false)
        try #require(room.isTalking && state.isHeardInRoom)
        state.showWhoHears()
        #expect(state.overlay.model.hears == .init(words: "The room hears you"))
        state.overlay.model.onHangUp?()
        state.showWhoHears()
        #expect(!room.isTalking && !state.isHeardInRoom && state.overlay.model.hears == nil)
        // An AI hears them at the same time: it says both, and closes both.
        state.talk(with: ["ada"])
        desk.tells("room:talks_with", ["ada"])
        await state.surfaceShare.talkInRoom(host: false)
        try #require(room.isTalking && state.isHeardInRoom)
        state.showWhoHears()
        #expect(state.overlay.model.hears == .init(who: ["ada"], words: "The room hears you. Ada hears you"))
        state.setMicMuted(true)
        state.showWhoHears()
        #expect(state.overlay.model.hears == .init(words: "The room hears you"), "muted for the AIs only")
        state.setMicMuted(false)
        state.overlay.model.onHangUp?()
        #expect(!room.isTalking && !state.isHeardInRoom && !desk.isListening)
    }

    /// Nobody can see behind a locked screen who hears them.
    @Test func aLockedScreenClosesEveryMicrophone() async throws {
        let desk = desk(Self.always, clicked: []), state = desk.state
        let room = try await desk.joinFriendsRoom()
        defer { state.surfaceShare.leaveRoom() }
        state.microphoneMayWorkAgain()
        #expect(state.listening && desk.mic.isOpen)
        await state.surfaceShare.talkInRoom(host: false)
        try #require(room.isTalking && state.isHeardInRoom)
        nonisolated(unsafe) var isLocked = true
        state.macIsLocked = { isLocked }
        state.screenLocked(true)
        #expect(!state.listening && !desk.mic.isOpen && !room.isTalking && !state.isHeardInRoom)
        state.microphoneMayWorkAgain()
        #expect(!desk.mic.isOpen, "the Mac woke, and is still locked")
        isLocked = false
        state.screenLocked(false)
        #expect(state.listening && desk.mic.isOpen, "it listens all the time again")

        let live = self.desk()
        #expect(live.state.live && live.mic.isOpen)
        live.state.screenLocked(true)
        #expect(!live.state.live && !live.mic.isOpen)
        live.state.screenLocked(false)
        live.state.showWhoHears()
        #expect(!live.mic.isOpen && live.state.overlay.model.hears == .init(words: "Nobody hears you", isOpen: false), "they see it, and can go on")

        let dictates = self.desk(clicked: [])
        dictates.state.startTurnDictation()
        dictates.state.screenLocked(true)
        #expect(!dictates.mic.isOpen && dictates.types.last == EventType.inputAudioEnd, "what they had said is written down")
    }

    /// A yes that comes late, a gesture or a wake must not open one there either.
    @Test func nothingOpensAMicrophoneBehindALockedScreen() {
        let desk = desk(Self.always, clicked: []), state = desk.state, mac = NotificationCenter()
        nonisolated(unsafe) var isLocked = false
        state.closesTheMicrophoneWhileLocked(workspace: mac, macIsLocked: { isLocked })
        state.microphoneMayWorkAgain()
        #expect(desk.mic.isOpen)
        mac.post(name: NSWorkspace.willSleepNotification, object: nil)
        #expect(!desk.mic.isOpen, "it closes before the Mac sleeps")
        state.startListening()
        #expect(!desk.mic.isOpen, "and stays closed until it wakes")
        isLocked = true
        mac.post(name: NSWorkspace.didWakeNotification, object: nil)
        for opens in [state.startListening, state.startTurnDictation, { state.setLive(true) }] {
            opens()
            #expect(!desk.mic.isOpen && !state.live && !state.listening && state.voiceCaptureMode == .idle)
        }
        isLocked = false
        mac.post(name: NSWorkspace.didWakeNotification, object: nil)
        #expect(desk.mic.isOpen, "it listens all the time again")
        // The news of the lock can come late, or never.
        isLocked = true
        state.stopListening()
        state.startListening()
        state.microphoneMayWorkAgain()
        #expect(!desk.mic.isOpen)
        isLocked = false
        state.microphoneMayWorkAgain()
        #expect(desk.mic.isOpen, "nor does it need the news of the unlocking")
        #expect(AppState.nobodySeesTheScreen(["CGSSessionScreenIsLocked": true, "kCGSSessionOnConsoleKey": true]))
        #expect(AppState.nobodySeesTheScreen(["kCGSSessionOnConsoleKey": false]), "somebody else uses this Mac now")
        #expect(!AppState.nobodySeesTheScreen(["kCGSSessionOnConsoleKey": true]) && !AppState.nobodySeesTheScreen(nil))
        // Live ended with the lock: that is said, and listening all the time doesn't take its place.
        state.setLive(true)
        state.screenLocked(true)
        state.screenLocked(false)
        state.microphoneMayWorkAgain()
        state.showWhoHears()
        #expect(!desk.mic.isOpen && state.overlay.model.hears == .init(words: "Nobody hears you", isOpen: false))
    }

    /// A dark display shows nothing, and neither does a screen saver. Both can come long before the lock, or without one.
    @Test func aDarkOrCoveredScreenClosesItToo() {
        let desk = desk(Self.always, clicked: []), state = desk.state, workspace = NotificationCenter(), mac = NotificationCenter()
        nonisolated(unsafe) var isDark = false
        state.closesTheMicrophoneWhileLocked(workspace: workspace, mac: mac, macIsLocked: { isDark })
        state.microphoneMayWorkAgain()
        #expect(desk.mic.isOpen)
        isDark = true
        workspace.post(name: NSWorkspace.screensDidSleepNotification, object: nil)
        #expect(!desk.mic.isOpen)
        isDark = false
        workspace.post(name: NSWorkspace.screensDidWakeNotification, object: nil)
        #expect(desk.mic.isOpen, "it listens all the time again")
        mac.post(name: AppState.saverStarts, object: nil)
        state.startListening()
        #expect(!desk.mic.isOpen)
        mac.post(name: AppState.saverStops, object: nil)
        #expect(desk.mic.isOpen)
    }

    /// As in a video call: whoever talks doesn't touch the Mac, and the display would turn dark in the middle of a sentence.
    @Test func theDisplayStaysOnWhileTheyTalkLive() {
        let desk = desk(clicked: []), state = desk.state
        var lit: [Bool] = []
        state.staysLit = { lit.append($0) }
        state.closesTheMicrophoneWhileLocked(workspace: NotificationCenter(), mac: NotificationCenter(), macIsLocked: { false })
        state.setLive(true)
        #expect(lit.last == true)
        state.isHeardInRoom = true
        state.setLive(false)
        #expect(lit.last == true, "a friend's room still hears them")
        state.isHeardInRoom = false
        #expect(lit == [false, true, false])
    }

    /// Muted or paused, nobody hears them, so the Mac may turn dark and lock as always.
    @Test func theDisplayMayTurnDarkWhileNobodyHearsThem() {
        let desk = desk(clicked: []), state = desk.state
        var lit: [Bool] = []
        state.staysLit = { lit.append($0) }
        state.closesTheMicrophoneWhileLocked(workspace: NotificationCenter(), mac: NotificationCenter(), macIsLocked: { false })
        state.setLive(true)
        #expect(lit.last == true)
        state.setMicMuted(true)
        #expect(state.live && lit.last == false)
        state.setMicMuted(false)
        #expect(lit.last == true)
        state.setMicMuted(true)
        state.isHeardInRoom = true
        #expect(lit.last == true, "a friend's room has a microphone of its own")
    }

    /// They didn't close it by hand, so next time the pen opens it as always.
    @Test func aLockWhileTheyDrawDoesNotCountAsClosing() {
        let desk = desk(clicked: []), state = desk.state
        state.overlay.model.isPenOut = true
        state.setLive(true)
        #expect(state.live)
        state.screenLocked(true)
        #expect(!state.live && !state.staysClosedAtThePen)
    }

    /// A sentence they threw away doesn't come back with the next one.
    @Test func whatTheyThrewAwayStaysAway() {
        let desk = desk(clicked: []), state = desk.state
        func says(_ words: String) { state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": .string(words), "auto_send": .bool(false)])) }
        state.setPopoverOpen(true)
        state.startTurnDictation()
        state.finishTurnDictation(autoSend: false)
        says("Throw this away.")
        state.startTurnDictation()
        state.finishTurnDictation(autoSend: false)
        state.setPopoverOpen(false)
        #expect(state.takeWhatWasLeft() == nil)
    }

    @Test func closingTheRoomLeavesTheDictatingAlone() async throws {
        let desk = desk(clicked: []), state = desk.state
        let room = try await desk.joinFriendsRoom()
        defer { state.surfaceShare.leaveRoom() }
        state.startTurnDictation()
        await state.surfaceShare.talkInRoom(host: false)
        try #require(room.isTalking && state.isHeardInRoom)
        state.showWhoHears()
        #expect(state.overlay.model.hears == .init(words: "The room hears you"))
        state.overlay.model.onHangUp?()
        #expect(!room.isTalking && !state.isHeardInRoom && desk.mic.isOpen && state.voiceCaptureMode == .turnDictate)
    }

    /// Between the end of a sentence and its words the box stands still, and closing the panel loses nothing.
    @Test func wordsOnTheirWayAreNotLost() throws {
        let desk = desk(clicked: []), state = desk.state
        state.tasks = [TaskRecord(id: "t", title: "Cut the film", state: "active", started: Date(), mode: "drive")]
        state.setPopoverOpen(true)
        state.startTurnDictation()
        state.finishTurnDictation(autoSend: false)
        #expect(PopoverView(state: state).showsBox)
        state.setPopoverOpen(false)
        state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": "Make it blue.", "auto_send": .bool(false)]))
        #expect(!PopoverView(state: state).showsBox)
        #expect(state.takeWhatWasLeft() == "Make it blue.")
    }

    /// The panel they come back to has their words. Once they saw them there, no other panel gets them.
    @Test func whatTheySawAgainDoesNotComeBackLater() {
        let desk = desk(clicked: []), state = desk.state, panel = NSPanel()
        nonisolated(unsafe) var isSeen = true
        state.endsDictating(whenNobodySees: { [panel] }, isSeen: { _ in isSeen })
        func turns(_ seen: Bool) { isSeen = seen; NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: panel) }
        state.startTurnDictation()
        turns(false)
        state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": "Make it blue.", "auto_send": .bool(false)]))
        state.boxShowsWhatWasSaid()
        turns(true)
        #expect(state.takeWhatWasLeft() == nil)
    }

    /// Hiding xdive hides its windows, and not what says that somebody hears them.
    @Test func hidingXdiveLeavesWhoHearsThemOnTheScreen() throws {
        #expect(try !OverlayPanel(screen: #require(NSScreen.screens.first), displayID: CGMainDisplayID()).canHide)
    }

    /// The floating box stands in for the panel. Closing it ends the dictating. Only hidden, it would go on listening, and nothing would show it.
    @Test func theFloatingBoxIsClosedAndNeverOnlyHidden() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: app.appending(path: "Sources/XdiveApp/main.swift"), encoding: .utf8)
        #expect(source.contains("commandPanel?.close()") && !source.contains("commandPanel?.orderOut"))
    }

    @Test func aYesThatComesAfterTheDrawingOpensNothing() {
        let desk = desk(clicked: [])
        let state = desk.state
        state.showDisclosure = {}
        state.consent = Disclosure.Consent()
        state.overlay.screenLayer.setInteractive(true)
        state.tookThePenOut()
        #expect(!state.needsDisclosure, "drawing asks nobody anything")
        state.overlay.model.onTalk?()
        #expect(state.needsDisclosure && !desk.isListening, "who may get their words is asked first")
        state.overlay.screenLayer.setInteractive(false)
        state.needsDisclosure = false
        state.acceptDisclosure()
        #expect(!state.live && !desk.mic.isOpen)
    }

    @Test func aMicrophoneNobodyCanAskAboutCountsAsTaken() {
        #expect(MicrophoneUse.isOpen(0) == nil)
        struct None: AudioInputListing { func inputDevices() -> [AudioInputDevice] { [] } }
        struct Strange: AudioInputListing { func inputDevices() -> [AudioInputDevice] { [AudioInputDevice(id: 0, uid: "gone", name: "Gone")] } }
        for inputs in [None(), Strange()] as [AudioInputListing] {
            let state = AppState(store: UserDefaults(suiteName: "ai.xdive.test.taken.\(UUID().uuidString)")!, microphones: inputs, mic: StillMic())
            #expect(state.microphoneIsTaken())
        }
    }

    @Test func whoeverHasItListenAllDaySeesThatItListens() async throws {
        let desk = desk(Self.always, clicked: [])
        let state = desk.state, pill = state.overlay.model
        func says(_ hears: BuddyModel.Hears?, _ why: Comment? = nil, at: SourceLocation = #_sourceLocation) async throws {
            for _ in 0 ..< 100 where pill.hears != hears { try await Task.sleep(for: .milliseconds(10)) }
            #expect(pill.hears == hears, why, sourceLocation: at)
        }
        #expect(state.listening && desk.mic.isOpen)
        let everybody = state.actors
        state.actors = []
        try await says(.init(words: "xDive hears you"), "with no AI here it answers by itself")
        state.actors = everybody
        try await says(.init(words: "Say a name"))
        desk.tells("room:listens", ["kai"])
        try await says(.init(who: ["kai"], words: "Kai hears you"))
        state.setMicMuted(true)
        try await says(nil, "they turned it off, so there is nothing to say about it")
        state.setMicMuted(false)
        desk.tells("room:listens", [])
        try await says(.init(words: "Say a name"))
        pill.onHangUp?()
        #expect(!desk.mic.isOpen && !state.listening, "one press closes it")
        #expect(state.handsFree && state.listeningOff, "and the key they talk with opens it again, in the same way as before")
        try await says(nil)
        state.talk(.keyDown)
        #expect(desk.mic.isOpen && state.handsFree)
        // The same while somebody they clicked hears them.
        state.talk(with: ["ada"])
        #expect(desk.isListening)
        pill.onHangUp?()
        #expect(!desk.mic.isOpen && !state.live && state.handsFree && state.listeningOff)
    }

    /// After a break in the line only what never arrived is said again.
    @Test func whatHasArrivedIsNotSaidAgainAfterABreak() {
        let desk = desk(Self.always, clicked: [])
        let state = desk.state
        for arrives in [{ desk.thoughtIsOver() }, { desk.hears("", isAll: true) }, { desk.hears("Is it done?", isAll: true) }] {
            state.recovery.append(Data(count: 4_800))
            #expect(!state.recovery.snapshot().isEmpty)
            arrives()
            #expect(state.recovery.open && state.recovery.snapshot().isEmpty)
        }
    }

    @Test func anEarlierDictationNeitherEndsTheNextOneNorIsSentWithIt() {
        let desk = desk(clicked: [])
        let state = desk.state
        func comes(_ words: String, isSent: Bool) {
            state.handleRawSessionEnvelope(Envelope(type: "dictation.final", ts: 0, data: ["text": .string(words), "auto_send": .bool(isSent)]))
        }
        state.startTurnDictation()
        state.finishTurnDictation(autoSend: false)
        state.startTurnDictation()
        comes("Make it blue.", isSent: false)
        #expect(desk.mic.isOpen && state.listening && state.voiceCaptureMode == .turnDictate)
        state.finishTurnDictation(autoSend: true)
        comes("Make it blue.", isSent: false)
        #expect(state.dictationFinalEvent?.autoSend == false)
        comes("And bigger.", isSent: true)
        #expect(state.dictationFinalEvent?.text == "And bigger." && state.dictationFinalEvent?.autoSend == true)
    }

    /// They talked to each other. The panel showed it while they did, and forgets it.
    @Test func whatWasForNobodyStaysNowhere() {
        let desk = desk(clicked: [])
        let state = desk.state
        state.setLive(true)
        desk.takes("turn_talk")
        desk.hears("Can you help?", isAll: true)
        desk.hears("She is getting")
        #expect(state.liveVoicePartialText == "She is getting" && state.coordinatorMessages.map(\.text) == ["Can you help?"])
        desk.hears("", isAll: true)
        #expect(state.liveVoicePartialText.isEmpty && state.lastHeardUtterance == nil)
        #expect(state.coordinatorMessages.map(\.text) == ["Can you help?"])
        desk.delivers("", to: [], error: "Nobody got that. Say a name, or click somebody.")
        #expect(state.peerDispatchError == "Nobody got that. Say a name, or click somebody." && state.whoGotIt == nil)
    }

    @Test func aPressCountsMoreThanANameTheySaidBeforeIt() {
        let desk = desk()
        let list = desk.state.aiList
        list.know(desk.state.actors)
        list.letGo()
        list.press(ai: "ai:ada")
        desk.tells("room:talks_with", ["kai"], ago: 4000)
        #expect(list.picked == ["ai:ada"])
        desk.tells("room:talks_with", ["kai"])
        #expect(list.picked == ["ai:kai"])
    }

    @Test func aNameNeverOpensTheMicrophone() {
        let desk = desk(clicked: [])
        desk.state.aiList.know(desk.state.actors)
        desk.tells("room:listens", ["kai"])
        desk.tells("room:talks_with", ["kai"])
        #expect(desk.state.aiList.picked == ["ai:kai"])
        #expect(!desk.isListening && !desk.mic.isOpen && desk.modes.isEmpty)
    }

    @Test func aThoughtThatCameToNothingLeavesNoWords() {
        let desk = desk()
        desk.hears("Um")
        desk.label("Listening")
        #expect(desk.state.liveVoicePartialText.isEmpty && desk.isListening && desk.cues.isEmpty)
        desk.hears("Can you help?", isAll: true)
        desk.delivers("Can you help?", to: ["ada"])
        desk.label("Listening")
        #expect(desk.state.whoGotIt == "Ada got it: Can you help?", "what they got stays")
    }

    @Test func theSpeakerStandsBesideTheWordsWithoutWideningTheBar() {
        let desk = desk(), state = desk.state, bar = state.overlay.model
        bar.isPenOut = true
        state.aiList.hears(["ai:ada"])
        state.showWhoHears()
        func size() -> CGSize {
            NSHostingController(rootView: PillContent(model: bar, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 240))
        }
        let before = size()
        state.activeSpeakerName = "Mira West"
        state.activeSpeakerId = "human:mira"
        state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 1, data: [
            "role": "user", "text": "Where is the book?", "final": true, "speaker": ["name": "Mira West", "sure": true, "checked": true],
        ]))
        let after = size()
        #expect(bar.spoken?.name == "Mira" && bar.spoken?.face == "human:mira")
        #expect(bar.spoken?.words == "Where is the book?")
        #expect(after.width == before.width && after.height > before.height)
        #expect(bar.bubble == nil, "the same words should not appear twice")
    }

    @Test func uncertaintyOnlyShowsWhenTheVoiceWasChecked() {
        let desk = desk(), state = desk.state
        state.activeSpeakerName = "Mira West"
        state.activeSpeakerId = "human:mira"
        for (name, sure, checked, shown) in [
            ("Lio Moss", false, true, "Probably Lio"), ("Lio Moss", false, false, "Lio"),
            (nil, true, true, "You"), (nil, false, true, "Probably you"), ("  ", false, false, "You"),
        ] as [(String?, Bool, Bool, String)] {
            state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 1, data: [
                "role": "user", "text": "Find a book", "final": true,
                "speaker": ["name": name.map(JSONValue.string) ?? .null, "sure": .bool(sure), "checked": .bool(checked)],
            ]))
            #expect(state.overlay.model.spoken?.name == shown)
            #expect(state.overlay.model.spoken?.face == nil, "never reuse the previous person's face")
        }
    }

    @Test func rejectedSpeechIsPrivateAndGivesWayToThePerson() {
        let desk = desk(), state = desk.state, bar = state.overlay.model
        state.actors[0].name = "Ada North"
        state.aiList.hears(["ai:ada"])
        state.showWhoHears()
        var logged: [String] = []
        state.session?.events.log = { logged.append($0) }
        let words = "A secret from the television"
        state.session?.handle(Envelope(type: EventType.voiceGateRejected, ts: 1, data: [
            "turn_id": 4, "who": ["name": .null, "known": false], "words": .string(words),
        ]))
        #expect(state.whoGotIt == "Somebody else said that. Ada didn't get it.")
        #expect(!bar.showsPill && bar.bubble == nil && desk.cues.isEmpty)
        #expect(bar.spoken?.name == "Somebody else" && bar.spoken?.face == nil)
        #expect(bar.spoken?.words == words && bar.spoken?.notice == state.whoGotIt)
        #expect(bar.spoken?.label == "Somebody else said something. Ada didn't get it.")
        desk.hears("", isAll: true)
        #expect(bar.spoken?.words == words, "the service closes the rejected turn with an empty final")
        bar.isPenOut = true
        func height() -> CGFloat {
            NSHostingController(rootView: PillContent(model: bar, time: 0)).sizeThatFits(in: CGSize(width: 800, height: 240)).height
        }
        let withWords = height()
        state.overlay.setVisibleToCapture(true)
        #expect(bar.spoken?.words == "" && bar.spoken?.notice == state.whoGotIt)
        #expect(height() < withWords, "the quote itself is absent from the view")
        state.overlay.setVisibleToCapture(false)
        bar.isPenOut = false
        #expect(bar.spoken?.words == words)
        #expect(state.coordinatorMessages.isEmpty && state.lastHeardUtterance == nil && state.liveVoicePartialText.isEmpty)
        #expect(!logged.joined().contains(words))
        desk.hears("Please")
        #expect(state.whoGotIt == nil && bar.spoken?.words == "Please")
    }

    @Test func onlyTheLastRejectionStaysUntilThePersonSpeaksOrTimeRunsOut() async throws {
        let desk = desk(), state = desk.state, bar = state.overlay.model
        state.aiList.hears(["ai:ada", "ai:kai"])
        state.showWhoHears()
        let event = try Envelope(type: EventType.voiceGateRejected, ts: 1, data: ["words": "First"]).payload(VoiceGateRejectedEvent.self)
        state.handleVoiceGateRejected(event, clearAfter: .milliseconds(10))
        state.session?.handle(Envelope(type: EventType.voiceGateRejected, ts: 2, data: ["words": "Second"]))
        try await Task.sleep(for: .milliseconds(40))
        #expect(bar.spoken?.words == "Second" && state.whoGotIt == "Somebody else said that. Nobody got it.")
        state.session?.handle(Envelope(type: EventType.liveActivity, ts: 3, data: ["who": "user", "active": true]))
        #expect(bar.spoken == nil && state.whoGotIt == nil)
        state.handleVoiceGateRejected(clearAfter: .milliseconds(20))
        #expect(bar.spoken?.words == "" && bar.spoken?.label == "Somebody else said something. Nobody got it.")
        for _ in 0 ..< 100 where bar.spoken != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(bar.spoken == nil && state.whoGotIt == nil && !bar.showsPill)
        #expect(desk.cues.isEmpty && state.coordinatorMessages.isEmpty)
    }

    @Test func aRejectionWhileAlwaysListeningIsVisibleWithThePanelClosed() {
        let desk = desk(Self.always, clicked: []), state = desk.state, bar = state.overlay.model
        state.activeProfileName = "Mira West"
        state.showWhoHears()
        state.session?.handle(Envelope(type: EventType.voiceGateRejected, ts: 1, data: ["words": "Another voice"]))
        #expect(!bar.showsPill && bar.spoken?.words == "Another voice" && desk.cues.isEmpty)
        state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 2, data: [
            "role": "user", "text": "A new thought", "final": true, "speaker": ["name": "Mira West", "sure": false, "checked": false],
        ]))
        #expect(bar.spoken?.name == "Mira" && bar.spoken?.face == state.activeProfileName && state.whoGotIt == nil)
    }

    @Test func aVoiceThatIsNotYoursIsNamedWithoutASound() {
        let desk = desk()
        desk.state.handleVoiceGateRejected()
        #expect(desk.state.whoGotIt == "Somebody else said that. Nobody got it." && desk.cues.isEmpty)
        desk.hears("Can")
        #expect(desk.state.whoGotIt == nil)
        desk.takes("live_duplex")
        desk.state.handleVoiceGateRejected()
        #expect(desk.state.isHeard && desk.state.voiceCaptureMode == .liveDuplex)
        #expect(desk.state.whoGotIt == "Somebody else said that. Nobody got it." && desk.cues.isEmpty)
        #expect(desk.state.liveVoicePartialText.isEmpty && desk.state.lastHeardUtterance == nil)
        #expect(desk.state.coordinatorMessages.isEmpty && desk.state.overlay.model.spoken?.words == "")
    }

    @Test func unfinishedWordsAreOnlyForThePersonWatching() {
        let desk = desk(), state = desk.state, bar = state.overlay.model
        state.showWhoHears()
        desk.hears("A private thought")
        #expect(bar.spoken?.words == "A private thought" && state.liveVoicePartialText == "A private thought")
        #expect(state.coordinatorMessages.isEmpty && state.lastHeardUtterance == nil)
        state.overlay.setVisibleToCapture(true)
        #expect(bar.spoken?.words == "" && bar.bubble == nil && state.liveVoicePartialText.isEmpty)
        state.overlay.setVisibleToCapture(false)
        #expect(bar.spoken?.words == "A private thought" && state.liveVoicePartialText == "A private thought")
        state.handleVoiceGateRejected()
        #expect(bar.spoken?.words == "" && state.liveVoicePartialText.isEmpty && state.coordinatorMessages.isEmpty)
        desk.hears("", isAll: true)
        desk.hears("A different")
        desk.hears("A different question.", isAll: true)
        state.overlay.setVisibleToCapture(true)
        #expect(bar.spoken?.words == "A different question.")
        #expect(state.coordinatorMessages.map(\.text) == ["A different question."])
        #expect(state.lastHeardUtterance == "A different question." && state.liveVoicePartialText.isEmpty)
    }

    @Test func aPartialWithoutAFinalFlagCannotEscapeThroughTheCompanion() {
        let desk = desk(), state = desk.state, bar = state.overlay.model
        bar.hears = nil
        state.session?.handle(Envelope(type: EventType.liveTranscript, ts: 1, data: [
            "role": "user", "text": "Still speaking", "partial": true,
        ]))
        state.overlay.setVisibleToCapture(true)
        #expect(bar.spoken?.words == "" && bar.bubble == nil)
        #expect(state.liveVoicePartialText.isEmpty && state.coordinatorMessages.isEmpty)
        state.overlay.setVisibleToCapture(false)
        #expect(state.liveVoicePartialText == "Still speaking")
        state.handleVoiceGateRejected()
        #expect(state.liveVoicePartialText.isEmpty && state.lastHeardUtterance == nil && bar.bubble == nil)
    }

    @Test func aDeskEchoCannotSaveAnUnfinishedTurn() {
        let desk = desk(), state = desk.state
        state.handleCoordinatorActivityEvent(type: "desk:event", payload: [
            "mine": true, "modality": "voice", "partial": true, "text": "Another voice",
        ])
        #expect(state.liveVoicePartialText == "Another voice" && state.lastHeardUtterance == nil)
        #expect(state.coordinatorMessages.isEmpty)
        state.handleVoiceGateRejected()
        #expect(state.liveVoicePartialText.isEmpty && state.coordinatorMessages.isEmpty)
    }

    @Test func aClosedMicrophoneShowsNoRejection() {
        let desk = desk(clicked: [])
        desk.state.handleVoiceGateRejected()
        #expect(!desk.state.isHeard && desk.state.whoGotIt == nil && desk.state.overlay.model.spoken == nil)
    }

    @Test func theAnswerIsHeardUnlessYouTurnedTheVoiceOff() {
        func speaks(_ desk: Desk) -> Bool? { desk.sent.last { $0.type == EventType.liveStart }?.data["speak"]?.bool }
        #expect(speaks(desk()) == true)
        let quiet = desk(clicked: [])
        quiet.state.voiceOn = false
        quiet.state.talk(with: ["ada"])
        #expect(quiet.isListening && speaks(quiet) == false)
        let muted = desk(clicked: [])
        muted.state.voiceMuted = true
        muted.state.talk(with: ["ada"])
        #expect(muted.isListening && !muted.state.liveVoice && speaks(muted) == true)
    }

    @Test func itsOwnClockEndsNoThought() {
        let desk = desk()
        for level in [0.8, 0] {
            for _ in 0 ..< 50 {
                desk.now += 0.1
                desk.mic.onChunk?(Data(repeating: 1, count: 480))
                desk.mic.onLevel?(level)
                desk.state.checkMicrophoneAudio()
            }
        }
        #expect(desk.isListening && !desk.types.contains(EventType.inputAudioEnd) && desk.cues.isEmpty)
    }

    @Test func thePillSaysListeningAsLongAsItDoes() {
        let desk = desk()
        for label in ["Thinking", "Working", "Idle", "Listening"] {
            desk.label(label)
            #expect(desk.state.overlay.model.state == .listening && desk.state.overlay.model.labelText == "Listening", "\(label)")
        }
        desk.label("Waiting for you")
        #expect(desk.state.overlay.model.state == .waiting, "a question is not covered up")
        desk.takes("live_duplex")
        desk.label("Thinking")
        #expect(desk.state.overlay.model.state == .thinking)
    }

    // MARK: When it stops

    @Test func whenItStopsBecauseItIsQuietThereIsASound() {
        let desk = desk()
        desk.stops(["on": false, "reason": "quiet"])
        #expect(!desk.state.live && !desk.mic.isOpen && desk.state.voiceCaptureMode == .idle && desk.cues == [.agentError])
        #expect(desk.state.peerDispatchError == nil && desk.types.contains(EventType.liveStop), "a voice from outside stops, too, and sees nothing more")

        let yourself = self.desk()
        yourself.state.setLive(false)
        yourself.stops(["on": false])
        #expect(yourself.cues.isEmpty, "you closed it, so you know")
    }

    /// With other people in the room or a film on, it closes as well. Whoever wanted to go on sees it, and draws on without losing it.
    @Test func whenItClosesByItselfTheScreenSaysSo() async throws {
        let desk = desk(), pill = desk.state.overlay.model, nobody = BuddyModel.Hears(words: "Nobody hears you", isOpen: false)
        desk.state.overlay.screenLayer.setInteractive(true)
        desk.stops(["on": false, "reason": "quiet"])
        #expect(desk.isListening, "they are drawing: it closes with the pen")
        desk.state.overlay.screenLayer.setInteractive(false)
        #expect(desk.isListening, "they talked before they drew")
        desk.stops(["on": false, "reason": "quiet"])
        #expect(!desk.isListening)
        for _ in 0 ..< 100 where pill.hears != nobody { try await Task.sleep(for: .milliseconds(10)) }
        #expect(pill.hears == nobody)
        pill.onTalk?()
        #expect(desk.isListening)
    }

    @Test func theLastWordsAreStillSent() {
        let ends: [(AppState) -> Void] = [{ $0.setLive(false) }, { $0.talk(with: []) }, { $0.stopDeskVoice() }]
        for end in ends {
            let desk = desk()
            desk.hears("Can you")
            end(desk.state)
            #expect(!desk.state.live && desk.lastWordsAreSafe, "\(desk.types)")
            desk.thoughtIsOver()
            #expect(desk.cues.isEmpty)
            desk.hasWhatYouSaid("Can you help?")
            desk.hears("Can you help?", isAll: true)
            desk.delivers("Can you help?", to: ["ada"])
            #expect(desk.cues == [.voiceSent] && desk.state.whoGotIt == "Ada got it: Can you help?")
        }
        let both = desk()
        both.takes("live_duplex")
        both.hears("Can you")
        both.state.setLive(false)
        #expect(!both.types.contains(EventType.inputAudioEnd), "in the other mode everything stays as it is")

        let dictates = desk()
        dictates.hears("Can you")
        dictates.state.startTurnDictation()
        #expect(dictates.state.voiceCaptureMode == .turnDictate && !dictates.types.contains(EventType.inputAudioEnd))
    }

    // MARK: What is in the way

    @Test func withoutThePermissionOneSentenceSaysSo() throws {
        let desk = desk(clicked: [])
        desk.microphone = .denied
        desk.state.talk(with: ["ada"])
        #expect(!desk.state.live && !desk.mic.isOpen)
        #expect(desk.state.peerDispatchError == "xdive can't hear you until you turn on its microphone in System Settings, under Privacy & Security.")
        desk.microphone = .allowed
        desk.state.talk(with: ["ada"])
        #expect(desk.isListening && desk.state.peerDispatchError == nil)
    }

    @Test func aMicrophoneThatDoesNotOpenSaysSo() {
        let desk = desk(clicked: [])
        desk.mic.opens = false
        desk.state.talk(with: ["ada"])
        #expect(!desk.state.live && desk.state.voiceCaptureMode == .idle)
        #expect(desk.state.peerDispatchError == "The microphone didn't open, so nobody can hear you.")
    }

    @Test func aMicrophoneThatGoesSilentSaysSo() {
        let desk = desk()
        for _ in 0 ..< 30 { desk.now += 0.5; desk.state.checkMicrophoneAudio() }
        #expect(!desk.state.live && desk.cues == [.agentError])
        #expect(desk.state.peerDispatchError == "No sound came from the microphone, so xdive stopped listening.")
    }

    @Test func aLostConnectionAndAMissingServiceSaySo() {
        let lost = desk()
        lost.state.session?.events.disconnected("gone")
        #expect(!lost.state.live && !lost.mic.isOpen && lost.cues == [.agentError])
        #expect(lost.state.peerDispatchError == "The connection broke off, so xdive stopped listening.")

        let missing = desk(clicked: [])
        missing.state.session = nil
        missing.state.status = .off
        missing.state.ensureBrain = { _, done in done(.failed("It did not start.")) }
        missing.state.talk(with: ["ada"])
        #expect(!missing.state.live && !missing.mic.isOpen && missing.cues == [.agentError])
        #expect(missing.state.peerDispatchError == "xdive isn't answering.")
        missing.connects()
        #expect(missing.state.peerDispatchError == nil, "it runs again")
    }
}
