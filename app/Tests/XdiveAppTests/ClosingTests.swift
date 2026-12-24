import AppKit
import SwiftUI
import Testing
@testable import XdiveApp
import XdiveClient
import XdiveCore

/// Whatever xdive opens closes the way everything on a Mac does. No window here is ever shown.
extension OpenedScreensTests {
    @Test func commandWClosesAWindowAndCommandMPutsItAway() throws {
        let items = AppDelegate.standardMenus().flatMap { $0.submenu?.items ?? [] }
        func action(_ key: String) -> Selector? {
            items.first { $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command }?.action
        }
        #expect(action("m") == #selector(NSWindow.performMiniaturize(_:)))
        let close = try #require(action("w"))
        let window = AppWindows.make("settings", state: try sampleState())
        #expect(closes(window) { window.perform(close, with: nil) })
        #expect(AppWindows.frames.values.allSatisfy { $0.style.contains(.closable) })
    }

    @Test func escClosesEverySheet() async throws {
        let controller = ProfileSetupController.previewSample()
        var sheets = ProfileSetupKind.allCases.map { (name: "\($0)", view: AnyView($0.setupSheet(controller: controller))) }
        sheets.append(("membership card", AnyView(MembershipCardSheet(model: .previewSample(), isStatic: true))))
        for sheet in sheets {
            let window = hidden(sheet.view, size: CGSize(width: 480, height: 640))
            try await settle(window)
            #expect(window.performKeyEquivalent(with: esc(in: window)), "\(sheet.name)")
        }
    }

    @Test func escClosesTheCommandBoxWithNothingFocused() {
        let box = CommandBoxPanel(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        #expect(closes(box) { box.sendEvent(esc(in: box)) })
    }

    private func esc(in window: NSWindow) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                         characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: Keys.escapeKeyCode)!
    }

    private func closes(_ window: NSWindow, _ act: () -> Void) -> Bool {
        window.isReleasedWhenClosed = false
        var closed = false
        let watch = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in closed = true }
        defer { NotificationCenter.default.removeObserver(watch) }
        act()
        return closed
    }
}
