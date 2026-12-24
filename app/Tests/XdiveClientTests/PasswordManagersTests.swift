import Foundation
import Testing
@testable import XdiveClient

/// The apps that keep a person's passwords stay out of what friends see.
@Suite struct PasswordManagersTests {
    /// An app on disk that says of itself what a real one does.
    static func app(_ name: String, fillsInPasswords: Bool, opensPages: Bool = false) throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/\(name).app")
        func write(_ info: [String: Any], in bundle: URL) throws {
            let contents = bundle.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try write(["CFBundleIdentifier": "com.example.\(name)", "CFBundleURLTypes": [["CFBundleURLSchemes": opensPages ? ["http", "https"] : [name]]]], in: app)
        let point = fillsInPasswords ? "com.apple.authentication-services-credential-provider-ui" : "com.apple.share-services"
        try write(["CFBundleIdentifier": "com.example.\(name).part", "NSExtension": ["NSExtensionPointIdentifier": point]], in: app.appendingPathComponent("Contents/PlugIns/Part.appex"))
        return app
    }

    @Test func anAppThatFillsInPasswordsIsOneAndABrowserIsNot() throws {
        #expect(PasswordManagers.isOne(id: "com.example.vault", at: try Self.app("vault", fillsInPasswords: true)))
        #expect(!PasswordManagers.isOne(id: "com.example.notes", at: try Self.app("notes", fillsInPasswords: false)))
        #expect(!PasswordManagers.isOne(id: "com.example.browser", at: try Self.app("browser", fillsInPasswords: true, opensPages: true)))
        #expect(!PasswordManagers.isOne(id: nil, at: nil))
    }

    @Test func thoseThatDoNotSaySoAreKnownByName() {
        #expect(PasswordManagers.isOne(id: "com.apple.keychainaccess", at: nil) && PasswordManagers.isOne(id: "com.bitwarden.desktop", at: nil))
    }

    @Test func onlyThePersonBringsOneBackIntoThePicture() throws {
        let vault = try Self.app("safe", fillsInPasswords: true), notes = try Self.app("paper", fillsInPasswords: false)
        let running: (pid_t) -> (id: String?, at: URL?) = { [1: ("com.example.safe", vault), 2: ("com.example.paper", notes), 3: ("com.example.safe", vault)][$0] ?? (nil, nil) }
        #expect(PasswordManagers.among([1, 2, 3, 4], app: running) == [1, 3])
        #expect(PasswordManagers.among([1, 2, 3, 4], but: ["com.example.safe"], app: running).isEmpty)
    }

    @Test func theListOfAppsSaysWhichOnesTheyAre() {
        let apps = ScreenKeepOutSnapshot(apps: [.init(processID: 1, bundleID: "com.example.safe", name: "Safe"), .init(processID: 2, bundleID: "com.example.paper", name: "Paper")], windows: [])
        let rows = ScreenKeepOut.rows(apps, ownProcessID: 9, remembered: ["com.example.old": "Old safe"]) { $0 != "com.example.paper" }
        #expect(rows.map(\.name) == ["Old safe", "Paper", "Safe"] && rows.map(\.isPasswordManager) == [true, false, true])
    }

    @Test func whichOnesThePersonShowsIsRemembered() throws {
        let suite = try #require(UserDefaults(suiteName: "ai.xdive.test.managers.\(UUID().uuidString)"))
        #expect(ScreenKeepOutStore.loadShownManagers(suite).isEmpty)
        ScreenKeepOutStore.saveShownManagers(["com.example.safe"], suite)
        #expect(ScreenKeepOutStore.loadShownManagers(suite) == ["com.example.safe"])
    }
}
