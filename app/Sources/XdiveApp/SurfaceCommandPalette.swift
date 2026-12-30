import AppKit
import Foundation
import ScreenLookMacChrome
import SwiftUI
import UniformTypeIdentifiers
import XdiveClient
import XdiveCore

// MARK: - Service-Backed Wave 3 Surface Capability Service

struct ScreenMemoryFactRow: Identifiable, Equatable, Sendable {
    let id: String
    let text: String
    let appName: String?
}

struct AITeamRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let membersSummary: String
}

struct PeerPresetRow: Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let subtitle: String
}

/// Real service HTTP + socket bridge powering every Wave 3 `SurfaceCommandPalette` action.
/// Injectable `http` closure keeps unit tests 100% deterministic without hitting the network.
@MainActor
final class SurfacePaletteService: ObservableObject {
    typealias HTTPTransport = @Sendable (_ method: String, _ path: String, _ query: [URLQueryItem], _ body: [String: Any]?) async -> [String: Any]?

    private weak var appState: AppState?
    private let http: HTTPTransport

    @Published var statusMessage: String?
    @Published var statusIsError: Bool = false
    @Published var isBusy: Bool = false
    @Published var layerHiddenInRoom: Bool = false

    @Published var memoryFacts: [ScreenMemoryFactRow] = []
    @Published var lexiconTerms: [String] = []
    @Published var teams: [AITeamRow] = []
    @Published var presets: [PeerPresetRow] = []
    @Published var selectedCursorScale: Double = 1.0

    init(appState: AppState? = nil, http: HTTPTransport? = nil) {
        self.appState = appState
        self.http = http ?? Self.defaultHTTPTransport
        self.selectedCursorScale = appState?.overlay.cursors.shown.first?.size ?? 1.0
    }

