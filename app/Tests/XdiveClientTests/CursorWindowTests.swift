import AppKit
import ScreenLookMacChrome
import SwiftUI
import Testing
import XdiveCore
@testable import XdiveClient

@MainActor @Suite(.serialized)
struct CursorWindowTests {
    @Test func attachedAtEveryEdge() {
        let screen = CGRect(x: -1600, y: -160, width: 1600, height: 960)
        for scale in [0.5, 1.0, 2.0, 0.6, 1.6, 3.0, 6.0, 8.0] {
            for name in [30.0, 140.0, 264.0] {
                let size = CGSize(width: name * scale, height: 30 * scale)
                for x in [screen.minX, screen.midX, screen.maxX - size.width] {
                    for y in [screen.minY, screen.midY, screen.maxY - size.height] {
                        let anchor = CGRect(origin: CGPoint(x: x, y: y), size: size)
                        let placed = ActorHoverGlancePlacement.compute(cardSize: CGSize(width: 320, height: 220),
                                                                      anchorQuartzRect: anchor, visibleFrameQuartz: screen, mainDisplayHeight: 1000)
                        let card = placed.cardFrameQuartz
                        #expect(screen.contains(card) && card.maxX > anchor.minX && card.minX < anchor.maxX)
                        #expect(placed.flippedAbove ? card.maxY == anchor.minY : card.minY == anchor.maxY)
                    }
                }
            }
        }
    }

