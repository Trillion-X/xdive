import Carbon
import CoreVideo
import Foundation
import ScreenCaptureKit
import ShareLiveData
import XdiveCore

extension LiveArea {
    init(_ r: CGRect) { self.init(x: Int32(r.minX), y: Int32(r.minY), w: Int32(r.width), h: Int32(r.height)) }
    var rect: CGRect { CGRect(x: Int(x), y: Int(y), width: Int(w), height: Int(h)) }

    /// Where macOS says that a picture changed, in its pixels. Nil: it doesn't say.
    static func changed(_ info: [SCStreamFrameInfo: Any]?) -> [LiveArea]? {
        (info?[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0).map { LiveArea($0.integral) } }
    }
}

extension Mapping {
    /// Where on the screen a part of the picture is, in global points.
    func place(of part: CGRect) -> CGRect {
        let (x, y) = (display.widthPt / Double(shotW), display.heightPt / Double(shotH))
        return CGRect(x: display.x + part.minX * x, y: display.y + part.minY * y, width: part.width * x, height: part.height * y)
    }
}

/// Lets the pictures of a screen or a window through, each only once it is known what must not be seen in it: a password, or
/// anything outside the app a person shares. That question takes longer than a picture lasts, so it is asked beside the pictures,
/// about one picture at a time, and an answer serves for a moment. While there is none, nothing goes through: whoever looks goes
/// on seeing the last safe picture.
///
/// A screen at rest sends no more pictures, but what must not be seen on it may be known only a moment later. So the last one is
/// asked about once more then, and goes through again when something else has to be black in it.
///
/// Everything here runs on `queue`.
final class PictureGate {
    typealias Window = (x: Double, y: Double, w: Double, h: Double)

    struct Picture {
        var pixels: CVPixelBuffer
        var area: DisplayGeometry
        /// When the screen showed it, in nanoseconds on the computer's own clock.
        var shownAt: UInt64
        /// Where it may differ from the picture before it. Nil: nobody knows.
        var changed: [LiveArea]?
        var omniVisibility: OmniCapture.Visibility? = nil
    }

    /// What must not be seen now. `windows`: only what is in these may be.
    struct Answer {
        var found: SecureFieldMask.Found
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
    /// While a secret is typed or shown no answer serves for a later picture. It is asked at most this often, the more rarely the
    /// longer it takes.
    static let secretGap = 0.008...0.03
    /// How soon it is asked again after nothing could be shown.
    static let heldGap = 0.1
    /// The screen is at rest when no picture came for this long.
    var rests = 0.6

    let queue: DispatchQueue
    /// Who knows what has to be hidden.
    private let mask: SecureFieldMask
    var bound: () -> ProcessIdentity? = { nil }
    lazy var moment: () -> Moment = { [weak self] in
        Moment(front: Apps.frontmost?.processIdentifier, isSecret: IsSecureEventInputEnabled(), bound: self?.bound())
    }
    /// The question, for a picture that the screen showed then (in seconds on the computer's own clock). `changed`: where the
    /// screen changed since the question before, in global points. Nil: anywhere. It runs beside the queue.
    typealias Ask = (Moment, _ shown: Double, _ changed: [CGRect]?) -> Answer
    var ask: Ask
    /// What to cover, in global points, or nil while nothing may be shown.
    var fields: (SecureFieldMask.Found) -> [CGRect]?
    /// False: what was shared is gone, so nothing of it is shown any more.
    var mayShow: () -> Bool = { true }
    /// A picture that may be seen, once `cover` is black in it. False: nobody gets it.
    var pass: (Picture, _ cover: [LiveArea]) -> Bool = { _, _ in true }
    /// A picture that nobody will see, so nobody knows what changed in it.
    var lost: () -> Void = {}
    /// Takes a picture of how it looks now and brings it here, and says when that is over. By itself none comes while nothing changes.
    var getNewer: ((_ isOver: @escaping @Sendable () -> Void) -> Void)?
    /// How long one that comes by itself is waited for, how soon it is asked for once more, and when one that never came is given up. On a
    /// busy Mac one takes seconds. Asked for more meanwhile, dozens of whole pictures were in the making at once.
    static let newerAfter = 0.03, newerEvery = 0.1, newerAtMost = 5.0
    private var getsNewerSince: Double?
    var now: () -> Double = { ProcessInfo.processInfo.systemUptime }
    var beside = DispatchQueue(label: "ai.xdive.what-to-hide", qos: .userInteractive)

    /// The newest picture nobody asked about yet, and the one that is asked about.
    private var next: Picture?
    private var asked: Picture?
    /// One that nobody may see. Only what changed in it counts, for the one after it.
    private var dropped: Picture?
    private var waitsForNewer = false
    private var answer: (value: Answer, in: Moment, at: Double)?
    private var changed: [CGRect]?
    private var isAsking = false
    private var asksAgain = false
    private var notBefore = 0.0
    /// How long the last question took.
    private var took = 0.0
    /// So many pictures in a row were too old for what was found out about them.
    private var tooOld = 0
    /// When the screen showed the newest picture that came.
    private var newest: UInt64 = 0
    private var round = 0
    /// What went through last. Nobody got it when `cover` is nil.
    private var last: (picture: Picture, cover: [LiveArea]?, at: Double)?
    private var watchesRest = false
    /// So often something else had to be hidden than was known. An answer from before that counts for no picture.
    private var news = 0
    /// Who waits until nobody sees a picture any more that was let through before the last news.
    private var untold: [() -> Void] = []

