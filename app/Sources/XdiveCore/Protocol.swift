import Foundation

/// Client <-> brain wire contract (protocol v1).
public enum EventType {
    // client -> brain
    public static let sessionCreate = "session.create"
    public static let inputTextAppend = "input.text.append"
    public static let inputAudioEnd = "input.audio.end"
    /// The mic closes (paused) or opens: {"state": "paused" | "open", "how": who wrote it} (R146).
    public static let micSet = "mic.set"
    public static let commandResults = "computer.command.results"
    public static let inputNack = "computer.input.nack"
    public static let taskActivate = "task.activate"
    public static let taskDismiss = "task.dismiss"
    public static let taskFinish = "task.finish"
    public static let confirmReply = "confirm.reply"
    public static let clientState = "client.state"
    public static let mediaFrameMeta = "media.frame.meta"
    public static let liveStart = "live.start"
    public static let liveStop = "live.stop"
    public static let axResult = "ax.result"
    public static let axElements = "ax.elements"
    public static let routinesSet = "routines.set"
    /// {agent name -> voice row id}: the voice each agent's say lines are spoken in ("xdive" = the planner).
    public static let voicesSet = "voices.set"
    public static let seatsSet = "seats.set"
    /// Type an answer into the focused field (safety gate and mode apply).
    public static let answerInsert = "answer.insert"
    /// The user cleared, dismissed or paused drawings, or one moved (docs/draw.md).
    /// The user names an agent from agents.updated ("": back to its own name).
    public static let agentName = "agent.name"
    /// The app's monotonic clock at send; the brain answers with clock.sync.reply (D11, brain side first).
    public static let clockSync = "clock.sync"
    /// Virtual display / surface status report (client -> brain).
    public static let sessionSurface = "session.surface"
    /// The desktops the AIs have, and whose (client -> brain).
    public static let desktops = "desktops"
    /// A room this Mac shares (room-messages.md): a friend's sealed message, someone left, and what the owner's screen shows.
    public static let roomMessageIn = "room.message.in"
    public static let roomPersonLeft = "room.person.left"
    public static let roomItemLocal = "room.item.local"
    public static let userSettingsReport = "user_settings.report"
    // brain -> client
    public static let liveState = "live.state"
    public static let liveTranscript = "live.transcript"
    public static let liveActivity = "live.activity"
    public static let axQuery = "ax.query"
    /// The agents connected to the brain over MCP, whenever that list changes.
    public static let agentsUpdated = "agents.updated"
    /// Every actor row as it is now: name, voice, what it works on, whether it speaks (the Teammates list).
    public static let actorsUpdated = "actors.updated"
    /// Canonical screen-layer placed items (tools/drive-the-screen put-item.mjs): persistent on-screen text, badges, cards.
    public static let placedUpdated = "placed.updated"
    public static let sessionCreated = "session.created"
    public static let labelUpdated = "computer.label.updated"
    /// The brain ended an utterance on silence (session.create end_on_silence_ms).
    public static let inputAudioEnded = "input.audio.ended"
    /// The brain's mic state, once per change (answers mic.set, or a pause the voice or a control row made).
    public static let micState = "mic.state"
    /// A person's mouse or key input is in use, so an act line was refused and nothing was posted (hands win).
    public static let pointerTaken = "pointer.taken"
    public static let commands = "computer.commands"
    /// Marks an AI draws on the screen, and takes away (MarkMessages.swift).
    public static let markShow = "mark.show"
    public static let markClear = "mark.clear"
    /// How an AI changes cursors when the person asks for it (CursorMessages.swift).
    public static let cursorChange = "cursor.change"
    public static let safetyStarted = "computer.safety.started"
    public static let safetyFinished = "computer.safety.finished"
    public static let confirmRequest = "confirm.request"
    /// The AI that asked is gone or no longer waits.
    public static let confirmWithdrawn = "confirm.withdrawn"
    public static let inkDraw = "ink.draw"
    public static let say = "say"
    public static let taskUpdated = "task.updated"
    /// A job's live-watch page, sent once when the brain first sees the job (WatchLink).
    public static let watchLink = "watch.link"
    public static let clockReport = "clock.report"
    /// The brain's answer to clock.sync: the app's clock echoed and the brain's clock at receive.
    public static let clockSyncReply = "clock.sync.reply"
    /// Speech was heard while `Only my voice` was on, but it did not match the enrolled voiceprint.
    public static let voiceGateRejected = "voice_gate_rejected"
    /// Open trigger-dispatched host operation (e.g. "undock", "dock", "show_everyone", custom profile triggers).
    public static let triggerOperation = "trigger.operation"
    /// Explicit surface placement update from profile/control trigger.
    public static let surfacePlacement = "surface.placement"
    /// Live runtime update of mode, target app, capture mode, or drive consent (brain -> client).
    public static let sessionConfigure = "session.configure"
    /// An AI looks at its own desktop, or has not for a while (brain -> client).
    public static let desktopLook = "desktop.look"
    public static let desktopRest = "desktop.rest"
    /// For a room this Mac shares: a sealed message for the friends, a friend's cursor, or host-approved friend control input.
    public static let roomMessageOut = "room.message.out"
    public static let roomCursorShow = "room.cursor.show"
    public static let roomCursorForget = "room.cursor.forget"
    public static let roomControlInput = "room.control.input"
    public static let userSettingsUpdated = "user_settings.updated"
    public static let windowPolicyUpdated = "window_policy.updated"
    public static let compiledBindingsUpdated = "compiled_bindings.updated"
    public static let compiledLeasesUpdated = "compiled_leases.updated"
    /// An AI was held back: the person has Preview or Guide picked.
    public static let modeHeld = "mode.held"
    public static let voiceSubstitution = "voice.substitution"
    public static let error = "error"
}

/// `{"type", "id", "session", "ts", "data"}`.
public struct Envelope: Codable, Equatable, Sendable {
    public var type: String
    public var id: String
    public var session: String?
    public var ts: Double
    public var data: JSONValue

    public init(type: String, id: String = Envelope.newID(), session: String? = nil, ts: Double, data: JSONValue = [:]) {
        self.type = type
        self.id = id
        self.session = session
        self.ts = ts
        self.data = data
    }

    public static func newID() -> String {
        "evt_" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20).lowercased()
    }

    public func encoded() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try enc.encode(self), as: UTF8.self)
    }

    public static func decode(_ text: String) throws -> Envelope {
        try JSONDecoder().decode(Envelope.self, from: Data(text.utf8))
    }

    /// Decode `data` into a typed payload.
    public func payload<T: Decodable>(_ type: T.Type) throws -> T { try data.decode(type) }
}

// MARK: - Typed payloads (client -> brain)

/// Host-approved guest control event forwarded by the service through ONE Door (`room.control.input`, H4/H6).
public struct RoomControlInputFrame: Codable, Equatable, Sendable {
    public var room_id: String
    public var surface_id: String
    public var from_actor: String
    public var stop_generation: UInt64
    public var kind: String
    public var u: Double?
    public var v: Double?
    public var u2: Double?
    public var v2: Double?
    public var screen_x: Double?
    public var screen_y: Double?
    public var screen_x2: Double?
    public var screen_y2: Double?
    public var button: String?
    public var clicks: Int?
    public var dx: Int?
    public var dy: Int?
    public var key: String?
    public var text: String?
    public var modifiers: [String]?

