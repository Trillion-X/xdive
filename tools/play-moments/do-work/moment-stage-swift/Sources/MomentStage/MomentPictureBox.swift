// A moment played inside a box of the app's own: a tile, a card. It is the same page and code as on the desktop,
// with no clicks, no keys, no pointer and, unless asked, no sound. All pictures share one warm web view:
// the one asked last has it, the others show their still.
import AppKit
import SwiftUI
import WebKit

@MainActor public final class MomentPictureBox: NSView {
    /// What it shows while nothing plays. Without one, the last frame that played stays.
    public var still: NSImage? { didSet { rested() } }
    public private(set) var playing = false
    /// Told when its first frame is there, and when it shows nothing that lives any more. An app that draws the still itself,
    /// behind this, takes it away meanwhile.
    public var lives: ((Bool) -> Void)?

    let stage: MomentStage
    let image = NSImageView()
    var frozen: NSImage?
    private(set) var order: (row: [String: Any], options: [String: Any], sound: Bool)?
    /// Counts what was asked of it, so that a late answer doesn't undo a newer wish.
    private(set) var asks = 0
    private var observer: NSObjectProtocol?

    public init(stage: MomentStage, still: NSImage? = nil) {
        self.stage = stage
        self.still = still
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        image.imageScaling = .scaleProportionallyUpOrDown
        image.image = still
        image.autoresizingMask = [.width, .height]
        addSubview(image)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// Plays the row in this box, from the start, as soon as the box can be seen. Asked again with a changed row,
    /// it swaps at once. False when the row or the options are not plain data.
    @discardableResult
    public func play(_ row: [String: Any], with options: [String: Any] = [:], sound: Bool = false) -> Bool {
        var plain = options
        plain["pieces"] = nil
        guard JSONSerialization.isValidJSONObject(row), JSONSerialization.isValidJSONObject(plain) else { return false }
        asks += 1
        order = (row, options, sound)
        watch(true)
        if stage.mac.visible(self) { stage.show(self) }
        return true
    }

    public func stop() {
        asks += 1
        order = nil
        watch(false)
        stage.quiet(self)
    }

    /// The moment came to its own end, or could not be played.
    func finished() {
        order = nil
        watch(false)
        rested()
    }

    func rested() {
        // An app with a still of its own needs no last frame in front of it.
        image.image = still ?? (keepsLast ? frozen : nil)
        if !playing { image.isHidden = false }
    }

    /// Nothing else would be there once it rests, so the last frame stays.
    var keepsLast: Bool { still == nil && lives == nil }

    func started() { playing = true }

    func stopped() {
        playing = false
        rested()
        lives?(false)
    }

    /// The first frame is there.
    func revealed() {
        image.isHidden = true
        lives?(true)
    }

    // MARK: - Only while it can be seen

    public override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// A box that had no size when it was asked can be seen once it has one.
    public override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        image.frame = bounds
        if order != nil, !playing { look() }
    }

    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if order != nil { watch(true) }
        look()
    }

    public override func viewDidHide() { super.viewDidHide(); look() }
    public override func viewDidUnhide() { super.viewDidUnhide(); look() }

    private func watch(_ on: Bool) {
        if let observer {
            NotificationCenter.default.removeObserver(observer)
            self.observer = nil
        }
        guard on, let window else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.look() }
        }
    }

    /// Hidden or gone: nothing runs. Seen again: what was asked plays again.
    func look() {
        let visible = stage.mac.visible(self)
        if !visible, playing {
            stage.rest(self)
        } else if visible, !playing, order != nil {
            stage.show(self)
        }
    }

    var watching: Bool { observer != nil }
}

/// The same in SwiftUI. It plays while `row` is given and plays again only when something in it changes.
public struct MomentPictureView: NSViewRepresentable {
    let stage: MomentStage
    let row: [String: Any]?
    let options: [String: Any]
    let sound: Bool
    let still: NSImage?
    let lives: ((Bool) -> Void)?

