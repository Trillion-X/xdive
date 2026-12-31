import CoreGraphics
import CoreVideo
import Foundation
import Testing
import struct XdiveRoomKit.RoomFragmentLink
@testable import XdiveClient

// MARK: - Fakes

private final class FakeLink: RoomLinkClosing {
    private(set) var closes = 0
    func closeLink() { closes += 1 }
}

private final class FakeBufferCapture: ActorSurfaceBufferCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var displayStarts = 0
    private(set) var windowStarts = 0
    private(set) var stops = 0
    private(set) var ends: [@Sendable (String) -> Void] = []
    /// Where the pictures of the newest recording go.
    private(set) var gives: (@Sendable (CVPixelBuffer, UInt64) -> Void)?
    var windows: [ActorSurfaceWindowCandidate] = []
    /// Without Accessibility nobody can say where a password is. And macOS may give no recording.
    var hidesPasswords = true, givesNone = false
    /// The keep-out choice each display start was given, and each update the running stream got.
    private(set) var displayKeepOut: [ScreenKeepOutInputs] = []
    private(set) var keepOutUpdates: [ScreenKeepOutInputs] = []
    private(set) var stills = 0
    /// Runs inside the display start, before its stream is handed back: a choice made while the share is starting.
    var onDisplayStart: (@Sendable () async -> Void)?

    func listWindowCandidates() async -> [ActorSurfaceWindowCandidate] { windows }

    func startWindowBufferStream(
        actorID: String,
        candidate: ActorSurfaceWindowCandidate,
        maxEdgePx: Int,
        maxFPS: Int,
        onBuffer: @escaping @Sendable (CVPixelBuffer, UInt64) -> Void,
        onEnded: @escaping @Sendable (String) -> Void
    ) async -> ActorSurfaceStreamToken? {
        lock.lock()
        windowStarts += 1
        ends.append(onEnded)
        lock.unlock()
        return stopCounting()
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
        lock.lock()
        displayStarts += 1
        displayKeepOut.append(keepOut)
        ends.append(onEnded)
        gives = onBuffer
        lock.unlock()
        await onDisplayStart?()
        if givesNone { return nil }
        let token = stopCounting()
        token.attachKeepOut({ [weak self] inputs in
            self?.lock.lock()
            self?.keepOutUpdates.append(inputs)
            self?.lock.unlock()
            return nil
        }, still: { [weak self] in self?.lock.withLock { self?.stills += 1 } })
        return token
    }

    private func stopCounting() -> ActorSurfaceStreamToken {
        ActorSurfaceStreamToken { [weak self] in
            self?.lock.lock()
            self?.stops += 1
            self?.lock.unlock()
        }
    }
}

private final class FakeRoom: RoomVideoRoomTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var all: [String] = []
    private var joinBodiesStorage: [[String: Any]] = []
    var gone = false
    var full = false
    /// Number of transient join failures before succeeding (simulates a lost answer).
    var failJoins = 0
    /// Several can come at the same time.
    var calls: [String] { lock.withLock { all } }
    var joinBodies: [[String: Any]] { lock.withLock { joinBodiesStorage } }
    var peer: [String: Any] = [:]
    var ways: [String: Any] = [:]
    /// How long the answer to a join takes.
    var joinTakes = 0.0
    private var tell: (@Sendable (String, [String: Any]) -> Void)?
    var listening: Bool { lock.withLock { tell != nil } }
    func say(_ name: String, _ data: [String: Any]) { lock.withLock { tell }?(name, data) }

    func call(origin: URL, method: String, path: String, token: String, body: [String: Any]?) async throws -> [String: Any] {
        let shouldFailJoin: Bool = lock.withLock {
            all.append("\(method) \(path)")
            if path.hasSuffix("/join") {
                joinBodiesStorage.append(body ?? [:])
                if failJoins > 0 {
                    failJoins -= 1
                    return true
                }
            }
            return false
        }
        if full { throw RoomVideoRoomFull() }
        if gone { throw RoomVideoRoomGone() }
        if shouldFailJoin { throw URLError(.networkConnectionLost) }
        if path.hasSuffix("/join"), joinTakes > 0 { try await Task.sleep(for: .seconds(joinTakes)) }
        return path.hasSuffix("/join") ? ["peer": peer] : path.hasSuffix("/ice-credentials") ? ways : [:]
    }

    func readEvents(
        origin: URL,
        roomID: String,
        token: String,
        onOpen: @escaping @Sendable () -> Void,
        onEvent: @escaping @Sendable (String, [String: Any]) -> Void
    ) async throws {
        if gone { throw RoomVideoRoomGone() }
        lock.withLock { tell = onEvent }
        onOpen()
        try await Task.sleep(for: .seconds(3600))
    }
}

