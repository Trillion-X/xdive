#if os(iOS)
import Combine
import SwiftUI
import UIKit

/// A moment in a room that is worth a touch. The app that shows the room says what each feels like.
public enum RoomMoment: String, CaseIterable, Sendable {
    case found, wrong, joined, came, left, pointed, drew, crossed, asked, allowed, paused, voiceOn, voiceOff, mayMore, mayLess, lost, back, ended

    /// The phone's own plain touches, for an app that brings none.
    @MainActor
    public static func plain(_ moment: RoomMoment) {
        switch moment {
        case .found, .joined, .allowed, .back: UINotificationFeedbackGenerator().notificationOccurred(.success)
        case .wrong, .lost: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .asked, .ended: UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .came, .voiceOn, .mayMore: UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .left, .voiceOff, .paused, .mayLess: UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        case .pointed, .drew: UIImpactFeedbackGenerator(style: .light).impactOccurred()
        case .crossed: CursorHandoffHaptics.shared.playHandoff(reduceMotion: UIAccessibility.isReduceMotionEnabled)
        }
    }
}

/// One room on this phone: what its screen shows, and everything a person can do in it. The screen, its keys and the app's own
/// bar all use this one, so a key does the same wherever it stands.
@MainActor
public final class LiveRoom: ObservableObject {
    public let transport: RoomTransportClient
    public let page = RoomPage()
    let gaze = RoomGaze()
    public var feel: (RoomMoment) -> Void = RoomMoment.plain
    /// The microphone is about to be the room's, or is free again.
    public var usesMicrophone: (Bool) -> Void = { _ in }
    /// Somebody misbehaves, and the app knows whom to tell. Answers a short thing to say, if there is one. Without it nobody is
    /// offered to report anyone.
    public var report: (@MainActor (RoomPeer) async -> String?)?

    @Published public private(set) var isDrawing = false
    /// What this person draws stays until it is taken back, instead of fading.
    @Published public var inkStays = false
    @Published public private(set) var isQuiet = false
    @Published public private(set) var hasInk = false
    @Published private(set) var crossing: (event: CursorHandoffEvent, at: Date)?
    /// Whose face is open, and which key.
    @Published var opened: String?
    @Published var held: RoomKeys.Key?
    /// One short thing to say, for a moment.
    @Published private(set) var word: String?
    /// Why a link from outside the app opened no room. Its door says it.
    @Published public var trouble: String?
    /// People who came in just now: their names show for a moment.
    @Published private(set) var fresh: Set<String> = []

    private var isVoiceResting = false
    private var marks: [String] = []
    private var holds: Set<AnyCancellable> = []
    private var showing: Task<Void, Never>?
    private var hum: Task<Void, Never>?

