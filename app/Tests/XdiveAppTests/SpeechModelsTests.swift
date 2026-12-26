import Combine
import Foundation
import XdiveCore
import Testing
@testable import XdiveApp

/// The installer in Settings, driven by a fake
/// `speech-model` tool that prints fixed lines. No brain, no model, no download.
@MainActor
@Suite(.serialized) struct SpeechModelsTests {
    let dir: URL

    init() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ffspeech-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    /// A tool that answers `speech-model status|install <id>` with `script`.
    func models(_ script: String) throws -> SpeechModels {
        let tool = dir.appendingPathComponent("tool").path
        try ("#!/bin/sh\n" + script + "\n").write(toFile: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool)
        let m = SpeechModels()
        m.tool = { (tool, $0) }
        return m
    }

    func wait(_ m: SpeechModels, until done: @escaping () -> Bool) async {
        for _ in 0..<500 where !done() { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    @Test func installReportsProgressAndHandsBackTheReadyModel() async throws {
        let m = try models("""
        case "$2" in
          status) echo "parakeet:v3 missing";;
          install) echo "progress 0.5"; sleep 0.2; echo "progress 1"; echo ready;;
        esac
        """)
        m.refresh()
        await wait(m) { m.state("parakeet:v3") == .missing }
        #expect(m.state("parakeet:v3") == .missing)
        var picked: String?
        // The status run may still be finishing: one tool at a time, so retry until it is accepted.
        for _ in 0..<250 where m.working == nil && picked == nil {
            m.install("parakeet:v3") { picked = "parakeet:v3" }
            if m.working == nil { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        #expect(m.working == "parakeet:v3" || picked == "parakeet:v3")
        await wait(m) { picked != nil }
        #expect(picked == "parakeet:v3")
        #expect(m.state("parakeet:v3") == .ready)
        #expect(m.working == nil)
    }

    @Test func aRejectedHashIsShownAndNothingIsSelected() async throws {
        let m = try models(#"echo "progress 0.9"; echo "error The downloaded file vocab.txt is not the expected one. Try again."; exit 1"#)
        var picked = false
        m.install("parakeet:v3") { picked = true }
        await wait(m) { m.working == nil }
        #expect(!picked)
        #expect(m.state("parakeet:v3") == .failed("The downloaded file vocab.txt is not the expected one. Try again."))
    }

    @Test func cancelStopsTheToolAndTheModelIsMissing() async throws {
        let m = try models(#"echo "progress 0.1"; exec sleep 30"#)
        var picked = false
        m.install("parakeet:v3") { picked = true }
        await wait(m) { m.state("parakeet:v3") == .downloading(0.1) }
        m.cancel()
        #expect(m.working == nil)
        #expect(m.state("parakeet:v3") == .missing)
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(!picked)
        #expect(m.state("parakeet:v3") == .missing)
    }

    /// A Mac that has neither: its voice is 176 MB and what hears them 700, and the first try at that breaks off.
    private static let newMac = """
    D=$(dirname "$0"); echo "$2 $4" >> "$D/asked"
    case "$2 $4" in
      "status ") echo "parakeet:v3 missing"; [ -f "$D/voice" ] && V=0 || V=176000000; [ -f "$D/ears" ] && E=0 || E=700000000
        echo "parakeet:v3:speech to text $E"; echo "parakeet:v3:speaking $V";;
      "install speaking") echo "progress 0.5"; touch "$D/voice"; echo ready;;
      "install speech to text") if [ -f "$D/broke" ]; then echo "progress 0.50"; touch "$D/ears"; echo ready
        else touch "$D/broke"; echo "progress 0.25"; echo "error The download stopped. Check your connection."; exit 1; fi;;
    esac
    """
    private var asked: [String] {
        ((try? String(contentsOf: dir.appendingPathComponent("asked"), encoding: .utf8)) ?? "").split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Nobody had picked a model in Settings, so nothing on a new Mac heard them, for good.
    @Test func whatHearsThemComesByItselfAndGoesOnWhenItBreaksOff() async throws {
        let m = try models(Self.newMac)
        m.internet = { tell in DispatchQueue.main.async { tell(.there) }; return NSObject() }
        m.triesAgainAfter = 0.05
        m.bring()
        try? await Task.sleep(nanoseconds: 200_000_000)
        #expect(asked.isEmpty && m.soon == nil, "a test, or anybody else who isn't the app, fetches nothing")

        m.mayFetch = true
        var lines: [String?] = []
        let hears = m.$soon.dropFirst().removeDuplicates().sink { lines.append($0) }
        defer { hears.cancel() }
        m.bring()
        await wait(m) { lines.count > 1 && lines.last == .some(nil) }
        #expect(lines == ["Getting ready to hear you: 88 of 876 MB. Or type…", "Getting ready to hear you: 351 of 876 MB. Or type…",
                          "The download stopped. Check your connection.", "Getting ready to hear you: 526 of 876 MB. Or type…", nil], "never a step back")
        #expect(asked == ["status", "install speaking", "status", "install speech to text", "status", "install speech to text", "status"], "the voice first")
        #expect(m.toCome[SpeechModels.voice] == 0)
    }

    @Test func aVoiceThatWontComeNeverKeepsThemFromBeingHeard() async throws {
        let m = try models(Self.newMac.replacingOccurrences(of: #"touch "$D/voice"; echo ready"#, with: #"echo "error The voice could not be downloaded."; exit 1"#))
        m.internet = { tell in DispatchQueue.main.async { tell(.there) }; return NSObject() }
        m.triesAgainAfter = 0.05
        m.mayFetch = true
        m.bring()
        await wait(m) { m.toCome[SpeechModels.ears] == 0 && m.soon == nil }
        #expect(m.toCome[SpeechModels.ears] == 0 && m.soon == nil)
        #expect(asked.filter { $0 != "status" }.prefix(4) == ["install speaking", "install speech to text", "install speaking", "install speech to text"])
    }

    @Test func whatCameWholeAndIsWrongIsNotFetchedAgainAndAgain() async throws {
        let m = try models(Self.newMac.replacingOccurrences(of: #"touch "$D/broke"; echo "progress 0.25"; echo "error The download stopped. Check your connection.""#,
                                                            with: #"echo "progress 1.00"; echo "error It is not the expected one.""#))
        m.internet = { tell in DispatchQueue.main.async { tell(.there) }; return NSObject() }
        m.triesAgainAfter = 0.05
        m.mayFetch = true
        let fetched = { asked.filter { $0 == "install speech to text" }.count }
        for times in 1...2 {
            m.bring()  // they open the microphone
            await wait(m) { fetched() == times && m.soon == "It is not the expected one." }
            try? await Task.sleep(nanoseconds: 400_000_000)
            #expect(fetched() == times && m.soon == "It is not the expected one.")
        }
    }

    @Test func aPhonesInternetIsNotUsedUpForIt() async throws {
        let m = try models(Self.newMac.replacingOccurrences(of: #"touch "$D/voice"; echo ready"#, with: "exec sleep 30"))
        var tell: (Internet.Way) -> Void = { _ in }
        m.internet = { tell = $0; return NSObject() }
        m.mayFetch = true
        m.bring()
        for (way, line) in [(Internet.Way.somebodysPhone, "To hear you, xDive needs Wi-Fi once. Or type…"), (.gone, "No internet, so nobody can hear you yet…")] {
            tell(way)
            await wait(m) { m.soon == line }
            #expect(m.soon == line && !asked.contains("install speaking"))
        }
        tell(.there)
        await wait(m) { m.soon == "Getting ready to hear you: 88 of 876 MB. Or type…" }
        #expect(m.soon == "Getting ready to hear you: 88 of 876 MB. Or type…")
        // They leave the house with it.
        tell(.somebodysPhone)
        await wait(m) { m.soon?.contains("Wi-Fi") == true }
        #expect(m.soon == "To hear you, xDive needs Wi-Fi once. Or type…" && asked.filter { $0 == "install speaking" }.count == 1)
        // And once more, just before it begins: there's nobody to stop yet, so it's stopped at its first word.
        let tool = m.tool
        m.tool = { if $0.contains("install") { tell(.gone) }; return try tool($0) }
        tell(.there)
        await wait(m) { m.soon?.contains("No internet") == true }
        #expect(m.soon == "No internet, so nobody can hear you yet…" && asked.filter { $0 == "install speaking" }.count == 2)
    }
}
