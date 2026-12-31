import AppKit
import Carbon
import Combine
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import XdiveRoomKit
import SwiftUI
import TrillionScreens

// xdive: menu-bar app. The companion lives on screen; this shell is the quiet
// utility around it (popover, first minute, settings).
//
//   xdive.app                      normal launch
//   XdiveApp --shot popover|first-minute|settings|settings-history [--theme light|dark] --out FILE
//                                     draw one window with sample data to a file, never on screen
//                                     (no brain connection, no microphone, no prompts)
//   XdiveApp --shot popover --live [--whole-list] [--open Favorites,Resting] --out FILE
//                                     the same with who is here now and the person's own folders, only read
//   XdiveApp --shot settings-speed --out DIR
//                                     click through every Settings page and back: the milliseconds until
//                                     each page was drawn, and what it looked like right then
//   xdive --self-test DIR             from the consent to a session with the app's own service,
//                                     settings isolated (see SelfTest.swift)

/// Borderless, transparent, non-activating `ScreenLookTopPinnedPanel` for the menu-bar popover.
/// Inherits all five AppKit frame overrides from `ScreenLookTopPinnedPanel` so macOS Auto Layout,
/// Space switches, and SwiftUI layout passes NEVER drift `maxY` upward or bounce from bottom-left.
final class PopoverPanel: ScreenLookTopPinnedPanel {
    var dockedFrameAdjuster: ((NSRect) -> NSRect)? {
        get { topPinnedFrameAdjuster }
        set { topPinnedFrameAdjuster = newValue }
    }
    var onDismiss: (() -> Void)?
    var onUserDragMoved: (() -> Void)?
    var onUserDragEnded: (() -> Void)?
    private(set) var isUserDragging = false {
        didSet { isUserDraggingWindow = isUserDragging || isUserResizing }
    }
    private(set) var isUserResizing = false {
        didSet { isUserDraggingWindow = isUserDragging || isUserResizing }
    }
    private var movedDuringCurrentDrag = false

    private(set) lazy var follow = WindowFit(self)

    func beginUserResize() {
        isUserResizing = true
    }

    func endUserResize() {
        isUserResizing = false
    }

    /// Synchronizes AppKit window-drag and floating-panel properties whenever
    /// the popover switches between docked (`menu_bar`) and undocked (`floating`) mode.
    func applyFloatingMode(_ floating: Bool) {
        // Set `isFloatingPanel` before `level` because AppKit's `isFloatingPanel` setter resets `level`.
        isFloatingPanel = floating
        level = floating ? .floating : .popUpMenu
        isMovable = floating
        isMovableByWindowBackground = floating
        collectionBehavior = floating
            ? [.moveToActiveSpace, .fullScreenAuxiliary]
            : [.moveToActiveSpace, .fullScreenAuxiliary, .transient]
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .leftMouseDown, isMovable, isMovableByWindowBackground, !isUserResizing {
            let originBefore = frame.origin
            isUserDragging = true
            movedDuringCurrentDrag = false
            super.sendEvent(event)
            let didMove = movedDuringCurrentDrag || frame.origin != originBefore
            isUserDragging = false
            movedDuringCurrentDrag = false
            if didMove && !isUserResizing {
                onUserDragEnded?()
            }
            return
        }
        super.sendEvent(event)
    }

    /// Invoked from `NSWindow.didMoveNotification` while the panel is visible.
    /// Programmatic `setFrame` calls are ignored so only live user drags update
    /// redock affordances and persisted placement.
    func noteDidMove() {
        guard isUserDragging, !isUserResizing else { return }
        movedDuringCurrentDrag = true
        onUserDragMoved?()
    }

