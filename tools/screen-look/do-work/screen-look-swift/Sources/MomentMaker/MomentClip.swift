import Foundation
import ScreenLookMacChrome

/// A clip is a moment like any other: a video of their own, and which part of it. What the maker needs for that one.

/// The file behind a video or a sound, and how loud this app plays moments, from 0 to 1.
public struct MomentPart: Sendable {
    public var file: URL
    public var loud: Float

    public init(file: URL, loud: Float = 1) {
        self.file = file
        self.loud = loud
    }
}

public extension MomentValue {
    /// `video:…` when the moment is one video and nothing else: one step, and it plays that. Its strip is open by itself,
    /// and saving it saves the video.
    var oneVideo: String? {
        let steps = self["do"].list
        guard steps.count == 1, let play = steps[0]["play"].words, play.hasPrefix("video:") else { return nil }
        return play
    }

    /// Whether saving it saves that video's part as it is: at its own speed and heard. Everything else is filmed, so that
    /// what is saved is what is seen. An app's `film` goes by this too.
    var isItsVideo: Bool {
        guard oneVideo != nil else { return false }
        let with = self["do"].list[0]["with"]
        return (with["speed"].number ?? 1) == 1 && with["loud"].number != 0
    }
}

extension MomentCardModel {
    /// Where the part of a moment that is one video is written.
    static let cutAt = "do.0.with.cut"

    /// The word for that part, also for a row that says none yet, so there is something to open.
    var cutWord: MomentWord? {
        guard let video = row.oneVideo else { return nil }
        return MomentWord("", at: Self.cutAt, kind: "part", value: row["do"].list[0]["with"]["cut"], of: video)
    }

    /// It is one video and nothing else, with its strip open.
    var isClip: Bool { open == Self.cutAt && row.oneVideo != nil }

    /// A row's `cut`: from and to in milliseconds, each may be missing.
    static func cut(_ value: MomentValue) -> (from: Double?, to: Double?) {
        let list = value.list
        return (list.first?.number, list.count > 1 ? list[1].number : nil)
    }

    /// Opens the strip of the word that is open, once the app has found its file.
    func openStrip() {
        guard let word = openWord, let of = word.of, let find = host.part else { return }
        let (from, to) = Self.cut(word.value)
        Task { @MainActor [weak self] in
            guard let part = await find(of), let self, open == word.at, strip == nil else { return }
            strip = ClipStripModel(file: part.file, from: from, to: to, loud: part.loud) { [weak self] from, to in
                // All of it is said by saying nothing.
                self?.take(from == nil ? .none : .list([.number(Double(from ?? 0)), to.map { .number(Double($0)) } ?? .none]))
            }
            strip?.onPlayback = host.preview
        }
    }
}

public extension MomentCardModel {
    /// The one thing there is to save of a moment that is one video.
    var ownVideo: MomentVideo? { host.film != nil && row.isItsVideo ? look.videos.own : nil }

    /// Save writes it into Movies and says so. Share does the same and opens the system's list at its button.
    func saveOut(share: Bool) {
        guard let video = ownVideo, isTheirs() else { return }
        switch films[video.id] {
        case .making: return
        case .made(let file) where FileManager.default.fileExists(atPath: file.path):
            if share { shareHere(file) } else { host.note?(filmIs(video)) }
        default:
            wantsShare = share
            film(video)
        }
    }
}
