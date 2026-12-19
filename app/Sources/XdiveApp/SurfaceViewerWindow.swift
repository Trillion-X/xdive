import AppKit
import CoreGraphics
import SwiftUI
import XdiveClient
import XdiveCore

// MARK: - Adaptive `1 / K / All` Surface Viewer Layout Math

/// Pure, unit-testable adaptive grid calculator for `1 / K / All` live actor surfaces.
/// Maps `1` -> sleek 1×1 PiP, `2` -> `2×1`, `3...4` -> `2×2`, `5...6` -> `3×2`, `7+` -> `3×N` scrollable.
struct SurfaceViewerGridSpec: Equatable, Sendable {
    let columns: Int
    let rows: Int
    let idealWindowSize: CGSize
    let minWindowSize: CGSize
    let captureMaxEdgePx: Int
    let isSinglePiP: Bool
}

enum SurfaceViewerLayout {
    static func spec(forCount count: Int) -> SurfaceViewerGridSpec {
        switch count {
        case ...1:
            return SurfaceViewerGridSpec(
                columns: 1,
                rows: 1,
                idealWindowSize: CGSize(width: 560, height: 390),
                minWindowSize: CGSize(width: 400, height: 290),
                captureMaxEdgePx: 1280,
                isSinglePiP: true
            )
        case 2:
            return SurfaceViewerGridSpec(
                columns: 2,
                rows: 1,
                idealWindowSize: CGSize(width: 820, height: 400),
                minWindowSize: CGSize(width: 560, height: 300),
                captureMaxEdgePx: 720,
                isSinglePiP: false
            )
        case 3, 4:
            return SurfaceViewerGridSpec(
                columns: 2,
                rows: 2,
                idealWindowSize: CGSize(width: 840, height: 580),
                minWindowSize: CGSize(width: 580, height: 420),
                captureMaxEdgePx: 640,
                isSinglePiP: false
            )
        case 5, 6:
            return SurfaceViewerGridSpec(
                columns: 3,
                rows: 2,
                idealWindowSize: CGSize(width: 1060, height: 580),
                minWindowSize: CGSize(width: 720, height: 420),
                captureMaxEdgePx: 520,
                isSinglePiP: false
            )
        default:
            let rows = max(2, Int(ceil(Double(count) / 3.0)))
            return SurfaceViewerGridSpec(
                columns: 3,
                rows: rows,
                idealWindowSize: CGSize(width: 1080, height: 640),
                minWindowSize: CGSize(width: 720, height: 440),
                captureMaxEdgePx: 480,
                isSinglePiP: false
            )
        }
    }
}

// MARK: - Demand-Tiered Live Surface Viewer Controller (`0 Hz` when closed)

@MainActor
final class SurfaceViewerController: ObservableObject {
    /// Open string mode (`"all"` | `"subset"` | `"single"` — zero closed enums).
    @Published var viewMode: String = "all"
    @Published var selectedActorIDs: [String] = []
    @Published var focusedActorID: String? = nil
    @Published var showIdleZombies: Bool = false
    @Published var snapshots: [String: ActorGlanceSnapshot] = [:]
    @Published var isVisible: Bool = false

    private var refreshTask: Task<Void, Never>?
    private weak var appState: AppState?

    init(appState: AppState) {
        self.appState = appState
    }

    func activeStrip() -> ActiveActors.Strip {
        guard let state = appState else { return ActiveActors.Strip(visible: [], overflowCount: 0) }
        return ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    }

    /// Actors currently displayed in the grid (`1`, `K`, or `All`).
    func displayedActors() -> [ActorSeen] {
        let strip = activeStrip()
        let active = strip.visible
        if viewMode == "single", let focusedActorID,
           let single = (active + strip.idleZombies).first(where: { $0.id == focusedActorID }) {
            return [single]
        }
        if viewMode == "subset", !selectedActorIDs.isEmpty {
            let byID = Dictionary(uniqueKeysWithValues: (active + strip.idleZombies).map { ($0.id, $0) })
            let subset = selectedActorIDs.compactMap { byID[$0] }
            if !subset.isEmpty { return subset }
        }
        return active
    }