    public init(
        room_id: String,
        surface_id: String,
        from_actor: String,
        stop_generation: UInt64,
        kind: String,
        u: Double? = nil,
        v: Double? = nil,
        u2: Double? = nil,
        v2: Double? = nil,
        screen_x: Double? = nil,
        screen_y: Double? = nil,
        screen_x2: Double? = nil,
        screen_y2: Double? = nil,
        button: String? = nil,
        clicks: Int? = nil,
        dx: Int? = nil,
        dy: Int? = nil,
        key: String? = nil,
        text: String? = nil,
        modifiers: [String]? = nil
    ) {
        self.room_id = room_id
        self.surface_id = surface_id
        self.from_actor = from_actor
        self.stop_generation = stop_generation
        self.kind = kind
        self.u = u
        self.v = v
        self.u2 = u2
        self.v2 = v2
        self.screen_x = screen_x
        self.screen_y = screen_y
        self.screen_x2 = screen_x2
        self.screen_y2 = screen_y2
        self.button = button
        self.clicks = clicks
        self.dx = dx
        self.dy = dy
        self.key = key
        self.text = text
        self.modifiers = modifiers
    }
}

public struct DisplayInfo: Codable, Equatable, Sendable {
    public var id: UInt32
    public var width_pt: Double
    public var height_pt: Double
    public var scale: Double
    public var origin: [Double]  // [x, y] in Quartz global points (top-left origin)

    public init(id: UInt32, widthPt: Double, heightPt: Double, scale: Double, originX: Double, originY: Double) {
        self.id = id
        self.width_pt = widthPt
        self.height_pt = heightPt
        self.scale = scale
        self.origin = [originX, originY]
    }
}

public enum InputMode: String, Codable, CaseIterable, Sendable {
    case dryRun = "dry-run"
    case background
    case drive
    /// Explain, point and draw; never act. The executor refuses every acting
    /// command in this mode (Command.isGuideSafe) and posts no OS event.
    case guide

    /// Background and Drive post input events, which macOS allows only with Accessibility.
    public var postsInput: Bool { self == .background || self == .drive }

    /// The modes this client can run, so any client of its session (the app, an MCP agent) may pick one: the modes that
    /// post no input always, the ones that do only with Accessibility. Drive still needs the app's own consent, which
    /// the brain checks on every switch (drive_consent).
    public static func offered(accessibility: Bool) -> [InputMode] {
        allCases.filter { !$0.postsInput || accessibility }
    }
}

public struct SessionCreate: Codable, Equatable, Sendable {
    public var client: String
    public var displays: [DisplayInfo]
    public var modes: [String]
    public var mode: String
    public var input_backend: String
    public var target_app: String?
    /// "screen" (whole display) or "app" (Private mode: only target_app's windows).
    public var capture: String?
    /// false: the user turned confirmations off; the brain asks only before
    /// quitting an app or closing a window or tab.
    public var confirmations: Bool?
    /// Optional features this client implements: "ax.query", "live", "voice.out",
    /// "draw" (shapes, ink and the answer card), "draw.visible" (drawings are in the frames).
    public var capabilities: [String]?

    /// `offered`: the other modes this client can run (InputMode.offered); the session always offers dry-run and `mode`.
    public init(client: String = Xdive.clientName, displays: [DisplayInfo], mode: InputMode, offered: [InputMode] = [],
                inputBackend: String, targetApp: String? = nil,
                capture: CaptureMode = .defaultMode, confirmations: Bool = true,
                capabilities: [String]? = Xdive.capabilities) {
        self.client = client
        self.displays = displays
        let modes = Set(offered + [.dryRun, mode])
        self.modes = InputMode.allCases.filter(modes.contains).map(\.rawValue)
        self.mode = mode.rawValue
        self.input_backend = inputBackend
        self.target_app = targetApp
        self.capture = capture.rawValue
        self.confirmations = confirmations ? nil : false
        self.capabilities = capabilities
    }
}

public struct SessionConfigure: Codable, Equatable, Sendable {
    public var mode: String? = nil
    public var target_app: String? = nil
    public var clear_target_app: Bool? = nil
    public var capture_mode: String? = nil
    public var drive_consent: Bool? = nil
    public var surface: String? = nil
    public var actor_id: String? = nil
    public var actor_name: String? = nil
    /// The chat it is: one chat can have several connections.
    public var actor_session: String? = nil
    public var virtual_width: Int? = nil
    public var virtual_height: Int? = nil
    public var detach_virtual: Bool? = nil
    public var place_app_on_virtual: String? = nil
    public var create_new_window: Bool? = nil
}

public struct SessionSurfaceReport: Codable, Equatable, Sendable {
    public var actor_id: String
    public var surface: String
    public var display_id: UInt32
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double
    public var available: Bool
    public var placed_app: String? = nil
    public var placed_ok: Bool? = nil
    public var error: String? = nil

    public init(
        actor_id: String,
        surface: String,
        display_id: UInt32,
        x: Double,
        y: Double,
        width: Double,
        height: Double,
        available: Bool,
        placed_app: String? = nil,
        placed_ok: Bool? = nil,
        error: String? = nil
    ) {
        self.actor_id = actor_id
        self.surface = surface
        self.display_id = display_id
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.available = available
        self.placed_app = placed_app
        self.placed_ok = placed_ok
        self.error = error
    }
}

// MARK: - Live mode (README: Live mode)

/// Live backends resolved dynamically from `tools/route-model-calls/read-data/vendors.json`.
public enum LiveProviders {
    public static var appDefault: String { XdiveDataRegistry.liveProviderDefaults().defaultSpec }
    public static var appVendors: Set<String> { XdiveDataRegistry.liveProviderDefaults().vendors }

    /// `spec` when the app may use it, else the default.
    public static func forApp(_ spec: String?) -> String {
        guard let s = spec, let vendor = s.split(separator: ":").first.map(String.init),
              appVendors.contains(vendor.lowercased()) else { return appDefault }
        return s
    }
}

/// One line of `xdive speech-model install` output.
public enum SpeechModelState: Equatable, Sendable {
    case checking, unavailable, missing, ready
    case downloading(Double)
    case failed(String)

    public init?(line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        switch parts.first {
        case "unavailable": self = .unavailable
        case "missing": self = .missing
        case "ready": self = .ready
        case "progress":
            guard parts.count == 2, let p = Double(parts[1]) else { return nil }
            self = .downloading(min(1, max(0, p)))
        case "error": self = .failed(parts.count == 2 ? parts[1] : "The speech model could not be installed.")
        default: return nil
        }
    }

    /// Why `xdive speech-model remove` failed, or nil when it removed the
    /// model (exit status 0). The tool prints `error <reason>` and exits 1
    /// when files stay behind; without such a line the reason is a general one.
    public static func removalError(succeeded: Bool, output: [String]) -> String? {
        if succeeded { return nil }
        for line in output.reversed() where line.hasPrefix("error ") {
            if case .failed(let why)? = SpeechModelState(line: line), !why.isEmpty { return why }
        }
        return "The speech model could not be removed."
    }
}

public struct LiveStart: Codable, Equatable, Sendable {
    public var request_id: String? = nil
    public var provider: String?
    /// Play the live model's voice. Spoken replies are opt-in: the brain sends
    /// no voice unless this is true.
    public var speak: Bool?
    public init(provider: String? = nil, speak: Bool? = nil) {
        self.provider = provider
        self.speak = speak
    }
}

public struct LiveState: Codable, Equatable, Sendable {
    public var request_id: String? = nil
    public var stream_generation: UInt64? = nil
    public var on: Bool
    public var provider: String?
    public var fps: Double?
    public var error: String?
    public var message: String? = nil
    /// Why the service stopped by itself. "quiet": nobody has said anything for a while.
    public var reason: String?
}

public struct LiveTranscript: Codable, Equatable, Sendable {
    public struct Speaker: Codable, Equatable, Sendable {
        public var name: String?
        public var sure: Bool
        public var checked: Bool
    }
    public var speaker: Speaker? = nil
    public var role: String  // user | agent
    public var text: String
    public var final: Bool?
    public var partial: Bool?
    public var isPartial: Bool { partial == true || final == false }
}

