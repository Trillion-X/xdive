import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@MainActor @Suite struct PanelMendsTests {
    @Test func onlyTheChosenIconLightsUp() {
        for symbol in ["at", "xmark", "pin", "speaker.wave.2", "bubble.left"] {
            let open = ScreenLookTactileButton(symbol: symbol, variant: .subtle, isOpen: true) {}
            let on = ScreenLookTactileButton(symbol: symbol, variant: .subtle, isActive: true) {}
            let off = ScreenLookTactileButton(symbol: symbol, variant: .subtle) {}
            #expect(!open.isOpen && !on.isActive)
            #expect(open.tint != nil && on.tint != nil && off.tint == nil)
        }
        let menu = ScreenLookTactileButton(title: "Room", variant: .subtle, isOpen: true) {}
        #expect(menu.isOpen)
    }
}

extension PanelMendsTests {
    @Test func moreAndTheAppsStandOnTheSameLine() {
        func height(_ size: CGFloat) -> CGFloat {
            NSHostingView(rootView: JoinChoice(title: "More", spoken: "More apps", action: {}) {
                Image(systemName: "plus").frame(width: size, height: size)
            }.fixedSize()).fittingSize.height
        }
        #expect(height(18) == height(36))
    }
}

extension PanelMendsTests {
    @Test func liveTakesPrecedenceOverAllWithoutChangingRecipients() {
        let state = onboardingState()
        let panel = PopoverView(state: state)
        #expect(panel.showsAllAsChosen)
        state.voiceCaptureMode = .liveDuplex
        #expect(!panel.showsAllAsChosen && state.whoHears == .everybody)
        state.voiceCaptureMode = .idle
        #expect(panel.showsAllAsChosen)
    }
}

extension PanelMendsTests {
    @Test func theConversationReplacesTheListOnlyWhileThereAreMessages() {
        let state = onboardingState()
        let open = PopoverView(state: state, initialRoomChatExpanded: true)
        #expect(!open.showsConversation)
        state.coordinatorMessages = [.init(id: "1", isUser: false, senderName: "Ada", text: "All done.", partial: false, modality: "text", timestamp: Date())]
        #expect(open.showsConversation)
        #expect(!open.showsAllAsChosen && state.whoHears == .everybody)
        #expect(!PopoverView(state: state).showsConversation)
        #expect(state.coordinatorMessages.count == 1)
    }
}

extension PanelMendsTests {
    @Test func onlyDuplexNeedsAStreamingListener() {
        let state = onboardingState()
        state.status = .connected
        var ai = EveryScreenPictures.theo
        state.actors = [ai]
        let panel = PopoverView(state: state)
        state.voiceCaptureMode = .liveDuplex
        #expect(panel.hearingProblem == "Nobody here can hear you live.")
        #expect(panel.canAddListener)
        state.voiceCaptureMode = .turnTalk
        #expect(panel.hearingProblem == nil)
        ai.hasStreamSlot = true
        state.actors = [ai]
        state.voiceCaptureMode = .liveDuplex
        #expect(panel.hearingProblem == nil)
        #expect(!panel.canAddListener)
        state.isMicMuted = true
        #expect(panel.hearingProblem != nil)
    }

    /// Somebody without any AI talks to xdive itself, and it answers. The panel said that nobody hears them.
    @Test func withNobodyHereXdiveItselfHearsYou() {
        let state = onboardingState()
        (state.status, state.actors, state.voiceCaptureMode) = (.connected, [], .liveDuplex)
        #expect(PopoverView(state: state).hearingProblem == nil)
    }
}