    func open(actors: [ActorSeen]) {
        if actors.count == 1, let only = actors.first {
            focusedActorID = only.id
            selectedActorIDs = [only.id]
            viewMode = "single"
        } else if actors.count >= 2 {
            selectedActorIDs = actors.map(\.id)
            focusedActorID = nil
            viewMode = "subset"
        } else {
            selectedActorIDs = []
            focusedActorID = nil
            viewMode = "all"
        }
        isVisible = true
        startLiveCaptureLoop()
    }

    func focusActor(_ actor: ActorSeen) {
        focusedActorID = actor.id
        viewMode = "single"
        triggerImmediateCapture()
    }

    func showAll() {
        focusedActorID = nil
        viewMode = "all"
        triggerImmediateCapture()
    }

    func showSubset() {
        guard !selectedActorIDs.isEmpty else {
            showAll()
            return
        }
        focusedActorID = nil
        viewMode = selectedActorIDs.count == 1 ? "single" : "subset"
        if selectedActorIDs.count == 1 { focusedActorID = selectedActorIDs.first }
        triggerImmediateCapture()
    }

    func stop() {
        isVisible = false
        refreshTask?.cancel()
        refreshTask = nil
    }

    private func triggerImmediateCapture() {
        guard isVisible else { return }
        startLiveCaptureLoop()
    }

    /// Demand-tiered off-main-thread thumbnail refresh ONLY while the viewer window is visible.
    /// `0 Hz` when closed (`stop()` cancels immediately).
    private func startLiveCaptureLoop() {
        refreshTask?.cancel()
        guard isVisible else { return }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, self.isVisible else { break }
                let targets = self.displayedActors()
                let spec = SurfaceViewerLayout.spec(forCount: targets.count)
                let maxEdge = spec.captureMaxEdgePx

                for actor in targets {
                    guard !Task.isCancelled, self.isVisible else { break }
                    if let snap = await ActorSurfaceGlanceCapturer.captureThumbnail(for: actor, maxEdgePx: maxEdge) {
                        self.snapshots[actor.id] = snap
                    }
                }
                // 2 Hz for single PiP, ~1 Hz for multi-tile grid to keep GPU/battery calm.
                let intervalMs = spec.isSinglePiP ? 500 : 1000
                try? await Task.sleep(for: .milliseconds(intervalMs))
            }
        }
    }
}

// MARK: - Resizable Floating `1 / K / All` Surface Viewer Window

@MainActor
final class SurfaceViewerWindowController: NSObject, NSWindowDelegate {
    private let state: AppState
    let controller: SurfaceViewerController
    private(set) var window: NSWindow?

    init(state: AppState) {
        self.state = state
        self.controller = SurfaceViewerController(appState: state)
        super.init()
    }

    func show(actors: [ActorSeen]) {
        controller.open(actors: actors)
        let displayed = controller.displayedActors()
        let spec = SurfaceViewerLayout.spec(forCount: max(1, displayed.count))

        if let existing = window {
            existing.appearance = state.appearanceMode.nsAppearance
            existing.minSize = spec.minWindowSize
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        let root = SurfaceViewerView(
            state: state,
            controller: controller,
            onClose: { [weak self] in self?.close() }
        )
        let host = NSHostingController(rootView: root)
        let w = NSWindow(contentViewController: host)
        w.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        w.title = ""
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isMovableByWindowBackground = true
        w.level = .floating
        w.isReleasedWhenClosed = false
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.appearance = state.appearanceMode.nsAppearance
        w.minSize = spec.minWindowSize
        w.setContentSize(spec.idealWindowSize)
        w.center()
        w.delegate = self
        w.setAccessibilityLabel("xdive live actor surfaces")
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        controller.stop()
        window?.orderOut(nil)
    }

    nonisolated func windowWillClose(_ notification: Notification) {
        Task { @MainActor [weak self] in
            self?.controller.stop()
        }
    }
}

// MARK: - Surface Viewer SwiftUI Content

struct SurfaceViewerView: View {
    @ObservedObject var state: AppState
    @ObservedObject var controller: SurfaceViewerController
    var onClose: () -> Void = {}

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.popoverShotStatic) private var shotStatic

    private var strip: ActiveActors.Strip {
        ActiveActors.strip(from: state.actors, connectedNames: state.connectedActorNames)
    }

