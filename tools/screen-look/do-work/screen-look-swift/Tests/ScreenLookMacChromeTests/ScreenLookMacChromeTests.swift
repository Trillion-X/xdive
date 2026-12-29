import CoreGraphics
import SwiftUI
import XCTest
@testable import ScreenLookMacChrome

final class ScreenLookMacChromeTests: XCTestCase {
    func testFourEdgePopoverBubbleProducesNonEmptyPaths() {
        let rect = CGRect(x: 0, y: 0, width: 240, height: 140)
        for edge in [Edge.top, .bottom, .leading, .trailing] {
            let shape = PopoverBubbleShape(arrowOffsetX: 48, arrowEdge: edge)
            let path = shape.path(in: rect)
            XCTAssertFalse(path.isEmpty, "Bubble path should be non-empty for edge \(edge)")
        }
    }

    func testDockAndRedockGeometryMath() {
        XCTAssertFalse(ScreenLookDockMath.shouldTearOff(dragDistance: 10))
        XCTAssertTrue(ScreenLookDockMath.shouldTearOff(dragDistance: 22))

        let visible = CGRect(x: 0, y: 40, width: 1440, height: 835)
        let btn = CGRect(x: 1180, y: 875, width: 28, height: 24)
        let docked = ScreenLookDockMath.computeDockedFrame(size: CGSize(width: 356, height: 420), buttonFrame: btn, visibleFrame: visible)
        XCTAssertTrue(docked.frame.maxX <= visible.maxX - 8)
        XCTAssertEqual(docked.arrowOffsetX, btn.midX - docked.frame.minX, accuracy: 0.5)
        XCTAssertTrue(ScreenLookDockMath.shouldSnapToRedock(panelFrame: docked.frame, buttonFrame: btn, visibleFrame: visible))

        let farAway = CGRect(x: 100, y: 120, width: 356, height: 420)
        XCTAssertFalse(ScreenLookDockMath.shouldSnapToRedock(panelFrame: farAway, buttonFrame: btn, visibleFrame: visible))
    }

    func testLosslessVoiceTranscriptPreservesWordsAcross30SecondReset() {
        var acc = VoiceTranscriptAccumulator()
        XCTAssertEqual(acc.ingest("OK so I like to use neon and helium for coding"), "OK so I like to use neon and helium for coding")
        // Simulate macOS SFSpeechRecognizer silent utterance reset after ~30 seconds
        let afterReset = acc.ingest("and then audit with reviewers")
        XCTAssertEqual(afterReset, "OK so I like to use neon and helium for coding and then audit with reviewers")
        // Simulate empty clear at pause boundary
        let afterClear = acc.ingest("")
        XCTAssertEqual(afterClear, "OK so I like to use neon and helium for coding and then audit with reviewers")
        let finalText = acc.ingest("zero words lost", isFinal: true)
        XCTAssertEqual(finalText, "OK so I like to use neon and helium for coding and then audit with reviewers zero words lost")
    }

    func testMultiTargetDeliveryReceiptNeverFakesAllSuccess() {
        let receipt = MultiTargetDeliveryReceipt(
            requestedTarget: "all",
            deliveries: [
                TargetDeliveryEntry(targetId: "youtube", label: "YT", status: .needsAuth),
                TargetDeliveryEntry(targetId: "x", label: "X", status: .delivered),
                TargetDeliveryEntry(targetId: "twitch", label: "TW", status: .needsAuth),
                TargetDeliveryEntry(targetId: "instagram", label: "IG", status: .delivered),
            ]
        )
        XCTAssertEqual(receipt.echoTargetId, "all")
        XCTAssertFalse(receipt.allSucceeded)
        XCTAssertTrue(receipt.anyDelivered)
        XCTAssertEqual(receipt.honestSummary(missingActionHint: "need SSN sign-in"), "Sent to X, IG · YT, TW need SSN sign-in")
    }

    @MainActor
    func testHoverPopoverPanelZeroArgInitStaysAbovePopUpMenuLevel() {
        let panel = ScreenLookHoverPopoverPanel()
        XCTAssertGreaterThan(
            panel.level.rawValue,
            NSWindow.Level.popUpMenu.rawValue,
            "Hover popover panel must float above .popUpMenu PopoverPanel (never NSWindow.init() level 0)"
        )
        XCTAssertTrue(panel.styleMask.contains(.borderless))
        XCTAssertTrue(panel.styleMask.contains(.nonactivatingPanel))
        XCTAssertFalse(panel.isOpaque)
        XCTAssertFalse(panel.hidesOnDeactivate)
        XCTAssertTrue(panel.isFloatingPanel)
        XCTAssertEqual(panel.safeCorridorBuffer, 8)
        XCTAssertEqual(panel.maxCorridorHoldMs, 300)
        XCTAssertEqual(panel.watchdogIntervalMs, 45)
    }

