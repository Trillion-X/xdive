import AVFoundation
import Foundation

/// The person shares a local movie or recording by key. Resolve the key on
/// the owner's socket only. A stop invalidates pending lookups and seeks.
@MainActor final class CallExcerpt {
    private var generation = UUID()
    private(set) var player: AVPlayer?
    private var observer: NSObjectProtocol?

    func stop() {
        generation = UUID()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
    }

    func play(_ event: [String: Any], in state: AppState) {
        stop()
        guard let revision = event["revision"] as? Int, revision == state.call.revision,
              let key = event["asset"] as? String, let start = event["start_ms"] as? Int,
              let length = event["duration_ms"] as? Int, (1...10000).contains(length),
              (0...86400000).contains(start) else { return }
        let expected = generation
        Task { @MainActor [weak self] in
            guard let path = await state.askService(["op":"call", "action":"asset", "asset":key, "revision":revision])?["path"] as? String,
                  path.hasPrefix("/"), let self, generation == expected, state.call.revision == revision else { return }
            let item = AVPlayerItem(url: URL(fileURLWithPath: path))
            item.forwardPlaybackEndTime = CMTime(value: Int64(start + length), timescale: 1000)
            let output = AVPlayer(playerItem: item)
            output.volume = state.liveVoice ? Float(state.voiceVolume) : 0
            player = output
            let at = CMTime(value: Int64(start), timescale: 1000)
            guard await output.seek(to: at, toleranceBefore: .zero, toleranceAfter: .zero),
                  generation == expected, state.call.revision == revision else { return }
            observer = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
                Task { @MainActor in if self?.generation == expected { self?.stop() } }
            }
            output.play()
        }
    }
}
