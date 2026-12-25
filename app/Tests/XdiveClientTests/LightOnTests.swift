import CoreGraphics
import Foundation
@testable import ScreenLookMacChrome
import Testing
@testable import XdiveClient

/// The light on one thing: all of the thing is clear, everything round it goes dark softly, and it glides.
@MainActor struct LightOnTests {
    private let look: LightOnLook = MacLook.current.rows()
    private let window = LitThing(CGRect(x: 900, y: 120, width: 400, height: 300), corner: 16), screen = CGRect(x: 0, y: 0, width: 1470, height: 956)

    private func pass(_ light: inout LightOnMotion, _ things: [LitThing]?, frames: Int = 240) { for _ in 0..<frames { light.go(to: things, by: 1 / 60) } }
    private func resting(on things: [LitThing], isCalm: Bool = false) -> LightOnMotion {
        var light = LightOnMotion(look, isCalm: isCalm)
        pass(&light, things)
        return light
    }

    @Test func allOfTheThingIsClearAndNothingBesideIt() {
        let now = resting(on: [window]).now, frame = window.frame
        func dark(_ x: Double, _ y: Double) -> Double { now.dark(at: CGPoint(x: x, y: y), look) }
        for (x, y) in [(901, 270), (1299, 270), (1100, 121), (1100, 419), (906, 126), (1294, 414), (1100, 270)] { #expect(dark(Double(x), Double(y)) < 0.01, "nothing of it is left dark: \(x), \(y)") }
        #expect(dark(900, 120) > 0.02, "its corners are as round as it is")
        for far in [look.edge + 1, look.edge * 2, 700] { #expect(dark(frame.minX - far, 270) > 0.99) }
        // From its edge outwards it only gets darker, and nowhere is there a line.
        let out = stride(from: 0, through: look.edge, by: 1).map { dark(frame.minX - $0, 270) }
        #expect(zip(out, out.dropFirst()).allSatisfy { $1 >= $0 && $1 - $0 < 0.06 }, "\(out)")
        #expect(look.edge >= 60, "the edge is wide")
    }

    @Test func whatIsDrawnIsWhatTheLightSays() throws {
        let now = resting(on: [window]).now, step = 4.0, falls = (0...256).map { look.fall(Double($0) / 256 * look.edge) }
        let mask = try #require(now.darks(of: screen, step: step, look, falls).mask { $0 }), bytes = try #require(mask.dataProvider?.data as Data?)
        let (across, down) = (screen.width / Double(mask.width), screen.height / Double(mask.height))
        for row in stride(from: 0, to: mask.height, by: 7) {
            for column in stride(from: 0, to: mask.width, by: 7) {
                let at = CGPoint(x: (Double(column) + 0.5) * across, y: (Double(row) + 0.5) * down)
                #expect(abs(Double(bytes[(row * mask.width + column) * 4 + 3]) / 255 - now.dark(at: at, look)) < 0.02, "\(at)")
            }
        }
    }

    /// A line of the window behind it stood sharp in the dark, up to fifty points away.
    @Test func whatIsBesideItIsSoftBeforeItIsDark() {
        for far in stride(from: 0, through: look.edge, by: 0.5) {
            let dark = look.fall(far), soft = look.soft(at: dark)
            #expect(abs(look.soft * soft + (1 - look.soft) * look.shade(at: dark) - dark) < 1e-9, "the two together are as dark as the light says, \(far) points from it")
            if far >= 12 { #expect(soft == 1, "\(far) points from it nothing is sharp") }
        }
        #expect(look.soft(at: 0) == 0 && look.shade(at: 0) == 0 && look.shade(at: 1) == 1)
    }

    @Test func itGlidesAndTakesTheNextShapeOnTheWayAlsoWhenItIsSentElsewhere() {
        let icon = LitThing(CGRect(x: 1180, y: 5, width: 30, height: 24), corner: 5), card = LitThing(CGRect(x: 200, y: 600, width: 260, height: 90), corner: 20)
        var light = resting(on: [window]), before = light.now.lit[0], steps: [Double] = []
        for frame in 0..<200 {
            light.go(to: [frame < 9 ? icon : card], by: 1 / 60)
            let now = light.now.lit
            #expect(now.count == 1 && now[0].share > 0.99, "one light, all the way")
            steps.append(hypot(now[0].frame.midX - before.frame.midX, now[0].frame.midY - before.frame.midY))
            before = now[0]
        }
        #expect(zip(steps, steps.dropFirst()).allSatisfy { abs($1 - $0) < 25 }, "no jump and no jerk: \(steps.prefix(30))")
        #expect(abs(before.frame.width - 260) < 0.5 && abs(before.corner - 20) < 0.5 && light.isStill)
    }

    @Test func fromDayItClosesInAndNothingIsLeftOfItAtTheEnd() {
        var light = LightOnMotion(look, isCalm: false)
        #expect(light.isGone)
        light.go(to: [window], by: 1 / 60)
        #expect(light.now.share < 0.2 && light.now.lit[0].frame.width > window.frame.width + look.edge)
        pass(&light, [window])
        pass(&light, nil, frames: 60)
        #expect(light.isGone && light.now.lit.isEmpty && light.now.dark(at: .zero, look) == 0)
        pass(&light, [])
        #expect(light.now.dark(at: CGPoint(x: 1100, y: 270), look) > 0.99, "dark, and nothing is lit")
    }

    @Test func eachOfSeveralStaysWithItsThing() {
        let other = LitThing(CGRect(x: 100, y: 500, width: 300, height: 200), corner: 16)
        var light = resting(on: [window, other]), moved = other
        moved.frame.origin.x += 40
        light.go(to: [window, moved], by: 1 / 60)
        #expect(light.now.lit.count == 2 && light.now.lit.allSatisfy { $0.share > 0.99 }, "it goes along with what is moved")
        light.go(to: [moved], by: 1 / 60)
        #expect(light.now.lit.map { $0.share > 0.99 } == [false, true], "of the one that closed only its own light goes")
        pass(&light, [moved])
        #expect(light.now.lit.count == 1 && abs(light.now.lit[0].frame.minX - moved.frame.minX) < 0.5)
    }

    @Test func withReduceMotionItGoesOutHereAndComesOnThere() {
        let icon = LitThing(CGRect(x: 1180, y: 5, width: 30, height: 24), corner: 5)
        var light = resting(on: [window], isCalm: true)
        for _ in 0..<90 {
            light.go(to: [icon], by: 1 / 60)
            #expect(light.now.lit.allSatisfy { [window.frame, icon.frame].contains($0.frame) })
        }
        #expect(light.now.lit.map(\.frame) == [icon.frame])
    }
}
