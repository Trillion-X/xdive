import XdiveCore

extension Mapping {
    mutating func observe(_ process: ProcessIdentity?) {
        app = process
        windows = process.map { ScreenCapturer.windowsInView(pid: $0.pid) }
    }

    /// Never transfer a press to the window that took the observed one's place.
    func stillShows(_ command: Command) -> Bool {
        guard let app, let windows, !windows.isEmpty, let start = command.point else { return true }
        let now = ScreenCapturer.windowsInView(pid: app.pid)
        for point in [start, command.end ?? start] {
            let (x, y) = toGlobal(Double(point.x), Double(point.y))
            let contains: (CaptureSource.Window) -> Bool = { $0.x <= x && x < $0.x + $0.w && $0.y <= y && y < $0.y + $0.h }
            guard let original = windows.first(where: contains), now.first(where: contains) == original else { return false }
        }
        return true
    }
}
