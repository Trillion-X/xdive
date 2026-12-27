import AppKit
import AVFoundation
import SwiftUI

/// The numbers and words of the strip. Row path: `clip-strip`.
public struct ClipStripLook: LookRows {
    public static var key: String { "clip-strip" }

    public struct Words: Codable, Sendable {
        public var start, end, startsAt, endsAt: String
    }

    public var height: Double
    public var cornerRadius: Double
    public var handleWide: Double
    public var pressWide: Double
    public var gripWide: Double
    public var gripTall: Double
    /// The frame round what is kept.
    public var edge: Double
    /// The thin line that runs while the part plays.
    public var line: Double
    public var pictures: Int
    public var bars: Int
    /// How much of its place each bar of a wave fills.
    public var barFill: Double
    public var step: Double
    public var bigStep: Double
    public var least: Double
    public var kept: LookColour
    public var grip: LookColour
    public var dim: LookColour
    public var ground: LookColour
    public var wave: LookColour
    public var playhead: LookColour
    public var playheadEdge: LookColour
    public var focus: LookColour
    public var screen: LookColour
    public var words: Words
}

/// What is pulled: one of the handles, or the middle, which takes both along.
public enum ClipEnd: Sendable, Hashable { case start, end, middle }

/// Which part of a file is kept, in seconds, and how pulling and stepping change it.
public struct ClipPart: Equatable, Sendable {
    public var from: Double
    public var to: Double

    public init(from: Double, to: Double) {
        self.from = from
        self.to = to
    }

    /// `seconds`: where the pulled handle should be. For the middle, where its start should be.
    public func pulled(_ end: ClipEnd, to seconds: Double, length: Double, least: Double) -> ClipPart {
        let short = min(least, length)
        switch end {
        case .start: return ClipPart(from: min(max(0, seconds), to - short), to: to)
        case .end: return ClipPart(from: from, to: max(min(length, seconds), from + short))
        case .middle:
            let wide = to - from
            let start = min(max(0, seconds), length - wide)
            return ClipPart(from: start, to: start + wide)
        }
    }

    /// One arrow key: from where the handle is, by `by` seconds, on a whole tenth.
    public func stepped(_ end: ClipEnd, by: Double, length: Double, least: Double) -> ClipPart {
        let now = end == .end ? to : from
        return pulled(end, to: ((now + by) * 10).rounded() / 10, length: length, least: least)
    }

    /// As a row says it, in milliseconds: nil when it is all of it. `to` is nil when it goes to the end.
    public func row(length: Double) -> (from: Int, to: Int?)? {
        let start = Int((from * 1000).rounded())
        let end: Int? = to >= length - 0.02 ? nil : Int((to * 1000).rounded())
        return start == 0 && end == nil ? nil : (start, end)
    }

    /// "8" or "8.3", for a screen reader.
    public static func said(_ seconds: Double) -> String {
        let tenths = Int((seconds * 10).rounded())
        return tenths % 10 == 0 ? "\(tenths / 10)" : "\(tenths / 10).\(tenths % 10)"
    }
}

/// One file and the part of it that is kept: its pictures or its wave, and the player that shows the very frame a handle
/// is on and plays the part.
@MainActor
public final class ClipStripModel: ObservableObject {
    /// Seconds. Zero until the file has said how long it is.
    @Published public private(set) var length = 0.0
    @Published public private(set) var part = ClipPart(from: 0, to: 0)
    /// Across the strip, in their places; a place without one yet is nil. Empty for a sound.
    @Published public private(set) var pictures: [CGImage?] = []
    /// The loudest of each slice of a sound, from 0 to 1.
    @Published public private(set) var wave: [Float] = []
    /// The first frame of the part, for before anything was pulled or played.
    @Published public private(set) var still: CGImage?
    /// Where it plays, while it plays.
    @Published public private(set) var playhead: Double?
    /// Whether there is a picture to show, or only a sound.
    @Published public private(set) var isSeen = false
    /// Whether the player's own picture is the one to show: something was pulled or played.
    @Published public private(set) var isLive = false

