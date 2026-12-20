import CoreGraphics
import SwiftUI
import Testing

@testable import XdiveApp

@Suite struct GuidedPermissionCursorTests {
    @Test func activeTargetFollowsCanonicalOrderAndClearsWhenAllGranted() {
        #expect(GuidedPermissionLayout.activeTarget(for: [false, false, false]) == .accessibility)
        #expect(GuidedPermissionLayout.activeTarget(for: [true, false, false]) == .screenRecording)
        #expect(GuidedPermissionLayout.activeTarget(for: [true, true, false]) == .microphone)
        #expect(GuidedPermissionLayout.activeTarget(for: [true, true, true]) == nil)
    }

    @Test func microphoneGuideCursorTargetsAllowAndNeverOverlapsDeny() {
        let allowFrame = GuidedPermissionLayout.micAllowButtonFrame
        let denyFrame = GuidedPermissionLayout.micDenyButtonFrame
        let clickPt = GuidedPermissionLayout.cursorClickPoint(for: .microphone)

        #expect(allowFrame.contains(clickPt), "Guided cursor click tip must land squarely inside the Allow button")
        #expect(!denyFrame.contains(clickPt), "Guided cursor must NEVER target Don't Allow / Deny")
        #expect(clickPt.x > denyFrame.maxX, "Allow button target must sit strictly to the right of Don't Allow")

        // Verify the entire animated arc flight path never enters the Don't Allow button frame
        for step in 0...20 {
            let u = Double(step) / 20.0
            let pt = GuidedPermissionLayout.cursorPosition(travelProgress: u, for: .microphone)
            #expect(!denyFrame.contains(pt), "Guided cursor flight path at u=\(u) must not pass over Don't Allow")
        }
    }

    @Test func accessibilityAndScreenRecordingCursorLandsInsideToggle() {
        for target in [GuidedPermissionTarget.accessibility, .screenRecording] {
            let clickPt = GuidedPermissionLayout.cursorClickPoint(for: target)
            #expect(GuidedPermissionLayout.toggleTargetFrame.contains(clickPt),
                    "Guided cursor for \(target.paneTitle) must land inside the xdive ON toggle")
        }
    }

    @Test @MainActor func permissionsArtRendersCleanlyInStaticSnapshotMode() {
        for grants in [[false, false, false], [true, false, false], [true, true, false], [true, true, true]] {
            let renderer = ImageRenderer(
                content: PermissionsArt(granted: grants)
                    .environment(\.onboardingStatic, true)
                    .frame(width: 520, height: 172)
            )
            #expect(renderer.cgImage != nil, "PermissionsArt must render cleanly for grants=\(grants)")
        }
    }
}