    public init(stage: MomentStage, row: [String: Any]?, with options: [String: Any] = [:], sound: Bool = false,
                still: NSImage? = nil, lives: ((Bool) -> Void)? = nil) {
        (self.stage, self.row, self.options, self.sound, self.still, self.lives) = (stage, row, options, sound, still, lives)
    }

    public final class Coordinator { var asked: NSDictionary? }

    public func makeCoordinator() -> Coordinator { Coordinator() }

    public func makeNSView(context: Context) -> MomentPictureBox { MomentPictureBox(stage: stage) }

    public func updateNSView(_ view: MomentPictureBox, context: Context) {
        if view.still !== still { view.still = still }
        // A view must not change others while it is being drawn or taken away.
        view.lives = lives.map { told in { on in DispatchQueue.main.async { told(on) } } }
        let asked = row.map { ["row": $0, "options": options, "sound": sound] as NSDictionary }
        guard asked != context.coordinator.asked else { return }
        context.coordinator.asked = asked
        if let row { view.play(row, with: options, sound: sound) } else { view.stop() }
    }

    public static func dismantleNSView(_ view: MomentPictureBox, coordinator: Coordinator) { view.stop() }
}

// MARK: - The one web view they share

extension MomentStage {
    /// Gives the web view to the picture asked last.
    func show(_ picture: MomentPictureBox) {
        nextPicture = picture
        // A picture with no still keeps its last frame, which has to be taken before the view moves away.
        if let holder = pictureHolder, freezing || (holder !== picture && holder.playing && holder.keepsLast) {
            freeze(holder) { [weak self] in self?.grant() }
        } else {
            grant()
        }
    }

    private func grant() {
        guard let picture = nextPicture, let order = picture.order, mac.visible(picture) else { return }
        nextPicture = nil
        if let holder = pictureHolder, holder !== picture {
            holder.stopped()
        }
        pictureHolder = picture

        let page = picturePage ?? newPage(size: picture.bounds.size)
        picturePage = page
        timers.cancel("warm-picture")
        hushPictures()
        let web = page.webView
        let moved = web.superview !== picture
        if moved {
            web.alphaValue = 0  // Until it has drawn, it still holds the other box's last frame.
            web.removeFromSuperview()
            picture.image.isHidden = false
            picture.addSubview(web)
        }
        let size = picture.bounds.size
        let resized = web.frame.size != size
        web.frame = CGRect(origin: .zero, size: size)
        web.autoresizingMask = [.width, .height]
        page.soundsAllowed = order.sound
        picture.started()
        care(page)

        var options = order.options
        if let handed = options["pieces"] as? [String: Any] { options["pieces"] = files.hand(handed) }
        let screen = picture.window?.screen?.frame.width ?? mac.screens().first?.frame.width ?? size.width
        options["scale"] = min(1, max(0.05, Double(size.width / screen)))
        // Nothing a picture does may count.
        options["test"] = true

        page.sent += 1
        let nth = page.sent
        let asks = picture.asks
        page.call("""
            window.moments.stop();
            const frames = () => new Promise(done => { setTimeout(done, 60); requestAnimationFrame(() => requestAnimationFrame(done)); });
            // The page learns its new size a little after the view has it.
            if (resized) {
              for (let i = 0; i < 20 && Math.abs(innerWidth - wide) > 1; i++) await new Promise(done => setTimeout(done, 5));
              await frames();
            }
            window.webkit.messageHandlers.moments.postMessage({c: '_heard', nth});
            await window.moments.play(row, options);
            await frames();
            return 1;
            """, ["resized": resized, "wide": Double(size.width), "nth": nth, "row": order.row, "options": options]
        ) { [weak self, weak page, weak picture] result in
            guard let self, let page, !page.dead, let picture, self.pictureHolder === picture, picture.asks == asks else { return }
            switch result {
            case .success:
                guard picture.playing else { return }
                web.alphaValue = 1
                picture.frozen = nil  // It showed an earlier row.
                picture.revealed()
            case .failure:
                self.rest(picture)
                picture.finished()
            }
        }
        settle()
    }