private let notes = ActorSurfaceWindowCandidate(windowID: 7, appName: "Mail", title: "Notes from the meeting", bounds: CGRect(x: 0, y: 0, width: 800, height: 600))

private final class Reasons: @unchecked Sendable {
    var values: [String] = []
}

private func target(scope: String = "entire_screen", name: String? = nil, key: String = "a-room-key") -> RoomVideoSender.Target {
    RoomVideoSender.Target(
        signalOrigin: URL(string: "https://room.example")!,
        roomID: "room-1",
        surfaceID: "surf-1",
        actorID: "host",
        hostToken: "host-token",
        e2eeKey: key,
        scopeID: scope,
        scopeTarget: name
    )
}

// MARK: - Signing

/// Fixed vectors made by do-work/e2ee_crypto.mjs (signSdpMessage) on 2026-12-23. The root key is 32 bytes of 0x01.
/// Regenerate them if that file changes its signature.
private let vectorRootKey = "AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE"
private let vectorFingerprint = "0A:1B:2C:3D:4E:5F:60:71:82:93:A4:B5:C6:D7:E8:F9:0A:1B:2C:3D:4E:5F:60:71:82:93:A4:B5:C6:D7:E8:F9"
private let vectorOfferSdp = "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\na=fingerprint:sha-256 \(vectorFingerprint)\r\n"
private let vectorAnswerSdp = "v=0\r\no=- 3 4 IN IP4 127.0.0.1\r\na=fingerprint:sha-256 \(vectorFingerprint)\r\n"
private let vectorOfferSig = "dlNiuSlehkSJgTHUaVZBW-nxJZZJsyZdWDM2WXY1prU"
private let vectorAnswerSig = "TPSRFJsjWNPv13WKqHhreF2H_66UXsCpQNBhSdN3T04"

private func vectorOffer(sdp: String = vectorOfferSdp) -> RoomSdpMessage {
    RoomSdpMessage(roomID: "room-1", fromActor: "host", toActor: "viewer", direction: "offer",
                   kind: "p2p", connID: "conn-fixed-1", offerSig: nil, sdp: sdp)
}

private func vectorAnswer(sdp: String = vectorAnswerSdp) -> RoomSdpMessage {
    RoomSdpMessage(roomID: "room-1", fromActor: "viewer", toActor: "host", direction: "answer",
                   kind: "p2p", connID: "conn-fixed-1", offerSig: vectorOfferSig, sdp: sdp)
}

@Test func signingMatchesTheVectorsMadeByE2eeCrypto() throws {
    #expect(try RoomSdpSigner.sdpSignature(vectorOffer(), rootKey: vectorRootKey) == vectorOfferSig)
    #expect(try RoomSdpSigner.sdpSignature(vectorAnswer(), rootKey: vectorRootKey) == vectorAnswerSig)
    let text = String(decoding: RoomSdpSigner.transcript(vectorOffer()), as: UTF8.self)
    #expect(text == "[\"room-1\",\"host\",\"viewer\",\"offer\",\"p2p\",\"conn-fixed-1\",null,\"v=0\\r\\no=- 1 2 IN IP4 127.0.0.1\\r\\na=fingerprint:sha-256 \(vectorFingerprint)\\r\\n\"]")
}

@Test func aMissingSignatureIsRefused() {
    #expect(throws: RoomSdpError.missingSignature) {
        try RoomSdpSigner.verify(vectorOffer(), sdpSig: nil, expectOfferSig: nil, selfActor: "viewer", rootKey: vectorRootKey)
    }
    #expect(throws: RoomSdpError.missingSignature) {
        try RoomSdpSigner.verify(vectorOffer(), sdpSig: "  ", expectOfferSig: nil, selfActor: "viewer", rootKey: vectorRootKey)
    }
}

@Test func aWrongSignatureIsRefused() {
    #expect(throws: RoomSdpError.badSignature) {
        try RoomSdpSigner.verify(vectorOffer(), sdpSig: "AAAA", expectOfferSig: nil, selfActor: "viewer", rootKey: vectorRootKey)
    }
}

@Test func aChangedSdpIsRefusedEvenWithTheRightSignature() {
    let changed = vectorOffer(sdp: vectorOfferSdp.replacingOccurrences(of: "o=- 1 2", with: "o=- 9 2"))
    #expect(throws: RoomSdpError.badSignature) {
        try RoomSdpSigner.verify(changed, sdpSig: vectorOfferSig, expectOfferSig: nil, selfActor: "viewer", rootKey: vectorRootKey)
    }
}

