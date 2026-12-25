import AppKit
import Combine
import SwiftUI
import Testing
import TrillionScreens
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// A screen opened by address behaves as if it were written in place. No window here is ever shown.
@Suite(.serialized) @MainActor struct OpenedScreensTests {
    @Test func everySetupSheetOpensItsOwnScreen() throws {
        let controller = ProfileSetupController.previewSample()
        let sheets: [ProfileSetupKind: AnyView] = [
            .voiceSignature: AnyView(VoiceSignatureEnrollmentSheet(controller: controller)),
            .faceRecognition: AnyView(FaceRecognitionSetupSheet(controller: controller)),
            .silentSpeech: AnyView(SilentSpeechSetupSheet(controller: controller)),
            .customGestures: AnyView(CustomGesturesSetupSheet(controller: controller)),
        ]
        for kind in ProfileSetupKind.allCases {
            let direct = NSHostingView(rootView: try #require(sheets[kind])).fittingSize
            #expect(NSHostingView(rootView: kind.setupSheet(controller: controller)).fittingSize == direct, "\(kind)")
        }
    }

    /// Hover popovers keep the closure of an earlier drawing and call it later, so a screen must be built when asked for.
    @Test func openBuildsTheScreenWhenItIsCalled() {
        var built = 0
        let opened = ScreenOpener.open("screen:xdive/filter-popover") {
            let _ = built += 1
            Color.red.frame(width: 30, height: 20)
        }
        #expect(built == 1)
        #expect(NSHostingView(rootView: opened).fittingSize == CGSize(width: 30, height: 20))
        #expect(built == 1)
    }

    @Test func aChosenScreenFollowsAValueOnlyItReads() async throws {
        let bump = Bump()
        let window = hidden(ChoosesAScreen(bump: bump), size: CGSize(width: 200, height: 200))
        try await settle(window)
        #expect(bump.drawn == 0)
        for count in 1...3 {
            bump.send.send()
            try await settle(window)
            #expect(bump.drawn == count)
        }
    }

    /// It empties the settings kept under `suite`, so tests that run at the same time each name their own.
    func sampleState(in suite: String = "ai.xdive.tests.opened-screens") throws -> AppState {
        _ = NSApplication.shared
        let store = try #require(UserDefaults(suiteName: suite))
        store.removePersistentDomain(forName: suite)
        let state = AppState(store: store)
        state.keyIsSaved = { _ in true }
        return state
    }
}

@MainActor func hidden(_ view: some View, size: CGSize) -> NSWindow {
    // A focused text field makes macOS prepare its AutoFill list in another process. When that answers after the last test,
    // AppKit ends the whole run ("already on an AppKit thread").
    UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
    let window = NSWindow(contentRect: CGRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentViewController = NSHostingController(rootView: view)
    window.setContentSize(size)
    return window
}

@MainActor func settle(_ window: NSWindow, _ turns: Int = 4) async throws {
    for _ in 0..<turns {
        window.contentView?.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(40))
    }
}

@MainActor func views<Kind: NSView>(_ kind: Kind.Type, in view: NSView?) -> [Kind] {
    guard let view else { return [] }
    return [view as? Kind].compactMap { $0 } + view.subviews.flatMap { views(kind, in: $0) }
}

@MainActor private final class Bump {
    let send = PassthroughSubject<Void, Never>()
    var drawn = -1
}

private struct ChoosesAScreen: View {
    let bump: Bump
    @ViewState private var count = 0

    var body: some View {
        let screens = ScreenOpener()
        screens.finished("screen:xdive/pane-about") {
            let _ = bump.drawn = count
            Color.red
        }
        return screens.view("screen:xdive/pane-about").onReceive(bump.send) { count += 1 }
    }
}
