import SwiftUI

/// Opens a screen by its address: find its row, then hand it to the drawer for its level.
///
///     let opener = ScreenOpener(list: list, host: "mac")
///     opener.finished("screen:my-app/home") { HomeView(store: store) }
///     opener.view("screen:my-app/home")
@MainActor
public final class ScreenOpener {
    private let rows: [String: ScreenRow]
    private let refused: Set<String>
    private let host: String
    private var finishedScreens: [String: @MainActor () -> AnyView] = [:]
    private var recipeDrawer: (@MainActor (ScreenRow) -> AnyView)?
    private var pageDrawer: (@MainActor (ScreenRow) -> AnyView)?
    private var noticeDrawer: @MainActor (ScreenNotice) -> AnyView = { AnyView(PlainScreenNotice(notice: $0)) }
    private var asked = 0

    /// `host` is the word this app answers to in a row's `opens_on`.
    public init(list: ScreenList, host: String) {
        rows = Dictionary(uniqueKeysWithValues: list.screens.map { ($0.address, $0) })
        refused = Set(list.refused.compactMap(\.address))
        self.host = host
    }

    /// Says how to build a Level 1 screen. It is built only when opened. Registering again replaces the earlier one.
    public func finished<Screen: View>(
        _ address: String,
        @ViewBuilder _ make: @escaping @MainActor () -> Screen
    ) {
        assert(rows[address]?.level == 1 || refused.contains(address), "\(address) is not a Level 1 screen in this project's list.")
        finishedScreens[address] = { AnyView(make()) }
    }

    /// Says how to draw every Level 2 screen.
    public func drawRecipes<Screen: View>(@ViewBuilder _ make: @escaping @MainActor (ScreenRow) -> Screen) {
        recipeDrawer = { AnyView(make($0)) }
    }

    /// Says how to open every Level 3 screen. The drawer compares the page's bytes with the row's `blake3`, and
    /// returns `notice(.changedAfterApproval, for:)` when they differ.
    public func openCustomPages<Screen: View>(@ViewBuilder _ make: @escaping @MainActor (ScreenRow) -> Screen) {
        pageDrawer = { AnyView(make($0)) }
    }

    /// Draws notices in the app's own style, in place of the plain one.
    public func drawNotices<Notice: View>(@ViewBuilder _ make: @escaping @MainActor (ScreenNotice) -> Notice) {
        noticeDrawer = { AnyView(make($0)) }
    }

    public func row(_ address: String) -> ScreenRow? {
        rows[address]
    }

    /// The screen at this address, or a notice that says why it cannot open. Call it where the screen should appear.
    public func view(_ address: String) -> AnyView {
        asked &+= 1
        // The id keeps two addresses drawn by the same type of view from sharing state.
        return AnyView(OpenedScreen(opener: self, address: address, asked: asked).id(address))
    }

    public func notice(_ reason: ScreenNotice.Reason, for address: String) -> AnyView {
        let elsewhere = (rows[address]?.opensOn ?? []).filter { $0 != host }
        return noticeDrawer(ScreenNotice(reason: reason, address: address, elsewhere: elsewhere))
    }

    fileprivate func draw(_ address: String, inside open: [String]) -> AnyView {
        guard let row = rows[address] else {
            return notice(refused.contains(address) ? .cannotDrawHere : .missing, for: address)
        }
        guard !open.contains(address) else { return notice(.opensItself, for: address) }
        // Compared as the file spells it: to Swift, two spellings of "é" are equal.
        guard row.opensOn.contains(where: { $0.utf8.elementsEqual(host.utf8) }) else { return notice(.cannotDrawHere, for: address) }
        let drawn = switch row.madeFrom {
        case .finished: finishedScreens[address]?()
        case .recipe: recipeDrawer?(row)
        case .page: pageDrawer?(row)
        }
        return drawn ?? notice(.cannotDrawHere, for: address)
    }
}

/// Why a notice is showing where a screen was asked for.
public struct ScreenNotice: Equatable, Sendable {
    /// The first three words are the ones the web opener uses.
    public enum Reason: String, CaseIterable, Sendable {
        case missing
        case cannotDrawHere = "cannot-draw-here"
        case opensItself = "opens-itself"
        case changedAfterApproval = "changed-after-approval"
    }

    public let reason: Reason
    public let address: String
    /// The other places the row says this screen opens on.
    public let elsewhere: [String]

    /// How a place is written in a sentence. A place that is not here is written as the list has it.
    private static let placeNames = ["iphone": "iPhone", "mac": "Mac", "watch": "Watch", "web": "web browser"]

    public var sentence: String {
        switch reason {
        case .missing:
            return "This screen isn't here anymore."
        case .opensItself:
            return "This screen is already open."
        case .changedAfterApproval:
            return "This page changed after it was approved, so it stays closed."
        case .cannotDrawHere:
            var places: [String] = []
            for place in elsewhere.sorted().map({ Self.placeNames[$0] ?? $0 }) where !places.contains(place) {
                places.append(place)
            }
            guard let last = places.last else { return "This screen can't open here." }
            let others = places.dropLast().joined(separator: ", ")
            return "Open this on your \(others.isEmpty ? last : "\(others) or \(last)")."
        }
    }
}

private struct OpenedScreen: View {
    let opener: ScreenOpener
    let address: String
    /// Different on every ask. Without it SwiftUI sees an equal view when the parent draws again, skips this body,
    /// and the screen keeps the values it was first built with.
    let asked: Int
    @Environment(\.openScreenAddresses) private var open

    var body: some View {
        opener.draw(address, inside: open)
            .environment(\.openScreenAddresses, open + [address])
    }
}

private struct PlainScreenNotice: View {
    let notice: ScreenNotice

    var body: some View {
        VStack(spacing: 4) {
            Text(notice.sentence)
            if notice.reason == .missing {
                Text(notice.address).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .multilineTextAlignment(.center)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct OpenScreenAddressesKey: EnvironmentKey {
    static let defaultValue: [String] = []
}

private extension EnvironmentValues {
    /// The addresses this view is already inside, outermost first.
    var openScreenAddresses: [String] {
        get { self[OpenScreenAddressesKey.self] }
        set { self[OpenScreenAddressesKey.self] = newValue }
    }
}
