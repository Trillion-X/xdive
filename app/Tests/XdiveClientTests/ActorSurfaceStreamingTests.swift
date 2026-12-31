import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
import XdiveCore
@testable import XdiveClient

final class MockVirtualDisplayBackend: VirtualDisplayBackend, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextDisplayID: CGDirectDisplayID = 9001
    var createdSpecs: [String: VirtualDisplaySpec] = [:]
    var destroyedIDs: [CGDirectDisplayID] = []
    /// How often macOS still ignores where it should stand.
    var ignores = 0
    private(set) var asks = 0
    func standAside(_ handles: [VirtualDisplayHandle]) -> Bool { lock.withLock { ignores == 0 } }
    func putAside(_ handles: [VirtualDisplayHandle]) { lock.withLock { (ignores, asks) = (max(0, ignores - 1), asks + 1) } }
    var terminationHandlers: [String: @Sendable () -> Void] = [:]

    init(available: Bool = true) {
        self.available = available
    }

    var isAvailable: Bool {
        lock.lock()
        defer { lock.unlock() }
        return available
    }

    func createDisplay(
        actorID: String,
        spec: VirtualDisplaySpec,
        onTerminated: (@Sendable () -> Void)?
    ) -> VirtualDisplayHandle? {
        lock.lock()
        defer { lock.unlock() }
        guard available else { return nil }
        let did = nextDisplayID
        nextDisplayID += 1
        createdSpecs[actorID] = spec
        if let onTerminated {
            terminationHandlers[actorID] = onTerminated
        }
        return VirtualDisplayHandle(actorID: actorID, displayID: did, spec: spec)
    }

    func destroyDisplay(_ handle: VirtualDisplayHandle) {
        handle.invalidate()
        lock.lock()
        destroyedIDs.append(handle.displayID)
        lock.unlock()
    }

    func resize(_ handle: VirtualDisplayHandle, width: UInt32, height: UInt32) -> VirtualDisplayHandle? {
        VirtualDisplayHandle(actorID: handle.actorID, displayID: handle.displayID, spec: VirtualDisplaySpec(name: handle.spec.name, width: width, height: height, serialNumber: handle.spec.serialNumber))
    }

    func simulateTermination(actorID: String) {
        lock.lock()
        let handler = terminationHandlers.removeValue(forKey: actorID)
        lock.unlock()
        handler?()
    }
}

private final class MockCaptureBackend: ActorSurfaceCaptureBackend, @unchecked Sendable {
    struct StartRecord: Equatable {
        let actorID: String
        let providerID: String
        let displayID: CGDirectDisplayID?
        let windowID: CGWindowID?
        let maxEdgePx: Int
        let maxFPS: Int
    }

    private let lock = NSLock()
    var screenRecordingGranted: Bool
    var candidates: [ActorSurfaceWindowCandidate]
    var starts: [StartRecord] = []
    var stopCount: Int = 0
    var frameCallbacks: [String: @Sendable (ActorSurfaceFrame) -> Void] = [:]
    var endedCallbacks: [String: @Sendable (String) -> Void] = [:]
    var failDisplayStarts: Bool = false

    init(screenRecordingGranted: Bool = true, candidates: [ActorSurfaceWindowCandidate] = []) {
        self.screenRecordingGranted = screenRecordingGranted
        self.candidates = candidates
    }

    var hasScreenRecordingAccess: Bool {
        lock.withLock { screenRecordingGranted }
    }

    func hasStart(actorID: String, maxEdgePx: Int, maxFPS: Int) -> Bool {
        lock.withLock {
            starts.contains { $0.actorID == actorID && $0.maxEdgePx == maxEdgePx && $0.maxFPS == maxFPS }
        }
    }