@Test func anAnswerToAnotherOfferIsRefused() {
    #expect(throws: RoomSdpError.answerToOtherOffer) {
        try RoomSdpSigner.verify(vectorAnswer(), sdpSig: vectorAnswerSig, expectOfferSig: "some-other-offer", selfActor: "host", rootKey: vectorRootKey)
    }
}

@Test func aMessageForSomeoneElseOrAReflectedOneIsRefused() {
    #expect(throws: RoomSdpError.notForMe) {
        try RoomSdpSigner.verify(vectorOffer(), sdpSig: vectorOfferSig, expectOfferSig: nil, selfActor: "someone-else", rootKey: vectorRootKey)
    }
    #expect(throws: RoomSdpError.reflected) {
        try RoomSdpSigner.verify(vectorOffer(), sdpSig: vectorOfferSig, expectOfferSig: nil, selfActor: "host", rootKey: vectorRootKey)
    }
}

@Test func aFingerprintNotInTheStandardFormIsRefused() {
    let upperAlgorithm = vectorOfferSdp.replacingOccurrences(of: "sha-256", with: "SHA-256")
    #expect(throws: RoomSdpError.badFingerprint) {
        _ = try RoomSdpSigner.sdpSignature(vectorOffer(sdp: upperAlgorithm), rootKey: vectorRootKey)
    }
    #expect(throws: RoomSdpError.badFingerprint) {
        _ = try RoomSdpSigner.sdpSignature(vectorOffer(sdp: "v=0\r\no=- 1 2 IN IP4 127.0.0.1\r\n"), rootKey: vectorRootKey)
    }
}

// MARK: - Rules

@Test func theLowerIdOpensEachPair() {
    #expect(RoomPeerRules.opensPair(selfID: "a", remoteID: "b"))
    #expect(!RoomPeerRules.opensPair(selfID: "b", remoteID: "a"))
    #expect(!RoomPeerRules.opensPair(selfID: "a", remoteID: "a"))
}

@Test func aCrossingOfferIsIgnoredOnlyByTheImpoliteSide() {
    #expect(RoomPeerRules.offerAction(polite: false, makingOffer: true, stable: true) == .ignore)
    #expect(RoomPeerRules.offerAction(polite: false, makingOffer: false, stable: false) == .ignore)
    #expect(RoomPeerRules.offerAction(polite: true, makingOffer: true, stable: true) == .apply)
    #expect(RoomPeerRules.offerAction(polite: false, makingOffer: false, stable: true) == .apply)
}

@Test func aNewPersonIsConnectedOnlyByTheSideThatOpensThePair() {
    #expect(RoomPeerRules.announce(opensPair: true, current: nil, peerSession: "s1") == .connect)
    #expect(RoomPeerRules.announce(opensPair: false, current: nil, peerSession: "s1") == .nothing)
}

@Test func anOfferFromAnotherConnectionNeverEndsAWorkingOne() {
    let working: (connectionID: String, session: String?, connected: Bool) = ("c1", "s1", true)
    let dead: (connectionID: String, session: String?, connected: Bool) = ("c1", "s1", false)
    #expect(RoomPeerRules.connectionChoice(current: nil, connectionID: "c2", session: "s1") == .open)
    #expect(RoomPeerRules.connectionChoice(current: working, connectionID: "c1", session: "s1") == .use)
    #expect(RoomPeerRules.connectionChoice(current: working, connectionID: "c2", session: "s1") == .refuse)
    #expect(RoomPeerRules.connectionChoice(current: dead, connectionID: "c2", session: "s1") == .replace)
    #expect(RoomPeerRules.connectionChoice(current: working, connectionID: "c2", session: "s2") == .replace)
}

@Test func aPersonWhoComesBackInANewSessionIsReplacedNotReused() {
    let old = RoomLinkSnapshot(session: "old", state: .connected, haveLocalOffer: false)
    #expect(RoomPeerRules.announce(opensPair: true, current: old, peerSession: "new") == .connect)
    #expect(RoomPeerRules.announce(opensPair: false, current: old, peerSession: "new") == .nothing)
}

@Test func aDroppedConnectionIsRestartedInTheSameSession() {
    let failed = RoomLinkSnapshot(session: "s1", state: .failed, haveLocalOffer: false)
    #expect(RoomPeerRules.announce(opensPair: true, current: failed, peerSession: "s1") == .restartIce)
}

@Test func aConnectionOpenedWithoutInternetLooksForAWayAgain() {
    for state in [RoomLinkState.new, .connecting] {
        for waits in [true, false] {
            let stuck = RoomLinkSnapshot(session: "s1", state: state, haveLocalOffer: waits, isOld: true)
            #expect(RoomPeerRules.announce(opensPair: true, current: stuck, peerSession: "s1") == .restartIce)
            #expect(RoomPeerRules.announce(opensPair: false, current: stuck, peerSession: "s1") == .restartIce)
        }
    }
    let live = RoomLinkSnapshot(session: "s1", state: .connected, haveLocalOffer: false, isOld: true)
    #expect(RoomPeerRules.announce(opensPair: true, current: live, peerSession: "s1") == .nothing)
}