    @Test func followsNewWordsAndMotion() throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(1)
        let cursor = try #require(day["AI"])
        let card = ActorHoverGlanceController(captureSnapshot: { _, _ in nil })
        card.listWindows = { [] }
        card.pointer = { .zero }
        card.ordersPanelFront = false
        defer { card.dismissImmediately() }
        card.presentImmediately(actor: cursor.actor, anchorRect: cursor.nameFrame)
        card.attachedCursor = cursor
        day.cursors.talkingTo = { card.state.actor?.id }
        for x in [350, 500, 650] {
            cursor.cardSize = CGSize(width: x / 4, height: x / 10)
            _ = day.cursors.aim(cursor.id, at: CGPoint(x: x, y: 200), touching: true, now: day.now)
            #expect(cursor.place.tip.x == CGFloat(x))
            card.followCursor()
            let panel = try #require(card.panelFrame)
            let top = CGDisplayBounds(CGMainDisplayID()).height - panel.maxY
            #expect(abs(top - cursor.nameFrame.maxY) <= 1)
            #expect(abs(panel.midX - cursor.nameFrame.midX) <= 1)
        }
    }

    @Test func noPageShowsThrough() throws {
        for scheme in [ColorScheme.light, .dark] {
            let actor = LiveCursorsTests.Day.somebody("AI")
            let view = ActorHoverGlanceCard(actor: actor, messageExpanded: .constant(true), onSendMessage: { _, _ in true }, onToggleMute: { _ in })
                .environment(\.colorScheme, scheme).environment(\.livingAvatarStatic, true)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 2
            let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
            let clear = (20..<(rep.pixelsHigh - 20)).filter { (rep.colorAt(x: 16, y: $0)?.alphaComponent ?? 0) < 1 }
            #expect(clear.isEmpty)
            if let path = ProcessInfo.processInfo.environment["PRESS_PROOF"] {
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("window-\(scheme).png"))
            }
        }
    }

    @Test func labelClearsTitle() {
        let panel = ActorHoverGlancePanel(contentRect: CGRect(x: 300, y: 350, width: 300, height: 220))
        defer { panel.close() }
        let above = CGDisplayBounds(CGMainDisplayID()).height - panel.frame.maxY
        let window = CGRect(x: 300, y: above, width: 300, height: 220)
        let button = CGRect(x: 420, y: above + 85, width: 32, height: 32)
        let label = TooltipPlacement.compute(cardSize: CGSize(width: 190, height: 26),
                                             anchor: panel.tooltipAnchor(button), visibleFrame: window.insetBy(dx: -300, dy: -300),
                                             mainDisplayHeight: 1000, rows: MacLook.current.rows())
        #expect(!window.intersects(label.cardFrame))
    }

    @Test func onePressForQuiet() throws {
        let day = try LiveCursorsTests.Day(["AI"])
        day.hear(LiveCursorsTests.Day.row("AI"))
        day.pass(2)
        let cursor = try #require(day["AI"])
        let audio = ActorAudioPreferencesStore(defaults: day.store)
        day.cursors.audio = audio
        var opened = false
        day.cursors.onTouch = { _, _ in opened = true }
        let bounds = LiveCursorsTests.screen.bounds
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        defer { window.close() }
        let view = NSHostingView(rootView: LiveCursorsView(cursors: day.cursors, talk: ActorHoverGlanceState(), screen: bounds)
            .frame(width: bounds.width, height: bounds.height).background(Color.white))
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        day.rest(on: cursor)
        view.layoutSubtreeIfNeeded()
        let button = try #require(cursor.quietFrame)
        day.pointer = CGPoint(x: button.midX, y: button.midY)
        day.pass(0.3)
        for quiet in [true, false] {
            day.press()
            day.letGo()
            #expect(audio.levels(for: cursor.actor.id).isVoiceEffectivelyMuted == quiet && !opened)
            #expect(cursor.quiet == quiet)
            if let path = ProcessInfo.processInfo.environment["PRESS_PROOF"] {
                view.layoutSubtreeIfNeeded()
                let area = cursor.touchFrame(LiveCursorsTests.look).insetBy(dx: -32, dy: -32)
                let rect = view.isFlipped ? area : CGRect(x: area.minX, y: bounds.height - area.maxY, width: area.width, height: area.height)
                let rep = try #require(view.bitmapImageRepForCachingDisplay(in: rect))
                view.cacheDisplay(in: rect, to: rep)
                try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent(quiet ? "quiet.png" : "voice.png"))
            }
        }
        guard let path = ProcessInfo.processInfo.environment["PRESS_PROOF"] else { return }
        // Composite the three unordered surfaces at their calculated positions, in the lower right corner.
        day.pointer = .zero
        day.pass(1)
        _ = day.cursors.aim(cursor.id, at: CGPoint(x: 1510, y: 905), touching: true, now: day.now)
        view.layoutSubtreeIfNeeded()
        let card = ActorHoverGlanceCard(actor: cursor.actor, messageExpanded: .constant(true),
                                        onSendMessage: { _, _ in true }, onToggleMute: { _ in })
        let height = CGDisplayBounds(CGMainDisplayID()).height
        let placement = ActorHoverGlancePlacement.compute(cardSize: NSHostingView(rootView: card).fittingSize,
            anchorQuartzRect: cursor.nameFrame, visibleFrameQuartz: bounds, mainDisplayHeight: height, avoiding: cursor.pointerFrame)
        #expect(!placement.cardFrameQuartz.intersects(cursor.pointerFrame))
        let panel = ActorHoverGlancePanel(contentRect: placement.panelFrameAppKit)
        defer { panel.close() }
        panel.cursorFrame = cursor.nameFrame
        let frame = placement.cardFrameQuartz
        let label = TooltipCard(TooltipContent(text: ActorAudioCopy.speakerTooltip(shortName: cursor.name, isMuted: false)))
        let hint = TooltipPlacement.compute(cardSize: NSHostingView(rootView: label).fittingSize,
            anchor: panel.tooltipAnchor(frame), visibleFrame: bounds, mainDisplayHeight: height, rows: MacLook.current.rows()).cardFrame
        #expect(!frame.intersects(hint) && !cursor.nameFrame.intersects(hint))
        let crop = frame.union(hint).union(cursor.nameFrame).union(cursor.pointerFrame).insetBy(dx: -30, dy: -30)
        let image = ImageRenderer(content: ZStack(alignment: .topLeading) {
            Color.white
            LiveCursorFigure(cursor: cursor, chosen: true).offset(x: cursor.place.tip.x - crop.minX, y: cursor.place.tip.y - crop.minY)
            card.offset(x: frame.minX - crop.minX, y: frame.minY - crop.minY)
            label.offset(x: hint.minX - crop.minX, y: hint.minY - crop.minY)
        }.frame(width: crop.width, height: crop.height).environment(\.livingAvatarStatic, true))
        image.scale = 2
        let rep = NSBitmapImageRep(cgImage: try #require(image.cgImage))
        try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path).appendingPathComponent("attached.png"))
    }
}
