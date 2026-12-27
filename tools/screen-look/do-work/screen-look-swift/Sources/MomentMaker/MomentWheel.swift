import ScreenLookMacChrome
import SwiftUI

/// Eight favourites round the pointer. The one the pointer moves towards comes forward and says its name. The middle is
/// left free: letting go there does nothing. The app shows this in a panel of its own, its middle where `middle(for:on:)` says.
public struct MomentWheel: View {
    @ObservedObject private var model: MomentWheelModel
    private let host: MomentMakerHost

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(model: MomentWheelModel, host: MomentMakerHost) {
        self.model = model
        self.host = host
    }

    /// How big the panel has to be, with room for the shadow and the one that comes forward.
    public static func size(_ look: MacLook = .current) -> CGSize {
        let rows = look.rows(MomentMakerLook.self).wheel
        let side = 2 * (rows.reach + rows.tile * rows.grows / 2 + rows.shadow.radius + rows.shadow.y)
        return CGSize(width: side, height: side)
    }

    /// Where to put the wheel's middle for a pointer on this screen: on the pointer, and further in near an edge.
    public static func middle(for pointer: CGPoint, on screen: CGRect, look: MacLook = .current) -> CGPoint {
        let rows = look.rows(MomentMakerLook.self).wheel
        return MomentWheelMath.middle(for: pointer, on: screen, half: rows.reach + rows.tile * rows.grows / 2)
    }

    public var body: some View {
        let rows = look.rows(MomentMakerLook.self).wheel
        let size = Self.size(look)
        ZStack {
            ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                let isPointed = model.pointed == index
                Circle()
                    .fill(look.colour(rows.nameGround, scheme: scheme))
                    .overlay { host.view(MomentPicture(kind: "moment", value: item.value, size: .small)).clipShape(Circle()) }
                    .overlay {
                        Circle().strokeBorder(look.colour(isPointed ? rows.pointedRim : rows.rim, scheme: scheme), lineWidth: CGFloat(rows.rimWidth))
                    }
                    .overlay(alignment: .bottomTrailing) { if isPointed, model.friend == nil, host.friends != nil { sendMark } }
                    .frame(width: CGFloat(rows.tile), height: CGFloat(rows.tile))
                    .shadow(color: look.colour(rows.shadowColour, scheme: scheme), radius: CGFloat(rows.shadow.radius), y: CGFloat(rows.shadow.y))
                    .scaleEffect(isPointed ? CGFloat(rows.grows) : 1)
                    .offset(MomentWheelMath.place(index, count: model.items.count, reach: rows.reach))
                    .zIndex(isPointed ? 1 : 0)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(item.name)
                    .accessibilityAddTraits(isPointed ? .isSelected : [])
            }
            if let name = model.item?.name ?? model.friend?.name {
                Text(name)
                    .font(.system(size: CGFloat(rows.name.size), weight: rows.name.weight.value))
                    .foregroundStyle(look.colour(rows.name.colour, scheme: scheme))
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(look.colour(rows.nameGround, scheme: scheme), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(maxWidth: CGFloat(rows.nameWide))
                    .accessibilityHidden(true)
            }
        }
        .frame(width: size.width, height: size.height)
        .animation(look.partAnimation(rows.motion, reduceMotion: reduceMotion), value: model.pointed)
    }

    /// S sends the one the pointer is on, like S on a tile.
    private var sendMark: some View {
        let rows = look.rows(MomentMakerLook.self).wheel
        return HStack(spacing: 4) {
            Image(systemName: "paperplane.fill")
            Text("S")
        }
        .font(.system(size: 10, weight: .semibold))
        .foregroundStyle(look.colour(rows.name.colour, scheme: scheme))
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(look.colour(rows.nameGround, scheme: scheme), in: Capsule())
        .accessibilityHidden(true)
    }
}
