import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import WebRTC
@testable import XdiveApp
import XdiveClient
import XdiveCore

// MARK: - Hermetic Test Doubles for Live Media Producer

private final class MockCaptureBackend: ActorSurfaceCaptureBackend, ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
    var hasScreenRecordingAccess: Bool = true
    var hidesPasswords = true
    private let lock = NSLock()
    private var _startedDisplayCalls = 0
    private var _stoppedCalls = 0

    var startedDisplayCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _startedDisplayCalls
    }

    var stoppedCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return _stoppedCalls
    }

    /// What happens while macOS starts a picture.
    var whileStarting: (@Sendable () async -> Void)?
    var openWindows: [ActorSurfaceWindowCandidate] = []
    private(set) var windowEnded: (@Sendable (String) -> Void)?

    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { openWindows }

    func startWindowStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onFrame: @escaping @Sendable (ActorSurfaceFrame) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        windowEnded = onEnded
        return openWindows.isEmpty ? nil : ActorSurfaceStreamToken {}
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
        lock.lock()
        _startedDisplayCalls += 1
        lock.unlock()

        if let img = Self.makeSolidCGImage(width: 64, height: 48) {
            onFrame(ActorSurfaceFrame(
                actorID: actorID,
                providerID: "virtual_display",
                image: img,
                appName: "Main Display",
                windowTitle: label,
                windowID: 0,
                displayID: displayID
            ))
        }

        return ActorSurfaceStreamToken { [weak self] in
            self?.lock.lock()
            self?._stoppedCalls += 1
            self?.lock.unlock()
        }
    }

    func startDisplayBufferStream(
        actorID: String,
        displayID: CGDirectDisplayID,
        label: String,
        maxEdgePx: Int,
        maxFPS: Int,
        keepOut: ScreenKeepOutInputs,
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        lock.lock()
        _startedDisplayCalls += 1
        lock.unlock()
        await whileStarting?()
        var buffer: CVPixelBuffer?
        if CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer {
            onBuffer(buffer)
        }
        return ActorSurfaceStreamToken { [weak self] in
            self?.lock.lock()
            self?._stoppedCalls += 1
            self?.lock.unlock()
        }
    }

    func startWindowBufferStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onBuffer: @escaping @Sendable (CVPixelBuffer) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        await startWindowStream(actorID: actorID, candidate: candidate, maxEdgePx: maxEdgePx, maxFPS: maxFPS, onFrame: { _ in }, onEnded: onEnded)
    }

    static func makeSolidCGImage(width: Int, height: Int) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }
        ctx.setFillColor(CGColor(red: 0.12, green: 0.56, blue: 0.92, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()
    }
}

/// A room that opens and never sends anything: the share is live, and nobody is in it.
private final class QuietRoom: RoomVideoRoomTransport, @unchecked Sendable {
    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        [:]
    }

    func readEvents(
        origin: URL,
        roomID: String,
        token: String,
        onOpen: @escaping @Sendable () -> Void,
        onEvent: @escaping @Sendable (String, [String: Any]) -> Void
    ) async throws {
        onOpen()
        try await Task.sleep(for: .seconds(3600))
    }
}

/// 32 bytes, base64url: a room's key.
private let roomKey = String(repeating: "A", count: 43)

// MARK: - Phase 4D-3 Hostile Verification Suite (H1, H2, H3, Producer Lifecycle + E2EE)

@Suite struct LiveSurfaceShareGlobalTests {

