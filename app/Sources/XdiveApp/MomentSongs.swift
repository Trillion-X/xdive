import MomentMaker
import MomentStage
import ScreenLookMacChrome
import SwiftUI

/// One of the 45 looping songs shipped with `play-moments`.
struct MomentSong: Identifiable, Equatable {
    var id: String
    var name: String
    var words: String
    var file: URL
    var startsMs: Double
    var ms: Double?
}

/// Plays any of the 45 songs on demand (play, next, stop, loudness). When idle it holds no timer, process, or audio node.
@MainActor final class MomentSongPlayer: ObservableObject {
    /// Dedicated sound id in `HeldSounds`, distinct from previews (-1) and positive stage pieces.
    static let pieceID = -2

    @Published private(set) var current: MomentSong?
    @Published var loudness: Double = 0.6 {
        didSet {
            let clamped = min(1, max(0, loudness))
            if clamped != loudness { loudness = clamped; return }
            if current != nil { sounds.setLoud(Self.pieceID, loud: clamped) }
        }
    }

    var isPlaying: Bool { current != nil }

    private let loadSongs: () -> [MomentSong]
    private let sounds: any MomentSounds
    private let levelSounds: () -> Void
    private let mayPlay: () -> Bool
    private let onChanged: () -> Void
    private var cachedSongs: [MomentSong]?

    /// All shipped songs, loaded lazily the first time the Songs UI or player is used.
    var songs: [MomentSong] {
        if let cachedSongs { return cachedSongs }
        let loaded = loadSongs()
        cachedSongs = loaded
        return loaded
    }

    init(
        sounds: any MomentSounds,
        levelSounds: @escaping () -> Void = {},
        mayPlay: @escaping () -> Bool = { true },
        onChanged: @escaping () -> Void = {},
        loadSongs: @escaping () -> [MomentSong]
    ) {
        self.sounds = sounds
        self.levelSounds = levelSounds
        self.mayPlay = mayPlay
        self.onChanged = onChanged
        self.loadSongs = loadSongs
    }

    /// Builds the ordered list of all shipped songs from `play-moments` rows and tables.
    static func catalog(rows: [String: Any], tables: MomentTables?) -> [MomentSong] {
        guard let table = rows["songs"] as? [String: [String: Any]], let tables else { return [] }
        return table.keys.sorted().compactMap { id -> MomentSong? in
            guard let sound = tables.sound("song:\(id)") else { return nil }
            let row = table[id] ?? [:]
            let words = row["words"] as? String ?? ""
            let ms = (row["ms"] as? NSNumber)?.doubleValue ?? 0
            let name = id.replacingOccurrences(of: "-", with: " ").capitalized
            return MomentSong(id: id, name: name, words: words, file: sound.file, startsMs: sound.startsMs, ms: ms)
        }
    }

    /// Starts the current song (or the first song) if idle; stops if already playing.
    func togglePlay() {
        if isPlaying {
            stop()
        } else if let first = current ?? songs.first {
            play(first)
        }
    }

    /// Plays a specific song in a gapless loop.
    @discardableResult
    func play(_ song: MomentSong) -> Bool {
        guard mayPlay() else { return false }
        levelSounds()
        guard sounds.hold(Self.pieceID, file: song.file, from: song.startsMs, to: nil, back: 0, loud: loudness, speed: 1, loops: true, round: song.ms) else {
            return false
        }
        current = song
        onChanged()
        return true
    }

    /// Advances to the next song in the catalog (wrapping around) and plays it.
    @discardableResult
    func next() -> MomentSong? {
        let all = songs
        guard !all.isEmpty else { return nil }
        let nextIndex: Int
        if let current, let idx = all.firstIndex(of: current) {
            nextIndex = (idx + 1) % all.count
        } else {
            nextIndex = 0
        }
        let chosen = all[nextIndex]
        return play(chosen) ? chosen : nil
    }

    /// Stops any playing song at once. Safe to call when already idle.
    func stop() {
        guard current != nil else { return }
        sounds.letGo(Self.pieceID)
        current = nil
        onChanged()
    }
}

/// Compact songs bar inside the place for fun: play, next, stop, loudness, and an expandable list of all 45 songs.
struct MomentSongsBar: View {
    @ObservedObject var player: MomentSongPlayer
    @Binding var listOpen: Bool

    var body: some View {
        let ink = Color.primary
        let ink2 = Color.secondary
        let ink3 = Color.secondary.opacity(0.82)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                IconButton(
                    name: player.isPlaying ? "Stop song" : "Play song",
                    symbol: player.isPlaying ? "stop.fill" : "play.fill",
                    variant: .subtle
                ) {
                    player.togglePlay()
                }
                IconButton(name: "Next song", symbol: "forward.fill", variant: .subtle) {
                    _ = player.next()
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(player.current?.name ?? "Songs (\(player.songs.count))")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(ink)
                        .lineLimit(1)
                    Text(player.current?.words ?? "Play a looping song while you work or play")
                        .font(.system(size: 11))
                        .foregroundStyle(ink3)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                HStack(spacing: 4) {
                    Image(systemName: player.loudness <= 0.01 ? "speaker.slash" : "speaker.wave.2")
                        .font(.system(size: 11))
                        .foregroundStyle(ink2)
                    Slider(value: $player.loudness, in: 0...1)
                        .frame(width: 68)
                        .controlSize(.mini)
                        .accessibilityLabel("Song loudness")
                }

                IconButton(
                    name: listOpen ? "Hide songs" : "All songs",
                    symbol: listOpen ? "chevron.up" : "music.note.list",
                    variant: .subtle
                ) {
                    listOpen.toggle()
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background { BorderlessTonalGlassWell(cornerRadius: 12) }

            if listOpen {
                ScrollView(.vertical) {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(player.songs) { song in
                            let isCurrent = player.current?.id == song.id
                            Button {
                                if isCurrent { player.stop() } else { _ = player.play(song) }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: isCurrent ? "stop.circle.fill" : "play.circle")
                                        .font(.system(size: 12))
                                        .foregroundStyle(isCurrent ? ink : ink2)
                                    Text(song.name)
                                        .font(.system(size: 12, weight: isCurrent ? .semibold : .medium))
                                        .foregroundStyle(ink)
                                    Text(song.words)
                                        .font(.system(size: 11))
                                        .foregroundStyle(ink3)
                                        .lineLimit(1)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(TactilePressStyle())
                        }
                    }
                    .padding(4)
                }
                .frame(maxHeight: 168)
                .background { BorderlessTonalGlassWell(cornerRadius: 12) }
            }
        }
    }
}
