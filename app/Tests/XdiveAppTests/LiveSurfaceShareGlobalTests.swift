import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import WebRTC
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore
import struct XdiveRoomKit.RoomFragmentLink

// MARK: - Hermetic Test Doubles for Live Media Producer

/// A friend's room that lets this Mac in, to draw or only to watch. It keeps what it was asked.
private final class FriendsRoom: RoomVideoRoomTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let member: [String: String]
    init(lets mode: String = "draw") { member = ["actor_id": "ben", "acl_mode": mode, "session_id": "visit-1"] }
    private var calls: [String] = []
    var asked: [String] { lock.withLock { calls } }
    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        lock.withLock { calls.append("\(method) \(path)") }
        return path.hasSuffix("/join") ? ["peer": member] : [:]
    }
    func readEvents(origin: URL, roomID: String, token: String, onOpen: @escaping @Sendable () -> Void,
                    onEvent: @escaping @Sendable (String, [String: Any]) -> Void) async throws {
        onOpen()
        onEvent("room.snapshot", ["peers": [member]])
        try await Task.sleep(for: .seconds(3600))
    }
}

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
        lock.withLock { _startedDisplayCalls += 1 }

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
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        lock.withLock { _startedDisplayCalls += 1 }
        await whileStarting?()
        var buffer: CVPixelBuffer?
        if CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer) == kCVReturnSuccess, let buffer {
            onBuffer(buffer, DispatchTime.now().uptimeNanoseconds)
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
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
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
        #expect(controller.plainReachStatus == LiveSurfaceShareController.loopbackRefusalCopy)
        // Default copy link MUST be refused under Gate H1
        #expect(controller.copyLink(controller.shareLink, targetID: "default") == false)
        #expect(controller.copiedTargetID == nil)

        // Retry connection upgrades to Global internet reachability
        let retried = await controller.retryConnection()
        #expect(retried)
        #expect(!controller.isLoopbackRefused)
        #expect(controller.reachScope == "global")
        #expect(controller.allowDefaultCopyLink == true)
        #expect(controller.plainReachStatus == LiveSurfaceShareController.globalLiveCopy)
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
        #expect(sample.isLoopbackRefused == false)
        #expect(sample.plainReachStatus == LiveSurfaceShareController.globalLiveCopy)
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
            "Try again",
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

    /// An address typed here did nothing unless a second menu was changed too, "Test route" praised xDive's own server, and both
    /// were forgotten when xDive closed.
    @MainActor
    @Test func aServerOfOnesOwnIsKeptAskedAndNamedWhenItIsAway() async throws {
        let suite = "ai.xdive.tests.own-server.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        var asked: [String?] = [], scope: String? = "global"
        func controller() -> LiveSurfaceShareController {
            LiveSurfaceShareController(transport: { payload in
                asked.append(payload["custom_origin"] as? String)
                guard let scope else { throw CancellationError() }
                return ["ok": true, "active": false, "room_id": "r", "reach_scope": scope, "allow_default_copy_link": scope == "global"]
            }, defaults: store)
        }
        let share = controller()
        await share.refresh()
        await share.askOwnServer() // nothing typed: nobody to ask
        #expect(asked == [nil] && share.serverNote == nil)

        share.ownServer = " share.example.com "
        await share.askOwnServer()
        #expect(share.serverNote?.words == "share.example.com answers." && share.serverNote?.isProblem == false)
        #expect(controller().ownServer == " share.example.com ") // kept
        await share.refresh()
        #expect(asked == [nil, "https://share.example.com", "https://share.example.com"])

        scope = "loopback"
        await share.askOwnServer()
        #expect(share.serverNote?.words == "share.example.com doesn't answer. Check the address." && share.serverNote?.isProblem == true)
        _ = await share.startSharing()
        #expect(share.isLoopbackRefused && share.plainReachStatus == "share.example.com doesn't answer. Check the address of your server, then try again.")

        scope = nil
        await share.askOwnServer()
        #expect(share.serverNote?.words == "Couldn't ask share.example.com. Make sure xdive is connected.")
        share.ownServer = ""
        #expect(share.serverNote == nil && share.refusal == LiveSurfaceShareController.loopbackRefusalCopy)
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

    /// The person takes back their yes to being seen (Settings > "What AIs see and know"). A share ends with it, and the next one asks before anything goes out.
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

    /// The first press can take a few seconds. A second one starts nothing more, and whoever leaves meanwhile shares nothing.
    @MainActor
    @Test func whileAShareStartsInAFriendsRoomTheButtonWaits() async throws {
        let screen = MockCaptureBackend(), room = FriendsRoom()
        let guest = RoomVideoSender(captureBackend: screen, room: room)
        guest.readyWait = 30
        let share = LiveSurfaceShareController(
            guestRoom: guest, transport: { _ in [:] }, openURL: { _ in false })
        func shared() -> Int { room.asked.filter { $0 == "POST rooms/room-1/surfaces" }.count }
        for leaves in [false, true] {
            share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
            #expect(share.joinSharedScreen())
            screen.whileStarting = {
                await MainActor.run { screen.whileStarting = nil }
                #expect(await share.startingInRoom != nil)
                if leaves { await share.leaveRoom() } else { await share.toggleSharingInRoom() }
            }
            await share.toggleSharingInRoom()
            #expect(share.startingInRoom == nil && share.joinError == nil && shared() == 1)
            #expect(screen.startedDisplayCalls == (leaves ? 2 : 1) && screen.stoppedCalls == (leaves ? 2 : 0))
            #expect((share.sharedInRoom != nil) == !leaves)
            if !leaves {
                await share.toggleSharingInRoom()
                #expect(share.sharedInRoom == nil && screen.stoppedCalls == 1)
                share.leaveRoom()
            }
        }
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
        let guest = RoomVideoSender(room: FriendsRoom(lets: "view"))
        guest.readyWait = 30
        let share = LiveSurfaceShareController(
            guestRoom: guest, mayHearMe: { mayHearMe }, transport: { _ in [:] }, openURL: { _ in false })
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError == nil) // in no room
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError?.contains("microphone") == true)
        // Pressed before the room has answered: it waits, and then says why not.
        mayHearMe = true
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError?.contains("only lets you watch") == true)
        share.joinError = nil
        await share.toggleSharingInRoom()
        #expect(share.sharedInRoom == nil && share.joinError?.contains("only lets you watch") == true)
        share.leaveRoom()
    }

    @MainActor
    @Test func talkingInARoomThatNeverAnswersSaysSo() async {
        let guest = RoomVideoSender(room: QuietRoom())
        guest.readyWait = 0.1
        let share = LiveSurfaceShareController(guestRoom: guest, mayHearMe: { true }, transport: { _ in [:] }, openURL: { _ in false })
        share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
        #expect(share.joinSharedScreen())
        await share.toggleTalking()
        #expect(!share.isTalking && share.joinError?.contains("doesn't answer") == true)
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
        let state = AppState(store: store)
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
        #expect(share.statusNote == "Nothing is being sent, but the link is still open. Press Stop once more.")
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

@MainActor @Test func sharingComputerSoundFitsTheSharingPane() throws {
    _ = NSApplication.shared
    let suite = "xdive.tests.computer-sound.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    defer { store.removePersistentDomain(forName: suite) }
    let state = AppState(store: store)
    let states: [(String, RoomVideoSender.ComputerSound)] = [("off", .off), ("on", .sharing), ("refused", .permissionDenied)]
    var rendered: [String: Set<Data>] = [:]
    for (name, sound) in states {
        let share = LiveSurfaceShareController.previewSample(sound: sound)
        share.isStreamingMedia = true
        let view = LiveSurfaceShareView(state: state, controller: share, staticSnapshot: true)
            .frame(width: 680, height: 1400)
        for scheme in [ColorScheme.light, .dark] {
            let image = try #require(draw(view.background(Color(nsColor: .windowBackgroundColor)), scheme,
                                          CGSize(width: 680, height: 1400)))
            #expect(image.pixelsWide >= 680)
            let png = try #require(image.representation(using: .png, properties: [:]))
            let unique = rendered[String(describing: scheme), default: []].insert(png).inserted
            #expect(unique, "Changing the computer sound state must change the rendered pane")
            if let folder = ProcessInfo.processInfo.environment["XDIVE_SOUND_SNAPSHOT"] {
                let file = "computer-sound-\(scheme == .light ? "light" : "dark")-\(name).png"
                try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent(file))
            }
        }
    }
}