    @MainActor
    @Test func h1LoopbackHardRefusalBlocksDefaultCopyAndUpgradesOnRetry() async throws {
        var attempt = 0
        let controller = LiveSurfaceShareController(
            transport: { payload in
                let op = (payload["op"] as? String) ?? ""
                if op == "surface_share" {
                    attempt += 1
                    if attempt == 1 {
                        return [
                            "ok": true,
                            "room_id": "room-offline-1",
                            "signal_url": "",
                            "public_url": NSNull(),
                            "reach_scope": "loopback",
                            "allow_default_copy_link": false,
                            "transport_id": "loopback_this_mac_only",
                            "plain_status": LiveSurfaceShareController.loopbackRefusalCopy,
                            "invites": [
                                "link": [
                                    "token": "ptok_local",
                                    "acl_mode": "draw",
                                    "join_url": "xdive-local://this-mac-only/r/room-offline-1#t=ptok_local&k=abc",
                                ],
                            ],
                        ]
                    }
                    // Second call (Retry connection) succeeds globally!
                    return [
                        "ok": true,
                        "room_id": "room-global-2",
                        "signal_url": "https://join.goxdive.com",
                        "public_url": "https://join.goxdive.com/r/room-global-2#t=cap2&k=key2",
                        "reach_scope": "global",
                        "allow_default_copy_link": true,
                        "transport_id": "managed_goxdive_rendezvous",
                        "plain_status": LiveSurfaceShareController.globalLiveCopy,
                        "invites": [
                            "link": [
                                "token": "cap2",
                                "acl_mode": "draw",
                                "join_url": "https://join.goxdive.com/r/room-global-2#t=cap2&k=key2",
                            ],
                        ],
                    ]
                }
                return ["ok": true]
            }
        )

        let started = await controller.startSharing()
        #expect(started)
        #expect(controller.isLoopbackRefused)
        #expect(controller.reachScope == "loopback")
        #expect(controller.allowDefaultCopyLink == false)
        #expect(controller.plainReachStatus == "This Mac only — connect internet relay to share remotely")
        // Default copy link MUST be refused under Gate H1
        #expect(controller.copyLink(controller.shareLink, targetID: "default") == false)
        #expect(controller.copiedTargetID == nil)

        // Retry connection upgrades to Global internet reachability
        let retried = await controller.retryConnection()
        #expect(retried)
        #expect(!controller.isLoopbackRefused)
        #expect(controller.reachScope == "global")
        #expect(controller.allowDefaultCopyLink == true)
        #expect(controller.plainReachStatus == "Live • Anyone with link can join")
        #expect(controller.shareLink == "https://join.goxdive.com/r/room-global-2#t=cap2&k=key2")
    }

    @MainActor
    @Test func h1FailClosedClassifierRejectsLegacy127001ShamEvenWithoutReachScope() async throws {
        let controller = LiveSurfaceShareController(
            transport: { _ in
                [
                    "ok": true,
                    "room_id": "room-legacy",
                    "invites": [
                        "link": [
                            "join_url": "http://127.0.0.1:49152/?room=room-legacy&token=leak",
                        ],
                    ],
                ]
            }
        )
        _ = await controller.startSharing()
        #expect(controller.isLoopbackRefused)
        #expect(controller.reachScope == "loopback")
        #expect(controller.allowDefaultCopyLink == false)
        #expect(controller.copyLink(controller.shareLink, targetID: "default") == false)
    }

    @MainActor
    @Test func h2ZeroJargonDefaultSurfaceAndNo127001InPreviewSample() throws {
        let sample = LiveSurfaceShareController.previewSample(active: true)
        #expect(sample.isAdvancedRouteExpanded == false)
        #expect(sample.isLoopbackRefused == false)
        #expect(sample.plainReachStatus == "Live • Anyone with link can join")
        #expect(sample.shareLink?.contains("127.0.0.1") == false)
        #expect(sample.shareLink?.contains("localhost") == false)
        #expect(sample.shareLink?.contains("?token=") == false)
        #expect(sample.shareLink?.contains("#t=") == true)
        #expect(sample.shareLink?.contains("&k=") == true)
        for grant in sample.actorGrants {
            #expect(grant.joinURL?.contains("127.0.0.1") == false)
            #expect(grant.joinURL?.contains("?token=") == false)
        }

        // Verify default visible strings contain ZERO forbidden networking jargon
        let forbidden = [
            "tailscale", "cloudflare", "websocket", "turn", "stun",
            "webrtc", "sdp", "sfu", "sse", "quic", "signaling", "127.0.0.1", "localhost",
        ]
        let defaultStrings = [
            sample.plainReachStatus,
            sample.copyLinkButtonTitle,
            LiveSurfaceShareController.loopbackRefusalCopy,
            LiveSurfaceShareController.globalLiveCopy,
            LiveSurfaceShareController.lanOnlyCopy,
            "Start sharing",
            "Copy link",
            "Stop",
            "Retry connection",
        ].joined(separator: " ").lowercased()

        for word in forbidden {
            #expect(!defaultStrings.contains(word), "Forbidden jargon '\(word)' leaked onto default surface")
        }

        // Headless ImageRenderer proof for both Global Live & H1 Loopback Refusal states
        _ = NSApplication.shared
        let suite = "ai.xdive.tests.live-share-h1-h2.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store)

        let loopbackCtrl = LiveSurfaceShareController.previewLoopbackRefusalSample()
        #expect(loopbackCtrl.isLoopbackRefused == true)
        let loopbackView = LiveSurfaceShareView(state: state, controller: loopbackCtrl, staticSnapshot: true)
            .frame(width: 680, height: 820)
        let renderer = ImageRenderer(content: loopbackView)
        renderer.scale = 1
        let cg = try #require(renderer.cgImage)
        #expect(cg.width >= 600 && cg.height >= 700)
    }

