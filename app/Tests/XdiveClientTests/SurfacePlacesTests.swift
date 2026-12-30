import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

struct FakePlaces: SurfacePlaces {
    var screens: [CGDirectDisplayID: CGRect] = [7: CGRect(x: -1280, y: 0, width: 1280, height: 800)]
    var anyScreen: CGRect?
    var listed: [PlacedWindow] = []
    func frame(displayID: CGDirectDisplayID) -> CGRect? { screens[displayID] ?? anyScreen }
    func windows() -> [PlacedWindow] { listed }
}

@Suite struct SurfacePlacesTests {
    private let person = PlacedWindow(windowID: 1, pid: 100, appName: "Notes", title: "Mine", frame: CGRect(x: 0, y: 0, width: 1400, height: 900))
    private let mail = PlacedWindow(windowID: 2, pid: 200, appName: "Mail", title: "Inbox", frame: CGRect(x: -1280, y: 32, width: 640, height: 768))
    private let behind = PlacedWindow(windowID: 3, pid: 300, appName: "Safari", title: "", frame: CGRect(x: -1280, y: 32, width: 1000, height: 768))

    private func tile(displayID: CGDirectDisplayID? = nil, windowID: CGWindowID? = nil) -> SurfaceTile {
        let provider = displayID == nil ? "desktop_independent_window" : "virtual_display"
        return SurfaceTile(
            id: "t", actor: ActorSeen(id: "a", name: "Nova", voice: nil, working_on: nil, speaking: false), providerID: provider, locality: "local", title: "",
            displayID: displayID, windowID: windowID,
            feedState: ActorSurfaceFeedState(actorID: "a", providerID: provider, tierID: "live", status: .dormant),
            bounds: SurfaceCoordBounds(widthPt: 640, heightPt: 400)
        )
    }

    private func send(_ event: SurfaceInputEvent, to tile: SurfaceTile, _ windows: [PlacedWindow]) async throws -> RecordingPoster {
        let poster = RecordingPoster()
        let router = SurfaceInputRouter(poster: poster, places: FakePlaces(listed: windows)) { _ in .itsAlready }
        try await router.send(event, to: tile)
        return poster
    }

    @Test func aClickOnAnAIsDesktopLandsInTheWindowThereAndNeverOnThePersonsScreen() async throws {
        let click = SurfaceInputEvent(kind: .click, u: 0.25, v: 0.5)
        let sent = try await send(click, to: tile(displayID: 7), [person, mail, behind])
        #expect(sent.log.count == 2)
        #expect(sent.log.allSatisfy { $0.1 == .process(200) })
        #expect(sent.log.allSatisfy { $0.0.x == -960 && $0.0.y == 400 }, "the spot on that desktop, not on the person's screen")
    }

    @Test func aClickWhereNoAppIsGoesNowhere() async {
        let click = SurfaceInputEvent(kind: .click, u: 0.9, v: 0.5)
        await #expect(throws: SurfaceInputAccessError.nothingThere) { try await send(click, to: tile(displayID: 7), [person, mail]) }
        await #expect(throws: SurfaceInputAccessError.nothingThere) { try await send(click, to: tile(displayID: 8), [person, mail]) }
        await #expect(throws: SurfaceInputAccessError.nothingThere) { try await send(click, to: tile(windowID: 99), [person, mail]) }
    }

    @Test func aPinnedWindowGetsItsOwnClicksAndKeysGoToTheFrontWindow() async throws {
        let click = SurfaceInputEvent(kind: .click, u: 0.5, v: 0.5)
        let pinned = try await send(click, to: tile(windowID: 3), [person, mail, behind])
        #expect(pinned.log.allSatisfy { $0.1 == .process(300) && $0.0.x == -780 && $0.0.y == 416 })
        let typed = try await send(SurfaceInputEvent(kind: .text, text: "hi"), to: tile(displayID: 7), [person, mail, behind])
        #expect(typed.log.count == 1 && typed.log[0].1 == .process(200))
    }

    @Test func theMenuBarTheDockAndPolicyHiddenWindowsAreNotPlacesToClick() {
        func row(_ id: Int, pid: Int, layer: Int, alpha: Double = 1, app: String = "Notes") -> [String: Any] {
            [kCGWindowNumber as String: CGWindowID(id), kCGWindowOwnerPID as String: pid_t(pid), kCGWindowOwnerName as String: app,
             kCGWindowLayer as String: layer, kCGWindowAlpha as String: alpha,
             kCGWindowBounds as String: CGRect(x: 0, y: 0, width: 100, height: 100).dictionaryRepresentation]
        }
        let menu = Int(CGWindowLevelForKey(.popUpMenuWindow)), bar = Int(CGWindowLevelForKey(.mainMenuWindow)), dock = Int(CGWindowLevelForKey(.dockWindow))
        let rows = [
            row(1, pid: 5, layer: menu), row(2, pid: 5, layer: 0), row(3, pid: 6, layer: bar), row(4, pid: 7, layer: dock),
            row(5, pid: 42, layer: 0, app: "xDive"), row(6, pid: 5, layer: 0, alpha: 0),
        ]
        // Default policy hides xDive from guests, while allowing it for owner_ai.
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("surface-places-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = WindowPolicyStore(fileURL: tmp)
        let forGuest = ScreenPlaces.placed(rows, ownPID: 42, policy: store, actorScope: "guest")
        #expect(forGuest.map(\.windowID) == [1, 2])
        let forOwner = ScreenPlaces.placed(rows, ownPID: 42, policy: store, actorScope: "owner_ai")
        #expect(forOwner.map(\.windowID) == [1, 2, 5])
    }

    /// macOS puts a tiny window of the app's own beside the text cursor. Counted as a window, it made one new note look like two.
    @Test func theLittleHelperBesideTheTextCursorIsNotAWindow() {
        func row(_ id: Int, layer: CGWindowLevelKey = .normalWindow, width: Double, height: Double) -> [String: Any] {
            [kCGWindowNumber as String: CGWindowID(id), kCGWindowOwnerPID as String: pid_t(5), kCGWindowLayer as String: Int(CGWindowLevelForKey(layer)),
             kCGWindowBounds as String: CGRect(x: 0, y: 0, width: width, height: height).dictionaryRepresentation]
        }
        let seen = ScreenPlaces.placed([row(1, width: 52, height: 20), row(2, width: 53, height: 48), row(3, width: 600, height: 400),
                                        row(4, width: 300, height: 28), row(5, layer: .popUpMenuWindow, width: 50, height: 40)], ownPID: 42)
        #expect(seen.map(\.windowID) == [3, 4, 5])
    }
}
