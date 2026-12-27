// A video is heard: its sound is the app's to play, and its picture, on the page, follows it.

public extension MomentStage {
    /// The sound with this number is heard from `ms` from now on. A video that waits for it starts to move then.
    func sounded(_ piece: Int, after ms: Double) {
        guard let page = live.first(where: { $0.number == piece / Page.span }) else { return }
        page.call("window.moments.sounded(piece, ms); return 1", ["piece": piece % Page.span, "ms": max(0, ms)])
    }
}
