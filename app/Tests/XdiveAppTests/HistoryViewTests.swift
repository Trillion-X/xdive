import AppKit
import Foundation
import SwiftUI
import Testing
@testable import XdiveApp

@Test func historyDetailIgnoresASelectionHiddenBySearch() {
    let date = Date(timeIntervalSince1970: 0)
    let unrelated = TaskRecord(id: "1", title: "Shopping", state: "done", started: date, mode: "dryRun")
    let matching = TaskRecord(id: "2", title: "Draft notes", state: "done", started: date, mode: "dryRun")

    #expect(HistoryView.detailTask(from: [unrelated, matching], matching: "NOTES", selection: unrelated.id)?.id == matching.id)
    #expect(HistoryView.detailTask(from: [unrelated], matching: "notes", selection: unrelated.id) == nil)
    #expect(HistoryView.detailTask(from: [unrelated, matching], matching: "", selection: unrelated.id)?.id == unrelated.id)
}

@Test func historySearchIgnoresLeadingAndTrailingWhitespace() {
    let date = Date(timeIntervalSince1970: 0)
    let unrelated = TaskRecord(id: "1", title: "Shopping", state: "done", started: date, mode: "dryRun")
    let matching = TaskRecord(id: "2", title: "Draft notes", state: "done", started: date, mode: "dryRun")
    let tasks = [unrelated, matching]

    #expect(HistoryView.filter(tasks, matching: "  draft notes\n") == [matching])
    #expect(HistoryView.detailTask(from: tasks, matching: "\t \n", selection: unrelated.id)?.id == unrelated.id)
    #expect(HistoryView.filter(tasks, matching: "draft  notes").isEmpty)
}

@Test func historyStoreLoadsCanonicalXdivePathAndMergesLegacyFallback() throws {
    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("xdive-history-store-test-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    let primaryURL = tempDir.appendingPathComponent("xdive/history.json")
    let legacyURL = tempDir.appendingPathComponent("Freefall/history.json")
    try FileManager.default.createDirectory(at: primaryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: legacyURL.deletingLastPathComponent(), withIntermediateDirectories: true)

    let older = TaskRecord(id: "t-old", title: "Legacy task", state: "done", started: Date(timeIntervalSince1970: 1000), mode: "background")
    let shared = TaskRecord(id: "t-shared", title: "Shared task", state: "done", started: Date(timeIntervalSince1970: 2000), mode: "background")
    let newer = TaskRecord(id: "t-new", title: "Recent xdive task", state: "done", started: Date(timeIntervalSince1970: 3000), mode: "background")

    let enc = JSONEncoder()
    try enc.encode([newer, shared]).write(to: primaryURL)
    try enc.encode([shared, older]).write(to: legacyURL)

    let loaded = HistoryStore.load(from: primaryURL, legacy: legacyURL)
    #expect(loaded.map(\.id) == ["t-new", "t-shared", "t-old"])

    // Canonical URL always targets Application Support/xdive/history.json
    #expect(HistoryStore.url.path.hasSuffix("/Application Support/xdive/history.json"))
}

@MainActor
@Test func settingsHistoryPaneRendersPopulatedAndEmptyStatesInLightAndDarkMode() throws {
    _ = NSApplication.shared
    let suite = "ai.xdive.tests.settings-history-pane.\(UUID().uuidString)"
    let store = try #require(UserDefaults(suiteName: suite))
    store.removePersistentDomain(forName: suite)
    defer { store.removePersistentDomain(forName: suite) }

    let state = AppState(store: store)
    state.keyIsSaved = { _ in true }

    for populated in [false, true] {
        state.tasks = populated
            ? [
                TaskRecord(id: "h1", title: "Search for Jev", state: "done", started: Date(), ended: Date().addingTimeInterval(4.2), mode: "background"),
                TaskRecord(id: "h2", title: "Rename Q4 deck", state: "done", started: Date().addingTimeInterval(-90000), ended: Date().addingTimeInterval(-89990), mode: "dry-run"),
            ]
            : []

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let view = SettingsHistoryPane(state: state)
                .frame(width: 580, height: 500)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            let cg = try #require(renderer.cgImage, "SettingsHistoryPane failed to render (populated=\(populated), \(scheme))")
            #expect(cg.width >= 500 && cg.height >= 400)
        }
    }
}

@Test func historyHumanStepLabelNeverExposesRawCoordinateCommands() {
    let rawCoord = Step(id: "s1", line: "click 852 116", text: "click 852 116", status: .done)
    #expect(HistoryView.humanStepLabel(for: rawCoord) == "Clicked on screen")

    let clean = Step(id: "s2", line: "click 852 116", text: "Pressed Search", status: .done)
    #expect(HistoryView.humanStepLabel(for: clean) == "Pressed Search")

    let empty = Step(id: "s3", line: "move 400 200", text: "", status: .done)
    #expect(HistoryView.humanStepLabel(for: empty) == "Moved the pointer")
}

@Test func settingsModelChoicesProvideSelectableDropdownForEveryProvider() {
    let openAI = SettingsView.modelChoices(for: "OpenAI", currentModel: "gpt-6-luna")
    #expect(openAI.contains("gpt-6-luna"))
    #expect(openAI.count >= 3)

    let customPreserved = SettingsView.modelChoices(for: "Anthropic", currentModel: "my-custom-claude")
    #expect(customPreserved.contains("my-custom-claude"))
}

@Test func historyFailureExplanationAndMetaArePlainAndActionable() {
    let now = Date()
    let failed = TaskRecord(
        id: "f1",
        title: "Mm-hmm.",
        state: "stopped",
        started: now,
        ended: now.addingTimeInterval(5.0),
        mode: "background",
        notes: ["Task failed: no frames captured (Screen Recording permission? The Mac app also holds frames while Accessibility is off or a focused password field cannot be hidden)"]
    )
    #expect(HistoryView.meta(failed, waited: 0).contains("No steps ran"))
    #expect(!HistoryView.meta(failed, waited: 0).contains("0 actions"))

    let srOff = HistoryView.failureExplanation(for: failed, screenRecordingGranted: false, accessibilityGranted: true)
    #expect(srOff?.settingsPane == "Privacy_ScreenCapture")
    #expect(srOff?.reason.contains("Screen Recording") == true)

    let axOff = HistoryView.failureExplanation(for: failed, screenRecordingGranted: true, accessibilityGranted: false)
    #expect(axOff?.settingsPane == "Privacy_Accessibility")
    #expect(axOff?.reason.contains("Accessibility") == true)

    let bothOn = HistoryView.failureExplanation(for: failed, screenRecordingGranted: true, accessibilityGranted: true)
    #expect(bothOn?.settingsPane == nil)
    #expect(bothOn?.reason.contains("timed out") == true)
}

@Test func settingsPlainEnglishCopyContainsNoInternalJargon() {
    let screenLookSummary = SettingsHelpCatalog.screenLook.summary ?? ""
    let memorySummary = SettingsHelpCatalog.longHorizonMemory.summary ?? ""
    #expect(!screenLookSummary.isEmpty)
    #expect(!screenLookSummary.contains("DATA tokens"))
    #expect(!screenLookSummary.contains("Trillion Screen Look"))
    #expect(!SettingsHelpCatalog.longHorizonMemory.title.contains("FTS5"))
    #expect(!SettingsHelpCatalog.longHorizonMemory.title.contains("3-tier"))
    #expect(!memorySummary.isEmpty)
    #expect(!memorySummary.contains("FTS5"))
    #expect(!memorySummary.contains("hot ring"))
}