    func startCount() -> Int {
        lock.withLock { starts.count }
    }

    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] {
        lock.withLock { candidates }
    }

    func startWindowStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        lock.withLock {
            starts.append(StartRecord(
                actorID: actorID,
                providerID: "desktop_independent_window",
                displayID: nil,
                windowID: candidate.windowID,
                maxEdgePx: maxEdgePx,
                maxFPS: maxFPS
            ))
            frameCallbacks[actorID] = onFrame
            endedCallbacks[actorID] = onEnded
        }

        return ActorSurfaceStreamToken { [weak self] in
            self?.recordStop()
        }
    }

    func startDisplayStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        let shouldFail = lock.withLock { () -> Bool in
            if failDisplayStarts { return true }
            starts.append(StartRecord(
                actorID: actorID,
                providerID: "virtual_display",
                displayID: displayID,
                windowID: nil,
                maxEdgePx: maxEdgePx,
                maxFPS: maxFPS
            ))
            frameCallbacks[actorID] = onFrame
            endedCallbacks[actorID] = onEnded
            return false
        }
        guard !shouldFail else { return nil }

        return ActorSurfaceStreamToken { [weak self] in
            self?.recordStop()
        }
    }

    private func recordStop() {
        lock.withLock { stopCount += 1 }
    }

    func emitFrame(_ frame: ActorSurfaceFrame) {
        let cb = lock.withLock { frameCallbacks[frame.actorID] }
        cb?(frame)
    }

    func emitEnded(actorID: String, reason: String) {
        let cb = lock.withLock { endedCallbacks[actorID] }
        cb?(reason)
    }
}

