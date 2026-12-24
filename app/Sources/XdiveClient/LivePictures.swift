import Carbon
import CoreVideo
import Foundation
import ShareLiveData
import XdiveCore

/// Brings pictures onto a live screen, each only once it is known what must not be seen in it: a password, or anything
/// outside the app a person shares. That question takes longer than a picture lasts, so it is asked beside the pictures, about
/// one picture at a time, and an answer serves for a moment. Until there is an answer the last safe picture stays.
///
/// Everything here runs on `queue`.
final class LivePictures {
    typealias Window = (x: Double, y: Double, w: Double, h: Double)

    struct Picture {
        var pixels: CVPixelBuffer
        var area: DisplayGeometry
        /// When the screen showed it, in nanoseconds on the computer's own clock.
        var shownAt: UInt64
        /// Where it may differ from the picture before it. Nil: nobody knows.
        var changed: [LiveArea]?
    }

    /// What must not be seen now. `windows`: only what is in these may be.
    struct Answer {
        var verdict: SecureFieldMask.Verdict
        var windows: [Window]?
    }

    /// What an answer depends on. When it is different, the answer is void at once.
    struct Moment: Equatable {
        /// The app in front.
        var front: pid_t?
        /// Some program takes a password or another secret right now.
        var isSecret: Bool
        /// The shared app, when only one is shared.
        var bound: ProcessIdentity?
    }

    /// How long an answer stays right while the moment is the same, and when the next one is asked for, so that no picture has to
    /// wait for it.
    static let lasts = 0.1
    static let renews = 0.07
    /// While a secret is typed no answer serves for a later picture. This often it is asked at most.
    static let secretGap = 0.03
    /// How soon it is asked again after nothing could be shown.
    static let heldGap = 0.1

    let screen: LiveScreen
    let queue: DispatchQueue
    var bound: () -> ProcessIdentity? = { nil }
    lazy var moment: () -> Moment = { [weak self] in
        Moment(front: Apps.frontmost?.processIdentifier, isSecret: IsSecureEventInputEnabled(), bound: self?.bound())
    }
    /// The question. It runs beside the queue.
    var ask: (Moment) -> Answer
    /// The password fields of an answer, or nil while nothing may be shown.
    var fields: (SecureFieldMask.Verdict) -> [CGRect]?
    /// False: what was shared is gone, so nothing of it is shown any more.
    var mayShow: () -> Bool = { true }
    /// A picture is on the board: the number of its look, and what it shows.
    var onShown: (UInt32, DisplayGeometry) -> Void = { _, _ in }
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var beside = DispatchQueue(label: "ai.xdive.what-to-hide", qos: .userInteractive)

    /// The newest picture nobody asked about yet, the one that is asked about, and the last one shown, with whether all of it was
    /// compared.
    private var next: Picture?
    private var asked: Picture?
    private var last: (picture: Picture, cover: [LiveArea], at: Double, isDone: Bool)?
    private var answer: (value: Answer, in: Moment, at: Double)?
    private var isAsking = false
    private var notBefore = 0.0
    /// When every part of the screen was compared last, not only where macOS said it changed. It misses some.
    private var comparedAll = -Double.infinity
    private var lost: UInt32 = 0
    private var round = 0

    init(_ screen: LiveScreen, queue: DispatchQueue, ask: @escaping (Moment) -> Answer, fields: @escaping (SecureFieldMask.Verdict) -> [CGRect]?) {
        self.screen = screen
        self.queue = queue
        self.ask = ask
        self.fields = fields
    }

    func take(_ picture: Picture) {
        next = next.map { Self.after($0, picture) } ?? picture
        if lost > 0 { next?.changed = nil }
        go()
    }

    /// A picture came that can't be used, so nobody knows what changed in it.
    func lose() { lost += 1 }

    /// The screen still looks as it did.
    func isStill(at nanoseconds: UInt64) {
        if next == nil, asked == nil { screen.stillTrue(at: nanoseconds) }
    }

    /// Now and then: once the screen is at rest, everything on it is compared one more time. And whoever may look only now sees
    /// it too, though nothing on it changes.
    func tick() {
        guard let l = last, next == nil, asked == nil, now() - l.at >= 0.15, !l.isDone || !screen.isShown else { return }
        put(l.picture, cover: l.cover, everywhere: true)
    }

    /// Nobody looks any more. What comes next begins anew.
    func rest() {
        round += 1
        (next, asked, last, answer, isAsking) = (nil, nil, nil, nil, false)
        (notBefore, comparedAll, lost) = (0, -.infinity, 0)
        screen.rest(for: self)
    }