    public let player: AVPlayer
    private let asset: AVURLAsset
    private let asked: (from: Double?, to: Double?)
    private let took: (_ from: Int, _ to: Int?) -> Void
    private let tookAll: () -> Void
    private let look: ClipStripLook
    private let playsAtOnce: Bool
    private var loading: Task<Void, Never>?
    private var ticking: Any?
    private var seeking = false
    private var next: Double?
    /// Where a handle or the middle was when it was taken hold of.
    private var held: Double?
    /// The part before it was pulled.
    private var before: ClipPart?
    private var pulling: Bool { before != nil }

    /// `from`, `to`: milliseconds, as the row has them. `loud`: how loud this app plays moments, 0 to 1. `take`: the part
    /// was let go. Nil for both: all of the file. `playsAtOnce`: as soon as it can, without a press.
    public init(
        file: URL, from: Double? = nil, to: Double? = nil, loud: Float = 1, playsAtOnce: Bool = false, look: MacLook = .current,
        take: @escaping (_ from: Int?, _ to: Int?) -> Void
    ) {
        asset = AVURLAsset(url: file)
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player.volume = loud
        player.actionAtItemEnd = .pause
        asked = (from.map { $0 / 1000 }, to.map { $0 / 1000 })
        took = { take($0, $1) }
        tookAll = { take(nil, nil) }
        self.playsAtOnce = playsAtOnce
        self.look = look.rows(ClipStripLook.self)
    }

    /// Reads the file, once: how long it is, then its pictures or its wave.
    public func load() async {
        let work = loading ?? Task { await read() }
        loading = work
        await work.value
    }

    private func read() async {
        guard let time = try? await asset.load(.duration), time.seconds > 0 else { return }
        length = time.seconds
        part = kept(asked.from, asked.to)
        let video = (try? await asset.loadTracks(withMediaType: .video))?.first
        isSeen = video != nil
        if playsAtOnce { play() }
        if video == nil {
            wave = await Self.wave(of: asset, bars: look.bars)
        } else {
            await frame(part.from)
            await across()
        }
    }

    private func kept(_ from: Double?, _ to: Double?) -> ClipPart {
        let start = min(max(0, from ?? 0), max(0, length - look.least))
        return ClipPart(from: start, to: max(min(to ?? length, length), min(length, start + look.least)))
    }

    /// The row changed somewhere else, by Undo or in words.
    public func set(from: Double?, to: Double?) {
        guard length > 0, !pulling else { return }
        let next = kept(from.map { $0 / 1000 }, to.map { $0 / 1000 })
        guard abs(next.from - part.from) > 0.001 || abs(next.to - part.to) > 0.001 else { return }
        part = next
        stop()
        seek(next.from)
    }

    private func frame(_ seconds: Double) async {
        let exact = AVAssetImageGenerator(asset: asset)
        exact.appliesPreferredTrackTransform = true
        exact.requestedTimeToleranceBefore = .zero
        exact.requestedTimeToleranceAfter = .zero
        exact.maximumSize = CGSize(width: 1280, height: 720)
        still = try? await exact.image(at: Self.time(seconds)).image
    }

    /// The pictures of the strip, each as it comes. Any frame near its place will do, which is much quicker.
    private func across() async {
        let quick = AVAssetImageGenerator(asset: asset)
        quick.appliesPreferredTrackTransform = true
        quick.maximumSize = CGSize(width: 0, height: look.height * 2)
        let count = max(1, look.pictures)
        let slice = length / Double(count)
        quick.requestedTimeToleranceBefore = Self.time(slice)
        quick.requestedTimeToleranceAfter = Self.time(slice)
        pictures = Array(repeating: nil, count: count)
        let places = (0..<count).map { Self.time((Double($0) + 0.5) * slice) }
        for await answer in quick.images(for: places) {
            if Task.isCancelled { return }
            guard case .success(let asked, let image, _) = answer, let place = places.firstIndex(of: asked) else { continue }
            pictures[place] = image
        }
    }