private func makeSyntheticImage(width: Int = 320, height: Int = 200) throws -> CGImage {
    let cs = CGColorSpaceCreateDeviceRGB()
    let ctx = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    ctx.setFillColor(CGColor(srgbRed: 0.12, green: 0.18, blue: 0.28, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return try #require(ctx.makeImage())
}

@Suite struct ActorSurfaceStreamingTests {

    @Test func coreGraphicsVirtualDisplayRuntimeClassesAreDiscoverableWithoutCreatingDisplays() {
        // Pure read-only NSClassFromString availability check — creates 0 displays, steals 0 focus.
        let hasClasses = NSClassFromString("CGVirtualDisplay") != nil
            && NSClassFromString("CGVirtualDisplayDescriptor") != nil
            && NSClassFromString("CGVirtualDisplaySettings") != nil
            && NSClassFromString("CGVirtualDisplayMode") != nil
        #expect(CoreGraphicsVirtualDisplayBackend.shared.isAvailable == (AIDesktops.areOn && hasClasses))
    }

    @Test func windowMatcherBatchDisambiguatesMultipleActorsAndHonorsPinsWithoutStealingWindows() {
        let xdiveActor = ActorSeen(id: "a1", name: "Claude Code in xdive", voice: nil, working_on: "Editing SwiftUI", speaking: false, provider: "claude", on_call: true)
        let rustActor = ActorSeen(id: "a2", name: "Codex in trillion-rust", voice: nil, working_on: "Cargo test", speaking: false, provider: "openai", on_call: true)
        let headlessActor = ActorSeen(id: "a3", name: "Subagent 9", voice: nil, working_on: "Summarizing transcript", speaking: false, provider: nil, on_call: true)
        let pinnedMissingActor = ActorSeen(id: "a4", name: "Dia Researcher", voice: nil, working_on: "Checking Dia", speaking: false, provider: "antigravity", on_call: true)

        let candidates: [ActorSurfaceWindowCandidate] = [
            ActorSurfaceWindowCandidate(windowID: 10, appName: "xdive", bundleIdentifier: "ai.xdive.app", title: "Live surfaces", bounds: CGRect(x: 0, y: 0, width: 800, height: 600)),
            ActorSurfaceWindowCandidate(windowID: 20, appName: "T3 Code", bundleIdentifier: "dev.t3.code", title: "xdive — SurfaceViewerWindow.swift", bounds: CGRect(x: 0, y: 0, width: 1200, height: 800)),
            ActorSurfaceWindowCandidate(windowID: 30, appName: "Ghostty", bundleIdentifier: "com.mitchellh.ghostty", title: "trillion-rust — cargo test", bounds: CGRect(x: 0, y: 0, width: 1000, height: 700)),
            ActorSurfaceWindowCandidate(windowID: 40, appName: "Dia", bundleIdentifier: "company.thebrowser.dia", title: "Docs", bounds: CGRect(x: 0, y: 0, width: 1280, height: 800)),
        ]

        let matched = ActorSurfaceWindowMatcher.matchBatch(
            for: [xdiveActor, rustActor, headlessActor, pinnedMissingActor],
            in: candidates,
            pinnedWindowIDs: [pinnedMissingActor.id: 999] // pinned window already closed
        )

        #expect(matched[xdiveActor.id]?.windowID == 20)
        #expect(matched[rustActor.id]?.windowID == 30)
        #expect(matched[headlessActor.id] == nil, "Headless actor with no matching window must degrade honestly to nil")
        #expect(matched[pinnedMissingActor.id] == nil, "Closed pinned window must not silently hijack another window")
    }

    @Test func oneWindowForManyChatsBelongsOnlyToTheChatInItsTitle() {
        let nova = ActorSeen(id: "n", name: "Nova", voice: nil, working_on: "Writing in Notes", speaking: false, sessionTitle: "Night build")
        let kai = ActorSeen(id: "k", name: "Kai", voice: nil, working_on: "Writing in Notes", speaking: false, sessionTitle: "Travel plans")
        func window(_ title: String) -> ActorSurfaceWindowCandidate {
            ActorSurfaceWindowCandidate(windowID: 20, appName: "Notes", bundleIdentifier: "com.apple.Notes", title: title,
                                        bounds: CGRect(x: 0, y: 0, width: 900, height: 600))
        }
        let named = ActorSurfaceWindowMatcher.matchBatch(for: [nova, kai], in: [window("Travel plans")])
        #expect(named[kai.id]?.windowID == 20 && named[nova.id] == nil)

        let unnamed = [window("Untitled")]
        #expect(ActorSurfaceWindowMatcher.matchBatch(for: [nova, kai], in: unnamed).isEmpty)
        #expect(ActorSurfaceWindowMatcher.matchBatch(for: [nova], among: [kai], in: unnamed).isEmpty)
        #expect(ActorSurfaceWindowMatcher.matchBatch(for: [nova], among: [kai], in: [window("Travel plans")]).isEmpty)
        #expect(ActorSurfaceWindowMatcher.matchBatch(for: [nova], in: unnamed)[nova.id]?.windowID == 20)
        #expect(ActorSurfaceWindowMatcher.matchBatch(for: [nova], in: unnamed, pinnedWindowIDs: ["k": 20]).isEmpty, "It was chosen for Kai, whom nobody asks for now.")
    }

    @MainActor
    @Test func streamHubStreamsVirtualDisplaysAndIsolatedWindowsAndFallsBackHonestlyWithZeroFakeFrames() async throws {
        let vdBackend = MockVirtualDisplayBackend(available: true)
        let desktops = AIDesktops(backend: vdBackend, places: FakePlaces(anyScreen: CGRect(x: -1280, y: 0, width: 1280, height: 800)), mover: FakeMover())
        let windowCand = ActorSurfaceWindowCandidate(
            windowID: 101,
            appName: "Ghostty",
            bundleIdentifier: "com.mitchellh.ghostty",
            title: "trillion-rust",
            bounds: CGRect(x: 0, y: 0, width: 1100, height: 740)
        )
        let capBackend = MockCaptureBackend(screenRecordingGranted: true, candidates: [windowCand])
        let hub = ActorSurfaceStreamHub(desktops: desktops, captureBackend: capBackend)

        let virtualActor = ActorSeen(id: "present:v1", name: "Isolated Builder", voice: nil, working_on: "Testing isolated display", speaking: false, provider: "claude", on_call: true)
        let windowActor = ActorSeen(id: "present:w1", name: "Codex in trillion-rust", voice: nil, working_on: "Running cargo test", speaking: false, provider: "openai", on_call: true)
        let unattachedActor = ActorSeen(id: "present:u1", name: "Voice Helper", voice: "af_heart", working_on: "Drafting summary", speaking: true, provider: nil, on_call: true)

        let desk = desktops.open(name: "Builder", ownerID: virtualActor.id)
        #expect(await desktops.ready(desk) != nil)

        // Before viewer opens: strictly 0 Hz (0 active streams)
        #expect(hub.activeStreamCount == 0)

        // Open multi-actor live view
        hub.setActiveTargets([windowActor, unattachedActor], desktops: [desk], tierID: "live", maxEdgePx: 640, targetFPS: 8)
        for _ in 0..<40 where hub.activeStreamCount < 2 || hub.feedStates[unattachedActor.id] == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(hub.activeStreamCount == 2)
        #expect(hub.feedStates[desk]?.providerID == "virtual_display")
        #expect(hub.feedStates[desk]?.isIsolatedDesktop == true)
        #expect(hub.feedStates[windowActor.id]?.providerID == "desktop_independent_window")
        #expect(hub.feedStates[unattachedActor.id]?.providerID == "activity_canvas")
        #expect(hub.feedStates[unattachedActor.id]?.fallbackReason != nil)
        #expect(hub.frames[unattachedActor.id] == nil, "Unattached actor must never receive fake/mock frames")

        // Emit real frames from the isolated virtual display and desktop-independent window
        let vdImg = try makeSyntheticImage(width: 640, height: 400)
        let winImg = try makeSyntheticImage(width: 600, height: 380)
        capBackend.emitFrame(ActorSurfaceFrame(
            actorID: desk,
            providerID: "virtual_display",
            image: vdImg,
            appName: "Virtual Display",
            windowTitle: "Builder",
            windowID: 0,
            displayID: desktops[desk]?.displayID,
            isIsolatedSurface: true
        ))
        capBackend.emitFrame(ActorSurfaceFrame(
            actorID: windowActor.id,
            providerID: "desktop_independent_window",
            image: winImg,
            appName: "Ghostty",
            windowTitle: "trillion-rust",
            windowID: windowCand.windowID,
            displayID: nil,
            isIsolatedSurface: true
        ))

        for _ in 0..<40 where hub.frames[desk] == nil || hub.frames[windowActor.id] == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(hub.feedStates[desk]?.isLiveStreaming == true)
        #expect(hub.feedStates[windowActor.id]?.isLiveStreaming == true)
        // Not about freshness: on a busy Mac more than the usual two seconds can pass since the picture.
        #expect(hub.latestSnapshot(for: virtualActor.id, maxAgeSeconds: 600)?.providerID == "virtual_display")
        #expect(hub.latestSnapshot(for: virtualActor.id, maxAgeSeconds: -1) == nil, "An old picture is not handed out")

        // Projection accurately reports virtual_display when hasVirtualDisplay == true
        let proj = ActorHoverGlanceProjection.make(
            for: virtualActor,
            connectedNames: [virtualActor.name],
            windowAppName: "Virtual Display",
            windowTitle: "Builder",
            hasLiveThumbnail: true,
            hasVirtualDisplay: true
        )
        #expect(proj.surfaceProviderID == "virtual_display")
        #expect(proj.surfaceProviderLabel == "Virtual Display")

        // Window disconnect clears stale frame honestly
        capBackend.emitEnded(actorID: windowActor.id, reason: "Attached window closed or unavailable")
        for _ in 0..<40 where hub.frames[windowActor.id] != nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(hub.frames[windowActor.id] == nil)
        #expect(hub.feedStates[windowActor.id]?.providerID == "activity_canvas")

        // Switching to single focused PiP upgrades resolution & FPS
        hub.setActiveTargets([], desktops: [desk], tierID: "live", maxEdgePx: 1280, targetFPS: 30)
        for _ in 0..<40 where !capBackend.hasStart(actorID: desk, maxEdgePx: 1280, maxFPS: 30) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let upgraded = capBackend.hasStart(actorID: desk, maxEdgePx: 1280, maxFPS: 30)
        #expect(upgraded == true)

        // Closing viewer stops all streams (strictly 0 Hz dormant)
        hub.stopAll()
        #expect(hub.activeStreamCount == 0)
        #expect(hub.feedStates[desk]?.status == .dormant)

        // Shutdown destroys all allocated virtual displays cleanly
        hub.shutdown()
        #expect(desktops.all.isEmpty)
        #expect(hub.frames[desk] != nil, "The last picture stays until the desktop is gone")
        #expect(vdBackend.destroyedIDs.count == 1)
    }

    @MainActor
    @Test func streamHubHonorsMissingScreenRecordingPermissionWithoutStartingStreams() async throws {
        let vdBackend = MockVirtualDisplayBackend(available: true)
        let desktops = AIDesktops(backend: vdBackend, places: FakePlaces(), mover: FakeMover())
        let capBackend = MockCaptureBackend(screenRecordingGranted: false, candidates: [])
        let hub = ActorSurfaceStreamHub(desktops: desktops, captureBackend: capBackend)

        let actor = ActorSeen(id: "present:a1", name: "Builder", voice: nil, working_on: "Coding", speaking: false, provider: "claude", on_call: true)
        hub.setActiveTargets([actor], tierID: "live", maxEdgePx: 720, targetFPS: 12)
        for _ in 0..<40 where hub.feedStates[actor.id] == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(hub.activeStreamCount == 0)
        #expect(capBackend.startCount() == 0)
        #expect(hub.frames[actor.id] == nil)
        #expect(hub.feedStates[actor.id]?.providerID == "activity_canvas")
        #expect(hub.feedStates[actor.id]?.fallbackReason?.contains("Screen Recording") == true)
    }

    @Test func newWindowMenuItemPriorityMatchesFileNewWindowAndExcludesPrivateOrTabItems() {
        let exactFile = AXWindowMover.newWindowMenuItemPriority(
            title: "New Window",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let finderWin = AXWindowMover.newWindowMenuItemPriority(
            title: "New Finder Window",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let cmdNFallback = AXWindowMover.newWindowMenuItemPriority(
            title: "New Document…",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let privateWin = AXWindowMover.newWindowMenuItemPriority(
            title: "New Private Window",
            cmdChar: "N",
            cmdModifiers: 1,
            topMenuTitle: "File"
        )
        let incognitoWin = AXWindowMover.newWindowMenuItemPriority(
            title: "New Incognito Window",
            cmdChar: "N",
            cmdModifiers: 1,
            topMenuTitle: "File"
        )
        let newTab = AXWindowMover.newWindowMenuItemPriority(
            title: "New Tab",
            cmdChar: "T",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )

        #expect(exactFile == 100)
        #expect(finderWin > cmdNFallback)
        #expect(cmdNFallback > 0)
        #expect(privateWin == 0)
        #expect(incognitoWin == 0)
        #expect(newTab == 0)
    }

    /// What macOS may say when a recording ends. Only when it surely ended it by itself, as when the screen sleeps, may a share begin again.
    /// Everything else counts as the person's own stop: its stop button (-3817), a permission taken away (-3801), and what nobody knows.
    @Test func onlyWhatMacOSEndsByItselfMayBeginAgain() {
        let byItself = [-3804, -3805, -3811, -3813, -3814, -3815, -3821]
        for code in -3850 ... -3790 {
            #expect(ScreenCaptureKitSurfaceBackend.isEndedByItself(NSError(domain: SCStreamErrorDomain, code: code)) == byItself.contains(code), "\(code)")
        }
        #expect(!ScreenCaptureKitSurfaceBackend.isEndedByItself(NSError(domain: "another program", code: -3821)))
        #expect(!ScreenCaptureKitSurfaceBackend.isEndedByItself(CocoaError(.userCancelled)))
    }
}
