import CoreGraphics
import Foundation
import Testing
import XdiveCore
@testable import XdiveClient

/// An AI's hands on its own desktop, while the person may use the same app.
@Suite struct DesktopHandsTests {
    private let mail = PlacedWindow(windowID: 2, pid: 999_902, appName: "Mail", title: "", frame: CGRect(x: -1280, y: 1149, width: 1280, height: 768))
    private let mapping = Mapping(shotW: 1280, shotH: 800, display: DisplayGeometry(id: 7, x: -1280, y: 1117, widthPt: 1280, heightPt: 800, scale: 1))

    private final class Log: @unchecked Sendable { var said: [String] = [] }

    private func hands(front: pid_t, pause: Double) -> (Executor, RecordingPoster, Log) {
        let poster = RecordingPoster(), log = Log()
        let executor = Executor(mode: .background, poster: poster)
        let window = mail
        executor.preferAX = false
        executor.desktop = { [window] }
        executor.frontmostPID = { front }
        executor.personPause = { pause }
        executor.borrowKeys = { _ in
            log.said.append("take")
            return { log.said.append("back after \(poster.log.count)") }
        }
        return (executor, poster, log)
    }

    @Test func itTakesTheKeysForItsWindowAndGivesThemBackAfterItActed() {
        let (executor, poster, log) = hands(front: 1, pause: 0)
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
        #expect(poster.log.allSatisfy { $0.1 == .process(mail.pid) } && !poster.log.isEmpty)
        #expect(log.said == ["take", "back after \(poster.log.count)"], "the person is in another app, so nothing waits")
    }

    /// The person stepped back to look at everybody: a real click would land on what they look at.
    @Test func aRealClickWaitsUntilThePersonIsHomeAgain() {
        let screen = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1), left = CGRect(x: 0, y: 0, width: 500, height: 800)
        func click(_ x: Int, homeAfter looks: Int) -> (ExecOutcome, Int) {
            let poster = RecordingPoster(), executor = Executor(mode: .drive, poster: poster)
            var looked = 0
            executor.stepsBackFor = 0.3
            executor.roomLies = { points in
                looked += 1
                return looked <= looks && (points.isEmpty || points.contains(where: left.contains))
            }
            return (executor.execute(.click(x: x, y: 100, button: .left, count: 1), mapping: Mapping(shotW: 1000, shotH: 800, display: screen)), poster.log.count)
        }
        let (waited, posted) = click(100, homeAfter: 2)
        #expect(waited.ok && posted > 0, "it comes a moment later")
        let (refused, none) = click(100, homeAfter: .max)
        #expect(!refused.ok && refused.error == Executor.personSteppedBack && none == 0)
        #expect(click(900, homeAfter: .max).0.ok, "their other screen is as it was")
    }

    @Test func whileThePersonTypesInTheSameAppNothingIsDone() {
        let (executor, poster, log) = hands(front: mail.pid, pause: 0.2)
        let out = executor.execute(.type(text: "hi"), mapping: mapping)
        #expect(!out.ok && out.error == Executor.personIsThere)
        #expect(poster.log.isEmpty && log.said.isEmpty)
    }

    @Test func onceThePersonPausesItGoesOn() {
        let (executor, poster, log) = hands(front: mail.pid, pause: 5)
        #expect(executor.execute(.type(text: "hi"), mapping: mapping).ok)
        #expect(!poster.log.isEmpty && log.said.count == 2)
    }

    @Test func whenItsDesktopIsGoneItNeverSeesThePersonsScreenInstead() {
        var config = SessionConfig()
        #expect(!ClientSession(config: config).configCapture().isOnlyThatDisplay)
        config.desktopID = "desktop:1"
        config.captureMode = .screen
        config.capture.displayID = 7
        let options = ClientSession(config: config).configCapture()
        #expect(options.isOnlyThatDisplay && options.displayID == 7)
    }

    @Test func aSpotWithoutAWindowIsRefusedAndNeverThePersonsScreen() {
        let (executor, poster, _) = hands(front: 1, pause: 9)
        executor.desktop = { [] }
        #expect(executor.execute(.click(x: 10, y: 10, button: .left, count: 1), mapping: mapping).error == "no_target_app")
        #expect(poster.log.isEmpty)
    }
}