public struct LiveActivity: Codable, Equatable, Sendable {
    public var who: String  // user | agent
    public var active: Bool
    public var interrupted: Bool?
}

public struct AXQuery: Codable, Equatable, Sendable {
    public var query_id: String
    public var app: String?
}

/// One actionable element, frame in screenshot pixels of the latest frame.
public struct AXElementInfo: Codable, Equatable, Sendable {
    public var role: String
    public var title: String?
    public var label: String?
    public var placeholder: String?
    public var id: String?
    public var value: String?
    public var x: Int
    public var y: Int
    public var w: Int
    public var h: Int
    /// Element-table id (`ax.elements` only).
    public var n: Int?
    /// false when the element is disabled (`ax.elements` only; omitted when enabled).
    public var enabled: Bool?
    /// AX help text (tooltip): the name of many icon buttons.
    public var help: String?
    /// For an element with no name: its nearest named ancestor (not a window).
    public var ancestor: String?
    /// The title and text of the sheet, dialog or alert it sits in.
    public var dialog: String?
    /// The open menu, popover, sheet or dialog it sits in (`ElementContext.layer`), on top of the app.
    public var layer: String?
    /// The program the element is in (its name), on a whole-screen read.
    public var app: String?
    /// The nearest thing around it with a name, else its window's title.
    public var inside: String?
    /// Local to one read. Fields in two drafts with the same title must never be mixed.
    public var windowGroup: String?
    public init(role: String, title: String? = nil, label: String? = nil, placeholder: String? = nil, id: String? = nil, value: String? = nil,
                x: Int, y: Int, w: Int, h: Int, n: Int? = nil, enabled: Bool? = nil,
                help: String? = nil, ancestor: String? = nil, dialog: String? = nil, layer: String? = nil,
                app: String? = nil, inside: String? = nil) {
        self.app = app
        self.inside = inside
        self.n = n
        self.layer = layer
        self.enabled = enabled
        self.help = help
        self.ancestor = ancestor
        self.dialog = dialog
        self.role = role
        self.title = title
        self.label = label
        self.placeholder = placeholder
        self.id = id
        self.value = value
        self.x = x
        self.y = y
        self.w = w
        self.h = h
    }
}

/// What a key would press: the thing that has the keyboard, and the button Return presses in its window.
public struct AXKeyboard: Codable, Equatable, Sendable {
    public var on: AXElementInfo?
    public var `return`: AXElementInfo?
    /// The title of its window.
    public var window: String?
    public init(on: AXElementInfo?, return: AXElementInfo?, window: String? = nil) { (self.on, self.return, self.window) = (on, `return`, window) }
}

public struct AXResult: Codable, Equatable, Sendable {
    public var query_id: String
    public var app: String?
    public var elements: [AXElementInfo]
    /// The app's window rectangles [x, y, w, h] in frame pixels, front first.
    public var windows: [[Int]]?
    /// Which of `windows`, counted from 0, belong to an app that is closed to AIs. Absent: none.
    public var closed: [Int]?
    /// [width, height] of the frame these pixel coordinates belong to.
    public var frame: [Int]?
    /// The id of the numbered table the elements' `n` belong to.
    public var table: String?
    /// Where a press without a place would land, in frame pixels; absent when that is not on this display.
    public var pointer: [Int]?
    /// Where the person's own pointer is, in frame pixels; absent when that is not on this display.
    public var persons_pointer: [Int]?
    /// Absent when nothing has it, or it isn't on this display.
    public var keyboard: AXKeyboard?
    /// True only when something was left out.
    public var truncated: Bool?
    /// True while a program that was just asked for its names doesn't say them yet: a moment later there is more.
    public var coming: Bool?
    /// Instead of a list, why none was read (`accessibility_off`).
    public var error: String?
    public init(queryID: String, app: String?, elements: [AXElementInfo], windows: [[Int]]? = nil, frame: [Int]? = nil,
                table: String? = nil, pointer: [Int]? = nil, truncated: Bool? = nil, error: String? = nil) {
        query_id = queryID
        self.app = app
        self.elements = elements
        self.windows = windows
        self.frame = frame
        self.table = table
        self.pointer = pointer
        self.truncated = truncated
        self.error = error
    }
}

/// `ax.elements`: the target app's numbered element table, pushed after the
/// frame it was read for. `unchanged: true` (no `elements`) says table
/// `table` still holds for frame `frame_seq`.
public struct AXElements: Codable, Equatable, Sendable {
    public var table: String
    public var frame_seq: UInt32
    public var frame: [Int]  // [w, h] of the frame the rects are in
    public var elements: [AXElementInfo]?
    public var truncated: Bool?
    public var unchanged: Bool?
    public init(table: String, frameSeq: UInt32, frame: [Int], elements: [AXElementInfo]?, truncated: Bool? = nil, unchanged: Bool? = nil) {
        self.table = table
        frame_seq = frameSeq
        self.frame = frame
        self.elements = elements
        self.truncated = truncated
        self.unchanged = unchanged
    }
}

public struct CommandResult: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var ok: Bool
    public var at: Double
    public var error: String?
    public var observed: JSONValue?

    public init(cmdID: String, ok: Bool, at: Double, error: String? = nil, observed: JSONValue? = nil) {
        self.cmd_id = cmdID
        self.ok = ok
        self.at = at
        self.error = error
        self.observed = observed
    }
}

public struct CommandResults: Codable, Equatable, Sendable {
    public var results: [CommandResult]
    public init(results: [CommandResult]) { self.results = results }
}

public enum NackScope: String, Codable, Sendable {
    case userInput = "user-input"
    case escape
    case permission
}

public struct InputNack: Codable, Equatable, Sendable {
    public var scope: NackScope
    public var cmd_ids: [String]
    public var released: [String]
    public init(scope: NackScope, cmdIDs: [String], released: [String]) {
        self.scope = scope
        self.cmd_ids = cmdIDs
        self.released = released
    }
}

/// A typed request.
public struct InputTextAppend: Codable, Equatable, Sendable {
    public var text: String
    public var routine_only: Bool? = nil
    public init(text: String) { self.text = text }
}

public struct ConfirmReply: Codable, Equatable, Sendable {
    public var confirm_id: String
    public var approved: Bool
    /// Nobody answered in time.
    public var unanswered: Bool?
    /// `nil`: nobody answered, which counts as no.
    public init(confirmID: String, approved: Bool?) {
        confirm_id = confirmID
        self.approved = approved ?? false
        unanswered = approved == nil ? true : nil
    }
}

public struct ClientState: Codable, Equatable, Sendable {
    public struct Point: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }
    /// The element with keyboard focus in the target app (the frontmost app
    /// without a target): what Space or Return would press. `context` is the
    /// title and text of the dialog around it. Never a field's value.
    public struct Focus: Codable, Equatable, Sendable {
        public var role: String
        public var title: String
        public var context: String?
        /// cmd_id of the last command the client had run when it read this focus.
        public var after_cmd: String?
    }
    public var held: [String]
    public var frontmost_app: String?
    /// The bundle id of the app `frontmost_app` names, under the same rule.
    public var frontmost_bundle: String? = nil
    public var pointer: Point
    public var ax_focus: Focus?
    /// While the app holds every frame (a password field it cannot hide,
    /// or no Accessibility access): the reason, and since when (session clock).
    public var frames_held: String? = nil
    public var frames_held_since: Double? = nil
    /// The open apps no AI sees or works in, because they keep the person's passwords: their names and bundle ids.
    public var closed_apps: [String]? = nil
    public init(held: [String], frontmostApp: String?, pointerX: Double, pointerY: Double, axFocus: (role: String, title: String)? = nil,
                focusContext: String? = nil, focusAfterCmd: String? = nil) {
        self.held = held
        self.frontmost_app = frontmostApp
        self.pointer = Point(x: pointerX, y: pointerY)
        let context = focusContext.flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        self.ax_focus = axFocus.map { Focus(role: $0.role, title: $0.title, context: context, after_cmd: focusAfterCmd) }
    }
}