    /// Takes the last frame of what plays. Never waits long: a page that hangs must not hold the others up.
    private func freeze(_ picture: MomentPictureBox, then: @escaping () -> Void) {
        freezeWaiters.append(then)
        guard !freezing, let web = picturePage?.webView else { return }
        freezing = true
        let done: (NSImage?) -> Void = { [weak self, weak picture] frame in
            guard let self, self.freezing else { return }
            self.freezing = false
            self.timers.cancel("freeze")
            if let frame { picture?.frozen = frame }
            let waiters = self.freezeWaiters
            self.freezeWaiters = []
            waiters.forEach { $0() }
        }
        timers.after("freeze", 0.1) { done(nil) }
        web.takeSnapshot(with: nil) { frame, _ in done(frame) }
    }

    /// The picture was told to stop.
    func quiet(_ picture: MomentPictureBox) {
        if nextPicture === picture { nextPicture = nil }
        guard pictureHolder === picture, picture.playing else { return }
        guard picture.keepsLast, mac.visible(picture) else { return rest(picture) }
        let asks = picture.asks
        freeze(picture) { [weak self, weak picture] in
            if let self, let picture, picture.asks == asks { self.rest(picture) }
        }
    }

    /// Stops what plays in a picture and takes the web view out of it.
    func rest(_ picture: MomentPictureBox) {
        guard pictureHolder === picture else { return }
        hushPictures()
        if let page = picturePage {
            page.pinged = nil
            page.webView.removeFromSuperview()
            page.webView.alphaValue = 1
            askToStop(page, "window.moments.stop(); return 1")
        }
        picture.stopped()
        settle()
    }

    func hushPictures() {
        guard let page = picturePage else { return }
        for piece in page.sounds.keys { host.hush(page.global(piece)) }
        page.sounds = [:]
    }

    /// Everything, at once: what plays in a picture stops with the rest.
    func stopPictures() {
        nextPicture = nil
        guard let picture = pictureHolder else { return }
        if picture.playing { rest(picture) }
        picture.finished()
    }

    /// From the pictures' page only its end and, when asked for, its sound matter. A picture never changes anything.
    func receivePicture(_ page: Page, _ message: [String: Any]) {
        guard let c = message["c"] as? String else { return }
        let holder = pictureHolder
        switch c {
        case "ready": ready(page)
        case "_heard":
            page.heard = max(page.heard, (message["nth"] as? NSNumber)?.intValue ?? 0)
        case "rest":
            guard page.heard == page.sent, let holder, holder.playing else { return }
            rest(holder)
            holder.finished()
        case "sound":
            // Heard == sent: a late sound of the row before this one stays quiet.
            guard page.soundsAllowed, page.heard == page.sent, holder?.playing == true,
                  let asked = soundAsked(page, message) else { return }
            host.sound(asked)
        case "hush":
            guard let piece = (message["piece"] as? NSNumber)?.intValue, page.sounds.removeValue(forKey: piece) != nil else { return }
            host.hush(page.global(piece))
        case "say":
            guard page.soundsAllowed, page.heard == page.sent, holder?.playing == true,
                  let words = message["words"] as? String else { return }
            host.say(words, message["voice"] as? String, (message["loud"] as? NSNumber)?.doubleValue ?? 1)
        default:
            break
        }
    }

    /// The pictures' page hung or died. It is not tried again: the row may be what broke it.
    func lostPicturePage(_ page: Page) {
        for piece in page.sounds.keys { host.hush(page.global(piece)) }
        page.webView.removeFromSuperview()
        picturePage = nil
        freezing = false
        freezeWaiters = []
        timers.cancel("freeze")
        if let holder = pictureHolder, holder.playing {
            holder.stopped()
            holder.finished()
        }
        page.end()
        settle()
    }
}