@MainActor private final class QuietComputerSource: ComputerAudioCapturing {
    let hasConsent = true
    var starts = 0, stops = 0
    var hold = false
    var pause: CheckedContinuation<Void, Never>?
    func start(samples: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable () -> Void) async throws {
        starts += 1
        if hold { await withCheckedContinuation { pause = $0 } }
        try Task.checkCancellation()
    }
    func stop(reportDelay: @escaping @MainActor (Bool) -> Void) { stops += 1; reportDelay(false) }
}

@MainActor @Test func aSecondSharePressDoesNotCancelAnInFlightStart() async throws {
    let state = onboardingState(), source = QuietComputerSource()
    source.hold = true
    let room = RoomVideoSender(captureBackend: MockCaptureBackend(), room: FriendsRoom())
    room.makeComputerAudio = { _ in source }
    let share = LiveSurfaceShareController(appState: state, guestRoom: room, transport: { _ in [:] }, openURL: { _ in false })
    state.surfaceShare = share
    defer { room.stop() }
    share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
    try #require(share.joinSharedScreen())
    for _ in 0..<80 where !room.ready { try await Task.sleep(for: .milliseconds(25)) }
    share.computerSoundPressed(.off, guest: true)
    for _ in 0..<80 where source.pause == nil { try await Task.sleep(for: .milliseconds(25)) }
    try #require(source.pause != nil)
    share.computerSoundPressed(.off, guest: true)
    source.pause?.resume()
    for _ in 0..<80 where room.computerSound == .starting { try await Task.sleep(for: .milliseconds(25)) }
    #expect(room.computerSound == .waiting && source.starts == 1 && source.stops == 0)
}

