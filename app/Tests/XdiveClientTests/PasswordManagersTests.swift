import CoreGraphics
import Foundation
import Testing
@testable import XdiveClient
import XdiveCore

/// The apps that keep a person's passwords stay out of what friends see.
@Suite struct PasswordManagersTests {
    /// An app on disk that says of itself what a real one does.
    static func app(_ name: String, fillsInPasswords: Bool, opensPages: Bool = false, kind: String = "NSApplication") throws -> URL {
        let app = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString)/\(name).app")
        func write(_ info: [String: Any], in bundle: URL) throws {
            let contents = bundle.appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0).write(to: contents.appendingPathComponent("Info.plist"))
        }
        try write(["CFBundleIdentifier": "com.example.\(name)", "NSPrincipalClass": kind, "CFBundleURLTypes": [["CFBundleURLSchemes": opensPages ? ["http", "https"] : [name]]]], in: app)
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

    /// The windows there are, whose each is, and which apps the pictures are made without.
    final class Windows: @unchecked Sendable {
        var all: [CGWindowID: pid_t] = [1: 5, 2: 8], leftOut: Set<pid_t> = [5], asked: [CGWindowID] = [], isKnown = true, isUnknown = false
        lazy var watch = ManagerWatch(windows: { [unowned self] in isKnown ? all.keys.sorted() : nil }, owner: { [unowned self] in asked.append($0); return isUnknown ? nil : all[$0] },
                                      isOne: { [5, 7].contains($0) }, isLeftOut: { [unowned self] in leftOut.contains($0) })
    }

    @Test func noPictureGoesOutBetweenAManagersFirstWindowAndTheFilterThatFollows() {
        let now = Windows()
        #expect(!now.watch.mayShowOne(), "one runs already, and the pictures are made without it")
        now.all[3] = 8
        now.all[4] = 5
        #expect(!now.watch.mayShowOne(), "it opens another window, and so does an ordinary app")
        // One is started while the screen is shared.
        now.all[6] = 7
        #expect(now.watch.mayShowOne())
        #expect(now.watch.mayShowOne(), "until the filter has followed")
        now.leftOut = [5, 7]
        #expect(!now.watch.mayShowOne())
        now.all[9] = 7
        #expect(!now.watch.mayShowOne(), "and with every window it opens later")
        #expect(now.asked == [1, 2, 3, 4, 6, 9], "nobody asks about the same window twice")
        // macOS doesn't say whose a window is.
        now.isUnknown = true
        now.all[10] = 11
        #expect(!now.watch.mayShowOne())
        now.isUnknown = false
        now.all[10] = 7
        now.leftOut = [5]
        #expect(now.watch.mayShowOne(), "it is asked about again until macOS does")
        now.isKnown = false
        #expect(now.watch.mayShowOne(), "nobody can say what is there")
    }

    @Test func macOSSaysWhichWindowsThereAreAndWhoseTheyAre() throws {
        let all = try #require(ManagerWatch.allWindows())
        for id in all.prefix(3) { #expect(ManagerWatch.owner(id).map { $0 > 0 } ?? true) }
        #expect(!ManagerWatch(isLeftOut: { _ in true }).mayShowOne())
    }
}

