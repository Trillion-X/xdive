import AppKit
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveApp
@testable import XdiveClient

/// The card a resting pointer opens in the menu, measured from what its panel draws. Its panel is never put on screen.
@MainActor
@Suite(.serialized)
struct HoverCardFullSizeTests {
    /// Twelve AIs whose cards hold different things, so their cards differ in height.
    static let agents: [ActorSeen] = {
        let long = "Reading every word of the release notes and checking each one against what really shipped"
        func agent(_ n: Int, _ name: String, _ work: String?, _ provider: String?, onCall: Bool = true, model: String? = nil, title: String? = nil) -> ActorSeen {
            ActorSeen(id: "full:\(n)", name: name, voice: nil, working_on: work, speaking: false, provider: provider, on_call: onCall,
                      model: model, sessionTitle: title)
        }
        return [
            agent(0, "Ada", nil, "claude"),
            agent(1, "Theo", long, "t3-code", title: "Release notes"),
            agent(2, "Mira", "Testing", nil),
            agent(3, "Juno", nil, "openai", model: "gpt-5.5"),
            agent(4, "Kit", long, "cursor", onCall: false),
            agent(5, "Sol", nil, nil, title: "Ideas for what members get"),
            agent(6, "Nova", "Building", "claude", model: "opus", title: "Make it a world"),
            agent(7, "Remy", nil, "t3-code", onCall: false, title: "Website"),
            agent(8, "Ivo", long, nil),
            agent(9, "Lena", "Shipping", "antigravity"),
            agent(10, "Oz", nil, "openai", onCall: false),
            agent(11, "Pia", long, "claude", model: "sonnet", title: "Cards"),
        ]
    }()
    /// The AIs that have a live picture of their window, which arrives a moment after the card opens.
    nonisolated static let pictured: Set<String> = ["full:1", "full:3", "full:4", "full:7", "full:9", "full:11"]

    struct Drawn {
        /// The panel, in screen points from the bottom left.
        let panel: CGRect
        /// From the panel's top to the first solid row of the card.
        let inset: CGFloat
        /// How tall the card is drawn.
        let height: CGFloat
        var screenTop: CGFloat { panel.maxY - inset }
        /// All of the card is inside its panel, and the shadow lies outside it.
        var isWhole: Bool { abs(panel.height - height) <= 1.5 }
    }

    static func cardPanel(of glance: ActorHoverGlanceController) throws -> NSPanel {
        try #require(Mirror(reflecting: glance).children.first { $0.label == "panel" }.flatMap { $0.value as? NSPanel })
    }

    /// The card as it is drawn right now: the rows that are solid down the middle of the panel. Its shadow is not solid.
    static func drawn(_ glance: ActorHoverGlanceController) throws -> Drawn {
        let panel = try cardPanel(of: glance)
        let view = try #require(panel.contentView)
        view.layoutSubtreeIfNeeded()
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        let scale = CGFloat(picture.pixelsHigh) / view.bounds.height
        let column = picture.pixelsWide / 2
        let solid = (0 ..< picture.pixelsHigh).filter { (picture.colorAt(x: column, y: $0)?.alphaComponent ?? 0) > 0.85 }
        let first = try #require(solid.first, "nothing of the card is drawn"), last = try #require(solid.last)
        return Drawn(panel: panel.frame, inset: CGFloat(first) / scale, height: CGFloat(last - first + 1) / scale)
    }