    private var displayed: [ActorSeen] {
        controller.displayedActors()
    }

    private var spec: SurfaceViewerGridSpec {
        SurfaceViewerLayout.spec(forCount: max(1, displayed.count))
    }

    private var avatarKeys: [String: String] {
        PopoverView.distinctAvatarKeys(for: strip.visible + strip.idleZombies)
    }

    var body: some View {
        let isDark = colorScheme == .dark
        VStack(spacing: 0) {
            toolbarHeader

            Divider().overlay(P.hairline)

            if displayed.isEmpty {
                emptyState
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 14) {
                        let gridColumns = Array(
                            repeating: GridItem(.flexible(minimum: 220), spacing: 12),
                            count: spec.columns
                        )
                        LazyVGrid(columns: gridColumns, spacing: 12) {
                            ForEach(displayed, id: \.id) { actor in
                                ActorSurfaceTileView(
                                    actor: actor,
                                    avatarKey: avatarKeys[actor.id] ?? PopoverView.avatarIdentityKey(for: actor),
                                    connectedNames: state.connectedActorNames,
                                    snapshot: controller.snapshots[actor.id],
                                    isSinglePiP: spec.isSinglePiP,
                                    onTalk: { text in
                                        await state.steerActor(actor, text: text)
                                    },
                                    onDrop: { note in
                                        await state.sendQuickDrop(to: actor, text: note)
                                    },
                                    onOpenDraw: {
                                        state.openDrawingAndLayersToolbar()
                                    },
                                    onFocus: {
                                        if spec.isSinglePiP && strip.visible.count > 1 {
                                            controller.showAll()
                                        } else {
                                            controller.focusActor(actor)
                                        }
                                    }
                                )
                            }
                        }

                        if !strip.idleZombies.isEmpty {
                            quietZombiesDisclosure(strip.idleZombies)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .background(isDark ? Color(white: 0.08) : Color(white: 0.965))
    }

    private var toolbarHeader: some View {
        HStack(spacing: 10) {
            Spacer().frame(width: 58) // clear macOS traffic lights cleanly

            XdiveMark(size: 18)

            Text(headerTitle)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(P.ink)
                .lineLimit(1)

            Text("\(displayed.count) live")
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .foregroundStyle(P.ink3)
                .padding(.horizontal, 7)
                .frame(height: 20)
                .background(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(P.glassWell))

            Spacer(minLength: 8)

            // 1 / K / All selector pills (open string modes, zero closed enums)
            HStack(spacing: 2) {
                if let first = displayed.first {
                    viewerModeButton(
                        title: "1",
                        active: controller.viewMode == "single",
                        tooltip: "Single focused PiP surface"
                    ) {
                        controller.focusActor(first)
                    }
                }
                if controller.selectedActorIDs.count >= 2 && controller.selectedActorIDs.count < strip.visible.count {
                    viewerModeButton(
                        title: "\(controller.selectedActorIDs.count)",
                        active: controller.viewMode == "subset",
                        tooltip: "Show \(controller.selectedActorIDs.count) selected surfaces"
                    ) {
                        controller.showSubset()
                    }
                }
                viewerModeButton(
                    title: "All",
                    active: controller.viewMode == "all",
                    tooltip: "Show all active actor surfaces in an adaptive grid"
                ) {
                    controller.showAll()
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous).fill(P.glassWell))
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var headerTitle: String {
        if spec.isSinglePiP, let actor = displayed.first {
            return ActiveActors.shortName(for: actor.name)
        }
        return "Live surfaces"
    }

    private func viewerModeButton(title: String, active: Bool, tooltip: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .medium))
                .foregroundStyle(active ? P.ink : P.ink2)
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background {
                    if active {
                        TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
        }
        .buttonStyle(TactilePressStyle())
        .xdiveTooltip(tooltip, visibleTriggerLabel: title)
        .accessibilityLabel(tooltip)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "rectangle.on.rectangle.angled")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(P.ink3)
            Text("No active actors right now")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(P.ink)
            Text("Invite a teammate or start an AI session to see their live surfaces side-by-side here.")
                .font(T.callout)
                .foregroundStyle(P.ink3)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
            if !strip.idleZombies.isEmpty {
                quietZombiesDisclosure(strip.idleZombies)
                    .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private func quietZombiesDisclosure(_ zombies: [ActorSeen]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(Theme.Motion.snappy) {
                    controller.showIdleZombies.toggle()
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: controller.showIdleZombies ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text("Idle background terminals (\(zombies.count))")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(P.ink3)
            }
            .buttonStyle(.plain)
            .xdiveTooltip("Quiet background terminals hidden from your live strip")

            if controller.showIdleZombies {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(zombies, id: \.id) { z in
                        HStack(spacing: 8) {
                            Circle().fill(P.ink3.opacity(0.4)).frame(width: 6, height: 6)
                            Text(ActiveActors.shortName(for: z.name))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(P.ink2)
                            if let work = z.working_on, !work.isEmpty {
                                Text("· \(work)")
                                    .font(T.caption)
                                    .foregroundStyle(P.ink3)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("View") {
                                controller.focusActor(z)
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Inspect \(ActiveActors.shortName(for: z.name))", visibleTriggerLabel: "View")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous).fill(P.glassWell))
                    }
                }
            }
        }
        .padding(.top, 4)
    }
}

// MARK: - Single Actor Live Surface Tile (Live Frame or Calm Live Activity Card — NEVER a Black Box)

struct ActorSurfaceTileView: View {
    let actor: ActorSeen
    let avatarKey: String
    let connectedNames: Set<String>
    let snapshot: ActorGlanceSnapshot?
    let isSinglePiP: Bool
    let onTalk: (String) async -> Bool
    let onDrop: (String) async -> Bool
    let onOpenDraw: () -> Void
    let onFocus: () -> Void

    @ViewState private var activeComposer: String = "" // "" | "talk" | "drop"
    @ViewState private var draftText: String = ""
    @ViewState private var sending: Bool = false
    @ViewState private var flashNote: String? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var projection: ActorHoverGlanceProjection {
        ActorHoverGlanceProjection.make(
            for: actor,
            connectedNames: connectedNames,
            windowAppName: snapshot?.appName,
            windowTitle: snapshot?.windowTitle,
            hasLiveThumbnail: snapshot != nil
        )
    }

    private var statusColor: Color {
        switch projection.status {
        case .speaking: return P.canopy
        case .needsYou: return P.hold
        case .working: return P.landed
        case .idle: return P.ink3
        }
    }

    var body: some View {
        let isDark = colorScheme == .dark
        let cardShape = RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous)

        VStack(alignment: .leading, spacing: 0) {
            // Surface preview area (live window frame OR clean live activity canvas — never a black box)
            ZStack(alignment: .topLeading) {
                if let snapshot {
                    Image(decorative: snapshot.image, scale: 1.0)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: isSinglePiP ? 220 : 148, maxHeight: isSinglePiP ? 320 : 196)
                        .clipped()
                } else {
                    liveActivityCanvas(isDark: isDark)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: isSinglePiP ? 220 : 148, maxHeight: isSinglePiP ? 320 : 196)
                }

                // Subtle top-left status capsule
                HStack(spacing: 5) {
                    Circle().fill(statusColor).frame(width: 6, height: 6)
                    Text(projection.statusLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                }
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(P.glassBorder, lineWidth: 0.5))
                .padding(10)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card - 4, style: .continuous))
            .padding(6)

            // Footer: actor identity + quick Talk / Draw-Drop / Focus controls
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    ActorIdentityStack(
                        actorId: avatarKey,
                        size: 24,
                        status: projection.status,
                        speechLevel: actor.speaking ? 0.5 : 0,
                        provider: projection.providerSlug
                    )
                    VStack(alignment: .leading, spacing: 1) {
                        Text(projection.spokenName)
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(P.ink)
                            .lineLimit(1)
                        Text(projection.windowCaption ?? projection.contextLabel)
                            .font(.system(size: 10.5))
                            .foregroundStyle(P.ink3)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 6)

                    HStack(spacing: 4) {
                        tileActionButton(
                            icon: "bubble.left",
                            label: "Talk",
                            active: activeComposer == "talk",
                            tooltip: "Send a message to \(projection.spokenName)"
                        ) {
                            withAnimation(Theme.Motion.snappy) {
                                activeComposer = activeComposer == "talk" ? "" : "talk"
                            }
                        }

                        tileActionButton(
                            icon: "scribble.variable",
                            label: "Drop",
                            active: activeComposer == "drop",
                            tooltip: "Drop a note or draw on \(projection.spokenName)'s layer"
                        ) {
                            withAnimation(Theme.Motion.snappy) {
                                activeComposer = activeComposer == "drop" ? "" : "drop"
                            }
                        }

                        tileActionButton(
                            icon: isSinglePiP ? "square.grid.2x2" : "arrow.up.left.and.arrow.down.right",
                            label: isSinglePiP ? "Grid" : "Focus",
                            active: false,
                            tooltip: isSinglePiP ? "Return to multi-actor grid" : "Focus \(projection.spokenName) in PiP view",
                            action: onFocus
                        )
                    }
                }

                if !activeComposer.isEmpty {
                    HStack(spacing: 6) {
                        TextField(
                            activeComposer == "drop" ? "Drop note for \(projection.spokenName)…" : "Talk to \(projection.spokenName)…",
                            text: $draftText
                        )
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .onSubmit { submitComposer() }
                        .disabled(sending)

                        if activeComposer == "drop" {
                            Button("Draw") {
                                onOpenDraw()
                            }
                            .buttonStyle(SecondaryButton())
                            .xdiveTooltip("Open Drawing & Layers toolbar (⌘⇧D)", visibleTriggerLabel: "Draw")
                        }

                        Button(sending ? "…" : (activeComposer == "drop" ? "Drop" : "Send")) {
                            submitComposer()
                        }
                        .buttonStyle(PrimaryButton())
                        .disabled(sending || draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }

                if let flashNote {
                    Text(flashNote)
                        .font(T.caption)
                        .foregroundStyle(P.landed)
                }
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .padding(.top, 4)
        }
        .background(cardShape.fill(isDark ? Color(white: 0.13) : Color.white))
        .overlay(cardShape.strokeBorder(P.glassBorder, lineWidth: 0.75))
        .shadow(color: Color.black.opacity(isDark ? 0.25 : 0.06), radius: 6, y: 2)
    }

    private func liveActivityCanvas(isDark: Bool) -> some View {
        ZStack {
            LinearGradient(
                colors: isDark
                    ? [Color(white: 0.16), Color(white: 0.11)]
                    : [Color(red: 0.955, green: 0.962, blue: 0.975), Color(red: 0.925, green: 0.935, blue: 0.955)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(alignment: .leading, spacing: 10) {
                Spacer(minLength: 24)
                HStack(spacing: 8) {
                    Image(systemName: projection.contextIcon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(P.canopy)
                        .frame(width: 26, height: 26)
                        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(P.glassWell))
                    Text(projection.contextLabel)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(P.ink2)
                        .lineLimit(1)
                    Spacer()
                }
                Text(projection.activitySummary)
                    .font(.system(size: isSinglePiP ? 14 : 12.5, weight: .medium))
                    .foregroundStyle(P.ink)
                    .lineLimit(isSinglePiP ? 4 : 2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
            }
            .padding(14)
        }
    }

    private func tileActionButton(
        icon: String,
        label: String,
        active: Bool,
        tooltip: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(active ? P.ink : P.ink2)
            .padding(.horizontal, 7)
            .frame(height: 24)
            .buttonFace(primary: false, pressed: active, cornerRadius: Theme.Radius.chip)
        }
        .buttonStyle(TactilePressStyle())
        .xdiveTooltip(tooltip, visibleTriggerLabel: label)
        .accessibilityLabel("\(label) \(projection.spokenName)")
    }

    private func submitComposer() {
        let trimmed = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !sending else { return }
        let mode = activeComposer
        sending = true
        Task { @MainActor in
            let ok = mode == "drop" ? await onDrop(trimmed) : await onTalk(trimmed)
            sending = false
            draftText = ""
            activeComposer = ""
            flashNote = ok ? (mode == "drop" ? "Dropped to \(projection.spokenName)" : "Sent to \(projection.spokenName)") : "Queued locally"
            try? await Task.sleep(for: .milliseconds(1600))
            flashNote = nil
        }
    }
}
