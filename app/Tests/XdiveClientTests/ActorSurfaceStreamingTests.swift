import CoreGraphics
import Foundation
import ScreenCaptureKit
import Testing
import XdiveCore
@testable import XdiveClient

private final class MockVirtualDisplayBackend: VirtualDisplayBackend, @unchecked Sendable {
    private let lock = NSLock()
    var available: Bool
    var nextDisplayID: CGDirectDisplayID = 9001
    var createdSpecs: [String: VirtualDisplaySpec] = [:]
    var destroyedIDs: [CGDirectDisplayID] = []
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
        #expect(CoreGraphicsVirtualDisplayBackend.shared.isAvailable == AIDesktops.areOn)
    }

    /// Too many screens that come and go hold up the whole Mac (Dec 24 2026). When they are ready, `ai-desktops.json` says so and
    /// this test goes.
    @Test func noReleaseMakesAScreenBeforeDesktopsAreReady() {
        let mac = CoreGraphicsVirtualDisplayBackend()
        #expect(!AIDesktops.areOn && !mac.isAvailable)
        #expect(mac.createDisplay(actorID: "nova", spec: VirtualDisplaySpec(name: "x", width: 1280, height: 800, serialNumber: 1)) == nil)
    }

    @MainActor
    @Test func virtualDisplayPoolEnforcesCapacityIdempotencyAndFullCleanup() throws {
        let backend = MockVirtualDisplayBackend(available: true)
        let pool = ActorVirtualDisplayPool(backend: backend, maxDisplays: 2)

        let a1 = ActorSeen(id: "present:builder", name: "Builder", voice: "af_heart", working_on: "SwiftUI", speaking: false, provider: "claude", on_call: true)
        let a2 = ActorSeen(id: "present:qa", name: "QA", voice: "am_adam", working_on: "Tests", speaking: false, provider: "openai", on_call: true)
        let a3 = ActorSeen(id: "present:ops", name: "Ops", voice: nil, working_on: "Deploy", speaking: false, provider: "antigravity", on_call: true)

        let h1 = try #require(pool.attach(for: a1))
        let h1Again = try #require(pool.attach(for: a1))
        #expect(h1.displayID == h1Again.displayID, "Re-attaching the same actor must be idempotent")
        #expect(h1.spec.serialNumber == VirtualDisplaySpec.deterministicSerial(for: a1.id))
        #expect(h1.spec.name == "xdive · Builder")

        let h2 = try #require(pool.attach(for: a2))
        #expect(h2.displayID != h1.displayID)
        #expect(pool.activeCount == 2)

        // Cap reached (maxDisplays == 2)
        #expect(pool.attach(for: a3) == nil)

        // Detach frees slot and invalidates handle
        pool.detach(actorID: a1.id)
        #expect(h1.isActive == false)
        #expect(pool.activeCount == 1)
        #expect(backend.destroyedIDs == [h1.displayID])

        // Now a3 can attach cleanly
        let h3 = try #require(pool.attach(for: a3))
        #expect(pool.activeCount == 2)

        // detachAll releases every remaining display cleanly
        pool.detachAll()
        #expect(pool.activeCount == 0)
        #expect(h2.isActive == false)
        #expect(h3.isActive == false)
        #expect(Set(backend.destroyedIDs) == Set([h1.displayID, h2.displayID, h3.displayID]))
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

    @MainActor
    @Test func streamHubStreamsVirtualDisplaysAndIsolatedWindowsAndFallsBackHonestlyWithZeroFakeFrames() async throws {
        let vdBackend = MockVirtualDisplayBackend(available: true)
        let pool = ActorVirtualDisplayPool(backend: vdBackend, maxDisplays: 4)
        let windowCand = ActorSurfaceWindowCandidate(
            windowID: 101,
            appName: "Ghostty",
            bundleIdentifier: "com.mitchellh.ghostty",
            title: "trillion-rust",
            bounds: CGRect(x: 0, y: 0, width: 1100, height: 740)
        )
        let capBackend = MockCaptureBackend(screenRecordingGranted: true, candidates: [windowCand])
        let hub = ActorSurfaceStreamHub(virtualDisplays: pool, captureBackend: capBackend)

        let virtualActor = ActorSeen(id: "present:v1", name: "Isolated Builder", voice: nil, working_on: "Testing isolated display", speaking: false, provider: "claude", on_call: true)
        let windowActor = ActorSeen(id: "present:w1", name: "Codex in trillion-rust", voice: nil, working_on: "Running cargo test", speaking: false, provider: "openai", on_call: true)
        let unattachedActor = ActorSeen(id: "present:u1", name: "Voice Helper", voice: "af_heart", working_on: "Drafting summary", speaking: true, provider: nil, on_call: true)

        // Attach an isolated off-screen virtual display to `virtualActor`
        let att = try #require(hub.attachVirtualDisplay(for: virtualActor))
        #expect(att.providerID == "virtual_display")
        #expect(att.isolatesUserDesktop == true)
        #expect(hub.hasVirtualDisplay(for: virtualActor.id) == true)

        // Before viewer opens: strictly 0 Hz (0 active streams)
        #expect(hub.activeStreamCount == 0)

        // Open multi-actor live view
        hub.setActiveTargets([virtualActor, windowActor, unattachedActor], tierID: "live", maxEdgePx: 640, targetFPS: 8)
        for _ in 0..<40 where hub.activeStreamCount < 2 || hub.feedStates[unattachedActor.id] == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(hub.activeStreamCount == 2)
        #expect(hub.feedStates[virtualActor.id]?.providerID == "virtual_display")
        #expect(hub.feedStates[virtualActor.id]?.isIsolatedDesktop == true)
        #expect(hub.feedStates[windowActor.id]?.providerID == "desktop_independent_window")
        #expect(hub.feedStates[unattachedActor.id]?.providerID == "activity_canvas")
        #expect(hub.feedStates[unattachedActor.id]?.fallbackReason != nil)
        #expect(hub.frames[unattachedActor.id] == nil, "Unattached actor must never receive fake/mock frames")

        // Emit real frames from the isolated virtual display and desktop-independent window
        let vdImg = try makeSyntheticImage(width: 640, height: 400)
        let winImg = try makeSyntheticImage(width: 600, height: 380)
        capBackend.emitFrame(ActorSurfaceFrame(
            actorID: virtualActor.id,
            providerID: "virtual_display",
            image: vdImg,
            appName: "Virtual Display",
            windowTitle: att.label,
            windowID: 0,
            displayID: att.displayID,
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

        for _ in 0..<40 where hub.frames[virtualActor.id] == nil || hub.frames[windowActor.id] == nil {
            try await Task.sleep(for: .milliseconds(15))
        }

        #expect(hub.feedStates[virtualActor.id]?.isLiveStreaming == true)
        #expect(hub.feedStates[virtualActor.id]?.badgeText == "Isolated Display")
        #expect(hub.feedStates[windowActor.id]?.isLiveStreaming == true)
        #expect(hub.feedStates[windowActor.id]?.badgeText == "Live Window")
        // Not about freshness: on a busy Mac more than the usual two seconds can pass since the picture.
        #expect(hub.latestSnapshot(for: virtualActor.id, maxAgeSeconds: 600)?.providerID == "virtual_display")
        #expect(hub.latestSnapshot(for: virtualActor.id, maxAgeSeconds: -1) == nil, "An old picture is not handed out")

        // Projection accurately reports virtual_display when hasVirtualDisplay == true
        let proj = ActorHoverGlanceProjection.make(
            for: virtualActor,
            connectedNames: [virtualActor.name],
            windowAppName: "Virtual Display",
            windowTitle: att.label,
            hasLiveThumbnail: true,
            hasVirtualDisplay: true
        )
        #expect(proj.surfaceProviderID == "virtual_display")
        #expect(proj.surfaceProviderLabel == "Virtual Display")
        #expect(proj.contextIcon == "display")

        // Window disconnect clears stale frame honestly
        capBackend.emitEnded(actorID: windowActor.id, reason: "Attached window closed or unavailable")
        for _ in 0..<40 where hub.frames[windowActor.id] != nil {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(hub.frames[windowActor.id] == nil)
        #expect(hub.feedStates[windowActor.id]?.providerID == "activity_canvas")

        // Switching to single focused PiP upgrades resolution & FPS
        hub.setActiveTargets([virtualActor], tierID: "live", maxEdgePx: 1280, targetFPS: 30)
        for _ in 0..<40 where !capBackend.hasStart(actorID: virtualActor.id, maxEdgePx: 1280, maxFPS: 30) {
            try await Task.sleep(for: .milliseconds(15))
        }
        let upgraded = capBackend.hasStart(actorID: virtualActor.id, maxEdgePx: 1280, maxFPS: 30)
        #expect(upgraded == true)

        // Closing viewer stops all streams (strictly 0 Hz dormant)
        hub.stopAll()
        #expect(hub.activeStreamCount == 0)
        #expect(hub.feedStates[virtualActor.id]?.status == .dormant)

        // Shutdown destroys all allocated virtual displays cleanly
        hub.shutdown()
        #expect(pool.activeCount == 0)
        #expect(vdBackend.destroyedIDs.count == 1)
    }

    @MainActor
    @Test func streamHubHonorsMissingScreenRecordingPermissionWithoutStartingStreams() async throws {
        let vdBackend = MockVirtualDisplayBackend(available: true)
        let pool = ActorVirtualDisplayPool(backend: vdBackend, maxDisplays: 2)
        let capBackend = MockCaptureBackend(screenRecordingGranted: false, candidates: [])
        let hub = ActorSurfaceStreamHub(virtualDisplays: pool, captureBackend: capBackend)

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

    @Test func virtualDisplayBoundsWaitPollsUntilCoreGraphicsReportsNonZeroBounds() {
        var polls = 0
        let resolved = ClientSession.waitForDisplayBounds(
            displayID: 4242,
            maxWaitSeconds: 0.2,
            pollIntervalUs: 1_000,
            boundsProvider: { _ in
                polls += 1
                if polls < 4 {
                    return .zero
                }
                return CGRect(x: 1512, y: 0, width: 1280, height: 800)
            }
        )
        #expect(polls == 4)
        #expect(resolved == CGRect(x: 1512, y: 0, width: 1280, height: 800))
    }

    @Test func virtualDisplayWindowFrameInsetsBelowMenuBarAndEnforcesMinSize() {
        let standard = ClientSession.virtualDisplayWindowFrame(
            for: CGRect(x: 1512, y: 0, width: 1280, height: 800)
        )
        #expect(standard.origin == CGPoint(x: 1512, y: 32))
        #expect(standard.size == CGSize(width: 1280, height: 768))

        let compact = ClientSession.virtualDisplayWindowFrame(
            for: CGRect(x: 2000, y: 100, width: 600, height: 490)
        )
        #expect(compact.origin == CGPoint(x: 2000, y: 132))
        #expect(compact.size == CGSize(width: 640, height: 480))
    }

    @Test func newWindowMenuItemPriorityMatchesFileNewWindowAndExcludesPrivateOrTabItems() {
        let exactFile = ClientSession.newWindowMenuItemPriority(
            title: "New Window",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let finderWin = ClientSession.newWindowMenuItemPriority(
            title: "New Finder Window",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let cmdNFallback = ClientSession.newWindowMenuItemPriority(
            title: "New Document…",
            cmdChar: "N",
            cmdModifiers: 0,
            topMenuTitle: "File"
        )
        let privateWin = ClientSession.newWindowMenuItemPriority(
            title: "New Private Window",
            cmdChar: "N",
            cmdModifiers: 1,
            topMenuTitle: "File"
        )
        let incognitoWin = ClientSession.newWindowMenuItemPriority(
            title: "New Incognito Window",
            cmdChar: "N",
            cmdModifiers: 1,
            topMenuTitle: "File"
        )
        let newTab = ClientSession.newWindowMenuItemPriority(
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
