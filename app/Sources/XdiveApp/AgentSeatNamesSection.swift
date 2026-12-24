import Foundation
import SwiftUI
import XdiveClient
import XdiveCore

/// File-backed store for `~/.xdive/seat-names.json` (optional user favorite agent call-names + voice style)
/// and `~/.xdive/seats.json` (saved agent seat assignments). Supports unlimited dynamic call-names with
/// zero fixed cap; reads legacy migrated files read-only via `XdiveDataMove` when the new file does not exist yet.
enum AgentSeatNamesStore {
    struct DefaultSeatName: Identifiable, Codable, Equatable {
        var name: String
        var sex: String  // "female" | "male"
        var id: String { "\(name.lowercased())-\(sex)" }
    }

    struct SavedSeat: Identifiable, Equatable {
        var id: String     // seat key, e.g. "client:mcp_1"
        var name: String
        var voice: String
    }

    private struct SeatNamesFile: Codable {
        var _what: String?
        var names: [DefaultSeatName]
    }

    static var configDir: URL {
        URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent(".xdive")
    }

    static var namesURL: URL { configDir.appendingPathComponent("seat-names.json") }
    static var seatsURL: URL { configDir.appendingPathComponent("seats.json") }

    static func loadDefaultNames() -> [DefaultSeatName] {
        let candidates = [namesURL, XdiveDataMove.legacyConfigURL(fileName: "seat-names.json")]
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(SeatNamesFile.self, from: data) {
                return decoded.names
            }
        }
        return []
    }

    static func saveDefaultNames(_ names: [DefaultSeatName]) {
        try? FileManager.default.createDirectory(at: configDir, withIntermediateDirectories: true)
        let file = SeatNamesFile(
            _what: "Optional favorite call-names for joining agents (unlimited dynamic names continue automatically once favorites are used). sex picks a matching voice style.",
            names: names
        )
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(file) {
            try? data.write(to: namesURL, options: .atomic)
        }
    }

    /// Reads saved seats read-only from live daemon actors and legacy `seats.json` (never writes `seats.json` directly).
    static func loadSavedSeats(and actors: [ActorSeen]) -> [SavedSeat] {
        var byKey: [String: SavedSeat] = [:]
        for actor in actors {
            let key = actor.canonicalKey ?? actor.id
            byKey[key] = SavedSeat(id: key, name: actor.name, voice: actor.voice ?? "")
        }
        let candidates = [seatsURL, XdiveDataMove.legacyConfigURL(fileName: "seats.json")]
        for url in candidates {
            guard let data = try? Data(contentsOf: url),
                  let raw = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else {
                continue
            }
            for (key, row) in raw where byKey[key] == nil {
                guard let name = (row["name"] as? String) ?? (row["call_name"] as? String),
                      !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    continue
                }
                let voice = (row["voice"] as? String) ?? (row["voice_id"] as? String) ?? ""
                byKey[key] = SavedSeat(id: key, name: name, voice: voice)
            }
            break
        }
        return byKey.values.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    /// Routes seat renames canonically through the daemon `POST /api/peers/{canonicalKey}/identity`
    /// endpoint (with fallback to `seats.set`), never overwriting `~/.xdive/seats.json` from Swift.
    static func renameSavedSeat(id: String, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        Task { @MainActor in
            await AppState.shared.persistPeerIdentityRename(canonicalKey: id, name: trimmed, fallbackSeatKey: id)
        }
    }
}

/// Settings > Models section for viewing/renaming saved agent seats and managing optional favorite call-names.
/// Joining agents receive unlimited dynamic call-names automatically — user favorites are optional and uncapped.
struct AgentSeatNamesSection: View {
    @ViewState private var defaultNames: [AgentSeatNamesStore.DefaultSeatName] = []
    @ViewState private var savedSeats: [AgentSeatNamesStore.SavedSeat] = []
    @ViewState private var showingAddName = false
    @ViewState private var newNameDraft = ""
    @ViewState private var newSexDraft = "female"
    @ViewState private var editingSeatID: String?
    @ViewState private var editingSeatName = ""