public struct FrameMeta: Codable, Equatable, Sendable {
    public var seq: UInt32
    public var width: Int
    public var height: Int
    public var display: UInt32
    public var scale: Double
    public var changed_rect: [Int]?  // [x, y, w, h] in frame pixels; [] = unchanged (heartbeat)
    /// Screen area the frame shows, `[x, y, w, h]` in global points, when it is
    /// a crop (the target app's windows) rather than the whole display.
    public var region: [Double]?
    /// Target-app capture: the number of the app's windows in the frame. A
    /// change (a dialog or sheet opened) always matters, however small.
    public var windows: Int?
    /// When the pixels were captured (session clock, never after the frame's
    /// ts). The brain counts a frame captured after a command's `at` as
    /// showing it, even when the frame arrives before the acknowledgement.
    public var captured: Double?
    public init(seq: UInt32, width: Int, height: Int, display: UInt32, scale: Double, changedRect: [Int]?, region: [Double]? = nil,
                windows: Int? = nil, captured: Double? = nil) {
        self.seq = seq
        self.width = width
        self.height = height
        self.display = display
        self.scale = scale
        self.changed_rect = changedRect
        self.region = region
        self.windows = windows
        self.captured = captured
    }
}

// MARK: - Typed payloads (brain -> client)

/// One voice the brain's voice server speaks in (session.created `voices`).
public struct VoiceChoice: Codable, Equatable, Hashable, Sendable {
    public var id: String
    public var label: String
    public var `default`: Bool
    /// Who speaks with it. A voice picked for an AI holds with this one.
    public var engine: String?
    public init(id: String, label: String, default: Bool = false, engine: String? = nil) {
        self.id = id
        self.label = label
        self.default = `default`
        self.engine = engine
    }
}

public struct SessionCreated: Codable, Equatable, Sendable {
    public var routines: Bool? = nil
    public var session: String
    public var brain: String?
    /// What the brain itself sends with the models picked now, and to whom ("words": "Anthropic").
    public var goes_to: Disclosure.GoesTo? = nil
    /// The Live adapter for the same choice as goes_to. Older services omit it.
    public var live_adapter: String? = nil
    /// Whether Live keeps the microphone audio on this Mac.
    public var voice_local: Bool?
    /// The brain speaks every `say` on this Mac (its voice server): the client never speaks them a second time.
    public var speaks: Bool? = nil
    /// With `speaks`: every voice the brain's voice server speaks in now (rows of its voice list, never a list in code).
    public var voices: [VoiceChoice]? = nil
    /// The brain's half of the owner proof (BrainLaunch.ownerProof), only
    /// to the app that started it. Absent from any other brain.
    public var owner_proof: String? = nil
    /// The service runs on this computer: where it takes the screen from memory (LiveScreen.swift).
    public var live_picture: String? = nil
}

public enum AgentLabel: String, Codable, CaseIterable, Sendable {
    case listening = "Listening"
    case thinking = "Thinking"
    case working = "Working"
    case paused = "Paused"
    case waiting = "Waiting for you"
    case idle = "Idle"
}

/// One agent connected to the brain over MCP (a Claude chat, Codex ...).
public struct AgentSeen: Codable, Equatable, Identifiable, Sendable {
    /// This MCP connection; new each time the agent's `xdive mcp` starts.
    public var id: String
    /// The name it answers to: the one the user gave it, else its own.
    public var name: String?
    /// What the MCP client calls itself: claude-code, codex ...
    public var kind: String?
    /// It is waiting for what the user says right now.
    public var listening: Bool
    /// The seat it sits in (its person-style name and voice), or nil before the seat is made.
    public var seat: SeatSeen?
    public init(id: String, name: String?, kind: String?, listening: Bool, seat: SeatSeen? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.listening = listening
        self.seat = seat
    }
}

/// A seat: the name an AI goes by in its chat and the voice it speaks in. `key` names it for seats.set.
public struct SeatSeen: Codable, Equatable, Sendable {
    public var key: String
    public var name: String
    public var voice: String
    public init(key: String, name: String, voice: String) {
        self.key = key
        self.name = name
        self.voice = voice
    }
}