    func testSafeCorridorDetectsMovingAwayOnAllFourEdgesAndProtectsTarget() {
        let exit = CGPoint(x: 500, y: 500)
        let below = CGRect(x: 420, y: 300, width: 200, height: 180)
        let above = CGRect(x: 420, y: 520, width: 200, height: 180)
        let right = CGRect(x: 520, y: 400, width: 200, height: 180)
        let left = CGRect(x: 280, y: 400, width: 200, height: 180)

        // Panel below trigger (.top caret): moving UP (Y grows in AppKit) moves away; moving DOWN enters corridor.
        XCTAssertTrue(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 500, y: 512), from: exit, target: below, arrowEdge: .top))
        XCTAssertFalse(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 500, y: 492), from: exit, target: below, arrowEdge: .top))
        XCTAssertFalse(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 500, y: 420), from: exit, target: below, arrowEdge: .top))

        // Panel above trigger (.bottom caret): moving DOWN moves away.
        XCTAssertTrue(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 500, y: 488), from: exit, target: above, arrowEdge: .bottom))
        XCTAssertFalse(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 500, y: 508), from: exit, target: above, arrowEdge: .bottom))

        // Panel right of trigger (.leading caret): moving LEFT moves away.
        XCTAssertTrue(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 488, y: 500), from: exit, target: right, arrowEdge: .leading))
        XCTAssertFalse(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 508, y: 500), from: exit, target: right, arrowEdge: .leading))

        // Panel left of trigger (.trailing caret): moving RIGHT moves away.
        XCTAssertTrue(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 512, y: 500), from: exit, target: left, arrowEdge: .trailing))
        XCTAssertFalse(ScreenLookSafeCorridor.isMovingAway(point: CGPoint(x: 492, y: 500), from: exit, target: left, arrowEdge: .trailing))
    }

    @MainActor
    func testHoverGroupDismissesImmediatelyWhenPointerMovesAwayFromPanel() {
        let group = ScreenLookHoverPopoverGroup(coldDwellMs: 0, warmWindowMs: 300, leaveGraceMs: 220)
        var presented = 0
        var dismissed = 0
        var movingAway = false
        group.register(
            id: "controls",
            onPresent: { presented += 1 },
            onDismiss: { dismissed += 1 },
            isPointerProtected: { false },
            isPointerMovingAway: { movingAway },
            isPanelVisible: { presented > dismissed }
        )

        group.beginHover(id: "controls")
        XCTAssertEqual(group.activeID, "controls")
        XCTAssertEqual(presented, 1)

        movingAway = true
        group.endHover(id: "controls")
        XCTAssertNil(group.activeID, "Moving away from panel must dismiss immediately in 0ms without 220ms grace lag")
        XCTAssertEqual(dismissed, 1)
    }

    @MainActor
    func testPanelImmediateAwayDetectionAtTriggerExitOppositeEdge() {
        let trigger = CGRect(x: 500, y: 500, width: 32, height: 28)

        // Panel below trigger (.top caret): exiting above maxY is moving away immediately at t=0ms
        // even when mouseLocation == safeCorridorExitPoint.
        do {
            let panel = ScreenLookHoverPopoverPanel()
            panel.ordersFront = false
            panel.present(anchoredTo: trigger, preferredArrowEdge: .top) {
                Text("Controls")
            }
            defer { panel.dismissPanel() }

            let topExit = CGPoint(x: 516, y: 534)
            panel.safeCorridorExitPoint = topExit
            XCTAssertTrue(panel.isPointerMovingAwayFromPanel(mouseLocation: topExit))

            let insideTrigger = CGPoint(x: 516, y: 514)
            XCTAssertFalse(panel.isPointerMovingAwayFromPanel(mouseLocation: insideTrigger))

            let towardPanel = CGPoint(x: 516, y: 492)
            panel.safeCorridorExitPoint = towardPanel
            XCTAssertFalse(panel.isPointerMovingAwayFromPanel(mouseLocation: towardPanel))
        }

        // Panel above trigger (.bottom caret): exiting below minY is moving away immediately at t=0ms.
        do {
            let panel = ScreenLookHoverPopoverPanel()
            panel.ordersFront = false
            panel.present(anchoredTo: trigger, preferredArrowEdge: .bottom) {
                Text("Controls")
            }
            defer { panel.dismissPanel() }

            let bottomExit = CGPoint(x: 516, y: 494)
            panel.safeCorridorExitPoint = bottomExit
            XCTAssertTrue(panel.isPointerMovingAwayFromPanel(mouseLocation: bottomExit))

            let towardPanel = CGPoint(x: 516, y: 534)
            panel.safeCorridorExitPoint = towardPanel
            XCTAssertFalse(panel.isPointerMovingAwayFromPanel(mouseLocation: towardPanel))
        }

        // Panel right of trigger (.leading caret): exiting left of minX is moving away immediately at t=0ms.
        do {
            let panel = ScreenLookHoverPopoverPanel()
            panel.ordersFront = false
            panel.present(anchoredTo: trigger, preferredArrowEdge: .leading) {
                Text("Controls")
            }
            defer { panel.dismissPanel() }

            let leftExit = CGPoint(x: 494, y: 514)
            panel.safeCorridorExitPoint = leftExit
            XCTAssertTrue(panel.isPointerMovingAwayFromPanel(mouseLocation: leftExit))

            let towardPanel = CGPoint(x: 538, y: 514)
            panel.safeCorridorExitPoint = towardPanel
            XCTAssertFalse(panel.isPointerMovingAwayFromPanel(mouseLocation: towardPanel))
        }

        // Panel left of trigger (.trailing caret): exiting right of maxX is moving away immediately at t=0ms.
        do {
            let panel = ScreenLookHoverPopoverPanel()
            panel.ordersFront = false
            panel.present(anchoredTo: trigger, preferredArrowEdge: .trailing) {
                Text("Controls")
            }
            defer { panel.dismissPanel() }

            let rightExit = CGPoint(x: 538, y: 514)
            panel.safeCorridorExitPoint = rightExit
            XCTAssertTrue(panel.isPointerMovingAwayFromPanel(mouseLocation: rightExit))

            let towardPanel = CGPoint(x: 494, y: 514)
            panel.safeCorridorExitPoint = towardPanel
            XCTAssertFalse(panel.isPointerMovingAwayFromPanel(mouseLocation: towardPanel))
        }
    }
}
