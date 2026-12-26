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
}

extension PanelMendsTests {
    @Test func onlyAStoppedServiceGetsAStartButton() {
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
        #expect(panel.connectionAlone && panel.connectionButton == "Start xdive")
        state.brainNote = BrainLaunch.foreignListenerNote()
        #expect(panel.connectionButton == "Try again")
        state.status = .connected
        #expect(!panel.connectionAlone)
    }
}
