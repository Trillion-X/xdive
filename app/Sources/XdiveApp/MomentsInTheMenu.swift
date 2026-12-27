import AppKit
import Combine
import MomentMaker
import MomentStage
import ScreenLookMacChrome
import SwiftUI
import TrillionScreens
import XdiveClient
import XdiveCore

// The maker under the menu's header, the wheel round the pointer, and what they need from the app.

extension Moments {
    /// The ones of the app. Making them starts nothing: the first answer of the service does.
    static func of(_ state: AppState) -> Moments {
        let engine = SoundFeedbackEngine.shared
        var app = App(
            ask: { [weak state] question, seconds in
                guard let state else { throw CancellationError() }
                return try await state.controlSocketSend(state.controlSocketPath, question, seconds)
            },
            stage: { host in player.map { MomentStage(files: $0, own: ownFiles, host: host) } },
            tables: player.map { MomentTables(files: $0, own: ownFiles) },
            sounds: engine.player.held,
            busy: BusyMac(rows: BusyMac.shippedRows()),
            remember: state.defaults)
        app.level = {
            let isQuiet = !engine.enabled || engine.packID == SoundFeedbackEngine.silentPackID || engine.player.panicMuted
                || engine.snoozedUntil.map { $0 > Date() } == true || (engine.headphonesOnly && !engine.player.routeIsHeadphones)
            return isQuiet ? 0 : engine.volume
        }
        app.quiet = { [weak state] in
            guard let state else { return true }
            return state.quietSessions || state.chimesAndSchedules.isQuiet()
        }
        app.talking = { [weak state] in
            guard let state else { return false }
            return state.talkKeyHeld || state.listening || (state.live && !state.listeningOff && !state.isMicMuted)
        }
        app.speak = { [weak state] words in
            guard let state, !state.voiceMuted, state.voiceVolume > 0.001 else { return }
            Task { _ = try? await state.controlSocketSend(state.controlSocketPath, ["op": "say", "text": words, "speaker_name": "xdive"], 30) }
        }
        app.hushWords = { [weak state] in state?.stopSpeakingNow() }
        app.cursorPlays = { [weak state] in state?.overlay.cursors.play($0, on: $1) }
        app.drawsYours = { [weak state] in state?.overlay.cursors.yours = $0 ? Self.you : nil }
        app.dressCursors = { [weak state] choices in
            guard let settings = state?.overlay.cursors.settings else { return }
            if choices.isEmpty { settings.lift("moments") } else { settings.lay(choices, by: "moments") }
        }
        app.facts = { [weak state] in
            let now = Date()
            let others = state?.visibleRoomActors ?? []
            let name = FirstMinuteInApp.name(saved: state?.activeProfileName ?? "")
            return [
                "my_name": name.split(separator: " ").first.map(String.init) ?? "",
                "hour": Calendar.current.component(.hour, from: now), "day": now.formatted(.dateTime.weekday(.wide)),
                "date": now.formatted(.dateTime.day().month(.wide)), "here": others.count,
                "working": others.filter { $0.working_on?.isEmpty == false }.count, "waiting": state?.pendingDecisions.count ?? 0,
                "unread": NoticeFeed.shared.center.unreadCount,
            ]
        }
        let faces = MomentFaces()
        app.faces = { [weak state] names in
            // The service calls them the same (`name_for_friends`).
            let here = (state?.visibleRoomActors ?? []).map { (ActiveActors.nameForFriends($0), $0.id) }
            var ids = Dictionary(here.prefix(12) + here.filter { names.contains($0.0) }, uniquingKeysWith: { first, _ in first })
            for name in names where ids[name] == nil { ids[name] = name }
            ids[Self.you] = state?.activeProfileName.isEmpty == false ? state?.activeProfileName : "You"
            return faces.pieces(ids)
        }
        app.still = { await ScreenStill.of($0) }
        app.redraw = { [weak state] in state?.objectWillChange.send() }
        app.note = { [weak state] in state?.showOpenInToast($0) }
        app.list = { NoticeFeed.shared.momentSaid($0, $1, about: $2) }
        app.failed = { [weak state] words in
            NoticeFeed.shared.clipFailed(words)
            state?.showOpenInToast(words)
        }
        app.openMenu = { [weak state] in state?.onOpenMenu?() }
        app.invite = { [weak state] in
            guard let share = state?.surfaceShare else { return }
            // Its own words say why, when there is no link.
            let isCopied = await share.ensureShareLink() && share.copyLink(share.shareLink)
            state?.showOpenInToast(isCopied ? "Link copied. Send it to a friend." : share.statusNote ?? "There is no link right now")
        }
        app.addAI = { [weak state] in
            guard let state else { return }
            state.moments.companyNeeded = nil
            state.moments.makerOpen = false
            state.addPeerLauncherOpen = true
        }
        app.hasCompany = { [weak state] in
            guard let state else { return false }
            if !state.visibleRoomActors.isEmpty { return true }
            return state.surfaceShare.engines.contains { !$0.friends.isEmpty }
        }
        app.begin = { [weak state] moments in
            guard let state else { return }
            moments.app.busy.start()
            let share = state.surfaceShare
            moments.app.busy.set("own-room", share.isLive)
            moments.friends.meet(share.engines)
            moments.follows = [
                Publishers.MergeMany([state.$talkKeyHeld.eraseToAnyPublisher(), state.$listening.eraseToAnyPublisher(),
                                      state.$live.eraseToAnyPublisher(), state.$quietSessions.eraseToAnyPublisher(),
                                      state.$listeningOff.eraseToAnyPublisher(), state.$isMicMuted.eraseToAnyPublisher()])
                    .receive(on: DispatchQueue.main).sink { [weak moments] _ in moments?.levelSounds() },
                // Both tell before they change, so the look comes one turn later.
                engine.objectWillChange.receive(on: DispatchQueue.main).sink { [weak moments] _ in moments?.levelSounds() },
                share.objectWillChange.receive(on: DispatchQueue.main).sink { [weak moments, weak share] _ in
                    if let share { moments?.app.busy.set("own-room", share.isLive) }
                },
                reads(NoticeFeed.shared.center).receive(on: DispatchQueue.main).sink { [weak moments] in moments?.happened("notice.read") },
                state.$lastHeardUtterance.dropFirst().compactMap { $0 }.receive(on: DispatchQueue.main)
                    .sink { [weak moments] in moments?.heard($0) },
            ]
        }
        return Moments(app: app)
    }