    @MainActor
    @Test func h3OpenDataTransportRoutesAcceptSyntheticRouteWithoutRecompilation() throws {
        let syntheticDoc = ShareTransportsDocument(
            schema: "trillion.share-transports.v1",
            reachScopes: SharingPolicyRegistry.compiledFallbackTransports.reachScopes,
            routes: [
                ShareTransportRouteDefinition(
                    id: "synthetic_corp_relay",
                    priority: 5,
                    enabled: true,
                    reachScope: "global",
                    kind: "enterprise_mesh",
                    origin: "https://corp-relay.example.test",
                    label: "Synthetic Corp Relay"
                ),
                ShareTransportRouteDefinition(
                    id: "managed_goxdive_rendezvous",
                    priority: 10,
                    enabled: true,
                    reachScope: "global",
                    kind: "https_rendezvous",
                    origin: "https://join.goxdive.com",
                    label: "Managed global relay"
                ),
            ]
        )
        let registry = SharingPolicyRegistry(
            schema: SharingPolicyRegistry.compiledFallbackSchema,
            surfacePolicies: nil,
            shareTransports: syntheticDoc
        )
        let controller = LiveSurfaceShareController(policyRegistry: registry)
        #expect(controller.availableRoutes.first?.id == "synthetic_corp_relay")
        #expect(controller.availableRoutes.first?.label == "Synthetic Corp Relay")

        // Verify shared registry also loads share-transports.json with custom self-hosted route
        let sharedIDs = SharingPolicyRegistry.shared.transportRoutes.map(\.id)
        #expect(sharedIDs.contains("managed_goxdive_rendezvous"))
        #expect(sharedIDs.contains("custom_self_hosted_relay"))
    }