    nonisolated static func wave(of asset: AVURLAsset, bars: Int) async -> [Float] {
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first, let time = try? await asset.load(.duration),
              let reader = try? AVAssetReader(asset: asset) else { return [] }
        let rate = 8000
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else { return [] }
        let count = max(1, bars)
        let each = max(1, Int(time.seconds * Double(rate)) / count)
        var peaks = [Float](repeating: 0, count: count)
        var sample = 0
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var bytes = [Int16](repeating: 0, count: CMBlockBufferGetDataLength(block) / 2)
            bytes.withUnsafeMutableBytes { into in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: into.count, destination: into.baseAddress!)
            }
            for value in bytes {
                let place = min(count - 1, sample / each)
                peaks[place] = max(peaks[place], abs(Float(value)) / 32768)
                sample += 1
            }
        }
        let loudest = peaks.max() ?? 0
        return loudest > 0 ? peaks.map { $0 / loudest } : peaks
    }

    private static func time(_ seconds: Double) -> CMTime { CMTime(seconds: seconds, preferredTimescale: 60000) }

    // MARK: Pulling

    /// A handle is held at `seconds`: the big picture shows that very frame. The middle is held where its start should be.
    public func pull(_ end: ClipEnd, to seconds: Double) {
        guard length > 0 else { return }
        if !pulling { stop() }
        before = before ?? part
        part = part.pulled(end, to: seconds, length: length, least: look.least)
        seek(end == .end ? part.to : part.from)
    }

    /// A handle or the middle, pulled `by` seconds from where it was taken hold of: a press that moves nothing changes nothing.
    public func pull(_ end: ClipEnd, by: Double) {
        let was = held ?? (end == .end ? part.to : part.from)
        held = was
        pull(end, to: was + by)
    }

    /// Let go: the row gets the part, and it plays from there.
    public func letGo() {
        held = nil
        guard let was = before else { return }
        before = nil
        if was != part { say() }
        play()
    }

    /// An arrow key on a handle.
    public func step(_ end: ClipEnd, forward: Bool, big: Bool) {
        guard length > 0 else { return }
        stop()
        let by = (big ? look.bigStep : look.step) * (forward ? 1 : -1)
        part = part.stepped(end, by: by, length: length, least: look.least)
        seek(end == .end ? part.to : part.from)
        say()
    }

    private func say() {
        if let row = part.row(length: length) { took(row.from, row.to) } else { tookAll() }
    }

    /// One seek at a time, and after it the newest place asked for: asking on every movement would never arrive.
    private func seek(_ seconds: Double) {
        isLive = true
        // A hair past the frame's own start, so it is that frame and not the one before.
        next = min(seconds + 0.001, max(0, length - 0.005))
        chase()
    }

    private func chase() {
        guard !seeking, let to = next else { return }
        next = nil
        seeking = true
        player.seek(to: Self.time(to), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor in
                self?.seeking = false
                self?.chase()
            }
        }
    }

    // MARK: Playing

    public var isPlaying: Bool { playhead != nil }
    public var onPlayback: ((ClipStripModel) -> Void)?

    public func toggle() { isPlaying ? stop() : play() }

    /// The part, from its start to its end, once.
    public func play() {
        guard length > 0 else { return }
        stop()
        isLive = true
        next = nil
        let part = self.part
        player.currentItem?.forwardPlaybackEndTime = Self.time(part.to)
        playhead = part.from
        onPlayback?(self)
        player.seek(to: Self.time(part.from), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] arrived in
            Task { @MainActor in
                guard arrived, let self, self.isPlaying else { return }
                self.player.play()
                self.ticking = self.player.addPeriodicTimeObserver(forInterval: Self.time(1.0 / 30), queue: .main) { [weak self] now in
                    MainActor.assumeIsolated {
                        guard let self, self.isPlaying else { return }
                        if now.seconds >= part.to - 0.02 { return self.stop() }
                        self.playhead = max(part.from, now.seconds)
                    }
                }
            }
        }
    }

    public func stop() {
        if let ticking { player.removeTimeObserver(ticking) }
        ticking = nil
        let wasPlaying = isPlaying
        playhead = nil
        player.pause()
        if wasPlaying { onPlayback?(self) }
        player.currentItem?.forwardPlaybackEndTime = .invalid
    }
}

