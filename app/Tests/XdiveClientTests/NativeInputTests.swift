import AppKit
import Testing
@testable import XdiveCore
@testable import XdiveClient

struct NativeInputTests {
    let geometry = DisplayGeometry(id: 1, x: 0, y: 0, widthPt: 360, heightPt: 165, scale: 1)
    func event(_ input: String) throws -> NativeInput {
        try JSONDecoder().decode(NativeInput.self, from: Data(input.utf8))
    }

    @Test func typedEventsHaveNoCommandLanguage() throws {
        let view = Mapping(shotW: 360, shotH: 165, display: geometry)
        #expect(try event(#"{"kind":"text","text":"a\npress cmd+q"}"#).command(in: view) == .type(text: "a\npress cmd+q"))
        #expect(try event(#"{"kind":"key","combo":"cmd+q"}"#).command(in: view) == .press(keys: ["cmd","q"]))
        #expect(try event(#"{"kind":"drag","x":1,"y":0,"x2":360,"y2":1}"#).command(in: view) == nil)
        #expect(try event(#"{"kind":"click","x":-1,"y":0}"#).command(in: view) == nil)
        #expect(try event(#"{"kind":"move","x":1,"y":1}"#).command(in: view) == .move(x: 1, y: 1))
        #expect(try event(#"{"kind":"scroll","x":2,"y":1,"dx":3,"dy":-1}"#).command(in: view) == .scroll(x:2,y:1,dx:3,dy:-1))
    }
}
