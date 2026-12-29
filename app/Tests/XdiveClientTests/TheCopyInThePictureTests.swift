import CoreGraphics
import Testing
@testable import XdiveClient
import XdiveCore

/// Two running copies of an app have one name. What an AI does goes to the one in the picture it saw.
@Suite struct TheCopyInThePictureTests {
    private let first: pid_t = 999_911, second: pid_t = 999_912
    private let area = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 1000, heightPt: 800, scale: 1)
    private func id(_ pid: pid_t) -> ProcessIdentity { .init(pid: pid, startSec: 1, startUsec: 0) }
    private func picture(of pid: pid_t?) -> Mapping { Mapping(shotW: 1000, shotH: 800, display: area, app: pid.map(id)) }
    private let click = Command.click(x: 100, y: 100, button: .left, count: 1)

    private func hands() -> (Executor, RecordingPoster) {
        let poster = RecordingPoster(), hands = Executor(mode: .background, targetApp: "Notes", poster: poster)
        hands.copiesOf = { [first, second] in $0 == "Notes" ? [first, second] : [] }
        (hands.targetAlive, hands.outsideWindows, hands.pageRests) = ({ _ in true }, { _ in nil }, { _, _, _ in false })
        (hands.whoseIsThere, hands.preferAX, hands.appKeys) = ({ _, _ in nil }, false, AppKeys())
        return (hands, poster)
    }

    @Test func aClickGoesToTheCopyInThePicture() {
        let (hands, poster) = hands()
        for pid in [first, second, first] {
            poster.clear()
            let out = hands.execute(click, mapping: picture(of: pid))
            #expect(out.ok && hands.lastPID == pid && !poster.log.isEmpty && poster.log.allSatisfy { $0.1 == .process(pid) }, "\(out.error ?? "")")
        }
    }

    @Test func whenThatCopyIsGoneNothingIsPressed() {
        let (hands, poster) = hands()
        hands.targetAlive = { [first] in $0.pid == first }
        #expect(hands.execute(click, mapping: picture(of: second)).error == Executor.copyGone, "never the other one")
        hands.boundTarget = { [second, id] in id(second) }
        #expect(hands.execute(.type(text: "hi"), mapping: nil).error == Executor.copyGone)
        let button = ElementSnapshot(role: "AXButton", name: "Send", frame: [0, 0, 10, 10], enabled: true, pid: second)
        #expect(hands.executeElement(.pressElement(n: 1), node: .application(pid: second), expected: button, mapping: nil).error == Executor.copyGone)
        #expect(poster.log.isEmpty && hands.lastPID == nil)
    }

    /// The look is older than the choice of another app.
    @Test func aPictureOfAnotherAppIsNoLongerMeant() {
        let (hands, poster) = hands()
        hands.targetApp = "Mail"
        #expect(hands.execute(click, mapping: picture(of: first)).error == Executor.copyGone && poster.log.isEmpty)
        hands.targetApp = nil
        #expect(hands.execute(click, mapping: picture(of: first)).error == Executor.copyGone && poster.log.isEmpty, "no app is chosen any more")
    }

    /// The app that gets the keys is the one that was asked about, also when the picture changes in between.
    @Test func keysGoToTheCopyThatWasAskedAbout() {
        let (hands, poster) = hands()
        var asked = 0
        hands.boundTarget = { [first, second, id] in asked += 1; return id(asked == 1 ? first : second) }
        #expect(hands.execute(.press(keys: ["a"]), mapping: nil).ok)
        #expect(asked == 1 && poster.log.allSatisfy { $0.1 == .process(first) })
    }

    @Test func aNumberIsOneCopyByItsProcess() {
        #expect(Apps.copies(of: "\(getpid())").map(\.processIdentifier).allSatisfy { $0 == getpid() } && Apps.copies(of: "").isEmpty)
    }

    /// A picture of the whole screen shows both. Then it is the one whose window is there.
    @Test func onAWholeScreenItIsTheOneAtThatPlace() {
        let (hands, _) = hands()
        #expect(hands.target(at: CGPoint(x: 1, y: 1)) == first, "none is there")
        hands.whoseIsThere = { [first, second] in $0.x > 50 && $1 == [first, second] ? second : nil }
        #expect(hands.execute(click, mapping: picture(of: nil)).ok && hands.lastPID == second)
    }
}
