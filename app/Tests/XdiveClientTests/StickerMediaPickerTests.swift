import Foundation
import Testing
@testable import XdiveClient

@Suite struct StickerMediaPickerTests {

    @MainActor
    @Test func switchingTabsAndSearchingClearsStaleTilesAndShowsLoadingThenEmpty() async throws {
        var respondEmpty = false
        let model = StickerMediaPickerModel(serviceBaseURL: "http://127.0.0.1:8765") { url in
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            let kind = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                .queryItems?.first(where: { $0.name == "kind" })?.value ?? "gif"
            if respondEmpty {
                return (Data(#"{"items":[]}"#.utf8), http)
            }
            let json = """
            {"items":[{"id":"\(kind)-1","kind":"\(kind)","title":"\(kind) tile","url":"https://example.com/\(kind).gif","preview_url":"https://example.com/\(kind).gif","source":"test"}]}
            """
            return (Data(json.utf8), http)
        }

        model.selectTab(.gifs)
        #expect(model.isLoading == true)
        #expect(model.remoteResults.isEmpty)
        for _ in 0..<40 where model.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isLoading == false)
        #expect(model.remoteResults.count == 1)
        #expect(model.remoteResults[0].id == "gif-1")

        // Switch to Memes -> stale GIF tiles must clear immediately and show loading.
        respondEmpty = true
        model.selectTab(.memes)
        #expect(model.remoteResults.isEmpty)
        #expect(model.isLoading == true)
        for _ in 0..<40 where model.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(model.isLoading == false)
        #expect(model.remoteResults.isEmpty)
        #expect(model.errorMessage == nil)
    }
}
