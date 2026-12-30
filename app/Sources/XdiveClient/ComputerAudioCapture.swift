import AppKit
import CaptureTheScreen
import Combine
import os
import Foundation
import ScreenCaptureKit

/// The call receives only complete PCM frames. Stop and permission loss invalidate the whole stream,
/// including a late macOS start. No audio is written to a file or passed to the AI session.
@MainActor protocol ComputerAudioCapturing: AnyObject {
    var hasConsent: Bool { get }
    func start(samples: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable () -> Void) async throws
    func stop(reportDelay: @escaping @MainActor (Bool) -> Void)
}

@MainActor final class ComputerAudioCapture: ComputerAudioCapturing {
    nonisolated static let channel = "xdive-computer-pcm24-v1"
    nonisolated static let format = SystemAudioFormat(sampleRate: 24_000, channels: 1, chunkDurationMs: 20)
    static let config = MacCaptureConfig(mode: .audioOnly, excludesCurrentProcessAudio: true,
                                         audioFormat: format, requestPermissionIfNeeded: true)
    var hasConsent: Bool { ScreenConsent.isGiven }
    private let capture: MacCaptureSession
    private var starting = false
    private var stopping = false
    private var launches: AnyCancellable?
    private var refreshing: Task<Void, Never>?

    init(session: MacCaptureSession) { capture = session }

    init(excluding hidden: ScreenKeepOutInputs) {
        let exclusions = OSAllocatedUnfairLock(initialState: hidden)
        capture = MacCaptureSession(config: Self.config, audioApplications: { content in
            let apps = content.applications.map {
                ScreenKeepOutApp(processID: $0.processID, bundleID: $0.bundleIdentifier, name: $0.applicationName)
            }
            let windows = content.windows.compactMap { window -> ScreenKeepOutWindow? in
                guard let owner = window.owningApplication else { return nil }
                return .init(windowID: window.windowID, processID: owner.processID, title: "")
            }
            return exclusions.withLock { hidden in
                Self.allowed(apps, windows, &hidden, ownPID: ProcessInfo.processInfo.processIdentifier)
            }
        }, consentCheck: {
            ScreenConsent.isGiven && !["swiftpm-testing-helper", "xctest"].contains(ProcessInfo.processInfo.processName)
        })
    }

    nonisolated static func allowed(_ apps: [ScreenKeepOutApp], _ windows: [ScreenKeepOutWindow],
                                    _ hidden: inout ScreenKeepOutInputs, ownPID: Int32) -> Set<Int32> {
        // Audio belongs to a process, so keeping one window out silences its entire application.
        let owners = Set(windows.filter { hidden.windowIDs.contains($0.windowID) }.map(\.processID))
        // Keep the bundle excluded even after the original hidden window closes.
        hidden.bundleIDs.formUnion(apps.filter { owners.contains($0.processID) }.compactMap(\.bundleID))
        let known = apps.filter { app in
            guard app.processID != ownPID, let id = app.bundleID, !id.isEmpty, !owners.contains(app.processID),
                  !PasswordManagers.isOne(id: id) else { return false }
            let name = app.name.lowercased()
            return name != "xdive-voice" && name != "coreaudio_player" && !name.hasPrefix("coreaudio-player")
        }
        return Set(ScreenKeepOut.picture(apps: known, windows: windows, keptOut: hidden, ownProcessID: ownPID).shownProcessIDs)
    }

    func start(samples: @escaping @Sendable (Data) -> Void, ended: @escaping @Sendable () -> Void) async throws {
        guard !stopping else { throw CancellationError() }
        starting = true
        defer { starting = false }
        capture.onAudioChunk = { chunk in
            guard ScreenConsent.isGiven else { ended(); return }
            if chunk.pcm16LE.count == Self.format.bytesPerChunk { samples(chunk.pcm16LE) }
        }
        capture.onStopped = { _ in ended() }
        // Observe before the initial snapshot so launches during the permission prompt
        // are covered too. One consumer serializes updates and coalesces launch bursts.
        let (changes, signal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        launches = NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didLaunchApplicationNotification)
            .sink { _ in signal.yield(()) }
        try await capture.start()
        guard !stopping else { throw CancellationError() }
        refreshing = Task { [capture] in
            for await _ in changes {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    try await capture.refreshAudioApplications()
                } catch {
                    if !Task.isCancelled { ended() }
                    return
                }
            }
        }
    }

    func stop(reportDelay: @escaping @MainActor (Bool) -> Void) {
        guard !stopping else { return }
        stopping = true
        launches = nil
        refreshing?.cancel()
        refreshing = nil
        capture.onAudioChunk = nil
        capture.onStopped = nil
        Task { [self] in
            await Self.shutDown(reportDelay: reportDelay) {
                await capture.stop()
                // start() may still be scheduled, before it entered the session's run table.
                return !starting && capture.isSettled
            }
        }
    }

    /// Keep ownership even if macOS rejects stopCapture. No samples can leave during retries.
    static func shutDown(reportDelay: @MainActor (Bool) -> Void, retry: Duration = .milliseconds(250),
                         attempt: () async -> Bool) async {
        var attempts = 0
        while await !attempt() {
            attempts += 1
            if attempts == 2 { reportDelay(true) }
            try? await Task.sleep(for: attempts < 4 ? retry : .seconds(3))
        }
        reportDelay(false)
    }
}

/// One unidirectional ordered channel per share. Each frame fits in a single packet. Retransmission
/// would make a friend's sound drift behind the screen. A busy receiver drops excess work as well.
final class ComputerAudioPlayback {
    private let player = VoicePlayer()
    private var queued = 0
    func play(_ pcm: Data) {
        guard queued < 6 else { return }
        queued += 1
        player.play(pcm) { [weak self] in
            DispatchQueue.main.async { self?.queued -= 1 }
        }
    }
    func stop() { player.stop() }
}
