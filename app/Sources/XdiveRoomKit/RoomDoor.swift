#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// What a room's door is made of, for an app that stands it in a place of its own (`roomDoorLayout`).
public struct RoomDoorParts {
    /// The code, or the camera that looks for one. It is as large as it's asked to be.
    public let window: (_ side: CGFloat) -> AnyView
    public let words: AnyView
    /// The other ways in, when there are any.
    public let others: AnyView
}

private struct RoomDoorLayoutKey: EnvironmentKey { static let defaultValue: ((RoomDoorParts) -> AnyView)? = nil }

public extension EnvironmentValues {
    /// How this app lays out a room's door. Nil: the door does it.
    var roomDoorLayout: ((RoomDoorParts) -> AnyView)? {
        get { self[RoomDoorLayoutKey.self] }
        set { self[RoomDoorLayoutKey.self] = newValue }
    }
}

/// Before a room: one way in. The camera looks for the code on the Mac. A link the person has just copied is offered by
/// itself, and the phone never has to ask about pasting: the system's own key hands it over.
struct RoomDoor: View {
    @ObservedObject var room: LiveRoom
    let isSideways: Bool
    let more: (title: String, open: () -> Void)?
    let leave: (() -> Void)?
    @StateObject private var camera = RoomCamera()
    @StateObject private var copied = CopiedLink()
    @ViewState private var isBusy = false
    @ViewState private var problem: String?
    @ViewState private var refusedCode: String?
    @Environment(\.xdiveLook) private var look
    @Environment(\.xdiveHostConfig) private var config
    @Environment(\.roomDoorLayout) private var layout
    @Environment(\.accessibilityReduceMotion) private var isStill
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        Group {
            if let layout {
                layout(RoomDoorParts(window: { AnyView(window($0)) }, words: AnyView(words), others: AnyView(others)))
            } else {
                RoomMiddle {
                    window(isSideways ? 240 : 288)
                } words: {
                    VStack(spacing: 24) { words; if isSideways { others } }
                }
                .safeAreaInset(edge: .bottom) { if !isSideways { others.padding(.horizontal, 16).padding(.bottom, 12) } }
            }
        }
        .overlay(alignment: .topTrailing) {
            if let leave {
                Button(action: leave) { Image(systemName: "xmark").font(look.font(.symbol(17))).foregroundStyle(look.inkColor).frame(width: 48, height: 48).modifier(RoomGlass(isPressable: true)) }
                    .buttonStyle(RoomPress()).accessibilityLabel("Close").padding(16)
            }
        }
        .animation(.room(isStill), value: camera.state)
        .animation(.room(isStill), value: copied.isThere)
        .animation(.room(isStill), value: problem)
        .onChange(of: room.trouble, initial: true) { _, words in if let words { wrong(words, stays: true) } }
        .onAppear { camera.wake(); copied.look() }
        .onDisappear { camera.sleep() }
        .onChange(of: scenePhase) { _, now in if now == .active { camera.wake(); copied.look() } else { camera.sleep() }; if now == .background { problem = nil } }
        .onChange(of: camera.found) { _, found in if let found { Task { await see(found) } } }
    }

    private var words: some View {
        VStack(spacing: 24) {
            VStack(spacing: 12) {
                Text(problem ?? title).font(look.font(.display)).foregroundStyle(look.inkColor)
                    .contentTransition(.opacity).id(problem ?? title).transition(.blurReplace)
                if problem == nil, let whoHasIt { Text(whoHasIt).font(look.font(.body)).foregroundStyle(look.inkSecondaryColor).transition(.opacity) }
            }
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
            main
        }
    }

    // MARK: The window

    private func window(_ side: CGFloat) -> some View {
        ZStack {
            if camera.state == .looking { QRScannerView(camera: camera, side: side).transition(.opacity) } else { LivingCode().frame(width: side, height: side).transition(.opacity) }
        }
        .scaleEffect(isBusy && !isStill ? 1.08 : 1)
        .animation(.room(isStill, 0.4, 0.6), value: isBusy)
    }

    private var title: String {
        switch camera.state {
        case .unasked, .looking: return "Point at the room’s code"
        case .refused: return "The camera is off for this app"
        case .none: return copied.isThere ? "Paste the link to go in" : "Tap the room’s link to go in"
        }
    }

    /// Where the way in comes from, for somebody who has never been in a room.
    private var whoHasIt: String? {
        switch camera.state {
        case .unasked, .looking: return "It’s on the computer of whoever opened the room."
        case .refused: return nil
        case .none: return copied.isThere ? nil : "Whoever opened the room can send it to you."
        }
    }

    @ViewBuilder
    private var main: some View {
        switch camera.state {
        case .unasked: RoomButton("Open the camera") { Task { await camera.ask() } }
        case .refused: RoomButton("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
        case .looking, .none: EmptyView()
        }
    }

    // MARK: The other ways

    private var others: some View {
        VStack(spacing: 8) {
            if copied.isThere {
                HStack(spacing: 12) {
                    Image(systemName: "link").font(look.font(.symbol(17))).foregroundStyle(look.inkColor)
                    Text("The link you copied").font(look.font(.headline)).foregroundStyle(look.inkColor)
                    Spacer(minLength: 0)
                    PasteButton(supportedContentTypes: [.url, .plainText]) { given in Task { await take(given) } }
                        .labelStyle(.titleOnly).buttonBorderShape(.roundedRectangle(radius: look.radiusControl)).tint(look.brandAccentColor)
                }
                .padding(.leading, 16).padding(.trailing, 8).frame(minHeight: 60)
                .modifier(RoomGlass(corner: look.radiusOuter))
                .transition(isStill ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            if let more {
                Button(action: more.open) { Text(more.title).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor).padding(.horizontal, 12).frame(minHeight: 44) }.buttonStyle(RoomPress())
            }
        }
        .frame(maxWidth: 400)
    }

    // MARK: Going in

    private func see(_ found: RoomCamera.Found) async {
        guard !isBusy, found.words != refusedCode else { return }
        guard (try? RoomFragmentLink.parse(found.words, defaultOrigin: config.defaultJoinOrigin)) != nil else {
            refusedCode = found.words
            return wrong("That code isn’t a room’s")
        }
        room.feel(.found)
        isBusy = true
        // The marks close on the code before the door opens.
        try? await Task.sleep(nanoseconds: isStill ? 0 : 320_000_000)
        await join(found.words)
    }

    private func take(_ given: [NSItemProvider]) async {
        for item in given {
            if let words = await item.words { return await join(words) }
        }
        wrong("There was no link in it")
    }

    private func join(_ words: String) async {
        isBusy = true
        defer { isBusy = false }
        do { try await room.transport.join(linkString: words) } catch { wrong("That link isn’t a room’s") }
    }

    /// What was wrong is said for a moment. It stays when it is why this door is here at all: the link they tapped opened no room.
    private func wrong(_ words: String, stays: Bool = false) {
        problem = words
        room.feel(.wrong)
        if !stays { Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if problem == words { problem = nil }
        } }
    }
}

