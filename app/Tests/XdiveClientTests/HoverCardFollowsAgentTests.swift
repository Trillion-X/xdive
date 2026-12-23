import AppKit
import Testing
@testable import XdiveClient
import XdiveCore

/// Each agent has its own card, opened at that agent. Moving along the row used to keep the first
/// agent's card where it was and swap what was inside. The panels here are never ordered in.
@MainActor
@Test func movingToAnotherAgentOpensThatAgentsOwnCardAtThatAgent() throws {
    _ = NSApplication.shared
    let screen = try #require(NSScreen.screens.first).visibleFrame
    let mainH = CGDisplayBounds(CGMainDisplayID()).height
    let glance = ActorHoverGlanceController(captureSnapshot: { _, _ in nil })
    glance.ordersPanelFront = false
    defer { glance.dismissImmediately() }
    func agent(_ id: String) -> ActorSeen {
        ActorSeen(id: id, name: id, voice: nil, working_on: nil, speaking: false, provider: "t3-code", on_call: true)
    }
    func tile(_ offset: CGFloat) -> CGRect {
        CGRect(x: screen.midX + offset, y: mainH - screen.maxY + 120, width: 120, height: 44)
    }

    let first = tile(-160), second = tile(40)
    glance.presentImmediately(actor: agent("Ada"), anchorRect: first)
    let firstFrame = try #require(glance.panelFrame)
    glance.state.renamingExpanded = true
    glance.beginHover(actor: agent("Theo"), anchorRect: second)
    let secondFrame = try #require(glance.panelFrame)

    #expect(abs(firstFrame.midX - first.midX) <= 1)
    #expect(abs(secondFrame.midX - second.midX) <= 1)
    #expect(glance.state.actor?.id == "Theo")
    #expect(!glance.state.renamingExpanded)

    glance.beginHover(actor: agent("Ada"), anchorRect: first)
    #expect(abs(try #require(glance.panelFrame).midX - first.midX) <= 1)
}
