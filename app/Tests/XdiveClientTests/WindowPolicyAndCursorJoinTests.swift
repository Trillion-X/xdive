import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Suite struct WindowPolicyAndCursorJoinTests {
    @Test func genericWindowPolicyDefaultsAndOverridesWorkForAnyApp() {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-winpol-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = WindowPolicyStore(fileURL: url, initial: .starter)

        // Starter DATA: owner_ai sees & clicks xDive; guest is blocked from xDive; password managers hidden/blocked by default.
        let xdive = WindowPolicyTarget(bundleID: "ai.xdive.app", app: "xDive")
        let ownerXdive = store.evaluate(target: xdive, actorScope: "owner_ai")
        #expect(ownerXdive.see == .allow && ownerXdive.act == .allow)
        let guestXdive = store.evaluate(target: xdive, actorScope: "guest")
        #expect(guestXdive.see == .hide && guestXdive.act == .block)

        let onePass = WindowPolicyTarget(bundleID: "com.1password.1password", app: "1Password", categories: ["password_managers"])
        #expect(store.evaluate(target: onePass, actorScope: "owner_ai").act == .block)

        // Specific bundle override beats category rule (`password_managers`).
        store.upsert(WindowPolicyRule(
            id: "allow-1pass",
            label: "1Password",
            match: WindowPolicyMatch(bundleID: "com.1password.1password", app: "1Password"),
            actorScope: "owner_ai",
            see: .allow,
            act: .ask
        ))
        let overridden = store.evaluate(target: onePass, actorScope: "owner_ai")
        #expect(overridden.see == .allow && overridden.act == .ask)

        // User can protect ANY arbitrary app (e.g. Messages) cleanly.
        let messages = WindowPolicyTarget(bundleID: "com.apple.MobileSMS", app: "Messages")
        #expect(store.evaluate(target: messages, actorScope: "owner_ai").act == .allow)
        store.upsert(WindowPolicyRule(
            id: "protect-messages",
            label: "Messages",
            match: WindowPolicyMatch(bundleID: "com.apple.MobileSMS", app: "Messages"),
            actorScope: "*",
            see: .hide,
            act: .block
        ))
        let blockedMsg = store.evaluate(target: messages, actorScope: "owner_ai")
        #expect(blockedMsg.see == .hide && blockedMsg.act == .block)

        // Reset restores starter DATA.
        store.reset()
        #expect(store.evaluate(target: messages, actorScope: "owner_ai").act == .allow)
    }

    @Test func overlayWindowsStayVisibleInOwnWindowFilterForLiveMarks() {
        OwnWindows.setDrawWindows([101], visible: true)
        OwnWindows.setOverlayWindows([202])
        let layer = OwnWindows.drawLayer()
        #expect(layer.visible)
        #expect(layer.ids.contains(101) && layer.ids.contains(202))
        let filter = OwnWindowFilter.choose(includeOwn: false, drawVisible: layer.visible, drawWindows: layer.ids)
        #expect(filter.shows(202, isOurs: true), "LiveMarks overlay stays visible to xdive_observe even when xDive windows are hidden")
    }

    @MainActor
    @Test func cursorJoinWithShowAllAndPlayWaveWorksInOneCallWhenAllCursorsAreOff() throws {
        let suite = try #require(UserDefaults(suiteName: "ai.xdive.test.cursorjoin.\(UUID().uuidString)"))
        let settings = CursorSettings(defaults: suite)
        // Turn ALL cursors off globally (mirrors the menu-bar "AI cursors: Hidden" toggle).
        settings.show([CursorSettings.everybody: .none])
        #expect(!settings.showsEverybody)

        let screen = CGRect(x: 0, y: 0, width: 1280, height: 800)
        let desk = CursorDesk(screens: [.init(bounds: screen, free: screen)], windows: [], controls: [])
        // Cold start: desk.screens starts empty until materializeForJoin initializes it synchronously.
        let cursors = LiveCursors(settings: settings, see: { _, _ in desk })

        let drew = ActorSeen(id: "actor-drew", name: "Drew", voice: nil, working_on: nil, speaking: false)
        let other = ActorSeen(id: "actor-other", name: "OtherAI", voice: nil, working_on: nil, speaking: false)
        cursors.know([drew, other], connected: ["actor-drew", "actor-other"])
        cursors.step(pointer: CGPoint(x: 400, y: 400), pressed: false, now: 1.0)
        #expect(cursors.shown.isEmpty, "both cursors start hidden when all cursors are off")

        // Quiet MCP AI (zero AIAtWork rows, cold start!) calls xdive_cursor(show: "all", play: "wave") in ONE call.
        let askData = Data(#"{"cmd_id":"c_join_1","by":"actor-drew","show":"all","play":"wave"}"#.utf8)
        let ask = try JSONDecoder().decode(CursorChange.self, from: askData)
        let reply = try cursors.change(ask, place: nil)

        #expect(reply.contains("Drew is shown"), "reply confirms Drew joined: \(reply)")
        #expect(cursors.shown.map { $0.actor.id } == ["actor-drew"], "ONLY Drew materialized; OtherAI stays hidden")
        #expect(cursors.shown.first?.arrow != nil || cursors.shown.first?.face != nil, "wave motion actually triggered on joined cursor")
        #expect(!settings.showsEverybody, "global hide-all toggle stays intact for everyone else")
    }

    /// Whoever had switched off that their AIs see xDive's windows still has it off after the update.
    @Test func aChoiceFromBeforeThePolicyMovesIntoItOnce() throws {
        for see in [false, true] {
            let name = "ai.xdive.tests.policy.\(UUID().uuidString)", old = try #require(UserDefaults(suiteName: name))
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(name).json")
            defer { old.removePersistentDomain(forName: name); try? FileManager.default.removeItem(at: file) }
            let policy = WindowPolicyStore(fileURL: file), xdive = WindowPolicyTarget(bundleID: "ai.xdive.app", app: "xDive")
            policy.takeOver("seeXdive", from: old, for: "ai.xdive.app")
            #expect(policy.maySee(target: xdive) && !FileManager.default.fileExists(atPath: file.path), "nobody chose anything")
            old.set(see, forKey: "seeXdive")
            policy.takeOver("seeXdive", from: old, for: "ai.xdive.app")
            #expect(policy.maySee(target: xdive) == see && old.object(forKey: "seeXdive") == nil)
            #expect(WindowPolicyStore(fileURL: file).maySee(target: xdive) == see, "also after a restart")
            policy.letOwnAIsSee("ai.xdive.app", !see)
            policy.takeOver("seeXdive", from: old, for: "ai.xdive.app")
            #expect(policy.maySee(target: xdive) == !see, "what somebody chooses later stays")
        }
    }
}
