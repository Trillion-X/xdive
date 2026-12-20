import Foundation
import Testing
@testable import XdiveCore

@Suite struct ProtocolTests {
    @Test func envelopeRoundTrip() throws {
        let create = SessionCreate(
            displays: [DisplayInfo(id: 1, widthPt: 1512, heightPt: 982, scale: 2, originX: 0, originY: 0)],
            mode: .background, inputBackend: "ax+pid", targetApp: "FixtureApp")
        let env = Envelope(type: EventType.sessionCreate, session: nil, ts: 0.0, data: try JSONValue.from(create))
        let text = try env.encoded()
        #expect(text.contains("\"type\":\"session.create\""))
        #expect(text.contains("\"modes\":[\"dry-run\",\"background\"]"))
        let back = try Envelope.decode(text)
        #expect(back == env)
        let p = try back.payload(SessionCreate.self)
        #expect(p.displays.first?.width_pt == 1512)
        #expect(p.mode == "background")
    }

    @Test func decodeBrainCommands() throws {
        let text = """
        {"type":"computer.commands","id":"evt_1","session":"s_1","ts":12.5,
         "data":{"cmds":[{"cmd_id":"c1","line":"click 10 20","target":{"x":10,"y":20,"display":1}},
                         {"cmd_id":"c2","line":"type \\"Jev\\"","frame_seq":7}]}}
        """
        let env = try Envelope.decode(text)
        let cmds = try env.payload(CommandsEvent.self)
        #expect(cmds.cmds.count == 2)
        #expect(cmds.cmds[0].target?.display == 1)
        #expect(cmds.cmds[1].frame_seq == 7)
        #expect(CommandParser.parse(cmds.cmds[1].line)?.command == .type(text: "Jev"))
    }

