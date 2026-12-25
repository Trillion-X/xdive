import Testing
@testable import XdiveCore

/// Guide lines (point, ink): the mirror of tests/test_guide.py's grammar tests.
@Suite struct GuideParserTests {
    func cmd(_ s: String, w: Int? = 128, h: Int? = 96) -> Command? { CommandParser.parse(s, width: w, height: h)?.command }
    func rejected(_ s: String, w: Int? = 128, h: Int? = 96) -> String? {
        if case .rejected(let r)? = CommandParser.parse(s, width: w, height: h)?.result { return r }
        return nil
    }

    @Test func pointLines() {
        #expect(cmd(#"point 40 18 "Search box""#) == .pointAt(x: 40, y: 18, label: "Search box"))
        #expect(cmd("point 40 18") == .pointAt(x: 40, y: 18, label: ""))
        #expect(cmd("point(40, 18)") == .pointAt(x: 40, y: 18, label: ""))
        #expect(cmd("- point 40, 18: 'Here'") == .pointAt(x: 40, y: 18, label: "Here"))
        #expect(cmd(#"point #3 "Type here""#) == .pointElement(n: 3, label: "Type here"))
        #expect(cmd("point #3") == .pointElement(n: 3, label: ""))
        #expect(cmd("point #3")?.element == 3)
        #expect(rejected(#"point 500 18 "x""#)?.contains("outside screenshot") == true)
        #expect(rejected("point 40 18 Search box")?.contains("optional quoted label") == true)
        #expect(rejected("point 40 18 \"" + String(repeating: "x", count: 121) + "\"") != nil)
        #expect(rejected("point #3 Type here") != nil)
        // The brain's pointer lane never reaches the client: refused, not run.
        #expect(rejected(#"point "Click Apply""#) != nil)
        #expect(cmd("Point at the box on the left") == nil)  // prose
    }

    @Test func inkLines() {
        let circle = Command.screenLayer(ScreenLayerOp(kind: "circle", nums: [40, 18, 12]))
        let arrow = Command.screenLayer(ScreenLayerOp(kind: "arrow", nums: [10, 80, 40, 18]))
        #expect(cmd("circle 40 18 12") == circle)
        #expect(cmd("arrow 10 80 40 18") == arrow)
        #expect(cmd("highlight 4 10 80 16") == .screenLayer(ScreenLayerOp(kind: "highlight", nums: [4, 10, 80, 16])))
        #expect(cmd("clear") == .clearInk)
        #expect(cmd("ink circle 40 18 12") == circle)
        #expect(cmd("ink clear") == .clearInk)
        #expect(cmd("ink arrow 10 80 40 18") == arrow)
        for prose in ["Circle the total in red", "Highlight what matters", "Arrow keys move it"] {
            #expect(CommandParser.parse(prose, width: 128, height: 96) == nil, "\(prose)")
        }
        #expect(rejected("clear the field first") != nil)
        #expect(rejected("circle 400 18 12")?.contains("outside screenshot") == true)
    }

    @Test func onlyShowingLinesAreGuideSafe() {
        let acting = [#"open "Safari""#, "move 5 5", "click 5 5", "double 5 5", "drag 1 1 9 9", "scroll 5 5 0 40", #"type "hi""#, "press return",
                      "hold shift", "release shift", "release all", "hold mouse", "release mouse", "press #1", #"type #1 "Jev""#, "focus #1"]
        let showing = [#"say "hi""#, #"point 40 18 "Search""#, "point #2", "circle 40 18 10", "arrow 10 80 40 18",
                       "highlight 4 10 80 16", "clear", "wait 10", #"note "x""#, "inspect 0 0 10 10", #"done "ok""#, #"task add "x""#]
        for line in acting {
            let c = cmd(line)
            #expect(c != nil && c?.isGuideSafe == false, "\(line)")
        }
        for line in showing {
            let c = cmd(line)
            #expect(c != nil && c?.isGuideSafe == true, "\(line)")
            #expect(c?.isMutating == false, "\(line)")
        }
        #expect(cmd("point 1 1")?.isShow == true && cmd(#"say "x""#)?.isShow == false)
    }

    @Test func showLinesPlanNoEvents() throws {
        var held = HeldState()
        let m = Mapping(shotW: 128, shotH: 96, display: DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 128, heightPt: 96, scale: 1))
        for c: Command in [.pointAt(x: 1, y: 1, label: ""), .pointElement(n: 1, label: ""), .screenLayer(ScreenLayerOp(kind: "circle", nums: [5, 5, 3])),
                           .screenLayer(ScreenLayerOp(kind: "arrow", nums: [1, 1, 9, 9])), .screenLayer(ScreenLayerOp(kind: "highlight", nums: [1, 1, 5, 5])),
                           .screenLayer(ScreenLayerOp(kind: "pen", nums: [1, 1, 5, 5])), .screenLayer(ScreenLayerOp(kind: "answer", text: "x")), .clearInk] {
            #expect(try EventPlanner.plan(c, mapping: m, held: &held).isEmpty)
        }
    }

    @Test func scriptedProviderMayGuide() {
        #expect(BrainLaunch.effectiveMode(requested: .guide, driveConsent: false) == .guide)
        #expect(SessionCreate(displays: [], mode: .guide, inputBackend: "none").modes == ["dry-run", "guide"])
    }

    /// An MCP agent shares the app's session, so the session offers every mode the client can run, not only the app's own.
    @Test func sessionOffersEveryModeThisClientCanRun() {
        #expect(InputMode.offered(accessibility: false) == [.dryRun, .guide])
        #expect(InputMode.offered(accessibility: true) == [.dryRun, .background, .drive, .guide])
        #expect(SessionCreate(displays: [], mode: .dryRun, offered: InputMode.offered(accessibility: false), inputBackend: "none").modes
                == ["dry-run", "guide"])
        #expect(SessionCreate(displays: [], mode: .dryRun, offered: InputMode.offered(accessibility: true), inputBackend: "none").modes
                == ["dry-run", "background", "drive", "guide"])
    }
}