    /// `isForPeople`: whoever covers something waits until none of them sees a picture from before that. Nobody waits for an AI's picture: none
    /// may come for minutes.
    init(queue: DispatchQueue, mask: SecureFieldMask = .shared, isForPeople: Bool = false, ask: @escaping Ask,
         fields: @escaping (SecureFieldMask.Found) -> [CGRect]?) {
        (self.queue, self.mask, self.ask, self.fields) = (queue, mask, ask, fields)
        mask.news(for: self) { [weak self] isHidden in
            guard let self, isForPeople else {
                self?.queue.async { self?.hideMore() }
                return isHidden()
            }
            self.queue.async { self.hideMore(isHidden) }
        }
    }

    deinit { mask.news(for: self, nil) }

    /// Every picture before this one went through.
    var isEmpty: Bool { next == nil && asked == nil && dropped == nil }

    func take(_ picture: Picture) {
        guard picture.shownAt >= newest else { return }  // one that was asked for took longer than the one that came by itself
        newest = picture.shownAt
        if dropped != nil { notBefore = 0 }
        (next, dropped) = ((next ?? dropped).map { Self.after($0, picture) } ?? picture, nil)
        changed = changed.flatMap { all in Self.changes(in: picture).map { all + $0 } }.flatMap { $0.count > 200 ? nil : $0 }
        go()
    }

    /// Nobody looks any more. What comes next begins anew.
    func rest() {
        round += 1
        (next, asked, dropped, last, answer, changed, newest) = (nil, nil, nil, nil, nil, nil, 0)
        (isAsking, asksAgain, watchesRest, waitsForNewer, notBefore) = (false, false, false, false, 0)
        untold = []  // the last picture may stand where it went, so nobody hears that it is hidden
    }

    private func go() {
        guard asked == nil, let picture = next else { return }
        let moment = moment(), t = now(), isOpen = !moment.isSecret && answer.map { Self.serves($0.value.found, for: picture) } ?? true
        if let answer, isOpen, answer.in == moment, t - answer.at < Self.lasts {
            next = nil
            if !show(picture, answer.value) { hold(picture) } else if t - answer.at >= Self.renews { find(moment, t) }
            return go()
        }
        guard !isAsking else { return }  // what is asked now may do for this one too
        guard t >= notBefore else { return later(notBefore - t) { [weak self] in self?.go() } }
        if !isOpen { notBefore = t + min(max(Self.secretGap.lowerBound, 3 * took), Self.secretGap.upperBound) }
        next = nil
        asked = picture
        find(moment, t)
    }

    private func find(_ moment: Moment, _ t: Double) {
        guard !isAsking else { return }
        isAsking = true
        let round = round, news = news, ask = ask, places = changed, shown = (asked ?? last?.picture).map { Double($0.shownAt) / 1e9 } ?? t
        changed = []
        beside.async { [weak self, queue] in
            let value = ask(moment, shown, places)
            queue.async {
                guard let self, self.round == round else { return }
                self.isAsking = false
                guard self.news == news else {  // asked before anybody knew of what has to be hidden now
                    (self.asksAgain, self.changed) = (false, nil)
                    return self.find(self.moment(), self.now())
                }
                self.answer = (value, moment, t)
                self.took = self.now() - t
                if let picture = self.asked {
                    self.asked = nil
                    // Only a newer one may be seen then. Where nobody can take one, this one is, when none came (nothing moved since), or the
                    // fourth in a row.
                    self.tooOld = value.found.isTooOld && (self.getNewer != nil || self.next != nil && self.tooOld < 3) ? self.tooOld + 1 : 0
                    if self.tooOld == 0 {
                        if !self.show(picture, value) { self.hold(picture) }
                    } else if let next = self.next {
                        (self.next, self.notBefore) = (Self.after(picture, next), 0)
                    } else {
                        self.dropped = picture
                        if !self.waitsForNewer { self.wait(Self.newerAfter) }
                    }
                } else if self.next == nil {
                    self.mend(value)
                }
                self.go()
                if self.asksAgain { self.askAgain() }
            }
        }
    }

    /// For a newer picture than the one that was dropped.
    private func wait(_ seconds: Double) {
        waitsForNewer = true
        later(seconds) { [weak self] in
            guard let self else { return }
            self.waitsForNewer = false
            guard self.dropped != nil else { return }
            let asked = self.now()
            if self.getsNewerSince.map({ asked - $0 >= Self.newerAtMost }) ?? true, let getNewer = self.getNewer {
                self.getsNewerSince = asked
                getNewer { [weak self, queue = self.queue] in
                    queue.async { if self?.getsNewerSince == asked { self?.getsNewerSince = nil } }
                }
            }
            self.wait(Self.newerEvery)
        }
    }

