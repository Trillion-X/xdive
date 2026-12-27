import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
import XdiveClient
import XdiveCore
@testable import XdiveApp

/// Who joined, as a card: what it says for one, for one that comes back, and for twenty at once.
@MainActor @Suite struct JoinedCardTests {
    static func actor(_ n: Int, _ name: String, _ chat: String?, app: String = "cursor") -> ActorSeen {
        var seen = ActorSeen(id: "mcp_\(n)", name: name, voice: nil, working_on: nil, speaking: false, provider: "anthropic")
        (seen.sessionTitle, seen.harnessId, seen.canonicalKey) = (chat, app, "session:\(n)")
        return seen
    }

    static let names = ["Ada", "Theo", "Mina", "Juno", "Atlas", "Ren", "Kestrel", "Beth", "Nova", "Kai", "Pax", "Iris", "Otto", "Lena", "Mira", "Sol", "Wren", "Hugo", "Isla", "Finn"]

    func came(_ count: Int, isNew: Bool = true) -> Arrivals {
        var all = Arrivals()
        for n in 0 ..< count { all.add(Self.actor(n, Self.names[n], n == 0 ? "Plan the launch week" : "Fix the login page"), isNew: isNew) }
        return all
    }

    @Test func itSaysWhoAndWhere() {
        #expect([came(1).title, came(1).line] == ["Ada joined", "Plan the launch week"])
        #expect(came(1, isNew: false).title == "Ada is back")
        #expect(came(2).title == "2 AIs joined" && came(2).line.contains("Ada") && came(2).line.contains("Theo"))
        #expect([came(20).title] + came(20).lines == ["20 AIs joined", "Ada, Theo and 18 more", "Ada and 19 more"])
        #expect(Array(came(3).lines.dropFirst()) == ["Ada, Theo and 1 more", "Ada and 2 more"] && came(2).lines.last == "Ada and 1 more")
        #expect(came(0).line.isEmpty && came(1).lines == ["Plan the launch week"])
        var noChat = Arrivals()
        noChat.add(Self.actor(1, "Ada", nil), isNew: true)
        #expect(noChat.line == "In Cursor")
    }

    @Test func oneThatConnectsAnewWhileTheCardIsUpIsStillOne() {
        var all = came(1)
        var again = Self.actor(9, "Ada", "Plan the launch week")
        again.canonicalKey = "session:0"
        all.add(again, isNew: false)
        #expect(all.actors.map(\.id) == ["mcp_9"])
    }

    /// The Mac's own notifications stand in the upper right corner too, above everything.
    @Test func theCardStandsInTheCornerAndUnderANotificationOfTheMac() {
        let screen = CGRect(x: 0, y: 80, width: 1728, height: 1000), size = CGSize(width: 392, height: 128)
        #expect(RoomMessageToastController.place(size, on: screen) == CGRect(x: 1336, y: 952, width: 392, height: 128))
        let notification = CGRect(x: 1360, y: 980, width: 350, height: 90)
        #expect(RoomMessageToastController.place(size, under: notification, on: screen) == CGRect(x: 1336, y: 852, width: 392, height: 128))
    }

    /// The getter says false both by default and after opting the whole transparent window into clicks.
    @Test func theClearPartOfACardLeavesClicksToWhatIsUnderIt() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources")
        for file in ["XdiveApp/RoomMessageToast.swift", "XdiveClient/UI/ActorHoverGlanceCard.swift"] {
            let code = try String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8)
            #expect(!code.contains("ignoresMouseEvents = false"), "\(file) must leave transparent pixels to AppKit")
        }
    }

    @Test func theCardIsAsHighAsWhatItSays() {
        func height(_ words: String) -> CGFloat {
            let model = RoomMessageToastModel()
            (model.current, model.isPresented) = (RoomToastMessage(Self.actor(0, "Ada", nil), text: words), true)
            return NSHostingView(rootView: RoomMessageToastView(model: model, onReply: { _ in }, onWriteTo: { _ in }, onQuiet: {}, onDismiss: {}, onHoverChanged: { _ in })).fittingSize.height
        }
        #expect(height(String(repeating: "All of it is there. ", count: 20)) > height("Done.") + 60)
    }

    @Test(arguments: [false, true])
    func pictures(_ dark: Bool) async throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        AvatarStyleStore.shared.know(Self.names.indices.map { Self.actor($0, Self.names[$0], nil) })
        let cards = VStack(spacing: 14) {
            ForEach([came(1), came(1, isNew: false), came(2), came(4), came(20)], id: \.title) { came in
                JoinedCard(arrivals: came, onWriteTo: { _ in }, onQuiet: {}, onDismiss: {}).frame(width: 348)
            }
        }
        try await save(cards.padding(24), size: CGSize(width: 396, height: 420), dark: dark, to: "\(folder)/joined-\(dark ? "dark" : "light").png")

        let feed = NoticeFeed()
        var ada = Self.actor(0, "Ada", "Plan the launch week"), theo = Self.actor(1, "Theo", "Fix the login page")
        (ada.sessionId, theo.sessionId) = ("a", "b")
        feed.actorsSeen([ada, theo], muted: [])
        feed.aisAtWork([AIAtWork(id: "chat-b", session: "b", title: "Fix the login page", provider: "openai", state: "working", say: "Running tests")])
        for n in 2 ..< 5 { feed.joined(Self.actor(n, Self.names[n], n == 4 ? nil : "Write the welcome letter")) }
        feed.joined(ada)
        let list = NoticeCenterView(center: feed.center, faces: .xdive, onAction: { _, _, _ in }).frame(width: 340, height: 420)
        try await save(list.padding(12), size: CGSize(width: 364, height: 444), dark: dark, to: "\(folder)/bell-\(dark ? "dark" : "light").png")
    }

    /// Drawn twice: the icons of apps are read beside the drawing, and the second time they are there.
    private func save(_ view: some View, size: CGSize, dark: Bool, to path: String) async throws {
        let host = NSHostingView(rootView: view.background(dark ? Color(white: 0.09) : Color(white: 0.86)).environment(\.colorScheme, dark ? .dark : .light)
            .environment(\.livingAvatarStatic, true).environment(\.livingFaceStill, true))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        _ = host.bitmapImageRepForCachingDisplay(in: host.bounds).map { host.cacheDisplay(in: host.bounds, to: $0) }
        await AppIcons.shared.settle()
        host.rootView = host.rootView
        host.layoutSubtreeIfNeeded()
        let picture = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: picture)
        try #require(picture.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: path))
    }
}