    @Test func taskUpdatedAcceptsIntIDsAndStringNotes() throws {
        let env = try Envelope.decode(#"{"type":"task.updated","id":"e","ts":1,"data":{"task_id":3,"state":"active","title":"Search","notes":"one"}}"#)
        let t = try env.payload(TaskUpdated.self)
        #expect(t.task_id == "3")
        #expect(t.notes == ["one"])
    }

    @Test func nackAndResultsEncode() throws {
        let nack = InputNack(scope: .escape, cmdIDs: ["c3", "c4"], released: ["shift", "mouse_left"])
        let v = try JSONValue.from(nack)
        #expect(v["scope"]?.string == "escape")
        #expect(v["released"]?.array?.count == 2)
        let r = CommandResults(results: [CommandResult(cmdID: "c1", ok: false, at: 1.25, error: "stale_target")])
        let rv = try JSONValue.from(r)
        #expect(rv["results"]?.array?.first?["error"]?.string == "stale_target")
    }

    @Test func labelKnownValues() {
        #expect(LabelUpdated(label: "Waiting for you").known == .waiting)
        #expect(LabelUpdated(label: "Something new").known == .working)
    }

    @Test func jsonValueNumbersStayIntegers() throws {
        let v: JSONValue = ["a": 3, "b": 1.5, "c": [true, nil, "x"]]
        let s = String(decoding: try JSONEncoder().encode(v), as: UTF8.self)
        #expect(s.contains("\"a\":3"))
        #expect(s.contains("1.5"))
        #expect(v["c"]?.array?.count == 3)
    }

    @Test func mediaFrameRoundTripBigEndian() throws {
        let f = MediaFrame(kind: .jpeg, ts: 1350.478, seq: 258, payload: Data([0xFF, 0xD8, 0xFF]))
        let data = f.encoded()
        #expect(data.count == 16)
        #expect(data[0] == 0x01)
        // seq 258 big-endian = 00 00 01 02 at bytes 9..12
        #expect(Array(data[9...12]) == [0, 0, 1, 2])
        // ts big-endian: first byte of 1350.478 as float64 is 0x40
        #expect(data[1] == 0x40)
        let back = try MediaFrame.decode(data)
        #expect(back == f)
        #expect(throws: MediaFrame.DecodeError.tooShort) { try MediaFrame.decode(Data([1, 2])) }
        #expect(throws: MediaFrame.DecodeError.unknownKind(9)) { try MediaFrame.decode(Data(repeating: 9, count: 13)) }
    }

    @Test func installedHarnessesLiveNineItemPayloadDecodesCleanly() throws {
        // Representative 9-harness payload returned by `installed_harnesses`.
        let liveJSON = #"""
        [
          {"accepts_workspace_arg":false,"app_path":"/Applications/Antigravity.app","binary_path":"/usr/local/bin/agy","category":"ide","cli_resume_flag":["--conversation"],"id":"antigravity","is_host":false,"launch_kind":"app","name":"Antigravity","provider":"antigravity","terminal":null},
          {"accepts_workspace_arg":false,"app_path":"/Applications/Claude.app","binary_path":"/usr/local/bin/claude","category":"cli","cli_resume_flag":["--resume"],"id":"claude-code","is_host":false,"launch_kind":"terminal","name":"Claude Code","provider":"claude","terminal":"terminal"},
          {"accepts_workspace_arg":false,"app_path":"/Applications/ChatGPT.app","binary_path":"/usr/local/bin/codex","category":"cli","cli_resume_flag":["resume"],"id":"codex","is_host":false,"launch_kind":"terminal","name":"Codex","provider":"openai","terminal":"terminal"},
          {"accepts_workspace_arg":true,"app_path":"/Applications/Cursor.app","binary_path":"/usr/local/bin/cursor","category":"ide","cli_resume_flag":["--resume"],"id":"cursor","is_host":false,"launch_kind":"app","name":"Cursor","provider":"cursor","terminal":null},
          {"accepts_workspace_arg":false,"app_path":"/Applications/T3 Code (Nightly).app","binary_path":"/usr/local/bin/t3","category":"ide","cli_resume_flag":["--thread"],"id":"t3-code","is_host":false,"launch_kind":"app","name":"T3 Code","provider":"t3-code","terminal":null},
          {"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/gemini","category":"cli","cli_resume_flag":["--resume"],"id":"gemini-cli","is_host":false,"launch_kind":"terminal","name":"Gemini CLI","provider":"gemini","terminal":"terminal"},
          {"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/hermes","category":"orchestrator","cli_resume_flag":["--session"],"id":"hermes","is_host":false,"launch_kind":"terminal","name":"Hermes","provider":"hermes","terminal":"terminal"},
          {"accepts_workspace_arg":false,"app_path":null,"binary_path":"/usr/local/bin/opencode","category":"cli","cli_resume_flag":["--session"],"id":"opencode","is_host":false,"launch_kind":"terminal","name":"OpenCode","provider":"opencode","terminal":"terminal"},
          {"app_path":"/System/Applications/Utilities/Terminal.app","binary_path":null,"category":"terminal","id":"terminal","is_host":false,"launch_kind":"terminal","name":"Terminal","provider":"local","terminal":"terminal"}
        ]
        """#
        let decoded = try JSONDecoder().decode([InstalledHarnessItem].self, from: Data(liveJSON.utf8))
        #expect(decoded.count == 9)
        #expect(decoded.map(\.id) == [
            "antigravity", "claude-code", "codex", "cursor", "t3-code",
            "gemini-cli", "hermes", "opencode", "terminal",
        ])
        let agy = try #require(decoded.first(where: { $0.id == "antigravity" }))
        #expect(agy.app_path == "/Applications/Antigravity.app")
        #expect(agy.accepts_workspace_arg == false)
        #expect(agy.cli_resume_flag == ["--conversation"])
        #expect(agy.terminal == nil)

        let terminal = try #require(decoded.first(where: { $0.id == "terminal" }))
        #expect(terminal.binary_path == nil)
        #expect(terminal.accepts_workspace_arg == nil)
        #expect(terminal.cli_resume_flag == nil)
        #expect(terminal.terminal == "terminal")
    }
}
