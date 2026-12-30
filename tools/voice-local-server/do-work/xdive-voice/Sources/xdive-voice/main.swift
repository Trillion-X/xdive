// The voice inside xdive.app, for a Mac with no voice server of its own.
//
//   xdive-voice install --models DIR              download the voice and get it ready; prints `progress 0.42`
//   xdive-voice serve --models DIR [--port 8179]  answer on 127.0.0.1 like ../serve.mjs does
//   xdive-voice voices                            the voices it has, as JSON
//
// The service (crates/xdive-service/src/voice/own_voice.rs) runs it and holds its stdin: when that closes, it ends.
// XDIVE_VOICE_PLAYBACK=mute keeps the timing of every line and makes no sound.

import FluidAudio
import Foundation

let arguments = CommandLine.arguments
func option(_ name: String) -> String? {
    arguments.firstIndex(of: name).flatMap { $0 + 1 < arguments.count ? arguments[$0 + 1] : nil }
}
func fail(_ why: String) -> Never {
    FileHandle.standardError.write(Data((why + "\n").utf8))
    exit(1)
}
func endWithOwner() {
    Thread.detachNewThread {
        while !FileHandle.standardInput.availableData.isEmpty {}
        exit(0)
    }
}

let command = arguments.count > 1 ? arguments[1] : ""
if command == "voices" {
    print(String(decoding: try JSONSerialization.data(withJSONObject: Voices.json, options: [.sortedKeys]), as: UTF8.self))
    exit(0)
}
guard ["install", "serve"].contains(command), let models = option("--models") else {
    fail("usage: xdive-voice install --models DIR | serve --models DIR [--port 8179] | voices")
}
guard #available(macOS 15, *) else { fail("Speaking needs macOS 15 or newer.") }

let folder = URL(fileURLWithPath: models, isDirectory: true)
// The folded generator is quicker but needs 700 MB more and half a minute for its first line.
let kokoro = KokoroAneManager(defaultVoice: Voices.standard, directory: folder, version: .v3, foldedGenerator: false)
endWithOwner()

if command == "install" {
    /// The size of everything the voice keeps on disk, for the progress shown.
    let whole = 253_000_000.0
    let progress = Task {
        while !Task.isCancelled {
            let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            let sizes = files?.allObjects.compactMap { try? ($0 as? URL)?.resourceValues(forKeys: [.fileSizeKey]).fileSize }
            print(String(format: "progress %.2f", min(0.99, Double(sizes?.reduce(0, +) ?? 0) / whole)))
            fflush(stdout)
            try? await Task.sleep(for: .milliseconds(500))
        }
    }
    do {
        try await kokoro.initialize(preloadVoices: Set(Voices.all))
        // The first line is slow on a new Mac, so it is made here.
        _ = try await kokoro.synthesize(text: "Hello.")
    } catch {
        fail("\(error)")
    }
    progress.cancel()
    exit(0)
}

do {
    try await kokoro.initialize()
    let speaker = Speaker(kokoro: kokoro, muted: ProcessInfo.processInfo.environment["XDIVE_VOICE_PLAYBACK"] == "mute")
    try await serve(port: UInt16(option("--port") ?? "8179") ?? 8179, speaker: speaker)
} catch {
    fail("\(error)")
}
