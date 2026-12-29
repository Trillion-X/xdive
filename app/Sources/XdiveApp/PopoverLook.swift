import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

// Optional look seam for the menu-bar popover's AI area.
// "standard" (the existing list) is the default for new and existing people.
// Any look registered here receives the exact same data and handlers, and a
// missing or unavailable look falls back to "standard" without costing anything.

private struct PopoverLookOverrideKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// Used by tests and off-screen renders to preview a specific popover look
    /// without modifying saved user settings.
    var popoverLookOverride: String? {
        get { self[PopoverLookOverrideKey.self] }
        set { self[PopoverLookOverrideKey.self] = newValue }
    }
}

/// Everything a popover look needs to show AIs and perform every action the list supports.
@MainActor struct PopoverLookContext {
    let list: AIList
    let ais: [AIInList]
    let width: CGFloat
    let hidesEmpty: Bool
    let memory: ListMemory
    let hands: AIHands
    let mutedActorIDs: Set<String>
    let onToggleMute: ((ActorSeen) -> Void)?
    let onAddAI: (() -> Void)?

    init(
        list: AIList,
        ais: [AIInList],
        width: CGFloat,
        hidesEmpty: Bool = false,
        memory: ListMemory,
        hands: AIHands,
        mutedActorIDs: Set<String> = [],
        onToggleMute: ((ActorSeen) -> Void)? = nil,
        onAddAI: (() -> Void)? = nil
    ) {
        self.list = list
        self.ais = ais
        self.width = width
        self.hidesEmpty = hidesEmpty
        self.memory = memory
        self.hands = hands
        self.mutedActorIDs = mutedActorIDs
        self.onToggleMute = onToggleMute
        self.onAddAI = onAddAI
    }
}

/// Same quick-add choices and actions the empty list shows today.
@MainActor struct PopoverEmptyContext {
    let width: CGFloat
    let readyToJoin: [PeerCatalogItem]?
    let joiningID: String?
    let onJoin: (PeerCatalogItem) -> Void
    let onMore: () -> Void
    let bringInRow: AnyView
    let fallback: AnyView
}

/// One optional look for the popover's AI area. Register additional looks via
/// `PopoverLookStore.register(_:)` without editing `PopoverView` or `SettingsView`.
@MainActor struct PopoverLookDefinition: Identifiable {
    let id: String
    let name: String
    let isAvailable: () -> Bool
    let makeView: (PopoverLookContext) -> AnyView
    let makeEmptyView: ((PopoverEmptyContext) -> AnyView)?

    init(
        id: String,
        name: String,
        isAvailable: @escaping () -> Bool = { true },
        makeView: @escaping (PopoverLookContext) -> AnyView,
        makeEmptyView: ((PopoverEmptyContext) -> AnyView)? = nil
    ) {
        self.id = id
        self.name = name
        self.isAvailable = isAvailable
        self.makeView = makeView
        self.makeEmptyView = makeEmptyView
    }
}

/// Registry and persisted selection for popover looks. Default is `"standard"`.
@MainActor final class PopoverLookStore: ObservableObject {
    static let standardID = "standard"
    static let houseID = "house"
    static let storageKey = "xdive.popoverLook"

    static let shared = PopoverLookStore()

    @Published private(set) var looks: [PopoverLookDefinition]
    @Published var selectedID: String {
        didSet {
            let resolved = resolve(selectedID).id
            if resolved != selectedID {
                selectedID = resolved
                return
            }
            store.set(selectedID, forKey: Self.storageKey)
        }
    }

    private let store: UserDefaults

    init(
        store: UserDefaults = .standard,
        looks: [PopoverLookDefinition]? = nil
    ) {
        self.store = store
        let initial = looks ?? Self.builtInLooks()
        self.looks = initial
        let saved = store.string(forKey: Self.storageKey) ?? Self.standardID
        self.selectedID = Self.resolve(saved, in: initial).id
    }

    /// Built-in looks: Standard (today's list, unchanged) and House (optional painted look).
    static func builtInLooks() -> [PopoverLookDefinition] {
        [
            PopoverLookDefinition(
                id: standardID,
                name: "Standard",
                makeView: { ctx in
                    AnyView(
                        AIRooms(
                            list: ctx.list,
                            ais: ctx.ais,
                            width: ctx.width,
                            hidesEmpty: ctx.hidesEmpty,
                            memory: ctx.memory,
                            hands: ctx.hands
                        )
                    )
                },
                makeEmptyView: nil
            ),
            PopoverLookDefinition(
                id: houseID,
                name: "House",
                isAvailable: { HouseAssets.isAvailable },
                makeView: { ctx in
                    AnyView(HouseView(context: ctx))
                },
                makeEmptyView: { emptyCtx in
                    AnyView(HouseEmptyView(context: emptyCtx))
                }
            ),
        ]
    }