/// They are closed to every AI too: it gets no picture and no list of one, and its clicks and keys don't reach one.
@Suite struct ClosedToAIsTests {
    private let screen = Mapping(shotW: 1000, shotH: 800, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1))
    private let vault: pid_t = 7, notes: pid_t = 8

    /// The vault stands on the left half of the screen, the notes on the right.
    private func hands(front: pid_t) -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), hands = Executor(mode: .drive, poster: poster)
        hands.isClosed = { [vault] in $0 == vault }
        hands.whoseWindow = { [vault, notes] in $0.x < 500 ? vault : notes }
        (hands.frontmostPID, hands.whoHasTheKeys, hands.pointerLocation) = ({ front }, { front }, { (100, 100) })
        var copies = KeyOnButton()
        copies.says = ["role": "AXButton", "presses": "Copy password"]
        (hands.cursorsWindow, hands.buttonUnderKey) = ({ _ in ("", .zero, 1) }, { [vault] app, key, _ in app == vault && key == "return" ? copies : nil })
        return (hands, poster)
    }

    @Test func aRealClickThereAndKeysAreHeldBack() {
        let (hands, poster) = hands(front: vault)
        for command in [Command.click(x: 100, y: 100, button: .left, count: 1), .drag(x1: 800, y1: 100, x2: 100, y2: 100), .scroll(x: 100, y: 100, dx: 0, dy: 50),
                        .type(text: "hi"), .press(keys: ["cmd", "c"]), .press(keys: ["return"]), .hold(key: "a"), .holdMouse(button: .left)] {
            let out = hands.execute(command, mapping: screen)
            #expect(!out.ok && out.error == "password_manager" && out.observed.isEmpty, "\(command)")
        }
        hands.whoHasTheKeys = { nil }
        #expect(hands.execute(.type(text: "hi"), mapping: screen).error == "password_manager", "macOS doesn't always say who has the keyboard")
        #expect(poster.log.isEmpty && hands.held.isEmpty)
        #expect(hands.execute(.click(x: 800, y: 100, button: .left, count: 1), mapping: screen).ok, "the window beside it is open to an AI")
        (hands.frontmostPID, hands.whoHasTheKeys) = ({ [notes] in notes }, { [notes] in notes })
        #expect(hands.execute(.type(text: "hi"), mapping: screen).ok)
    }

    /// Its small panel can take the keyboard while another app stays in front, also in the middle of a text.
    @Test func keysStopWhenItsPanelTakesThem() {
        let (hands, poster) = hands(front: notes), text = String(repeating: "word ", count: 60)
        hands.whoHasTheKeys = { [vault] in vault }
        #expect(hands.execute(.type(text: "hi"), mapping: screen).error == "password_manager" && poster.log.isEmpty)
        hands.whoHasTheKeys = { [vault, notes] in poster.log.count < 2 ? notes : vault }
        let out = hands.execute(.type(text: text), mapping: screen)
        #expect(!out.ok && poster.log.count == 2, "\(poster.log.count) pieces went out")
    }

    @Test func whatIsHeldDownCanStillBeLetGo() {
        let (hands, poster) = hands(front: notes)
        (hands.pointerLocation, hands.whoHasTheKeys) = ({ (800, 100) }, { [notes] in notes })
        #expect(hands.execute(.hold(key: "shift"), mapping: screen).ok && hands.execute(.holdMouse(button: .left), mapping: screen).ok)
        (hands.frontmostPID, hands.pointerLocation) = ({ [vault] in vault }, { (100, 100) })
        #expect(hands.execute(.release(key: "shift"), mapping: screen).ok && hands.execute(.releaseMouse, mapping: screen).ok)
        #expect(hands.held.isEmpty && poster.log.count == 4)
    }

    /// Without the pointer an AI works in apps that may lie behind others, by a place, by name or with keys alone.
    @Test func workingBehindTheOthersReachesNoneEither() throws {
        let poster = RecordingPoster(), hands = Executor(mode: .background, poster: poster), window = PlacedWindow(windowID: 2, pid: vault, appName: "Vault", title: "", frame: CGRect(x: 0, y: 0, width: 500, height: 800))
        (hands.preferAX, hands.appKeys, hands.desktop) = (false, AppKeys(), { [window] })
        hands.isClosed = { [vault] in $0 == vault }
        for command in [Command.click(x: 100, y: 100, button: .left, count: 1), .inspect(x: 100, y: 100, w: 0, h: 0), .type(text: "hi"), .press(keys: ["cmd", "c"])] {
            let out = hands.execute(command, mapping: screen)
            #expect(!out.ok && out.error == "password_manager" && out.observed.isEmpty, "\(command)")
        }
        let finder = try #require(Apps.find("com.apple.finder")?.processIdentifier)  // it always runs
        (hands.desktop, hands.isClosed) = (nil, { $0 == finder })
        let its = ElementSnapshot(role: "AXButton", name: "Copy", frame: [10, 10, 20, 20], enabled: true, pid: finder)
        #expect(hands.executeElement(.pressElement(n: 1), node: .application(pid: finder), expected: its, mapping: screen).error == "password_manager")
        #expect(poster.log.isEmpty)
    }

    /// An AI may open one. It hears right away that this is all it can do there.
    @Test(arguments: [InputMode.background, .drive]) func anAIThatOpensOneHearsThatItIsClosed(mode: InputMode) {
        let hands = Executor(mode: mode, poster: RecordingPoster())
        (hands.resolveOpen, hands.performOpen, hands.runningPID) = ({ _ in .app(path: "/Applications/Vault.app") }, { _, _ in nil }, { [vault] _ in vault })
        #expect(hands.execute(.open(target: "Vault"), mapping: nil).observed["but"] == nil)
        hands.isClosed = { [vault] in $0 == vault }
        let out = hands.execute(.open(target: "Vault"), mapping: nil)
        #expect(out.ok && out.observed["but"] == "password_manager")
    }

    @Test func theListOfTheScreenSkipsIt() {
        let windows = [vault, notes, 9].enumerated().map { ScreenWindow(pid: $1, layer: 0, frame: CGRect(x: 100 * $0, y: 100, width: 300, height: 300)) }
        let read = { (front: pid_t, closed: Set<pid_t>) in
            AXSearch.programs(front: front, windows: windows, display: CGRect(x: 0, y: 0, width: 1000, height: 800), isClosed: closed.contains, me: 1, isOne: { _ in true })
        }
        #expect(read(vault, []) == [7, 8, 9] && read(vault, [vault]) == [8, 9] && read(notes, [vault]) == [8, 9])
    }

    /// The service hears where such a window lies, so that nobody is asked about what is under it.
    @Test func itSaysWhichWindowsAreClosed() {
        let windows = [notes, vault, 9, vault].enumerated().map { ScreenWindow(pid: $1, layer: 0, frame: CGRect(x: $0 == 2 ? 5000 : 100 * $0, y: 50, width: 80, height: 60)) }
        let display = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 2)
        let places = AXSearch.places(of: windows, mapping: Mapping(shotW: 1000, shotH: 800, display: display), isClosed: { $0 == vault })
        #expect(places.rects == [[0, 50, 80, 60], [100, 50, 80, 60], [300, 50, 80, 60]] && places.closed == [1, 2], "one that isn't on this display has no place")
    }

    /// An AI asks for it by name: no list, and the capture of that app doesn't begin. What the person picked for "One app" is theirs to show.
    @Test @MainActor func onlyThePersonOpensOneToAnAI() throws {
        func session(_ mode: CaptureMode, _ app: String?) -> ClientSession {
            var config = SessionConfig()
            (config.captureMode, config.targetApp, config.captureEnabled) = (mode, app, false)
            let session = ClientSession(config: config)
            session.isManager = { _ in true }
            return session
        }
        let theirs = session(.app, "com.apple.finder"), whole = session(.screen, nil)
        #expect(theirs.appThere(target: "com.apple.finder", bound: nil) != nil && !theirs.executor.isClosed(vault))
        #expect(whole.appThere(target: "com.apple.finder", bound: nil) == nil && whole.executor.isClosed(vault) && whole.simulation.isClosed(vault))
        #expect(!theirs.configCapture().isClosed(vault, isManager: { _ in true }))
        whole.applySessionConfigure(try JSONDecoder().decode(SessionConfigure.self, from: Data(#"{"target_app": "com.apple.finder", "capture_mode": "app"}"#.utf8)))
        #expect(whole.configCapture().mode == .app && whole.configCapture().isClosed(vault, isManager: { _ in true }))
        #expect(!whole.configCapture().isClosed(vault, isManager: { _ in false }))
    }

    /// What the app tells the service all the time: neither the app in front nor what has the cursor there, only that it is closed.
    @Test @MainActor func theStateSaysNothingOfIt() throws {
        var config = SessionConfig()
        config.captureEnabled = false
        let session = ClientSession(config: config)
        session.isManager = { _ in true }
        var sent = [Envelope]()
        session.connection.sentTap = { sent.append($0) }
        session.publishState(force: true)
        let state = try #require(try sent.last { $0.type == EventType.clientState }?.payload(ClientState.self))
        #expect(state.frontmost_app == nil && state.frontmost_bundle == nil && state.ax_focus == nil && state.closed_apps != nil)
    }
}
