import AVFoundation
import Foundation
import Testing
@testable import XdiveClient

private final class Meter: @unchecked Sendable {
    let lock = NSLock(); let t0 = CACurrentMediaTime(); var rows: [(Double, Double)] = []
    func add(_ l: Double) { lock.lock(); rows.append((CACurrentMediaTime() - t0, l)); lock.unlock() }
    var now: Double { CACurrentMediaTime() - t0 }
    func since(_ from: Double) -> [(Double, Double)] {
        lock.lock(); defer { lock.unlock() }
        return rows.filter { $0.0 >= from }.map { ($0.0 - from, $0.1) }
    }
    func line(_ name: String, _ from: Double) {
        let rows = since(from)
        var gap = 0.0; for i in rows.indices.dropFirst() { gap = max(gap, rows[i].0 - rows[i-1].0) }
        let ls = rows.map(\.1)
        print("MIC \(name): first=\(rows.first.map { String(format: "%.2f", $0.0) } ?? "never") last=\(String(format: "%.2f", rows.last?.0 ?? -1)) n=\(rows.count) maxGap=\(String(format: "%.2f", gap)) level min/avg/max=\(String(format: "%.2f/%.2f/%.2f", ls.min() ?? 0, ls.reduce(0,+)/Double(max(1,ls.count)), ls.max() ?? 0))")
    }
}
/// Opens this Mac's real microphone (loudness and timing only, nothing is kept). Off unless asked for:
/// `XDIVE_REAL_MIC=1 swift test --filter realMicrophone`.
@Test(.enabled(if: ProcessInfo.processInfo.environment["XDIVE_REAL_MIC"] == "1"), .serialized)
func realMicrophoneHearsAtOnceAndKeepsHearing() async throws {
    try #require(AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    // Live: heard within a second, no long gap at the handover, then voice processing carries on.
    let mic = MicStreamer(), live = Meter()
    mic.onLevel = { live.add($0) }
    for round in 1...3 {
        let from = live.now
        mic.startAsync { _ in print("MIC live\(round): opened \(String(format: "%.2f", live.now - from)) \(mic.vqeBackend)") }
        try await Task.sleep(for: .seconds(5))
        let rows = live.since(from)
        live.line("live\(round)", from)
        #expect((rows.first?.0 ?? 99) < 1.0, "heard within a second")
        #expect((rows.last?.0 ?? 0) > 4.7, "still hearing")
        // Round 3 comes while macOS still closes the last microphone, which it finishes first (about 1.6 s).
        #expect(zip(rows, rows.dropFirst()).allSatisfy { $1.0 - $0.0 < (round == 3 ? 2.5 : 1.0) }, "no long gap")
        #expect(mic.vqeBackend == VoiceProcessingPolicy.vpioBackend)
        mic.stopAsync()
        try await Task.sleep(for: .seconds([1.5, 0.3, 1.5][round - 1]))  // 0.3: off and on again while it closes
    }
    // Push to talk into Live: the stop and start arrive together and the open microphone stays.
    let from = live.now
    mic.startAsync { _ in }
    try await Task.sleep(for: .seconds(4))
    mic.stopAsync()
    mic.startAsync { _ in }
    try await Task.sleep(for: .seconds(3))
    live.line("handover", from)
    let heard = live.since(from)
    #expect((heard.first?.0 ?? 99) < 1.0 && (heard.last?.0 ?? 0) > 6.7)
    #expect(zip(heard, heard.dropFirst()).allSatisfy { $1.0 - $0.0 < 1.0 }, "the handover drops nothing")
    mic.stopAsync()
    try await Task.sleep(for: .seconds(1.5))
    let after = live.now
    try await Task.sleep(for: .seconds(1))
    #expect(live.since(after).isEmpty, "off means off")
}
