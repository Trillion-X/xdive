import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore

/// The first minute on this computer. Until the person agreed to what is sent, only the service runs, without a key: no session is
/// open, so nothing is captured and nothing is sent.
@MainActor final class FirstMinuteInApp: FirstMinuteWorld {
    private let state: AppState
    private let statusItem: () -> NSStatusItem?
    private let openPopover: () -> NSWindow?
    private let room: () -> StepBack?
    private let look: CursorLook = MacLook.current.rows()
    private var follows: String?
    private var isLive = false, hadHands = AXIsProcessTrusted()
    /// The switch as Accessibility says it, looked for beside the main thread.
    private var switchAt: CGRect?
    private var finding: Task<Void, Never>?
    private let send: ((ActorSeen, String) async -> Bool)?
    /// Every AI app here, also the ones that have xdive already.
    private lazy var installed = HarnessCatalog.detectInstalled().filter { HarnessMCPInstaller.spec(for: $0.id) != nil }
    private var allApps: [HarnessDefinition] { installed.map(\.definition) }
    private let voice = SpeechModels()
    private lazy var profiles = ProfileSetupController(appState: state)
    /// The windows there were before macOS was asked, those of macOS there are now, and when that was looked at.
    private var before: Set<CGWindowID>?, macOnes: (frames: [CGRect], at: Double) = ([], 0)
    private var hadSettings = false
    private var stopsListening: (() -> Void)?

    init(state: AppState, statusItem: @escaping () -> NSStatusItem? = { nil }, popover: @escaping () -> NSWindow? = { nil }, room: @escaping () -> StepBack? = { nil }) {
        (self.state, self.statusItem, openPopover, self.room) = (state, statusItem, popover, room)
        send = state.overlay.actorActions.onSendMessage
        isLive = state.session != nil
        if !isLive { state.serveOnly() }
        // Whoever has just come and chose nothing yet is heard only while they hold the keys.
        if !state.onboarded, state.companion.talkMode == nil, let hold = state.talkModes.first(where: { $0.stops.contains(.keyUp) }) { state.companion.talkMode = hold.id }
        voice.refresh()
    }

    /// Tells the guide when a message of the person went out.
    func tell(_ guide: FirstMinuteGuide) {
        state.overlay.actorActions.onSendMessage = { [weak guide, send] actor, text in
            let went = await send?(actor, text) ?? false
            if went { await guide?.said(to: ActiveActors.shortName(for: actor.name)) }
            return went
        }
    }

    func end() {
        finding?.cancel()
        state.overlay.actorActions.onSendMessage = send
        state.onboarded = true
        keepName()
        goLive()
    }

    var facts: FirstMinute.Facts {
        let hands = AXIsProcessTrusted()
        if hands, !hadHands { state.shortcutsChanged?() }  // its keys reach it in other apps from now on
        hadHands = hands
        return .init(somebodyIsHere: somebody != nil, agreed: state.disclosureAccepted, hands: hands, eyes: CGPreflightScreenCaptureAccess(), ears: MicStreamer.permission == .authorized, hasVoices: voice.available && voice.toCome[SpeechModels.voice] == 0)
    }

    // MARK: The person

    var person: String {
        get { Self.firstName(of: state) }
        set { if newValue != person { keepName(newValue) } }
    }
    static func firstName(of state: AppState) -> String { name(saved: state.activeProfileName).split(separator: " ").first.map(String.init) ?? "" }
    var sent: String { state.disclosureText }
    var opensAtLogin: Bool {
        get { state.launchAtLoginEnabled }
        set { if newValue != state.launchAtLoginEnabled { state.setLaunchAtLogin(newValue) } }
    }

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

    private var here: LiveCursor? {
        let here = state.overlay.cursors.shown.filter { $0.whose == nil && $0.here }
        return here.first { $0.id == follows } ?? here.first
    }

    var somebody: AIHere? {
        guard let one = here else { return nil }
        follows = one.id
        let card = one.cardFrame(look), tip = one.place.tip
        return AIHere(name: one.name, app: allApps.first { $0.id == one.actor.harnessId }?.name, says: one.says,
                      at: card.isNull ? look.arrow.offsetBy(dx: tip.x, dy: tip.y) : card.union(CGRect(origin: tip, size: .zero)))
    }

    func callable(_ ids: [String]) -> [AIApp] {
        ids.compactMap { id in installed.first { $0.id == id && $0.detectedBinary != nil && HarnessMCPInstaller.isConnected(harnessID: id) }.map { AIApp($0.definition, isIn: true) } }
    }

