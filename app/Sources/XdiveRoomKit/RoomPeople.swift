#if os(iOS)
import SwiftUI

/// A tap on a face shows what that person can do in this room.
struct RoomPeople: View {
    @ObservedObject var room: LiveRoom
    let people: [RoomPeer]
    /// The line to the room is lost: nobody is heard, so they sleep.
    let isAsleep: Bool
    let isSmall: Bool
    let asks: String?
    @Environment(\.accessibilityReduceMotion) private var isStill

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: isSmall ? 8 : 12) {
                ForEach(people) { peer in
                    PersonFace(room: room, peer: peer, mood: isAsleep ? .asleep : asks == peer.id ? .asking : room.fresh.contains(peer.id) ? .glad : .calm,
                               size: isSmall ? 40 : 56, showsName: !isSmall || room.fresh.contains(peer.id))
                        .transition(.scale(scale: 0.2, anchor: .top).combined(with: .opacity))
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .containerRelativeFrame(.horizontal) { width, _ in width }
            .fixedSize(horizontal: people.count > (isSmall ? 12 : 5), vertical: false)
        }
        .scrollClipDisabled()
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .animation(.room(isStill, 0.42, 0.7), value: people.map(\.id))
    }
}

struct PersonFace: View {
    @ObservedObject var room: LiveRoom
    let peer: RoomPeer
    let mood: FaceMood
    let size: CGFloat
    let showsName: Bool
    @Environment(\.xdiveLook) private var look

    var body: some View {
        let isMe = peer.id == room.me
        Button { room.opened = room.opened == peer.id ? nil : peer.id } label: {
            VStack(spacing: 4) {
                PeerFace(room: room, peer: peer, mood: mood, size: size)
                if showsName {
                    // A long name shows its first word, as people call each other.
                    ViewThatFits(in: .horizontal) {
                        Text(isMe ? "You" : peer.displayName)
                        Text(peer.displayName.split(separator: " ").first.map(String.init) ?? peer.displayName).truncationMode(.tail)
                    }
                    .font(look.font(.caption)).foregroundStyle(look.inkColor).lineLimit(1).frame(maxWidth: size + 20)
                    .transition(.opacity)
                }
            }
            .frame(minWidth: max(44, size + 4), minHeight: 44)
        }
        .buttonStyle(RoomPress())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isMe ? "You" : peer.displayName)
        .accessibilityValue(room.isOpen(peer) ? "Microphone on" : "")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("room-face")
    }
}

/// The mouth follows the voice while this person speaks.
struct PeerFace: View {
    @ObservedObject var room: LiveRoom
    let peer: RoomPeer
    let mood: FaceMood
    let size: CGFloat
    @ObservedObject private var voices: RoomVoices
    init(room: LiveRoom, peer: RoomPeer, mood: FaceMood = .calm, size: CGFloat) {
        self.room = room
        self.peer = peer
        self.mood = mood
        self.size = size
        voices = room.page.voices
    }

    /// How loud they are at a moment. nil while nobody hears them.
    private var voice: (@MainActor (TimeInterval) -> Double)? {
        let voices = voices, id = peer.id
        guard voices.speaking.contains(id) else { return nil }
        return { voices.level(of: id, at: $0) }
    }

    var body: some View {
        RoomFace(id: peer.id, mood: mood, voice: voice, gaze: room.gaze)
            .frame(width: size, height: size)
    }
}

/// What is behind a face: who they are, what they may do here, the one thing to do with them, and what helps when somebody
/// shouldn't be here.
struct PersonCard: View {
    @ObservedObject var room: LiveRoom
    let peer: RoomPeer
    let leave: (() -> Void)?
    @Environment(\.xdiveLook) private var look
    @ViewState private var words = ""
    @FocusState private var isWriting: Bool