    /// Tells each time they read a notice: fewer unread in as many rows. One that only went away was not read.
    static func reads(_ center: NoticeCenter) -> AnyPublisher<Void, Never> {
        center.$unreadCount.scan((unread: 0, rows: 0, read: false)) { before, unread in
            let rows = center.rows.count
            return (unread, rows, unread < before.unread && rows == before.rows)
        }
        .filter(\.read).map { _ in }.eraseToAnyPublisher()
    }

    /// The folder of the player, in the app or in the checkout.
    static let player = XdiveDataRegistry.find("tools/play-moments/show/moments.html")?.deletingLastPathComponent().deletingLastPathComponent()
    /// Where the service keeps the person's own pictures and sounds.
    static let ownFiles = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".xdive")
    /// Every row the player ships with.
    static let rows: [String: Any] = player.map { MomentTables.shipped(in: $0) } ?? [:]

    // MARK: - The maker

    var maker: MomentMakerModel {
        if let madeMaker { return madeMaker }
        // A new connection need not load any pictures or sounds until their menu opens.
        for kind in ["picture", "sound", "video"] {
            Task { [weak self] in _ = try? await self?.ask(["op": "moments_find", "choices": kind], 4) }
        }
        if needsFavorites { changed() }
        let made = MomentMakerModel(host: host, remember: app.remember)
        madeMaker = made
        showRunning()
        return made
    }

    /// What runs, for the chip beside the field.
    func showRunning() { madeMaker?.running = running.map { MomentItem(moment: $0.row) } }

    /// The button in the header: the maker, or the menu again.
    func turnMaker() {
        makerOpen.toggle()
        guard makerOpen, !loved.isEmpty, let wheel = CompanionSettings.load(from: app.remember).wheel,
              !app.remember.bool(forKey: "moments.wheel-was-said") else { return }
        app.remember.set(true, forKey: "moments.wheel-was-said")
        app.note("Hold \(wheel.display) anywhere for your favorites")
    }

    /// Closes the innermost thing in the maker, and the maker when nothing in it is left to close. False: it isn't open.
    func leaveMaker() -> Bool {
        guard makerOpen else { return false }
        if !maker.press(.escape) { makerOpen = false }
        return true
    }

    /// Moments were made, changed or hearted, here or by an AI. Many at once are looked up once.
    func changed() {
        changing?.cancel()
        changing = Task {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let found = try? await keeper.groups(["loved": .yes(true)]) else { return }
            needsFavorites = false
            loved = found.flatMap(\.items)
            if makerOpen { madeMaker?.look() }
        }
    }

    /// One they saw somewhere else, to look at and change.
    func open(_ id: String) {
        Task {
            do {
                let item = try await keeper.moment(id)
                makerOpen = true
                maker.change(item)
            } catch { app.note(error.localizedDescription) }
        }
    }

    func makeKeeper() -> MomentKeeper {
        MomentKeeper(
            ask: { [weak self] in try await self?.ask($0, $1) ?? [:] },
            note: { [weak self] in self?.app.note($0) },
            still: { [weak self] in self?.app.tables?.still($0, $1).map(Image.init(nsImage:)) },
            alive: { [weak self] row, lives in self?.pictures.map { AnyView(MomentPictureView(stage: $0, row: row, lives: lives)) } },
            softly: { [weak self] in self?.playSoftly($0) })
    }

    /// The shared host. What only this app has is set in it.
    var host: MomentMakerHost {
        var host = keeper.host
        // Put Games (with Window snake first) at the top of the place for fun so Snake runs in two presses.
        let baseFind = host.find
        host.find = { search in
            let groups = await baseFind(search)
            guard case .moments(let words) = search, words.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return groups }
            guard let gamesIdx = groups.firstIndex(where: { $0.id == "games" }) else { return groups }
            var ordered = groups
            var games = ordered.remove(at: gamesIdx)
            games.folded = false
            ordered.insert(games, at: 0)
            return ordered
        }
        let basePlay = host.play
        host.play = { [weak self] row, kind in
            basePlay(row, kind)
            guard let self else { return }
            if Self.companyNote(for: row, hasCompany: app.hasCompany()) != nil {
                companyNeeded = row["name"].words ?? row["id"].words ?? "This game"
            } else {
                companyNeeded = nil
            }
        }
        // What runs is stopped here, at once, and the service hears of it afterwards. The rest is a sound the pointer was on.
        host.stop = { [weak self, soft = host.stop] id in
            guard let self else { return }
            if id == nil || running.contains(where: { MomentItem(moment: $0.row).id == id }) || songs.isPlaying { stop() } else { soft(id) }
        }
        host.listen = { [weak self] in await self?.listen() }
        host.film = Self.player.map { player in
            { [weak self] row, video, far in
                guard let self else { throw CancellationError() }
                // One video and nothing else is saved as it is.
                if let saved = try await saveItsVideo(row, progress: far) { return saved }
                guard let row = row.any as? [String: Any] else { throw CancellationError() }
                let film = MomentFilm(files: player, own: Self.ownFiles)
                film.learn(own)
                return try await film.save(
                    row, inMoviesOf: "xDive", width: video.width, height: video.height, ground: video.ground == .clear ? .clear : .colour, progress: far)
            }
        }
        host.friends = { [weak self] in await self?.friends.faces() ?? [] }
        host.send = { [weak self] in await self?.friends.send($0, to: $1) ?? false }
        host.invite = app.invite
        host.part = { [weak self] in self?.part($0) }
        host.isTheirs = { !InjectedInput.isOurs(NSApplication.shared.currentEvent?.cgEvent) }
        return host
    }

    /// Asks one verb of the keeper, as this service takes it.
    func ask(_ question: [String: Any], _ seconds: Double) async throws -> [String: Any] {
        var question = question
        // An AI writes the row. Without this the service says it later, to everybody.
        if question["words"] != nil, ["moments_make", "moments_change"].contains(question["op"] as? String) { question["wait"] = true }
        do {
            let answer = try await app.ask(question, seconds)
            learn(from: answer)
            return answer
        } catch BrainControlSocketError.serverError(let why) {
            return ["ok": false, "words": why]
        } catch {
            return ["ok": false, "words": "xdive can’t reach its service right now"]
        }
    }

    /// A choice or a new piece that comes with a file is the person's own.
    private func learn(from answer: [String: Any]) {
        let items = (answer["groups"] as? [[String: Any]] ?? []).flatMap { $0["items"] as? [[String: Any]] ?? [] } + [answer]
        for item in items {
            guard let file = item["file"] as? String, let id = item["id"] as? String, let word = item["value"] as? String,
                  let kind = word.split(separator: ":").first else { continue }
            learn(["\(kind)s": [id: item["row"] ?? ["words": item["name"] ?? id, "file": file, "takes": item["takes"] ?? [["file": file]]]]])
        }
    }

    /// A preview on a press, at a third. A minus number, so it is no piece of a moment.
    private func playSoftly(_ word: String?) {
        guard let word else { return app.sounds.letGo(-1) }
        guard allows(.press), let sound = app.tables?.sound(word) else { return }
        levelSounds()
        _ = app.sounds.hold(-1, file: sound.file, from: sound.startsMs, to: nil, back: 0, loud: 1 / 3, speed: 1, loops: false, round: nil)
    }

    /// What they say, until they pause. The microphone never stays open longer than the maker, or half a minute.
    private func listen() async -> String? {
        dictating = true
        defer { dictating = false }
        let ears = LosslessVoiceDictationController()
        ears.start()
        let began = Date()
        var (words, last) = ("", began)
        while makerOpen, ears.errorText == nil {
            try? await Task.sleep(for: .milliseconds(200))
            if !ears.partialText.isEmpty, ears.partialText != words { (words, last) = (ears.partialText, Date()) }
            if last.timeIntervalSinceNow < (words.isEmpty ? -8 : -1.3) || began.timeIntervalSinceNow < -30 {
                let said = ears.finishAndCommit()
                return said.isEmpty ? words : said
            }
        }
        if let why = ears.errorText { app.note(why) }
        ears.cancel()
        return nil
    }

    // MARK: - The wheel

    /// The shortcut went down. Nobody has a favourite: nothing opens.
    func openWheel() {
        if needsFavorites {
            wheel.loading?.cancel()
            wheel.loading = Task { [weak self] in
                guard let self, let groups = try? await keeper.groups(["loved": .yes(true)]), !Task.isCancelled else { return }
                needsFavorites = false
                loved = groups.flatMap(\.items)
                openWheel()
            }
            return
        }
        guard !loved.isEmpty else { return }
        wheel.open(loved, host: host, held: CompanionSettings.load(from: app.remember).wheel?.modifiers ?? []) { [weak self] in self?.friends.send($0) }
    }

    func closeWheel() {
        wheel.close()
        settle()
    }
}

