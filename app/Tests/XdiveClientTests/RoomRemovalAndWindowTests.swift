import AppKit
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

/// Seen on a Mac: eighteen helpers and hidden leftovers stood above the window somebody was looking for.
@Test func onlyWhatAPersonCallsAWindowIsOffered() {
    func isOffered(_ title: String, _ kind: NSApplication.ActivationPolicy?, there: Bool, layer: Int = 0, size: CGSize = CGSize(width: 900, height: 600), app: String = "Notes") -> Bool {
        ActorSurfaceWindowCandidate(windowID: 1, appName: app, title: title, bounds: CGRect(origin: .zero, size: size), isOnScreen: there).isForPeople(layer: layer, kind: kind)
    }
    #expect(isOffered("Shopping", .regular, there: true))
    #expect(isOffered("Shopping", .regular, there: false), "on another desktop, or behind others")
    #expect(isOffered("", .regular, there: true), "some apps give their window no name")
    #expect(isOffered("Trial", .accessory, there: true), "a window of a menu bar app")
    #expect(!isOffered("", .regular, there: false), "a leftover nobody can see")
    #expect(!isOffered("", .accessory, there: true))
    #expect(!isOffered("Trial", .accessory, there: false))
    #expect(!isOffered("Panel", .prohibited, there: true), "a helper of macOS")
    #expect(!isOffered("Panel", nil, there: true), "a helper that isn't an app at all")
    #expect(!isOffered("Item-0", .regular, there: true, layer: 25), "a sign in the menu bar")
    #expect(!isOffered("Dot", .regular, there: true, size: CGSize(width: 40, height: 40)))
    #expect(!isOffered("Screen Recording", .regular, there: true, app: ""))
}
