import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

@MainActor @Suite struct PanelMendsTests {
    @Test func onlyTheChosenIconLightsUp() {
        for symbol in ["at", "xmark", "pin", "speaker.wave.2", "bubble.left"] {
            let open = ScreenLookTactileButton(symbol: symbol, variant: .subtle, isOpen: true) {}
            let on = ScreenLookTactileButton(symbol: symbol, variant: .subtle, isActive: true) {}
            let off = ScreenLookTactileButton(symbol: symbol, variant: .subtle) {}
            #expect(!open.isOpen && !on.isActive)
            #expect(open.tint != nil && on.tint != nil && off.tint == nil)
        }
        let menu = ScreenLookTactileButton(title: "Room", variant: .subtle, isOpen: true) {}
        #expect(menu.isOpen)
    }
}
