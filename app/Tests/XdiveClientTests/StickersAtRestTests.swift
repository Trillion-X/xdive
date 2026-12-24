import AppKit
import SwiftUI
import Testing
@testable import XdiveClient
import XdiveCore

/// Two displays far outside every real one, so no window is ever seen.
private let left = DisplayGeometry(id: 901, x: 100_000, y: 0, widthPt: 1000, heightPt: 800, scale: 1)
private let right = DisplayGeometry(id: 902, x: 101_000, y: 0, widthPt: 1000, heightPt: 800, scale: 1)

/// What the sticker hand asks of this Mac, answered by the test and written down.
private final class Mac: @unchecked Sendable {
    var pointer = CGPoint.zero
    var isPressed = false
    var control: CGRect?
    var asks = 0
    var fetched: [String] = []
    var requests = 0
}

@Suite("Stickers cost nothing at rest", .serialized)
@MainActor
struct StickersAtRestTests {
    private func answer(_ hand: StickerDirectOverlayController, from mac: Mac) {
        hand.displays = { [left, right] }
        hand.pointer = { mac.pointer }
        hand.isPressed = { mac.isPressed }
        hand.controlBeneath = { _ in
            mac.asks += 1
            return mac.control
        }
        hand.fetch = { src in
            mac.fetched.append(src)
            return nil
        }
    }

    private func newHand(_ mac: Mac) -> StickerDirectOverlayController {
        let hand = StickerDirectOverlayController(transport: { _ in
            mac.requests += 1
            return (Data(), 200)
        })
        answer(hand, from: mac)
        return hand
    }

    /// A row as the service stores it, 200 points square.
    private func row(_ src: String, id: String = "sticker:one", x: Double = 100_100, own: Bool = true, turn: Double = 0) -> [String: Any] {
        var payload: [String: Any] = ["src": src, "width": 200.0, "height": 200.0, "rotation_deg": turn, "title": "Ship it"]
        if own { payload["own"] = true }
        return ["item_id": id, "kind": "sticker", "layer": "layer:default", "made_by": "actor:ai",
                "at": ["x": x, "y": 100.0], "payload": payload]
    }