    override func cancelOperation(_ sender: Any?) {
        onDismiss?()
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { // Escape
            onDismiss?()
            return
        }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
            onDismiss?()
            return true
        }
        let keys = event.modifierFlags.intersection([.command, .shift, .option, .control])
        if event.charactersIgnoringModifiers?.lowercased() == "z", keys == .command || keys == [.command, .shift] {
            let again = keys.contains(.shift)
            let isText = again ? whatWasTyped?.canRedo : whatWasTyped?.canUndo
            if isText != true, onTakeBack?(again) == true { return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Takes back what was done last in the panel, or does it again. False when there is nothing.
    var onTakeBack: ((_ again: Bool) -> Bool)?

    private var whatWasTyped: UndoManager? { (firstResponder as? NSTextView)?.undoManager ?? undoManager }

    /// Something else is the newest thing now: from here on only what is typed after it comes before it.
    func forgetsWhatWasTyped() {
        (firstResponder as? NSTextView)?.breakUndoCoalescing()
        whatWasTyped?.removeAllActions()
    }
}

/// The floating command box. Esc closes it, also when nothing in it has the focus.
final class CommandBoxPanel: NSPanel {
    override func keyDown(with event: NSEvent) {
        if event.keyCode == Keys.escapeKeyCode { close() } else { super.keyDown(with: event) }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let state: AppState
    init(state: AppState) { self.state = state }
    var statusItem: NSStatusItem?
    /// Borderless transparent menu-bar popover panel (replaces AppKit `NSPopover`).
    var popoverPanel: PopoverPanel?
    private var popoverHostController: NSHostingController<AnyView>?
    private let popoverAnchor = PopoverAnchorState()
    private var popoverMonitors: [Any] = []
    private var iconPresses: Any?
    private var popoverSpaceObserver: NSObjectProtocol?
    private var popoverMoveObserver: NSObjectProtocol?
    private var screenParamsObserver: AnyCancellable?
    private var popoverScreen: NSScreen?
    /// The screen on which somebody is shown the icon, by a tour or in the first minute: the one they look at.
    private var shownOn: CGDirectDisplayID?
    private var popoverLastBubbleSize = CGSize(width: PopoverView.fixedWidth, height: 200)
    private var headerDragStartMouse: CGPoint?
    private var headerDragStartTopLeft: CGPoint?
    private var resizeStartMouse: CGPoint?
    private var resizeStartBubbleSize: CGSize?
    private var resizeStartFrame: CGRect?
    private var surfaceViewerController: SurfaceViewerWindowController?
    private var handOver: HandOver?
    private var stepBack: StepBack?
    private var aiDesktopsObserver: AnyCancellable?
    private var firstMinute: (guide: FirstMinuteGuide, window: GuideWindow, looks: Looks)?
    private var firstAI: Task<Void, Never>?
    private var theatre: ShowTheatre?
    /// The addresses that opened xdive. They wait until it is there.
    private var openedBy: [URL]?
    private var link: Task<Void, Never>?
    /// The first minute asks for this itself, in a step of its own.
    @MainActor private lazy var askToSee = AskToSee(state: state, isOnStage: { [weak self] in self?.firstMinute != nil }, comes: { [weak self] in self?.closePopover() })
    var isPopoverShown: Bool { popoverPanel?.isVisible == true }
    private var shownPopover: NSWindow? { popoverPanel.flatMap { $0.isVisible ? $0 : nil } }
    private var settingsWindow: NSWindow?
    lazy var settingsNavigation: SettingsNavigationState = MainActor.assumeIsolated {
        SettingsNavigationState()
    }
    var hotkey: Hotkey?
    var stopHotkey: Hotkey?
    var openHotkey: Hotkey?
    var screenLayerHotkey: Hotkey?
    var wheelHotkey: Hotkey?
    var stepBackHotkey: ModifierChordHotkey?
    private var triggerHotkeys: [Hotkey] = []
    /// The command box as a floating window, when the menu-bar icon cannot hold the popover.
    var commandPanel: NSPanel?
    private var indicatorObserver: AnyCancellable?
    /// Built-in updates: nothing is asked until the user clicks
    /// "Check for Updates…" or turns on the daily check.
    var updates: UpdateController?
    let updateItem = NSMenuItem(title: "Check for Updates…", action: nil, keyEquivalent: "")
    let listenItem = NSMenuItem(title: "Pause listening", action: nil, keyEquivalent: "")

    /// Pause listening / Resume listening: the same row the voice and the brain write (ClientSession.setMicPaused).
    @objc func toggleListening() {
        guard let session = state.session else { return }
        session.setMicPaused(!session.micPaused)
    }

    @objc func openCommandBoxAction() {
        if let firstMinute, MainActor.assumeIsolated({ state.tours.running == nil }) {
            MainActor.assumeIsolated { firstMinute.window.wave() }
        } else if isPopoverShown {
            NSApp.activate(ignoringOtherApps: true)
            popoverPanel?.makeKeyAndOrderFront(nil)
        } else {
            openCommandBox()
        }
    }

    func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        let openItem = NSMenuItem(title: "Open xdive", action: #selector(openCommandBoxAction), keyEquivalent: "o")
        openItem.target = self
        appMenu.addItem(openItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        appMenu.addItem(.separator())
        updateItem.target = updates
        updateItem.action = #selector(UpdateController.menuAction)
        appMenu.addItem(updateItem)
        listenItem.target = self
        listenItem.action = #selector(toggleListening)
        appMenu.addItem(listenItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit xdive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)
        Self.standardMenus().forEach(main.addItem)
        NSApp.mainMenu = main
    }

    /// Edit and Window. AppKit finds these shortcuts only through the main menu: without them nothing could be pasted into
    /// a field, and Cmd+W would close no window.
    static func standardMenus() -> [NSMenuItem] {
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        window.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        return [edit, window].map { menu in
            let item = NSMenuItem()
            item.submenu = menu
            return item
        }
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        let openItem = NSMenuItem(title: "Open xdive", action: #selector(openCommandBoxAction), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        let micItem = NSMenuItem(title: listenItem.title, action: #selector(toggleListening), keyEquivalent: "")
        micItem.target = self
        menu.addItem(micItem)
        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: "")
        settingsItem.target = self
        menu.addItem(settingsItem)
        return menu
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        let isLogin = Self.isLogin(NSAppleEventManager.shared().currentAppleEvent)
        // Migrate legacy app data folders once on upgrade (V58).
        XdiveDataMove.migrateHomeDirs()
        NoticeFeed.openSaved()
        state.applyCurrentScreenLook()
        // Apps a crashed or killed run asked for their accessibility tree go back first.
        try? FileManager.default.createDirectory(at: UpdateController.profile, withIntermediateDirectories: true)
        SecureFieldMask.manualStateFile = UpdateController.profile.appendingPathComponent("manual-accessibility.json")
        SecureFieldMask.restoreAfterCrash()
        let u = UpdateController(state: state)
        u.changed = { [weak self] in self?.refreshUpdateItem() }
        state.openUpdate = { [weak self, weak u] in
            self?.closePopover()
            u?.menuAction()
        }
        updates = u
        installMenu()
        u.start()
        CommandBox.seedDefaultStatusItemPosition(in: .standard)
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.autosaveName = CommandBox.statusItemAutosaveName
        item.button?.appearance = nil
        item.button?.window?.appearance = nil
        item.button?.image = StatusIcon.image()
        item.button?.target = self
        item.button?.action = #selector(togglePopover)
        item.button?.sendAction(on: .rightMouseUp)  // The local monitor owns left presses, including replica icons.
        item.button?.setAccessibilityLabel("xdive")
        statusItem = item
        // On a screen that isn't in use macOS shows a copy of the icon, and brings the icon itself only while the first click there goes on.
        // The press comes here all the same, but it lies beside the button. So it is heard here. With ⌘ down it is macOS's: it moves icons.
        // Decide whether this is the icon BEFORE considering outside dismissal. The pointer can
        // already be somewhere else, and on a second display the button frame can still be the old one.
        iconPresses = NSEvent.addLocalMonitorForEvents(matching: StatusIcon.down) { [weak self] event in
            guard let self else { return event }
            return StatusIcon.route(event, in: event.window, icon: self.statusItem?.button?.window, toggle: self.iconPressed) {
                self.dismissIfOutside(event)
            }
        }

        state.overlay.model.visible = state.showFloatingVoiceOrb
        state.overlay.model.followPointer = state.followCursor
        state.overlay.show()
        indicatorObserver = state.$status.combineLatest(state.$live, state.$captureMode, state.$privateApp)
            .combineLatest(state.$label, state.$listening, state.$voiceGateNotice)
            .combineLatest(state.$pendingDecisions, state.$heardVoiceActive, state.$isHeardInRoom)
            .combineLatest(state.$activeSpeakerName, state.$activeSpeakerVerified, state.$listeningOff)
            .sink { [weak self] _ in
                // Published emits before the properties are set.
                DispatchQueue.main.async { self?.refreshIndicator() }
            }
        state.hearingChanged = { [weak self] in DispatchQueue.main.async { self?.refreshIndicator() } }
        state.showDisclosure = { [weak self] in MainActor.assumeIsolated { _ = self?.askToSee.ask() } }
        state.showMeRound = { [weak self] in
            self?.settingsWindow?.close()
            MainActor.assumeIsolated { self?.beginFirstMinute() }
        }
        MainActor.assumeIsolated {
            // Behind the notch, or in a menu bar that is away, nobody sees it.
            OwnControls.icon = { [weak self] in self.flatMap { $0.commandBoxPresentation == .popover ? $0.statusItemButtonScreenFrame() : nil } }
            state.startTour = { [weak self] in self?.startTour($0) }
            state.tours.world = { [weak self, state] in
                TourInApp(state: state, icon: { self?.statusItemButtonScreenFrame() }, click: { self?.statusItem?.button?.performClick(nil) }, popover: { self?.shownPopover }, room: { self?.stepBack }) { self?.openCommandBox() }
            }
        }
        state.openDrawingAndLayersToolbar = { [weak self] in
            self?.toggleScreenLayerInteractive()
        }
        MainActor.assumeIsolated {
            let stepBack = StepBack(window: surfaceViewer, desktops: surfaceViewer.controller, overlay: state.overlay, handOver: nil)
            state.overlay.cursors.onEverybody = { [weak stepBack] in stepBack?.open() }
            stepBack.addAnAI = { [weak self, weak stepBack] in
                stepBack?.goHome()
                self?.state.addPeerLauncherOpen = true
                self?.openCommandBox()
            }
            self.stepBack = stepBack
            syncAIDesktopsLiveState()
            aiDesktopsObserver = NotificationCenter.default.publisher(for: AIDesktops.didChangeNotification)
                .sink { [weak self] _ in
                    MainActor.assumeIsolated {
                        self?.syncAIDesktopsLiveState()
                    }
                }
        }
        state.onPickVoice = { [weak self] key in
            Task { @MainActor in
                guard let self else { return }
                if self.state.voices.isEmpty { await self.state.voiceStack.refresh() }
                guard !self.state.voices.isEmpty else { return self.showSettings(pane: .voice) }
                let actor = self.state.actors.first { ($0.canonicalKey ?? $0.id) == key }
                self.voiceChoices(for: key, current: self.currentVoice(actor?.voice)).popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
            }
        }
        state.openSettings = { [weak self] in self?.showSettings(pane: $0) }
        state.onOpenMenu = { [weak self] in
            guard let self, !isPopoverShown, commandPanel?.isVisible != true else { return }
            showCommandBox()
        }
        state.onOpenSurfaceViewer = { [weak self] actors in
            self?.openSurfaceViewer(actors: actors)
        }
        state.onOpenSharedScreen = { [weak self] id in
            self?.openSurfaceViewer(actors: [], sharedScreenID: id)
        }
        state.onWallSign = { [weak self] group, place in
            MainActor.assumeIsolated { self?.surfaceViewer.joins(group, at: place) }
        }
        state.onPeerMessageToast = { [weak self] speakerID, speakerName, provider, harness, model, sessionTitle, text in
            Task { @MainActor in
                RoomMessageToastController.shared.onReply = { [weak self] message in
                    PeerReplyRequest.shared.message = message
                    self?.openCommandBoxAction()
                }
                RoomMessageToastController.shared.show(
                    id: UUID().uuidString,
                    speakerID: speakerID,
                    speakerName: speakerName,
                    provider: provider,
                    harness: harness,
                    model: model,
                    sessionTitle: sessionTitle,
                    speaking: self?.state.actors.first { $0.goes(by: speakerID) }?.speaking == true,
                    text: text
                )
            }
        }
        state.onJoined = { [weak self] actor, isNew in
            Task { @MainActor in
                let toast = RoomMessageToastController.shared
                toast.onWriteTo = { [weak self] actor in
                    if let actor { PeerReplyRequest.shared.message = RoomToastMessage(actor, text: "") }
                    self?.openCommandBoxAction()
                }
                toast.onQuiet = { [weak self] in self?.state.showsWhoJoins = false }
                toast.joined(actor, isNew: isNew)
            }
        }
        state.onChromeTrigger = { [weak self] op, _ in
            self?.handleChromeTrigger(op)
        }
        state.shortcutsChanged = { [weak self] in self?.registerShortcuts() }
        state.speech.mayFetch = true
        screenParamsObserver = Displays.onMove { [weak self] in
            self?.clampFloatingPopoverToVisibleDisplays()
            self?.firstMinuteMoves()
        }
        Task { @MainActor [weak self] in
            await self?.state.partyPresence.refresh()
            self?.state.startCoordinatorDecisionPolling()
        }
        registerShortcuts()
        MainActor.assumeIsolated {
            state.profileTriggers.onChange = { [weak self] in
                guard let self else { return }
                self.registerShortcuts()
                self.state.session?.updateResumePhrases(self.state.profileTriggers.resumePhrases)
            }
        }
        // Hands-free opens the microphone again when the default microphone changes (AirPods in or out), and when the Mac wakes.
        DefaultMicrophoneWatch.start { [weak self] in self?.state.microphoneMayWorkAgain() }
        MainActor.assumeIsolated { state.closesTheMicrophoneWhileLocked() }
        MainActor.assumeIsolated { state.endsDictating(whenNobodySees: { [weak self] in [self?.popoverPanel, self?.commandPanel] }) }
        state.recordStatus()  // what `xdive-client doctor` reports for this app, not for a terminal
        switch state.start {
        case .firstMinute(let beat): MainActor.assumeIsolated { beginFirstMinute(from: beat) }
        case .work:
            state.connect()
            MainActor.assumeIsolated {
                waitForTheFirstAI()
                if !isLogin { opensWhenTheyOpenedIt() }
            }
        }
    }

    /// Whether macOS opened xdive because somebody logged in.
    static func isLogin(_ start: NSAppleEventDescriptor?) -> Bool {
        guard let start, start.eventClass == kCoreEventClass, start.eventID == kAEOpenApplication else { return false }
        return start.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
    }

    /// Whoever opens xdive wants to see it. Not whoever only puts a new version in place while somebody works: `XDIVE_STARTS_QUIETLY`.
    @MainActor private func opensWhenTheyOpenedIt() {
        guard ProcessInfo.processInfo.environment["XDIVE_STARTS_QUIETLY"] == nil else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))  // the icon has its place in the menu bar by then
            guard let self else { return }
            if let openedBy { application(NSApp, open: openedBy) } else { openCommandBoxAction() }
        }
    }

    /// They went to get their first AI. As soon as one is on this Mac, xdive says so beside its icon, and the stage opens when they want it.
    @MainActor private func waitForTheFirstAI() {
        firstAI?.cancel()
        guard state.waitsForFirstAI else { return }
        firstAI = Task { [weak self] in
            while (try? await Task.sleep(for: .seconds(4))) != nil {
                let isHere = await Task.detached(priority: .utility) { !FirstMinuteInApp.found().isEmpty }.value
                guard let self, state.waitsForFirstAI else { return }
                if isHere, firstMinute == nil, state.tours.running == nil { return beginFirstMinute(from: FirstMinuteGuide.here) }
            }
        }
    }

    /// The lights go out, the film plays, and the steps follow on the same stage. `from`: where it stopped the last time; the film was
    /// seen then.
    @MainActor func beginFirstMinute(from beat: String? = nil) {
        state.tours.stop()
        firstMinute?.guide.drop()
        theatre?.end()
        firstMinute?.looks.end()
        firstMinute?.window.end()
        askToSee.close()
        let world = FirstMinuteInApp(state: state, icon: { [weak self] in self?.statusItemButtonScreenFrame() }, popover: { [weak self] in self?.shownPopover }, close: { [weak self] in self?.closePopover() })
        let guide = FirstMinuteGuide(world: world, saved: beat), window = GuideWindow(guide.pointer), looks = Looks()
        world.tell(guide)
        world.window = { [weak window] in window }
        guide.onEnd = { [weak self, isHere = guide.isHere] in
            looks.end()
            window.end()
            world.end()
            self?.firstMinute = nil
            self?.state.isShownRound = false
            self?.isShown()
            if isHere { self?.state.waitsForFirstAI = false }
            self?.waitForTheFirstAI()
        }
        guide.onStart = { [weak self] in
            self?.state.waitsForFirstAI = false
            self?.beginFirstMinute(from: FirstMinute.Beat.hello.rawValue)
        }
        // Without a screen there is nothing to see, and nobody to ask.
        guard let theatre = ShowTheatre(name: world.person, guide: guide) else { return }
        (firstMinute, self.theatre, shownOn, state.isShownRound) = ((guide, window, looks), theatre, theatre.display, true)
        theatre.onSteps = { [weak state] in
            world.goesOn(from: guide.minute.beat)
            guide.begin()
            window.begin()
            looks.begin {
                guide.look()
                if state?.tours.running == nil { window.lie(guide.stage == nil ? .byDay : .overTheDark) }
                return guide.minute.beat == .hi ? guide.look.seconds.looks / 4 : guide.look.seconds.looks
            }
        }
        theatre.onEnd = { [weak self, weak theatre] in if self?.theatre === theatre { self?.theatre = nil } }
        Task { @MainActor [weak theatre] in
            try? await Task.sleep(for: .seconds(guide.look.seconds.starts))
            if beat == nil { theatre?.play() } else { theatre?.goOn() }
        }
    }

    /// Its screen was unplugged or has another size now: it goes on at the same step, where the pointer is.
    @MainActor private func firstMinuteMoves() {
        guard let theatre, !theatre.hasItsScreen, let guide = firstMinute?.guide else { return }
        beginFirstMinute(from: theatre.isFilm ? nil : guide.minute.beat?.rawValue)
    }

    /// Opening xdive again (Dock, Finder, Spotlight) opens or focuses the command box,
    /// so it is always reachable from the Dock as well as the menu-bar icon.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openCommandBoxAction()
        return false
    }

