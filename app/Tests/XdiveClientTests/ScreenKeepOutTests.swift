import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
@testable import XdiveClient
import XdiveCore

/// What a whole-screen share may show. Pure: no capture, no windows opened.
@Suite struct ScreenKeepOutTests {
    static let xdive: Int32 = 900

    static let mail = ScreenKeepOutApp(processID: 10, bundleID: "com.apple.mail", name: "Mail")
    static let notes = ScreenKeepOutApp(processID: 11, bundleID: "com.apple.Notes", name: "Notes")
    static let bank = ScreenKeepOutApp(processID: 12, bundleID: "com.example.bank", name: "Bank")
    static let me = ScreenKeepOutApp(processID: xdive, bundleID: "ai.xdive.app", name: "xDive")

    @Test func nothingKeptOutShowsEveryAllowedAppIncludingXDive() {
        let policy = WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("keepout-\(UUID().uuidString).json"), initial: .starter)
        let picture = ScreenKeepOut.picture(
            apps: [Self.mail, Self.notes, Self.me], windows: [],
            keptOut: ScreenKeepOutInputs(), ownProcessID: Self.xdive, policy: policy
        )
        #expect(picture.shownProcessIDs == [10, 11, Self.xdive])
        #expect(picture.leftOutWindowIDs.isEmpty)
    }

    @Test func ownPreviewExcludesItsProcessWithoutChangingOtherKeepOutChoices() {
        let policy = WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("keepout-\(UUID().uuidString).json"), initial: .starter)
        let room = ScreenKeepOutWindow(windowID: 9, processID: Self.xdive, title: "Everybody")
        let privateMail = ScreenKeepOutWindow(windowID: 101, processID: 10, title: "Private")
        let picture = ScreenKeepOut.picture(
            apps: [Self.mail, Self.notes, Self.bank, Self.me], windows: [room, privateMail],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"], windowIDs: [101]),
            ownProcessID: Self.xdive, policy: policy, actorScope: "owner_ai", excludeOwnProcess: true
        )
        #expect(picture.shownProcessIDs == [10, 11])
        #expect(picture.leftOutWindowIDs == [101])
    }

    @Test func onlyTheOwnPreviewRequestsFeedbackExclusion() {
        #expect(ActorSurfaceOutput.own { _ in }.isOwnPreview)
        #expect(!ActorSurfaceOutput.buffers { _, _ in }.isOwnPreview)
        #expect(!ActorSurfaceOutput.images { _ in }.isOwnPreview)
    }

    @Test func anEmptyListGivesAnEmptyPicture() {
        let picture = ScreenKeepOut.picture(apps: [], windows: [], keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"]), ownProcessID: Self.xdive)
        #expect(picture == ScreenKeepOutPicture(shownProcessIDs: [], leftOutWindowIDs: []))
    }

    @Test func aKeptOutAppOpenedLaterIsLeftOut() {
        // The owner kept the bank out before the share. It opens mid-share: the next look at the apps must still leave it out.
        let later = ScreenKeepOutApp(processID: 40, bundleID: "com.example.bank", name: "Bank")
        let picture = ScreenKeepOut.picture(
            apps: [Self.mail, later], windows: [],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"]), ownProcessID: Self.xdive
        )
        #expect(picture.shownProcessIDs == [10])
    }

    @Test func oneAppWithTwoProcessesGoesOutWhole() {
        let helper = ScreenKeepOutApp(processID: 21, bundleID: "com.example.bank", name: "Bank Helper")
        let main = ScreenKeepOutApp(processID: 20, bundleID: "com.example.bank", name: "Bank")
        let window = ScreenKeepOutWindow(windowID: 300, processID: 21, title: "Login")
        let picture = ScreenKeepOut.picture(
            apps: [main, helper, Self.mail], windows: [window],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"]), ownProcessID: Self.xdive
        )
        #expect(picture.shownProcessIDs == [10])
        #expect(picture.leftOutWindowIDs.isEmpty, "a window of a kept-out app is not listed: the app is not shown")
    }

    @Test func aKeptOutWindowOfAShownAppIsLeftOutAndTheRestOfTheAppStaysIn() {
        let kept = ScreenKeepOutWindow(windowID: 101, processID: 10, title: "Private draft")
        let open = ScreenKeepOutWindow(windowID: 102, processID: 10, title: "Inbox")
        let picture = ScreenKeepOut.picture(
            apps: [Self.mail], windows: [kept, open],
            keptOut: ScreenKeepOutInputs(windowIDs: [101]), ownProcessID: Self.xdive
        )
        #expect(picture.shownProcessIDs == [10])
        #expect(picture.leftOutWindowIDs == [101])
    }

    @Test func anAppWithNoBundleIDIsShownAndOnlyItsKeptOutWindowIsLeftOut() {
        let nameless = ScreenKeepOutApp(processID: 55, bundleID: nil, name: "Tool")
        let window = ScreenKeepOutWindow(windowID: 555, processID: 55, title: "Tool window")
        // It cannot be kept out by bundle id, so a bundle-id choice never removes it.
        let byBundle = ScreenKeepOut.picture(
            apps: [nameless], windows: [window],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"]), ownProcessID: Self.xdive
        )
        #expect(byBundle.shownProcessIDs == [55])
        #expect(byBundle.leftOutWindowIDs.isEmpty)
        let byWindow = ScreenKeepOut.picture(
            apps: [nameless], windows: [window],
            keptOut: ScreenKeepOutInputs(windowIDs: [555]), ownProcessID: Self.xdive
        )
        #expect(byWindow.shownProcessIDs == [55])
        #expect(byWindow.leftOutWindowIDs == [555])
    }

    @Test func xDiveCanBeHiddenViaGenericKeepOutOrPolicyLikeAnyApp() {
        let myWindow = ScreenKeepOutWindow(windowID: 9, processID: Self.xdive, title: "xDive")
        let policy = WindowPolicyStore(fileURL: FileManager.default.temporaryDirectory.appendingPathComponent("keepout-\(UUID().uuidString).json"), initial: .starter)
        let picture = ScreenKeepOut.picture(
            apps: [Self.me], windows: [myWindow],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["ai.xdive.app"]), ownProcessID: Self.xdive, policy: policy
        )
        #expect(picture.shownProcessIDs.isEmpty)
        #expect(picture.leftOutWindowIDs.isEmpty)
    }

    @Test func storeRemembersAppsByBundleID() throws {
        let suite = try #require(UserDefaults(suiteName: "ai.xdive.test.keepout.\(UUID().uuidString)"))
        #expect(ScreenKeepOutStore.load(suite).isEmpty)
        ScreenKeepOutStore.save(["com.example.bank": "Bank"], suite)
        #expect(ScreenKeepOutStore.load(suite) == ["com.example.bank": "Bank"])
    }

    /// SCStream.h: a window in exceptingWindows is shown when its app is not in the included list. So a kept-out window
    /// of a kept-out app must not be listed as left out (it would then show), and its app must not be shown.
    @Test func aKeptOutWindowOfAKeptOutAppIsNeitherShownNorListed() {
        let kept = ScreenKeepOutWindow(windowID: 310, processID: 12, title: "Login")
        let picture = ScreenKeepOut.picture(
            apps: [Self.bank], windows: [kept],
            keptOut: ScreenKeepOutInputs(bundleIDs: ["com.example.bank"], windowIDs: [310]), ownProcessID: Self.xdive
        )
        #expect(picture.shownProcessIDs.isEmpty)
        #expect(picture.leftOutWindowIDs.isEmpty)
    }

    @Test func twoProcessesOfOneAppAreOneRowWithAllTheirWindows() {
        let main = ScreenKeepOutApp(processID: 20, bundleID: "com.example.bank", name: "Bank")
        let helper = ScreenKeepOutApp(processID: 21, bundleID: "com.example.bank", name: "Bank Helper")
        let rows = ScreenKeepOut.rows(
            ScreenKeepOutSnapshot(apps: [main, helper], windows: [
                ScreenKeepOutWindow(windowID: 301, processID: 20, title: "Accounts"),
                ScreenKeepOutWindow(windowID: 302, processID: 21, title: "Login"),
            ]),
            ownProcessID: Self.xdive, remembered: [:]
        )
        #expect(rows.count == 1)
        #expect(rows.first?.id == "com.example.bank")
        #expect(rows.first?.windows.map(\.windowID) == [301, 302])
    }

    @Test func aRememberedAppThatIsClosedIsStillListedByItsSavedName() {
        let rows = ScreenKeepOut.rows(
            ScreenKeepOutSnapshot(apps: [Self.mail], windows: []), ownProcessID: Self.xdive,
            remembered: ["com.example.bank": "Bank", "com.apple.mail": "Mail"]
        )
        #expect(rows.map(\.name) == ["Bank", "Mail"])
        let bank = rows.first { $0.bundleID == "com.example.bank" }
        #expect(bank?.windows.isEmpty == true)
    }

    @Test func xDiveIsListedLikeAnyOtherAppAndAnAppWithNoBundleIDIsItsOwnRow() {
        let nameless = ScreenKeepOutApp(processID: 55, bundleID: nil, name: "Tool")
        let rows = ScreenKeepOut.rows(
            ScreenKeepOutSnapshot(apps: [Self.me, nameless], windows: [ScreenKeepOutWindow(windowID: 555, processID: 55, title: "Tool window")]),
            ownProcessID: Self.xdive, remembered: [:]
        )
        #expect(Set(rows.map(\.id)) == ["ai.xdive.app", "process-55"])
        let tool = rows.first { $0.id == "process-55" }
        #expect(tool?.bundleID == nil)
        #expect(tool?.windows.map(\.windowID) == [555])
    }

    /// The first update is slow. A newer choice made meanwhile never overlaps it, and is applied after it, so the older
    /// choice is never the last one applied.
    @MainActor
    @Test func onlyOneChoiceIsAppliedAtATimeAndTheNewestIsLast() async {
        final class Log: @unchecked Sendable {
            var applied: [ScreenKeepOutInputs] = []
            var gate: CheckedContinuation<Void, Never>?
        }
        let log = Log()
        let token = ActorSurfaceStreamToken { }
        token.attachKeepOut { inputs in
            log.applied.append(inputs)
            if log.applied.count == 1 {
                await withCheckedContinuation { log.gate = $0 }
            }
            return nil
        }
        let applier = ScreenKeepOutApplier(apply: { await token.updateKeepOut($0) }, onFailure: { _ in })
        let older = ScreenKeepOutInputs(bundleIDs: ["com.example.bank"])
        let newer = ScreenKeepOutInputs()
        let first = Task { await applier.request(older) }
        while log.gate == nil { await Task.yield() }
        await applier.request(newer)
        #expect(log.applied == [older], "the second request did not overlap the first")
        log.gate?.resume()
        await first.value
        #expect(log.applied == [older, newer], "the newest choice is applied last")
    }

    /// A password manager opens its first window while the screen is shared. macOS shows it until the filter leaves it out.
    @Test func noPictureGoesOutUntilTheFilterLeavesOutAManagerThatOpened() async throws {
        final class Now: @unchecked Sendable { var windows: [CGWindowID: pid_t] = [1: 8], follows = 0 }
        let now = Now(), state = ShareFilterState(.init(filter: SCContentFilter(), key: "all", isLeftOut: { _ in false }), keptOut: .init())
        state.watch = ManagerWatch(windows: { now.windows.keys.sorted() }, owner: { now.windows[$0] }, isOne: { $0 == 7 }, isLeftOut: { state.current().isLeftOut(.init(pid: $0, rect: .zero)) })
        state.follow = { now.follows += 1; try? await Task.sleep(for: .milliseconds(20)) }
        let time = { ScreenCapturer.nanoseconds(mach_absolute_time()) }
        #expect(!state.isFromBefore(time()))
        now.windows[2] = 7
        for _ in 0..<3 { #expect(state.isFromBefore(time())) }
        try await Task.sleep(for: .milliseconds(10))
        #expect(now.follows == 1, "it is brought up to date once at a time")
        let before = time()
        await state.set(.init(filter: SCContentFilter(), key: "all but 7", isLeftOut: { $0.pid == 7 }))
        #expect(state.isFromBefore(before) && !state.isFromBefore(time()), "one from before may still have it in it")
    }

    @Test func aLateChangeNeverBringsBackAnEarlierChoice() async {
        final class Log: @unchecked Sendable { var all: [String] = [] }
        let log = Log(), state = ShareFilterState(.init(filter: SCContentFilter(), key: "", isLeftOut: { _ in false }), keptOut: .init())
        func change(_ slowly: Bool) -> Task<String?, Never> {
            Task {
                await state.inTurn {
                    let choice = state.keptOut.bundleIDs.sorted().joined()
                    if slowly { try? await Task.sleep(for: .milliseconds(60)) }
                    log.all.append(choice)
                    return nil
                }
            }
        }
        let first = change(true)
        try? await Task.sleep(for: .milliseconds(20))
        state.keptOut = .init(bundleIDs: ["bank"])
        _ = await (change(false).value, first.value)
        #expect(log.all == ["", "bank"])
    }
}