@Test func aConnectionThatWorkedAndGetsNoAnswerIsStartedAfresh() {
    #expect(RoomPeerRules.startsAfresh(opensPair: true, worked: true, state: .disconnected, unanswered: true))
    #expect(RoomPeerRules.startsAfresh(opensPair: true, worked: true, state: .failed, unanswered: true))
    #expect(!RoomPeerRules.startsAfresh(opensPair: true, worked: true, state: .connected, unanswered: true), "a slow answer never ends a call that goes on")
    #expect(!RoomPeerRules.startsAfresh(opensPair: false, worked: true, state: .failed, unanswered: true), "only one of the two")
    #expect(!RoomPeerRules.startsAfresh(opensPair: true, worked: false, state: .new, unanswered: true), "the first call is repeated as it is")
}

@Test func aConnectedPersonIsLeftAloneWhenAnnouncedAgain() {
    let live = RoomLinkSnapshot(session: "s1", state: .connected, haveLocalOffer: false)
    #expect(RoomPeerRules.announce(opensPair: true, current: live, peerSession: "s1") == .nothing)
}

@Test func aPendingOfferIsOfferedAgainWhenThePersonAnnouncesAgain() {
    let pending = RoomLinkSnapshot(session: "s1", state: .connecting, haveLocalOffer: true)
    #expect(RoomPeerRules.announce(opensPair: true, current: pending, peerSession: "s1") == .offerAgain)
}

@Test func aPictureGoesOnlyOnACheckedConnection() {
    #expect(RoomPeerRules.pictureSender(verified: false, track: "screen") == nil)
    #expect(RoomPeerRules.pictureSender(verified: true, track: "screen") == "screen")
}

// MARK: - Still screens

@Test func aStillScreenIsSentAgainEveryHalfSecond() {
    var pacer = StillPicturePacer()
    #expect(pacer.isDue(now: 0))
    pacer.noteSent(now: 0)
    #expect(!pacer.isDue(now: 0.1))
    #expect(pacer.isDue(now: 0.5))
}

@Test func aPersonWhoJoinsOnAStillScreenGetsThePictureAtOnce() {
    var pacer = StillPicturePacer()
    pacer.noteSent(now: 10)
    #expect(!pacer.isDue(now: 10.05))
    pacer.sendNext()
    #expect(pacer.isDue(now: 10.05))
}

// MARK: - Connections

@Test func stoppingClosesEveryConnectionAndForgetsIt() {
    var table = RoomLinkTable<FakeLink>()
    let first = FakeLink()
    let second = FakeLink()
    let third = FakeLink()
    table.replace("a", with: first)
    table.replace("b", with: second)
    table.replace("a", with: third)
    #expect(first.closes == 1, "a replaced connection is closed")
    table.closeAll()
    #expect(second.closes == 1 && third.closes == 1)
    #expect(table.links.isEmpty)
}

@Test func aRemovedPersonIsClosedAndNotKept() {
    var table = RoomLinkTable<FakeLink>()
    let link = FakeLink()
    table.replace("gone", with: link)
    table.remove("gone")
    #expect(link.closes == 1)
    #expect(table["gone"] == nil)
}

// MARK: - Offers

@Test func anOfferIsAnsweredOnceAndARepeatGetsTheSameAnswer() throws {
    var ledger = RoomOfferLedger()
    #expect(try ledger.admit("conn", "sig-1") == .process)
    #expect(try ledger.admit("conn", "sig-1") == .busy, "a copy still being answered is ignored")
    ledger.finish("conn", "sig-1", answer: ["sdp_sig": "answer-1"])
    #expect(try ledger.admit("conn", "sig-1") == .resend)
    #expect(ledger.answer("conn", "sig-1")?["sdp_sig"] as? String == "answer-1")
}

@Test func anAbandonedOfferCanBeAnsweredLater() throws {
    var ledger = RoomOfferLedger()
    #expect(try ledger.admit("conn", "sig-1") == .process)
    ledger.abandon("conn", "sig-1")
    #expect(try ledger.admit("conn", "sig-1") == .process)
}

@Test func anOfferReplacedByANewerOneCannotComeBack() throws {
    var ledger = RoomOfferLedger()
    #expect(try ledger.admit("conn", "sig-1") == .process)
    #expect(try ledger.admit("conn", "sig-2") == .process)
    #expect(throws: RoomOfferLedger.Failure.replayed) {
        _ = try ledger.admit("conn", "sig-1")
    }
}

