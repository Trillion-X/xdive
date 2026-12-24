import SwiftUI

/// A borderless tonal well for an input, composer or tray: a glass fill with no stroke. Rows: `surface.well`.
public struct BorderlessTonalGlassWell: View {
    /// Nil uses the row's corner radius.
    public var cornerRadius: CGFloat?
    public var focused: Bool
    public var lifted: Bool
    public var error: Bool

    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(cornerRadius: CGFloat? = nil, focused: Bool = false, lifted: Bool = false, error: Bool = false) {
        self.cornerRadius = cornerRadius
        self.focused = focused
        self.lifted = lifted
        self.error = error
    }

    public var body: some View {
        let rows = look.rows(SurfaceLook.self).well
        let shape = RoundedRectangle(cornerRadius: cornerRadius ?? CGFloat(rows.cornerRadius), style: .continuous)
        let pair = error ? rows.error : lifted ? rows.lifted : focused ? rows.focused : rows.rest
        let seconds = look.rows(MotionRows.self).reducedSeconds
        shape
            .fill(look.colour(pair, scheme: scheme))
            .animation(rows.focusMotion?.animation(reduceMotion: reduceMotion, reducedSeconds: seconds), value: focused)
    }
}
