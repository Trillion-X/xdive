import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveApp
@testable import XdiveClient

/// The menu and the list it opens draw their triangles the same way. Set XDIVE_WORLD_PICTURES to a folder to look.
@MainActor
@Suite(.serialized)
struct PopoverBubbleTests {
    static func render(_ view: some View, scheme: ColorScheme, scale: CGFloat) throws -> NSBitmapImageRep {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, scheme))
        renderer.scale = scale
        let look = try #require(NSAppearance(named: scheme == .dark ? .darkAqua : .aqua))
        var image: CGImage?
        look.performAsCurrentDrawingAppearance { image = renderer.cgImage }
        return NSBitmapImageRep(cgImage: try #require(image))
    }

    static func keep(_ picture: NSBitmapImageRep, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        try try #require(picture.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    static func topMiddle(_ view: some View, backdrop: Color) -> some View {
        view.fixedSize().frame(width: 64, height: 26, alignment: .top).clipped().padding(.top, 6).background(backdrop)
    }

    static var list: some View {
        AgentOpenInPopover(actorName: "Ada", harnesses: OpenInHoverTests.harnesses, staticRender: true, onSelect: { _ in })
            .padding(EdgeInsets(top: PopoverBubbleShape.defaultArrowHeight + 6, leading: 8, bottom: 8, trailing: 8))
            .popoverBubble(PopoverBubbleShape(), blurs: false)
    }

    @Test func theTriangleOfTheListIsTheMenus() throws {
        _ = NSApplication.shared
        let suite = "ai.xdive.tests.popover-bubble.\(UUID().uuidString)"
        let store = try #require(UserDefaults(suiteName: suite))
        defer { store.removePersistentDomain(forName: suite) }
        let state = AppState(store: store)
        state.keyIsSaved = { _ in false }
        state.status = .connected
        state.actors = [Self.agent]

        for scheme in [ColorScheme.light, .dark] {
            let name = scheme == .dark ? "dark" : "light"
            let backdrop = scheme == .dark ? Color(white: 0.32) : Color(white: 0.62)
            let menu = PopoverView(state: state, showArrow: true)
                .environment(\.popoverShotStatic, true)
                .environment(\.livingAvatarStatic, true)
            // The tip of each, side by side, large enough to judge where the triangle meets the panel.
            let tips = HStack(spacing: 12) {
                Self.topMiddle(menu, backdrop: backdrop)
                Self.topMiddle(Self.list, backdrop: backdrop)
            }
            try Self.keep(try Self.render(tips.padding(8).background(backdrop), scheme: scheme, scale: 10),
                          as: "triangle-menu-and-open-in-\(name)")
            try Self.keep(try Self.render(Self.list.padding(16).background(backdrop), scheme: scheme, scale: 4), as: "open-in-list-\(name)")

            // One fill runs from the tip into the body.
            let picture = try Self.render(Self.list, scheme: scheme, scale: 2)
            let tip = try #require(picture.colorAt(x: picture.pixelsWide / 2, y: 10)?.usingColorSpace(.sRGB))
            let body = try #require(picture.colorAt(x: 14, y: 44)?.usingColorSpace(.sRGB))
            #expect(tip.alphaComponent > 0.9)
            for (a, b) in [(tip.redComponent, body.redComponent), (tip.greenComponent, body.greenComponent), (tip.blueComponent, body.blueComponent)] {
                #expect(abs(a - b) < 0.03, "\(name): tip \(tip) body \(body)")
            }
        }
    }

    @Test func borderlessSurfaceHasNoBrightEdgeAndItsBackgroundAcceptsFirstMouse() throws {
        _ = NSApplication.shared
        let background = DraggablePopoverBackgroundView()
        #expect(background.acceptsFirstMouse(for: nil))
        #expect(background.superclass == NSView.self)
        let sample = Color.clear.frame(width: 180, height: 80)
            .popoverBubble(PopoverBubbleShape(), blurs: false)
        let bitmap = try Self.render(sample, scheme: .dark, scale: 2)
        let y = bitmap.pixelsHigh / 2
        let body = try #require(bitmap.colorAt(x: 24, y: y)?.usingColorSpace(.sRGB))
        for x in 0..<24 {
            let pixel = try #require(bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB))
            if pixel.alphaComponent > 0.98 {
                #expect(abs(pixel.redComponent - body.redComponent) < 0.02)
                #expect(abs(pixel.greenComponent - body.greenComponent) < 0.02)
                #expect(abs(pixel.blueComponent - body.blueComponent) < 0.02)
            }
        }
    }

    /// What stands beside a name in the list is the icon of that app, whoever's models it uses.
    @Test func eachRowOfTheListShowsItsAppsOwnIcon() async throws {
        _ = NSApplication.shared
        func row(of maker: String) async throws -> NSBitmapImageRep {
            let terminal = InstalledHarnessItem(id: "terminal", name: "Terminal", provider: maker, category: "terminal", launch_kind: "terminal", is_host: false)
            let list = AgentOpenInPopover(actorName: "Ada", harnesses: [terminal], staticRender: true, onSelect: { _ in })
            _ = try Self.render(list, scheme: .light, scale: 2)
            await AppIcons.shared.settle()
            return try Self.render(list, scheme: .light, scale: 2)
        }
        let (one, other) = (try await row(of: "local"), try await row(of: "openai"))
        try Self.keep(one, as: "open-in-terminal")
        #expect(one.pixelsWide == other.pixelsWide && one.pixelsHigh == other.pixelsHigh)
        var apart: CGFloat = 0
        for x in 0 ..< one.pixelsWide {
            for y in 0 ..< one.pixelsHigh {
                guard let a = one.colorAt(x: x, y: y), let b = other.colorAt(x: x, y: y) else { continue }
                apart = max(apart, abs(a.redComponent - b.redComponent), abs(a.greenComponent - b.greenComponent), abs(a.alphaComponent - b.alphaComponent))
            }
        }
        #expect(apart < 0.05, "the icon is the maker's, not the app's: \(apart)")
    }

    static let agent = ActorSeen(id: "bubble:1", name: "Ada", voice: nil, working_on: "Reviewing", speaking: false,
                                 provider: "claude", on_call: true)

    /// A card opened by clicking a cursor comes with its message box, and with what you had begun to write: both are
    /// part of the first picture.
    @Test(arguments: ["", "Please look at the notes.\nThen the pictures.\nThen tell me."])
    func aMessageBoxThatOpensWithTheCardIsThereFromTheStart(begun: String) async throws {
        _ = NSApplication.shared
        let glance = ActorHoverGlanceController(captureSnapshot: { _, _ in nil })
        glance.ordersPanelFront = false
        glance.pointer = { .zero }
        glance.onSendMessage = { _, _ in true }
        let writer = ActorSeen(id: "bubble:\(begun.count)", name: "Ada", voice: nil, working_on: "Reviewing", speaking: false,
                               provider: "claude", on_call: true)
        let app = try EveryScreenPictures().state([writer])
        let original = ActorHoverGlanceCard.talkBar
        app.installTalkBar()
        defer { withExtendedLifetime(app) { ActorHoverGlanceCard.talkBar = original } }
        ActorHoverGlanceCard.drafts[writer.id] = begun.isEmpty ? nil : begun
        defer {
            glance.dismissImmediately()
            ActorHoverGlanceCard.drafts[writer.id] = nil
        }
        glance.presentImmediately(actor: writer, anchorRect: try HoverCardFullSizeTests.anchor(1), expandMessage: true)
        let first = try HoverCardFullSizeTests.drawn(glance)
        try await HoverCardFullSizeTests.settleCard(glance)
        let settled = try HoverCardFullSizeTests.drawn(glance)
        print("MEASURED card with box, \(begun.isEmpty ? "empty" : "begun"): first \(first.height) panel \(first.panel.height), settled \(settled.height) panel \(settled.panel.height)")
        #expect(first.height >= settled.height - 1 && first.isWhole && settled.isWhole)
        #expect(settled.height > 150, "the box is in the card")
    }
}