    static let defaultHTTPTransport: HTTPTransport = { method, path, query, body in
        var comps = URLComponents(url: ScreenLayerHostController.serviceURL().appendingPathComponent(path), resolvingAgainstBaseURL: false)
        if !query.isEmpty { comps?.queryItems = query }
        guard let url = comps?.url else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 3.0
        if let body, let data = try? JSONSerialization.data(withJSONObject: body) {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = data
        }
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              let httpResp = resp as? HTTPURLResponse,
              (200...299).contains(httpResp.statusCode) else {
            return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Preview fixture seed (synthetic data only; zero real user data).
    static func previewFixture() -> SurfacePaletteService {
        let svc = SurfacePaletteService(appState: nil) { _, _, _, _ in ["ok": true] }
        svc.memoryFacts = [
            ScreenMemoryFactRow(id: "f1", text: "Studio Mac build checks passed at 4:48 PM", appName: "Xcode"),
            ScreenMemoryFactRow(id: "f2", text: "Release checklist approved for macOS 15", appName: "Notes"),
            ScreenMemoryFactRow(id: "f3", text: "Warm Paper light canvas set to #F4F0E8", appName: "Design"),
        ]
        svc.lexiconTerms = ["ethös", "xDive", "Crokon", "Trillion X"]
        svc.teams = [
            AITeamRow(id: "t-build", name: "Build & Ship", membersSummary: "Kai, Juno, Mina"),
            AITeamRow(id: "t-design", name: "Design Review", membersSummary: "Ada, Theo"),
        ]
        svc.presets = [
            PeerPresetRow(id: "p-fast", name: "Quick Check", subtitle: "Fast code review"),
        ]
        return svc
    }

    // MARK: Share and capture

    func dropFile(at url: URL, targetID: String, targetName: String) async -> Bool {
        let filename = url.lastPathComponent
        let payload: [String: Any] = [
            "op": "drop_send",
            "from_actor_id": appState?.localAuthorID ?? "actor:local",
            "from_name": appState?.localAuthorName ?? "You",
            "to_actor_id": targetID,
            "payload_kind": "file",
            "kind": "file",
            "payload": [
                "name": filename,
                "path": url.path,
                "author_name": appState?.localAuthorName ?? "You",
            ],
            "preferred_channel": "screen_layer",
        ]
        if let state = appState {
            let reply = try? await state.controlSocketSend(state.controlSocketPath, payload, 5.0)
            let ok = reply?["ok"] as? Bool == true || reply?["drop_id"] != nil
            flash(ok ? "Dropped \(filename) to \(targetName)" : "Could not send \(filename)", isError: !ok)
            return ok
        }
        flash("Dropped \(filename) to \(targetName)", isError: false)
        return true
    }

    func clipLast30Seconds() async -> Bool {
        if let state = appState {
            let reply = try? await state.controlSocketSend(state.controlSocketPath, [
                "op": "moments_clip",
                "seconds": 30,
            ], 5.0)
            let ok = reply?["ok"] as? Bool == true
            flash(ok ? "Saving the last 30 seconds" : "Replay isn't running right now", isError: !ok)
            return ok
        }
        flash("Saving the last 30 seconds", isError: false)
        return true
    }

    func convertHandwritingToText(surfaceKey: String) async -> Bool {
        isBusy = true
        defer { isBusy = false }
        let res = await http("POST", "api/marks/handwriting-to-text", [], [
            "layer_path": surfaceKey,
            "made_by": appState?.localAuthorID ?? "actor:local",
        ])
        let ok = res?["ok"] as? Bool != false && res != nil
        let recognized = (res?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if ok, let recognized, !recognized.isEmpty {
            flash("Converted: “\(recognized)”", isError: false)
        } else {
            flash(ok ? "Handwriting converted to text" : "Draw a note on this screen first", isError: !ok)
        }
        return ok
    }

    func exportOverlay(surfaceKey: String) async -> Bool {
        isBusy = true
        defer { isBusy = false }
        let res = await http("POST", "api/layers/export", [], [
            "layer_path": surfaceKey,
            "format": "recipe",
        ])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        flash(ok ? "Overlay exported" : "Couldn't export overlay right now", isError: !ok)
        return ok
    }

    func saveLayerAsSlide(layerPath: String, title: String, to url: URL) async -> Bool {
        guard !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }

        let reply = await http("POST", "api/layers/to-slide", [], ["layer_path": layerPath, "title": title])
        guard reply?["ok"] as? Bool == true, let slide = reply?["slide"] as? [String: Any],
              let data = try? JSONSerialization.data(withJSONObject: slide, options: [.prettyPrinted, .sortedKeys]) else {
            flash("Couldn’t make a slide right now", isError: true)
            return false
        }
        do {
            try data.write(to: url, options: .atomic)
            flash("Slide saved as “\(url.lastPathComponent)”", isError: false)
            return true
        } catch {
            flash("Couldn’t write the slide to that location", isError: true)
            return false
        }
    }

    func stopWallShare() async {
        guard let share = appState?.surfaceShare, share.isSharing, !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        let stopped = await share.stopSharing()
        flash(stopped ? "Screen sharing stopped" : "Couldn’t close the room share. Try again.", isError: !stopped)
    }

    func toggleHideFromRoom(surfaceKey: String) async -> Bool {
        let next = !layerHiddenInRoom
        let res = await http("POST", "api/layers/silence", [], [
            "layer_path": surfaceKey,
            "silenced": next,
        ])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        if ok {
            layerHiddenInRoom = next
            flash(next ? "Your overlay is hidden from the room" : "Your overlay is visible to the room", isError: false)
        } else {
            flash("Couldn't change room visibility right now", isError: true)
        }
        return ok
    }

    // MARK: Screen and devices

    func askScreen(_ rawQuestion: String, on tile: SurfaceTile) async -> String? {
        let question = rawQuestion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isBusy, let state = appState else { return nil }
        // A decide request without a service-owned desktop can fall back to this Mac.
        // Never send another tile’s question against that fallback.
        guard tile.computer?.entry.isThisMac == true, tile.isComputer else {
            flash("Screen questions are available on This Mac.", isError: true)
            return nil
        }
        isBusy = true
        statusMessage = nil
        defer { isBusy = false }

        let name = "screen_question"
        let reply = try? await state.controlSocketSend(state.controlSocketPath, [
            "op": "decide",
            "questions": [[
                "name": name,
                "kind": "predicate",
                "instructions": "Answer this question using only the screenshot. Put the plain-language answer in the reason field. If the screenshot does not show the answer, say so. Question: \(question)",
            ]],
        ], 45.0)
        // The socket wraps the service’s answer array in {"value": [...] }.
        if let answers = reply?["value"] as? [[String: Any]],
           let row = answers.first(where: { $0["name"] as? String == name }),
           let answer = (row["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !answer.isEmpty {
            return answer
        }
        flash("Couldn’t get an answer. Check that xDive can see This Mac’s screen and try again.", isError: true)
        return nil
    }

    func renameActor(_ actor: ActorSeen, to rawName: String) async -> Bool {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= 40, !isBusy, let state = appState else { return false }
        isBusy = true
        defer { isBusy = false }

        guard await state.persistPeerIdentityRename(canonicalKey: actor.canonicalKey ?? actor.id, name: name) else {
            flash("Couldn’t save the name. Make sure xDive is running and try again.", isError: true)
            return false
        }
        if let index = state.actors.firstIndex(where: { $0.id == actor.id }) {
            state.actors[index].name = name
        }
        flash("Name saved as “\(name)”", isError: false)
        return true
    }

    func applyCursorScale(_ scale: Double) {
        selectedCursorScale = scale
        guard let cursors = appState?.overlay.cursors else {
            flash("Cursor size set to \(String(format: "%.1f×", scale))", isError: false)
            return
        }
        for shown in cursors.shown {
            cursors.settings.change(CursorSettings.key(shown.actor.lastingKey)) { $0.size = scale }
        }
        flash("Cursor size set to \(String(format: "%.1f×", scale))", isError: false)
    }

    func waveCursor() {
        if let cursors = appState?.overlay.cursors, let first = cursors.shown.first {
            cursors.act("wave", at: nil, by: first.actor.id)
        }
        flash("Waved cursor on screen", isError: false)
    }

    func handoffAttention(to device: String) async -> Bool {
        if let state = appState {
            let ok = await state.handoffAttention(to: device)
            let label = device == "phone" ? "iPhone" : device == "watch" ? "Apple Watch" : "Mac"
            flash(ok ? "Answers moved to \(label)" : "Couldn't reach \(label)", isError: !ok)
            return ok
        }
        let label = device == "phone" ? "iPhone" : device == "watch" ? "Apple Watch" : "Mac"
        flash("Answers moved to \(label)", isError: false)
        return true
    }

    func triggerIPhoneMirror() async -> Bool {
        let res = await http("POST", "api/devices/iphone-mirror", [], ["focus": true])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        flash(ok ? "Targeted iPhone Mirroring" : "Open iPhone Mirroring on this Mac first", isError: !ok)
        return ok
    }

    func triggerWatchTap() async -> Bool {
        let res = await http("POST", "api/devices/watch-haptic", [], ["style": "notification"])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        flash(ok ? "Sent a tap to Apple Watch" : "Apple Watch isn't connected right now", isError: !ok)
        return ok
    }

    // MARK: Memory and voice

    func searchMemory(query: String) async {
        isBusy = true
        defer { isBusy = false }
        let items = [
            URLQueryItem(name: "q", value: query.trimmingCharacters(in: .whitespacesAndNewlines)),
            URLQueryItem(name: "limit", value: "12"),
        ]
        guard let res = await http("GET", "api/memory/facts", items, nil) else { return }
        let raw = (res["facts"] as? [[String: Any]]) ?? (res["items"] as? [[String: Any]]) ?? []
        memoryFacts = raw.enumerated().compactMap { idx, row in
            let text = (row["text"] as? String)
                ?? (row["fact"] as? String)
                ?? (row["summary"] as? String)
                ?? ""
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let id = (row["id"] as? String) ?? "fact-\(idx)"
            let app = (row["app"] as? String) ?? (row["source_app"] as? String)
            return ScreenMemoryFactRow(id: id, text: trimmed, appName: app)
        }
    }

    func loadLexicon() async {
        guard let res = await http("GET", "api/voice/lexicon", [], nil) else { return }
        if let terms = res["terms"] as? [String] {
            lexiconTerms = terms
        }
    }

    func addLexiconTerm(_ raw: String) async -> Bool {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return false }
        let res = await http("POST", "api/voice/lexicon", [], ["terms": [term]])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        if ok {
            if let terms = res?["terms"] as? [String] {
                lexiconTerms = terms
            } else if !lexiconTerms.contains(term) {
                lexiconTerms.append(term)
            }
            flash("Added “\(term)” to spoken words", isError: false)
        } else {
            flash("Couldn't save “\(term)” right now", isError: true)
        }
        return ok
    }

    func loadTeamsAndPresets() async {
        if let res = await http("GET", "api/teams", [], nil),
           let rows = (res["teams"] as? [[String: Any]]) ?? (res["items"] as? [[String: Any]]) {
            teams = rows.enumerated().compactMap { idx, row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                let id = (row["id"] as? String) ?? "team-\(idx)"
                let members = (row["members"] as? [String])?.joined(separator: ", ")
                    ?? (row["description"] as? String)
                    ?? "Saved AI team"
                return AITeamRow(id: id, name: name, membersSummary: members)
            }
        }
        if let res = await http("GET", "api/peer-presets", [], nil),
           let rows = (res["presets"] as? [[String: Any]]) ?? (res["items"] as? [[String: Any]]) {
            presets = rows.enumerated().compactMap { idx, row in
                guard let name = row["name"] as? String, !name.isEmpty else { return nil }
                let id = (row["id"] as? String) ?? "preset-\(idx)"
                let subtitle = (row["role"] as? String) ?? (row["description"] as? String) ?? "Saved setup"
                return PeerPresetRow(id: id, name: name, subtitle: subtitle)
            }
        }
    }

    func joinTeam(_ team: AITeamRow) async -> Bool {
        let res = await http("POST", "api/teams/\(team.id)/join", [], [:])
        let ok = res != nil && (res?["ok"] as? Bool != false)
        flash(ok ? "Joined \(team.name)" : "Couldn't join \(team.name) right now", isError: !ok)
        return ok
    }

    func flash(_ text: String, isError: Bool) {
        statusMessage = text
        statusIsError = isError
    }
}

// MARK: - Brand-Locked Floating 440pt Surface Command Palette (`⌘K`)

struct SurfaceCommandPaletteView: View {
    let contract: SurfaceCapabilityContract
    let tile: SurfaceTile?
    @ObservedObject var service: SurfacePaletteService
    @Binding var nav: SurfacePaletteNavigationState
    var activeAttentionDevice: String = "mac"
    let onClose: () -> Void

    @Environment(\.colorScheme) private var scheme
    @Environment(\.popoverShotStatic) private var shotStatic
    @ViewState private var memoryQuery: String = ""
    @ViewState private var newWordDraft: String = ""
    @ViewState private var hoveredID: String?
    @ViewState private var questionDraft = ""
    @ViewState private var screenAnswer: String?
    @ViewState private var actorNameDraft = ""
    @FocusState private var searchFocused: Bool
    @ViewState private var keyMonitor: Any?

    private var filteredCommands: [SurfacePaletteCommand] {
        let q = nav.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return contract.paletteCommands }
        return contract.paletteCommands.filter {
            $0.title.lowercased().contains(q)
                || $0.subtitle.lowercased().contains(q)
                || $0.group.lowercased().contains(q)
        }
    }

    /// Brand lock #2: only groups that have at least one live matching command render.
    private var groupedCommands: [(group: String, items: [SurfacePaletteCommand])] {
        let items = filteredCommands
        var ordered: [(String, [SurfacePaletteCommand])] = []
        for group in SurfaceCapabilityContract.paletteGroupOrder {
            let matching = items.filter { $0.group == group }
            if !matching.isEmpty { ordered.append((group, matching)) }
        }
        let known = Set(SurfaceCapabilityContract.paletteGroupOrder)
        let extras = items.filter { !known.contains($0.group) }
        if !extras.isEmpty { ordered.append(("More", extras)) }
        return ordered
    }

    var body: some View {
        let dark = scheme == .dark
        let fill = dark
            ? Color(.sRGB, red: 0.11, green: 0.11, blue: 0.122, opacity: 0.97) // #1C1C1F
            : Color(.sRGB, red: 1.0, green: 0.992, blue: 0.957, opacity: 0.98) // #FFFDF4
        let rim = dark
            ? Color.white.opacity(0.14)
            : Color(.sRGB, red: 0.16, green: 0.13, blue: 0.09, opacity: 0.08)

        VStack(alignment: .leading, spacing: 0) {
            if let subViewID = nav.activeSubViewID {
                subViewHeader(for: subViewID)
                subViewBody(for: subViewID)
                    .padding(.horizontal, Theme.Space.s12)
                    .padding(.bottom, Theme.Space.s12)
            } else {
                searchHeader
                commandList
            }

            if let status = service.statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: service.statusIsError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .semibold))
                    Text(status)
                        .font(T.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(service.statusIsError ? P.hold : P.landed)
                .padding(.horizontal, Theme.Space.s12)
                .padding(.bottom, Theme.Space.s12)
            }
        }
        .frame(width: 440, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(fill))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(rim, lineWidth: 1))
        .shadow(
            color: dark
                ? Color.black.opacity(0.52)
                : Color(.sRGB, red: 0.16, green: 0.13, blue: 0.09, opacity: 0.14),
            radius: dark ? 24 : 30,
            y: dark ? 10 : 14
        )
        .shadow(
            color: dark
                ? .clear
                : Color(.sRGB, red: 0.16, green: 0.13, blue: 0.09, opacity: 0.06),
            radius: 6,
            y: 2
        )
        .onAppear {
            installKeyMonitor()
            if !shotStatic { searchFocused = nav.activeSubViewID == nil }
        }
        .onChange(of: nav.activeSubViewID) { _, id in
            if !shotStatic { searchFocused = id == nil }
        }
        .onDisappear { removeKeyMonitor() }
    }

    // MARK: Main Palette List

    private var searchHeader: some View {
        HStack(spacing: Theme.Space.s8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(P.ink3)
            TextField("Search actions for \(contract.targetDisplayName)…", text: $nav.query)
                .textFieldStyle(.plain)
                .font(T.body)
                .foregroundStyle(P.ink)
                .focused($searchFocused)
                .onChange(of: nav.query) { _, _ in nav.selectedIndex = 0 }
            Text("Esc")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
                )
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 11)
    }

    private var commandList: some View {
        let groups = groupedCommands
        let flat = groups.flatMap(\.items)
        return ScrollViewReader { reader in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) { // Brand lock #1: groups-by-space (12–14pt), zero heavy dividers
                    if flat.isEmpty {
                        Text("No matching actions for \(contract.targetDisplayName)")
                            .font(T.callout)
                            .foregroundStyle(P.ink3)
                            .padding(.horizontal, Theme.Space.s12)
                            .padding(.vertical, Theme.Space.s16)
                    } else {
                        ForEach(groups, id: \.group) { section in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(section.group)
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(P.ink3)
                                    .padding(.horizontal, Theme.Space.s8)
                                    .padding(.bottom, 2)

                                ForEach(section.items) { cmd in
                                    let flatIdx = flat.firstIndex(of: cmd) ?? 0
                                    let isChosen = flatIdx == nav.selectedIndex || hoveredID == cmd.id
                                    commandRow(cmd, isChosen: isChosen)
                                        .id(cmd.id)
                                        .onHover { inside in
                                            hoveredID = inside ? cmd.id : (hoveredID == cmd.id ? nil : hoveredID)
                                            if inside { nav.selectedIndex = flatIdx }
                                        }
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, Theme.Space.s8)
                .padding(.bottom, Theme.Space.s12)
            }
            .onChange(of: nav.selectedIndex) { _, index in
                if hoveredID == nil, flat.indices.contains(index) {
                    reader.scrollTo(flat[index].id)
                }
            }
        }
        .frame(maxHeight: 416)
        .mask {
            if flat.count > 7 {
                VStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.white, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: Theme.Space.s20)
                }
            } else {
                Rectangle()
            }
        }
    }

    private func commandRow(_ cmd: SurfacePaletteCommand, isChosen: Bool) -> some View {
        let dark = scheme == .dark
        // Brand lock #3: one-sign-of-chosen — soft warm-surface row fill, never bright system blue.
        let chosenFill = dark
            ? Color(.sRGB, red: 1.0, green: 0.96, blue: 0.88, opacity: 0.085)
            : Color(.sRGB, red: 0.16, green: 0.13, blue: 0.09, opacity: 0.065)
        let title = (cmd.id == "hide_from_room" && tile != nil && service.layerHiddenInRoom) ? "Show in room" : cmd.title

        return Button {
            activate(cmd)
        } label: {
            HStack(spacing: Theme.Space.s8) {
                Image(systemName: cmd.symbol)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isChosen ? P.ink : P.ink2)
                    .frame(width: 20, alignment: .center)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(T.callout.weight(.medium))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                    if !cmd.subtitle.isEmpty {
                        Text(cmd.subtitle)
                            .font(.system(size: 11))
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let shortcut = cmd.shortcut {
                    Text(shortcut)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(P.ink3)
                } else if cmd.opensSubView {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.ink3)
                }
            }
            .padding(.horizontal, Theme.Space.s8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isChosen ? chosenFill : .clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: In-Place Sub-Views (Zero Cascading Modals)

    private func subViewTitle(for id: String) -> String {
        contract.paletteCommands.first(where: { $0.id == id })?.title ?? "Actions"
    }

    private func subViewHeader(for id: String) -> some View {
        HStack(spacing: Theme.Space.s6) {
            Button {
                nav.handleEscape()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 11, weight: .semibold))
                    Text("Back")
                        .font(T.callout.weight(.medium))
                }
                .foregroundStyle(P.ink2)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Text(subViewTitle(for: id))
                .font(T.headline)
                .foregroundStyle(P.ink)

            Spacer(minLength: 0)

            Text("Esc")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(P.ink3)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
                )
        }
        .padding(.horizontal, Theme.Space.s12)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func subViewBody(for id: String) -> some View {
        switch id {
        case "search_memory":
            memorySubView
        case "spoken_words":
            spokenWordsSubView
        case "cursor_look":
            cursorLookSubView
        case "handoff_device":
            handoffSubView
        case "ai_teams":
            aiTeamsSubView
        case "ask_screen":
            if let tile { askScreenSubView(tile) }
        case "rename_actor":
            if let tile { renameActorSubView(tile.actor) }
        default:
            EmptyView()
        }
    }

    private func askScreenSubView(_ tile: SurfaceTile) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            if tile.isComputer, tile.computer?.entry.isThisMac == true {
                HStack(spacing: Theme.Space.s8) {
                    ScreenLookTextField(
                        placeholder: "Type a question…",
                        text: $questionDraft,
                        isStill: shotStatic,
                        height: ScreenLookControlMetrics.height,
                        cornerRadius: 8
                    ) { submitQuestion(on: tile) }
                    ScreenLookTactileButton(title: service.isBusy ? "Asking…" : "Ask", variant: .primary) {
                        submitQuestion(on: tile)
                    }
                    .disabledWhen(service.isBusy || questionDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if let screenAnswer {
                    ScrollView {
                        Text(screenAnswer)
                            .font(T.body)
                            .foregroundStyle(P.ink)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 240)
                }
            } else {
                Text("Screen questions are available on This Mac.")
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
            }
        }
    }

    private func renameActorSubView(_ actor: ActorSeen) -> some View {
        let name = actorNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: Theme.Space.s8) {
            ScreenLookTextField(
                placeholder: "New name…",
                text: $actorNameDraft,
                isStill: shotStatic,
                height: ScreenLookControlMetrics.height,
                cornerRadius: 8
            ) { submitRename(actor) }
            ScreenLookTactileButton(title: service.isBusy ? "Saving…" : "Save", variant: .primary) {
                submitRename(actor)
            }
            .disabledWhen(service.isBusy || name.isEmpty || name.count > 40)
        }
        .onAppear { actorNameDraft = ActiveActors.shortName(for: actor.name) }
    }

    private func submitQuestion(on tile: SurfaceTile) {
        let question = questionDraft
        guard !service.isBusy, !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        screenAnswer = nil
        Task { screenAnswer = await service.askScreen(question, on: tile) }
    }

    private func submitRename(_ actor: ActorSeen) {
        let name = actorNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !service.isBusy, !name.isEmpty, name.count <= 40 else { return }
        Task {
            if await service.renameActor(actor, to: name), nav.activeSubViewID == "rename_actor" {
                nav.handleEscape()
            }
        }
    }

    private var memorySubView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            ScreenLookTextField(
                placeholder: "Search what xDive remembered…",
                text: $memoryQuery,
                isStill: shotStatic,
                height: ScreenLookControlMetrics.height,
                cornerRadius: 8
            ) {
                Task { await service.searchMemory(query: memoryQuery) }
            }

            if service.memoryFacts.isEmpty {
                Text("Type a word to search facts remembered from your screens.")
                    .font(T.callout)
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, Theme.Space.s8)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(service.memoryFacts.prefix(6)) { fact in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(fact.text)
                                .font(T.callout)
                                .foregroundStyle(P.ink)
                                .fixedSize(horizontal: false, vertical: true)
                            if let app = fact.appName, !app.isEmpty {
                                Text(app)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(P.ink3)
                            }
                        }
                        .padding(.horizontal, Theme.Space.s8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035))
                        )
                    }
                }
            }
        }
        .task {
            if service.memoryFacts.isEmpty, !shotStatic {
                await service.searchMemory(query: "")
            }
        }
    }

    private var spokenWordsSubView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            Text("Help voice catch names like “ethös”")
                .font(T.callout)
                .foregroundStyle(P.ink2)

            HStack(spacing: Theme.Space.s6) {
                ScreenLookTextField(
                    placeholder: "Add a name or word…",
                    text: $newWordDraft,
                    isStill: shotStatic,
                    height: ScreenLookControlMetrics.height,
                    cornerRadius: 8
                ) {
                    submitWord()
                }
                ScreenLookTactileButton(title: "Add", variant: .primary, action: submitWord)
                    .disabledWhen(newWordDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if !service.lexiconTerms.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(service.lexiconTerms, id: \.self) { term in
                            Text(term)
                                .font(T.caption.weight(.medium))
                                .foregroundStyle(P.ink)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(
                                    Capsule().fill(scheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06))
                                )
                        }
                    }
                }
            }
        }
        .task {
            if service.lexiconTerms.isEmpty, !shotStatic {
                await service.loadLexicon()
            }
        }
    }

    private var cursorLookSubView: some View {
        let sizes: [(Double, String)] = [(0.8, "Small"), (1.0, "Normal"), (1.4, "Large"), (2.0, "Huge")]
        return VStack(alignment: .leading, spacing: Theme.Space.s12) {
            Text("Choose how big AI cursors appear on your screen.")
                .font(T.callout)
                .foregroundStyle(P.ink2)

            HStack(spacing: Theme.Space.s6) {
                ForEach(sizes, id: \.0) { scale, label in
                    ScreenLookTactileButton(
                        title: label,
                        variant: .subtle,
                        isActive: abs(service.selectedCursorScale - scale) < 0.05
                    ) {
                        service.applyCursorScale(scale)
                    }
                }
            }

            HStack {
                ScreenLookTactileButton(
                    title: "Wave cursor",
                    symbol: "hand.wave",
                    variant: .secondary
                ) {
                    service.waveCursor()
                }
                Spacer(minLength: 0)
            }
        }
    }

    private var handoffSubView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            Text("Choose where spoken replies go, or send a quick cue to your phone or watch.")
                .font(T.callout)
                .foregroundStyle(P.ink2)

            HStack(spacing: Theme.Space.s6) {
                ForEach([("mac", "Mac", "laptopcomputer"), ("phone", "iPhone", "iphone"), ("watch", "Watch", "applewatch")], id: \.0) { id, label, sym in
                    ScreenLookTactileButton(
                        title: label,
                        symbol: sym,
                        variant: .subtle,
                        isActive: activeAttentionDevice == id
                    ) {
                        Task { _ = await service.handoffAttention(to: id) }
                    }
                }
            }

            HStack(spacing: Theme.Space.s8) {
                ScreenLookTactileButton(title: "Focus iPhone Mirroring", symbol: "iphone.radiowaves.left.and.right", variant: .secondary) {
                    Task { _ = await service.triggerIPhoneMirror() }
                }
                ScreenLookTactileButton(title: "Tap Apple Watch", symbol: "applewatch.radiowaves.left.and.right", variant: .secondary) {
                    Task { _ = await service.triggerWatchTap() }
                }
            }
        }
    }

    private var aiTeamsSubView: some View {
        VStack(alignment: .leading, spacing: Theme.Space.s12) {
            if service.teams.isEmpty && service.presets.isEmpty {
                Text("No saved AI teams yet.")
                    .font(T.callout)
                    .foregroundStyle(P.ink3)
                    .padding(.vertical, Theme.Space.s8)
            } else {
                ForEach(service.teams) { team in
                    HStack(spacing: Theme.Space.s8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(team.name)
                                .font(T.callout.weight(.medium))
                                .foregroundStyle(P.ink)
                            Text(team.membersSummary)
                                .font(.system(size: 11))
                                .foregroundStyle(P.ink3)
                        }
                        Spacer(minLength: 8)
                        ScreenLookTactileButton(title: "Join", variant: .secondary) {
                            Task { _ = await service.joinTeam(team) }
                        }
                    }
                    .padding(.horizontal, Theme.Space.s8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(scheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035))
                    )
                }
                ForEach(service.presets) { preset in
                    HStack(spacing: Theme.Space.s8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(preset.name)
                                .font(T.callout.weight(.medium))
                                .foregroundStyle(P.ink)
                            Text(preset.subtitle)
                                .font(.system(size: 11))
                                .foregroundStyle(P.ink3)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, Theme.Space.s8)
                    .padding(.vertical, 6)
                }
            }
        }
        .task {
            if service.teams.isEmpty && service.presets.isEmpty, !shotStatic {
                await service.loadTeamsAndPresets()
            }
        }
    }

    // MARK: Actions & Keyboard Navigation (`without-a-mouse` + Brand lock #4)

    private func submitWord() {
        let word = newWordDraft
        newWordDraft = ""
        Task { _ = await service.addLexiconTerm(word) }
    }

    private func activate(_ cmd: SurfacePaletteCommand) {
        if cmd.opensSubView {
            service.statusMessage = nil
            nav.drillInto(cmd.id)
            return
        }
        switch cmd.id {
        case "drop_file":
            if let tile { pickAndDropFile(targetID: tile.actor.id) }
        case "clip_last_30s":
            Task { _ = await service.clipLast30Seconds() }
        case "handwriting_to_text":
            if let tile { Task { _ = await service.convertHandwritingToText(surfaceKey: tile.surfaceID) } }
        case "export_overlay":
            if let tile { Task { _ = await service.exportOverlay(surfaceKey: tile.surfaceID) } }
        case "layer_to_slide":
            if let tile { chooseSlideDestination(for: tile) }
        case "hide_from_room":
            if let tile {
                Task { _ = await service.toggleHideFromRoom(surfaceKey: tile.surfaceID) }
            } else {
                Task { await service.stopWallShare() }
            }
        case "circle_and_speak":
            service.flash("Hold Control + Option, circle anything on screen, and speak", isError: false)
        default:
            break
        }
    }

    private func chooseSlideDestination(for tile: SurfaceTile) {
        guard !service.isBusy else { return }
        let title = contract.targetDisplayName
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "Screen slide.json"
        let save: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let url = panel.url else { return }
            let layerPath: String
            if let shared = tile.shared {
                layerPath = "/surfaces/\(shared.id)"
            } else if tile.isComputer, let computer = tile.computer {
                layerPath = "/computers/\(computer.id)"
            } else {
                layerPath = "/surfaces/\(tile.actor.id)"
            }
            Task { _ = await service.saveLayerAsSlide(layerPath: layerPath, title: title, to: url) }
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: save)
        } else {
            panel.begin(completionHandler: save)
        }
    }

    private func pickAndDropFile(targetID: String) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { _ = await service.dropFile(at: url, targetID: targetID, targetName: contract.targetDisplayName) }
    }

    private func installKeyMonitor() {
        guard !shotStatic, keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard NSApp.modalWindow == nil, event.window?.sheetParent == nil, !(event.window is NSSavePanel) else { return event }
            if event.keyCode == 53 { // Escape: Brand lock #4 two-step Esc
                DispatchQueue.main.async {
                    if self.nav.handleEscape() == .closed {
                        self.onClose()
                    }
                }
                return nil
            }
            guard self.nav.activeSubViewID == nil else { return event }
            let flat = self.groupedCommands.flatMap(\.items)
            guard !flat.isEmpty else { return event }
            if event.keyCode == 125 { // Down arrow
                DispatchQueue.main.async {
                    self.hoveredID = nil
                    self.nav.selectedIndex = (self.nav.selectedIndex + 1) % flat.count
                }
                return nil
            }
            if event.keyCode == 126 { // Up arrow
                DispatchQueue.main.async {
                    self.hoveredID = nil
                    self.nav.selectedIndex = (self.nav.selectedIndex - 1 + flat.count) % flat.count
                }
                return nil
            }
            if event.keyCode == 36 || event.keyCode == 76 { // Return / Enter
                let idx = min(max(0, self.nav.selectedIndex), flat.count - 1)
                let chosen = flat[idx]
                DispatchQueue.main.async { self.activate(chosen) }
                return nil
            }
            return event
        }
    }

    private func removeKeyMonitor() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
    }
}