    /// The sharing server restarted, and the app sent the screen to a room that was gone for as long as it ran.
    @MainActor
    @Test func aShareStopsWhenItsRoomIsGone() async throws {
        final class GoneRoom: RoomVideoRoomTransport, @unchecked Sendable {
            func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
                throw RoomVideoRoomGone()
            }

            func readEvents(
                origin: URL,
                roomID: String,
                token: String,
                onOpen: @escaping @Sendable () -> Void,
                onEvent: @escaping @Sendable (String, [String: Any]) -> Void
            ) async throws {
                throw RoomVideoRoomGone()
            }
        }
        let screen = MockCaptureBackend()
        let share = LiveSurfaceShareController(
            videoSender: RoomVideoSender(captureBackend: screen, room: GoneRoom()),
            transport: { _ in
                ["ok": true, "room_id": "room-1", "signal_url": "https://join.example", "host_token": "h",
                 "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global",
                 "e2ee_key": roomKey]
            }
        )
        #expect(await share.startSharing())
        for _ in 0..<40 where share.isSharing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!share.isSharing && !share.isStreamingMedia && share.shareLink == nil)
        #expect(screen.stoppedCalls == 1, "the screen is still captured")
        #expect(share.statusNote == "Sharing stopped because the room closed. Start again for a new link.")
    }

    /// The person takes back their yes to being seen (Settings > Privacy). A share ends with it, and the next one asks before anything goes out.
    @MainActor
    @Test func takingTheYesBackEndsAShareAndTheNextOneAsks() async throws {
        let screen = MockCaptureBackend(), state = onboardingState()
        var closed = 0, asked = 0
        state.ensureBrain = { _, _ in }  // never the real service
        state.showDisclosure = { asked += 1 }
        let share = LiveSurfaceShareController(
            appState: state,
            videoSender: RoomVideoSender(captureBackend: screen, room: QuietRoom()),
            transport: { payload in
                if payload["op"] as? String == "surface_stop" { closed += 1 }
                return ["ok": true, "room_id": "room-1", "signal_url": "https://join.example", "host_token": "h", "stopped": true, "revoked": true,
                        "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global", "e2ee_key": roomKey]
            }
        )
        state.surfaceShare = share
        #expect(await share.startSharing())
        for _ in 0..<40 where !share.isStreamingMedia { try await Task.sleep(for: .milliseconds(50)) }
        #expect(share.isStreamingMedia && asked == 0)

        state.letAIsSee(false)
        for _ in 0..<40 where share.isSharing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!share.isSharing && !share.isStreamingMedia && !share.videoSender.isRunning && share.shareLink == nil)
        #expect(closed == 1 && screen.stoppedCalls == 1 && asked == 0)

        _ = await share.startSharing()
        for _ in 0..<40 where share.isSharing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(asked == 1 && !share.isSharing && closed == 2)
        #expect(screen.startedDisplayCalls == 1, "a picture went out before the yes")
    }

    /// In a friend's room too, and also when the picture is only just starting. The friend's room goes on.
    @MainActor
    @Test func takingTheYesBackReachesAShareThatIsStillStarting() async throws {
        final class FriendsRoom: RoomVideoRoomTransport, @unchecked Sendable {
            private let lock = NSLock()
            private var calls: [String] = []
            var asked: [String] { lock.withLock { calls } }
            func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
                lock.withLock { calls.append("\(method) \(path)") }
                return path.hasSuffix("/join") ? ["peer": ["actor_id": "ben", "acl_mode": "draw"]] : [:]
            }
            func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                            onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
                onOpen()
                try await Task.sleep(for: .seconds(3600))
            }
        }
        let screen = MockCaptureBackend(), room = FriendsRoom(), state = onboardingState()
        state.ensureBrain = { _, _ in }  // never the real service
        let friends = RoomVideoSender(captureBackend: screen, room: room)
        let share = LiveSurfaceShareController(appState: state, guestRoom: friends, transport: { _ in [:] }, openURL: { _ in false })
        state.surfaceShare = share
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        screen.whileStarting = {
            await MainActor.run { state.letAIsSee(false) }
            try? await Task.sleep(for: .milliseconds(100))
        }
        // The room needs a moment before anything can be shared in it.
        for _ in 0..<40 where screen.startedDisplayCalls == 0 {
            await share.toggleSharingInRoom()
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(screen.startedDisplayCalls == 1 && screen.stoppedCalls == 1, "the picture it had started ends")
        #expect(share.sharedInRoom == nil && !room.asked.contains("POST rooms/room-1/surfaces"))
        #expect(share.joinError == "Sharing stopped, because nobody can see your screen now.")
        #expect(share.isInFriendsRoom && friends.isRunning)
        share.leaveRoom()
    }

    /// Without Accessibility nobody can say where a password is. The link that was made for it is closed again.
    @MainActor
    @Test func nothingIsSharedWhenPasswordsCannotBeHidden() async throws {
        let screen = MockCaptureBackend()
        screen.hidesPasswords = false
        var closed = 0
        let share = LiveSurfaceShareController(
            videoSender: RoomVideoSender(captureBackend: screen, room: QuietRoom()),
            transport: { payload in
                if payload["op"] as? String == "surface_stop" { closed += 1 }
                return ["ok": true, "room_id": "room-1", "signal_url": "https://join.example", "host_token": "h", "stopped": true, "revoked": true,
                        "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global", "e2ee_key": roomKey]
            }
        )
        _ = await share.startSharing()
        for _ in 0..<40 where share.isSharing { try await Task.sleep(for: .milliseconds(50)) }
        #expect(!share.isSharing && !share.isStreamingMedia && share.shareLink == nil && closed == 1)
        #expect(screen.startedDisplayCalls == 0 && !share.videoSender.isRunning)
        #expect(share.statusNote?.hasPrefix("Nothing was shared.") == true, "\(share.statusNote ?? "no words")")
    }

    /// The owner adds a window to the room beside the screen, and stops only that one.
    @MainActor
    @Test func theHostSharesOneMoreWindowAndStopsOnlyThat() async throws {
        let screen = MockCaptureBackend()
        func window(_ id: UInt32, _ app: String, _ title: String) -> ActorSurfaceWindowCandidate {
            ActorSurfaceWindowCandidate(windowID: id, appName: app, bundleIdentifier: "test.\(app)", title: title,
                                        bounds: CGRect(x: 0, y: 0, width: 800, height: 600))
        }
        screen.openWindows = [window(7, "Notes", "Diary"), window(8, "Maps", "")]
        let video = RoomVideoSender(captureBackend: screen, room: QuietRoom())
        let share = LiveSurfaceShareController(
            videoSender: video, openWindows: { screen.openWindows },
            transport: { _ in
                ["ok": true, "room_id": "room-1", "signal_url": "https://join.example", "host_token": "h",
                 "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global", "e2ee_key": roomKey]
            }
        )
        await share.refreshMoreToShare()
        #expect(share.moreToShare.isEmpty, "nothing to add before the room is open")
        #expect(await share.startSharing())
        for _ in 0..<40 where !share.isStreamingMedia { try await Task.sleep(for: .milliseconds(50)) }
        await share.refreshMoreToShare()
        #expect(share.moreToShare.filter { $0.scopeID == "window" }.map(\.name) == ["Notes: Diary", "Maps"])
        let notes = try #require(share.moreToShare.first { $0.target == "7" })
        #expect(notes.title == "Notes", "friends never see a window's own title")

        for _ in 0..<40 where share.alsoShared.isEmpty { // the room is still being joined at first
            await share.alsoShare(notes)
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(share.alsoShared.map(\.what) == [notes] && share.alsoShareNote == nil)
        #expect(!share.moreToShare.contains(notes), "what is shown already is not offered again")

        await share.stopAlsoSharing(try #require(share.alsoShared.first))
        #expect(share.alsoShared.isEmpty && share.isSharing && share.isStreamingMedia, "the first screen goes on")
        #expect(share.moreToShare.contains(notes))

        await share.alsoShare(notes)
        screen.windowEnded?("closed")
        for _ in 0..<40 where !share.alsoShared.isEmpty { try await Task.sleep(for: .milliseconds(50)) }
        #expect(share.alsoShared.isEmpty && share.isSharing)
        #expect(share.alsoShareNote == "Notes: Diary closed, so it isn't shared any more.")

        await share.alsoShare(notes)
        #expect(await share.stopSharing())
        #expect(share.alsoShared.isEmpty && share.moreToShare.isEmpty && share.alsoShareNote == nil && !video.isRunning)
    }

    @MainActor
    @Test func aRoomLinkOpensHereAndAnyOtherLinkInTheBrowser() async throws {
        var opened: [URL] = []
        let room = RoomVideoSender(room: QuietRoom())
        let share = LiveSurfaceShareController(guestRoom: room, transport: { _ in [:] }, openURL: { opened.append($0); return true })
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        #expect(share.isInFriendsRoom && room.isRunning && opened.isEmpty)
        share.leaveRoom()
        #expect(!share.isInFriendsRoom && !room.isRunning)

        share.joinLinkDraft = "https://meet.example/abc"
        #expect(share.joinSharedScreen())
        #expect(!share.isInFriendsRoom && opened.map(\.host) == ["meet.example"])

        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        room.onWrongHost?()
        #expect(!share.isInFriendsRoom && !room.isRunning)
        #expect(share.joinError == "This isn't the person your link came from. Ask them for a new link.")
    }

    @MainActor
    @Test func talkingNeedsTheMicrophoneAndALinkThatLetsYouJoinIn() async {
        var mayHearMe = false
        let share = LiveSurfaceShareController(
            guestRoom: RoomVideoSender(room: QuietRoom()), mayHearMe: { mayHearMe }, transport: { _ in [:] }, openURL: { _ in false })
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError == nil) // in no room
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError?.contains("microphone") == true)
        // The room has not said that this person may join in.
        mayHearMe = true
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError?.contains("only lets you watch") == true)
        share.joinError = nil
        await share.toggleSharingInRoom()
        #expect(share.sharedInRoom == nil && share.joinError?.contains("only lets you watch") == true)
        share.leaveRoom()
    }

    @MainActor
    @Test func aFriendsScreenOpensTheViewerOnceAndIsGoneAfterLeaving() {
        let own = FileManager.default.temporaryDirectory.appendingPathComponent("friends-screen-\(UUID())")
        let store = UserDefaults(suiteName: own.lastPathComponent)!
        defer {
            try? FileManager.default.removeItem(at: own)
            store.removePersistentDomain(forName: own.lastPathComponent)
        }
        let state = AppState(store: store, memory: MemoryStore(directory: own))
        state.actorSurfaceHub = ActorSurfaceStreamHub()
        var opened = 0
        state.onOpenSurfaceViewer = { _ in opened += 1 }
        let room = RoomVideoSender(room: QuietRoom())
        let share = LiveSurfaceShareController(appState: state, guestRoom: room, transport: { _ in [:] }, openURL: { _ in false })
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen() && opened == 0)

        let factory = RTCPeerConnectionFactory()
        let track = factory.videoTrack(with: factory.videoSource(), trackId: "t")
        let wide = CGSize(width: 1920, height: 1080)
        for size in [nil, wide] {
            room.onScreens?([RoomScreen(from: "ana", name: "Ana", surfaceID: "s", size: size, track: track)])
        }
        #expect(state.actorSurfaceHub.shared.map(\.name) == ["Ana"] && state.actorSurfaceHub.shared.first?.size == wide)
        #expect(opened == 1 && share.joinLinkDraft.isEmpty && share.joinNote == "You're in the room.")

        share.leaveRoom()
        #expect(state.actorSurfaceHub.shared.isEmpty && !share.isInFriendsRoom && share.joinNote == nil)
    }

    /// The mouse passing over Invite once sent the whole screen for an hour.
    @MainActor
    @Test func aLinkMadeAheadSendsNothingUntilItIsHandedOut() async throws {
        let screen = MockCaptureBackend()
        var rooms = 0
        var stopped: [String] = []
        let key = roomKey
        var room: [String: Any] {
            ["ok": true, "active": true, "room_id": "room-\(rooms)", "signal_url": "https://join.example", "host_token": "h",
             "public_url": "https://join.example/r/room-\(rooms)#t=p", "reach_scope": "global", "e2ee_key": key]
        }
        let share = LiveSurfaceShareController(
            videoSender: RoomVideoSender(captureBackend: screen, room: QuietRoom()),
            transport: { payload in
                switch payload["op"] as? String {
                case "surface_share":
                    rooms += 1
                    return room
                case "surface_stop": stopped.append(payload["room_id"] as? String ?? "")
                case "surface_list":
                    return rooms > stopped.count ? room : ["ok": true, "active": false]
                default: break
                }
                return ["ok": true]
            }
        )
        func sending() async throws -> Bool {
            for _ in 0..<10 where !share.isStreamingMedia { try await Task.sleep(for: .milliseconds(50)) }
            return share.isStreamingMedia || screen.startedDisplayCalls > 0
        }

        #expect(await share.ensureShareLink())
        #expect(share.shareLink == "https://join.example/r/room-1#t=p" && !share.isLive)
        #expect(try await !sending(), "the screen is sent before anybody has the link")

        // Choosing something else to share makes the waiting link out of date.
        share.selectedEndRuleID = try #require(share.availableEndRules.last?.id)
        #expect(await share.ensureShareLink())
        #expect(rooms == 2 && stopped == ["room-1"] && share.shareLink == "https://join.example/r/room-2#t=p")
        #expect(await share.ensureShareLink())
        #expect(rooms == 2, "an unchanged link is kept")
        #expect(try await !sending())

        share.linkHandedOut()
        #expect(share.isLive)
        #expect(try await sending())
        #expect(screen.startedDisplayCalls == 1 && rooms == 2, "the same link is live now")
        #expect(await share.stopSharing())
    }

    @MainActor
    @Test func aShareStartsTheRoomSenderAndStopsItsCapture() async throws {
        let mockBackend = MockCaptureBackend()

        let rootKey = roomKey
        var stopCalled = false

        let controller = LiveSurfaceShareController(
            videoSender: RoomVideoSender(captureBackend: mockBackend, room: QuietRoom()),
            transport: { payload in
                let op = (payload["op"] as? String) ?? ""
                switch op {
                case "surface_share":
                    return [
                        "ok": true,
                        "room_id": "room-e2ee-live",
                        "signal_url": "https://join.goxdive.com",
                        "public_url": "https://join.goxdive.com/r/room-e2ee-live#t=ptok&k=\(rootKey)",
                        "host_token": "htok_secret_host",
                        "e2ee_key": rootKey,
                        "reach_scope": "global",
                        "allow_default_copy_link": true,
                        "transport_id": "managed_goxdive_rendezvous",
                        "surfaces": [["surface_id": "surf-main-display"]],
                        "invites": [
                            "link": [
                                "token": "ptok",
                                "acl_mode": "draw",
                                "join_url": "https://join.goxdive.com/r/room-e2ee-live#t=ptok&k=\(rootKey)",
                            ],
                        ],
                    ]
                case "surface_stop":
                    stopCalled = true
                    return ["ok": true, "stopped": true, "revoked": true]
                default:
                    return ["ok": true]
                }
            }
        )

        let started = await controller.startSharing()
        #expect(started)

        // Capture starts with the share; pictures go to each person in the room, not through the server.
        for _ in 0..<30 {
            if controller.isStreamingMedia { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(controller.isStreamingMedia)
        #expect(controller.videoSender.isRunning)
        #expect(mockBackend.startedDisplayCalls == 1)

        // Stop sharing tears down capture and calls surface_stop
        let stopped = await controller.stopSharing()
        #expect(stopped)
        #expect(stopCalled)
        #expect(!controller.videoSender.isRunning)
        #expect(!controller.isStreamingMedia)
        #expect(mockBackend.stoppedCalls == 1)
    }

    /// Stop counts while the share is still starting, and nobody says it stopped while its link is open.
    @MainActor
    @Test func stopAlwaysStopsAndSaysWhenALinkStaysOpen() async throws {
        let screen = MockCaptureBackend()
        var stops = 0, closes = false
        let share = LiveSurfaceShareController(
            videoSender: RoomVideoSender(captureBackend: screen, room: QuietRoom()),
            transport: { payload in
                switch payload["op"] as? String {
                case "surface_share": try await Task.sleep(for: .milliseconds(200))
                case "surface_stop":
                    stops += 1
                    if !closes { return ["ok": false, "error": "The server didn't answer."] }
                default: break
                }
                return ["ok": true, "room_id": "room-1", "signal_url": "https://join.example", "host_token": "h", "stopped": true, "revoked": true,
                        "public_url": "https://join.example/r/room-1#t=p", "reach_scope": "global", "e2ee_key": roomKey]
            }
        )
        let start = Task { await share.startSharing() }
        while !share.isBusy { await Task.yield() }
        #expect(await share.stopSharing() == false && stops == 1, "it waited for the start, then asked")
        _ = await start.value
        for _ in 0..<20 { await Task.yield() }
        #expect(share.isSharing && !share.isStreamingMedia && screen.startedDisplayCalls == 0, "so Stop is still there to press")
        #expect(share.statusNote == "Nothing is being sent, but the link could not be closed. Press Stop sharing.")
        closes = true
        #expect(await share.stopSharing() && !share.isSharing && share.shareLink == nil)
    }

    /// Choosing one window never sends anything else: not when it is gone, and not when it closes.
    @MainActor
    @Test func sharingOneWindowNeverSendsTheWholeScreen() async throws {
        let screen = MockCaptureBackend()
        let sender = RoomVideoSender(captureBackend: screen, room: QuietRoom())
        var ended: String?
        func start(_ scope: String, _ chosen: String?) async throws -> Bool {
            let target = RoomVideoSender.Target(
                signalOrigin: try #require(URL(string: "https://join.example")),
                roomID: "room", surfaceID: "s", actorID: "host", hostToken: "h",
                e2eeKey: roomKey, scopeID: scope, scopeTarget: chosen
            )
            return await sender.start(target: target) { why in Task { @MainActor in ended = why } }
        }
        screen.openWindows = [.init(windowID: 7, appName: "Mail", title: "Notes from the meeting", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))]
        for (scope, chosen) in [("window", "8"), ("window", "Mail"), ("window", nil), ("layer", "7"), ("custom", "7"), ("display", "A display that was unplugged")] {
            #expect(try await !start(scope, chosen), "\(scope) \(chosen ?? "nothing")")
            #expect(screen.startedDisplayCalls == 0 && !sender.isRunning)
        }
        #expect(try await start("window", "7"))
        #expect(sender.isRunning)
        screen.windowEnded?("window closed")
        for _ in 0..<40 where ended == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(ended == "window closed")
        #expect(screen.startedDisplayCalls == 0 && !sender.isRunning, "the screen was sent after the window closed")
    }
}
