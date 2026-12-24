import Foundation
import Testing
@testable import XdiveClient

/// The app finds the files it ships with on every Mac, not only on the one that built it.
struct ShippedFilesTests {
    @Test func bothFoldersAreFound() {
        #expect(Bundle.xdiveClient.file("screen-layer-host.html", in: "ScreenLayer") != nil)
        #expect(Bundle.xdiveApp.url(forResource: "screens-in-this-project", withExtension: "json") != nil)
    }

    /// `Bundle.module` stops the app when the folder it was built in is gone.
    @Test func nothingUsesBundleModule() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let files = try #require(FileManager.default.enumerator(at: app.appendingPathComponent("Sources"), includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" }
        #expect(!files.isEmpty)
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").filter { !$0.drop(while: \.isWhitespace).hasPrefix("//") }
            #expect(!lines.contains { $0.contains(#/\.module\b/#) }, "\(file.lastPathComponent) uses Bundle.module; use Bundle.xdiveClient or Bundle.xdiveApp")
        }
    }
}
