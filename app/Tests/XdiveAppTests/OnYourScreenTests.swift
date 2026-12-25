import AppKit
import CoreGraphics
import Testing
@testable import XdiveApp
@testable import XdiveClient

/// What you stick on your screen lands where you see it, and is yours.
@MainActor
@Suite struct OnYourScreenTests {
    private let screen = CGRect(x: 0, y: 25, width: 1600, height: 950), size = CGSize(width: 168, height: 168)

    @Test func aNewStickerLandsBesideTheWindowYouPickItIn() {
        let window = CGRect(x: 200, y: 100, width: 820, height: 640)
        let spot = AppState.spot(for: size, beside: window, on: screen, taken: [])
        #expect(!CGRect(origin: spot, size: size).intersects(window) && screen.contains(CGRect(origin: spot, size: size)))

        // No room on the right: on the left. No room on either side: still all on the screen.
        let right = CGRect(x: 760, y: 100, width: 820, height: 640)
        #expect(CGRect(origin: AppState.spot(for: size, beside: right, on: screen, taken: []), size: size).maxX < right.minX)
        #expect(screen.contains(CGRect(origin: AppState.spot(for: size, beside: screen, on: screen, taken: []), size: size)))
        #expect(screen.contains(CGRect(origin: AppState.spot(for: size, beside: nil, on: screen, taken: []), size: size)))
    }

    @Test func noTwoLandOnTheSameSpot() {
        let window = CGRect(x: 200, y: 100, width: 820, height: 640)
        var spots: [CGPoint] = []
        for _ in 0..<12 { spots.append(AppState.spot(for: size, beside: window, on: screen, taken: spots)) }
        #expect(Set(spots.map { "\($0)" }).count == spots.count, "\(spots)")
        #expect(spots.allSatisfy { screen.contains(CGRect(origin: $0, size: size)) })
    }

    @Test func yoursAreMadeUnderYourName() throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.tests.your-screen"))
        defer { store.removePersistentDomain(forName: "ai.xdive.tests.your-screen") }
        let state = AppState(store: store)
        state.activeProfileName = " Alex O'Neil "
        #expect(state.yourID == "actor:alex-o-neil" && state.overlay.things.yours()?.id == state.yourID)
        #expect(state.overlay.things.yours()?.name == state.activeProfileName, "your face is your profile's")
        state.activeProfileName = ""
        #expect(state.yourID == "actor:me")
    }
}