extension AppState {
    /// For the app delegate, which is always on the main thread and doesn't say so.
    func withMoments<Answer: Sendable>(_ use: @MainActor (Moments) -> Answer) -> Answer { MainActor.assumeIsolated { use(moments) } }
}

/// The wheel in a clear panel round the pointer, further in near the edge of a screen, there while its shortcut is held. It takes no clicks and no keys.
@MainActor final class WheelPanel {
    var loading: Task<Void, Never>?
    private(set) var panel: NSPanel?
    private(set) var model: MomentWheelModel?
    /// Whom the next one goes to. Then nothing is held down, and a click takes it.
    var friend: MomentFriend? { model?.friend }
    private var middle = NSPoint.zero
    private var monitors: [Any] = []
    private var numbers: [AnyObject] = []
    /// Where the pointer is. A test says it.
    var pointer: () -> NSPoint = { NSEvent.mouseLocation }
    /// A test leaves it where nobody sees it.
    var show: (NSPanel) -> Void = { $0.orderFrontRegardless() }

    /// Real hot keys for S (0) and for 1 to 8, with what is held down for the wheel, so the app underneath doesn't get them. A test takes none.
    var take: (_ many: Int, _ held: Set<Shortcut.Modifier>, _ press: @escaping @MainActor (Int) -> Void) -> [AnyObject] = { many, held, press in
        let keys: [UInt16] = [1, 18, 19, 20, 21, 23, 22, 26, 28]  // S, then 1 to 8. The same place on every keyboard.
        return keys.prefix(many + 1).enumerated().map { index, key in
            Hotkey(id: 900 + UInt32(index), shortcut: Shortcut(keyCode: key, modifiers: held),
                   down: { MainActor.assumeIsolated { press(index) } }, up: {})
        }
    }