@MainActor @Test func twoStopPressesNeverBecomeAStart() async throws {
    let state = onboardingState(), source = QuietComputerSource()
    let room = RoomVideoSender(captureBackend: MockCaptureBackend(), room: FriendsRoom())
    room.makeComputerAudio = { _ in source }
    let share = LiveSurfaceShareController(appState: state, guestRoom: room, transport: { _ in [:] }, openURL: { _ in false })
    state.surfaceShare = share
    defer { room.stop() }
    share.joinLinkDraft = "https://join.example/r/room-1#t=pass&k=\(roomKey)"
    try #require(share.joinSharedScreen())
    for _ in 0..<80 where !room.ready { try await Task.sleep(for: .milliseconds(25)) }
    await room.startComputerAudio()
    try #require(source.starts == 1)
    share.computerSoundPressed(.sharing, guest: true)
    #expect(source.stops == 1)
    share.computerSoundPressed(.sharing, guest: true)
    await Task.yield()
    #expect(source.starts == 1 && room.computerSound == .off)
}

@MainActor @Test func quittingStopsBothRoomsBeforeAnyCloseHandlerRuns() async throws {
    let state = onboardingState(), screen = MockCaptureBackend()
    let rooms = (0..<2).map { _ in RoomVideoSender(captureBackend: screen, room: FriendsRoom()) }
    let sources = [QuietComputerSource(), QuietComputerSource()]
    state.surfaceShare = LiveSurfaceShareController(appState: state, videoSender: rooms[0], guestRoom: rooms[1])
    defer { rooms.forEach { $0.stop() } }
    for (room, source) in zip(rooms, sources) {
        room.makeComputerAudio = { _ in source }
        room.join(try RoomFragmentLink.parse("https://join.example/r/room-1#t=pass&k=\(roomKey)"), onStopped: { _ in })
        for _ in 0..<80 where !room.ready { try await Task.sleep(for: .milliseconds(25)) }
        await room.startComputerAudio()
        try #require(source.starts == 1)
    }
    var closed = false
    AppDelegate.prepareForTermination(state) {
        #expect(sources.allSatisfy { $0.stops == 1 })
        closed = true
    }
    #expect(closed)
}

@MainActor @Test func computerSoundDescribesTransmissionWithoutPromisingPlayback() {
    #expect(RoomVideoSender.ComputerSound.off.detail == "Computer sound is off. Sharing includes app sounds and notifications.")
    #expect(RoomVideoSender.ComputerSound.sharing.detail == "Sending app sounds and notifications to the room.")
    #expect(RoomVideoSender.ComputerSound.permissionDenied.actionTitle == "Try again")
    #expect(RoomVideoSender.ComputerSound.sharing.actionTitle == "Stop sound")
    #expect(RoomVideoSender.ComputerSound.off.actionTitle == "Share sound")
}