    private var isMe: Bool { peer.id == room.me }
    /// A person hears a voice. Everything else in the room reads.
    private var reads: Bool { !isMe && peer.kind != .human }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                PeerFace(room: room, peer: peer, mood: .glad, size: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(isMe ? "You" : peer.displayName).font(look.font(.title)).foregroundStyle(look.inkColor).lineLimit(2)
                    Text(what.map { "\($0), \(may.lowercased())" } ?? may).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor)
                }
                Spacer(minLength: 0)
            }
            if reads, room.mayAct { field }
            if !isMe, room.isHost { HoldButton(title: "Hold to take out", said: "Take \(peer.displayName) out") { room.takeOut(peer) } }
            if !isMe, peer.kind == .human, room.report != nil { RoomButton("Report", isFirst: false) { room.tell(on: peer) } }
            if isMe, room.isHost { RoomButton("End for everyone", isFirst: false) { Task { await room.transport.revokeAndLeave() } } }
            if isMe, let leave { RoomButton("Leave", isFirst: false, act: leave) }
        }
        .padding(16)
        .frame(maxWidth: 360)
        .modifier(RoomGlass(corner: look.radiusOuter))
        .accessibilityElement(children: .contain)
        .accessibilityAction(.escape) { room.opened = nil }
    }

    /// What they are, by their own name when it is one the app doesn't know.
    private var what: String? {
        switch peer.kind {
        case .human: nil
        case .ai: peer.modelLabel ?? peer.harnessLabel ?? "AI"
        case .device: peer.deviceLabel ?? "Device"
        case let .custom(name): name
        }
    }

    private var may: String {
        switch peer.permission {
        case .host: "Host"
        case .control: "Can control"
        case .draw: "Can draw"
        case .view: "Watching"
        }
    }

    private var field: some View {
        HStack(spacing: 8) {
            TextField("Tell \(peer.displayName)", text: $words, axis: .vertical)
                .font(look.font(.body)).foregroundStyle(look.inkColor).lineLimit(1...4).focused($isWriting)
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(look.inkColor.opacity(0.08), in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                .submitLabel(.send).onSubmit(send)
            if !words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button(action: send) {
                    Image(systemName: "arrow.up").font(look.font(.symbol(17))).foregroundStyle(look.inkOnAccentColor).frame(width: 48, height: 48)
                        .background(look.brandAccentColor, in: RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous))
                }
                .buttonStyle(RoomPress()).accessibilityLabel("Send").transition(.scale.combined(with: .opacity))
            }
        }
        .animation(.room(false, 0.3), value: words.isEmpty)
    }

    private func send() {
        let said = words
        guard !said.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        words = ""
        room.opened = nil
        room.say(said, to: peer)
    }
}

/// An AI wants something: its face, what it wants, and two answers. What cannot be undone has to be held.
struct RoomAsk: View {
    let room: LiveRoom
    let ask: ConfirmActionItem
    @Environment(\.xdiveLook) private var look

    var body: some View {
        VStack(spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                PeerFace(room: room, peer: room.people.first { $0.id == ask.actorID } ?? RoomPeer(id: ask.actorID, displayName: ask.actorLabel), mood: .asking, size: 56)
                VStack(alignment: .leading, spacing: 4) {
                    Text(ask.actorLabel).font(look.font(.headline)).foregroundStyle(look.inkColor)
                    // As high as its words, and never higher than half a phone.
                    ScrollView { Text(ask.summary).font(look.font(.body)).foregroundStyle(look.inkColor).frame(maxWidth: .infinity, alignment: .leading) }
                        .scrollBounceBehavior(.basedOnSize).frame(maxHeight: 260).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: 8) {
                RoomButton("Not now", isFirst: false) { room.answer(ask, false) }
                if ask.isDestructive { HoldButton(title: "Hold to allow", said: "Allow") { room.answer(ask, true) } } else { RoomButton("Allow") { room.answer(ask, true) } }
            }
        }
        .padding(16)
        .frame(maxWidth: 420)
        .modifier(RoomGlass(corner: look.radiusOuter))
        .accessibilityElement(children: .contain)
    }
}

/// Fills while it is held, and acts when it is full. Let go early, and nothing happened.
struct HoldButton: View {
    let title: String
    /// What it does, for somebody who doesn't hold it but presses it by its name.
    let said: String
    let act: () -> Void
    @Environment(\.xdiveLook) private var look
    @ViewState private var full = 0.0

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: look.radiusControl, style: .continuous)
        Text(title).font(look.font(.headline)).foregroundStyle(look.inkOnAccentColor).multilineTextAlignment(.center)
            .padding(.horizontal, 12).padding(.vertical, 12).frame(maxWidth: .infinity, minHeight: 52)
            .background {
                shape.fill(look.dangerColor.opacity(0.45))
                GeometryReader { place in Rectangle().fill(look.dangerColor).frame(width: place.size.width * full) }.clipShape(shape)
            }
            .scaleEffect(1 - 0.04 * full)
            .contentShape(shape)
            .onLongPressGesture(minimumDuration: 0.9, maximumDistance: 40, perform: act) { isDown in
                withAnimation(isDown ? .linear(duration: 0.9) : .spring(response: 0.3)) { full = isDown ? 1 : 0 }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(said)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, act)
    }
}
#endif