    private func go() {
        guard asked == nil, let picture = next else { return }
        let moment = moment(), t = now()
        if let answer, !moment.isSecret, answer.in == moment, t - answer.at < Self.lasts {
            next = nil
            if !show(picture, answer.value) { hold(picture) } else if t - answer.at >= Self.renews { find(moment, t) }
            return go()
        }
        guard !isAsking else { return }  // what is asked now may do for this one too
        guard t >= notBefore else { return later(notBefore - t) }
        if moment.isSecret { notBefore = t + Self.secretGap }
        next = nil
        asked = picture
        find(moment, t)
    }

    private func find(_ moment: Moment, _ t: Double) {
        guard !isAsking else { return }
        isAsking = true
        let round = round, ask = ask
        beside.async { [weak self, queue] in
            let value = ask(moment)
            queue.async {
                guard let self, self.round == round else { return }
                self.isAsking = false
                self.answer = (value, moment, t)
                if let picture = self.asked {
                    self.asked = nil
                    if !self.show(picture, value) { self.hold(picture) }
                }
                self.go()
            }
        }
    }

    /// It waits, with whatever came meanwhile, until something may be shown again.
    private func hold(_ picture: Picture) {
        answer = nil
        next = next.map { Self.after(picture, $0) } ?? picture
        notBefore = now() + Self.heldGap
    }

    private func later(_ seconds: Double) {
        let round = round
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if let self, self.round == round { self.go() }
        }
    }

    /// False: nothing may be shown now.
    @discardableResult private func show(_ picture: Picture, _ answer: Answer) -> Bool {
        guard mayShow(), let fields = fields(answer.verdict) else { return false }
        let (w, h) = (CVPixelBufferGetWidth(picture.pixels), CVPixelBufferGetHeight(picture.pixels))
        guard let cover = Self.covers(fields: fields, windows: answer.windows, width: w, height: h, area: picture.area) else {
            lose()  // the shared app has no window there now
            return true
        }
        put(picture, cover: cover, everywhere: now() - comparedAll >= 1)
        return true
    }

    private func put(_ picture: Picture, cover: [LiveArea], everywhere: Bool) {
        let isAll = everywhere || picture.changed == nil
        let number = screen.show(picture.pixels, of: picture.area, changed: isAll ? nil : picture.changed, cover: cover,
                                 shownAt: picture.shownAt, missed: lost, for: self)
        last = (picture, cover, now(), isAll && number != nil)
        guard let number else { return }
        lost = 0
        if isAll { comparedAll = now() }
        onShown(number, picture.area)
    }

    /// The newer of two pictures, with what changed in either.
    private static func after(_ older: Picture, _ newer: Picture) -> Picture {
        var both = newer
        both.changed = older.changed.flatMap { a in newer.changed.map { a + $0 } }
        return both
    }

    /// What has to be black in a picture of `area`, in its pixels: `fields` (global points, a little larger than they are) and,
    /// with `windows`, everything outside them. Nil: none of these windows is in it, so there is nothing to show.
    static func covers(fields: [CGRect], windows: [Window]? = nil, width: Int, height: Int, area: DisplayGeometry) -> [LiveArea]? {
        let whole = CGRect(x: 0, y: 0, width: width, height: height)
        var black: [CGRect] = []
        if let windows {
            let seen = CaptureSource.maskRects(windows: windows, mapping: Mapping(shotW: width, shotH: height, display: area))
            guard !seen.isEmpty else { return nil }
            black = seen.reduce([whole]) { rest, r in rest.flatMap { outside($0, CGRect(x: r[0], y: r[1], width: r[2], height: r[3])) } }
        }
        let (sx, sy) = (Double(width) / max(area.widthPt, 1), Double(height) / max(area.heightPt, 1))
        for f in fields where [f.minX, f.minY, f.width, f.height].allSatisfy(\.isFinite) && f.width > 0 && f.height > 0 {
            let r = CGRect(x: (Double(f.minX) - area.x) * sx, y: (Double(f.minY) - area.y) * sy, width: Double(f.width) * sx, height: Double(f.height) * sy)
            let on = r.insetBy(dx: -3 * sx, dy: -3 * sy).integral.intersection(whole)
            if !on.isNull, !on.isEmpty { black.append(on) }
        }
        return black.map { LiveArea(x: Int32($0.minX), y: Int32($0.minY), w: Int32($0.width), h: Int32($0.height)) }
    }

    /// `rect` without `hole`, as up to four parts.
    private static func outside(_ rect: CGRect, _ hole: CGRect) -> [CGRect] {
        let h = rect.intersection(hole)
        guard !h.isNull, !h.isEmpty else { return [rect] }
        return [CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: h.minY - rect.minY),
                CGRect(x: rect.minX, y: h.maxY, width: rect.width, height: rect.maxY - h.maxY),
                CGRect(x: rect.minX, y: h.minY, width: h.minX - rect.minX, height: h.height),
                CGRect(x: h.maxX, y: h.minY, width: rect.maxX - h.maxX, height: h.height)].filter { $0.width > 0 && $0.height > 0 }
    }
}
