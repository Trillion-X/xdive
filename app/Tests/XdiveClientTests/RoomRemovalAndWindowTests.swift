import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

@Test func aRemovalIsRecognisedAheadOfTheQueue() {
    #expect(RoomVideoSender.isRemoval("acl.updated", ["revoked": true, "actor_id": "owen"]))
    #expect(RoomVideoSender.isRemoval("room.revoked", [:]))
    #expect(!RoomVideoSender.isRemoval("acl.updated", ["revoked": false, "actor_id": "owen"]))
    #expect(!RoomVideoSender.isRemoval("acl.updated", ["actor_id": "owen"]))
    #expect(!RoomVideoSender.isRemoval("peer.joined", ["revoked": true]))
    #expect(!RoomVideoSender.isRemoval("webrtc.offer", [:]))
}

private func window(_ id: CGWindowID, app: String, bundle: String? = nil, title: String = "") -> ActorSurfaceWindowCandidate {
    ActorSurfaceWindowCandidate(windowID: id, appName: app, bundleIdentifier: bundle, title: title, bounds: .zero)
}

@Test func theWindowPickedByIdIsTheOneShared() {
    // Two windows of one app: the choice is the second one, and it is the one that comes back.
    let windows = [window(10, app: "Notes", title: "Draft"), window(20, app: "Notes", title: "Budget")]
    #expect(RoomWindowChoice.pick("20", in: windows, excludingBundleID: nil)?.windowID == 20)
    #expect(RoomWindowChoice.pick("10", in: windows, excludingBundleID: nil)?.windowID == 10)
}

@Test func aWindowThatIsGoneSharesNothingAndNeverMovesToAnother() {
    let windows = [window(10, app: "Notes"), window(20, app: "Notes")]
    #expect(RoomWindowChoice.pick("99", in: windows, excludingBundleID: nil) == nil)
    #expect(RoomWindowChoice.pick("", in: windows, excludingBundleID: nil) == nil)
    #expect(RoomWindowChoice.pick("Notes", in: windows, excludingBundleID: nil) == nil)
}

@Test func aDisplayChoiceIsNotClearedWhenTheScopeIsNotAWindow() {
    #expect(RoomWindowChoice.choiceAfterRefresh(scopeID: "display", chosen: "Studio Display", windows: []) == "Studio Display")
    #expect(RoomWindowChoice.choiceAfterRefresh(scopeID: "entire_screen", chosen: "", windows: []) == "")
}

@Test func aWindowChoiceIsKeptWhileItsWindowIsOpenAndClearedWhenItIsNot() {
    let windows = [window(10, app: "Notes")]
    #expect(RoomWindowChoice.choiceAfterRefresh(scopeID: "window", chosen: "10", windows: windows) == "10")
    #expect(RoomWindowChoice.choiceAfterRefresh(scopeID: "window", chosen: "77", windows: windows) == "")
}

@Test func windowSharingFollowsGenericWindowPolicyNotHardcodedXdiveExclusion() {
    let windows = [window(5, app: "xDive", bundle: "ai.xdive.app")]
    let hiddenPolicy = WindowPolicyStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("room-win-\(UUID().uuidString).json"),
        initial: WindowPolicyDocument(version: 1, rules: [
            WindowPolicyRule(id: "hide-xdive-share", label: "xDive", match: WindowPolicyMatch(bundleID: "ai.xdive.app", app: "xDive"), actorScope: "share", see: .hide, act: .block),
        ])
    )
    let openPolicy = WindowPolicyStore(
        fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("room-win-open-\(UUID().uuidString).json"),
        initial: .starter
    )
    #expect(RoomWindowChoice.pick("5", in: windows, excludingBundleID: "ai.xdive.app", policy: hiddenPolicy) == nil)
    #expect(RoomWindowChoice.pick("5", in: windows, excludingBundleID: "ai.xdive.app", policy: openPolicy)?.windowID == 5)
}
