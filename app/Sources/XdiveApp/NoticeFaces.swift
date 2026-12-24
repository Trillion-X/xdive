// Who a notice is from, drawn as everywhere else in the app: the face their id always gives (or the avatar style the
// person chose), and the logo of the AI they run on.

import ScreenLookMacChrome
import SwiftUI
import XdiveClient

extension NoticeFaces {
    @MainActor static let xdive = NoticeFaces(
        own: { face in
            guard AvatarStyleStore.shared.style != .illustratedCharacter else { return nil } // the shared list draws these itself
            let id = face.id ?? face.name
            return { size in AnyView(LivingActorAvatar(actorId: id, size: size, showCornerBadge: false)) }
        },
        logo: { face in
            guard let brand = ProviderBrand.infer(actorId: face.id ?? face.name, actorName: face.name, explicitProvider: face.provider),
                  let picture = ProviderLogoAssets.image(for: brand, isDark: false) else { return nil }
            return LogoMark(image: Image(nsImage: picture), oneColour: false)
        }
    )
}