    /// Whether the card is drawn right into a lower corner of its window. Its own corners are round.
    static func isCutOff(_ glance: ActorHoverGlanceController) throws -> Bool {
        let panel = try cardPanel(of: glance)
        let view = try #require(panel.contentView)
        let picture = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: picture)
        return (picture.colorAt(x: 1, y: picture.pixelsHigh - 2)?.alphaComponent ?? 0) > 0.5
    }

    /// The card once its window has followed it.
    static func arrived(_ glance: ActorHoverGlanceController) async throws -> Drawn {
        for _ in 0 ..< 60 {
            let card = try drawn(glance)
            if card.isWhole { return card }
            try await Task.sleep(for: .milliseconds(20))
        }
        return try drawn(glance)
    }

    static func settleCard(_ glance: ActorHoverGlanceController) async throws {
        for _ in 0 ..< 8 {
            try cardPanel(of: glance).contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Where the pointer rests: a row near the top of the screen, under the menu.
    static func anchor(_ n: Int) throws -> CGRect {
        let screen = try #require(NSScreen.screens.first).visibleFrame
        return CGRect(x: screen.midX - 200 + CGFloat(n % 4) * 100, y: CGDisplayBounds(CGMainDisplayID()).height - screen.maxY + 80,
                      width: 80, height: 28)
    }

    static func picture() throws -> CGImage {
        let paper = try #require(CGContext(data: nil, width: 320, height: 200, bitsPerComponent: 8, bytesPerRow: 0,
                                           space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        paper.setFillColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1)
        paper.fill(CGRect(x: 0, y: 0, width: 320, height: 200))
        return try #require(paper.makeImage())
    }

    /// A window of an AI, as this computer lists it.
    static func window(of actor: ActorSeen) -> ActorSurfaceWindowCandidate {
        ActorSurfaceWindowCandidate(windowID: 1, appName: "Editor", title: "\(actor.name): notes", bounds: CGRect(x: 0, y: 0, width: 900, height: 600))
    }

    static func controller(picturesAfter delay: Duration, windows: [ActorSurfaceWindowCandidate] = []) throws -> ActorHoverGlanceController {
        let snapshot = ActorGlanceSnapshot(image: try picture(), appName: "Editor", windowTitle: "notes", windowID: 1)
        let glance = ActorHoverGlanceController(hoverDelayMs: windows.isEmpty ? 0 : 60, captureSnapshot: { actor, _ in
            try? await Task.sleep(for: delay)
            return HoverCardFullSizeTests.pictured.contains(actor.id) ? snapshot : nil
        })
        glance.listWindows = { windows }
        glance.ordersPanelFront = false
        glance.onSendMessage = { _, _ in true }
        glance.onViewSurface = { _ in }
        return glance
    }

    /// A first card, opened as a resting pointer opens it. A card opened by a click would close as soon as the person
    /// at this computer moved or clicked.
    static func rest(_ glance: ActorHoverGlanceController, on actor: ActorSeen, anchor: CGRect) async throws {
        glance.beginHover(actor: actor, anchorRect: anchor)
        for _ in 0 ..< 500 where !glance.isPresented { try await Task.sleep(for: .milliseconds(2)) }
        #expect(glance.isPresented)
    }

    /// Over all twelve once, then quickly back and forth: every card is whole and at its full height in its first picture.
    @Test(arguments: [false, true])
    func everyCardOpensAtItsFullHeight(reduceMotion: Bool) async throws {
        _ = NSApplication.shared
        try await Theme.Motion.$reduceInTest.withValue(reduceMotion) { try await moveOverEveryCard(reduceMotion) }
    }

    private func moveOverEveryCard(_ reduceMotion: Bool) async throws {
        let glance = try Self.controller(picturesAfter: .milliseconds(120),
                                         windows: Self.agents.filter { Self.pictured.contains($0.id) }.map(Self.window))
        defer { glance.dismissImmediately() }
        var full: [CGFloat] = []

        for (n, agent) in Self.agents.enumerated() {
            try await Self.rest(glance, on: agent, anchor: try Self.anchor(n))
            let first = try Self.drawn(glance)
            if Self.pictured.contains(agent.id) {
                for _ in 0 ..< 250 where glance.state.thumbnail == nil { try await Task.sleep(for: .milliseconds(20)) }
                #expect(glance.state.thumbnail != nil)
            }
            try await Self.settleCard(glance)
            let settled = try Self.drawn(glance)
            full.append(settled.height)
            print("MEASURED reduce=\(reduceMotion) first visit \(agent.name): card \(first.height) panel \(first.panel.height), settled card \(settled.height) panel \(settled.panel.height)")
            #expect(first.isWhole && settled.isWhole, "\(agent.name) is cut off: \(first.height) in \(first.panel.height)")
            #expect(first.height >= settled.height - 0.5, "\(agent.name) opened short and grew")
            #expect(first.panel == settled.panel, "\(agent.name)'s panel moved after it opened")
        }
        #expect(Set(full.map { $0.rounded() }).count >= 4, "the cards are meant to differ in height: \(full)")

        for n in Array(Self.agents.indices) + Self.agents.indices.reversed() {
            glance.beginHover(actor: Self.agents[n], anchorRect: try Self.anchor(n))
            let first = try Self.drawn(glance)
            try await Task.sleep(for: .milliseconds(16))
            let next = try Self.drawn(glance)
            print("MEASURED reduce=\(reduceMotion) switch to \(Self.agents[n].name): card \(first.height) then \(next.height), full \(full[n])")
            for step in [first, next] {
                #expect(step.height >= full[n] - 1, "\(Self.agents[n].name) shows \(step.height) of \(full[n])")
                #expect(step.isWhole, "\(Self.agents[n].name) is cut off: \(step.height) in \(step.panel.height)")
            }
        }
    }

    /// In a small room the button beside an AI lies next to its card. A clear border around the card once took the click
    /// on it, and kept the card open while the pointer rested there.
    @Test func whatLiesBesideTheCardIsNotTheCard() async throws {
        _ = NSApplication.shared
        let glance = try Self.controller(picturesAfter: .milliseconds(20))
        defer { glance.dismissImmediately() }
        let chip = try Self.anchor(1)
        try await Self.rest(glance, on: Self.agents[0], anchor: chip)
        try await Self.settleCard(glance)
        let panel = try Self.cardPanel(of: glance)
        #expect(panel.animationBehavior == .none, "the card comes at its actual size")
        let card = try Self.drawn(glance), mainH = CGDisplayBounds(CGMainDisplayID()).height
        #expect(card.isWhole)
        #expect(card.panel.maxY <= mainH - chip.maxY, "its window ends below its AI: \(card.panel), \(chip)")
        #expect(card.panel.width <= ActorHoverGlanceCard.maxWidth + 1,
                "and is no wider than the card: \(card.panel.width)")
    }

    /// When its message box closes, the card gets smaller. Its corners are round all the way there.
    @Test func aCardThatGetsSmallerIsNeverCutOff() async throws {
        _ = NSApplication.shared
        try await Theme.Motion.$reduceInTest.withValue(false) { try await watchACardGetSmaller() }
    }

    private func watchACardGetSmaller() async throws {
        let suite = "ai.xdive.tests.hover-card-smaller.\(UUID().uuidString)"
        let app = try OpenedScreensTests().sampleState(in: suite), previousBar = ActorHoverGlanceCard.talkBar
        app.installTalkBar()  // the box to write in is the one the whole app shares
        defer {
            withExtendedLifetime(app) { ActorHoverGlanceCard.talkBar = previousBar }
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        let glance = try Self.controller(picturesAfter: .milliseconds(20))
        defer { glance.dismissImmediately() }
        try await Self.rest(glance, on: Self.agents[0], anchor: try Self.anchor(1))
        glance.state.messageExpanded = true
        try await Self.settleCard(glance)
        let tall = try await Self.arrived(glance)
        glance.state.messageExpanded = false
        var heights: [CGFloat] = [], cut = 0
        for _ in 0 ..< 60 {
            let step = try Self.drawn(glance)
            if heights.last != step.height { heights.append(step.height) }
            if try Self.isCutOff(glance) { cut += 1 }
            try await Task.sleep(for: .milliseconds(10))
        }
        let small = try await Self.arrived(glance)
        print("MEASURED getting smaller: \(tall.height) -> \(small.height), on the way \(heights), cut off in \(cut) of 60 looks")
        #expect(tall.isWhole && small.isWhole && tall.height > small.height + 40)
        #expect(cut == 0)
    }

    /// A window that turns out to show nothing gives its place back, and the next time the card knows.
    @Test func aWindowWithNothingToShowKeepsNoPlace() async throws {
        _ = NSApplication.shared
        let mira = Self.agents[2]
        let glance = try Self.controller(picturesAfter: .milliseconds(120), windows: [Self.window(of: mira)])
        defer { glance.dismissImmediately() }
        try await Self.rest(glance, on: mira, anchor: try Self.anchor(2))
        #expect(glance.state.awaitsPicture)
        let hoped = try Self.drawn(glance)
        for _ in 0 ..< 250 where glance.state.awaitsPicture { try await Task.sleep(for: .milliseconds(20)) }
        try await Self.settleCard(glance)
        let without = try await Self.arrived(glance)
        #expect(hoped.height > without.height + 100 && without.isWhole)
        glance.dismissImmediately()
        try await Self.rest(glance, on: mira, anchor: try Self.anchor(2))
        let again = try Self.drawn(glance)
        print("MEASURED a window with nothing to show: \(hoped.height), then \(without.height), the next time \(again.height)")
        #expect(abs(again.height - without.height) <= 1)
    }

    /// The picture of a window nobody knew of makes the card taller. Its top edge stays, and it stays centred on its AI.
    @Test(arguments: [false, true])
    func aPictureThatArrivesLaterGrowsTheCardFromItsTopEdge(reduceMotion: Bool) async throws {
        _ = NSApplication.shared
        try await Theme.Motion.$reduceInTest.withValue(reduceMotion) { try await watchACardGrow(reduceMotion) }
    }

    private func watchACardGrow(_ reduceMotion: Bool) async throws {
        let glance = try Self.controller(picturesAfter: .milliseconds(200))
        defer { glance.dismissImmediately() }
        let anchor = try Self.anchor(1)
        try await Self.rest(glance, on: Self.agents[1], anchor: anchor)
        let before = try Self.drawn(glance)
        var steps = [before]
        for _ in 0 ..< 250 where glance.state.thumbnail == nil {
            steps.append(try Self.drawn(glance))
            try await Task.sleep(for: .milliseconds(20))
        }
        for _ in 0 ..< 30 {
            steps.append(try Self.drawn(glance))
            try await Task.sleep(for: .milliseconds(20))
        }
        let after = try #require(steps.last)
        print("MEASURED reduce=\(reduceMotion) growth \(before.height) -> \(after.height), tops \(Set(steps.map(\.screenTop)).sorted()), middles \(before.panel.midX) -> \(after.panel.midX)")
        #expect(after.height > before.height + 100)
        #expect(after.panel.width >= ActorHoverGlanceCard.maxWidth - 1,
                "the picture is cut off at the sides: the panel is \(after.panel.width) wide")
        #expect(steps.allSatisfy { abs($0.screenTop - before.screenTop) <= 1 }, "the top edge moved")
        #expect(abs(after.panel.midX - anchor.midX) <= 1, "the card grew off its AI")
        #expect(steps.allSatisfy { $0.height >= before.height - 1 }, "the card shrank on the way")
    }

    /// A card you opened with a click stays for a while, so it has a button that closes it. One that came by hovering has none.
    @Test func aCardYouClickedOpenHasACloseButton() async throws {
        _ = NSApplication.shared
        let glance = try Self.controller(picturesAfter: .milliseconds(20)), theo = Self.agents[1], mira = Self.agents[2]
        glance.pointer = { .zero }
        defer { glance.dismissImmediately() }
        func canBeClosed() async throws -> Bool {
            try await Self.settleCard(glance)
            return labels(in: try Self.cardPanel(of: glance).contentView).contains("Close")
        }
        try await withAScreenReader {
            try await Self.rest(glance, on: mira, anchor: try Self.anchor(1))
            #expect(try await !canBeClosed())
            glance.presentImmediately(actor: mira, anchorRect: try Self.anchor(1))
            #expect(try await canBeClosed())
            glance.beginHover(actor: theo, anchorRect: try Self.anchor(2))
            #expect(try await !canBeClosed(), "this one came by hovering")
            glance.presentImmediately(actor: theo, anchorRect: try Self.anchor(2))
            #expect(try await canBeClosed())
            try press("Close", in: try Self.cardPanel(of: glance).contentView)
            for _ in 0 ..< 100 where glance.isPresented { try await Task.sleep(for: .milliseconds(20)) }
            #expect(!glance.isPresented)
        }
    }

    /// After a message goes, the box it was written in says so.
    @Test func theBoxSaysSentForAMoment() async throws {
        let actor = Self.agents[0]
        let suite = "ai.xdive.tests.hover-card-send.\(UUID().uuidString)"
        let app = try OpenedScreensTests().sampleState(in: suite)
        defer { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        app.status = .connected
        app.actors = [actor]
        let previousBar = ActorHoverGlanceCard.talkBar
        let previousDraft = ActorHoverGlanceCard.drafts.removeValue(forKey: actor.id)
        app.installTalkBar()
        defer {
            withExtendedLifetime(app) { ActorHoverGlanceCard.talkBar = previousBar }
            ActorHoverGlanceCard.drafts[actor.id] = previousDraft
        }
        var sent: [String] = []
        let card = ActorHoverGlanceCard(actor: actor, messageExpanded: .constant(true),
                                        onSendMessage: { recipient, text in
                                            #expect(recipient.id == actor.id)
                                            sent.append(text)
                                            return true
                                        })
        let window = hidden(card.frame(width: 300).fixedSize(), size: CGSize(width: 340, height: 420))
        defer { window.close() }
        try await settle(window, 8)
        let field = try #require(views(NSTextField.self, in: window.contentView).first)
        window.makeFirstResponder(field)
        let editor = try #require(window.firstResponder as? NSTextView)
        editor.insertText("hello", replacementRange: NSRange(location: NSNotFound, length: 0))
        try await settle(window)
        try await withAScreenReader {
            let receipt = "Sent to Ada"
            #expect(!labels(in: window.contentView).contains(receipt))
            try press("Send message", in: window.contentView)
            try await settle(window)
            #expect(sent == ["hello"])
            #expect(labels(in: window.contentView).contains(receipt))
            #expect(field.stringValue.isEmpty)
        }
    }
}

/// Presses the control a screen reader would call `label`.
@MainActor func press(_ label: String, in view: NSView?, allowingDetail: Bool = false) throws {
    func find(_ element: Any?, depth: Int) -> NSObject? {
        guard let element = element as? NSObject, depth < 60 else { return nil }
        func ask(_ name: String) -> Any? {
            let question = NSSelectorFromString(name)
            return element.responds(to: question) ? element.perform(question)?.takeUnretainedValue() : nil
        }
        let names = ["accessibilityLabel", "accessibilityTitle"].compactMap { ask($0) as? String }
        if element.responds(to: NSSelectorFromString("accessibilityPerformPress")),
           names.contains(where: { $0 == label || allowingDetail && $0.hasPrefix(label + ", ") }) {
            return element
        }
        for child in (ask("accessibilityChildren") as? [Any]) ?? [] {
            if let found = find(child, depth: depth + 1) { return found }
        }
        return nil
    }
    let control = try #require(find(view, depth: 0), "no control is called \(label)")
    _ = control.perform(NSSelectorFromString("accessibilityPerformPress"))
}