    /// `xdive://pane-voice/Speed`: a page or a program on this Mac shows somebody that part of xdive (`OwnLinks`).
    func application(_ application: NSApplication, open urls: [URL]) {
        guard statusItem != nil else {
            openedBy = urls
            return
        }
        guard let target = urls.lazy.compactMap(OwnLinks.target).first else { return }
        MainActor.assumeIsolated { shows(target) }
    }

    /// Any web page can hold such an address, so it only shows, and ends nothing: not a tour, not what somebody dictates into the popover,
    /// not what is open over a page of Settings.
    @MainActor private func shows(_ target: Tour.Target) {
        guard firstMinute == nil, state.tours.running == nil, state.voiceCaptureMode != .turnDictate, settingsWindow?.attachedSheet == nil else { return }
        link?.cancel()
        let pane = OwnLinks.pane(target)
        if pane != nil || target.screen == OwnLinks.settings { showSettings(pane: pane) } else { openCommandBox(listens: false) }
        guard target.screen != OwnLinks.settings else { return }
        link = Task { [marks = state.overlay.marks] in await OwnLinks.points(at: target, on: marks) }
    }

    /// The command box: the popover under the menu-bar icon when the icon is
    /// on screen and clear of the notch, else a floating window (CommandBox).
    /// `listens`: hands-free may open the microphone with it.
    func openCommandBox(listens: Bool = true) {
        NSApp.activate(ignoringOtherApps: true)
        showCommandBox(listens: listens)
    }

