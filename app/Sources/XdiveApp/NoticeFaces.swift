// Who a notice is from, drawn as everywhere else in the app: their one face, and the logo of the AI they run on.

import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient

extension NoticeFaces {
    @MainActor static let xdive = NoticeFaces(
        own: { face in
            { size in AnyView(LivingActorAvatar(actorId: face.id ?? face.name, size: size, showCornerBadge: false)) }
        },
        logo: { face in
            if let app = face.provider, case .app(let path) = AppIcons.shared.source(of: app) {
                return AppIcons.shared.picture(ofAppAt: path, size: 16).map { LogoMark(image: Image(nsImage: $0), oneColour: false) }
            }
            guard let brand = ProviderBrand.infer(actorId: face.id ?? face.name, actorName: face.name, explicitProvider: face.provider),
                  let picture = ProviderLogoAssets.image(for: brand, isDark: false) else { return nil }
            return LogoMark(image: Image(nsImage: picture), oneColour: false)
        }
    )
}

/// What a big question of xDive is about, as it stands in the light.
@MainActor enum BigQuestionThing {
    static func face(_ id: String) -> some View { LivingActorAvatar(actorId: id, size: 92, showCornerBadge: false) }
    static func symbol(_ name: String) -> some View { Image(systemName: name).font(.system(size: 52, weight: .light)).foregroundStyle(Theme.Palette.ink2).frame(width: 92, height: 92) }
    static func icon(_ picture: NSImage) -> some View { Image(nsImage: picture).resizable().frame(width: 92, height: 92) }
}
