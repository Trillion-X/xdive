import AppKit
import Testing
@testable import XdiveClient

@MainActor @Suite struct WhoFilmsTests {
    private let obs = "[scr] OBS Studio (com.obsproject.obs-studio)", zoom = "[scr] zoom.us (us.zoom.xos)"

    private func line(_ list: String) -> String {
        #"{"eventMessage":"Sorted active attributions from SystemStatus update: [\#(list)]","category":"sensor-indicators"}"#
    }

    /// Says these lists one after the other, each after so many seconds, and goes on reading.
    private func says(_ lists: [(after: Double, list: String)]) -> [String] {
        ["/bin/sh", "-c", lists.map { "sleep \($0.after); printf '%s\\n' '\(line($0.list))'" }.joined(separator: "; ") + "; exec sleep 600"]
    }

    private func until(_ done: () -> Bool) async throws {
        for _ in 0..<1000 where !done() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(done())
    }

    private func apps(_ list: String) -> Set<WhoFilms.App>? { WhoFilms.list(in: Data(line(list).utf8)).flatMap(WhoFilms.apps) }

    @Test func theListIsReadAsMacOSWritesIt() {
        let all = "[mic] node (), [mic] T3 Code (Nightly) (com.t3tools.t3code), [cam] OBS Studio (com.obsproject.obs-studio), \(obs), "
            + "[scr] T3 Code (Nightly) (com.t3tools.t3code), [aud] OBS Studio (com.obsproject.obs-studio)"
        #expect(apps(all) == [.init(name: "OBS Studio", id: "com.obsproject.obs-studio"), .init(name: "T3 Code (Nightly)", id: "com.t3tools.t3code")])
        #expect(apps("") == [])
        for other in ["Filtering the log data", #"{"eventMessage":"SystemStatus attributed attribution to nil"}"#, ""] {
            #expect(WhoFilms.list(in: Data(other.utf8)) == nil)
        }
    }

    /// A later macOS may write it another way. Then nobody knows, and the wall stays out.
    @Test func aListThatCannotBeReadIsNotAnEmptyOne() async throws {
        for odd in ["screen: OBS Studio", "\(obs), screen: zoom", "zoom, \(obs)"] { #expect(apps(odd) == nil) }
        #expect(WhoFilms.apps(in: "Sorted active attributions: none") == nil)
        let films = WhoFilms(command: says([(0, ""), (0.3, "screen: zoom")]))
        var heard: [Set<WhoFilms.App>?] = []
        let hears = films.$apps.sink { heard.append($0) }
        defer { hears.cancel() }
        films.start()
        try await until { heard.count == 3 }
        #expect(heard == [nil, [], nil])
    }

    @Test func whoeverFilmsIsKnownAtOnceAndGoneWhenItEnds() async throws {
        let films = WhoFilms(command: says([(0, "\(zoom), \(obs)"), (0.2, obs)]))
        var heard: [Int?] = []
        let hears = films.$apps.sink { heard.append($0?.count) }
        defer { hears.cancel() }
        films.start()
        try await until { heard.count == 3 }
        #expect(heard == [nil, 2, 1] && films.apps?.map(\.name) == ["OBS Studio"])
    }

    @Test(arguments: [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification, NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification])
    func whatWasKnownBeforeTheMacSleptIsForgotten(_ name: Notification.Name) async throws {
        let workspace = NotificationCenter(), sign = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: sign) }
        // macOS speaks again only when the test says so, however busy the computer is.
        let script = "echo '\(line(""))'; while [ ! -e '\(sign.path)' ]; do sleep 0.05; done; echo '\(line(zoom))'; exec sleep 600"
        let watch = RecordingWatch(running: { [] }, films: WhoFilms(command: ["/bin/sh", "-c", script], workspace: workspace), waits: .seconds(600))
        watch.start()
        defer { watch.stop() }
        try await until { watch.now.isEmpty }
        workspace.post(name: name, object: nil)
        #expect(watch.now == [.notYet])
        try Data().write(to: sign)
        try await until { watch.now == [.app("zoom.us")] }
    }

    @Test func whenMacOSSaysNothingItIsAskedAgainTheNextTime() async throws {
        let films = WhoFilms(command: ["/bin/sh", "-c", "exit 64"])
        films.start()
        try await Task.sleep(for: .milliseconds(100))
        #expect(films.apps == nil)
        films.start()
        #expect(films.apps == nil)
    }

    /// OBS films for its own preview, and xDive for the wall itself. Neither of them shows it to anybody.
    @Test func everybodyWhoFilmsCountsButOBSAndXdive() async throws {
        let own = Bundle.main.bundleIdentifier.map { ", [scr] xdive (\($0))" } ?? ""
        let films = WhoFilms(command: says([(0.1, "\(obs), \(zoom)\(own)"), (0.2, "[scr] Screenshot (com.apple.screencaptureui)")]))
        let watch = RecordingWatch(running: { [] }, films: films)
        #expect(watch.now.isEmpty)
        var heard: [Set<RecordingWatch.Use>] = []
        let hears = watch.$now.sink { heard.append($0) }
        defer { hears.cancel() }
        watch.start()
        defer { watch.stop() }
        #expect(watch.now == [.notYet], "Until macOS has said it, nobody can know.")
        try await until { watch.now == [.recording] }
        #expect(heard == [[], [.notYet], [.app("zoom.us")], [.recording]])
        watch.stop()
        #expect(watch.now.isEmpty)
        watch.start()
        #expect(watch.now == [.recording], "It goes on listening while the wall is closed.")
    }

    @Test func aMacThatDoesNotSayItIsNotTakenForOneWhereNobodyFilms() async throws {
        let watch = RecordingWatch(running: { [] }, films: WhoFilms(command: ["/bin/sh", "-c", "exit 64"]), waits: .milliseconds(100))
        watch.start()
        defer { watch.stop() }
        try await until { watch.now == [.nobodySays] }
    }
}