    public init(transport: RoomTransportClient) {
        self.transport = transport
        page.person = { [weak transport] in transport?.person(ofConnection: $0) }
        page.me = { [weak transport] in transport?.myID }
        page.onMe = { [weak transport] in transport?.useVisitorID($0) }
        transport.onNews = { [weak self] in self?.take($0) }
        transport.onHandoffReceived = { [weak self] in self?.cross($0) }
        // Whoever watches the room also sees what changes on the line to it: who is there, what this person may do, the microphone.
        transport.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &holds)
        transport.$activeRoomURL.removeDuplicates().sink { [weak self] url in
            guard let self else { return }
            if let url { page.open(url) } else { page.close() }
            marks = []
            hasInk = false
            isDrawing = false
            isQuiet = false
            isVoiceResting = false
            opened = nil
            held = nil
            word = nil
        }.store(in: &holds)
        transport.$phase.removeDuplicates().scan((RoomConnectionPhase.idle, RoomConnectionPhase.idle)) { ($0.1, $1) }.sink { [weak self] before, now in
            switch (before, now) {
            case (.connecting, .connected):
                self?.feel(.joined)
                // Everybody who is there is glad to see them.
                self?.people.forEach { self?.greet($0) }
            case (.reconnecting, .connected), (.offline, .connected): self?.feel(.back)
            default: break
            }
        }.store(in: &holds)
        page.$isVoiceOn.removeDuplicates().dropFirst().sink { [weak self] isOn in
            self?.transport.setMicLive(isOn)
            self?.usesMicrophone(isOn)
            if self?.isVoiceResting != true { self?.feel(isOn ? .voiceOn : .voiceOff) }
        }.store(in: &holds)
        page.$said.compactMap { $0 }.sink { [weak self] in self?.pageSaid($0) }.store(in: &holds)
    }

    /// A made-up room, for an app started to be shown: its people speak in turn.
    public func showMadeUp() {
        guard RoomTransportClient.isDemo else { return }
        hum?.cancel()
        hum = Task { [weak self] in
            var beat = 0.0
            while !Task.isCancelled, let self {
                let people = (transport.snapshot?.peers ?? []).filter { $0.id != self.me }
                if !people.isEmpty {
                    let speaker = people[Int(beat / 4) % people.count]
                    page.voices.hear(speaker.id, max(0, 0.06 + 0.06 * sin(beat * 9) + 0.05 * sin(beat * 23)))
                }
                if transport.isMicLive { page.voices.hear(me, max(0, 0.05 + 0.05 * sin(beat * 11) + 0.04 * sin(beat * 19))) }
                beat += 0.06
                try? await Task.sleep(nanoseconds: 60_000_000)
            }
        }
    }

    // MARK: What is true now

    public var me: String { transport.myID ?? transport.deviceID }
    public var mayAct: Bool { (transport.snapshot?.myPermission ?? .view) >= .draw }
    public var isHost: Bool { transport.snapshot?.myPermission == .host }
    public var isVoiceOn: Bool { transport.isMicLive }
    /// Whose microphone is open.
    func isOpen(_ peer: RoomPeer) -> Bool { peer.id == me ? isVoiceOn : peer.presence == .speaking }
    /// The others first, in the order they came. This person last, nearest their thumb.
    var people: [RoomPeer] {
        let all = transport.snapshot?.peers ?? []
        return all.filter { $0.id != me } + all.filter { $0.id == me }
    }

    // MARK: Somebody who shouldn't be here

    func takeOut(_ peer: RoomPeer) {
        opened = nil
        Task { do { try await transport.takeOut(peer.id) } catch { feel(.wrong); show("\(peer.displayName) is still here. Try again.") } }
    }

    func tell(on peer: RoomPeer) {
        guard let report else { return }
        opened = nil
        Task { if let said = await report(peer) { show(said) } }
    }

    // MARK: The three keys

    public func pressVoice() { turnVoice(on: !isVoiceOn) }

    /// Says outright whether the room hears them, so who asks for quiet twice stays quiet. It also counts while their voice rests.
    public func turnVoice(on isOn: Bool) {
        guard mayAct else { return }
        isVoiceResting = false
        guard transport.activeRoomURL != nil else {
            transport.setMicLive(isOn)
            return feel(isOn ? .voiceOn : .voiceOff)
        }
        // The page never tells of a microphone that was shut before it was open, so it's given back here.
        if isOn || !page.isVoiceOn { usesMicrophone(isOn) }
        page.turnVoice(on: isOn)
        if page.isMicrophoneRefused { usesMicrophone(false); feel(.wrong) }
    }

    /// While the person talks to somebody else, the room doesn't hear them. It hears them again after, if it did before.
    public func rest(_ isResting: Bool) {
        if isResting, isVoiceOn {
            turnVoice(on: false)
            isVoiceResting = true
        } else if !isResting, isVoiceResting { turnVoice(on: true) }
    }

    public func pressDraw() {
        guard mayAct else { return }
        isDrawing.toggle()
        feel(isDrawing ? .drew : .pointed)
    }

    /// Brings the cursor over from the computer to this phone.
    public func bringCursor() {
        guard mayAct else { return }
        Task {
            await transport.emitCursorHandoff(toDeviceID: transport.deviceID, normalizedY: 0.48, targetYNorm: 0.52, velocityPtS: 1520, accentCSS: transport.hostConfig.darkTokens.own(me).cssHex)
        }
    }

    public func sendCursorBack() {
        guard mayAct else { return }
        Task {
            await transport.emitCursorHandoff(toDeviceID: "host", fromEdge: .left, toEdge: .right, normalizedY: 0.42, targetXNorm: 0.88, targetYNorm: 0.42, velocityPtS: 1640)
        }
    }

    // MARK: Behind a hold, or a face

    public func quiet(_ isOn: Bool) {
        isQuiet = isOn
        page.quiet(isOn)
        feel(isOn ? .paused : .voiceOn)
    }

    public func takeBack() {
        guard let last = marks.popLast() else { return }
        page.erase([last])
        hasInk = !marks.isEmpty
        feel(.left)
    }

    public func takeAllBack() {
        page.erase(marks)
        marks = []
        hasInk = false
        feel(.left)
    }

    func point(at spot: CGPoint?) { if let spot { page.point(at: spot) } else { page.lift() } }

    func ping(at spot: CGPoint) {
        feel(.pointed)
        guard mayAct else { return }
        page.point(at: spot)
    }

    /// Answers whether the page has the stroke now. Without a page (a made-up room) the phone keeps it.
    func draw(_ points: [CGPoint], width: Double, colour: String) async -> Bool {
        let id = "mark:\(UUID().uuidString.lowercased())"
        feel(.drew)
        guard await page.draw(id, points, colour: colour, width: width, fades: !inkStays) else { return false }
        if inkStays { marks.append(id); hasInk = true }
        return true
    }

    func answer(_ ask: ConfirmActionItem, _ isAllowed: Bool) {
        feel(isAllowed ? .allowed : .paused)
        Task { await transport.respondToConfirm(item: ask, allow: isAllowed) }
    }

    func say(_ words: String, to peer: RoomPeer) {
        Task {
            await transport.sendActorSteer(targetIDs: [peer.id], text: words, modality: "text")
            if let notice = transport.lastDeliveryNotice { show(notice == "Nobody is listening." ? "\(peer.displayName) isn’t listening." : notice) }
        }
    }

    // MARK: What happens in the room

    private func take(_ news: RoomNews) {
        switch news {
        case let .came(peer):
            feel(.came)
            greet(peer)
        case let .left(peer):
            if opened == peer.id { opened = nil }
            feel(.left)
        case let .mayNow(permission):
            let isMore = permission >= .draw
            if !isMore {
                isDrawing = false
                // The page leaves an open microphone open. Who may only watch is not heard.
                page.turnVoice(on: false)
            }
            feel(isMore ? .mayMore : .mayLess)
        case .asked: feel(.asked)
        case .ended:
            usesMicrophone(false)
            feel(.ended)
        case .crossed, .settled: break
        }
    }

    private func greet(_ peer: RoomPeer) {
        fresh.insert(peer.id)
        Task { [weak self] in try? await Task.sleep(nanoseconds: 4_000_000_000); self?.fresh.remove(peer.id) }
    }

    /// Whoever sent the cursor over sends it in their own colour.
    private func cross(_ event: CursorHandoffEvent) {
        var event = event
        event.accentCSS = event.accentCSS ?? people.first { $0.id == event.peerID }.map { transport.hostConfig.darkTokens.own($0).cssHex }
        crossing = (event, Date())
        feel(.crossed)
    }

    func crossed() { crossing = nil }

    /// The page's own words are long, and for a page. Those the phone can say better, or shows anyway, are left out.
    private func pageSaid(_ words: String) {
        switch words {
        case "Voice on", "Voice muted", "Cursor pulled to this screen", "Overlay paused", "Cursor handoff preview": return
        case "Microphone stopped": usesMicrophone(false)
        case _ where words.hasPrefix("Microphone is blocked"), "No microphone found to talk with.", "The microphone could not start.", "This browser can't open a microphone.":
            usesMicrophone(false)
            feel(.wrong)
            show("The microphone didn’t open.")
        default: show(words)
        }
    }

    func show(_ words: String) {
        word = words
        showing?.cancel()
        showing = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 3_200_000_000)
            if !Task.isCancelled { self?.word = nil }
        }
    }
}
#endif
