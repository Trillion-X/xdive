import SwiftUI
#if os(iOS)
import WebKit
#endif

/// Full-bleed live WebRTC stage viewport wrapping `WKWebView` on iOS.
/// Loads the joined `RoomFragmentLink` URL (`https://join.goxdive.com/r/<id>#t=<tok>&k=<key>`)
/// with inline autoplay enabled so the live Mac screen stream renders directly inside the room.
public struct RoomWebStageView: View {
    public var url: URL

    public init(url: URL) {
        self.url = url
    }

    public var body: some View {
        #if os(iOS)
        RoomWebStageRepresentable(url: url)
        #else
        Color.clear
        #endif
    }
}

#if os(iOS)
private final class RoomStageWKWebView: WKWebView {
    var lastLoadedURLString: String?
}

private struct RoomWebStageRepresentable: UIViewRepresentable {
    var url: URL

    func makeUIView(context: Context) -> RoomStageWKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = []
        configuration.defaultWebpagePreferences.allowsContentJavaScript = true

        let webView = RoomStageWKWebView(frame: .zero, configuration: configuration)
        webView.isOpaque = false
        webView.backgroundColor = .clear
        webView.scrollView.backgroundColor = .clear
        webView.scrollView.isScrollEnabled = false
        webView.scrollView.bounces = false
        webView.scrollView.contentInsetAdjustmentBehavior = .never

        loadIfNeeded(webView: webView)
        return webView
    }

    func updateUIView(_ uiView: RoomStageWKWebView, context: Context) {
        loadIfNeeded(webView: uiView)
    }

    private func loadIfNeeded(webView: RoomStageWKWebView) {
        let target = url.absoluteString
        guard webView.lastLoadedURLString != target else { return }
        webView.lastLoadedURLString = target
        webView.load(URLRequest(url: url))
    }
}
#endif
