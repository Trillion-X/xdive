import SwiftUI
import XdiveRoomKit

typealias CutOutPicture = XdiveRoomKit.CutOutPicture

/// The character's size and an optional edge along its outline.
public struct FaceCutOut: Equatable {
    var longest: CGFloat
    var edge: CGFloat
    var colour: Color

    public init(longest: CGFloat, edge: CGFloat = 0, colour: Color = .clear) {
        self.longest = longest
        self.edge = edge
        self.colour = colour
    }
}