/// The big picture over the strip: the frame a handle is on, and the part while it plays.
public struct ClipPicture: View {
    @ObservedObject private var model: ClipStripModel
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(model: ClipStripModel) { self.model = model }

    public var body: some View {
        let rows = look.rows(ClipStripLook.self)
        ZStack {
            look.colour(rows.screen, scheme: scheme)
            // The still stays under the player, so nothing is ever black while that wakes up.
            if let still = model.still { Image(decorative: still, scale: 1).resizable().aspectRatio(contentMode: .fit) }
            if model.isLive { PlayerSurface(player: model.player) }
        }
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous))
    }
}

private struct PlayerSurface: NSViewRepresentable {
    let player: AVPlayer

    final class Surface: NSView {
        override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
    }

    func makeNSView(context: Context) -> Surface {
        let view = Surface()
        view.wantsLayer = true
        (view.layer as? AVPlayerLayer)?.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: Surface, context: Context) { (view.layer as? AVPlayerLayer)?.player = player }
}

/// The video's pictures side by side, or the sound's wave, with a handle at each end of what is kept. What is kept is
/// bright, the rest dim. Arrow keys move the handle the keyboard is on, with Shift further.
public struct ClipStrip: View {
    @ObservedObject private var model: ClipStripModel
    @FocusState private var focus: ClipEnd?
    @Environment(\.macLook) private var look
    @Environment(\.colorScheme) private var scheme

    public init(model: ClipStripModel) { self.model = model }

