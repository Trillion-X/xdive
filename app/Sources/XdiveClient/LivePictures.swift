import CoreVideo
import Foundation
import ShareLiveData
import XdiveCore

/// Brings pictures onto a live screen, as soon as the gate lets them through. Until then the last safe one stays.
///
/// Everything here runs on the gate's queue.
final class LivePictures {
    let screen: LiveScreen
    let gate: PictureGate
    /// A picture is on the board: the number of its look, and what it shows.
    var onApproved: ((PictureGate.Picture, [LiveArea]) -> Void)?
    var onShown: (UInt32, DisplayGeometry) -> Void = { _, _ in }

    /// The last one shown, and whether all of it was compared.
    private var last: (picture: PictureGate.Picture, cover: [LiveArea], at: Double, isDone: Bool)?
    /// When every part of the screen was compared last, not only where macOS said it changed. It misses some.
    private var comparedAll = -Double.infinity
    private var lost: UInt32 = 0

    init(_ screen: LiveScreen, gate: PictureGate) {
        (self.screen, self.gate) = (screen, gate)
        gate.lost = { [weak self] in self?.lose() }
        gate.pass = { [weak self] picture, cover in
            guard let self else { return false }
            self.onApproved?(picture, cover)
            self.put(picture, cover: cover, everywhere: self.gate.now() - self.comparedAll >= 1)
            return true
        }
    }

    func take(_ picture: PictureGate.Picture) { gate.take(picture) }

    /// A picture came that can't be used, so nobody knows what changed in it.
    func lose() { lost += 1 }

    /// The screen still looks as it did.
    func isStill(at nanoseconds: UInt64) {
        if gate.isEmpty { screen.stillTrue(at: nanoseconds) }
    }

    /// Now and then: once the screen is at rest, everything on it is compared one more time. And whoever may look only now sees
    /// it too, though nothing on it changes.
    func tick() {
        guard let l = last, gate.isEmpty, gate.now() - l.at >= 0.15, !l.isDone || !screen.isShown else { return }
        put(l.picture, cover: l.cover, everywhere: true)
    }

    /// Nobody looks any more. What comes next begins anew.
    func rest() {
        gate.rest()
        (last, comparedAll, lost) = (nil, -.infinity, 0)
        screen.rest(for: self)
    }

    private func put(_ picture: PictureGate.Picture, cover: [LiveArea], everywhere: Bool) {
        let isAll = everywhere || lost > 0 || picture.changed == nil
        let number = screen.show(picture.pixels, of: picture.area, app: gate.bound(), changed: isAll ? nil : picture.changed, cover: cover,
                                 shownAt: picture.shownAt, missed: lost, for: self)
        last = (picture, cover, gate.now(), isAll && number != nil)
        guard let number else { return }
        lost = 0
        if isAll { comparedAll = gate.now() }
        onShown(number, picture.area)
    }
}
