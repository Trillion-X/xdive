import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

/// The first minute on this computer. Until the person agreed to what is sent, only the service runs, without a key: no session is
/// open, so nothing is captured and nothing is sent.
@MainActor final class FirstMinuteInApp: GroundInApp, FirstMinuteWorld {
    private let state: AppState
    /// The window its cursor flies in, for a tour that shows them round with it.
    var window: () -> GuideWindow? = { nil }
    private let look: CursorLook = MacLook.current.rows()
    /// The AI all this is about: whoever was at work first, as long as they are in the room.
    private var who: ActorSeen?, whoKey = ""
    /// Whom they wrote to last, and what stood at its cursor then. Until something else stands there, its answer is on the way.
    private var owes: (key: String, before: AIHere?)?
    private let allowed: LivePermissions
    private var isLive = false, hadHands: Bool
    private var isDue = false { didSet { state.willAskToSee = !isDue } }
    /// The switch as Accessibility says it, looked for beside the main thread.
    private var switchAt: CGRect?
    private var finding: Task<Void, Never>?
    private let send: ((ActorSeen, String) async -> Bool)?
    private let closePopover: () -> Void
    /// Every AI app here, also the ones that have xdive already.
    private lazy var installed = Self.found()
    nonisolated static func found() -> [HarnessStatus] { HarnessCatalog.detectInstalled().filter { HarnessMCPInstaller.spec(for: $0.id) != nil } }
    private var allApps: [HarnessDefinition] { installed.map(\.definition) }
    private var voice: SpeechModels { state.speech }
    private lazy var profiles = ProfileSetupController(appState: state)
    /// The windows there were before macOS was asked, those of macOS there are now, and when that was looked at.
    private var before: Set<CGWindowID>?, macOnes: (frames: [CGRect], at: Double) = ([], 0)
    private var hadSettings = false
    private var sampling = false

    init(state: AppState, icon: @escaping () -> CGRect? = { nil }, popover: @escaping () -> NSWindow? = { nil }, close: @escaping () -> Void = {}) {
        let allowed = LivePermissions(state.readPermissions)
        (self.state, closePopover, self.allowed, hadHands) = (state, close, allowed, allowed.now.accessibility)
        send = state.overlay.actorActions.onSendMessage
        super.init(icon: icon, popover: popover)
        (isLive, state.willAskToSee) = (state.session != nil, true)
        if !isLive { state.serveOnly() }
        // Whoever has just come and chose nothing yet is heard only while they hold the keys.
        if !state.onboarded, state.companion.talkMode == nil, let hold = state.talkModes.first(where: { $0.stops.contains(.keyUp) }) { state.companion.talkMode = hold.id }
        Task { [voice] in await voice.refresh() }
    }

    /// Tells the guide when a message of the person went out.
    func tell(_ guide: FirstMinuteGuide) {
        state.overlay.actorActions.onSendMessage = { [weak self, weak guide, send, overlay = state.overlay] actor, text in
            let went = await send?(actor, text) ?? false
            if went {
                let key = self?.key(of: actor) ?? actor.id
                self?.owes = (key, self?.somebody)
                guide?.said(to: ActiveActors.shortName(for: actor.name), id: key)
                overlay.cursors.answered(actor.id)
                // The stage says that it went, and the answer comes up where the box is.
                if guide?.stage != nil { overlay.actorHoverGlance.dismissImmediately() }
            }
            return went
        }
    }

    func letGo() { state.overlay.actorActions.onSendMessage = send }

    func end() {
        finding?.cancel()
        stand(nil)
        letGo()
        state.onboarded = true
        keepName()
        goLive()
    }

    var facts: FirstMinute.Facts {
        let mac = allowed.now, hands = mac.accessibility
        if hands, !hadHands { state.shortcutsChanged?() }  // its keys reach it in other apps from now on
        hadHands = hands
        if let owes, let one = somebody, one.actorId == owes.key, one.hasSpoken(since: owes.before) {
            self.owes = nil
            goLive()
        }
        return .init(somebodyIsHere: whoIsHere != nil, agreed: state.disclosureAccepted, hands: hands, eyes: mac.screenRecording, hasVoices: voice.voice.flatMap { voice.toCome[$0] } == 0)
    }

    // MARK: The person

    var person: String {
        get { Self.firstName(of: state) }
        set { if newValue != person { keepName(newValue) } }
    }
    static func firstName(of state: AppState) -> String { name(saved: state.activeProfileName).split(separator: " ").first.map(String.init) ?? "" }
    var sent: String { state.disclosureText }