@MainActor
private extension NSItemProvider {
    /// The link in what was pasted, whichever way it was copied.
    var words: String? {
        get async {
            for type in [UTType.url, .utf8PlainText, .plainText] where hasItemConformingToTypeIdentifier(type.identifier) {
                let data: Data? = await withCheckedContinuation { next in _ = loadDataRepresentation(for: type) { data, _ in next.resume(returning: data) } }
                if let data, let words = String(data: data, encoding: .utf8), words.contains("#") { return words }
            }
            return nil
        }
    }
}

/// Knows whether a web link was copied since it last looked. It never reads the link: that would make the phone ask.
@MainActor
final class CopiedLink: ObservableObject {
    @Published private(set) var isThere = false
    private var count = -1
    private var watching: NSObjectProtocol?

    init() {
        watching = NotificationCenter.default.addObserver(forName: UIPasteboard.changedNotification, object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.look() } }
    }

    deinit { watching.map(NotificationCenter.default.removeObserver) }

    func look() {
        let board = UIPasteboard.general
        guard board.changeCount != count else { return }
        count = board.changeCount
        guard board.hasStrings || board.hasURLs else { isThere = false; return }
        Task { [weak self] in
            let found = try? await UIPasteboard.general.detectedPatterns(for: [\.probableWebURL])
            self?.isThere = found?.contains(\.probableWebURL) == true
        }
    }
}

