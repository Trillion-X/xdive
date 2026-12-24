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

    /// On a shared screen a manager's window is black, wherever it stands, and for a moment where it just was.
    @Test func aManagersWindowIsCoveredOnASharedScreen() {
        final class Now: @unchecked Sendable { var windows: [SecureFieldMask.Window] = [], time = 0.0 }
        let now = Now()
        let safe = CGRect(x: 10, y: 20, width: 300, height: 200), moved = safe.offsetBy(dx: 500, dy: 0)
        now.windows = [.init(id: 1, pid: 7, rect: safe, layer: 3), .init(id: 2, pid: 8, rect: CGRect(x: 0, y: 0, width: 900, height: 900))]
        let managers = ManagerWindows(windows: { now.windows }, isOne: { Set($0).intersection([7]) }, now: { now.time })
        #expect(managers.toCover() == [safe])
        (now.time, now.windows[0].rect) = (0.5, moved)
        #expect(managers.toCover() == [safe, moved])
        (now.time, now.windows) = (1.2, [])
        #expect(managers.toCover() == [moved])
        now.time = 3
        #expect(managers.toCover().isEmpty)
    }

    /// Behind another window it is hidden already, and that window stays whole. xDive's own aren't in the picture, so they hide nothing.
    @Test func onlyWhatIsSeenOfAManagersWindowIsCovered() {
        let safe = CGRect(x: 0, y: 0, width: 400, height: 400), front = CGRect(x: 200, y: 0, width: 400, height: 400)
        func covered(by pid: pid_t) -> [CGRect] {
            ManagerWindows(windows: { [.init(id: 1, pid: pid, rect: front), .init(id: 2, pid: 7, rect: safe)] }, isOne: { _ in [7] }).toCover(without: { $0.pid == 9 })
        }
        let inside = CGPoint(x: 300, y: 200), left = CGPoint(x: 100, y: 200)
        #expect(covered(by: 8).contains { $0.contains(left) } && !covered(by: 8).contains { $0.contains(inside) })
        #expect(covered(by: 9) == [safe])
    }

    /// What leaves this Mac goes through the check; what the person sees of their own AIs doesn't need it.
    @Test func whatFriendsGetIsChecked() {
        #expect(ScreenCaptureKitSurfaceBackend.forFriends.isForFriends && !ScreenCaptureKitSurfaceBackend.shared.isForFriends)
    }
}
