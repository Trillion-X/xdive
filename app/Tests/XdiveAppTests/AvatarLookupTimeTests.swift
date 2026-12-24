import Foundation
import Testing
import XdiveClient

/// Every moving face asks which picture it is, many times a second. That must cost the same in a set of 30 as in one of
/// 300.
@Suite(.serialized)
struct AvatarLookupTimeTests {
    /// Looking a face up reads no picture, so the files need only their names.
    private static func set(of count: Int) -> AvatarStyleDefinition {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("xdive-lookup-\(count)/avatars")
        return AvatarStyleDefinition(id: "lookup-\(count)", kind: .imagePack, title: "Timed", subtitle: "",
                                     packAvatarURLs: (0 ..< count).map { folder.appendingPathComponent("picture-\($0).png") })
    }

    /// Seconds for 40 faces to be looked up 600 times each.
    private static func seconds(_ set: AvatarStyleDefinition) -> Double {
        let faces = (0 ..< 40).map { "mcp_rust_\($0)_9000\($0)" }
        var found = 0
        let took = ContinuousClock().measure {
            for _ in 0 ..< 600 {
                for face in faces where ImagePackAvatarRenderer.resolve(actorId: face, definition: set) != nil { found += 1 }
            }
        }
        #expect(found == 24_000)
        return Double(took.components.seconds) + Double(took.components.attoseconds) / 1e18
    }

    @Test func lookingUpAFaceDoesNotGrowWithTheSet() {
        let small = Self.seconds(Self.set(of: 30)), large = Self.seconds(Self.set(of: 300))
        print("MEASURED lookups: 24000 took \(Int(small * 1000)) ms in a set of 30, \(Int(large * 1000)) ms in a set of 300")
        #expect(large < small * 2 + 0.05)
    }
}