@Test func aClosedConnectionTakesNoMoreOffers() throws {
    var ledger = RoomOfferLedger()
    ledger.close("conn")
    #expect(throws: RoomOfferLedger.Failure.connectionEnded) {
        _ = try ledger.admit("conn", "sig-1")
    }
}

@Test func closingAConnectionDropsItsOfferEntryAndIgnoresLateAnswers() throws {
    var ledger = RoomOfferLedger()
    #expect(try ledger.admit("conn", "sig-1") == .process)
    ledger.close("conn")
    ledger.finish("conn", "sig-1", answer: ["sdp_sig": "late"])
    #expect(ledger.openEntryCount == 0)
    #expect(ledger.answer("conn", "sig-1") == nil)
    #expect(throws: RoomOfferLedger.Failure.connectionEnded) {
        _ = try ledger.admit("conn", "sig-2")
    }
}

// MARK: - Sender

@MainActor
@Test func aConnectionThatClosesWhileItIsWrittenToDoesNotEndTheApp() {
    _ = RoomVideoSender(captureBackend: FakeBufferCapture(), room: FakeRoom())
    var now = sigaction()
    sigaction(SIGPIPE, nil, &now)
    #expect(unsafeBitCast(now.__sigaction_u.__sa_handler, to: Int.self) == unsafeBitCast(SIG_IGN, to: Int.self))
}

@MainActor
@Test func noKeyMeansNothingStarts() async {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let started = await sender.start(target: target(key: ""), onStopped: { _ in })
    #expect(!started)
    #expect(!sender.isRunning)
    #expect(capture.displayStarts == 0 && capture.windowStarts == 0)
    #expect(room.calls.isEmpty)
}

/// Without Accessibility nobody can say where a password is.
@MainActor
@Test func nothingIsRecordedForOthersWhenPasswordsCannotBeHidden() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    capture.windows = [notes]
    capture.hidesPasswords = false
    #expect(await !sender.start(target: target(), onStopped: { _ in }))
    #expect(await !sender.start(target: target(scope: "window", name: "7"), onStopped: { _ in }))
    #expect(!sender.isRunning && room.calls.isEmpty)
    // One more screen in a call that runs already.
    room.peer = ["actor_id": "ben", "acl_mode": "draw"]
    sender.join(try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)"), onStopped: { _ in })
    #expect(await roomSettles { sender.mayPoint && room.calls.contains("GET rooms/room-1/ice-credentials") })
    try await Task.sleep(for: .milliseconds(20))
    #expect(await sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Screen", onEnded: { _ in }) == nil)
    #expect(capture.displayStarts == 0 && capture.windowStarts == 0 && sender.isRunning)
    sender.stop()
}

/// macOS gives no recording, or ends one while somebody shares, for example while the screen sleeps.
@MainActor
@Test func withoutAStreamNothingOfTheScreenGoesOut() async throws {
    let capture = FakeBufferCapture(), sender = RoomVideoSender(captureBackend: capture, room: FakeRoom()), reasons = Reasons()
    sender.retryGap = 0.02
    capture.givesNone = true
    #expect(await !sender.start(target: target(), onStopped: { _ in }))
    #expect(!sender.isRunning)

    // It comes back by itself, with what the owner chose meanwhile, and at once, also when nothing moves on the screen.
    capture.givesNone = false
    #expect(await sender.start(target: target(), onStopped: { reasons.values.append($0) }))
    let chosen = ScreenKeepOutInputs(bundleIDs: ["com.example.bank"]), before = capture.displayStarts, stills = capture.stills
    capture.givesNone = true
    capture.ends[capture.ends.count - 1]("Virtual display disconnected")
    #expect(await roomSettles { capture.displayStarts > before + 1 })
    sender.setKeepOut(chosen)
    capture.givesNone = false
    #expect(await roomSettles { capture.stills > stills })
    #expect(sender.isRunning && reasons.values.isEmpty && capture.displayKeepOut.last == chosen)

    // It doesn't come back.
    capture.givesNone = true
    capture.ends[capture.ends.count - 1]("Virtual display disconnected")
    #expect(await roomSettles { !sender.isRunning })
    #expect(reasons.values == [RoomVideoSender.noPicture])

    // The person stopped it with macOS's own button. It never begins again by itself.
    capture.givesNone = false
    #expect(await sender.start(target: target(), onStopped: { reasons.values.append($0) }))
    let last = capture.displayStarts
    capture.ends[capture.ends.count - 1](ScreenCaptureKitSurfaceBackend.stoppedInMacOS)
    #expect(await roomSettles { !sender.isRunning })
    try await Task.sleep(for: .milliseconds(80))
    #expect(reasons.values.last == ScreenCaptureKitSurfaceBackend.stoppedInMacOS && capture.displayStarts == last)
}

