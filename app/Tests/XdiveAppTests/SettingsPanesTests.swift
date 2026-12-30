import AppKit
import SwiftUI
import Testing
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// Settings keeps each pane it has opened, so going back is instant. These tests hold what a kept pane must never
/// bring: a rebuild, an old value, an old colour, or work where nobody can see it. No window here is ever shown.
extension OpenedScreensTests {
    @Test func goingBackToAPaneShowsTheSameViewAtOnce() async throws {
        let navigation = SettingsNavigationState()
        let window = hidden(SettingsView(state: try sampleState(), navigation: navigation), size: CGSize(width: 820, height: 600))
        var first: [SettingsView.Pane: [NSView]] = [:]
        for pane in SettingsView.Pane.allCases {
            navigation.open(pane)
            try await settle(window, 6)
            first[pane] = openPages(in: window)
        }
        #expect(Set(first.values.joined().map(ObjectIdentifier.init)).count == SettingsView.Pane.allCases.count)

        // Nothing waits between the click and the look: the pane is there, the one before it is gone, and none was built.
        for pane in SettingsView.Pane.allCases {
            navigation.open(pane)
            if #available(macOS 26, *) { window.contentView?.layoutSubtreeIfNeeded() } else { try await settle(window, 1) }  // macOS 15 takes a click in one turn later
            #expect(openPages(in: window) == first[pane], "\(pane)")
            try await settle(window, 1)
        }
    }

    /// On a busy Mac a pane can take half a second to build. Meanwhile the click must not look dead.
    @Test func aClickIsAnsweredBeforeItsPaneIsBuilt() async throws {
        let navigation = SettingsNavigationState(selectedPane: .general)
        let model = Watched()
        let window = hidden(TwoPanes(navigation: navigation, model: model), size: CGSize(width: 60, height: 60))
        func click(_ pane: SettingsView.Pane) {
            navigation.open(pane)
            window.contentView?.layoutSubtreeIfNeeded()
        }
        window.contentView?.layoutSubtreeIfNeeded()
        #expect(Set(model.draws.keys) == [.general], "the first pane comes with the window")
        click(.about)
        #expect(model.draws[.about] == nil)
        try await settle(window)
        #expect(model.draws[.about] != nil)

        // Back again before the pane was built: nobody waits for it anymore.
        let about = openPages(in: window)
        click(.voice)
        click(.about)
        try await settle(window)
        #expect(model.draws[.voice] == nil && openPages(in: window) == about)
    }

    /// Building the toolbar again would cost about as much as putting a kept pane back.
    @Test func aClickKeepsTheToolbar() async throws {
        let navigation = SettingsNavigationState()
        let window = hidden(SettingsView(state: try sampleState(), navigation: navigation), size: CGSize(width: 820, height: 600))
        try await settle(window)
        let items = try #require(window.toolbar?.items)
        #expect(!items.isEmpty)
        navigation.open(.about)
        try await settle(window)
        #expect(window.toolbar?.items == items)
    }

