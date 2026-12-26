import SwiftUI

/// Family `wait-ring`: `read-data/mac-look/wait-ring.json`.
public struct WaitRingLook: LookRows {
    public static var key: String { "wait-ring" }

    public var size, width, arc, secondsATurn, after: Double
    public var ink: LookColour
}

/// Something is on its way. The ring shows only once the wait can be felt, and its place is kept from the start.
public struct WaitRing: View {
    @State private var isFelt = false
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init() {}

    public var body: some View {
        let rows = look.rows(WaitRingLook.self), ink = look.colour(rows.ink, scheme: scheme)
        TurningRing(stops: [.init(ink.opacity(0), at: 0), .init(ink, at: rows.arc)], width: rows.width, arc: rows.arc, secondsATurn: reduceMotion ? nil : rows.secondsATurn)
            .frame(width: rows.size, height: rows.size)
            .opacity(isFelt ? 1 : 0)
            .task {
                try? await Task.sleep(for: .seconds(rows.after))
                isFelt = true
            }
            .accessibilityElement()
            .accessibilityLabel("Loading")
    }
}
