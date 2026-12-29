import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import XdiveClient

/// Computers that are only a small shell script here. Nothing goes over the network.
@MainActor @Suite final class OwnComputersTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent("own-computers-\(UUID().uuidString)")

    init() throws { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: folder) }

    /// Writes down that it started, every question, and that it ended.
    private func computer(_ name: String, screen: Bool = false, answers file: String) -> OwnComputer {
        computer(name, screen: screen, "echo started >> \"$0\"; while read q; do echo \"$q\" >> \"$0\"; cat '\(file)'; done; echo ended >> \"$0\"")
    }

    private func computer(_ name: String, screen: Bool = false, _ script: String) -> OwnComputer {
        OwnComputer(name: name, ssh: ["/bin/sh", "-c", script, folder.appendingPathComponent(name).path], screen: screen)
    }

    private func log(_ name: String) -> [String] {
        ((try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    private func answer(_ said: [String: Any] = [:], picture: Data = Data()) throws -> String {
        let file = folder.appendingPathComponent(UUID().uuidString)
        var whole: [String: Any] = ["busy": 0, "jobs": [Any](), "programs": [Any](), "ready": [Any](), "picture": picture.count]
        whole.merge(said) { $1 }
        try (JSONSerialization.data(withJSONObject: whole) + Data([10]) + picture).write(to: file)
        return file.path
    }

    private func jpeg(_ width: Int, _ height: Int) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        context.setFillColor(CGColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let data = NSMutableData()
        let to = try #require(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, try #require(context.makeImage()), nil)
        #expect(CGImageDestinationFinalize(to))
        return data as Data
    }

    private func watching(_ computers: OwnComputer..., patience: Double = 5) -> OwnComputers {
        OwnComputers(computers, pace: .init(wall: 0.05, open: 0.02, patience: patience, again: [0.05, 0.1, 0.2], grace: 0.2), script: "")
    }

    private func until(_ what: String, _ isSo: () -> Bool) async throws {
        for _ in 0..<1000 where !isSo() { try await Task.sleep(for: .milliseconds(10)) }
        #expect(isSo(), "\(what)")
    }

    // MARK: What the person wrote down

    @Test func theFileSaysWhichComputersThereAreAndInWhichOrder() throws {
        let file = folder.appendingPathComponent("computers.json")
        #expect(OwnComputer.mine(file).isEmpty, "no file")
        try Data().write(to: file)
        #expect(OwnComputer.mine(file).isEmpty, "an empty one")
        try Data(#"[{"name": "Studio Mac", "ssh": ["ssh", "studio"], "screen": true, "jobs": "jobs --json", "answers": {"Listening": 8080}}, {"name": "Build 1"}]"#.utf8).write(to: file)
        #expect(OwnComputer.mine(file) == [OwnComputer(name: "Studio Mac", ssh: ["ssh", "studio"], screen: true, jobs: "jobs --json", answers: ["Listening": 8080]), OwnComputer(name: "Build 1")])
        try Data(#"[{"name": "Studio Mac"}, {"ssh": "#.utf8).write(to: file)
        #expect(OwnComputer.mine(file).isEmpty, "a broken one")
    }

    @Test func everyComputerIsThereOnce() {
        #expect(watching(OwnComputer(name: "Build 1"), OwnComputer(name: "Build 2"), OwnComputer(name: "Build 1", screen: true)).all.map(\.id) == ["Build 1", "Build 2"])
    }

    /// A shell stands in for ssh: both hand one text to a shell.
    @Test(arguments: [nil, ["/bin/sh", "-c"]] as [[String]?]) func theReaderGetsItsEntryWordForWord(_ ssh: [String]?) async throws {
        let echo = """
            import json, sys
            for line in sys.stdin:
                print(json.dumps({"busy": 0, "jobs": [], "programs": [], "ready": [json.loads(sys.argv[1])["jobs"], 'it\\'s "$HOME"'], "picture": 0}))
            """
        #expect(OwnComputer(name: "PC", ssh: ["ssh", "pc"], reader: "look ask").command("script") == ["ssh", "pc", "look ask"])
        let entry = OwnComputer(name: "Studio Mac", ssh: ssh, jobs: #"echo 'a b' "$HOME" \ é"#)
        let line = try #require(ComputerLine(entry.command(echo), grace: 0.2))
        #expect(await line.ask(0, within: 10)?.ready == [#"echo 'a b' "$HOME" \ é"#, #"it's "$HOME""#])
        line.hangUp()
    }

    @Test func theReaderComesWithTheApp() {
        #expect(OwnComputer.script?.contains("sys.stdin") == true)
    }

    @Test func aJobWithoutANameShowsItsScriptAndNoOtherWord() async throws {
        let jobs = """
            [{"what": "bash /Users/me/night/job.sh --key abc/def", "seconds": 5}, {"what": "swift test --token abc/def"},
             {"what": "env KEY=abc/def node there.mjs abc/def"}, {"what": "shop: new-door, tests 2 of 4", "seconds": 7}]
            """
        let script = try #require(OwnComputer.script), here = OwnComputer(name: "Here", jobs: "echo '\(jobs)'")
        let line = try #require(ComputerLine(here.command(script), grace: 0.2))
        #expect(await line.ask(0, within: 20)?.jobs.map(\.what) == ["shop: new-door, tests 2 of 4", "night/job.sh", "swift test", "there.mjs"])
        line.hangUp()
    }

    // MARK: The line

    @Test func anAnswerBringsItsPictureAndItsWork() async throws {
        let file = try answer(["busy": 64, "jobs": [["what": "Night build", "seconds": 90, "lines": ["one", "two"]], ["what": "Upload", "seconds": NSNull(), "lines": [String]()]] as [[String: Any]],
                               "programs": [["name": "node", "share": 141, "seconds": 7]] as [[String: Any]], "ready": ["Listening"]], picture: jpeg(64, 40))
        let own = watching(computer("Studio Mac", screen: true, answers: file))
        #expect(own.all[0].state == .asking && own.all[0].last == nil)
        own.look(.wall(seen: ["Studio Mac"]))
        try await until("it answers twice") { own.all[0].version > 2 }
        own.look(.nobody)
        let last = try #require(own.all[0].last)
        #expect(own.all[0].state == .answers && own.all[0].isAtWork && last.busy == 64)
        #expect(last.picture?.width == 64 && last.picture?.height == 40)
        #expect(last.jobs == [.init(what: "Night build", seconds: 90, lines: ["one", "two"]), .init(what: "Upload", seconds: nil, lines: [])])
        #expect(last.programs == [.init(name: "node", share: 141, seconds: 7)] && last.ready == ["Listening"])
        #expect(log("Studio Mac").contains(#"{"edge": 640}"#))
    }

    @Test func whatAComputerSaysIsCutShortAndCleaned() async throws {
        let long = String(repeating: "x", count: 5000)
        let file = try answer(["busy": 1e300, "jobs": [["what": "\u{1b}[31mNight\u{7}\n build", "seconds": 1e300, "lines": Array(repeating: long, count: 50)]] as [[String: Any]],
                               "programs": Array(repeating: ["name": long, "share": -4, "seconds": 1] as [String: Any], count: 50), "ready": Array(repeating: "Listening", count: 50)])
        let line = try #require(ComputerLine(computer("Build 1", answers: file).command(""), grace: 0.2))
        let said = try #require(await line.ask(0, within: 5))
        line.hangUp()
        #expect(said.busy == 100 && said.jobs[0].what == "[31mNight build")
        #expect(said.jobs[0].lines.count == 20 && said.jobs[0].lines.allSatisfy { $0.count == 200 })
        #expect(said.programs.count == 20 && said.programs[0].name.count == 200 && said.programs[0].share == 0 && said.ready.count == 20)
    }

    @Test func nonsenseEndsTheLine() async throws {
        let notAPicture = try answer(picture: Data("not a picture".utf8)), tooBig = try answer(["picture": 31 << 20])
        let scripts = [
            "words": "read q; echo hello; exec sleep 20",
            "a header without an end": "read q; exec cat /dev/zero",
            "a picture that is none": "read q; cat '\(notAPicture)'; exec sleep 20",
            "a picture that is too big": "read q; cat '\(tooBig)'; exec sleep 20",
            "an end": "read q; exit 0",
        ]
        for (what, script) in scripts {
            let line = try #require(ComputerLine(computer("Build 1", script).command(""), grace: 0.2))
            let asked = ContinuousClock.now
            #expect(await line.ask(0, within: 15)?.at == nil, "\(what)")
            #expect(asked.duration(to: .now) < .seconds(10), "\(what) isn't waited for")
            #expect(await line.ask(0, within: 15)?.at == nil, "a closed line stays closed")
        }
    }

    @Test func oneThatNeverAnswersIsSilentAndItsProgramIsEnded() async throws {
        let own = watching(computer("Build 1", "echo $$ >> \"$0\"; trap '' TERM; while :; do sleep 0.1; done"), patience: 0.3)
        own.look(.wall(seen: ["Build 1"]))
        try await until("it is given up, and tried again") { own.all[0].state == .silent && log("Build 1").count > 1 }
        #expect(own.all[0].last?.at == nil)
        own.look(.nobody)
        let started = log("Build 1").compactMap { pid_t($0) }
        try await until("nothing is left running, not even one that won't listen") { started.allSatisfy { kill($0, 0) == -1 } }
    }

    @Test func oneThatGoesSilentKeepsWhatItSaidLast() async throws {
        let file = try answer(["ready": ["Listening"]])
        let own = watching(computer("Build 1", "[ -e \"$0\" ] && exit; echo started > \"$0\"; read q; cat '\(file)'"))
        own.look(.wall(seen: ["Build 1"]))
        try await until("it answered, and then no more") { own.all[0].state == .silent }
        own.look(.nobody)
        #expect(own.all[0].last?.ready == ["Listening"])
    }

    @Test func onlyWhatSomebodyLooksAtIsAsked() async throws {
        let file = try answer(), own = watching(computer("Studio Mac", screen: true, answers: file), computer("Build 1", answers: file), computer("Build 2", answers: file))
        own.look(.wall(seen: ["Studio Mac", "Build 1"]))
        try await until("both answer") { own.all[0].state == .answers && own.all[1].state == .answers }
        #expect(log("Build 2").isEmpty, "it is out of sight")

        own.look(.open("Studio Mac"))
        try await until("the other one closes") { log("Build 1").last == "ended" }
        try await until("it is asked for a sharp picture") { log("Studio Mac").contains(#"{"edge": 1728}"#) }
        #expect(log("Studio Mac").filter { $0 == "started" }.count == 1, "it keeps its line")
        #expect(!log("Build 1").contains(#"{"edge": 640}"#), "one without a screen is asked for no picture")

        own.look(.nobody)
        try await until("the last one closes") { log("Studio Mac").last == "ended" }
        #expect(own.all[0].state == .answers && own.all[0].last != nil)
    }
}
