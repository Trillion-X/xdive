import CoreGraphics
import Foundation
import Testing
import XdiveCore

@Suite struct StepBackTests {
    private struct Dice: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return state ^ (state >> 29)
        }
    }

    private static let numbers = RoomPlan.Numbers(edge: 40, gap: 28, words: 34, alone: 0.6, together: 0.42, least: 150, most: 0.7)
    private static let laptop = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    // MARK: The keys

    @Test func holdingPeeksAndAShortPressStays() {
        var key = StepBackKey(settles: 0.14, peeks: 0.6)
        #expect(key.press(now: 10) == .ready && key.press(now: 10.01) == nil)
        #expect(key.wait(now: 10.05) == nil && key.wait(now: 10.15) == .back && key.wait(now: 10.2) == nil)
        #expect(key.letGo(now: 12) == .home, "you held it to have a look")
        #expect(key.press(now: 20) == .ready)
        #expect(key.letGo(now: 20.08) == .back, "a short press goes there at once")
        #expect(key.press(now: 25) == .home && key.letGo(now: 25.1) == nil, "and the next one home")
        #expect(key.press(now: 30) == .ready && key.wait(now: 30.2) == .back)
        #expect(key.letGo(now: 30.4) == nil, "held a moment longer is still a short press")
        #expect(key.press(now: 31) == .home)
    }

    @Test func aShortcutOfAnotherProgramIsNotThis() {
        var key = StepBackKey(settles: 0.14, peeks: 0.6)
        _ = key.press(now: 1)
        #expect(key.other() == .forget && key.wait(now: 2) == nil && key.letGo(now: 2) == nil, "⌃⌥⌘→ moves a window")
        _ = key.press(now: 3)
        _ = key.wait(now: 3.2)
        #expect(key.other() == .home, "also when it comes late")
        key.went(home: false)  // a click brought you there
        #expect(key.other() == nil, "there you may type")
        #expect(key.press(now: 9) == .home)
        _ = key.press(now: 10)
        _ = key.letGo(now: 10.05)
        key.went(home: true)  // Escape
        #expect(key.press(now: 11) == .ready)
    }

    // MARK: The room

    private func overlap(_ rects: [CGRect]) -> Bool {
        rects.indices.contains { a in rects[(a + 1)...].contains { $0.insetBy(dx: 0.5, dy: 0.5).intersects(rects[a].insetBy(dx: 0.5, dy: 0.5)) } }
    }

    @Test func aloneYourScreenStandsInTheMiddle() throws {
        let plan = RoomPlan(room: Self.laptop.size, mine: [Self.laptop], others: [], Self.numbers), mine = try #require(plan.mine.first)
        #expect(abs(mine.midX - 864) < 0.5 && abs(mine.width - (1728 - 80) * 0.6) < 0.5 && plan.others.isEmpty && plan.more == 0)
        #expect(abs(mine.width / mine.height - 1728.0 / 1117) < 0.0001)
    }

    @Test func everybodyHasAPlaceAndNobodyStandsInFrontOfAnother() {
        var dice = Dice(state: 5)
        for round in 0 ..< 4000 {
            let room = CGSize(width: .random(in: 900 ... 6000, using: &dice), height: .random(in: 600 ... 3400, using: &dice))
            // Up to 12 screens side by side and above each other, up to 300 others in every shape.
            var mine: [CGRect] = [], x: CGFloat = 0
            for _ in 0 ..< Int.random(in: 1 ... 12, using: &dice) {
                let size = CGSize(width: .random(in: 700 ... 6000, using: &dice), height: .random(in: 700 ... 3400, using: &dice))
                mine.append(CGRect(x: x, y: .random(in: -900 ... 900, using: &dice), width: size.width, height: size.height))
                x += size.width
            }
            let others = (0 ..< Int.random(in: 0 ... (round % 7 == 0 ? 300 : 9), using: &dice)).map { _ in CGFloat.random(in: 0.3 ... 3.6, using: &dice) }
            let plan = RoomPlan(room: room, mine: mine, others: others, Self.numbers), all = plan.mine + plan.others
            #expect(plan.mine.count == mine.count && plan.others.count + plan.more == others.count && plan.order.count == plan.others.count)
            #expect(all.allSatisfy { CGRect(origin: .zero, size: room).insetBy(dx: -0.5, dy: -0.5).contains($0) }, "\(round): somebody stands outside")
            #expect(!overlap(all), "\(round): two stand in the same place")
            for (place, which) in zip(plan.others, plan.order) { #expect(abs(place.width / place.height - others[which]) < 0.01) }
            #expect(plan == RoomPlan(room: room, mine: mine, others: others, Self.numbers))
        }
    }

    @Test func theFirstOnesStandNextToYou() throws {
        let plan = RoomPlan(room: Self.laptop.size, mine: [Self.laptop], others: Array(repeating: 1.6, count: 5), Self.numbers), mine = try #require(plan.mine.first)
        #expect(plan.more == 0 && Set(plan.order) == [0, 1, 2, 3, 4])
        let first = try #require(plan.order.firstIndex(of: 0)), second = try #require(plan.order.firstIndex(of: 1))
        #expect(plan.others[first].minX > mine.maxX && plan.others[second].maxX < mine.minX, "one at each side")
        #expect(plan.others.allSatisfy { $0.width < mine.width }, "yours is the biggest")
    }

    @Test func noRoomIsNoCrash() {
        for room in [CGSize.zero, CGSize(width: 40, height: 40), CGSize(width: 200, height: 5000)] {
            let plan = RoomPlan(room: room, mine: [Self.laptop], others: [1.6, .nan, 0, .infinity], Self.numbers)
            #expect(plan.others.count + plan.more == 4)
        }
        #expect(RoomPlan(room: Self.laptop.size, mine: [], others: [1.6], Self.numbers).more == 1)
    }

    // MARK: The camera

    @Test func atHomeYourScreenFillsWhatYouSeeToThePixel() throws {
        for others in [0, 1, 8] {
            let plan = RoomPlan(room: Self.laptop.size, mine: [Self.laptop], others: Array(repeating: 1.6, count: others), Self.numbers), mine = try #require(plan.mine.first)
            let seen = RoomCamera(on: mine, within: Self.laptop).sees(mine)
            #expect(abs(seen.minX) < 0.01 && abs(seen.minY) < 0.01 && abs(seen.width - 1728) < 0.01 && abs(seen.height - 1117) < 0.01)
        }
        #expect(RoomCamera().sees(Self.laptop) == Self.laptop)
        let door = CGRect(x: 100, y: 100, width: 100, height: 200), camera = RoomCamera(on: door, within: Self.laptop.insetBy(dx: 40, dy: 50)), tall = camera.sees(door)
        #expect(abs(tall.height - 1017) < 0.01 && abs(tall.midX - 864) < 0.01 && abs(tall.minY - 50) < 0.01, "another shape is seen whole, in the middle of what is left")
        let handle = camera.finds(CGPoint(x: tall.maxX, y: tall.midY))
        #expect(abs(handle.x - 200) < 0.01 && abs(handle.y - 200) < 0.01, "and what you point at is what you see")
    }
}