/// The screen sleeps, and friends keep the last picture. An AI covers something that is in it.
@MainActor
@Test func whatIsCoveredWhileNoRecordingComesDoesNotStayInTheLastPicture() async throws {
    let capture = FakeBufferCapture(), sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    (sender.retryGap, sender.mask) = (0.02, SecureFieldMask())
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    let sink = try #require(sender.shares.values.first).sink
    func isBlack() -> Bool { sink.latestPicture().map { SafePicturesTests.light($0).allSatisfy { $0.allSatisfy { $0 == 16 } } } == true }
    func cover() async -> (SecureFieldMask.Cover?, Bool) {
        var its: SecureFieldMask.Cover?
        let place = SecureFieldMask.Field(covering: [MarkSpot(rect: CGRect(x: 10, y: 10, width: 20, height: 20))], room: 2)
        let isHidden = await withCheckedContinuation { done in its = sender.mask.cover(place, within: 20) { done.resume(returning: $0) } }
        return (its, isHidden)
    }
    capture.gives?(SafePicturesTests.picture(), DispatchTime.now().uptimeNanoseconds)
    let first = await cover()
    #expect(first.1 && !isBlack(), "the recording sees to it as long as there is one")
    capture.givesNone = true
    let before = capture.displayStarts
    capture.ends[capture.ends.count - 1]("Virtual display disconnected")
    #expect(await roomSettles { capture.displayStarts > before })
    #expect(!isBlack(), "friends keep the last picture")
    let second = await cover()
    #expect(second.1 && isBlack())
    // The recording comes back, and so does the picture.
    capture.givesNone = false
    let then = capture.displayStarts
    #expect(await roomSettles { capture.displayStarts > then })
    capture.gives?(SafePicturesTests.picture(), DispatchTime.now().uptimeNanoseconds)
    #expect(!isBlack())
    let third = await cover()
    #expect(third.1 && !isBlack())
    sender.stop()
}

@MainActor
@Test func aWindowThatIsNotOpenSendsNothingAndNeverBecomesTheWholeScreen() async {
    let capture = FakeBufferCapture()
    let sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    #expect(await !sender.start(target: target(scope: "window", name: "Notes"), onStopped: { _ in }))
    #expect(await !sender.start(target: target(scope: "window", name: nil), onStopped: { _ in }))
    #expect(await !sender.start(target: target(scope: "layer", name: "Notes"), onStopped: { _ in }))
    #expect(capture.windowStarts == 0 && capture.displayStarts == 0)
    #expect(!sender.isRunning)
}

@MainActor
@Test func joinWaitsForTheEventStreamToOpen() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    #expect(await roomSettles { room.calls.contains("GET rooms/room-1/ice-credentials") })
    #expect(room.calls.first == "POST rooms/room-1/join")
    #expect(capture.displayStarts == 1)
    sender.stop()
}

/// A pass for the relay lasts ten minutes, a call lasts longer. Somebody who comes in late needs one that still works.
@MainActor
@Test func aRelayPassPastHalfItsLifeIsReplacedBeforeTheNextPerson() async throws {
    let room = FakeRoom()
    room.ways = ["ttl_seconds": 0.2]
    let sender = RoomVideoSender(captureBackend: FakeBufferCapture(), room: room)
    func asked() -> Int { room.calls.filter { $0 == "GET rooms/room-1/ice-credentials" }.count }
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    #expect(await roomSettles { asked() == 1 })
    try await Task.sleep(for: .milliseconds(200))
    room.ways = ["ttl_seconds": 600]
    room.say("peer.joined", ["peer": ["actor_id": "late", "session_id": "s1"]])
    #expect(await roomSettles { asked() == 2 })
    room.say("peer.joined", ["peer": ["actor_id": "later", "session_id": "s2"]])
    try await Task.sleep(for: .milliseconds(100))
    #expect(asked() == 2, "the new one is still good")
    sender.stop()
}

/// A choice made while the share is starting: the capture began with the choice from before the start, and the choice
/// made during the start reaches the running stream once it exists.
@MainActor
@Test func aChoiceMadeWhileTheShareIsStartingReachesTheRunningStream() async throws {
    let capture = FakeBufferCapture()
    let sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    let chosen = ScreenKeepOutInputs(bundleIDs: ["com.example.bank"])
    capture.onDisplayStart = { [sender] in await MainActor.run { sender.setKeepOut(chosen) } }
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    #expect(await roomSettles { capture.stills > 0 }, "a screen where nothing moves still gives a picture after the change")
    #expect(capture.displayKeepOut == [ScreenKeepOutInputs()])
    #expect(capture.keepOutUpdates.last == chosen)
    sender.stop()
}