    @Test func thingsRestWhileNobodyCanSeeThemAndCatchUp() async throws {
        let navigation = SettingsNavigationState(selectedPane: .general)
        let model = Watched()
        let window = SightWindow(contentRect: CGRect(x: 0, y: 0, width: 60, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: TwoPanes(navigation: navigation, model: model))
        try await settle(window)

        /// Three changes, and what each pane did meanwhile.
        func change() async throws -> (draws: [SettingsView.Pane: Int], frames: [SettingsView.Pane: Int], beats: [SettingsView.Pane: Int]) {
            let (draws, frames, beats) = (model.draws, model.frames, model.beats)
            for _ in 0..<3 {
                model.value += 1
                try await settle(window, 2)
            }
            return (model.draws.merging(draws) { $0 - $1 }, model.frames.merging(frames) { $0 - $1 }, model.beats.merging(beats) { $0 - $1 })
        }

        var did = try await change()
        #expect(did.draws[.general] == 3 && did.frames[.general]! > 0)

        navigation.open(.about)
        try await settle(window)
        did = try await change()
        #expect(did.draws == [.general: 0, .about: 3])
        #expect(did.frames[.general] == 0 && did.frames[.about]! > 0)
        #expect(did.beats[.general] == 0 && did.beats[.about]! > 0)
        navigation.open(.general)
        try await settle(window)
        #expect(model.drawn[.general] == model.value)

        // The window closes, as far as macOS tells it.
        window.canBeSeen = false
        try await settle(window)
        did = try await change()
        #expect(did.draws == [.general: 0, .about: 0] && did.frames == [.general: 0, .about: 0])
        #expect(did.beats == [.general: 0, .about: 0])

        // General leaves the closed window, and comes back when it is open again.
        navigation.open(.about)
        try await settle(window)
        window.canBeSeen = true
        try await settle(window)
        #expect(model.drawn[.about] == model.value)
        navigation.open(.general)
        try await settle(window)
        did = try await change()
        #expect(did.draws[.general] == 3 && did.frames[.general]! > 0)
        #expect(did.beats[.general]! > 0 && did.beats[.about] == 0)
        #expect(model.drawn[.general] == model.value)
    }

    /// While a change waits for the window's next turn, SwiftUI draws it on whatever thread changes something next. It only warns
    /// about that, so a part that rests has to take it, too.
    @Test func aChangeOnAnotherThreadIsDrawnAndEndsNothing() async throws {
        let plain = ChangesAnywhere(), watched = ChangesAnywhere()
        let window = hidden(DrawsBoth(plain: plain, watched: watched), size: CGSize(width: 60, height: 60))
        try await settle(window)
        for value in 1...5 {
            watched.value = value
            let changed = DispatchSemaphore(value: 0)
            Thread.detachNewThread {
                plain.value = value
                watched.value = -value
                changed.signal()
            }
            _ = changed.wait(timeout: .now() + 0.1)
            try await settle(window)
            #expect(plain.drawn == value && watched.drawn == -value)
        }
        #expect(plain.wasDrawnElsewhere, "or this test shows nothing")
    }

    @Test func aKeptPaneComesBackInTheNewLook() async throws {
        let navigation = SettingsNavigationState(selectedPane: .general)
        let model = Watched()
        let window = hidden(TwoPanes(navigation: navigation, model: model), size: CGSize(width: 60, height: 60))
        Watched.look = .red
        try await settle(window)
        navigation.open(.about)
        try await settle(window)
        let general = model.draws[.general]

        Watched.look = .green
        NotificationCenter.default.post(name: Theme.lookDidChangeNotification, object: nil)
        navigation.open(.general)
        try await settle(window)
        let page = try #require(openPages(in: window).first)
        #expect(try middle(of: page).greenComponent > 0.5, "the pane kept the old look's colour")
        #expect(model.draws[.general] == general, "the pane was built again")
    }

    /// A share can start, lose its way out and stop while its pane is out of sight. The pane says so once it is back.
    @Test func sharingShowsWhatHappenedWhileItWasOutOfSight() async throws {
        let state = try sampleState()
        var reach = "global"
        state.surfaceShare = LiveSurfaceShareController(transport: { payload in
            guard payload["op"] as? String == "surface_share" else { return ["ok": true] }
            return ["ok": true, "room_id": "room-1", "public_url": "https://join.example/r/room-1#t=p", "reach_scope": reach]
        })
        let happenings: [(what: () async -> Void, says: String, not: String)] = [
            ({ _ = await state.surfaceShare.startSharing() }, "Copy share link", "Start sharing"),
            ({ reach = "loopback"; _ = await state.surfaceShare.retryConnection() }, "Try again", "Copy share link"),
            ({ _ = await state.surfaceShare.stopSharing() }, "Start sharing", "Stop sharing"),
        ]
        try await withAScreenReader {
            let navigation = SettingsNavigationState(selectedPane: .sharing)
            let window = hidden(SettingsView(state: state, navigation: navigation), size: CGSize(width: 820, height: 600))
            try await settle(window, 12)
            #expect(labels(in: window.contentView).contains("Start sharing"))
            for happening in happenings {
                navigation.open(.about)
                try await settle(window)
                await happening.what()
                navigation.open(.sharing)
                try await settle(window, 1)
                let words = labels(in: window.contentView)
                #expect(words.contains(happening.says) && !words.contains(happening.not), "\(happening.says)")
            }
        }
    }

    /// What didn't work is said while a share runs, too: somebody still has access, or the link is still open. The open apps are one row.
    @Test func sharingSaysWhatDidNotWorkWhileItRuns() async throws {
        let state = try sampleState()
        state.surfaceShare = .previewSample()  // nobody answers it
        try await withAScreenReader {
            let window = hidden(SettingsView(state: state, initialPane: .sharing), size: CGSize(width: 820, height: 1200))
            try await settle(window, 12)
            #expect(state.surfaceShare.keptOutNames == ["1Password", "Your bank"])
            await state.surfaceShare.stopActorGrant("actor:maya")
            _ = await state.surfaceShare.stopSharing()
            try await settle(window)
            let words = labels(in: window.contentView)
            #expect(words.contains("Maya still has access. Try again, or stop sharing."))
            #expect(words.contains("Nothing is being sent, but the link is still open. Press Stop once more."))
            #expect(words.contains("Keep out of the picture") && !words.contains("Safari"))
            #expect(state.surfaceShare.keptOutNames == ["1Password"], "a window is kept out for one share only")
        }
    }

    /// Whoever said no has nothing to choose about what is seen.
    @Test func whatTheySeeIsOnlyThereWithAYes() async throws {
        let state = try sampleState()
        state.ensureBrain = { _, _ in }  // never the real service
        let window = hidden(SettingsView(state: state, initialPane: .privacy), size: CGSize(width: 820, height: 600))
        try await withAScreenReader {
            for yes in [true, false, true] {
                state.letAIsSee(yes)
                try await settle(window)
                let words = labels(in: window.contentView)
                #expect(words.contains("AIs can see your screen"))
                #expect(words.contains("What they see") == yes)
                #expect(words.contains("Protected apps & windows"))
                #expect(!words.contains("They also see xdive"))
                #expect(!words.contains("Local memory") && !words.contains("Clear memory"))
            }
        }
    }

    @Test func privacyNeverAsksMacOSWhileItDraws() async throws {
        let state = try sampleState()
        let asked = Asked()
        state.readPermissions = {
            asked.add(onMain: Thread.isMainThread)
            return .init(screenRecording: true, accessibility: true, microphone: .allowed)
        }
        let window = hidden(SettingsView(state: state, initialPane: .privacy), size: CGSize(width: 820, height: 600))
        for _ in 0..<100 where asked.count == 0 { try await settle(window, 1) }
        #expect(asked.count == 1)
        for _ in 0..<5 {
            state.objectWillChange.send()
            try await settle(window, 1)
        }
        #expect(asked.count == 1 && !asked.onMain)
    }

    /// Which sounds play is the person's choice. Looking at a pane doesn't change it.
    @Test func lookingAtYourScreenLeavesTheStickerSoundAlone() async throws {
        let sounds = SoundFeedbackEngine.shared, before = sounds.ruleSelection(for: .stickerPlaced)
        defer { sounds.setRuleSelection(before, for: .stickerPlaced) }
        sounds.setRuleSelection(.explicit(.always), for: .stickerPlaced)
        let window = hidden(SettingsView(state: try sampleState(), initialPane: .screen), size: CGSize(width: 820, height: 600))
        try await settle(window)
        #expect(sounds.ruleSelection(for: .stickerPlaced) == .explicit(.always))
    }

    /// A border, a rim or a shadow would be a third colour between the background and the card.
    @Test(arguments: [ColorScheme.dark, .light]) func cardsHaveNoBorder(scheme: ColorScheme) throws {
        let cards: [(name: String, view: AnyView)] = [
            ("group", AnyView(SettingsGroupCard { Color.clear.frame(height: 76) })),
            ("create your own", AnyView(CreateCustomAvatarsCard())),
        ]
        for card in cards {
            let ground: Color = scheme == .dark ? .black : .white
            let renderer = ImageRenderer(content: card.view.frame(width: 260).padding(20).background(ground).environment(\.colorScheme, scheme))
            renderer.scale = 2
            let picture = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            func colour(_ x: Int, _ y: Int) throws -> NSColor { try #require(picture.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)) }
            // From 10pt outside to 10pt inside, across the left edge and down the top one, clear of the round corners.
            let across = try (20..<60).map { try colour($0, picture.pixelsHigh / 2) }
            let down = try (20..<60).map { try colour(picture.pixelsWide / 4, $0) }
            for line in [across, down] {
                let steps = zip(line, line.dropFirst()).filter { distance($0, $1) > 0.004 }.count
                #expect(steps == 1, "\(card.name), \(scheme): \(steps) changes of colour at the edge")
            }
        }
    }

    private func distance(_ a: NSColor, _ b: NSColor) -> CGFloat {
        max(abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.blueComponent - b.blueComponent))
    }

    private func middle(of view: NSView) throws -> NSColor {
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        return try #require(picture.colorAt(x: picture.pixelsWide / 2, y: picture.pixelsHigh / 2)?.usingColorSpace(.sRGB))
    }

    private func openPages(in window: NSWindow) -> [NSView] {
        views(NSView.self, in: window.contentView).first { $0.nextResponder is SettingsPaneController }?.subviews ?? []
    }
}

/// macOS decides whether a window can be seen. This one decides for itself, and says so the same way.
private final class SightWindow: NSWindow {
    var canBeSeen = true {
        didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
    }
    override var occlusionState: NSWindow.OcclusionState { canBeSeen ? .visible : [] }
}

@MainActor private final class Watched: ObservableObject {
    nonisolated(unsafe) static var look = NSColor.red
    /// The same shape as `Theme.Palette`: one stored colour that asks for the look when it is drawn.
    static let colour = Color(nsColor: NSColor(name: nil) { _ in look })

