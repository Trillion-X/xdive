#if os(iOS)
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// Before a room: one way in. The camera looks for the code on the Mac. A link the person has just copied is offered by
/// itself, and the phone never has to ask about pasting: the system's own key hands it over.
struct RoomDoor: View {
    @ObservedObject var room: LiveRoom
    let isSideways: Bool
    let controlPhone: (() -> Void)?
    let leave: (() -> Void)?
    @StateObject private var camera = RoomCamera()
    @StateObject private var copied = CopiedLink()
    @ViewState private var code = ""
    @ViewState private var wrongs = 0
    @ViewState private var isTyping = false
    @ViewState private var isBusy = false
    @ViewState private var problem: String?
    @ViewState private var refusedCode: String?
    @Environment(\.xdiveLook) private var look
    @Environment(\.xdiveHostConfig) private var config
    @Environment(\.accessibilityReduceMotion) private var isStill
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    var body: some View {
        let layout = isSideways ? AnyLayout(HStackLayout(spacing: 40)) : AnyLayout(VStackLayout(spacing: 32))
        ScrollView {
            layout {
                if !isTyping { window.transition(.scale(scale: 0.7).combined(with: .opacity)) }
                VStack(spacing: 24) {
                    Text(problem ?? title).font(look.font(.display)).foregroundStyle(look.inkColor).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true).contentTransition(.opacity).id(problem ?? title).transition(.blurReplace)
                    if isTyping { CodeField(code: $code, wrongs: wrongs, isBusy: isBusy).onChange(of: code) { if code.count == 6 { Task { await enter() } } } }
                    main
                }
                .frame(maxWidth: 360)
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 24)
            .containerRelativeFrame([.horizontal, .vertical])
        }
        .scrollBounceBehavior(.basedOnSize)
        .safeAreaInset(edge: .bottom) { others }
        .aboveKeyboard()
        .overlay(alignment: .topTrailing) {
            if let leave {
                Button(action: leave) { Image(systemName: "xmark").font(look.font(.symbol(17))).foregroundStyle(look.inkColor).frame(width: 48, height: 48).modifier(RoomGlass(isPressable: true)) }
                    .buttonStyle(RoomPress()).accessibilityLabel("Close").padding(16)
            }
        }
        .animation(.room(isStill), value: isTyping)
        .animation(.room(isStill), value: camera.state)
        .animation(.room(isStill), value: copied.isThere)
        .animation(.room(isStill), value: problem)
        .onChange(of: room.trouble, initial: true) { _, words in if let words { wrong(words) } }
        .onAppear { camera.wake(); copied.look() }
        .onDisappear { camera.sleep() }
        .onChange(of: scenePhase) { _, now in if now == .active { camera.wake(); copied.look() } else { camera.sleep() } }
        .onChange(of: camera.found) { _, found in if let found { Task { await see(found) } } }
    }

    // MARK: The window

    private var side: CGFloat { isSideways ? 240 : 288 }

    @ViewBuilder
    private var window: some View {
        ZStack {
            if camera.state == .looking { QRScannerView(camera: camera, side: side).transition(.opacity) } else { LivingCode().frame(width: side, height: side).transition(.opacity) }
        }
        .scaleEffect(isBusy && !isStill ? 1.08 : 1)
        .animation(.room(isStill, 0.4, 0.6), value: isBusy)
    }

    private var title: String {
        if isTyping { return "The code from your Mac" }
        switch camera.state {
        case .unasked: return "Look at the code on your Mac"
        case .looking: return "Point at the code on your Mac"
        case .refused: return "The camera is off for this app"
        case .none: return copied.isThere ? "Paste the link to go in" : "Copy the room's link, then come back"
        }
    }

    @ViewBuilder
    private var main: some View {
        if !isTyping {
            switch camera.state {
            case .unasked: RoomButton("Open the camera") { Task { await camera.ask() } }
            case .refused: RoomButton("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
            case .looking, .none: EmptyView()
            }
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
            HStack(spacing: 8) {
                quiet(!isTyping ? "Type a code" : camera.state == .none ? "Use a link" : "Use the camera") { isTyping.toggle(); problem = nil; code = "" }
                if let controlPhone { quiet("Control this phone", controlPhone) }
            }
        }
        .frame(maxWidth: 400)
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    private func quiet(_ title: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Text(title).font(look.font(.callout)).foregroundStyle(look.inkSecondaryColor).padding(.horizontal, 12).frame(minHeight: 44) }.buttonStyle(RoomPress())
    }

    // MARK: Going in

    private func see(_ found: RoomCamera.Found) async {
        guard !isBusy, found.words != refusedCode else { return }
        guard (try? RoomFragmentLink.parse(found.words, defaultOrigin: config.defaultJoinOrigin)) != nil else {
            refusedCode = found.words
            return wrong("That code isn't a room's")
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
        do { try await room.transport.join(linkString: words) } catch { wrong("That link isn't a room's") }
    }

    private func enter() async {
        isBusy = true
        defer { isBusy = false }
        do {
            let answer = try await room.transport.redeemWatchPairCode(code, origin: config.defaultJoinOrigin)
            guard let origin = URL(string: answer.originURL) else { throw RoomTransportError.invalidEndpoint }
            // With the room's key there is a page to show. Without it, the phone is in the room but sees no picture.
            if let key = answer.e2eeKeyBase64URL.flatMap(RoomFragmentLink.base64URLDecode), let link = try? RoomFragmentLink(roomID: answer.roomID, token: answer.watchRoomToken, keyData: key, origin: origin) {
                try await room.transport.join(link: link)
            } else {
                await room.transport.connect(roomID: answer.roomID, origin: origin, bearerToken: answer.watchRoomToken)
            }
        } catch is URLError {
            wrong("No internet. Try again when it is back.")
        } catch {
            wrong("That code opens no room")
        }
    }

    private func wrong(_ words: String) {
        problem = words
        wrongs += 1
        room.feel(.wrong)
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            if problem == words { problem = nil; code = "" }
        }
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