@MainActor
@Test func aStoppedEarlierShareCannotStopTheNewOne() async throws {
    let capture = FakeBufferCapture()
    let sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    let earlierEnd = capture.ends[0]
    sender.stop()
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    earlierEnd("Virtual display disconnected")
    try await Task.sleep(for: .milliseconds(50))
    #expect(sender.isRunning && capture.displayStarts == 2, "the older stream ending must not stop the newer share, nor start a third")
    sender.stop()
}

@MainActor
@Test func aClosedWindowStopsTheShareAndSaysWhy() async throws {
    let capture = FakeBufferCapture()
    let sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    let reasons = Reasons()
    capture.windows = [notes]
    #expect(await sender.start(target: target(scope: "window", name: "7"), onStopped: { reasons.values.append($0) }))
    capture.ends[0]("Attached window closed or unavailable")
    #expect(await roomSettles { !sender.isRunning })
    #expect(reasons.values == ["Attached window closed or unavailable"])
    #expect(capture.stops == 1 && capture.displayStarts == 0, "the capture is stopped")
}

@MainActor
@Test func aClosedRoomStopsTheShareAndSaysSo() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    room.gone = true
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let reasons = Reasons()
    _ = await sender.start(target: target(), onStopped: { reasons.values.append($0) })
    #expect(await roomSettles { !sender.isRunning })
    #expect(reasons.values == [RoomVideoSender.roomClosed])
}

@MainActor
@Test func aFullRoomStopsTheGuestAndSaysSo() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    room.full = true
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let reasons = Reasons()
    let link = try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)")
    sender.join(link, onStopped: { reasons.values.append($0) })
    #expect(await roomSettles { !sender.isRunning })
    #expect(reasons.values == [RoomVideoSender.roomFull])
    #expect(room.calls.filter { $0.hasSuffix("/join") }.count == 1, "stops asking after meeting a full room")
}

@MainActor
@Test func aLostJoinAnswerRetriesWithTheSameVisitID() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    room.peer = ["actor_id": "link~abc1234567890123", "acl_mode": "draw"]
    room.failJoins = 1
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let link = try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)")
    sender.join(link, onStopped: { _ in })
    #expect(await roomSettles { sender.ready })
    let bodies = room.joinBodies
    #expect(bodies.count == 2)
    let firstID = try #require(bodies[0]["visit_id"] as? String)
    let secondID = try #require(bodies[1]["visit_id"] as? String)
    #expect(!firstID.isEmpty && firstID == secondID, "retry carries the same visit_id")
    sender.stop()
}

@MainActor
@Test func aSnapshotAfterANetworkBreakUpdatesWhatThisGuestMayDo() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    room.peer = ["actor_id": "link~abc1234567890123", "acl_mode": "draw"]
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let link = try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)")
    sender.join(link, onStopped: { _ in })
    defer { sender.stop() }
    // A legacy join can be ready before readEvents installs the snapshot callback.
    try #require(await roomSettles { sender.ready && room.listening })
    #expect(sender.mayPoint)

    // Host changed ACL during a network break: the guest learns it from room.snapshot on reconnect.
    room.say("room.snapshot", [
        "peers": [
            ["actor_id": "host", "acl_mode": "control", "is_host": true],
            ["actor_id": "link~abc1234567890123", "acl_mode": "view", "is_host": false],
        ],
    ])
    #expect(await roomSettles { !sender.mayPoint })

    room.say("room.snapshot", [
        "peers": [
            ["actor_id": "host", "acl_mode": "control", "is_host": true],
            ["actor_id": "link~abc1234567890123", "acl_mode": "draw", "is_host": false],
        ],
    ])
    #expect(await roomSettles { sender.mayPoint })
}

/// A guest who may draw shares screens of their own. Each one ends by itself, and the call goes on.
@MainActor
@Test func aGuestSharesScreensAndTheRoomGoesOnWhenOneEnds() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    room.peer = ["actor_id": "ben", "acl_mode": "draw"]
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let link = try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)")
    capture.windows = [notes]
    func share(_ window: String? = nil) async -> String? {
        await sender.share(scopeID: window == nil ? "entire_screen" : "window", scopeTarget: window, title: "Screen", onEnded: { _ in ended += 1 })
    }
    var ended = 0
    #expect(await share() == nil && capture.displayStarts == 0, "in no room")
    sender.join(link, onStopped: { _ in })
    let first = try #require(await share()), second = try #require(await share("7"))
    #expect(first != second && room.calls.filter { $0 == "POST rooms/room-1/surfaces" }.count == 2)
    sender.stopSharing(first)
    #expect(await roomSettles { room.calls.contains("DELETE rooms/room-1/surfaces/\(first)") })
    #expect(capture.stops == 1 && ended == 0)
    capture.ends[1]("Attached window closed or unavailable")
    #expect(await roomSettles { ended == 1 && room.calls.contains("DELETE rooms/room-1/surfaces/\(second)") })
    #expect(sender.isRunning && capture.stops == 2)
    sender.stop()

    room.peer["acl_mode"] = "view"
    sender.join(link, onStopped: { _ in })
    #expect(await share() == nil && capture.displayStarts == 1, "a link that only lets them watch")
    sender.stop()
}