    func open(_ items: [MomentItem], host: MomentMakerHost, held: Set<Shortcut.Modifier> = [], to friend: MomentFriend? = nil,
              closed: @escaping () -> Void = {}, send: @escaping (MomentItem) -> Void = { _ in }) {
        close()
        let start = pointer()
        let screen = NSScreen.screens.first { $0.frame.contains(start) }?.visibleFrame
        middle = screen.map { MomentWheel.middle(for: start, on: $0) } ?? start
        let model = MomentWheelModel(items: items, host: host, start: CGSize(width: start.x - middle.x, height: middle.y - start.y), to: friend)
        let size = MomentWheel.size()
        let frame = NSRect(x: middle.x - size.width / 2, y: middle.y - size.height / 2, width: size.width, height: size.height)
        let panel = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .popUpMenu
        panel.ignoresMouseEvents = friend == nil
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.contentView = NSHostingView(rootView: ScreenOpener.open("screen:xdive/moment-wheel") { pointerWheel(model, host) })
        (self.model, self.panel) = (model, panel)
        show(panel)
        if friend == nil {
            numbers = take(model.items.count, held) { [weak self] number in
                guard number == 0 else { self?.number(number); return }
                guard let item = self?.model?.item else { return }
                self?.close()
                send(item)
            }
        }
        OwnWindows.set(panel.windowNumber, ignoresMouseEvents: friend == nil)
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: moves) { [weak self] _ in MainActor.assumeIsolated { self?.follow() } },
            NSEvent.addLocalMonitorForEvents(matching: moves) { [weak self] event in
                MainActor.assumeIsolated { self?.follow() }
                return event
            },
        ].compactMap { $0 }
        guard friend != nil else { return }
        // A click beside it means no.
        let press: @MainActor (Bool) -> Void = { [weak self] isOurs in
            if isOurs { self?.letGo() } else { self?.close() }
            closed()
        }
        monitors += [
            NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { _ in MainActor.assumeIsolated { press(false) } },
            NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                MainActor.assumeIsolated {
                    let isOurs = event.window === self?.panel
                    press(isOurs)
                    return isOurs
                } ? nil : event
            },
        ].compactMap { $0 }
    }

    /// Something is drawn everywhere round the pointer, or a click between two tiles would go to the window below.
    @ViewBuilder private func pointerWheel(_ model: MomentWheelModel, _ host: MomentMakerHost) -> some View {
        MomentWheel(model: model, host: host).background { if model.friend != nil { Circle().fill(.black.opacity(0.02)) } }
    }

    func follow() {
        let now = pointer()
        model?.move(to: CGSize(width: now.x - middle.x, height: middle.y - now.y))
    }

    /// One was picked by its number. Letting go of the shortcut afterwards does nothing any more.
    func number(_ number: Int) {
        if model?.number(number, at: pointer()) == true { close() }
    }

    /// The shortcut is let go: what the pointer is on plays, where the pointer is.
    func letGo() {
        follow()
        model?.letGo(at: pointer())
        close()
    }

    func close() {
        loading?.cancel()
        loading = nil
        monitors.forEach(NSEvent.removeMonitor)
        (monitors, numbers) = ([], [])
        if let panel { OwnWindows.set(panel.windowNumber, ignoresMouseEvents: false) }
        panel?.close()
        (panel, model) = (nil, nil)
    }
}

