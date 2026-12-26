// Who a notice is from, drawn as everywhere else in the app: their one face, and the logo of the AI they run on.

import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient

extension NoticeFaces {
    @MainActor static let xdive = NoticeFaces(
        own: { face in
            { size in
                let id = face.id ?? face.name
                let status: ActorAvatarStatus = face.tone == "hold" ? .needsYou : .idle
                let stack = ActorIdentityStack(actorId: id, size: size, status: status, provider: face.provider)
                let scale = size / stack.totalWidth
                return AnyView(stack.scaleEffect(scale).frame(width: size, height: size))
            }
        },
        logo: { _ in nil }
    )
}

/// What a big question of xDive is about, as it stands in the light.
@MainActor enum BigQuestionThing {
    static func face(_ id: String) -> some View { LivingActorAvatar(actorId: id, size: 92) }
    static func symbol(_ name: String) -> some View { Image(systemName: name).font(.system(size: 52, weight: .light)).foregroundStyle(Theme.Palette.ink2).frame(width: 92, height: 92) }
    static func icon(_ picture: NSImage) -> some View { Image(nsImage: picture).resizable().frame(width: 92, height: 92) }
}