    /// Only the top left quarter of this picture has anything in it.
    private func quarterPicture() throws -> String {
        let context = try #require(CGContext(data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 400,
                                             space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 50, width: 50, height: 50))  // this context counts from the bottom
        let image = try #require(context.makeImage())
        let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
        return "data:image/png;base64," + png.base64EncodedString()
    }

    /// Moves the pointer to a place on the first window's display and lets the answer about what is beneath come in.
    private func takes(_ hand: StickerDirectOverlayController, _ mac: Mac, _ x: CGFloat, _ y: CGFloat) async throws -> Bool {
        let window = try #require(hand.windows.first)
        mac.pointer = CGPoint(x: window.frame.minX + x, y: window.frame.maxY - y)
        hand.updatePointerCapture()
        try await until { !hand.isAsking }
        return !window.ignoresMouseEvents
    }

    /// Waits for work the hand has started, however busy the Mac is.
    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(5)) }
        #expect(done())
    }

    private func expectNothing(_ hand: StickerDirectOverlayController, _ mac: Mac, _ when: String) {
        let timers = Mirror(reflecting: hand).children.compactMap { $0.value as? Timer }
        print("MEASURED \(when): windows \(hand.windows.count), timers \(timers.count), monitors \(hand.monitors.count), "
              + "requests \(mac.requests), pictures asked for \(mac.fetched.count), questions about what is beneath \(mac.asks)")
        #expect(hand.windows.isEmpty)
        #expect(timers.isEmpty)
        #expect(hand.monitors.isEmpty)
        #expect(hand.screenObserver == nil)
        #expect(mac.requests == 0 && mac.fetched.isEmpty)
    }

    @Test func noStickerNoWindowTimerMonitorOrQuestion() async throws {
        let mac = Mac(), hand = newHand(mac)
        hand.configure(daemonBaseURL: "http://127.0.0.1:8765")
        hand.shows = { _ in true }
        hand.updatePointerCapture()
        try await Task.sleep(for: .seconds(2))  // longer than the 1.5 s it used to ask after
        expectNothing(hand, mac, "after, zero stickers")

        hand.show(row(try quarterPicture()))
        #expect(hand.windows.count == 1)
        hand.clear(id: "sticker:one")
        expectNothing(hand, mac, "after, the last sticker gone")
    }

    @Test func aWindowIsOnlyOnTheDisplayTheStickerIsOn() throws {
        let mac = Mac(), hand = newHand(mac)
        defer { hand.clearAll() }
        let src = try quarterPicture()
        func on() -> [UInt32] { hand.windows.map(\.display.id).sorted() }

        hand.show(row(src, x: 101_100))
        #expect(on() == [902])
        #expect(hand.monitors.count == 2)
        let window = try #require(hand.windows.first)
        #expect(window.isVisible)
        #expect(NSScreen.screens.allSatisfy { !$0.frame.intersects(window.frame) }, "a test window must never be seen")

        hand.show(row(src, x: 100_100))
        #expect(on() == [901])
        hand.show(row(src, x: 100_900))
        #expect(on() == [901, 902], "one that lies on both has a window on both")
        hand.shows = { $0 != "actor:ai" }
        #expect(on() == [])
        #expect(hand.monitors.isEmpty)
        hand.shows = { _ in true }
        #expect(on() == [901, 902])
    }

    @Test func onlyThePictureTakesThePointer() async throws {
        let mac = Mac(), hand = newHand(mac)
        defer { hand.clearAll() }
        let src = try quarterPicture()
        hand.show(row(src))  // on the display: 100…300 both ways

        func at(_ x: CGFloat, _ y: CGFloat) async throws -> Bool { try await takes(hand, mac, x, y) }
        var got = try await at(150, 150)
        #expect(got, "on the picture")
        got = try await at(250, 150)
        #expect(!got, "the empty top right of its frame")
        got = try await at(150, 250)
        #expect(!got, "the empty bottom left of its frame")
        got = try await at(50, 50)
        #expect(!got, "beside it")
        got = try await at(295, 103)
        #expect(!got, "where the ✕ would be, when you have not been on the picture")

        // Its buttons stay while you go to them, and take only their own spot.
        got = try await at(150, 150)
        #expect(got)
        got = try await at(295, 103)
        #expect(got, "the ✕")
        got = try await at(295, 200)
        #expect(!got, "the empty frame between the buttons")

        hand.show(row(src, turn: 90))  // turned clockwise, its picture is now the top right
        _ = try await at(600, 600)
        got = try await at(250, 150)
        #expect(got, "the turned picture")
        _ = try await at(600, 600)
        got = try await at(150, 150)
        #expect(!got, "where the picture was before it turned")
    }

    @Test func whatCanBePressedBeneathIsNeverTaken() async throws {
        let mac = Mac(), hand = newHand(mac)
        defer { hand.clearAll() }
        hand.show(row(try quarterPicture()))

        mac.control = CGRect(x: 100_140, y: 140, width: 20, height: 20)  // a button under the picture
        var got = try await takes(hand, mac, 150, 150)
        #expect(!got, "the button stays the app's")
        #expect(mac.asks == 1)
        mac.control = nil
        got = try await takes(hand, mac, 180, 180)
        #expect(got, "beside the button the sticker is yours")

        _ = try await takes(hand, mac, 600, 600)
        mac.isPressed = true  // a drag from somewhere else passes over
        got = try await takes(hand, mac, 150, 150)
        #expect(!got)
    }

    @Test func aFriendsLinkIsNeverAskedFor() async throws {
        let mac = Mac(), hand = newHand(mac)
        defer { hand.clearAll() }
        for link in ["https://friend.invalid/a.gif", "//friend.invalid/a.gif", "HTTP://friend.invalid/meme-let-him-cook.png",
                     "http://127.0.0.1:1@friend.invalid/a.gif"] {
            hand.show(row(link, own: false))
            let sticker = try #require(hand.stickers.first)
            #expect(sticker.src.isEmpty && sticker.showsWords && sticker.title == "Ship it", "\(link)")
        }
        let got = try await takes(hand, mac, 250, 250)
        #expect(got, "its words can be held like a picture")
        #expect(mac.fetched.isEmpty && mac.requests == 0)
        try draw(hand.stickers[0], as: "a-friends-link-shows-its-words")

        // Yours is asked for, so the question above could have been.
        hand.show(row("https://me.invalid/mine.gif"))
        _ = try await takes(hand, mac, 600, 600)
        _ = try await takes(hand, mac, 200, 200)
        try await until { !mac.fetched.isEmpty }
        #expect(mac.fetched == ["https://me.invalid/mine.gif"])
        // And an address on this Mac is nobody else's server.
        #expect(StickerPlacement(daemonItem: row("http://127.0.0.1:8765/api/stickers/asset/a/b.png", own: false))?.showsWords == false)
    }

    /// The service's frames as they arrive on the session socket.
    @Test func anAIsStickerIsOnScreenAsSoonAsItArrives() throws {
        var config = SessionConfig()
        config.mode = .dryRun
        config.captureEnabled = false
        config.inputTap = false
        config.ownerToken = nil
        let session = ClientSession(config: config)
        let mac = Mac(), shared = StickerDirectOverlayController.shared
        answer(shared, from: mac)
        defer {
            shared.clearAll()
            shared.displays = { Displays.all() }
            shared.pointer = { NSEvent.mouseLocation }
        }
        func frame(_ json: String) throws -> Envelope { try JSONDecoder().decode(Envelope.self, from: Data(json.utf8)) }

        let show = try frame(#"{"type":"sticker.show","id":"rpc_1","session":"s","ts":0.0,"data":{"item_id":"sticker:ai","kind":"sticker","#
            + #""layer":"layer:default","made_by":"actor:ai","at":{"x":101100,"y":100},"#
            + #""payload":{"src":"y2k-chrome-3d:y2k-soap-bubble","own":true,"width":168,"height":168}}}"#)
        let took = ContinuousClock().measure { session.handle(show) }
        print("MEASURED frame arrived to window on screen: \(took)")
        #expect(shared.windows.map(\.display.id) == [902])
        #expect(shared.windows.first?.isVisible == true)
        #expect(shared.stickers.map(\.madeBy) == ["actor:ai"])
        #expect(took < .milliseconds(100))

        session.handle(try frame(#"{"type":"sticker.clear","id":"rpc_2","session":"s","ts":0.0,"data":{"id":"sticker:ai"}}"#))
        #expect(shared.stickers.isEmpty && shared.windows.isEmpty && shared.monitors.isEmpty)
    }

    @Test func thePickerSaysWhyThereIsNothing() async throws {
        let said = "No GIF search is set up, but your own files and our stickers work."
        let model = StickerMediaPickerModel { url in
            let ok = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"ok":true,"items":[],"message":"\#(said)"}"#.utf8), ok)
        }
        model.selectTab(.gifs)
        for _ in 0..<200 where model.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        #expect(model.errorMessage == said)
    }

    /// The hand on a sticker, drawn to a file in light and dark when the run asks for pictures.
    private func draw(_ sticker: StickerPlacement, as name: String) throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        for dark in [false, true] {
            let view = NSHostingView(rootView: TransparentStickerView(sticker: sticker, selected: true, onDelete: {}).padding(20))
            view.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            view.frame = CGRect(origin: .zero, size: view.fittingSize)
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name)-\(dark ? "dark" : "light").png"))
        }
    }
}