    /// Registers a new look (or replaces one with the same id). Third and tenth looks
    /// drop in here without touching `PopoverView`, `TeammatesView`, or `SettingsView`.
    func register(_ look: PopoverLookDefinition) {
        if let idx = looks.firstIndex(where: { $0.id == look.id }) {
            looks[idx] = look
        } else {
            looks.append(look)
        }
    }

    /// Resolves `id` to an available look, always falling back to `"standard"`.
    func resolve(_ id: String?) -> PopoverLookDefinition {
        Self.resolve(id, in: looks)
    }

    private static func resolve(_ id: String?, in looks: [PopoverLookDefinition]) -> PopoverLookDefinition {
        if let id,
           let match = looks.first(where: { $0.id.caseInsensitiveCompare(id) == .orderedSame }),
           match.isAvailable() {
            return match
        }
        if let standard = looks.first(where: { $0.id == standardID }) {
            return standard
        }
        return PopoverLookDefinition(
            id: standardID,
            name: "Standard",
            makeView: { ctx in
                AnyView(
                    AIRooms(
                        list: ctx.list,
                        ais: ctx.ais,
                        width: ctx.width,
                        hidesEmpty: ctx.hidesEmpty,
                        memory: ctx.memory,
                        hands: ctx.hands
                    )
                )
            }
        )
    }

    /// Active look id after honoring an optional environment override.
    func activeLook(overrideID: String? = nil, forcingStandard: Bool = false) -> PopoverLookDefinition {
        if forcingStandard { return resolve(Self.standardID) }
        return resolve(overrideID ?? selectedID)
    }

    /// Builds the view for the active look. When searching (`forcingStandard == true`)
    /// or when Standard is selected, today's `AIRooms` list renders unchanged.
    func view(
        context: PopoverLookContext,
        overrideID: String? = nil,
        forcingStandard: Bool = false
    ) -> AnyView {
        activeLook(overrideID: overrideID, forcingStandard: forcingStandard).makeView(context)
    }

    /// Wraps the empty-room content when the active look provides an empty presentation.
    func emptyView(
        context: PopoverEmptyContext,
        overrideID: String? = nil
    ) -> AnyView {
        let look = activeLook(overrideID: overrideID)
        if let makeEmpty = look.makeEmptyView {
            return makeEmpty(context)
        }
        return context.fallback
    }
}

/// Switches the popover look from inside `TeammatesView` without changing `AIRooms`.
struct PopoverLookHostView: View {
    let context: PopoverLookContext
    let forcingStandard: Bool
    @ObservedObject private var lookStore = PopoverLookStore.shared
    @Environment(\.popoverLookOverride) private var overrideID

    var body: some View {
        lookStore.view(context: context, overrideID: overrideID, forcingStandard: forcingStandard)
    }
}

/// Hosts the empty-room view for the active popover look (unchanged `nobodyHere` in Standard).
struct PopoverLookEmptyHostView: View {
    let context: PopoverEmptyContext
    @ObservedObject private var lookStore = PopoverLookStore.shared
    @Environment(\.popoverLookOverride) private var overrideID

    var body: some View {
        lookStore.emptyView(context: context, overrideID: overrideID)
    }
}

/// Settings → Appearance row for choosing the popover look. Works for 2, 3, or 10 registered looks.
struct PopoverLookPickerRow: View {
    @ObservedObject private var lookStore = PopoverLookStore.shared

    var body: some View {
        let available = lookStore.looks.filter { $0.isAvailable() }
        if available.count > 1 {
            SettingsGroupCard {
                SettingsRow(title: "Look", subtitle: "How the menu window shows your AIs") {
                    if available.count <= 3 {
                        ScreenLookSegmentedControl(
                            selection: $lookStore.selectedID,
                            options: available.map { SegmentOption(value: $0.id, label: $0.name) },
                            accessibilityLabel: "Look"
                        )
                        .frame(width: CGFloat(available.count) * 86)
                    } else {
                        Picker("Look", selection: $lookStore.selectedID) {
                            ForEach(available) { look in
                                Text(look.name).tag(look.id)
                            }
                        }
                        .labelsHidden()
                        .pickerStyle(.menu)
                        .frame(maxWidth: 160)
                    }
                }
            }
        }
    }
}