// MARK: - What is drawn

/// The place for fun under the menu's header: songs bar on top, games and moments right below.
struct MakerInMenu: View {
    @ObservedObject var maker: MomentMakerModel
    var moments: Moments? = nil
    var songs: MomentSongPlayer? = nil
    /// The menu, from edge to edge, and the most it may be tall here.
    let width: CGFloat
    let most: CGFloat?
    @State private var songsExpanded = false

    /// The arrow, the menu's upper edge and its header.
    static let above = PopoverView.arrowHeight + 16 + 28
    @MainActor static var tall: CGFloat { above + MacLook.current.rows(MomentMakerLook.self).panel.height }

    var body: some View {
        let total = min(most ?? Self.tall, Self.tall) - Self.above
        let songsHeight: CGFloat = songs == nil ? 0 : (songsExpanded ? 234 : 58)
        let promptHeight: CGFloat = moments?.companyNeeded == nil ? 0 : 78
        VStack(alignment: .leading, spacing: 0) {
            if let songs {
                MomentSongsBar(player: songs, listOpen: $songsExpanded)
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .padding(.bottom, 4)
            }
            if let moments, let gameName = moments.companyNeeded {
                CompanyPromptBar(
                    gameName: gameName,
                    onInvite: { Task { await moments.app.invite() } },
                    onAddAI: { moments.app.addAI() },
                    onDismiss: { moments.companyNeeded = nil }
                )
                .padding(.horizontal, 16)
                .padding(.top, 4)
                .padding(.bottom, 4)
            }
            MomentMakerPanel(model: maker, size: CGSize(width: width, height: max(200, total - songsHeight - promptHeight)))
        }
        .padding(.top, -10)
        .padding([.horizontal, .bottom], -16)
    }
}