    private static let helpContent = SettingHelpContent(
        id: "settings.agent-names",
        title: "Favorite call-names",
        summary: "Joining agents get unlimited dynamic call-names automatically with no cap. Add optional favorite names here if you want specific names assigned first."
    )

    var body: some View {
        SettingsSection(title: "Agent names") {
            SettingsRow(
                title: "Favorite call-names",
                subtitle: defaultNames.isEmpty ? "Unlimited dynamic names active" : "\(defaultNames.count) favorite \(defaultNames.count == 1 ? "name" : "names") · unlimited dynamic names after",
                help: Self.helpContent
            ) {
                Button(showingAddName ? "Close" : "Add favorite") {
                    withAnimation(Theme.Motion.snappy) {
                        showingAddName.toggle()
                        newNameDraft = ""
                    }
                }
                .buttonStyle(SecondaryButton())
            }

            if showingAddName {
                HStack(spacing: Theme.Space.s8) {
                    TextField("Favorite call-name (e.g. Atlas, Nova)", text: $newNameDraft)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addDefaultName)

                    SettingsSegmentedControl(
                        selection: $newSexDraft,
                        options: [("female", "Female"), ("male", "Male")],
                        accessibilityLabel: "Voice style"
                    )
                    .frame(width: 148)

                    Button("Save", action: addDefaultName)
                        .buttonStyle(PrimaryButton())
                        .disabled(newNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                .padding(.vertical, 10)
            }

            // Every agent that ever joined is here, so only the rows on screen are built.
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(savedSeats) { seat in
                    if editingSeatID == seat.id {
                        HStack(spacing: Theme.Space.s8) {
                            TextField("Agent call-name", text: $editingSeatName)
                                .textFieldStyle(.roundedBorder)
                                .onSubmit { commitSeatRename(seat.id) }
                            Button("Save") { commitSeatRename(seat.id) }
                                .buttonStyle(PrimaryButton())
                                .disabled(editingSeatName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                            Button("Cancel") { editingSeatID = nil }
                                .buttonStyle(SecondaryButton())
                        }
                        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                        .padding(.vertical, 9)
                    } else {
                        SettingsRow(
                            title: seat.name,
                            subtitle: seatVoiceSummary(seat.voice)
                        ) {
                            Button("Rename") {
                                editingSeatID = seat.id
                                editingSeatName = seat.name
                            }
                            .buttonStyle(SecondaryButton())
                        }
                    }
                }
            }

            if !defaultNames.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Your favorites")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                        .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
                        .padding(.top, 8)

                    ForEach(defaultNames) { item in
                        SettingsRow(
                            title: item.name,
                            subtitle: item.sex == "male" ? "Male voice" : "Female voice"
                        ) {
                            ScreenLookTactileButton(
                                symbol: "trash",
                                variant: .destructive,
                                tooltip: "Remove \(item.name)"
                            ) {
                                defaultNames.removeAll { $0.id == item.id }
                                AgentSeatNamesStore.saveDefaultNames(defaultNames)
                            }
                        }
                    }
                }
            }
        }
        .refreshesWhenSeen {
            let actors = AppState.shared.actors
            (defaultNames, savedSeats) = await Task.detached {
                (AgentSeatNamesStore.loadDefaultNames(), AgentSeatNamesStore.loadSavedSeats(and: actors))
            }.value
        }
    }

    private func addDefaultName() {
        let clean = newNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }
        defaultNames.append(.init(name: clean, sex: newSexDraft))
        AgentSeatNamesStore.saveDefaultNames(defaultNames)
        newNameDraft = ""
        withAnimation(Theme.Motion.snappy) { showingAddName = false }
    }

    private func commitSeatRename(_ id: String) {
        let trimmed = editingSeatName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        AgentSeatNamesStore.renameSavedSeat(id: id, to: trimmed)
        if let idx = savedSeats.firstIndex(where: { $0.id == id }) {
            savedSeats[idx].name = trimmed
        }
        editingSeatID = nil
    }

    private func seatVoiceSummary(_ voice: String) -> String {
        if voice.isEmpty { return "Saved agent" }
        let clean = voice
            .replacingOccurrences(of: "record:voice:", with: "")
            .replacingOccurrences(of: "kokoro-", with: "")
        return "Saved · voice \(clean)"
    }
}