    /// The menu-bar click and the open shortcut both come here. Opens the unified
    /// borderless transparent `PopoverPanel` positioned directly below the `X`
    /// status button so the gradient-filled triangle tip touches under the icon,
    /// clamped horizontally inside the active screen's `visibleFrame`. Falls back
    /// to the floating window when the menu-bar icon is hidden or behind a notch.
    func showCommandBox(listens: Bool = true) {
        guard !isPopoverShown else { return }
        if let p = commandPanel, p.isVisible {  // already open, maybe because the popover did not fit
            p.makeKeyAndOrderFront(nil)
            return
        }
        let savedPlacement = state.surfacePlacementStore.placement
        let startFloating = savedPlacement.isFloating
        let buttonFrame = statusItemButtonScreenFrame()
        let activeScreen: NSScreen? = {
            if !startFloating, let s = menuBarScreen { return s }
            return NSScreen.main ?? NSScreen.screens.first
        }()
        guard let screen = activeScreen else {
            showCommandPanel()
            return
        }
        if !startFloating && (commandBoxPresentation != .popover || buttonFrame == nil) {
            showCommandPanel()
            return
        }
        commandPanel?.close()
        popoverScreen = screen
        popoverAnchor.isFloating = startFloating
        popoverAnchor.isNearRedockZone = false
        popoverAnchor.customWidth = state.popoverCustomWidth
        popoverAnchor.customHeight = state.popoverCustomHeight
        popoverAnchor.isMentionPickerOpen = false

        let screenMaxHeight = CommandBox.maxHeight(visibleFrame: screen.visibleFrame)
        let savedWidth = state.popoverCustomWidth ?? PopoverView.fixedWidth
        let initialWidth = PopoverView.clampedWidth(savedWidth)
        let maxCeiling = PopoverView.ceiling(for: state, screenMaxHeight: screenMaxHeight)

        let hostView = PopoverPanelHostView(
            anchor: popoverAnchor,
            buildContent: { [weak self] arrowX, floating, nearRedock, customWidth, customHeight in
                guard let self else { return PopoverView(state: AppState.shared) }
                let expanded = self.state.coordinatorChatExpanded || self.state.addPeerLauncherOpen
                return self.commandView(
                    on: screen,
                    showArrow: !floating,
                    arrowOffsetX: floating ? nil : arrowX,
                    isFloating: floating,
                    isNearRedockZone: nearRedock,
                    preferredWidth: customWidth,
                    preferredHeight: expanded ? customHeight : nil
                )
            },
            onSizeChange: { [weak self] newSize in
                self?.repositionPopover(bubbleSize: newSize)
            }
        )
        let host = AppWindows.host("screen:xdive/menu-bar-popover") { hostView }
        // Single-writer sizing: unconditionally disable AppKit's `.preferredContentSize` constraint writer.
        host.sizingOptions = []
        host.view.wantsLayer = true
        host.view.layer?.backgroundColor = NSColor.clear.cgColor
        popoverHostController = host

        let fitted = host.sizeThatFits(in: CGSize(width: initialWidth, height: 0))
        let initialBubbleSize = PopoverView.panelSize(fitted, ceiling: maxCeiling)
        let minimum = PopoverView.panelMinimum(for: initialBubbleSize)
        popoverLastBubbleSize = initialBubbleSize

        let initialFrame: CGRect
        if startFloating {
            let displays = SurfaceDisplayMetrics.currentDisplays()
            let primaryID = NSScreen.screens.first.map { SurfaceDisplayMetrics.displayID(for: $0, fallbackIndex: 0) }
            let resolved = SurfacePlacementMath.resolvedFloatingFrame(
                placement: savedPlacement,
                bubbleSize: initialBubbleSize,
                displays: displays,
                primaryDisplayID: primaryID
            )
            let pinned = ScreenLookDockMath.topPinnedFrame(
                currentFrame: resolved.frame,
                targetBubbleSize: initialBubbleSize,
                buttonFrame: nil,
                visibleFrame: screen.visibleFrame,
                isFloating: true,
                minSize: minimum,
                maxWidth: PopoverView.maxWidth
            )
            popoverAnchor.arrowOffsetX = nil
            initialFrame = pinned.frame
        } else if let buttonFrame {
            let pinned = ScreenLookDockMath.topPinnedFrame(
                currentFrame: .zero,
                targetBubbleSize: initialBubbleSize,
                buttonFrame: buttonFrame,
                visibleFrame: screen.visibleFrame,
                isFloating: false,
                minSize: minimum,
                maxWidth: PopoverView.maxWidth
            )
            popoverAnchor.arrowOffsetX = pinned.arrowOffsetX.map {
                PopoverBubbleShape.clampedArrowOffsetX($0, in: pinned.frame.width)
            }
            initialFrame = pinned.frame
        } else {
            showCommandPanel()
            return
        }

        let panel = PopoverPanel(
            contentRect: initialFrame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.reDispatchesFirstClickWhenInactive = false
        panel.minSize = minimum
        panel.maxSize = NSSize(width: PopoverView.maxWidth, height: max(PopoverView.minHeight, screenMaxHeight))
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.applyFloatingMode(startFloating)
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.appearance = state.appearanceMode.nsAppearance
        panel.setAccessibilityLabel("xdive popover")
        panel.onDismiss = { [weak self] in self?.closePopover() }
        panel.onTakeBack = { [weak self] again in MainActor.assumeIsolated { self?.state.aiList.takeBack(again: again) ?? false } }
        MainActor.assumeIsolated { state.aiList.onChange = { [weak panel] in panel?.forgetsWhatWasTyped() } }
        panel.onUserDragMoved = { [weak self] in self?.handleFloatingPanelDragMoved() }
        panel.onUserDragEnded = { [weak self] in self?.handleFloatingPanelDragEnded() }
        panel.topPinnedFrameAdjuster = { [weak self, weak panel] proposed in
            guard let self else { return proposed }
            let activeScreen = (!self.popoverAnchor.isFloating ? self.menuBarScreen : nil)
                ?? self.popoverScreen ?? panel?.screen ?? NSScreen.main
            guard let visible = activeScreen?.visibleFrame else { return proposed }
            let btnFrame = self.popoverAnchor.isFloating ? nil : self.statusItemButtonScreenFrame()
            let current = panel?.frame ?? proposed
            return ScreenLookDockMath.topPinnedFrame(
                currentFrame: current,
                targetBubbleSize: proposed.size,
                buttonFrame: btnFrame,
                visibleFrame: visible,
                isFloating: self.popoverAnchor.isFloating,
                minSize: panel?.minSize ?? minimum,
                maxWidth: PopoverView.maxWidth
            ).frame
        }
        panel.contentViewController = host
        panel.setFrame(initialFrame, display: true)

        popoverPanel = panel
        state.setPopoverOpen(true)
        installPopoverDismissMonitors(panel: panel)
        panel.orderFrontRegardless()
        MainActor.assumeIsolated { panel.follow.redrawShadow() }
        panel.makeKey()
        if !startFloating {
            keepPopoverOnScreen()
        }
        if listens { state.ensureHandsFreeMicActive() }
        Task { @MainActor [weak self] in
            await self?.state.refreshPendingDecisions()
        }
    }

    func commandView(
        on screen: NSScreen,
        showArrow: Bool = true,
        arrowOffsetX: CGFloat? = nil,
        isFloating: Bool = false,
        isNearRedockZone: Bool = false,
        preferredWidth: CGFloat? = nil,
        preferredHeight: CGFloat? = nil
    ) -> PopoverView {
        PopoverView(state: state,
                    openSettings: { [weak self] in self?.openSettings() },
                    openHarnessesSettings: { [weak self] kind in
                        self?.showSettings(pane: .harnesses, harnessKindFilter: kind)
                    },
                    maximumHeight: CommandBox.maxHeight(visibleFrame: screen.visibleFrame),
                    preferredWidth: preferredWidth,
                    preferredHeight: preferredHeight,
                    showArrow: showArrow,
                    arrowOffsetX: arrowOffsetX,
                    isFloating: isFloating,
                    isNearRedockZone: isNearRedockZone,
                    onToggleDock: { [weak self] in self?.togglePopoverDock() },
                    onHeaderDragChanged: { [weak self] mouseLocation in
                        self?.handlePopoverHeaderDragChanged(mouseLocation: mouseLocation)
                    },
                    onHeaderDragEnded: { [weak self] in
                        self?.handlePopoverHeaderDragEnded()
                    },
                    onResizeChanged: { [weak self] edge, mouseLocation in
                        self?.handlePopoverResizeChanged(edge: edge, mouseLocation: mouseLocation)
                    },
                    onResizeEnded: { [weak self] in
                        self?.handlePopoverResizeEnded()
                    },
                    onResetSize: { [weak self] in
                        self?.resetPopoverSize()
                    },
                    onMentionPickerOpenChanged: { [weak self] isOpen in
                        self?.popoverAnchor.isMentionPickerOpen = isOpen
                    },
                    registerDismissMentionPicker: { [weak self] dismiss in
                        self?.popoverAnchor.onDismissMentionPicker = dismiss
                    },
                    registerCloseInFront: { [weak self] close in
                        self?.popoverAnchor.onCloseInFront = close
                    },
                    onOpenSurfaceViewer: { [weak self] actors in
                        self?.openSurfaceViewer(actors: actors)
                    })
    }

    func togglePopoverDock() {
        if popoverAnchor.isFloating {
            dockPopover()
        } else {
            undockPopover()
        }
    }

    func undockPopover() {
        if !isPopoverShown {
            state.surfacePlacementStore.update(
                SurfacePlacement(anchor: SurfacePlacement.anchorFloating, x: 0.82, y: 0.88, display_id: SurfacePlacement.primaryDisplayID)
            )
            showCommandBox()
            return
        }
        guard let panel = popoverPanel else { return }
        popoverAnchor.isFloating = true
        popoverAnchor.isNearRedockZone = false
        panel.applyFloatingMode(true)
        var frame = panel.frame
        if let screen = panel.screen ?? NSScreen.main {
            // Drop down smoothly by 28pt when detaching from the menu-bar caret so the float state feels tactile.
            frame.origin.y -= 28
            frame = CommandBox.clamped(frame, to: screen.visibleFrame)
            panel.setFrame(frame, display: true, animate: true)
        }
        state.surfacePlacementStore.undock(at: frame)
        MainActor.assumeIsolated { panel.follow.redrawShadow() }
    }

    func dockPopover() {
        popoverAnchor.isFloating = false
        popoverAnchor.isNearRedockZone = false
        state.surfacePlacementStore.dock()
        guard let panel = popoverPanel else { return }
        panel.applyFloatingMode(false)
        keepPopoverOnScreen()
        MainActor.assumeIsolated { panel.follow.redrawShadow() }
    }

    private func handlePopoverHeaderDragChanged(mouseLocation: CGPoint) {
        guard let panel = popoverPanel, panel.isVisible else { return }
        if headerDragStartMouse == nil {
            headerDragStartMouse = mouseLocation
            headerDragStartTopLeft = CGPoint(x: panel.frame.minX, y: panel.frame.maxY)
        }
        guard let startMouse = headerDragStartMouse, let startTopLeft = headerDragStartTopLeft else { return }
        let dx = mouseLocation.x - startMouse.x
        let dy = mouseLocation.y - startMouse.y

        if !popoverAnchor.isFloating {
            let dist = hypot(dx, dy)
            guard SurfacePlacementMath.shouldTearOff(dragDistance: dist) else { return }
            popoverAnchor.isFloating = true
            panel.applyFloatingMode(true)
        }

        // Keep top-left anchored under the cursor across all displays (even when the 9pt caret collapses on tear-off).
        let nextOrigin = CGPoint(
            x: (startTopLeft.x + dx).rounded(),
            y: (startTopLeft.y + dy - panel.frame.height).rounded()
        )
        let nextFrame = CGRect(origin: nextOrigin, size: panel.frame.size)
        panel.setFrame(nextFrame, display: true)
        updateRedockZoneState(for: nextFrame, mouseLocation: mouseLocation)
    }

    private func handlePopoverHeaderDragEnded() {
        defer {
            headerDragStartMouse = nil
            headerDragStartTopLeft = nil
        }
        handleFloatingPanelDragEnded()
    }

    /// Live user edge/corner drag-resize handler: clamps width to `340...640` and height to `260...840`
    /// (bounded by display visible height), keeps the top caret anchored cleanly beneath the menu-bar
    /// icon when docked, and smoothly updates the floating panel frame when detached.
    private func handlePopoverResizeChanged(edge: PopoverResizeEdge, mouseLocation: CGPoint) {
        guard let panel = popoverPanel, panel.isVisible else { return }
        if resizeStartMouse == nil {
            resizeStartMouse = mouseLocation
            resizeStartBubbleSize = popoverLastBubbleSize
            resizeStartFrame = panel.frame
            // Disable AppKit preferredContentSize constraints during active drag-resize so
            // dragging smaller shrinks BOTH the view and the NSPanel immediately without fightback.
            popoverHostController?.sizingOptions = []
        }
        guard let startMouse = resizeStartMouse,
              let startSize = resizeStartBubbleSize,
              let startFrame = resizeStartFrame else { return }

        let screen = menuBarScreen ?? popoverScreen ?? panel.screen ?? NSScreen.main
        let screenMaxHeight = screen.map { CommandBox.maxHeight(visibleFrame: $0.visibleFrame) }

        let dx = mouseLocation.x - startMouse.x
        let dy = startMouse.y - mouseLocation.y // AppKit screen Y grows upward; dragging down increases height

        var nextWidth = popoverAnchor.customWidth ?? startSize.width
        var nextHeight = popoverAnchor.customHeight

        switch edge {
        case .left:
            nextWidth = PopoverView.clampedWidth(startSize.width - dx)
        case .right:
            nextWidth = PopoverView.clampedWidth(startSize.width + dx)
        case .bottom:
            nextHeight = PopoverView.clampedHeight(startSize.height + dy, screenLimit: screenMaxHeight)
        case .bottomLeft:
            nextWidth = PopoverView.clampedWidth(startSize.width - dx)
            nextHeight = PopoverView.clampedHeight(startSize.height + dy, screenLimit: screenMaxHeight)
        case .bottomRight:
            nextWidth = PopoverView.clampedWidth(startSize.width + dx)
            nextHeight = PopoverView.clampedHeight(startSize.height + dy, screenLimit: screenMaxHeight)
        }

        let resolvedWidth = edge.affectsWidth ? nextWidth : PopoverView.clampedWidth(popoverAnchor.customWidth ?? startSize.width)
        let resolvedHeight = edge.affectsHeight
            ? (nextHeight ?? PopoverView.clampedHeight(startSize.height, screenLimit: screenMaxHeight))
            : (popoverAnchor.customHeight ?? startSize.height)

        if edge.affectsWidth {
            popoverAnchor.customWidth = resolvedWidth
        }
        if edge.affectsHeight {
            if !state.coordinatorChatExpanded {
                state.coordinatorChatExpanded = true
            }
            popoverAnchor.customHeight = resolvedHeight
        }

        let nextBubbleSize = CGSize(width: resolvedWidth, height: resolvedHeight)
        popoverLastBubbleSize = nextBubbleSize

        if popoverAnchor.isFloating {
            let nextMinX: CGFloat
            if edge == .left || edge == .bottomLeft {
                nextMinX = (startFrame.maxX - resolvedWidth).rounded()
            } else {
                nextMinX = startFrame.minX
            }
            let nextMinY = (startFrame.maxY - resolvedHeight).rounded()
            var nextFrame = CGRect(x: nextMinX, y: nextMinY, width: resolvedWidth, height: resolvedHeight)
            if let visible = screen?.visibleFrame {
                nextFrame = CommandBox.clamped(nextFrame, to: visible)
            }
            panel.setFrame(nextFrame, display: true)
            MainActor.assumeIsolated { panel.follow.redrawShadow() }
        } else {
            keepPopoverOnScreen()
        }
    }

    private func handlePopoverResizeEnded() {
        defer {
            resizeStartMouse = nil
            resizeStartBubbleSize = nil
            resizeStartFrame = nil
        }
        state.setPopoverCustomSize(
            width: popoverAnchor.customWidth,
            height: popoverAnchor.customHeight
        )
        if popoverAnchor.isFloating, let panel = popoverPanel {
            state.surfacePlacementStore.undock(at: panel.frame)
        }
    }

    private func resetPopoverSize() {
        popoverAnchor.customWidth = nil
        popoverAnchor.customHeight = nil
        popoverHostController?.sizingOptions = []
        state.resetPopoverCustomSize()
        keepPopoverOnScreen()
    }

    private func handleFloatingPanelDragMoved() {
        guard let panel = popoverPanel, panel.isVisible, popoverAnchor.isFloating else { return }
        updateRedockZoneState(for: panel.frame, mouseLocation: NSEvent.mouseLocation)
    }

    private func handleFloatingPanelDragEnded() {
        guard let panel = popoverPanel, panel.isVisible, popoverAnchor.isFloating else { return }
        if popoverAnchor.isNearRedockZone {
            dockPopover()
            return
        }
        var frame = panel.frame
        if abs(frame.height - popoverLastBubbleSize.height) > 0.5 {
            let topY = frame.maxY
            frame = CGRect(
                x: frame.minX,
                y: topY - popoverLastBubbleSize.height,
                width: popoverLastBubbleSize.width,
                height: popoverLastBubbleSize.height
            )
        }
        let screens = NSScreen.screens
        let anchorPoint = CGPoint(x: frame.midX, y: frame.midY)
        if let targetVisible = CommandBox.visibleFrame(at: anchorPoint, screens: screens.map { ($0.frame, $0.visibleFrame) })
            ?? CommandBox.visibleFrame(at: NSEvent.mouseLocation, screens: screens.map { ($0.frame, $0.visibleFrame) }) {
            let clamped = CommandBox.clamped(frame, to: targetVisible)
            if clamped != panel.frame {
                panel.setFrame(clamped, display: true)
            }
        } else if frame != panel.frame {
            panel.setFrame(frame, display: true)
        }
        state.surfacePlacementStore.undock(at: panel.frame)
        MainActor.assumeIsolated { panel.follow.redrawShadow() }
    }

    private func updateRedockZoneState(for panelFrame: CGRect, mouseLocation: CGPoint) {
        let screens = NSScreen.screens
        let targetVisible = CommandBox.visibleFrame(at: mouseLocation, screens: screens.map { ($0.frame, $0.visibleFrame) })
            ?? popoverPanel?.screen?.visibleFrame
        let nearRedock: Bool
        if let targetVisible {
            nearRedock = SurfacePlacementMath.shouldSnapToRedock(
                panelFrame: panelFrame,
                buttonFrame: statusItemButtonScreenFrame(),
                visibleFrame: targetVisible
            )
        } else {
            nearRedock = false
        }
        if popoverAnchor.isNearRedockZone != nearRedock {
            popoverAnchor.isNearRedockZone = nearRedock
        }
    }

    private func clampFloatingPopoverToVisibleDisplays() {
        guard let panel = popoverPanel, panel.isVisible, popoverAnchor.isFloating else { return }
        let displays = SurfaceDisplayMetrics.currentDisplays()
        let primaryID = NSScreen.screens.first.map { SurfaceDisplayMetrics.displayID(for: $0, fallbackIndex: 0) }
        let resolved = SurfacePlacementMath.resolvedFloatingFrame(
            placement: state.surfacePlacementStore.placement,
            bubbleSize: panel.frame.size,
            displays: displays,
            primaryDisplayID: primaryID
        )
        panel.setFrame(resolved.frame, display: true)
        MainActor.assumeIsolated { panel.follow.redrawShadow() }
    }

    @MainActor private var surfaceViewer: SurfaceViewerWindowController {
        if let surfaceViewerController { return surfaceViewerController }
        let viewer = SurfaceViewerWindowController(state: state)
        surfaceViewerController = viewer
        return viewer
    }

    @MainActor func syncAIDesktopsLiveState(_ enabled: Bool = AIDesktops.areOn) {
        if enabled {
            if handOver == nil {
                handOver = HandOver(viewer: surfaceViewer.controller)
            }
            handOver?.start()
            stepBack?.setHandOver(handOver)
            surfaceViewerController?.syncAIDesktopsEnabled(true)
        } else {
            handOver?.stop()
            handOver = nil
            stepBack?.setHandOver(nil)
            surfaceViewerController?.syncAIDesktopsEnabled(false)
        }
    }

    func openSurfaceViewer(actors: [ActorSeen], sharedScreenID: String? = nil) {
        // Without desktops of their own, a jump to one AI goes to its chat.
        if sharedScreenID == nil, !AIDesktops.areOn, actors.count == 1, let actor = actors.first {
            Task { @MainActor [state] in
                if let its = await state.cachedHarnesses(for: actor).first { state.openActor(actor, in: its) }
            }
            return
        }
        // Before the menu goes: a wall that hangs from it stays then.
        MainActor.assumeIsolated {
            surfaceViewer.show(actors: actors, sharedScreenID: sharedScreenID)
        }
        if !popoverAnchor.isFloating {
            closePopover()
        }
    }

    private func handleChromeTrigger(_ rawOp: String) {
        let op = rawOp.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch op {
        case "undock", "undock_popover", "float_popover":
            undockPopover()
        case "dock", "dock_popover", "redock":
            dockPopover()
        case "toggle_dock":
            togglePopoverDock()
        case "show_everyone", "view_surfaces", "open_surface_viewer":
            openSurfaceViewer(actors: ActiveActors.strip(from: state.actors).visible)
        case "popover.focus", "coordinator.focus":
            openCommandBox()
        default:
            NSLog("xdive: nothing in the app does the trigger action %@", op)
        }
    }

    /// The screen in whose menu bar the icon is meant now.
    private var menuBarScreen: NSScreen? { shownOn.flatMap(Displays.screen) ?? statusItem?.button?.window?.screen }

    private func statusItemButtonScreenFrame() -> CGRect? {
        guard let b = statusItem?.button, let w = b.window else { return nil }
        let frame = w.convertToScreen(b.convert(b.bounds, to: nil))
        guard let own = w.screen, let other = menuBarScreen, other != own else { return frame }
        return CommandBox.button(frame, on: own.frame, also: other.frame, visible: other.visibleFrame)
    }

    /// Nobody is shown the icon any more, so it's meant where macOS says it is. An open popover stays where it hangs.
    private func isShown() { if firstMinute == nil, MainActor.assumeIsolated({ state.tours.running == nil }), !isPopoverShown { shownOn = nil } }

    private func dismissIfOutside(_ event: NSEvent) {
        guard let panel = popoverPanel, panel.isVisible, !popoverAnchor.isFloating,
              !MainActor.assumeIsolated({ ShareList.isOpen.value }) else { return }
        if event.window === panel {
            if !PopoverPlacement.bubbleFrameInPanel(panelSize: panel.frame.size).contains(event.locationInWindow) { closePopover() }
            return
        }
        if let w = event.window, panel.childWindows?.contains(w) == true
            || w is ScreenLookHoverPopoverPanel || w is GuideWindow
            || w.className.contains("ActorHoverGlancePanel") || w.className.contains("Menu") { return }
        closePopover()
    }

    private func installPopoverDismissMonitors(panel: PopoverPanel) {
        removePopoverDismissMonitors()
        if let globalMouse = NSEvent.addGlobalMonitorForEvents(matching: StatusIcon.down, handler: { [weak self] _ in
            guard let self else { return }
            if self.popoverAnchor.isFloating || MainActor.assumeIsolated({ ShareList.isOpen.value }) { return }
            let clickLoc = NSEvent.mouseLocation
            if let btn = self.statusItemButtonScreenFrame(), btn.contains(clickLoc) {
                return
            }
            if NSApp.windows.contains(where: { ($0 is ScreenLookHoverPopoverPanel || $0 is GuideWindow) && $0.isVisible && $0.frame.contains(clickLoc) }) {
                return
            }
            self.closePopover()
        }) {
            popoverMonitors.append(globalMouse)
        }
        if let localKey = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self, weak panel] event in
            guard let self, let panel, panel.isVisible, event.window === panel else { return event }
            if event.keyCode == 53 {
                if self.state.withMoments({ $0.stops(event) }) { return nil }
                if !MainActor.assumeIsolated({ self.popoverAnchor.stepBack() || self.state.aiList.stepBack() }) { self.closePopover() }
                return nil
            }
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if flags == .command, event.charactersIgnoringModifiers?.lowercased() == "w" {
                self.closePopover()
                return nil
            }
            return event
        }) {
            popoverMonitors.append(localKey)
        }
        popoverSpaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.popoverAnchor.isFloating else { return }
            self.closePopover()
        }
        popoverMoveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak panel] _ in
            MainActor.assumeIsolated {
                panel?.noteDidMove()
            }
        }
    }

    private func removePopoverDismissMonitors() {
        for monitor in popoverMonitors {
            NSEvent.removeMonitor(monitor)
        }
        popoverMonitors.removeAll()
        if let observer = popoverSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            popoverSpaceObserver = nil
        }
        if let observer = popoverMoveObserver {
            NotificationCenter.default.removeObserver(observer)
            popoverMoveObserver = nil
        }
    }

    func closePopover() {
        removePopoverDismissMonitors()
        popoverPanel?.orderOut(nil)
        popoverPanel = nil
        popoverHostController = nil
        popoverScreen = nil
        state.withMoments { $0.makerOpen = false }
        state.setPopoverOpen(false)
        isShown()
    }

    /// Re-anchors the open `PopoverPanel` whenever SwiftUI content grows or shrinks
    /// so `frame.maxY` stays pinned beneath the menu-bar icon (or floating top edge)
    /// and NEVER drops Frame-1 geometry callbacks before `isVisible` settles.
    func repositionPopover(bubbleSize: CGSize) {
        guard let panel = popoverPanel else { return }
        if panel.isUserResizing || panel.isUserDragging { return }
        let screen = (!popoverAnchor.isFloating ? menuBarScreen : nil)
            ?? popoverScreen ?? panel.screen ?? NSScreen.main
        let screenMaxHeight = screen.map { CommandBox.maxHeight(visibleFrame: $0.visibleFrame) } ?? PopoverView.maxHeight
        let maxCeiling = PopoverView.ceiling(for: state, screenMaxHeight: screenMaxHeight)
        let clamped = PopoverView.panelSize(bubbleSize, ceiling: maxCeiling)
        let minimum = PopoverView.panelMinimum(for: clamped)
        if panel.minSize != minimum { panel.minSize = minimum }
        let sizeChanged = abs(clamped.width - popoverLastBubbleSize.width) > 0.5
            || abs(clamped.height - popoverLastBubbleSize.height) > 0.5
        let topDrifted: Bool = {
            guard !popoverAnchor.isFloating,
                  let screen,
                  let buttonFrame = statusItemButtonScreenFrame() else {
                return false
            }
            let expectedTopY = min(buttonFrame.minY, screen.visibleFrame.maxY).rounded(.down)
            return abs(panel.frame.maxY - expectedTopY) > 0.5
        }()
        guard sizeChanged || topDrifted else {
            return
        }
        popoverLastBubbleSize = clamped
        if popoverAnchor.isFloating {
            guard let visible = screen?.visibleFrame else { return }
            let pinned = ScreenLookDockMath.topPinnedFrame(
                currentFrame: panel.frame,
                targetBubbleSize: clamped,
                buttonFrame: nil,
                visibleFrame: visible,
                isFloating: true,
                minSize: panel.minSize,
                maxWidth: PopoverView.maxWidth
            )
            MainActor.assumeIsolated { panel.follow.fit(pinned.frame) }
            return
        }
        keepPopoverOnScreen()
    }

    /// Clamps the popover to the active screen's `visibleFrame` via `ScreenLookDockMath.topPinnedFrame`
    /// so `frame.maxY` stays glued below the menu-bar icon with exact clamped `arrowOffsetX`.
    func keepPopoverOnScreen() {
        guard let panel = popoverPanel,
              let screen = menuBarScreen ?? popoverScreen ?? panel.screen,
              let buttonFrame = statusItemButtonScreenFrame() else { return }
        let pinned = ScreenLookDockMath.topPinnedFrame(
            currentFrame: panel.frame,
            targetBubbleSize: popoverLastBubbleSize,
            buttonFrame: buttonFrame,
            visibleFrame: screen.visibleFrame,
            isFloating: false,
            minSize: panel.minSize,
            maxWidth: PopoverView.maxWidth
        )
        if let rawArrow = pinned.arrowOffsetX {
            let clampedArrow = PopoverBubbleShape.clampedArrowOffsetX(rawArrow, in: pinned.frame.width)
            if abs((popoverAnchor.arrowOffsetX ?? -1) - clampedArrow) > 0.25 {
                popoverAnchor.arrowOffsetX = clampedArrow
            }
        }
        MainActor.assumeIsolated { panel.follow.fit(pinned.frame, atOnce: resizeStartMouse != nil) }
        if CommandBox.fits(pinned.frame, in: screen.visibleFrame, tolerance: 16) { return }
        closePopover()
        showCommandPanel(on: screen)
    }

    /// macOS acts on this shortcut itself: an input-source shortcut
    /// (symbolic hotkeys 60 and 61) with more than one keyboard input source.
    func systemHolds(_ s: Shortcut) -> Bool {
        SystemShortcuts.holds(s, symbolicHotKeys: AppState.symbolicHotKeys, keyboardSources: AppState.keyboardSources)
    }

    var commandBoxPresentation: CommandBox.Presentation {
        guard let w = statusItem?.button?.window else { return .floating }
        let screen = menuBarScreen
        let notch = screen.flatMap { CommandBox.notch(leftArea: $0.auxiliaryTopLeftArea, rightArea: $0.auxiliaryTopRightArea) }
        return CommandBox.presentation(button: statusItemButtonScreenFrame(), visible: w.occlusionState.contains(.visible),
                                       screen: screen?.frame, notch: notch)
    }

    /// Keeps the floating window inside its screen's visible frame as its
    /// content grows (an NSWindow grows up from its bottom edge); removed
    /// when the window closes.
    private var panelWatch: [NSObjectProtocol] = []

    /// The floating command box, on `screen` or else the screen the pointer
    /// is on, sized for it and placed inside its visible frame. xdive is
    /// made the active app first, so typing and Esc go to the box even when
    /// it opens from a menu-bar click (or the popover fallback) while
    /// another app is in front.
    func showCommandPanel(on screen: NSScreen? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        closePopover()
        if let p = commandPanel, p.isVisible, screen == nil || p.screen == screen {
            p.makeKeyAndOrderFront(nil)
            return
        }
        commandPanel?.close()
        let screens = NSScreen.screens
        let pointer = CommandBox.visibleFrame(at: NSEvent.mouseLocation, screens: screens.map { ($0.frame, $0.visibleFrame) })
        guard let screen = screen ?? screens.first(where: { $0.visibleFrame == pointer }) ?? NSScreen.main else { return }
        // What is in the popover is in here, so whoever points at one of those things finds it here too.
        let command = commandView(on: screen, showArrow: false).background(P.surface).modifier(ScreenMark("screen:xdive/menu-bar-popover"))
        let host = AppWindows.host("screen:xdive/floating-command-panel") { command }
        host.sizingOptions = [.preferredContentSize]
        host.view.setFrameSize(host.preferredContentSize)  // placed from its real size, as the popover
        let p = CommandBoxPanel(contentViewController: host)
        p.styleMask = [.titled, .closable, .fullSizeContentView]
        p.title = "xdive"
        p.titleVisibility = .hidden
        p.titlebarAppearsTransparent = true
        p.isMovableByWindowBackground = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        p.appearance = state.appearanceMode.nsAppearance
        p.setAccessibilityLabel("xdive command box")
        p.setFrameOrigin(CommandBox.floatingOrigin(size: p.frame.size, visibleFrame: screen.visibleFrame))
        stopPanelWatch()
        let center = NotificationCenter.default
        panelWatch = [
            center.addObserver(forName: NSWindow.didResizeNotification, object: p, queue: .main) { [weak p] _ in
                MainActor.assumeIsolated {
                    guard let p else { return }
                    let inside = CommandBox.clamped(p.frame, to: (p.screen ?? screen).visibleFrame)
                    if inside != p.frame { p.setFrame(inside, display: true) }
                }
            },
            center.addObserver(forName: NSWindow.willCloseNotification, object: p, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    // Only this window's close: a replaced window's close must not drop the new one's watch.
                    guard let self, (note.object as? NSWindow) === self.commandPanel else { return }
                    self.stopPanelWatch()
                    self.state.endDictatingWithThePanel()
                }
            },
        ]
        commandPanel = p
        p.makeKeyAndOrderFront(nil)
    }

    func stopPanelWatch() {
        panelWatch.forEach(NotificationCenter.default.removeObserver)
        panelWatch = []
    }

    /// Talk (hold), open the command box, the optional extra stop
    /// shortcut, and `⌘⇧D` for the interactive Screen Layer. Esc twice is separate (the input tap) and always on.
    func registerShortcuts() {
        hotkey = nil
        stopHotkey = nil
        openHotkey = nil
        screenLayerHotkey = nil
        wheelHotkey = nil
        stepBackHotkey = nil
        triggerHotkeys = []
        var taken: [String] = []
        let talk = state.companion.talk
        refreshIndicator()  // the tooltip names the chosen talk shortcut
        // Before the talk key, which may be the beginning of it.
        if ![state.companion.talk, state.companion.stop, state.companion.open].contains(StepBack.keys) {
            stepBackHotkey = ModifierChordHotkey(
                modifiers: StepBack.keys.modifiers, interrupts: .infinity,
                down: { [weak self] in
                    self?.state.talkKeyWasForMore()
                    MainActor.assumeIsolated { self?.stepBack?.keysDown() }
                },
                up: { [weak self] in MainActor.assumeIsolated { self?.stepBack?.keysUp() } },
                cancel: { [weak self] in MainActor.assumeIsolated { self?.stepBack?.keysWereNotForThis() } }
            )
        }
        let h = Hotkey(id: 1, shortcut: talk,
                       down: { [weak self] in self?.state.talk(.keyDown) },
                       up: { [weak self] in self?.state.talk(.keyUp) },
                       cancel: { [weak self] in self?.state.cancelListening() })
        if h.registered { hotkey = h } else { taken.append(talk.display) }
        if let stop = state.companion.stop {
            let s = Hotkey(id: 2, shortcut: stop,
                           down: { [weak self] in self?.state.stop() }, up: {})
            if s.registered { stopHotkey = s } else { taken.append(stop.display) }
        }
        // The open shortcut: refused when it is the talk or stop shortcut, or
        // one macOS holds itself; said so in Settings.
        let c = state.companion
        var openProblem = CommandBox.openShortcutProblem(open: c.open, talk: c.talk, stop: c.stop,
                                                         systemHeld: c.open.map(systemHolds) ?? false)
        if let open = c.open, openProblem == nil {
            let o = Hotkey(id: 3, shortcut: open,
                           down: { [weak self] in self?.openCommandBox() }, up: {})
            if o.registered {
                openHotkey = o
            } else {
                openProblem = CommandBox.openShortcutProblem(open: open, talk: c.talk, stop: c.stop,
                                                             systemHeld: false, registered: false)
            }
        }
        if let drawShortcut = Shortcut("cmd+shift+d"),
           drawShortcut != c.talk, drawShortcut != c.stop, drawShortcut != c.open {
            let d = Hotkey(id: 4, shortcut: drawShortcut,
                           down: { [weak self] in self?.toggleScreenLayerInteractive() }, up: {})
            if d.registered { screenLayerHotkey = d }
        }
        if let wheel = c.wheel {
            let w = Hotkey(id: 5, shortcut: wheel, down: { [weak self] in self?.state.withMoments { $0.openWheel() } },
                           up: { [weak self] in self?.state.withMoments { $0.wheel.letGo() } },
                           cancel: { [weak self] in self?.state.withMoments { $0.wheel.close() } })
            if w.registered { wheelHotkey = w } else { taken.append(wheel.display) }
        }
        let own = [c.talk, c.stop, c.open, c.wheel, Shortcut("cmd+shift+d")].compactMap { $0 }
        let bound = MainActor.assumeIsolated { state.profileTriggers.hotkeys(taken: own) }
        triggerHotkeys = bound.enumerated().compactMap { n, trigger in
            let key = Hotkey(id: 100 + UInt32(n), shortcut: trigger.shortcut,
                             down: { [weak self] in self?.state.fireHotkeyTrigger(trigger.key) }, up: {})
            return key.registered ? key : nil
        }
        state.openShortcutNote = openProblem
        let held = systemHolds(talk)
        state.shortcutNote = !taken.isEmpty
            ? "\(taken.joined(separator: " and ")) is already used by another app. Pick another shortcut."
            : (held ? SystemShortcuts.note(talk) : nil)
    }

    @MainActor static func prepareForTermination(_ state: AppState, close: () -> Void) {
        state.surfaceShare.stopComputerSound()
        close()
    }

    func applicationWillTerminate(_ n: Notification) {
        MainActor.assumeIsolated {
            Self.prepareForTermination(state) { state.moments.appCloses() }
            state.stopCoordinatorDecisionPolling()
            surfaceViewerController?.close()
            state.actorSurfaceHub.shutdown()
        }
        state.session?.close()
        state.brain.stop()  // only stops a brain this app started
        SecureFieldMask.restoreManualAccessibility()  // Electron apps and browsers go back as they were
    }

    /// The cursors use the menu bar tint at rest and show their colors while the microphone is open.
    /// Activity details are in the tooltip and accessibility label.
    func refreshIndicator() {
        guard let item = statusItem, let b = item.button else { return }
        b.appearance = nil
        b.window?.appearance = nil
        let activity = state.menuBarActivity
        let pendingCount = state.pendingDecisions.count
        item.length = NSStatusItem.squareLength
        b.title = ""
        b.imagePosition = .imageOnly
        b.image = StatusIcon.image(isHeard: activity.microphoneOpen)
        listenItem.title = state.listeningOff ? "Resume listening" : "Pause listening"
        let label = activity.displayLabel
        let word = label == .idle ? "" : ", \(label.word)"
        let speakerSuffix: String = {
            guard state.activeSpeakerVerified, let name = state.activeSpeakerName, !name.isEmpty else { return "" }
            return " · Verified voice: \(name)"
        }()
        if let notice = state.voiceGateNotice {
            b.toolTip = notice
            b.setAccessibilityLabel("xdive. \(notice)")
        } else if pendingCount > 0 {
            let peerName = state.pendingDecisions.first?.peerName(matching: state.actors) ?? "Room"
            let summary = StatusIcon.pendingTooltip(peerName: peerName, pendingCount: pendingCount)
            b.toolTip = summary
            b.setAccessibilityLabel("xdive\(word). \(summary)")
        } else if state.status == .connected {
            let liveStatus: String = {
                if state.listeningOff { return "Listening paused" }
                if state.listening || state.live || state.isHeardInRoom { return "Live voice active" }
                return "Ready"
            }()
            b.toolTip = "xdive · \(liveStatus)\(speakerSuffix)"
            b.setAccessibilityLabel("xdive\(word). \(liveStatus)\(speakerSuffix)")
        } else if let actorSummary = StatusIcon.whoIsConnected(state.actors) {
            b.toolTip = "xdive · \(actorSummary)\(speakerSuffix)"
            b.setAccessibilityLabel("xdive\(word). \(actorSummary)\(speakerSuffix)")
        } else {
            b.toolTip = "xdive · Click to open"
            b.setAccessibilityLabel("xdive\(word). Click to open")
        }
        if isPopoverShown { b.toolTip = nil }  // it says all that itself, and nothing should lie on it
    }

    @objc func togglePopover() { iconPressed(NSApp.currentEvent) }

    private func iconPressed(_ click: NSEvent?) {
        guard statusItem?.button != nil else { return }
        if let click, click.type == .rightMouseUp || click.modifierFlags.contains(.control) {
            closePopover()
            if let icon = statusItemButtonScreenFrame(), let screen = menuBarScreen {
                statusMenu().popUp(positioning: nil, at: StatusIcon.menuPlace(under: icon, visible: screen.visibleFrame), in: nil)
            }
            return
        }
        if isPopoverShown {
            closePopover()
        } else if let p = commandPanel, p.isVisible {
            p.close()
        } else {
            // It opens where it was clicked. macOS says so only a moment later.
            if shownOn == nil, click?.type == .leftMouseDown { shownOn = Displays.containing(Displays.pointer)?.id }
            showCommandBox()
        }
    }

    /// Right-click (or Control-click) on the menu-bar icon.
    func statusMenu() -> NSMenu {
        let m = NSMenu()
        m.autoenablesItems = false
        if state.liveWatchURL != nil {
            let watch = NSMenuItem(title: "Watch live", action: #selector(openWatchLive), keyEquivalent: "")
            watch.target = self
            m.addItem(watch)
            m.addItem(.separator())
        }
        if let u = updates {
            let check = NSMenuItem(title: u.menuTitle, action: #selector(UpdateController.menuAction), keyEquivalent: "")
            check.target = u
            check.isEnabled = u.menuEnabled
            m.addItem(check)
            m.addItem(.separator())
        }
        if state.withMoments({ $0.isOn }) {
            let stop = NSMenuItem(title: "Stop what’s playing", action: #selector(Moments.stop), keyEquivalent: "")
            stop.target = state.withMoments { $0 }
            m.addItem(stop)
            m.addItem(.separator())
        }
        m.addItem(talkModeMenu())
        if !state.voices.isEmpty { m.addItem(agentVoicesMenu()) }
        m.addItem(.separator())
        let screenLayerItem = NSMenuItem(
            title: state.overlay.screenLayer.isInteractive ? "Stop Drawing" : "Draw on the Screen",
            action: #selector(toggleScreenLayerInteractive),
            keyEquivalent: "D"
        )
        screenLayerItem.keyEquivalentModifierMask = [.command, .shift]
        screenLayerItem.target = self
        m.addItem(screenLayerItem)
        MainActor.assumeIsolated { if !state.tours.all.isEmpty { m.addItem(toursMenu()) } }
        let settings = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settings.target = self
        m.addItem(settings)
        m.addItem(withTitle: "Quit xdive", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        return m
    }

    @objc func openSettings() { showSettings() }

    @objc func toggleScreenLayerInteractive() {
        closePopover()
        commandPanel?.close()
        state.drawingOn = true
        if state.overlay.screenLayer.panelCount == 0 {
            state.overlay.show()
        }
        state.overlay.screenLayer.toggleInteractive()
        if state.overlay.screenLayer.isInteractive { state.tookThePenOut() }
    }

    @MainActor @objc func startTourOfMenu(_ item: NSMenuItem) { (item.representedObject as? Tour).map(startTour) }

    /// The boxes that are open go, and the tour opens what it needs.
    @MainActor func startTour(_ tour: Tour) {
        closePopover()
        commandPanel?.close()
        shownOn = Displays.containing(Displays.pointer)?.id
        Task { await state.tours.start(tour) { [weak self] in self?.isShown() } }
    }

    @MainActor private func toursMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Tours", action: nil, keyEquivalent: ""), menu = NSMenu()
        for tour in state.tours.all {
            let one = NSMenuItem(title: tour.title, action: #selector(startTourOfMenu(_:)), keyEquivalent: "")
            (one.target, one.representedObject) = (self, tour)
            menu.addItem(one)
        }
        item.submenu = menu
        return item
    }

    /// Brings Settings forward, at this page if one is named. The first time its window is made, in the middle of the screen.
    func showSettings(pane: SettingsView.Pane? = nil, harnessKindFilter: String? = nil) {
        closePopover()
        if let pane {
            MainActor.assumeIsolated { settingsNavigation.navigate(to: pane, harnessKindFilter: harnessKindFilter) }
        }
        let w = settingsWindow ?? AppWindows.settings(state: state, navigation: settingsNavigation)
        if settingsWindow == nil {
            w.isReleasedWhenClosed = false
            w.center()
            settingsWindow = w
        }
        // What a tour opens comes to the screen the tour is on.
        if let screen = shownOn.flatMap(Displays.screen), !screen.frame.contains(NSPoint(x: w.frame.midX, y: w.frame.midY)) {
            w.setFrameOrigin(NSPoint(x: (screen.visibleFrame.midX - w.frame.width / 2).rounded(), y: (screen.visibleFrame.midY - w.frame.height / 2).rounded()))
        }
        if let screen = w.screen ?? NSScreen.main {
            let fitted = AppWindows.fittedSettingsFrame(w.frame, visible: screen.visibleFrame)
            if fitted != w.frame { w.setFrame(fitted, display: false) }
        }
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Active brain control socket path, reading the live bound port first,
    /// then the configured `brainURL` port, falling back to 8765 only when unset.
    static func controlSocketPath(listeningPort: Int?, brainURL: String,
                                  home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let port = listeningPort ?? BrainLaunch.sessionURL(brainURL)?.port ?? 8765
        return home.appendingPathComponent(".xdive/control-\(port).sock").path
    }

    /// "Watch live": the live-watch page of the newest running job, in the default browser (this Mac only).
    @objc func openWatchLive() {
        guard let text = state.liveWatchURL, let url = URL(string: text) else { return }
        NSWorkspace.shared.open(url)
    }

    /// "Talk": one item per talk-mode row, the one in use checked.
    func talkModeMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Talk", action: nil, keyEquivalent: "")
        let menu = NSMenu()
        menu.autoenablesItems = false
        for mode in state.talkModes {
            let choice = NSMenuItem(title: mode.name, action: #selector(pickTalkMode(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = mode.id
            choice.state = mode.id == state.talkMode.id ? .on : .off
            menu.addItem(choice)
        }
        item.submenu = menu
        return item
    }

    /// xdive keeps its own voice. Each AI here has its own choice on the service, even without a session.
    func agentVoicesMenu() -> NSMenuItem {
        let item = NSMenuItem(title: "Voices", action: nil, keyEquivalent: "")
        let agents = NSMenu()
        agents.autoenablesItems = false
        func add(_ name: String, voice: String?, actor: ActorSeen? = nil) {
            let current = currentVoice(voice)
            let title = current.map { "\(name): \($0.label)" } ?? name
            agents.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = voiceChoices(for: actor.map { $0.canonicalKey ?? $0.id }, current: current, actor: actor)
        }
        add(AppState.ownAgentName, voice: state.ownVoice)
        for actor in ActiveActors.awake(state.liveAgents) {
            guard !actor.id.hasPrefix("human:"), actor.provider != "human", actor.harnessKind != "human" else { continue }
            add(AIInList.name(for: actor), voice: actor.voice, actor: actor)
        }
        item.submenu = agents
        return item
    }

    private func currentVoice(_ voice: String?) -> VoiceChoice? {
        state.voices.filter { AppState.voice(voice, matches: $0.id) }.max { $0.id.count < $1.id.count }
    }

    func voiceChoices(for key: String?, current: VoiceChoice?, actor: ActorSeen? = nil) -> NSMenu {
        let choices = NSMenu()
        choices.autoenablesItems = false
        if let actor {
            let rename = choices.addItem(withTitle: "Name…", action: #selector(renameSeat(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = actor
            choices.addItem(.separator())
        }
        for voice in state.voices {
            let choice = choices.addItem(withTitle: voice.label, action: #selector(pickAgentVoice(_:)), keyEquivalent: "")
            choice.target = self
            choice.representedObject = (key, voice)
            choice.state = voice == current ? .on : .off
        }
        return choices
    }

    @objc func pickAgentVoice(_ sender: NSMenuItem) {
        guard let (key, voice) = sender.representedObject as? (String?, VoiceChoice) else { return }
        guard let key else { return state.setVoice(voice.id, of: AppState.ownAgentName) }
        Task { @MainActor in await state.setVoice(voice.id, from: voice.engine, ofAI: key) }
    }

    @objc func renameSeat(_ sender: NSMenuItem) {
        if let actor = sender.representedObject as? ActorSeen { state.promptRenameActor(actor) }
    }

    @objc func pickTalkMode(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        state.companion.talkMode = id
    }

    /// The app menu's update item follows the update phase (title, progress, enabled).
    func refreshUpdateItem() {
        guard let u = updates else { return }
        updateItem.title = u.menuTitle
        updateItem.isEnabled = u.menuEnabled
    }
}

enum AppWindows {
    /// One screen, opened by its address. The caller makes the window around it.
    static func host<Screen: View>(
        _ address: String,
        @ViewBuilder _ screen: @escaping @MainActor () -> Screen
    ) -> NSHostingController<AnyView> {
        MainActor.assumeIsolated {
            let screens = ScreenOpener()
            screens.finished(address, screen)
            return NSHostingController(rootView: screens.marked(address))
        }
    }

    /// The window around Settings, the only window with a title bar that xdive has.
    static func settings(state: AppState, navigation: SettingsNavigationState? = nil) -> NSWindow {
        // The style and the toolbar's style are set before the screen goes in. Changed afterwards, the split view moves up by 10 points, and
        // the glass sidebar no longer stands evenly in the corner of the window (macOS 26).
        let size = NSSize(width: SettingsMetrics.windowWidth, height: SettingsMetrics.windowHeight)
        let w = NSWindow(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        w.title = ""
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.titlebarSeparatorStyle = .none
        w.toolbarStyle = .unified
        w.isMovableByWindowBackground = true
        w.minSize = NSSize(width: SettingsMetrics.windowMinWidth, height: 520)
        w.appearance = state.appearanceMode.nsAppearance
        w.contentViewController = AppWindows.host("screen:xdive/settings") { SettingsView(state: state, navigation: navigation) }
        w.setContentSize(size)
        return w
    }

    /// Keeps Settings at least `SettingsMetrics.windowMinWidth` wide and fully inside `visible`
    /// when a saved window or a narrow laptop screen would push it past an edge.
    static func fittedSettingsFrame(_ frame: NSRect, visible: NSRect) -> NSRect {
        let width = min(visible.width, max(frame.width, SettingsMetrics.windowMinWidth))
        let height = min(visible.height, max(frame.height, 520))
        let x = min(max(frame.minX, visible.minX), max(visible.minX, visible.maxX - width))
        let y = min(max(frame.minY, visible.minY), max(visible.minY, visible.maxY - height))
        return NSRect(x: x.rounded(), y: y.rounded(), width: width.rounded(), height: height.rounded())
    }
}

/// xDive's sign in the menu bar.
enum StatusIcon {
    static let down: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]

    /// A physical press belongs to one handler. Returning nil consumes it before AppKit's
    /// button action. Keyboard and accessibility activation still use the button action.
    static func route(_ event: NSEvent, in window: NSWindow?, icon: NSWindow?, toggle: (NSEvent) -> Void, outside: () -> Void) -> NSEvent? {
        guard down.contains(NSEvent.EventTypeMask(rawValue: 1 << event.type.rawValue)) else { return event }
        guard let icon, let pressed = window, type(of: pressed) == type(of: icon) else {
            outside()
            return event
        }
        guard event.type == .leftMouseDown, !event.modifierFlags.contains(.command) else { return event }
        toggle(event)
        return nil
    }

    /// Where the menu of the icon begins, in the screen's own points. The bar beside a camera is higher than the icon in it, and a menu that
    /// begins inside the bar loses its first line.
    static func menuPlace(under icon: CGRect, visible: CGRect) -> CGPoint { CGPoint(x: icon.minX, y: min(icon.minY - 4, visible.maxY)) }

    /// Nil while nobody is awake.
    static func whoIsConnected(_ actors: [ActorSeen]) -> String? {
        let count = ActiveActors.awake(actors).count
        return count == 0 ? nil : count == 1 ? "1 connected" : "\(count) connected"
    }

    static func pendingTooltip(peerName: String, pendingCount: Int) -> String {
        let noun = pendingCount == 1 ? "decision" : "decisions"
        return "\(peerName): \(pendingCount) \(noun) ready to review."
    }

    /// The three cursors: in one color that follows the menu bar, and in their own colors for as long as somebody hears the person.
    /// It never has a dot.
    static func image(isHeard: Bool = false) -> NSImage {
        XdiveBrandMark.image(size: 20, template: !isHeard)
    }
}

/// Global + local `.flagsChanged` (and `.keyDown` interrupt) monitor for
/// modifier-only chords like `⌃⌥` (`Control + Option` hold-to-talk).
/// Carbon `RegisterEventHotKey` requires a non-modifier keyCode, so modifier-only
/// shortcuts are tracked cleanly through `NSEvent` monitors + `ModifierChordDetector`.
final class ModifierChordHotkey {
    private var detector: ModifierChordDetector
    private var monitors: [Any] = []
    private let down: () -> Void
    private let up: () -> Void
    private let cancel: () -> Void
    private(set) var registered = false

    /// `interrupts`: for how many seconds another key says that these were part of its own shortcut.
    init(modifiers: Set<Shortcut.Modifier>,
         interrupts: TimeInterval = 0.12,
         down: @escaping () -> Void,
         up: @escaping () -> Void,
         cancel: @escaping () -> Void = {}) {
        self.detector = ModifierChordDetector(chord: modifiers, keyInterruptWindow: interrupts)
        self.down = down
        self.up = up
        self.cancel = cancel

        if let m = NSEvent.addGlobalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event.modifierFlags)
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .flagsChanged, handler: { [weak self] event in
            self?.handleFlagsChanged(event.modifierFlags)
            return event
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addGlobalMonitorForEvents(matching: .keyDown, handler: { [weak self] _ in
            self?.handleKeyDown()
        }) {
            monitors.append(m)
        }
        if let m = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: { [weak self] event in
            self?.handleKeyDown()
            return event
        }) {
            monitors.append(m)
        }
        registered = !monitors.isEmpty
    }

    private func handleFlagsChanged(_ flags: NSEvent.ModifierFlags) {
        if ShortcutRecorder.isRecording {
            if detector.isHeld {
                detector.reset()
                cancel()
            } else {
                detector.reset()
            }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        switch detector.flagsChanged(rawFlags: UInt64(flags.rawValue), at: now) {
        case .none: break
        case .down: down()
        case .up: up()
        case .cancel: cancel()
        }
    }

    private func handleKeyDown() {
        guard !ShortcutRecorder.isRecording else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if detector.nonModifierKeyDown(at: now) == .cancel {
            cancel()
        }
    }

    deinit {
        for m in monitors { NSEvent.removeMonitor(m) }
        monitors.removeAll()
    }
}

/// Global hotkey with press and release (push to talk): Carbon for key+modifier
/// shortcuts, or `ModifierChordHotkey` for modifier-only chords like `⌃⌥`.
final class Hotkey {
    var ref: EventHotKeyRef?
    var handler: EventHandlerRef?
    var chordHotkey: ModifierChordHotkey?
    let id: UInt32
    let down: () -> Void
    let up: () -> Void
    /// False when another app already registered the same shortcut.
    private(set) var registered = false

    convenience init(id: UInt32, shortcut: Shortcut,
                     down: @escaping () -> Void,
                     up: @escaping () -> Void,
                     cancel: @escaping () -> Void = {}) {
        if shortcut.isModifierOnly {
            self.init(id: id, modifierOnly: shortcut.modifiers, down: down, up: up, cancel: cancel)
        } else {
            self.init(id: id, keyCode: UInt32(shortcut.keyCode), modifiers: shortcut.carbonModifiers, down: down, up: up)
        }
    }

    private init(id: UInt32, modifierOnly modifiers: Set<Shortcut.Modifier>,
                 down: @escaping () -> Void, up: @escaping () -> Void, cancel: @escaping () -> Void) {
        self.id = id
        self.down = down
        self.up = up
        let chord = ModifierChordHotkey(modifiers: modifiers, down: down, up: up, cancel: cancel)
        self.chordHotkey = chord
        self.registered = chord.registered
    }

    init(id: UInt32, keyCode: UInt32, modifiers: UInt32, down: @escaping () -> Void, up: @escaping () -> Void) {
        self.id = id
        self.down = down
        self.up = up
        var types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
            guard let data, let event else { return OSStatus(eventNotHandledErr) }
            let hk = Unmanaged<Hotkey>.fromOpaque(data).takeUnretainedValue()
            var hid = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hid)
            // Each shortcut has its own handler: pass the others' events on.
            guard hid.id == hk.id else { return OSStatus(eventNotHandledErr) }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) { hk.down() } else { hk.up() }
            return noErr
        }, 2, &types, me, &handler)
        let status = RegisterEventHotKey(keyCode, modifiers, EventHotKeyID(signature: OSType(0x4646_4C4C), id: id),
                                         GetApplicationEventTarget(), 0, &ref)
        registered = status == noErr
    }

    deinit {
        chordHotkey = nil
        if let ref { UnregisterEventHotKey(ref) }
        if let handler { RemoveEventHandler(handler) }
    }
}

// MARK: - Entry

let argv = CommandLine.arguments
let app = NSApplication.shared
if let i = argv.firstIndex(of: "--shot"), i + 1 < argv.count {
    MainActor.assumeIsolated { Shots.run(name: argv[i + 1], argv: argv) }
} else if let i = argv.firstIndex(of: "--self-test"), i + 1 < argv.count {
    SelfTest.run(outDir: argv[i + 1])
} else {
    let delegate = AppDelegate(state: .shared)
    app.delegate = delegate
    // Show both the 3D Dock icon and the menu-bar icon simultaneously.
    app.setActivationPolicy(.regular)
    withExtendedLifetime(delegate) { app.run() }
}