/// One actor row, projected for the screen. The row owner decides who is an actor; the app only shows them.
public struct ActorSeen: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    /// The voice it speaks in.
    public var voice: String?
    /// What it is working on now, in the row's own words.
    public var working_on: String?
    /// Its voice is playing right now.
    public var speaking: Bool
    /// Optional provider / harness identifier (open DATA string, never a closed vendor enum).
    public var provider: String?
    /// True when actively connected to the live xdive call (`present` / MCP / live socket session);
    /// false when merely discovered passively as a disk process or transcript.
    public var on_call: Bool?
    /// True when an idle background terminal/process is marked as an idle zombie by actor discovery.
    public var is_idle_zombie: Bool?
    /// Open-DATA harness kind (e.g. any self-describing string, never a closed enum).
    public var harnessKind: String?
    /// Open-DATA modalities supported by this peer (e.g. ["audio"], ["neural-bci"], etc.).
    public var modalities: [String]?
    /// Open-DATA targets operated by this peer (e.g. ["screen"], ["robot-arm"], etc.).
    public var operatedTargets: [String]?
    /// Room identifier this peer belongs to (`nil` defaults to `"main"`).
    public var roomID: String?
    /// Optional ephemeral role tag (e.g. "referee", "scribe") — never a forced permanent boss.
    public var ephemeralRole: String?
    /// Optional active model identifier supplied by service DATA.
    public var model: String?
    /// Optional adapter identifier from the open peer catalog.
    public var adapterID: String?
    /// Harness-owned human session/thread title (never overwrites `name`).
    public var sessionTitle: String?
    /// Durable canonical identity key across transports and restarts.
    public var canonicalKey: String?
    /// Open-DATA lifecycle state (`"active"`, `"idle_ready"`, `"dormant"`, `"archived"`).
    public var lifecycle: String?
    /// Seconds elapsed since last recorded turn/activity.
    public var idleSeconds: Double?
    /// Native harness session/thread identifier for deep-linking.
    public var sessionId: String?
    /// Workspace working directory path for deep-linking and window matching.
    public var cwd: String?
    /// Canonical harness identifier from `agent-harnesses.json`.
    public var harnessId: String?
    /// Known host window title for AX window focusing and glance matching.
    public var windowTitle: String?
    /// Open-DATA capability tags declared by this peer (e.g. `["realtime_stream"]`, `["telemetry_stream"]`).
    public var capabilities: [String]?
    /// True when the service currently holds an active streaming audio/data slot for this peer.
    public var hasStreamSlot: Bool?
    /// The picture the person or the AI chose for it, "set/name". Without one it is drawn in the style everybody has.
    public var character: String?
    /// The lasting key of the AI that started it. Nobody else has one.
    public var parent: String?
    /// Every connection its chat has, and `id` is the one in use. One that xdive starts anew for each answer has another each time.
    public var connections: [String]?
    /// Whether it is working right now, or resting. Nil when nobody can tell.
    public var atWork: Bool?
    /// Its program is closed, and it stands there because they picked or pinned it. It wakes up when they speak.
    public var rests: Bool?
    /// Whether the service can deliver words to it right now. Nil when not reported.
    public var canHear: Bool?
    /// Joined locally from the activity and decision feeds. These never travel in an actor record.
    public var activity: AIAtWork? = nil
    public var question: String? = nil
    public var questionID: String? = nil

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case voice
        case working_on
        case speaking
        case provider
        case on_call
        case is_idle_zombie
        case harnessKind = "harness_kind"
        case modalities
        case operatedTargets = "operated_targets"
        case roomID = "room_id"
        case ephemeralRole = "ephemeral_role"
        case model
        case adapterID = "adapter_id"
        case sessionTitle = "session_title"
        case canonicalKey = "canonical_key"
        case lifecycle
        case idleSeconds = "idle_s"
        case sessionId = "session_id"
        case cwd
        case harnessId = "harness_id"
        case windowTitle = "window_title"
        case capabilities
        case hasStreamSlot = "has_stream_slot"
        case character
        case parent
        case connections
        case atWork = "at_work"
        case rests
        case canHear = "can_hear"
    }

    private enum Presence: String, CodingKey { case present, held, only_seen, status }

    public static func connection(_ count: Int?, held: Bool?, seenOnly: Bool?, status: String?, fallback: Bool?) -> Bool? {
        if seenOnly == true { return false }
        guard let count else { return fallback }
        return count > 0 || held == true || status == "connected"
    }

    /// Resolved call status: explicit `on_call` when provided by the brain, else inferred from live socket id or speech.
    public var isOnCall: Bool {
        if let on_call { return on_call || speaking }
        return speaking || id.hasPrefix("present:")
    }

    public init(
        id: String,
        name: String,
        voice: String?,
        working_on: String?,
        speaking: Bool,
        provider: String? = nil,
        on_call: Bool? = nil,
        is_idle_zombie: Bool? = nil,
        harnessKind: String? = nil,
        modalities: [String]? = nil,
        operatedTargets: [String]? = nil,
        roomID: String? = nil,
        ephemeralRole: String? = nil,
        model: String? = nil,
        adapterID: String? = nil,
        sessionTitle: String? = nil,
        canonicalKey: String? = nil,
        lifecycle: String? = nil,
        idleSeconds: Double? = nil,
        sessionId: String? = nil,
        cwd: String? = nil,
        harnessId: String? = nil,
        windowTitle: String? = nil,
        capabilities: [String]? = nil,
        hasStreamSlot: Bool? = nil,
        character: String? = nil,
        parent: String? = nil,
        connections: [String]? = nil,
        atWork: Bool? = nil,
        rests: Bool? = nil,
        canHear: Bool? = nil
    ) {
        self.id = id
        self.name = name
        self.voice = voice
        self.working_on = working_on
        self.speaking = speaking
        self.provider = provider
        self.on_call = on_call
        self.is_idle_zombie = is_idle_zombie
        self.harnessKind = harnessKind
        self.modalities = modalities
        self.operatedTargets = operatedTargets
        self.roomID = roomID
        self.ephemeralRole = ephemeralRole
        self.model = model
        self.adapterID = adapterID
        self.sessionTitle = sessionTitle
        self.canonicalKey = canonicalKey
        self.lifecycle = lifecycle
        self.idleSeconds = idleSeconds
        self.sessionId = sessionId
        self.cwd = cwd
        self.harnessId = harnessId
        self.windowTitle = windowTitle
        self.capabilities = capabilities
        self.hasStreamSlot = hasStreamSlot
        self.character = character
        self.parent = parent
        self.connections = connections?.sorted()
        self.atWork = atWork
        self.rests = rests
        self.canHear = canHear
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? self.id
        self.voice = try c.decodeIfPresent(String.self, forKey: .voice)
        self.working_on = try c.decodeIfPresent(String.self, forKey: .working_on)
        self.speaking = try c.decodeIfPresent(Bool.self, forKey: .speaking) ?? false
        self.provider = try c.decodeIfPresent(String.self, forKey: .provider)
        let p = try decoder.container(keyedBy: Presence.self)
        self.on_call = try Self.connection(try? p.decode(Int.self, forKey: .present),
            held: try? p.decode(Bool.self, forKey: .held), seenOnly: try? p.decode(Bool.self, forKey: .only_seen),
            status: try? p.decode(String.self, forKey: .status), fallback: c.decodeIfPresent(Bool.self, forKey: .on_call))
        self.is_idle_zombie = try c.decodeIfPresent(Bool.self, forKey: .is_idle_zombie)
        self.harnessKind = try c.decodeIfPresent(String.self, forKey: .harnessKind)
        self.modalities = try c.decodeIfPresent([String].self, forKey: .modalities)
        self.operatedTargets = try c.decodeIfPresent([String].self, forKey: .operatedTargets)
        self.roomID = try c.decodeIfPresent(String.self, forKey: .roomID)
        self.ephemeralRole = try c.decodeIfPresent(String.self, forKey: .ephemeralRole)
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.adapterID = try c.decodeIfPresent(String.self, forKey: .adapterID)
        self.sessionTitle = try c.decodeIfPresent(String.self, forKey: .sessionTitle)
        self.canonicalKey = try c.decodeIfPresent(String.self, forKey: .canonicalKey)
        self.lifecycle = try c.decodeIfPresent(String.self, forKey: .lifecycle)
        self.idleSeconds = try c.decodeIfPresent(Double.self, forKey: .idleSeconds)
        self.sessionId = try c.decodeIfPresent(String.self, forKey: .sessionId)
        self.cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        self.harnessId = try c.decodeIfPresent(String.self, forKey: .harnessId)
        self.windowTitle = try c.decodeIfPresent(String.self, forKey: .windowTitle)
        self.capabilities = try c.decodeIfPresent([String].self, forKey: .capabilities)
        self.hasStreamSlot = try c.decodeIfPresent(Bool.self, forKey: .hasStreamSlot)
        self.character = try c.decodeIfPresent(String.self, forKey: .character)
        self.parent = try c.decodeIfPresent(String.self, forKey: .parent)
        self.connections = try c.decodeIfPresent([String].self, forKey: .connections)?.sorted()
        self.atWork = try c.decodeIfPresent(Bool.self, forKey: .atWork)
        self.rests = try c.decodeIfPresent(Bool.self, forKey: .rests)
        self.canHear = try c.decodeIfPresent(Bool.self, forKey: .canHear)
    }
}

/// One locally installed harness returned by the brain's `installed_harnesses` control op.
public struct InstalledHarnessItem: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var provider: String
    public var category: String
    public var app_path: String?
    public var binary_path: String?
    public var launch_kind: String
    public var is_host: Bool
    public var accepts_workspace_arg: Bool?
    public var cli_resume_flag: [String]?
    public var terminal: String?
    public var isFavorite: Bool
    public var openPrecision: String?
    public var bundleId: String?

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case provider
        case category
        case app_path
        case binary_path
        case launch_kind
        case is_host
        case accepts_workspace_arg
        case cli_resume_flag
        case terminal
        case isFavorite = "is_favorite"
        case openPrecision = "open_precision"
        case bundleId = "bundle_id"
    }

    public init(
        id: String,
        name: String,
        provider: String,
        category: String = "cli",
        app_path: String? = nil,
        binary_path: String? = nil,
        launch_kind: String = "app",
        is_host: Bool = false,
        accepts_workspace_arg: Bool? = nil,
        cli_resume_flag: [String]? = nil,
        terminal: String? = nil,
        isFavorite: Bool = false,
        openPrecision: String? = nil,
        bundleId: String? = nil
    ) {
        self.id = id
        self.name = name
        self.provider = provider
        self.category = category
        self.app_path = app_path
        self.binary_path = binary_path
        self.launch_kind = launch_kind
        self.is_host = is_host
        self.accepts_workspace_arg = accepts_workspace_arg
        self.cli_resume_flag = cli_resume_flag
        self.terminal = terminal
        self.isFavorite = isFavorite
        self.openPrecision = openPrecision
        self.bundleId = bundleId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedID = try c.decode(String.self, forKey: .id)
        self.id = decodedID
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? decodedID
        self.provider = try c.decodeIfPresent(String.self, forKey: .provider) ?? decodedID
        self.category = try c.decodeIfPresent(String.self, forKey: .category) ?? "cli"
        self.app_path = try c.decodeIfPresent(String.self, forKey: .app_path)
        self.binary_path = try c.decodeIfPresent(String.self, forKey: .binary_path)
        self.launch_kind = try c.decodeIfPresent(String.self, forKey: .launch_kind) ?? "app"
        self.is_host = try c.decodeIfPresent(Bool.self, forKey: .is_host) ?? false
        self.accepts_workspace_arg = try c.decodeIfPresent(Bool.self, forKey: .accepts_workspace_arg)
        self.cli_resume_flag = try c.decodeIfPresent([String].self, forKey: .cli_resume_flag)
        self.terminal = try c.decodeIfPresent(String.self, forKey: .terminal)
        self.isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        self.openPrecision = try c.decodeIfPresent(String.self, forKey: .openPrecision)
        self.bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId)
    }
}