    @Published var value = 0
    var drawn: [SettingsView.Pane: Int] = [:]
    var draws: [SettingsView.Pane: Int] = [:]
    var frames: [SettingsView.Pane: Int] = [:]
    /// How often the shared clock, for up to 30 pictures a second, asked a pane how it looks.
    var beats: [SettingsView.Pane: Int] = [:]
}

private struct TwoPanes: View {
    @ObservedObject var navigation: SettingsNavigationState
    let model: Watched

    var body: some View {
        SettingsPaneHost(pane: navigation.selectedPane) { WatchedPane(pane: $0, model: model) }
    }
}

private struct WatchedPane: View {
    let pane: SettingsView.Pane
    @ObservedWhileSeen var model: Watched

    var body: some View {
        let _ = model.drawn[pane] = model.value
        let _ = model.draws[pane, default: 0] += 1
        TimelineWhileSeen(framesPerSecond: 60) { _ in
            let _ = model.frames[pane, default: 0] += 1
            Watched.colour
        }
        .background {
            TimelineWhileSeen(framesPerSecond: 30, look: { model.beats[pane, default: 0] += 1; return $0 }) { _ in Color.clear }
        }
    }
}

/// Not tied to the main thread, like much of the app's own state.
private final class ChangesAnywhere: ObservableObject, @unchecked Sendable {
    @Published var value = 0
    private let lock = NSLock()
    private var last = 0, elsewhere = false
    var drawn: Int { lock.withLock { last } }
    var wasDrawnElsewhere: Bool { lock.withLock { elsewhere } }
    func draw() -> Int {
        lock.withLock { (last, elsewhere) = (value, elsewhere || !Thread.isMainThread) }
        return value
    }
}

private struct DrawsBoth: View {
    @ObservedObject var plain: ChangesAnywhere
    @ObservedWhileSeen var watched: ChangesAnywhere
    var body: some View { Color.red.animation(.linear(duration: 0.1), value: plain.draw() + watched.draw()) }
}

private final class Asked: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [Bool] = []
    var count: Int { lock.withLock { answers.count } }
    var onMain: Bool { lock.withLock { answers.contains(true) } }
    func add(onMain: Bool) { lock.withLock { answers.append(onMain) } }
}

