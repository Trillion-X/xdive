import Testing
import CoreGraphics
@testable import XdiveApp
@testable import XdiveClient

@Suite("Tactile Button & Logo Structural Parity")
struct TactileButtonParityTests {
    @Test func xdiveLogoChevronsTouchAtExactCenterApex() {
        let upperApex = XdiveLogoShape.upperChevronPoints.last!
        let lowerApex = XdiveLogoShape.lowerChevronPoints[1]
        #expect(upperApex.0 == 12.0)
        #expect(upperApex.1 == 12.0)
        #expect(lowerApex.0 == 12.0)
        #expect(lowerApex.1 == 12.0)
    }
}