    /// It starts in a folder of its own, where nothing of the person's is.
    func call(_ app: AIApp, _ words: String) async -> String? {
        let folder = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".xdive/hello", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let ask: [String: Any] = ["op": "trigger", "modality": "first-minute", "force_spawn": true, "wait_for_spawns": true, "harness": app.id, "project": folder.path, "text": words]
        do {
            let answer = try await state.controlSocketSend(state.controlSocketPath, ask, 130)
            return answer["ok"] as? Bool == false ? answer["error"] as? String ?? "It could not be started." : nil
        } catch { return error.localizedDescription }
    }

    func lead(to place: CGPoint) {
        guard let one = here else { return }
        // Its card hangs to the right of its arrow, and the two together stand in the middle.
        _ = state.overlay.cursors.lead(one.id, to: CGPoint(x: place.x - 60, y: place.y - 20))
    }

    /// An AI with a shell can come at once (`crates/xdive-daemon/src/by_hand.rs`). The others get their tools when they start.
    var chats: (apps: [String], knowMe: Bool) {
        let withShell = allApps.filter(\.hasShell)
        return withShell.isEmpty ? (allApps.map(\.name), allApps.isEmpty) : (withShell.map(\.name), true)
    }
    func copyTheCall() { _ = XdiveDataRegistry.callPrompt().map(state.pasteboard.write) }
    var voiceToCome: Int { voice.toCome[SpeechModels.voice] ?? 0 }
    func bringTheVoice() { voice.bring(SpeechModels.voice) }

    func say(_ words: String, in voice: String) async {
        var ask: [String: Any] = ["op": "say", "text": words, "voice": voice]
        if let one = here { (ask["actor_id"], ask["speaker_name"]) = (one.actor.id, one.name) }
        _ = try? await state.controlSocketSend(state.controlSocketPath, ask, 30)
    }

    /// The one who is here has it from now on, and who comes later without a voice of their own, too.
    func keep(voice: String) {
        if let one = here, let seat = state.seatsByAgent[one.actor.name] ?? state.seatsByAgent[one.name] { state.session?.setSeat(seat.key, voice: voice) }
        if let one = here { state.setVoice(voice, of: one.actor.name) }
    }

    func listen(_ hears: (([Double]) -> Void)?) {
        stopsListening?()
        stopsListening = nil
        guard let hears, let mic = state.mic as? MicStreamer else { return }
        stopsListening = mic.listen({ samples in
            let bands = AudioLevel.spectralBands(samples)
            Task { @MainActor in hears(bands) }
        }, failed: { NSLog("first minute: the microphone does not open: %@", $0.localizedDescription) })
    }

    var isWriting: Bool { state.overlay.cursors.talkingTo?() != nil }

    // MARK: What macOS is asked for

    func agree() { state.acceptDisclosure() }

    func ask(for beat: FirstMinute.Beat) {
        (switchAt, before) = (nil, Set(Self.onScreen().map(\.id)))
        hadSettings = hadSettings || settings != nil
        switch beat {
        case .hands: PermissionsModel.open("Privacy_Accessibility")
        case .eyes: PermissionsModel.open("Privacy_ScreenCapture")
        case .ears: PermissionsModel.open("Privacy_Microphone")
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
        if finding == nil, AXIsProcessTrusted() {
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

    // MARK: What the person does with it

    var hasCircled: Bool { !state.overlay.hand.rings.isEmpty }
    var isInRoom: Bool { room()?.isOpen == true }
    var keysToTalk: [String] { state.companion.talk.keyCaps }
    var keysToTheRoom: [String] { StepBack.keys.keyCaps }

    // MARK: Where it is

    var icon: CGRect? { statusItem()?.button?.window.map { Self.shared($0.frame) } }
    var popover: CGRect? { openPopover().map { Self.shared($0.frame) } }
    var screens: [CGRect] { NSScreen.screens.map { Self.shared($0.visibleFrame) } }
    /// From AppKit's corner to the one all screens share here.
    private static func shared(_ frame: CGRect) -> CGRect {
        CGRect(x: frame.minX, y: Displays.main.heightPt - frame.maxY, width: frame.width, height: frame.height)
    }

    func remember(_ beat: FirstMinute.Beat?) {
        state.firstMinuteBeat = beat?.rawValue
        // Its eyes are open, or that waits for later: now it can be asked something.
        if beat.map({ ![.hello, .call, .hi, .hands, .eyes].contains($0) }) ?? true { goLive() }
    }

    private func goLive() {
        guard !isLive, state.disclosureAccepted else { return }
        isLive = true
        state.serveOnly(false)
        state.connect()
    }
}