extension EveryScreenPictures {
    /// Exercise the real controls against a disposable file and a stand-in for the service.
    @Test func privacyWithSavedMemory() async throws {
        guard "pane-privacy--saved".hasPrefix(Self.only) else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let store = try #require(UserDefaults(suiteName: dir.lastPathComponent))
        let old = ProcessInfo.processInfo.environment["XDIVE_SCREEN_LAYER_URL"]
        defer {
            if let old { setenv("XDIVE_SCREEN_LAYER_URL", old, 1) } else { unsetenv("XDIVE_SCREEN_LAYER_URL") }
            try? FileManager.default.removeItem(at: dir)
            store.removePersistentDomain(forName: dir.lastPathComponent)
        }
        let service = try MadeUpService { Self.service($0.line) }
        try await withAScreenReader {
            for dark in [false, true] {
                setenv("XDIVE_SCREEN_LAYER_URL", "http://127.0.0.1:9/", 1)
                let app = AppState(store: store, memory: MemoryStore(directory: dir))
                try Data(#"{"version":1,"tasks":[{"text":"Open Mail"}],"preferences":[{"text":"Use dark mode"}]}"#.utf8).write(to: app.memory.url)
                app.consent = Disclosure.Consent(accepted: Set(app.recipients))
                app.status = .unreachable("Offline")
                var starts = 0
                app.ensureBrain = { _, _ in starts += 1 }
                let pane = SettingsPrivacyPane(state: app).environment(\.colorScheme, dark ? .dark : .light)
                let window = hidden(pane, size: CGSize(width: 620, height: 920))
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                let view = try #require(window.contentView)
                for _ in 0..<60 where !labels(in: view).contains("Try again") { try await settle(window, 1) }
                try press("View memory", in: view)
                try await settle(window, 10)
                try save(view, "pane-privacy--saved--\(dark ? "dark" : "light")")
                try press("Clear memory", in: view)
                try await settle(window)
                #expect(!FileManager.default.fileExists(atPath: app.memory.url.path))
                #expect(!labels(in: view).contains("Clear memory"))
                try press("Try again", in: view)
                try await settle(window)
                #expect(starts == 1)
                let before = service.questions.count
                setenv("XDIVE_SCREEN_LAYER_URL", service.url.absoluteString + "/", 1)
                app.status = .connected
                try await settle(window, 10)
                #expect(service.questions.dropFirst(before).contains { $0.line.hasSuffix("app-notes") })
            }
        }
    }
}
