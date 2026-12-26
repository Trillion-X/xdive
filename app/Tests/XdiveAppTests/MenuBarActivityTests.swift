import AppKit
import Carbon
import XdiveClient
import Testing
@testable import XdiveApp

@Test func connectedRestingLabelWithClosedMicShowsIdleTemplate() {
    let activity = MenuBarActivity(label: BuddyState(label: "Listening"), microphoneOpen: false)
    #expect(activity.displayLabel == .idle)
    #expect(!activity.isActive)
    #expect(StatusIcon.image(running: activity.isActive).isTemplate)
    #expect(StatusIcon.dot(for: activity, status: .connected) == .none)
}

@Test(arguments: [BuddyState.idle, .listening])
func openMicShowsListeningEvenBeforeBrainUpdatesLabel(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: true)
    #expect(activity.displayLabel == .listening)
    #expect(activity.isActive)
    #expect(StatusIcon.dot(for: activity, status: .connected) == .none)
    #expect(StatusIcon.image(activity: activity, status: .connected).isTemplate)
}

@Test(arguments: [BuddyState.thinking, .working, .waiting])
func tasksKeepTheirStatusWithTheMicClosed(label: BuddyState) {
    let activity = MenuBarActivity(label: label, microphoneOpen: false)
    #expect(activity.displayLabel == label)
    #expect(activity.isActive)
}

@Test func pausedTaskKeepsItsLabelAndReflectsWhetherTheMicIsOpen() {
    let closed = MenuBarActivity(label: .paused, microphoneOpen: false)
    let open = MenuBarActivity(label: .paused, microphoneOpen: true)
    #expect(closed.displayLabel == .paused)
    #expect(!closed.isActive)
    #expect(open.isActive)
    #expect(StatusIcon.dot(for: closed, status: .connected) == .none)
    #expect(StatusIcon.image(activity: closed, status: .connected).isTemplate)
}

@Test func statusIconAlwaysRendersPureSystemTemplateWithoutDot() {
    let idle = MenuBarActivity(label: .idle, microphoneOpen: false)
    let active = MenuBarActivity(label: .working, microphoneOpen: true)
    #expect(StatusIcon.dot(for: idle, status: .unreachable("down")) == .none)
    #expect(StatusIcon.dot(for: idle, status: .connecting) == .none)
    #expect(StatusIcon.dot(for: idle, status: .off) == .none)
    #expect(StatusIcon.dot(for: active, status: .connected) == .none)
    #expect(StatusIcon.image(dot: .none).isTemplate)
    #expect(StatusIcon.image(running: true).isTemplate)
    #expect(StatusIcon.image(activity: active, status: .connected).isTemplate)
}

@Test func themeIsDarkDistinguishesLightAquaFromDarkAqua() throws {
    let light = try #require(NSAppearance(named: .aqua))
    let dark = try #require(NSAppearance(named: .darkAqua))
    #expect(!Theme.isDark(light), "light Aqua must never resolve as dark")
    #expect(Theme.isDark(dark), "dark Aqua must resolve as dark")
}

@Test func concentricRadiusLadderAndXdiveVectorLogoGeometry() {
    // Strict screen-look concentric corner invariants: outer - gap == inner
    #expect(Theme.Radius.card == Theme.Radius.nested(in: Theme.Radius.popover, gap: Theme.Space.popoverPadding))
    #expect(Theme.Radius.field == Theme.Radius.nested(in: Theme.Radius.popover, gap: Theme.Space.popoverPadding))
    #expect(Theme.Radius.segment == Theme.Radius.nested(in: Theme.Radius.field, gap: 3))
    #expect(Theme.Radius.innerControl == Theme.Radius.nested(in: Theme.Radius.field, gap: 6))

    // Geometric xdive Dive-X vector logo scales cleanly at menu-bar (18pt) and header (36pt) sizes
    let small = XdiveLogoShape().path(in: CGRect(x: 0, y: 0, width: 18, height: 18)).boundingRect
    let large = XdiveLogoShape().path(in: CGRect(x: 0, y: 0, width: 36, height: 36)).boundingRect
    #expect(!small.isEmpty && small.width > 10 && small.height > 10)
    #expect(abs(large.width - small.width * 2) < 0.01)
    #expect(abs(large.height - small.height * 2) < 0.01)
}

@Test func controlSocketPathUsesActiveBrainPortThenURLThenFallback() {
    let home = URL(fileURLWithPath: "/tmp/test-home")
    #expect(AppDelegate.controlSocketPath(listeningPort: 9123, brainURL: "ws://127.0.0.1:8765/session", home: home)
        == "/tmp/test-home/.xdive/control-9123.sock")
    #expect(AppDelegate.controlSocketPath(listeningPort: nil, brainURL: "ws://127.0.0.1:9444/session", home: home)
        == "/tmp/test-home/.xdive/control-9444.sock")
    #expect(AppDelegate.controlSocketPath(listeningPort: nil, brainURL: "not-a-url", home: home)
        == "/tmp/test-home/.xdive/control-8765.sock")
}

@MainActor
@Test func appearanceModeNeverOverridesSystemMenuBarAppearance() {
    let regularWindow = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
        styleMask: [.titled],
        backing: .buffered,
        defer: true
    )
    #expect(!AppAppearanceMode.isSystemStatusBarWindow(regularWindow))

    for mode in AppAppearanceMode.allCases {
        mode.applyToApp()
        #expect(NSApp?.appearance == nil, "NSApp.appearance must stay nil so the macOS menu bar icon always follows system appearance")
    }
}

/// Seen on a Mac with a camera in its screen: "Check for Updates…" stood behind a small arrow at the top.
@Test func theMenuOfTheIconBeginsUnderTheWholeMenuBar() {
    let visible = CGRect(x: 0, y: 80, width: 1728, height: 1000)  // the bar is 37 points high, up to 1117
    #expect(StatusIcon.menuPlace(under: CGRect(x: 1400, y: 1087, width: 28, height: 24), visible: visible) == CGPoint(x: 1400, y: 1080))
    // A bar as high as the icon, and one that hides itself: a little under the icon, as before.
    #expect(StatusIcon.menuPlace(under: CGRect(x: 1400, y: 1080, width: 28, height: 24), visible: visible) == CGPoint(x: 1400, y: 1076))
    #expect(StatusIcon.menuPlace(under: CGRect(x: 1400, y: 1087, width: 28, height: 24), visible: CGRect(x: 0, y: 0, width: 1728, height: 1117)) == CGPoint(x: 1400, y: 1083))
}

/// Whoever opens xdive gets its panel. When macOS opens it at login, it only comes into the menu bar.
@Test @MainActor func aStartAtLoginIsKnown() {
    func start(_ said: OSType?) -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication), targetDescriptor: nil, returnID: -1, transactionID: 0)
        if let said { event.setParam(NSAppleEventDescriptor(enumCode: said), forKeyword: AEKeyword(keyAEPropData)) }
        return event
    }
    #expect(AppDelegate.isLogin(start(OSType(keyAELaunchedAsLogInItem))))
    #expect(!AppDelegate.isLogin(start(nil)))
    #expect(!AppDelegate.isLogin(nil))
}