    /// Whether something found out before may still be true for this picture.
    private static func serves(_ found: SecureFieldMask.Found, for picture: Picture) -> Bool {
        guard !found.servesOnce else { return false }
        guard !found.hidden.isEmpty else { return true }
        guard let changed = picture.changed, let hidden = covers(fields: found.hidden, windows: nil, on: picture) else { return false }
        return !hidden.contains { place in changed.contains { $0.rect.intersects(place.rect) } }
    }

    /// It waits, with whatever came meanwhile, until something may be shown again.
    private func hold(_ picture: Picture) {
        answer = nil
        next = next.map { Self.after(picture, $0) } ?? picture
        notBefore = now() + Self.heldGap
    }

    private func later(_ seconds: Double, _ what: @escaping () -> Void) {
        let round = round
        queue.asyncAfter(deadline: .now() + seconds) { [weak self] in
            if self?.round == round { what() }
        }
    }

    /// False: nothing may be shown now.
    private func show(_ picture: Picture, _ answer: Answer) -> Bool {
        guard mayShow(), let fields = fields(answer.found) else { return false }
        if let cover = Self.covers(fields: fields, windows: answer.windows, on: picture) {
            last = (picture, pass(picture, cover) ? cover : nil, now())
            tellHidden()
            watchRest()
        } else {
            last = nil
            lost()  // the shared app has no window there now
        }
        return true
    }

    /// What went through last goes through once more, when something else must be black in it by now.
    private func mend(_ answer: Answer) {
        guard let l = last, mayShow(), case .mask(let fields) = answer.found.verdict, let cover = Self.covers(fields: fields, windows: answer.windows, on: l.picture) else { return }
        if l.cover?.elementsEqual(cover, by: { $0.x == $1.x && $0.y == $1.y && $0.w == $1.w && $0.h == $1.h }) != true {
            var again = l.picture
            again.changed = nil
            last = (l.picture, pass(again, cover) ? cover : nil, l.at)
        }
        guard !untold.isEmpty else { return }
        guard answer.found.isTooOld, getNewer != nil else { return tellHidden() }
        // Nobody can say where it was in this picture. So a newer one is taken, and only that one counts.
        guard dropped == nil else { return }
        dropped = l.picture
        if !waitsForNewer { wait(Self.newerAfter) }
    }

    /// Something else has to be hidden than was known, so what was found out before counts no more. `isHidden`: whoever looks sees no picture
    /// any more that was let through before now.
    func hideMore(_ isHidden: @escaping () -> Void = {}) {
        (answer, news) = (nil, news + 1)
        guard last != nil else { return isHidden() }
        untold.append(isHidden)
        askAgain()
    }

    private func tellHidden() {
        guard last?.cover != nil else { return }  // the one from before is still there
        let all = untold
        untold = []
        for tell in all { tell() }
    }

    /// The question about what went through last, once more: the screen rests, or somebody knows more by now.
    func askAgain() {
        asksAgain = isAsking
        guard last != nil, !isAsking else { return }
        find(moment(), now())
    }

    private func watchRest() {
        guard !watchesRest, let last else { return }
        watchesRest = true
        later(max(0.01, last.at + rests - now())) { [weak self] in
            guard let self else { return }
            self.watchesRest = false
            if let last = self.last, self.now() - last.at < rests { self.watchRest() } else { self.askAgain() }
        }
    }

    /// The newer of two pictures, with what changed in either.
    private static func after(_ older: Picture, _ newer: Picture) -> Picture {
        var both = newer
        both.changed = older.changed.flatMap { a in newer.changed.map { a + $0 } }
        return both
    }

    /// Where a picture differs from the one before it, in global points.
    private static func changes(in picture: Picture) -> [CGRect]? {
        let on = Mapping(shotW: CVPixelBufferGetWidth(picture.pixels), shotH: CVPixelBufferGetHeight(picture.pixels), display: picture.area)
        return picture.changed?.map { on.place(of: $0.rect) }
    }

    private static func covers(fields: [CGRect], windows: [Window]?, on picture: Picture) -> [LiveArea]? {
        covers(fields: fields, windows: windows, width: CVPixelBufferGetWidth(picture.pixels), height: CVPixelBufferGetHeight(picture.pixels), area: picture.area)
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
        return black.map(LiveArea.init)
    }

    /// `rect` without `hole`, as up to four parts.
    static func outside(_ rect: CGRect, _ hole: CGRect) -> [CGRect] {
        let h = rect.intersection(hole)
        guard !h.isNull, !h.isEmpty else { return [rect] }
        return [CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: h.minY - rect.minY),
                CGRect(x: rect.minX, y: h.maxY, width: rect.width, height: rect.maxY - h.maxY),
                CGRect(x: rect.minX, y: h.minY, width: h.minX - rect.minX, height: h.height),
                CGRect(x: h.maxX, y: h.minY, width: rect.maxX - h.maxX, height: h.height)].filter { $0.width > 0 && $0.height > 0 }
    }
}