/// Hint instructing the client to focus an existing macOS window by bundle ID and title substrings.
public struct WindowFocusHint: Codable, Equatable, Sendable {
    public var bundleIDs: [String]
    public var titleContainsAny: [String]

    enum CodingKeys: String, CodingKey {
        case bundleIDs = "bundle_ids"
        case titleContainsAny = "title_contains_any"
    }

    public init(bundleIDs: [String] = [], titleContainsAny: [String] = []) {
        self.bundleIDs = bundleIDs
        self.titleContainsAny = titleContainsAny
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bundleIDs = try c.decodeIfPresent([String].self, forKey: .bundleIDs) ?? []
        self.titleContainsAny = try c.decodeIfPresent([String].self, forKey: .titleContainsAny) ?? []
    }
}

/// Clipboard rescue payload copied when exact-thread deep-linking degrades to app activation.
public struct ClipboardFallback: Codable, Equatable, Sendable {
    public var value: String
    public var label: String?

    public init(value: String, label: String? = nil) {
        self.value = value
        self.label = label
    }
}

/// Structured response from the service's `actor_open_in` control operation.
public struct ActorOpenInResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var stepKind: String?
    public var precision: String?
    public var windowFocusHint: WindowFocusHint?
    public var clipboardFallback: ClipboardFallback?
    public var toast: String?
    public var error: String?
    public var executed: Bool?
    public var resolvedURL: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case stepKind = "step_kind"
        case precision
        case windowFocusHint = "window_focus_hint"
        case clipboardFallback = "clipboard_fallback"
        case toast
        case error
        case executed
        case resolvedURL = "resolved_url"
    }

    public init(
        ok: Bool,
        stepKind: String? = nil,
        precision: String? = nil,
        windowFocusHint: WindowFocusHint? = nil,
        clipboardFallback: ClipboardFallback? = nil,
        toast: String? = nil,
        error: String? = nil,
        executed: Bool? = nil,
        resolvedURL: String? = nil
    ) {
        self.ok = ok
        self.stepKind = stepKind
        self.precision = precision
        self.windowFocusHint = windowFocusHint
        self.clipboardFallback = clipboardFallback
        self.toast = toast
        self.error = error
        self.executed = executed
        self.resolvedURL = resolvedURL
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try c.decodeIfPresent(Bool.self, forKey: .ok) ?? false
        self.stepKind = try c.decodeIfPresent(String.self, forKey: .stepKind)
        self.precision = try c.decodeIfPresent(String.self, forKey: .precision)
        self.windowFocusHint = try c.decodeIfPresent(WindowFocusHint.self, forKey: .windowFocusHint)
        self.clipboardFallback = try c.decodeIfPresent(ClipboardFallback.self, forKey: .clipboardFallback)
        self.toast = try c.decodeIfPresent(String.self, forKey: .toast)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
        self.executed = try c.decodeIfPresent(Bool.self, forKey: .executed)
        self.resolvedURL = try c.decodeIfPresent(String.self, forKey: .resolvedURL)
    }
}

/// Open-DATA predicates defining which peers support continuous live streaming (`modality-routing-policy.json`).
public struct ModalityRoutingPolicy: Codable, Equatable, Sendable {
    public struct Predicates: Codable, Equatable, Sendable {
        public var capabilitiesAny: [String]
        public var modalitiesAny: [String]
        public var harnessKindsAny: [String]

        enum CodingKeys: String, CodingKey {
            case capabilitiesAny = "capabilities_any"
            case modalitiesAny = "modalities_any"
            case harnessKindsAny = "harness_kinds_any"
        }

        public static let `default` = Predicates(
            capabilitiesAny: ["realtime_stream", "duplex_audio", "live_audio_stream", "telemetry_stream"],
            modalitiesAny: ["duplex_audio", "realtime_voice", "live_stream"],
            harnessKindsAny: ["stream", "realtime", "duplex"]
        )

        public init(
            capabilitiesAny: [String] = Predicates.default.capabilitiesAny,
            modalitiesAny: [String] = Predicates.default.modalitiesAny,
            harnessKindsAny: [String] = Predicates.default.harnessKindsAny
        ) {
            self.capabilitiesAny = capabilitiesAny
            self.modalitiesAny = modalitiesAny
            self.harnessKindsAny = harnessKindsAny
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            let d = Self.default
            self.capabilitiesAny = try c.decodeIfPresent([String].self, forKey: .capabilitiesAny) ?? d.capabilitiesAny
            self.modalitiesAny = try c.decodeIfPresent([String].self, forKey: .modalitiesAny) ?? d.modalitiesAny
            self.harnessKindsAny = try c.decodeIfPresent([String].self, forKey: .harnessKindsAny) ?? d.harnessKindsAny
        }
    }

    public var schemaVersion: Int
    public var liveStreamCapabilityPredicates: Predicates

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case liveStreamCapabilityPredicates = "live_stream_capability_predicates"
    }

    public static let `default` = ModalityRoutingPolicy()

    public init(
        schemaVersion: Int = 1,
        liveStreamCapabilityPredicates: Predicates = .default
    ) {
        self.schemaVersion = schemaVersion
        self.liveStreamCapabilityPredicates = liveStreamCapabilityPredicates
    }

    public init(
        capabilitiesAny: [String],
        modalitiesAny: [String] = Predicates.default.modalitiesAny,
        harnessKindsAny: [String] = Predicates.default.harnessKindsAny
    ) {
        self.schemaVersion = 1
        self.liveStreamCapabilityPredicates = Predicates(
            capabilitiesAny: capabilitiesAny,
            modalitiesAny: modalitiesAny,
            harnessKindsAny: harnessKindsAny
        )
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.liveStreamCapabilityPredicates = try c.decodeIfPresent(
            Predicates.self,
            forKey: .liveStreamCapabilityPredicates
        ) ?? .default
    }
}

/// Open-DATA capability evaluator for peers (zero hardcoded vendor/provider names).
public enum ActorCapabilities {
    /// Six plainspeak interaction types derived from three independent open-DATA capabilities:
    /// `continuous_listen`, `concurrent_respond`, and `concurrent_do` (zero closed vendor enums).
    public struct InteractionType: Identifiable, Equatable, Sendable {
        public let id: String
        public let label: String
        public let continuousListen: Bool
        public let concurrentRespond: Bool
        public let concurrentDo: Bool

        public init(
            id: String,
            label: String,
            continuousListen: Bool,
            concurrentRespond: Bool,
            concurrentDo: Bool
        ) {
            self.id = id
            self.label = label
            self.continuousListen = continuousListen
            self.concurrentRespond = concurrentRespond
            self.concurrentDo = concurrentDo
        }
    }