/// A code that lives: its squares light up in waves, as if it were waiting to be looked at. It says nothing and opens nothing.
struct LivingCode: View {
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill
    private static let count = 21

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: isStill)) { time in
            let now = isStill ? 1.2 : time.date.timeIntervalSinceReferenceDate
            Canvas { context, size in
                let cell = size.width / CGFloat(Self.count)
                for (row, column, isEye) in Self.squares {
                    let away = hypot(Double(row) - 10, Double(column) - 10)
                    let wave = 0.5 + 0.5 * sin(now * 1.5 - away * 0.5 + sin(now * 0.35 + Double(column) * 0.3) * 1.4)
                    let side = cell * (isEye ? 0.88 : 0.5 + 0.38 * wave)
                    let spot = CGRect(x: (CGFloat(column) + 0.5) * cell - side / 2, y: (CGFloat(row) + 0.5) * cell - side / 2, width: side, height: side)
                    context.fill(Path(roundedRect: spot, cornerRadius: side * 0.36, style: .continuous), with: .color(look.inkColor.opacity(isEye ? 0.92 : 0.2 + 0.72 * wave * wave)))
                }
            }
        }
        .accessibilityHidden(true)
    }

    private static let squares: [(Int, Int, Bool)] = (0..<count * count).map { ($0 / count, $0 % count) }.filter(isOn).map { ($0, $1, isEye($0, $1)) }

    /// The three big squares every such code has.
    private static func isEye(_ row: Int, _ column: Int) -> Bool { (row < 7 && (column < 7 || column > 13)) || (row > 13 && column < 7) }

    private static func isOn(_ row: Int, _ column: Int) -> Bool {
        if isEye(row, column) {
            let r = row > 13 ? row - 14 : row, c = column > 13 ? column - 14 : column
            return r == 0 || r == 6 || c == 0 || c == 6 || (2...4).contains(r) && (2...4).contains(c)
        }
        // A quiet edge around the big squares, and a pattern of its own everywhere else.
        if (row == 7 && (column < 8 || column > 12)) || (row == 13 && column < 8) || (column == 7 && (row < 8 || row > 12)) || (column == 13 && row < 8) { return false }
        return FaceTraits.of("\(row * 31 + column)").hash % 100 < 47
    }
}

/// A short code, one place for each letter. It shakes its head at a wrong one.
public struct CodeField: View {
    @Binding var code: String
    let count: Int
    let isDigits: Bool
    let wrongs: Int
    let isBusy: Bool
    @FocusState private var isWriting: Bool
    @Environment(\.xdiveLook) private var look
    @Environment(\.accessibilityReduceMotion) private var isStill

    public init(code: Binding<String>, count: Int = 6, isDigits: Bool = false, wrongs: Int = 0, isBusy: Bool = false) {
        _code = code
        self.count = count
        self.isDigits = isDigits
        self.wrongs = wrongs
        self.isBusy = isBusy
    }

    public var body: some View {
        let letters = Array(code)
        HStack(spacing: 8) {
            ForEach(0..<count, id: \.self) { index in
                let isNext = index == letters.count && isWriting
                ZStack {
                    if index < letters.count {
                        Text(String(letters[index])).font(look.font(.display)).foregroundStyle(look.inkColor).monospacedDigit().minimumScaleFactor(0.5)
                            .transition(isStill ? .opacity : .scale(scale: 0.2).combined(with: .opacity))
                    }
                }
                .frame(maxWidth: 52, minHeight: 60)
                .frame(maxWidth: .infinity)
                .modifier(RoomGlass(isLit: isNext))
                .scaleEffect(isBusy && !isStill ? 0.94 : 1)
                .animation(.room(isStill, 0.3, 0.6).delay(isBusy ? Double(index) * 0.04 : 0), value: isBusy)
            }
        }
        .frame(maxWidth: 380)
        .modifier(HeadShake(turns: isStill ? 0 : CGFloat(wrongs)))
        .animation(.room(isStill, 0.28, 0.62), value: code)
        .animation(.linear(duration: 0.42), value: wrongs)
        .background {
            // The keys write here. What is seen is above.
            TextField("", text: $code).focused($isWriting).keyboardType(isDigits ? .numberPad : .asciiCapable).textContentType(isDigits ? .oneTimeCode : nil)
                .textInputAutocapitalization(.characters).autocorrectionDisabled().opacity(0.011).accessibilityLabel("Code").accessibilityIdentifier("code")
        }
        .contentShape(Rectangle())
        .onTapGesture { isWriting = true }
        .onAppear { isWriting = true }
        .onChange(of: code) { _, new in
            let kept = String(new.uppercased().filter { isDigits ? $0.isNumber : $0.isLetter || $0.isNumber }.prefix(count))
            if kept != new { code = kept }
        }
    }

}

/// No. Each whole turn is one shake.
public struct HeadShake: GeometryEffect {
    var turns: CGFloat
    public init(turns: CGFloat) { self.turns = turns }
    public var animatableData: CGFloat { get { turns } set { turns = newValue } }
    public func effectValue(size: CGSize) -> ProjectionTransform {
        let part = turns - turns.rounded(.down)
        return ProjectionTransform(CGAffineTransform(translationX: sin(part * .pi * 6) * 10 * (1 - part), y: 0))
    }
}
#endif