/// Actionable prompt when someone alone starts a game made for two or more.
private struct CompanyPromptBar: View {
    let gameName: String
    let onInvite: () -> Void
    let onAddAI: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Text("\(gameName) needs a friend or an AI to play along.")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                IconButton(name: "Dismiss", symbol: "xmark", variant: .subtle) { onDismiss() }
            }
            HStack(spacing: 8) {
                ScreenLookTactileButton(title: "Invite a friend", symbol: "paperplane", variant: .subtle) { onInvite() }
                ScreenLookTactileButton(title: "Play with an AI", symbol: "sparkles", variant: .subtle) { onAddAI() }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background { BorderlessTonalGlassWell(cornerRadius: 12) }
    }
}

/// Settings, General: what may happen when nobody tapped anything.
struct SurprisesRow: View {
    @ObservedObject var moments: Moments

    var body: some View {
        SettingsRow(title: "Surprises", help: SettingsHelpCatalog.surprises) {
            ScreenLookSegmentedControl(
                selection: $moments.surprises, options: Surprises.allCases.map { ($0, $0.name) }, accessibilityLabel: "Surprises"
            )
            .frame(width: 296)
        }
    }
}

/// Settings, Shortcuts: the wheel.
struct WheelShortcutRow: View {
    @ObservedObject var state: AppState

    var body: some View {
        let companion = state.companion
        SettingsRow(title: "Favorite moments (hold)") {
            ShortcutRecorder(
                current: companion.wheel, others: [companion.talk, companion.stop, companion.open], clearable: true
            ) { state.companion.wheel = $0 }
        }
    }
}