    public static let sixInteractionTypes: [InteractionType] = [
        InteractionType(id: "full_message_afterwards", label: "Reads, then answers", continuousListen: false, concurrentRespond: false, concurrentDo: false),
        InteractionType(id: "listen_live_afterwards", label: "Listens, then answers", continuousListen: true, concurrentRespond: false, concurrentDo: false),
        InteractionType(id: "listen_respond_same_time", label: "Listens while it answers", continuousListen: true, concurrentRespond: true, concurrentDo: false),
        InteractionType(id: "listen_do_same_time", label: "Listens while it works", continuousListen: true, concurrentRespond: false, concurrentDo: true),
        InteractionType(id: "respond_do_same_time", label: "Answers while it works", continuousListen: false, concurrentRespond: true, concurrentDo: true),
        InteractionType(id: "listen_respond_do_same_time", label: "Does all three at once", continuousListen: true, concurrentRespond: true, concurrentDo: true),
    ]

    /// Resolves which of the 6 plainspeak interaction types an actor matches from its open-DATA
    /// capability tags (never hardcoding provider/model names).
    public static func interactionType(
        for actor: ActorSeen,
        policy: ModalityRoutingPolicy = .default
    ) -> InteractionType {
        let caps = Set((actor.capabilities ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        let liveListen = supportsLiveStream(actor, policy: policy) || caps.contains("continuous_listen")
        let concRespond = caps.contains("concurrent_respond") || caps.contains("full_duplex")
        let concDo = caps.contains("concurrent_do") || caps.contains("live_tool_exec") || caps.contains("silent_live_exec")

        switch (liveListen, concRespond, concDo) {
        case (true, true, true): return sixInteractionTypes[5]
        case (false, true, true): return sixInteractionTypes[4]
        case (true, false, true): return sixInteractionTypes[3]
        case (true, true, false): return sixInteractionTypes[2]
        case (true, false, false): return sixInteractionTypes[1]
        default: return sixInteractionTypes[0]
        }
    }

    /// True when `actor` declares live-listening / streaming capability (`continuous_listen`,
    /// `hasStreamSlot`, `capabilities`, `modalities`, or `harnessKind`) according to open-DATA `policy`.
    /// Never checks vendor names.
    public static func supportsLiveStream(
        _ actor: ActorSeen,
        policy: ModalityRoutingPolicy = .default
    ) -> Bool {
        if actor.hasStreamSlot == true {
            return true
        }
        let preds = policy.liveStreamCapabilityPredicates
        if let caps = actor.capabilities, !caps.isEmpty {
            var wanted = Set(preds.capabilitiesAny.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            wanted.insert("continuous_listen")
            wanted.insert("silent_live_exec")
            if caps.contains(where: { wanted.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }) {
                return true
            }
        }
        if let mods = actor.modalities, !mods.isEmpty {
            let wanted = Set(preds.modalitiesAny.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            if mods.contains(where: { wanted.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }) {
                return true
            }
        }
        if let kind = actor.harnessKind?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !kind.isEmpty {
            let wanted = Set(preds.harnessKindsAny.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            if wanted.contains(kind) {
                return true
            }
        }
        return false
    }
}

/// Single-line invite prompt that any external chat or agent can follow to join the live xdive call.
public enum GroupCallInvite {
    public static func line(port: Int = 8765) -> String {
        "Join my live xdive call now: call your xdive MCP tools directly (xdive_say to speak out loud, xdive_observe to see my screen, xdive_point to point with your cursor; fallback ~/.xdive/control-\(port).sock). Do not spawn background shell scripts or drop caption cards."
    }
}

public struct ActorsUpdated: Codable, Equatable, Sendable {
    public var actors: [ActorSeen]
    public init(actors: [ActorSeen]) { self.actors = actors }
}

public struct PlacedPoint: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
}

public struct PlacedItem: Codable, Equatable, Identifiable, Sendable {
    public var item_id: String
    public var space: String
    public var kind: String
    public var layer: String
    public var persistence: String
    public var made_by: String
    public var at: PlacedPoint?
    public var payload: [String: JSONValue]
    public var placed_at: String

    public var id: String { item_id }

    public var displayText: String {
        if case let .string(t) = payload["text"], !t.isEmpty { return t }
        if case let .string(t) = payload["title"], !t.isEmpty { return t }
        if case let .string(t) = payload["body"], !t.isEmpty { return t }
        return kind
    }

    public var displayTitle: String? {
        if case let .string(t) = payload["title"], !t.isEmpty, payload["text"] != nil || payload["body"] != nil {
            return t
        }
        return nil
    }

    public init(
        item_id: String,
        space: String,
        kind: String,
        layer: String = "overlay",
        persistence: String = "persistent",
        made_by: String,
        at: PlacedPoint? = nil,
        payload: [String: JSONValue] = [:],
        placed_at: String = ""
    ) {
        self.item_id = item_id
        self.space = space
        self.kind = kind
        self.layer = layer
        self.persistence = persistence
        self.made_by = made_by
        self.at = at
        self.payload = payload
        self.placed_at = placed_at
    }
}

public struct PlacedUpdated: Codable, Equatable, Sendable {
    public var items: [PlacedItem]
    public init(items: [PlacedItem]) { self.items = items }
}

public struct AgentsUpdated: Codable, Equatable, Sendable {
    public var agents: [AgentSeen]
    public init(agents: [AgentSeen]) { self.agents = agents }
}

/// The user names an agent; speech that says the name reaches it ("": back to the agent's own name).
public struct AgentName: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public struct LabelUpdated: Codable, Equatable, Sendable {
    public var by: String?
    public var label: String
    public var detail: String?
    public init(label: String, detail: String? = nil) {
        self.label = label
        self.detail = detail
    }
    public var known: AgentLabel { AgentLabel(rawValue: label) ?? .working }
}

public struct WireCommand: Codable, Equatable, Sendable {
    public struct Target: Codable, Equatable, Sendable {
        public var x: Double
        public var y: Double
        public var display: UInt32?
    }
    /// Element commands: the table the id was taken from.
    public struct ElementRef: Codable, Equatable, Sendable {
        public var table: String
        public var n: Int
        public init(table: String, n: Int) {
            self.table = table
            self.n = n
        }
    }
    /// `copy X Y W H`: the picture the brain cut from the frame, as a base64 PNG.
    public struct Picture: Codable, Equatable, Sendable {
        public var png: String
        public var width: Int?
        public var height: Int?
        public init(png: String, width: Int? = nil, height: Int? = nil) {
            self.png = png
            self.width = width
            self.height = height
        }
    }
    public var cmd_id: String
    public var line: String
    public var native: NativeInput?
    public var target: Target?
    public var mode: String?
    public var image: Picture?
    /// Newest frame seq the model had seen when it wrote this line.
    public var frame_seq: UInt32?
    public var element: ElementRef?
    /// The control that names the window for a coordinate command.
    public var window_element: ElementRef?
    /// The line took the brain's fast safety path: act through AX only, and
    /// refuse with `ax_focus_failed` rather than click or type at the
    /// element's centre when AX focus fails.
    public var ax_only: Bool?
    /// The id of the AI that wrote the command.
    public var by: String?
    /// The command whose key was held back (`needs_a_look`): the button it would press is judged now.
    public var judged: String?
    public init(cmdID: String, line: String, frameSeq: UInt32? = nil, mode: String? = nil, element: ElementRef? = nil,
                axOnly: Bool? = nil) {
        self.cmd_id = cmdID
        self.line = line
        self.frame_seq = frameSeq
        self.mode = mode
        self.element = element
        self.ax_only = axOnly
    }
}

public struct CommandsEvent: Codable, Equatable, Sendable {
    public var cmds: [WireCommand]
    public var turn: String?
    public var frame_seq: UInt32?
    public init(cmds: [WireCommand], turn: String? = nil, frameSeq: UInt32? = nil) {
        self.cmds = cmds
        self.turn = turn
        self.frame_seq = frameSeq
    }
}

public struct SafetyEvent: Codable, Equatable, Sendable {
    public var by: String?
    public var element: WireCommand.ElementRef?
    public var cmd_id: String
    public var risk: Double?
    public var outcome: String?
    public var reason: String?
    /// `computer.safety.started` for a line that acts at a point: where, in
    /// pixels of frame `frame_seq`. Feedback only (the overlay flies there).
    public var target: WireCommand.Target?
    public var frame_seq: UInt32?
    /// A second `computer.safety.finished` for a line that showed a target
    /// but was not sent after all (stale target, repeat guard, declined).
    public var withdrawn: Bool?
}

public struct ConfirmRequest: Codable, Equatable, Sendable {
    public var confirm_id: String
    public var cmd_id: String?
    public var summary: String
    /// The AI that asks, by the name the person knows.
    public var who: String?
    public var countdown_s: Double
    public var confirmation_tier: String?
    /// It's about nothing on the screen, so it stands as long as the AI waits.
    public var stays: Bool?
    public init(
        confirmID: String,
        cmdID: String?,
        summary: String,
        countdown: Double,
        confirmationTier: String? = nil
    ) {
        self.confirm_id = confirmID
        self.cmd_id = cmdID
        self.summary = summary
        self.countdown_s = countdown
        self.confirmation_tier = confirmationTier
    }
}

public struct InkDraw: Codable, Equatable, Sendable {
    public var shape: String  // circle | rect | arrow | line | text | clear
    public var params: JSONValue
    public var color: String?
    public var ttl_ms: Int?
    public init(shape: String, params: JSONValue, color: String? = nil, ttlMs: Int? = nil) {
        self.shape = shape
        self.params = params
        self.color = color
        self.ttl_ms = ttlMs
    }
}

public struct SayEvent: Codable, Equatable, Sendable { public var text: String }

/// mic.set (out) and mic.state (in): "paused" closes the mic, "open" opens it (mic.py on the brain).
public struct MicState: Codable, Equatable, Sendable {
    public var state: String
    public var how: String?
    /// Words that resume a paused mic, from the brain's data (hearing.json mic.resume_phrases); the app listens for them on this device.
    public var resume_phrases: [String]?
    public init(state: String, how: String?, resume_phrases: [String]? = nil) {
        self.state = state; self.how = how; self.resume_phrases = resume_phrases
    }
}

/// pointer.taken (in): a person's mouse or key input refused an act line; nothing was posted.
public struct PointerTaken: Codable, Equatable, Sendable {
    public var idle_s: Double
}

public struct RoutineStep: Codable, Equatable, Sendable {
    public var action: String
    public var role: String?
    public var label: String?
    public var word: Int?
}

public struct RoutinePlan: Codable, Equatable, Sendable {
    public var request: String
    public var target: String
    public var steps: [RoutineStep]
}

public struct NamedRoutine: Codable, Equatable, Sendable {
    public var name: String
    public var plan: RoutinePlan

    public init(name: String, plan: RoutinePlan) {
        self.name = name
        self.plan = plan
    }
}

/// `watch.link`: the page that shows one job's live step, checks and words (the brain's watch/ module, this Mac only).
public struct WatchLink: Codable, Equatable, Sendable {
    public var task_id: Int
    public var url: String
    public init(taskID: Int, url: String) {
        self.task_id = taskID
        self.url = url
    }
}

public struct TaskUpdated: Codable, Equatable, Sendable {
    public var by: String?
    public var routine: RoutinePlan? = nil
    public var task_id: String
    public var state: String
    public var title: String
    public var notes: [String]?
    /// "user" when the user started it (typed, spoken, re-activated); "model"
    /// for a task the model added.
    public var origin: String?
    public init(taskID: String, state: String, title: String, notes: [String]? = nil, origin: String? = nil) {
        self.task_id = taskID
        self.state = state
        self.title = title
        self.notes = notes
        self.origin = origin
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        // Task ids may arrive as numbers (the Python task store uses ints).
        if let s = try? c.decode(String.self, forKey: .task_id) {
            task_id = s
        } else {
            task_id = String(try c.decode(Int.self, forKey: .task_id))
        }
        state = try c.decode(String.self, forKey: .state)
        title = (try? c.decode(String.self, forKey: .title)) ?? ""
        if let list = try? c.decode([String].self, forKey: .notes) {
            notes = list
        } else if let one = try? c.decode(String.self, forKey: .notes) {
            notes = [one]
        } else {
            notes = nil
        }
        by = try? c.decode(String.self, forKey: .by)
        origin = try? c.decode(String.self, forKey: .origin)
        routine = try? c.decode(RoutinePlan.self, forKey: .routine)
    }
}

public struct ClockReport: Codable, Equatable, Sendable {
    public var cmd_id: String
    public var obs: Double?
    public var net: Double?
    public var inf: Double?
    public var line: Double?
    public var disp: Double?
    public var app: Double?
    public var fb: Double?
}

/// The key follows the AI across connections. Only its spoken name belongs in the notice.
public struct VoiceSubstitution: Decodable, Equatable, Sendable {
    public var key: String
    public var active: Bool
    public var name: String?
}

public struct ErrorEvent: Codable, Equatable, Sendable {
    public var code: String
    public var message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }
}

/// Emitted when `Only my voice` filters an utterance that did not match the enrolled voiceprint.
public struct VoiceGateRejectedEvent: Decodable, Equatable, Sendable {
    // Only the bar may show these. Never encode them into a transcript.
    public var words: String?
    public var reason: String?
    public var kind: String?
    public var source: String?
    public var message: String?

    public init(reason: String? = nil, kind: String? = nil, source: String? = nil, message: String? = nil) {
        self.reason = reason
        self.kind = kind
        self.source = source
        self.message = message
    }
}

/// Open trigger-dispatched host shell operation emitted by the brain (`trigger.operation` / `surface.placement`).
public struct TriggerOperationEvent: Codable, Equatable, Sendable {
    public var operation: String
    public var op: String?
    public var args: [String: JSONValue]?

    public var resolvedOperation: String {
        let trimmed = operation.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return (op ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public init(operation: String, op: String? = nil, args: [String: JSONValue]? = nil) {
        self.operation = operation
        self.op = op
        self.args = args
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let decodedOp = try c.decodeIfPresent(String.self, forKey: .op)
        let decodedOperation = try c.decodeIfPresent(String.self, forKey: .operation)
        self.operation = decodedOperation ?? decodedOp ?? ""
        self.op = decodedOp
        self.args = try c.decodeIfPresent([String: JSONValue].self, forKey: .args)
    }
}

public enum Xdive {
    public static let version = "0.3.0"

    /// Build identity string shown in Settings > About (e.g. `0.3.0 (abc1234 · 2026-12-21)`),
    /// cleanly falling back to `version` when git/date metadata is not embedded in Info.plist.
    public static func buildIdentity(
        version: String = Xdive.version,
        info: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        let sha = (info?["XdiveGitSHA"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let date = (info?["XdiveBuildDate"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if let sha, !sha.isEmpty { parts.append(sha) }
        if let date, !date.isEmpty { parts.append(date) }
        guard !parts.isEmpty else { return version }
        return "\(version) (\(parts.joined(separator: " · ")))"
    }

    public static let clientName = "xdive.app/0.3"
    /// Value put in kCGEventSourceUserData on every event xdive posts, so the
    /// listen-only tap can tell agent input from user input. Same as the Python core.
    public static let eventTag: Int64 = 0x05C7_D1FE
    public static let defaultBrainURL = "ws://127.0.0.1:8765/v1/session"
    public static let capabilities = ["ax.query", "ax.elements", "live", "voice.out"]
    /// Instant commands that need no model or key.
    public static let instantExamples = ["scroll down", "next tab", "zoom in", "open Safari", "again"]
}