    private var name: String { Self.name(saved: state.activeProfileName) }
    /// Their name as they saved it, else as their Mac calls them. Empty: neither is the name of a person.
    static func name(saved: String, account: String = NSFullUserName()) -> String {
        let nobody: Set = ["", "primary profile", "your profile", "default", "default profile", "system administrator", "root", "admin",
                           "administrator", "user", "guest", "guest user", "nobody", "macos"]
        return [saved, account].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !nobody.contains($0.lowercased()) } ?? ""
    }

    /// Their name in Settings > Profiles. Who chose none here goes by the one of their Mac.
    private func keepName(_ chosen: String? = nil) {
        let name = chosen ?? name
        guard !name.isEmpty else { return }
        if chosen != nil { state.activeProfileName = name }
        Task {
            await profiles.refresh()
            if let own = profiles.activeProfile, chosen != nil || Self.name(saved: own.name, account: "").isEmpty { await profiles.renameProfile(own.id, to: name) }
        }
    }

    // MARK: Their AIs

    func apps() -> [AIApp] { allApps.map { AIApp($0, isIn: HarnessMCPInstaller.isConnected(harnessID: $0.id)) } }

    func join(_ app: AIApp) async -> String? {
        let outcome = await Task.detached { HarnessMCPInstaller.connect(harnessID: app.id) }.value
        return outcome.connected ? nil : "\(app.name): \(outcome.note ?? "its settings could not be changed")."
    }

    private var cursors: LiveCursors { state.overlay.cursors }

    private var whoIsHere: ActorSeen? {
        let same = who.flatMap { who in cursors.actors.first { isThem($0, who) } }
        who = same ?? cursors.shown.first { $0.whose == nil && $0.here }?.actor
        if same == nil { whoKey = who?.lastingKey ?? "" }
        return who
    }
    /// One name for the guide for as long as they are here, over however many connections.
    private func key(of one: ActorSeen) -> String { whoIsHere.map { isThem(one, $0) } == true ? whoKey : one.lastingKey }
    private var cursor: LiveCursor? { whoIsHere.flatMap { who in cursors.shown.first { $0.whose == nil && $0.here && isThem($0.actor, who) } } }
    /// It stays the same one when it comes back over another connection, as it does for each answer when xdive started it.
    private func isThem(_ one: ActorSeen, _ who: ActorSeen) -> Bool { one.lastingKey == who.lastingKey || one.sessionId != nil && one.sessionId == who.sessionId }

    var somebody: AIHere? {
        guard let one = cursor else { return nil }
        let card = one.cardFrame(look), tip = one.place.tip
        let app = allApps.first { $0.id == one.actor.harnessId }
        return AIHere(actorId: whoKey, appId: app?.id, name: one.name, app: app?.name, says: one.says, saidAt: one.saidAt,
                      at: card.isNull ? look.arrow.offsetBy(dx: tip.x, dy: tip.y) : card.union(CGRect(origin: tip, size: .zero)), isSpeaking: cursors.isSaying(one), colour: cursors.hex(of: one.id))
    }

    func callable(_ ids: [String]) -> [AIApp] {
        ids.compactMap { id in installed.first { $0.id == id && $0.detectedBinary != nil && HarnessMCPInstaller.isConnected(harnessID: id) }.map { AIApp($0.definition, isIn: true) } }
    }

    /// It starts in a folder of its own, where nothing of the person's is.
    func call(_ app: AIApp, _ words: String) async -> String? {
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".xdive/hello", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        do {
            let answer = try await state.controlSocketSend(state.controlSocketPath, Self.toStart(app, in: folder.path, words), 130)
            return answer["ok"] as? Bool == false ? answer["error"] as? String ?? "It could not be started." : nil
        } catch { return error.localizedDescription }
    }

    /// Starts one, whatever names are in the words: the name of somebody who is here would call one more. It stays in the room until
    /// they take it out, also when macOS closes xdive for Screen Recording.
    static func toStart(_ app: AIApp, in folder: String, _ words: String) -> [String: Any] {
        ["op": "trigger", "force_spawn": true, "wait_for_spawns": true, "stays": true, "harness": app.id, "project": folder, "text": words, "target_actors": ["hello"]]
    }

    func stand(_ who: OnStage?) {
        // The stage is dark, whatever this Mac is.
        state.overlay.appearance = who == nil ? state.appearanceMode.nsAppearance : NSAppearance(named: .darkAqua)
        guard let who, let one = whoIsHere else {
            cursors.keep(nil)
            return cursors.settings.lift(Self.stage)
        }
        var seen = [CursorSettings.everybody: CursorSettings.Choice(show: CursorSettings.Show.none)]
        if case .them(let middle, let size) = who {
            // It is done when it has said hi, and yet you are asked to click it.
            cursors.keep(one.id)
            seen[one.lastingKey] = .init(show: .all, parts: [.arrow, .face, .name, .news], size: size, place: cursor.map { cursor in
                // Its arrow and its card stand there together, however much it says.
                let all = cursor.cardFrame(look).union(look.sized(cursor.size).arrow.offsetBy(dx: cursor.place.tip.x, dy: cursor.place.tip.y))
                return CGPoint(x: (middle.x - all.midX + cursor.place.tip.x).rounded(), y: (middle.y - all.midY + cursor.place.tip.y).rounded())
            } ?? middle)
        } else { cursors.keep(nil) }
        cursors.settings.lay(seen, by: Self.stage)
    }
    private static let stage = "first-minute"

    /// An AI with a shell can come at once (`crates/xdive-daemon/src/by_hand.rs`). The others get their tools when they start.
    var chats: (apps: [AIApp], knowMe: Bool) {
        let withShell = allApps.filter(\.hasShell)
        let choices = withShell.isEmpty ? allApps : withShell
        return (choices.map { AIApp($0) }, !withShell.isEmpty || choices.isEmpty)
    }
    var line: String { XdiveDataRegistry.callPrompt() ?? "" }
    func copyTheCall() { _ = state.pasteboard.write(line) }
    var asks: Asked? { state.overlay.model.confirm.map { Asked(id: $0.id, words: $0.words, exactly: $0.exactly) } }
    var asksOnStage: Bool {
        get { state.overlay.model.isAskedOnStage }
        set { state.overlay.model.isAskedOnStage = newValue }
    }
    func answer(_ yes: Bool, to question: String) { state.overlay.model.answerConfirm(yes, source: .click, to: question) }
    func write(_ words: String, to actorId: String) async -> Bool {
        guard let one = cursors.actors.first(where: { key(of: $0) == actorId }), let send = state.overlay.actorActions.onSendMessage else { return false }
        return await send(one, words)
    }
    func bringTheVoice() {
        voice.bring()
        hearsThem()
    }

    /// Their voices are part of what they said yes to. A switch they set themselves stays as it is.
    private func hearsThem() { if state.hearsRepliesFromNowOn() { state.syncVoiceSettings(speakReplies: true) } }

    func say(_ words: String, in voice: String) async {
        var ask: [String: Any] = ["op": "say", "text": words, "voice": voice]
        if let one = whoIsHere { (ask["actor_id"], ask["speaker_name"]) = (one.id, ActiveActors.shortName(for: one.name)) }
        sampling = true
        _ = try? await state.controlSocketSend(state.controlSocketPath, ask, 30)
        if !Task.isCancelled { sampling = false }
    }

    func stopSample() {
        guard sampling else { return }
        sampling = false
        state.stopSpeakingNow()
    }

    /// The one who is here has it from now on, and who comes later without a voice of their own, too.
    func keep(voice: String) {
        hearsThem()
        guard let one = whoIsHere else { return }
        if let seat = state.seatsByAgent[one.name] ?? state.seatsByAgent[ActiveActors.shortName(for: one.name)] { state.session?.setSeat(seat.key, voice: voice) }
        state.setVoice(voice, of: one)
    }

    var isWriting: Bool { cursors.talkingTo?() != nil }

    // MARK: What macOS is asked for

    func agree() { state.acceptDisclosure() }

    func ask(for beat: FirstMinute.Beat) {
        (switchAt, before) = (nil, Set(Self.onScreen().map(\.id)))
        hadSettings = hadSettings || settings != nil
        switch beat {
        case .hands: PermissionsModel.open("Privacy_Accessibility")
        case .eyes: PermissionsModel.open("Privacy_ScreenCapture")
        default: break
        }
    }

    private var settings: NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first }

    /// Settings, and every window macOS itself has opened since: what it asks, and where it wants a password.
    var macWindows: [CGRect] {
        guard let before else { return [] }
        let now = CACurrentMediaTime()
        guard now - macOnes.at > 0.12 else { return macOnes.frames }
        let settings = settings?.processIdentifier
        let theirs = Self.onScreen().filter { one in
            guard one.frame.width > 150, one.frame.height > 70 else { return false }
            return one.pid == settings ? one.isNormal : !before.contains(one.id) && Self.isMac(one.pid)
        }
        macOnes = (theirs.map(\.frame), now)
        return macOnes.frames
    }

    /// A window that is part of macOS. The desktop, the menu bar and the Dock always are there, and ask nothing.
    private static func isMac(_ pid: pid_t) -> Bool {
        guard let id = NSRunningApplication(processIdentifier: pid)?.bundleIdentifier else { return false }
        return id.hasPrefix("com.apple.") && !["finder", "dock", "WindowManager", "controlcenter", "notificationcenterui", "Spotlight", "systemuiserver"].contains(String(id.dropFirst(10)))
    }

    private static func onScreen() -> [(id: CGWindowID, pid: pid_t, frame: CGRect, isNormal: Bool)] {
        let listed = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return listed.compactMap { row in
            guard let id = row[kCGWindowNumber as String] as? CGWindowID, let pid = row[kCGWindowOwnerPID as String] as? pid_t, (row[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = row[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return nil }
            return (id, pid, frame, row[kCGWindowLayer as String] as? Int == 0)
        }
    }

    /// Settings goes again when it came for this. Whoever had it open keeps it.
    func tidy() {
        if !hadSettings { settings?.terminate() }
        (before, macOnes, switchAt) = (nil, ([], 0), nil)
    }

    var macSwitch: CGRect? {
        guard let settings,
              let window = ScreenPlaces().windows().first(where: { $0.pid == settings.processIdentifier })?.frame else { return nil }
        if finding == nil, allowed.now.accessibility {
            let display = Displays.containing(CGPoint(x: window.midX, y: window.midY)) ?? Displays.main
            finding = Task { [weak self] in
                let found = await Task.detached { AXSearch.toggle(beside: "xdive", of: settings, on: display) }.value
                try? await Task.sleep(for: .seconds(0.5))
                guard let self else { return }
                (switchAt, finding) = (found, nil)
            }
        }
        return switchAt.flatMap { window.contains(CGPoint(x: $0.midX, y: $0.midY)) ? $0 : nil } ?? window
    }

    var asksWhichApps: Bool { ControlPermission.note() != nil }

    // MARK: What the person does with it

    /// The tour that has the trigger `first-minute-ended`. By then they agreed to what is sent, or not: that is the tour's to look at.
    func showRound(with pointer: GuideCursor, in dark: [DarkScreen], then: @escaping @MainActor () -> Void) {
        Task {
            if state.tours.first == nil { await state.tours.refresh() }
            // Its window is gone when somebody has asked for the first minute anew.
            guard let tour = state.tours.first, let window = window() else {
                DarkScreen.rise(dark)
                return then()
            }
            await state.tours.start(tour, with: pointer, in: window, dark: dark, then: then)
        }
    }

    func clearTheIcon() { closePopover() }
    func get(_ first: FirstMinuteLook.First) {
        state.waitsForFirstAI = true
        if let page = URL(string: first.page) { NSWorkspace.shared.open(page) }
    }
    func remember(_ beat: FirstMinute.Beat?) {
        state.firstMinuteBeat = beat?.rawValue
        // Its eyes are open, or that waits for later: now it can be asked something.
        isDue = Self.isDue(at: beat)
        // "Later": an AI that wanted to look answers without it.
        if beat == .voice, !state.disclosureAccepted { state.sayLater() }
        // The tour needs all of it, so nobody is waited for any longer.
        if [nil, .round, .bye].contains(beat) { owes = nil }
        goLive()
    }

    private static func isDue(at beat: FirstMinute.Beat?) -> Bool { beat.map { ![.hello, .call, .hi, .hands, .eyes].contains($0) } ?? true }

    /// It goes on where it stopped the last time. Whoever was past those steps has said yes or no to them already.
    func goesOn(from beat: FirstMinute.Beat?) {
        isDue = Self.isDue(at: beat)
        goLive()
    }

    /// With their yes the service starts anew, for the company they chose. An AI that is still writing to them would lose its answer.
    private func goLive() {
        guard !isLive, isDue, owes == nil, state.disclosureAccepted else { return }
        isLive = true
        state.serveOnly(false)
        state.connect()
    }
}