extension PanelMendsTests {
    @Test func aFailedConnectionOffersAnotherTry() {
        let state = onboardingState()
        let panel = PopoverView(state: state)
        state.status = .connecting
        #expect(panel.connectionAlone && panel.connectionButton == nil)
        let size = panel.makeController().preferredContentSize
        let window = PopoverView.panelSize(size, ceiling: 800)
        #expect(window.width == ceil(size.width) && window.width < PopoverView.minWidth)
        #expect(window.height == ceil(size.height) && window.height < 120)
        #expect(PopoverView.panelMinimum(for: window) == window)
        #expect(PopoverView.panelMinimum(for: CGSize(width: 548, height: 340)) == CGSize(width: 480, height: 120))
        state.status = .unreachable("offline")
        #expect(panel.connectionAlone && panel.connectionButton == "Try again")
        #expect(panel.connectionWords == "xdive isn't answering.")
        state.brainNote = BrainLaunch.foreignListenerNote(program: "Studio")
        #expect(panel.connectionWords == state.brainNote)
        #expect(panel.connectionButton == "Try again")
        state.status = .connected
        #expect(!panel.connectionAlone)
    }
}

extension PanelMendsTests {
    @Test func onlyTheAskerGetsTheQuestion() {
        let state = onboardingState()
        let a = EveryScreenPictures.theo
        var b = a
        b.id = "second"
        state.actors = [a, b]
        state.pendingDecisions = [.init(id: "pick", title: "Which?", madeBy: a.name, workerID: b.id)]
        #expect(state.displayedActors.filter { $0.question != nil }.map(\.id) == [b.id])
        state.pendingDecisions = [.init(id: "pick", title: "Which?", madeBy: a.name)]
        #expect(state.displayedActors.allSatisfy { $0.question == nil })
        state.actors = [b]
        #expect(state.displayedActors.first?.question == "Which?")
        let first = state.displayedActors.first?.questionID
        #expect(first == "pick")
        state.pendingDecisions = [.init(id: "again", title: "Which?", madeBy: a.name)]
        #expect(state.displayedActors.first?.questionID == "again")
    }

    @Test func oneLineBesideTheFaceAndPrivateQuestionsStayHere() throws {
        let state = onboardingState()
        var actor = EveryScreenPictures.theo
        actor.sessionId = "chat"
        state.actors = [actor]
        func line() throws -> String? {
            let displayed = try #require(state.displayedActors.first)
            let row = AIInList(key: actor.id, actor: displayed, face: actor.name)
            #expect(row.title == ActiveActors.activityLine(for: displayed))
            return row.title
        }
        func hear(_ status: String, _ words: String) {
            state.handleCoordinatorActivityEvent(type: "ais:doing", payload: ["rows": [
                ["id": "chat", "state": status, "kind": "code", "say": words, "since_ms": 0] as [String: Any]
            ]])
        }
        hear("working", "Editing")
        #expect(try line() == "Editing")
        actor.speaking = true
        state.actors = [actor]
        #expect(try line() == "Speaking")
        hear("needs-you", "Needs you")
        #expect(try line() == "Waiting for you")
        state.pendingDecisions = [.init(id: "pick", title: "Which cut should I take?", madeBy: actor.name)]
        #expect(try line() == "Which cut should I take?")
        let encoded = try JSONEncoder().encode(state.displayedActors)
        #expect(try JSONDecoder().decode([ActorSeen].self, from: encoded) == [actor])
        state.pendingDecisions = []
        actor.speaking = false
        state.actors = [actor]
        hear("failed", "The page didn't answer.")
        #expect(try line() == "The page didn't answer.")
        hear("failed", "Got stuck")
        #expect(try line() == "The task stopped before it finished.")
        hear("finished", "Finished")
        #expect(try line() == "Done")
        state.handleCoordinatorActivityEvent(type: "ais:doing", payload: ["rows": []])
        #expect(try line() == "Running the tests")
    }
}

extension PanelMendsTests {
    @Test func aSpeakingNoticeUsesTheSpaceOfTheSessionName() {
        let speaking = RoomToastMessage(EveryScreenPictures.ada, text: "It is ready.")
        let quiet = RoomToastMessage(EveryScreenPictures.theo, text: "It is ready.")
        #expect(speaking.caption == "Speaking")
        #expect(quiet.caption == quiet.sessionTitle && quiet.caption != nil)
    }
}
