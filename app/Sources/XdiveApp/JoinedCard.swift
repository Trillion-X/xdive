import SwiftUI
import XdiveClient
import XdiveCore

/// Those that joined while the card is up, in the order they came.
struct Arrivals: Equatable {
    private(set) var actors: [ActorSeen] = []
    private var isNew = false

    mutating func add(_ actor: ActorSeen, isNew: Bool) {
        self.isNew = isNew
        // One that connects anew while the card is up is still one.
        let key = actor.canonicalKey ?? actor.id
        if let at = actors.firstIndex(where: { ($0.canonicalKey ?? $0.id) == key }) { actors[at] = actor } else { actors.append(actor) }
    }

    private var names: [String] { actors.map { ActiveActors.shortName(for: $0.name) } }

    var title: String {
        switch names.count {
        case 0: ""
        case 1: isNew ? "\(names[0]) joined" : "\(names[0]) is back"
        default: "\(names.count) AIs joined"
        }
    }

    /// One: its chat, or the app it runs in. More: who they are.
    var line: String { lines.first ?? "" }

    /// The same, shorter each time. A card shows the first that fits, so how many there are is never cut off.
    var lines: [String] {
        guard actors.count == 1 else {
            guard names.count > 1 else { return [] }
            let some = stride(from: min(names.count - 1, 2), to: 0, by: -1).map { "\(names[..<$0].joined(separator: ", ")) and \(names.count - $0) more" }
            return names.count > 3 ? some : [ListFormatter.localizedString(byJoining: names)] + some
        }
        if let chat = ActiveActors.cleanedSessionTitle(for: actors[0]) { return [chat] }
        let app = ActiveActors.harnessAndModel(for: actors[0]).harness ?? actors[0].provider
        return app.flatMap(ProviderBrand.resolve).map { ["In \($0.displayName)"] } ?? []
    }
}

/// Who joined: their face, name, chat and app. Twenty at once are one card.
struct JoinedCard: View {
    let arrivals: Arrivals
    /// To the one that joined, or with nobody: to see them all.
    let onWriteTo: (ActorSeen?) -> Void
    let onQuiet: () -> Void
    let onDismiss: () -> Void

    private static let face: CGFloat = 30
    private static let mostFaces = 3
    private var only: ActorSeen? { arrivals.actors.count == 1 ? arrivals.actors[0] : nil }

    var body: some View {
        HStack(spacing: 10) {
            faces
            VStack(alignment: .leading, spacing: 1) {
                Text(arrivals.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(P.ink)
                    .contentTransition(.numericText())
                if !arrivals.lines.isEmpty {
                    ViewThatFits(in: .horizontal) { ForEach(arrivals.lines, id: \.self) { Text($0) } }
                        .font(.system(size: 11.5))
                        .foregroundStyle(P.ink2)
                        .truncationMode(only == nil ? .middle : .tail)
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            ScreenLookTactileButton(title: only == nil ? "See all" : "Say hi", variant: .secondary) { onWriteTo(only) }
            ScreenLookTactileButton(symbol: "xmark", variant: .subtle, accessibilityLabelText: "Dismiss", action: onDismiss)
        }
        .modifier(ToastGlass())
        .contentShape(Rectangle())
        .onTapGesture { onWriteTo(only) }
        .contextMenu { Button("Don’t show who joins", action: onQuiet) }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var faces: some View {
        if let only {
            let (harness, model) = ActiveActors.harnessAndModel(for: only)
            ActorIdentityStack(actorId: only.id, size: Self.face, provider: only.provider, harness: harness, model: model)
        } else {
            HStack(spacing: -10) {
                ForEach(arrivals.actors.prefix(Self.mostFaces)) { actor in
                    LivingActorAvatar(actorId: actor.id, size: Self.face, showCornerBadge: false)
                        .transition(.scale(scale: Theme.Motion.reduce ? 1 : 0.5).combined(with: .opacity))
                }
            }
            .accessibilityHidden(true)
        }
    }
}
