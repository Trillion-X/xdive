import ScreenLookMacChrome
import SwiftUI

/// Content that is as tall as it is, up to `most`. A taller one scrolls, and fades where it goes on.
struct SnugScroll<Content: View>: View {
    var most: CGFloat = .infinity
    /// Room round the content for rings and lifted things, which a scroll view would cut off.
    var bleed: CGFloat = 0
    /// What has to be in sight.
    var shows: String?
    @ViewBuilder let content: Content

    @State private var tall: CGFloat = 60
    @State private var room: CGFloat = 0

    private struct Sight: Equatable {
        let shows: String?
        let room: CGFloat
        let tall: CGFloat
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView(.vertical) {
                content
                    .padding(bleed)
                    .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { tall = $0 })
            }
            .scrollIndicators(.never)
            .scrollBounceBehavior(.basedOnSize)
            .modifier(ChatStreamScrollFadeModifier())
            // The room shrinks a moment after a word opens, so the word is brought back into sight then too.
            .task(id: Sight(shows: shows, room: room, tall: tall)) {
                guard let shows, tall > room else { return }
                await Task.yield()
                scroll.scrollTo(shows, anchor: .center)
            }
        }
        .frame(maxHeight: min(tall, most + 2 * bleed))
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: { room = $0 })
        .padding(-bleed)
    }
}
