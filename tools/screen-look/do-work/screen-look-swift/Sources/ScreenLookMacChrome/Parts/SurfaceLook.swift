import SwiftUI

/// The numbers and colours of the shared Mac surfaces: wells, glass faces, hairlines, prism light and edge fades.
/// Family `surface`: `read-data/mac-look/surface.json` is the shared base; each app's differences are in its own folder.
/// Each surface part reads the group it draws from.
public struct SurfaceLook: LookRows {
    public static var key: String { "surface" }

    public var well: Well
    public var glass: Glass
    public var hairline: Hairline
    public var prism: Prism
    public var scrollFade: ScrollFade
    public var edgeFeather: EdgeFeather
    public var topScrim: TopScrim

    /// One stop of a gradient. `location` runs 0 (top or start) to 1 (bottom or end).
    public struct Stop: Codable, Sendable, Equatable {
        public var location: Double
        public var value: Double
    }

    /// A borderless tonal well: a fill with no stroke. Error wins over lifted, lifted over focused, focused over rest.
    public struct Well: Codable, Sendable {
        /// The corner radius when the call passes none.
        public var cornerRadius: Double
        public var rest: LookColour
        public var focused: LookColour
        public var lifted: LookColour
        public var error: LookColour
        /// Motion of the fill when focus changes. Nil means the fill does not animate.
        public var focusMotion: AnimationLook?
    }

    /// The glass face behind a control: a flat well, or a raised tactile face when elevated.
    public struct Glass: Codable, Sendable {
        /// The corner radius when the call passes none.
        public var cornerRadius: Double
        public var well: LookColour
        public var hover: LookColour
        /// Laid over the raised face while the control is active. Nil means no overlay.
        public var activeOverlay: LookColour?
        /// True when a raised face shows hover. False when the face ignores hover.
        public var raisedFaceFollowsHover: Bool
    }

    /// A rule. Its colour is a palette key or a colour.
    public struct Hairline: Codable, Sendable {
        public var thickness: Double
        public var colour: LookColour
    }

    /// Warm, coral, violet and cobalt light along the top of a panel.
    public struct Prism: Codable, Sendable {
        public struct Glow: Codable, Sendable {
            public var colour: LookColour
            public var width: Double
            public var height: Double
            public var blur: Double
        }

        /// Opacity of the glows when the call passes none.
        public var boost: Double
        /// Height of the light when the call passes none.
        public var height: Double
        /// The panel width at which the glows are drawn at full size.
        public var referenceWidth: Double
        /// The least scale of the glows, however narrow the panel.
        public var minimumScale: Double
        /// Overlap between neighbouring glows, scaled with the glows.
        public var spacing: Double
        public var offsetX: Double
        public var offsetY: Double
        /// Left to right.
        public var glows: [Glow]
        /// Opacity of the black mask down the height.
        public var maskStops: [Stop]
    }

    /// The fade of scrolled content into the top and bottom edges of a scroll view.
    public struct ScrollFade: Codable, Sendable {
        public var topHeight: Double
        public var bottomHeight: Double
        /// Overflow in points where the fade starts, and where it is complete.
        public var startOverflow: Double
        public var fullOverflow: Double
        /// The least fade while the content can scroll. Zero means none.
        public var scrollableFloor: Double
        /// Content taller than its view by more than this counts as scrollable.
        public var scrollableSlack: Double
        /// Progress is rounded to steps of 1 / steps.
        public var steps: Double
        public var progressMotion: AnimationLook
        /// The mask dims by `value × progress` at each stop of the top edge.
        public var topStops: [Stop]
        /// The mask dims by `value × progress` at each stop of the bottom edge.
        public var bottomStops: [Stop]

        /// 0 until the overflow passes `startOverflow`, 1 once it reaches `fullOverflow`.
        public func progress(forOverflow overflow: Double) -> Double {
            guard fullOverflow > startOverflow else { return overflow > startOverflow ? 1 : 0 }
            return min(1, max(0, (overflow - startOverflow) / (fullOverflow - startOverflow)))
        }

        public func edgeProgress(contentOffsetY: Double, topInset: Double, contentHeight: Double, viewportHeight: Double) -> ScrollEdgeProgress {
            let scrollable = contentHeight > viewportHeight + scrollableSlack
            let topOverflow = max(0, contentOffsetY + topInset)
            let bottomOverflow = max(0, contentHeight - viewportHeight - topOverflow)
            let top = progress(forOverflow: topOverflow)
            let bottom = progress(forOverflow: bottomOverflow)
            return ScrollEdgeProgress(
                top: scrollable ? max(scrollableFloor, top) : top,
                bottom: scrollable ? max(scrollableFloor, bottom) : bottom
            )
        }
    }

    /// A wash in the popover backing colour that fades a panel's edge into the content. A stop of 0 is clear.
    public struct EdgeFeather: Codable, Sendable {
        public var colour: LookColour
        public var topStops: [Stop]
        public var bottomStops: [Stop]
    }

    /// The top edge of a settings pane, which fades in as the pane scrolls.
    public struct TopScrim: Codable, Sendable {
        public var height: Double
        /// Scroll offsets, in points, where the scrim starts and where it is complete.
        public var scrollStart: Double
        public var scrollFull: Double
        /// Opacity of the material mask at each stop.
        public var materialStops: [Stop]
        /// Opacity of the surface tint at each stop.
        public var tintStops: [Stop]

        public func progress(forScrollOffset offset: Double) -> Double {
            guard scrollFull > scrollStart else { return offset > scrollStart ? 1 : 0 }
            return min(1, max(0, (offset - scrollStart) / (scrollFull - scrollStart)))
        }
    }
}

/// How far the top and bottom of a scroll view are scrolled into content, each from 0 to 1.
public struct ScrollEdgeProgress: Equatable, Sendable {
    public var top: Double
    public var bottom: Double

    public init(top: Double = 0, bottom: Double = 0) {
        self.top = top
        self.bottom = bottom
    }
}
