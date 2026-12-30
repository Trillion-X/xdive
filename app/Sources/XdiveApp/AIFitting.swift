import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// The signs and colours a group can have. Family `symbol-colour`, the same rows as every other picker reads.
struct SignsAndColours: LookRows {
    static var key: String { "symbol-colour" }

    struct Choice: Codable, Sendable, Equatable {
        var name: String
        var value: String
    }

    var colours: [Choice]
    var symbols: [Choice]
}

/// Dressing up one AI, several, or a group, in the place of the strip.
struct AIFitting: View {
    let list: AIList
    let fitting: AIList.Fitting
    let ais: [(key: String, actor: ActorSeen)]
    let faces: [String: String]

    var body: some View {
        switch fitting {
        case .character(let keys): characters(ais.filter { keys.contains($0.key) }.map(\.actor))
        case .look(let id): if let group = list.arrangement.row(id) { GroupDresser(list: list, group: group, count: count(in: id), faces: groupFaces(id)) }
        }
    }

    @ViewBuilder
    private func characters(_ actors: [ActorSeen]) -> some View {
        if let first = actors.first {
            VStack(alignment: .leading, spacing: Theme.Space.s12) {
                heading(actors)
                GeometryReader { space in
                    AvatarCharacterPicker(actor: first, others: Array(actors.dropFirst()), width: space.size.width) { list.fitting = nil }
                }
                .frame(minHeight: 200, idealHeight: AvatarCharacterPicker.listHeight + 76, maxHeight: AvatarCharacterPicker.listHeight + 76)
            }
        }
    }

    private func heading(_ actors: [ActorSeen]) -> some View {
        HStack(spacing: Theme.Space.s8) {
            HStack(spacing: -12) {
                ForEach(actors.prefix(6)) { actor in
                    ActorIdentityStack(actorId: faces[actor.id] ?? PopoverView.avatarIdentityKey(for: actor), size: 44, showsLogos: false)
                }
            }
            Text(ListFormatter.localizedString(byJoining: actors.prefix(3).map { ActiveActors.shortName(for: $0.name) } + (actors.count > 3 ? ["\(actors.count - 3) more"] : [])))
                .font(Theme.Typography.title)
                .foregroundStyle(P.ink)
                .lineLimit(1)
            Spacer(minLength: 0)
            CloseFitting(list: list)
        }
    }

    private func members(of id: String) -> [ActorSeen] {
        let keys = Set(list.arrangement.inside(id).map(\.key))
        return ais.filter { keys.contains($0.key) }.map(\.actor)
    }

    private func count(in id: String) -> Int { members(of: id).count }

    private func groupFaces(_ id: String) -> [String] {
        members(of: id).prefix(3).map { faces[$0.id] ?? PopoverView.avatarIdentityKey(for: $0) }
    }
}

private struct CloseFitting: View {
    let list: AIList

    var body: some View {
        ScreenLookTactileButton(title: "Done", variant: .subtle) {
            withAnimation(Theme.Motion.snappy) { list.fitting = nil }
        }
    }
}

/// A group's colour and sign. The group itself stands on top and wears whatever is pressed.
private struct GroupDresser: View {
    @ObservedObject var list: AIList
    let group: ListRow
    let count: Int
    let faces: [String]
    @ViewState private var typed = ""
    @ViewState private var saysText = ""
    @Environment(\.macLook) private var look

    private let columns = [GridItem(.adaptive(minimum: ScreenLookControlMetrics.height), spacing: Theme.Space.s6)]
    private var tint: Color? { group.colour.map { Theme.color(hex: $0) } }

    var body: some View {
        let rows = look.rows(SignsAndColours.self)
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            HStack(spacing: Theme.Space.s8) {
                tile
                Spacer(minLength: 0)
                CloseFitting(list: list)
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.s6) {
                ForEach(rows.colours, id: \.value) { one in
                    let isWorn = group.colour?.caseInsensitiveCompare(one.value) == .orderedSame
                    ScreenLookTactileButton(symbol: "circle.fill", variant: .subtle, isActive: isWorn, tint: Theme.color(hex: one.value), accessibilityLabelText: one.name) {
                        list.colour(group.id, one.value)
                    }
                }
            }
            LazyVGrid(columns: columns, alignment: .leading, spacing: Theme.Space.s6) {
                ForEach(rows.symbols, id: \.value) { one in
                    ScreenLookTactileButton(symbol: one.value, variant: .subtle, isActive: group.icon == one.value, tint: tint, accessibilityLabelText: one.name) {
                        list.icon(group.id, group.icon == one.value ? nil : one.value)
                    }
                }
            }
            anySign
            whatBelongs
        }
        .onAppear { saysText = group.says ?? "" }
    }

    private var whatBelongs: some View {
        ScreenLookTextField(placeholder: "What belongs in this folder", text: $saysText)
            .onSubmit { list.describe(group.id, saysText) }
            .onDisappear { list.describe(group.id, saysText) }
            .accessibilityLabel("What belongs in this folder")
    }

    private var tile: some View {
        let rows = look.rows(GroupTileLook.self)
        let name = list.name(of: group)
        let width = TextWidth.of(name, size: CGFloat(rows.name.size), weight: .semibold)
        let words = rows.width(name: Double(width), count: 14, faces: count, hasIcon: group.icon != nil, isOpen: false).words
        return GroupTile(count: count, icon: group.icon, tint: tint, words: CGFloat(words)) { index in
            ActorIdentityStack(actorId: faces.indices.contains(index) ? faces[index] : "", size: 26, showsLogos: false)
        } name: { Text(name) }
            .fixedSize()
    }

    /// Whatever the person types: a letter, or a sign from the Mac's own panel.
    private var anySign: some View {
        ScreenLookTextField(placeholder: "Or type an emoji", text: $typed)
            .frame(width: 150)
            .onChange(of: typed) { _, now in
                guard let last = now.last, !last.isWhitespace else { return }
                list.icon(group.id, String(last))
            }
    }
}