/// On a slow line the room answers late. Share, pressed at once, waits for it, but never into another room and not for long.
@MainActor
@Test func sharePressedRightAfterJoiningWaitsForTheRoom() async throws {
    let capture = FakeBufferCapture()
    let room = FakeRoom()
    (room.peer, room.joinTakes) = (["actor_id": "ben", "acl_mode": "draw"], 0.5)
    let sender = RoomVideoSender(captureBackend: capture, room: room)
    let link = try RoomFragmentLink.parse("https://room.example/r/room-1#t=pass&k=\(vectorRootKey)")
    @MainActor @Sendable func share() async -> String? { await sender.share(scopeID: "entire_screen", scopeTarget: nil, title: "Screen", onEnded: { _ in }) }
    sender.join(link, onStopped: { _ in })
    #expect(!sender.ready)
    #expect(await share() != nil && capture.displayStarts == 1)

    sender.join(link, onStopped: { _ in })
    async let early = share()
    try await Task.sleep(for: .milliseconds(100))
    sender.join(link, onStopped: { _ in })
    #expect(await early == nil && capture.displayStarts == 1, "they left the room it was for")

    sender.join(link, onStopped: { _ in })
    async let stopped = share()
    try await Task.sleep(for: .milliseconds(100))
    sender.stopSharing()
    #expect(await stopped == nil)
    #expect(await roomSettles { sender.ready })
    #expect(capture.displayStarts == 1, "they stopped it before the room answered")

    sender.join(link, onStopped: { _ in })
    async let covered = share()
    try await Task.sleep(for: .milliseconds(100))
    let bank = ScreenKeepOutInputs(bundleIDs: ["com.example.bank"])
    sender.setKeepOut(bank)
    #expect(await covered != nil && capture.displayKeepOut.last == bank, "what is kept out counts as it is when the screen goes out")
    let starts = capture.displayStarts

    (room.joinTakes, sender.readyWait) = (30, 0.2)
    sender.join(link, onStopped: { _ in })
    #expect(await share() == nil && !sender.ready && capture.displayStarts == starts, "a room that doesn't answer")
    sender.stop()
}

@MainActor
@Test func stopEndsCaptureAndEveryConnection() async {
    let capture = FakeBufferCapture()
    let sender = RoomVideoSender(captureBackend: capture, room: FakeRoom())
    #expect(await sender.start(target: target(), onStopped: { _ in }))
    sender.stop()
    #expect(!sender.isRunning)
    #expect(capture.stops == 1)
}

@Test func addressesThatOvertakeTheOfferAreKeptForItsConnection() {
    var early = RoomEarlyAddresses<String>()
    early.hold("a1", from: "friend", session: "s1")
    early.hold("a2", from: "friend", session: "s1")
    early.hold("b1", from: "other", session: nil)
    #expect(early.take(from: "friend", session: "s1") == ["a1", "a2"], "in the order they came")
    #expect(early.take(from: "friend", session: "s1").isEmpty, "once")
    #expect(early.take(from: "other", session: nil) == ["b1"])
}

@Test func addressesOfAnEarlierVisitAndOfSomeoneWhoLeftAreForgotten() {
    var early = RoomEarlyAddresses<Int>()
    early.hold(1, from: "friend", session: "before")
    early.hold(2, from: "friend", session: "now")
    #expect(early.take(from: "friend", session: "before").isEmpty)
    #expect(early.take(from: "friend", session: "now") == [2])
    early.hold(3, from: "friend", session: "now")
    early.forget("friend")
    #expect(early.take(from: "friend", session: "now").isEmpty)
    // Nobody can fill this Mac's memory with them.
    for n in 0..<1_000 { early.hold(n, from: "flood", session: nil) }
    #expect(early.take(from: "flood", session: nil).count == RoomEarlyAddresses<Int>.mostEach)
    for n in 0..<1_000 { early.hold(n, from: "p\(n)", session: nil) }
    #expect((0..<1_000).filter { !early.take(from: "p\($0)", session: nil).isEmpty }.count == RoomEarlyAddresses<Int>.mostPeople)
}