    public var body: some View {
        let rows = look.rows(ClipStripLook.self)
        GeometryReader { space in
            let handle = CGFloat(rows.handleWide)
            let track = max(1, space.size.width - 2 * handle)
            let at = { (seconds: Double) in handle + (model.length > 0 ? CGFloat(seconds / model.length) * track : 0) }
            let (left, right) = (at(model.part.from), model.length > 0 ? at(model.part.to) : handle + track)
            let high = space.size.height
            ZStack(alignment: .topLeading) {
                content(rows, track: track, high: high)
                    .frame(width: track, height: high)
                    .background(look.colour(rows.ground, scheme: scheme))
                    .offset(x: handle)
                look.colour(rows.dim, scheme: scheme)
                    .frame(width: max(0, left - handle), height: high)
                    .offset(x: handle)
                look.colour(rows.dim, scheme: scheme)
                    .frame(width: max(0, handle + track - right), height: high)
                    .offset(x: right)
                RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous)
                    .strokeBorder(look.colour(rows.kept, scheme: scheme), lineWidth: CGFloat(rows.edge))
                    .frame(width: right - left + 2 * handle, height: high)
                    .offset(x: left - handle)
                    .allowsHitTesting(false)
                Color.clear
                    .frame(width: max(0, right - left), height: high)
                    .contentShape(Rectangle())
                    .offset(x: left)
                    .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .named("clip"))
                        .onChanged { model.pull(.middle, by: Double($0.translation.width / track) * model.length) }
                        .onEnded { _ in model.letGo() })
                    .onTapGesture { model.toggle() }
                    .accessibilityHidden(true)
                if let playhead = model.playhead {
                    Capsule()
                        .fill(look.colour(rows.playhead, scheme: scheme))
                        .overlay { Capsule().strokeBorder(look.colour(rows.playheadEdge, scheme: scheme), lineWidth: 0.5) }
                        .frame(width: CGFloat(rows.line) + 1, height: high - 2 * CGFloat(rows.edge))
                        .offset(x: at(playhead) - CGFloat(rows.line) / 2, y: CGFloat(rows.edge))
                        .allowsHitTesting(false)
                }
                pulled(.start, rows, x: left - handle, high: high, track: track)
                pulled(.end, rows, x: right, high: high, track: track)
            }
            .coordinateSpace(name: "clip")
        }
        .frame(height: CGFloat(rows.height))
        .clipShape(RoundedRectangle(cornerRadius: CGFloat(rows.cornerRadius), style: .continuous))
        .task { await model.load() }
        .onAppear { focus = .start }
        .onDisappear { model.stop() }
    }

    @ViewBuilder
    private func content(_ rows: ClipStripLook, track: CGFloat, high: CGFloat) -> some View {
        if model.isSeen {
            HStack(spacing: 0) {
                ForEach(model.pictures.indices, id: \.self) { place in
                    let wide = track / CGFloat(max(1, model.pictures.count))
                    ZStack {
                        if let picture = model.pictures[place] {
                            Image(decorative: picture, scale: 1).resizable().aspectRatio(contentMode: .fill)
                        }
                    }
                    .frame(width: wide, height: high)
                    .clipped()
                }
            }
            .accessibilityHidden(true)
        } else {
            let ink = look.colour(rows.wave, scheme: scheme)
            Canvas { canvas, size in
                let one = size.width / CGFloat(max(1, model.wave.count))
                for (place, loud) in model.wave.enumerated() {
                    let tall = max(2, CGFloat(loud) * (size.height - 4 * CGFloat(rows.edge)))
                    let bar = CGRect(x: CGFloat(place) * one, y: (size.height - tall) / 2, width: max(1, one * CGFloat(rows.barFill)), height: tall)
                    canvas.fill(Path(roundedRect: bar, cornerRadius: bar.width / 2), with: .color(ink))
                }
            }
            .accessibilityHidden(true)
        }
    }

    /// One handle: a tab to take hold of, wider to the pointer than it looks.
    private func pulled(_ end: ClipEnd, _ rows: ClipStripLook, x: CGFloat, high: CGFloat, track: CGFloat) -> some View {
        let handle = CGFloat(rows.handleWide)
        let press = CGFloat(rows.pressWide)
        let start = end == .start
        let round = CGFloat(rows.cornerRadius)
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: start ? round : 0, bottomLeadingRadius: start ? round : 0,
            bottomTrailingRadius: start ? 0 : round, topTrailingRadius: start ? 0 : round, style: .continuous
        )
        let now = start ? model.part.from : model.part.to
        let says = (start ? rows.words.startsAt : rows.words.endsAt).replacingOccurrences(of: "{seconds}", with: ClipPart.said(now))
        return ZStack {
            shape.fill(look.colour(rows.kept, scheme: scheme))
                .overlay { Capsule().fill(look.colour(rows.grip, scheme: scheme)).frame(width: CGFloat(rows.gripWide), height: CGFloat(rows.gripTall)) }
                .overlay { if focus == end { shape.strokeBorder(look.colour(rows.focus, scheme: scheme), lineWidth: 2) } }
                .frame(width: handle, height: high)
        }
        .frame(width: press, height: high)
        .contentShape(Rectangle())
        .offset(x: x - (press - handle) / 2)
        .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named("clip"))
            .onChanged { drag in
                focus = end
                model.pull(end, by: Double(drag.translation.width / track) * model.length)
            }
            .onEnded { _ in model.letGo() })
        .focusable()
        .focused($focus, equals: end)
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .rightArrow], phases: [.down, .repeat]) { pressed in
            guard pressed.modifiers.isDisjoint(with: [.command, .option, .control]) else { return .ignored }
            model.step(end, forward: pressed.key == .rightArrow, big: pressed.modifiers.contains(.shift))
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(start ? rows.words.start : rows.words.end)
        .accessibilityValue(says)
        .accessibilityAdjustableAction { direction in
            model.step(end, forward: direction == .increment, big: false)
        }
    }
}
