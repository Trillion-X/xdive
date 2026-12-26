import AppKit
import Foundation
import Testing
@testable import XdiveClient
@testable import XdiveCore

@Suite struct AXSearchTests {
    @Test func targetSetButNotFoundReadsNoApp() {
        // Whatever app is frontmost, a missing target never falls back to it.
        let missing = "freefall-no-such-app-\(UUID().uuidString)"
        #expect(AXSearch.app(target: missing) == nil)
        let m = Mapping(shotW: 1280, shotH: 831, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2))
        let found = AXSearch.collect(of: AXSearch.app(target: missing), mapping: m, limit: 300, maxNodes: 4000)
        #expect(found.elements.isEmpty && !found.truncated)
        #expect(AXSearch.windowRects(of: AXSearch.app(target: missing), mapping: m).isEmpty)
    }

    @Test func aProgramIsFoundByAnyLetterCaseOrWithOrWithoutSpaces() {
        #expect(Apps.sameName("Control Center", "control center"))
        #expect(Apps.sameName("Control Center", "controlcenter"))
        #expect(Apps.sameName("Dock", "DOCK"))
        #expect(!Apps.sameName("Notes", "Note"))
        #expect(!Apps.sameName(nil, "Dock"))
    }

    @Test func aProgramWithoutAWindowIsReadAsAWhole() throws {
        let view = ScreenView(mapping: Mapping(shotW: 1280, shotH: 831, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2)))
        let windowless = Process()
        windowless.executableURL = URL(fileURLWithPath: "/bin/sleep")
        windowless.arguments = ["5"]
        try windowless.run()
        defer { windowless.terminate() }
        let root = AXNode.application(pid: windowless.processIdentifier)
        #expect(AXSearch.startingPlaces(of: root, view: view, bar: nil).isEmpty)
        #expect(AXSearch.placesByName(of: root, view: view).first?.node.isSameElement(as: root) == true)
    }

    @Test func boundTargetThatExitedReadsNoApp() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sleep")
        p.arguments = ["5"]
        try p.run()
        let id = try #require(ProcessIdentity.of(p.processIdentifier))
        // A command-line process is no NSRunningApplication, so nil is fine
        // here; it must never be some other process.
        let alive = AXSearch.app(target: "sleep", bound: id)
        #expect(alive == nil || alive?.processIdentifier == p.processIdentifier)
        p.terminate()
        p.waitUntilExit()
        #expect(AXSearch.app(target: "sleep", bound: id) == nil)  // never another process, never the frontmost app
    }

    @Test func boundTargetWinsOverName() throws {
        let me = ProcessInfo.processInfo.processIdentifier
        let id = try #require(ProcessIdentity.of(me))
        // The name points at Finder; only the bound instance (or nothing, as
        // the test runner is no GUI app) may be read, never Finder.
        let a = AXSearch.app(target: "Finder", bound: id)
        #expect(a == nil || a?.processIdentifier == me)
        #expect(a?.bundleIdentifier != "com.apple.finder")
    }

    /// "One app" in Settings: while that app is closed, and while none is picked yet, nothing of any other app gets out.
    @Test(arguments: ["xdive-no-such-app", nil]) @MainActor func theOneAppThatIsNotThereTellsNothingOfAnother(picked: String?) async throws {
        var config = SessionConfig()
        (config.captureMode, config.targetApp, config.captureEnabled) = (.app, picked, false)
        let session = ClientSession(config: config)
        var sent = [Envelope]()
        session.connection.sentTap = { sent.append($0) }
        session.latest = Mapping(shotW: 1280, shotH: 831, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1512, heightPt: 982, scale: 2))
        session.publishState(force: true)
        let state = try #require(try sent.last { $0.type == EventType.clientState }?.payload(ClientState.self))
        #expect(state.frontmost_app == nil && state.frontmost_bundle == nil && state.ax_focus == nil)
        session.answerAX(AXQuery(query_id: "q", app: "Finder"))
        while !sent.contains(where: { $0.type == EventType.axResult }) { try await Task.sleep(for: .milliseconds(5)) }
        let list = try #require(try sent.last { $0.type == EventType.axResult }?.payload(AXResult.self))
        #expect(list.app == session.config.onlyApp && list.elements.isEmpty && list.windows?.isEmpty != false)
        // Nor does a click or a key reach one, or a check of what a step did.
        let hands = session.executor
        #expect(hands.targetPID(at: nil) == nil && hands.targetPID(at: CGPoint(x: 400, y: 300)) == nil && hands.restrictClicksToTarget)
        #expect(hands.windowStack() == nil && hands.keyTarget() == nil && session.simulation.targetPID(at: nil) == nil)
        #expect(ClientSession.checkedApp(session.config.onlyApp, nil) == nil)
    }

    @Test func stateReportsNoOtherFrontmostAppWhileATargetIsSet() {
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: true, targetPID: 20) == nil)
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: true, targetPID: nil) == nil)
        #expect(ClientSession.reportedFrontmost(name: "FixtureApp", pid: 20, hasTarget: true, targetPID: 20) == "FixtureApp")
        #expect(ClientSession.reportedFrontmost(name: "Mail", pid: 10, hasTarget: false, targetPID: nil) == "Mail")
    }

    /// Dev #353 review: in Background mode keys go to the app last acted on.
    /// The bundle id is sent only while that app is the one in front.
    @Test func theBundleIdIsSentOnlyWhileKeysGoToTheAppInFront() {
        let notes = "com.apple.Notes"
        #expect(ClientSession.reportedBundle(notes, frontPID: 10, keysPID: 10) == notes)
        #expect(ClientSession.reportedBundle(notes, frontPID: 10, keysPID: 20) == nil)  // keys go to a chat app behind
        #expect(ClientSession.reportedBundle(notes, frontPID: 10, keysPID: nil) == nil)
        #expect(ClientSession.reportedBundle(notes, frontPID: nil, keysPID: 10) == nil)
        #expect(ClientSession.reportedBundle(nil, frontPID: 10, keysPID: 10) == nil)
        #expect(ClientSession.reportedBundle(String(repeating: "a", count: 256), frontPID: 10, keysPID: 10) == nil)
        #expect(ClientSession.reportedBundle(String(repeating: "a", count: 255), frontPID: 10, keysPID: 10) != nil)
    }

    @Test func aSearchFieldIsReportedByItsSubroleNeverByItsLabel() {
        #expect(AXSearch.reportedRole(role: "AXTextField", subrole: "AXSearchField") == "AXSearchField")
        #expect(AXSearch.reportedRole(role: "AXTextField", subrole: "") == "AXTextField")
        #expect(AXSearch.reportedRole(role: "AXTextArea", subrole: "AXSearchField") == "AXTextArea")
        #expect(AXSearch.reportedRole(role: "AXButton", subrole: "AXSearchField") == "AXButton")
    }

    @Test func secureFieldsAreNeverListed() {
        #expect(AXSearch.isSecure(role: "AXTextField", subrole: "AXSecureTextField"))
        #expect(AXSearch.isSecure(role: "AXSecureTextField", subrole: ""))
        #expect(!AXSearch.isSecure(role: "AXTextField", subrole: ""))
    }
}
