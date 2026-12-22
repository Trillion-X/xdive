import XdiveClient
import SwiftUI

/// First-class History pane embedded inside Settings > History.
/// Uses `LazyVStack` + incremental 25-item pagination so large histories open instantaneously,
/// and renders crisp 1-line scannable rows with status pill + duration + click-to-expand full details.
struct SettingsHistoryPane: View {
    static let pageSize = 25

    @ObservedObject var state: AppState
    var onCompactTitleChange: ((Bool) -> Void)? = nil
    @ViewState var selection: String?
    @ViewState var query = ""
    @ViewState private var visibleLimit: Int = SettingsHistoryPane.pageSize
    @ViewState private var expandedTaskID: String?
    @ViewState private var copiedTaskID: String?
    @ViewState private var hoveredTaskID: String?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var filtered: [TaskRecord] {
        HistoryView.filter(state.tasks, matching: query)
    }

    var pagedTasks: [TaskRecord] {
        HistoryView.page(filtered, limit: visibleLimit)
    }

    var remainingCount: Int {
        max(0, filtered.count - pagedTasks.count)
    }

    var groups: [(String, [TaskRecord])] {
        HistoryView.grouped(pagedTasks)
    }

    var selectedTask: TaskRecord? {
        HistoryView.detailTask(from: state.tasks, matching: query, selection: selection)
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            LazyVStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
                SettingsPaneHeroHeader(pane: .history)

                if state.tasks.isEmpty {
                    emptyStateCard
                } else {
                    searchBarRow

                    if filtered.isEmpty {
                        noSearchMatchesCard
                    } else {
                        ForEach(groups, id: \.0) { group in
                            VStack(alignment: .leading, spacing: Theme.Space.s8) {
                                Text(group.0)
                                    .font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(P.ink3)
                                    .padding(.horizontal, Theme.Space.s4)

                                SettingsGroupCard {
                                    LazyVStack(alignment: .leading, spacing: 0) {
                                        ForEach(group.1) { task in
                                            let isExpanded = expandedTaskID == task.id
                                            historyListRow(task, isExpanded: isExpanded)
                                            if isExpanded {
                                                expandedTaskDetail(task)
                                                    .transition(.opacity.combined(with: .move(edge: .top)))
                                            }
                                        }
                                    }
                                }
                            }
                        }

                        if remainingCount > 0 {
                            loadMoreFooter
                        }
                    }
                }
            }
            .padding(.horizontal, SettingsMetrics.contentHorizontalPadding)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .modifier(SettingsScrollChromeModifier(onCompactTitleChange: onCompactTitleChange))
        .onChange(of: query) { _, _ in
            visibleLimit = Self.pageSize
        }
        .onAppear {
            if state.tasks.isEmpty {
                let loaded = HistoryStore.load()
                if !loaded.isEmpty {
                    state.tasks = loaded
                }
            }
            if selection == nil {
                selection = HistoryView.detailTask(from: state.tasks, matching: query, selection: nil)?.id
            }
        }
    }

    private func loadNextPage() {
        guard remainingCount > 0 else { return }
        visibleLimit += Self.pageSize
    }

    private var searchBarRow: some View {
        HStack(spacing: 10) {
            ScreenLookSearchField(prompt: "Search history", text: $query)

            Text(filtered.count == 1 ? "1 task" : "\(filtered.count) tasks")
                .font(T.caption.monospacedDigit())
                .foregroundStyle(P.ink3)
                .fixedSize()
        }
    }

    private var loadMoreFooter: some View {
        HStack {
            Spacer()
            ScreenLookTactileButton(
                title: "Load more (\(remainingCount) remaining)",
                symbol: "arrow.down.circle",
                variant: .secondary
            ) {
                loadNextPage()
            }
            Spacer()
        }
        .padding(.top, 2)
        .onAppear {
            loadNextPage()
        }
    }

    private var emptyStateCard: some View {
        SettingsGroupCard {
            VStack(spacing: 12) {
                SettingsSidebarIconTile(symbol: "clock.arrow.circlepath", selected: false, size: 36)
                VStack(spacing: 4) {
                    Text("No history yet")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(P.ink)
                    Text("Completed tasks and voice requests appear here automatically.")
                        .font(T.callout)
                        .foregroundStyle(P.ink2)
                        .multilineTextAlignment(.center)
                }
                ScreenLookTactileButton(title: "Start interactive tour", variant: .secondary) {
                    state.openInteractiveGuide()
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 36)
        }
    }

    private var noSearchMatchesCard: some View {
        SettingsGroupCard {
            VStack(spacing: 10) {
                Text("No tasks match \"\(query.trimmingCharacters(in: .whitespacesAndNewlines))\"")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(P.ink)
                ScreenLookTactileButton(title: "Clear search", variant: .secondary) {
                    query = ""
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.horizontal, SettingsMetrics.rowHorizontalPadding)
            .padding(.vertical, 28)
        }
    }

    private func statusBadge(for task: TaskRecord) -> (text: String, tone: Color, glyph: Step.Status) {
        if task.state == "active" {
            return ("Active", P.canopy, .active)
        }
        if task.landed {
            return ("Done", P.landed, .done)
        }
        return ("Failed", P.cutaway, .failed)
    }

    private func historyListRow(_ task: TaskRecord, isExpanded: Bool) -> some View {
        let isDark = colorScheme == .dark
        let isHovered = hoveredTaskID == task.id
        let badge = statusBadge(for: task)
        let conciseTitle = HistoryView.singleLineTitle(task.title)
        let subtitle = "\(task.started.formatted(date: .omitted, time: .shortened)) · \(task.mode.capitalized)"
            + (task.steps.isEmpty ? "" : " · \(task.steps.count) \(task.steps.count == 1 ? "step" : "steps")")

        return Button {
            withAnimation(Theme.Motion.snappy) {
                selection = task.id
                expandedTaskID = (expandedTaskID == task.id) ? nil : task.id
            }
        } label: {
            HStack(spacing: 10) {
                StepGlyph(status: badge.glyph)

                VStack(alignment: .leading, spacing: 2) {
                    Text(conciseTitle)
                        .font(.system(size: 13, weight: isExpanded ? .semibold : .medium))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(subtitle)
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                        .lineLimit(1)
                }

                Spacer(minLength: 10)

                HStack(spacing: 8) {
                    ScreenLookBadgePill(text: badge.text, tone: badge.tone)

                    Text(formatDuration(task.duration))
                        .font(T.mono.monospacedDigit())
                        .foregroundStyle(isExpanded ? P.ink : P.ink3)
                        .frame(minWidth: 42, alignment: .trailing)
                        .fixedSize()

                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(P.ink3)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(Theme.Motion.snappy, value: isExpanded)
                }
            }
            .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
            .padding(.vertical, ScreenLookMetrics.rowVerticalPadding)
            .frame(minHeight: ScreenLookMetrics.rowMinHeight)
            .background(
                isExpanded
                    ? (isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                    : (isHovered ? (isDark ? Color.white.opacity(0.04) : Color.black.opacity(0.025)) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { over in
            hoveredTaskID = over ? task.id : (hoveredTaskID == task.id ? nil : hoveredTaskID)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(conciseTitle), \(badge.text), \(formatDuration(task.duration))")
        .accessibilityAddTraits(isExpanded ? .isSelected : [])
    }

    private func expandedTaskDetail(_ task: TaskRecord) -> some View {
        let isDark = colorScheme == .dark
        let scale = max(1, task.steps.map(\.totalMs).max() ?? 1)
        let waited = task.steps.compactMap(\.waitedMs).reduce(0, +)
        let trimmedFullTitle = task.title.trimmingCharacters(in: .whitespacesAndNewlines)

        return VStack(alignment: .leading, spacing: 10) {
            Text(HistoryView.meta(task, waited: waited))
                .font(T.caption)
                .foregroundStyle(P.ink3)

            if trimmedFullTitle.count > 90 || trimmedFullTitle.contains("\n") {
                ScrollView(.vertical, showsIndicators: true) {
                    Text(trimmedFullTitle)
                        .font(T.callout)
                        .foregroundStyle(P.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 110)
                .padding(10)
                .background(
                    RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                        .fill(isDark ? Color.white.opacity(0.045) : Color.black.opacity(0.035))
                )
            }

            let currentPermissions = PermissionsModel.current
            if let failure = HistoryView.failureExplanation(
                for: task,
                screenRecordingGranted: currentPermissions.screenRecording,
                accessibilityGranted: currentPermissions.accessibility
            ) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(failure.reason)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(failure.nextStep)
                        .font(T.callout)
                        .foregroundStyle(P.ink2)
                        .fixedSize(horizontal: false, vertical: true)
                    if let pane = failure.settingsPane {
                        ScreenLookTactileButton(
                            title: "Open System Settings",
                            symbol: "gearshape",
                            variant: .secondary
                        ) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                        .fill(P.cutaway.opacity(isDark ? 0.14 : 0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                                .strokeBorder(P.cutaway.opacity(isDark ? 0.30 : 0.20), lineWidth: 0.75)
                        )
                )
            } else if !task.notes.isEmpty {
                Text(task.notes.joined(separator: " "))
                    .font(T.callout)
                    .foregroundStyle(P.ink2)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }

            if !task.steps.isEmpty {
                HistoryClockLegend()
                    .padding(.top, 2)

                VStack(spacing: 5) {
                    ForEach(Array(task.steps.enumerated()), id: \.1.id) { index, step in
                        compactActionRow(index + 1, step, scale: scale)
                    }
                }
            }

            HStack(spacing: 8) {
                Spacer(minLength: 0)
                ScreenLookTactileButton(title: "Preview replay", symbol: "play", variant: .secondary) {
                    state.mode = .dryRun
                    state.ask(task.title, replay: true)
                }

                ScreenLookTactileButton(
                    title: copiedTaskID == task.id ? "Copied" : "Copy log",
                    symbol: copiedTaskID == task.id ? "checkmark" : "doc.on.doc",
                    variant: .secondary,
                    isActive: copiedTaskID == task.id
                ) {
                    let log = task.steps.isEmpty
                        ? ([task.title] + task.notes).joined(separator: "\n")
                        : task.steps.map { "\(HistoryView.humanStepLabel(for: $0))\t\(String(format: "%.2f s", $0.totalMs / 1000))" }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(log, forType: .string)
                    withAnimation(ScreenLookMetrics.confirmationSpring(reduceMotion: reduceMotion)) {
                        copiedTaskID = task.id
                    }
                    let id = task.id
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(1800))
                        if copiedTaskID == id {
                            withAnimation(ScreenLookMetrics.confirmationSpring(reduceMotion: reduceMotion)) {
                                copiedTaskID = nil
                            }
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, ScreenLookMetrics.rowHorizontalPadding)
        .padding(.top, 4)
        .padding(.bottom, 12)
        .background(isDark ? Color.white.opacity(0.03) : Color.black.opacity(0.02))
    }

    private func compactActionRow(_ n: Int, _ s: Step, scale: Double) -> some View {
        let values = [s.see, s.send, s.think, s.act, s.app, s.check].map { $0 ?? 0 }
        let barWidth: Double = 140
        let stepLabel = HistoryView.humanStepLabel(for: s)
        return HStack(spacing: 8) {
            Text("\(n)")
                .font(T.mono)
                .foregroundStyle(P.ink3)
                .frame(width: 16, alignment: .leading)
            Text(stepLabel)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(P.ink)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: s.ok ? "checkmark" : "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(s.ok ? P.landed : P.cutaway)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 1) {
                    ForEach(0..<6, id: \.self) { i in
                        let w = max(0, values[i] / scale * barWidth)
                        if w > 0 {
                            if i == 3, let waited = s.waitedMs, waited > 0 {
                                let ww = min(w, waited / scale * barWidth)
                                HStack(spacing: 0) {
                                    RoundedRectangle(cornerRadius: 2).fill(HistoryView.clockColors[3]).frame(width: max(1, w - ww))
                                    Hatch().frame(width: ww).clipShape(RoundedRectangle(cornerRadius: 2))
                                }
                            } else {
                                RoundedRectangle(cornerRadius: 2).fill(HistoryView.clockColors[i]).frame(width: max(1.5, w))
                            }
                        }
                    }
                }
                .frame(width: barWidth, height: 8, alignment: .leading)
                if let waited = s.waitedMs, waited > 0 {
                    Text(String(format: "waited %.1f s", waited / 1000))
                        .font(.system(size: 9.5))
                        .foregroundStyle(P.hold)
                }
            }
            .help(zip(HistoryView.clockNames, values).map { "\($0) \(Int($1)) ms" }.joined(separator: "  "))
            Text(String(format: "%.2f s", s.totalMs / 1000))
                .font(T.monoStrong.monospacedDigit())
                .foregroundStyle(P.ink)
                .frame(width: 50, alignment: .trailing)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Action \(n), \(stepLabel), \(String(format: "%.1f", s.totalMs / 1000)) seconds")
    }
}

/// Shared compact six-clock legend for History timing bars.
struct HistoryClockLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<6, id: \.self) { i in
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 2).fill(HistoryView.clockColors[i]).frame(width: 8, height: 8)
                    Text(HistoryView.clockNames[i]).font(T.caption).foregroundStyle(P.ink2)
                }
            }
            HStack(spacing: 4) {
                Hatch().frame(width: 8, height: 8).clipShape(RoundedRectangle(cornerRadius: 2))
                Text("Waited").font(T.caption).foregroundStyle(P.ink2)
            }
        }
        .accessibilityHidden(true)
    }
}

/// Standalone History view & pure filtering/selection/pagination helpers preserved for compatibility and tests.
struct HistoryView: View {
    @ObservedObject var state: AppState
    @ViewState var selection: String?
    @ViewState var query = ""

    var filtered: [TaskRecord] {
        Self.filter(state.tasks, matching: query)
    }

    static func searchTerm(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func filter(_ tasks: [TaskRecord], matching query: String) -> [TaskRecord] {
        let term = searchTerm(query)
        return term.isEmpty ? tasks : tasks.filter { $0.title.localizedCaseInsensitiveContains(term) }
    }

    /// Returns the first `limit` records for fast incremental pagination without copying the full list.
    static func page(_ tasks: [TaskRecord], limit: Int) -> [TaskRecord] {
        let clamped = max(1, limit)
        guard tasks.count > clamped else { return tasks }
        return Array(tasks.prefix(clamped))
    }

    /// Collapses multiline or verbose prompt dumps into a clean, scannable single-line row title.
    static func singleLineTitle(_ raw: String, maxLength: Int = 96) -> String {
        let collapsed = raw
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !collapsed.isEmpty else { return "Untitled task" }
        guard collapsed.count > maxLength else { return collapsed }
        return String(collapsed.prefix(maxLength)).trimmingCharacters(in: .whitespaces) + "…"
    }

    static func grouped(_ tasks: [TaskRecord]) -> [(String, [TaskRecord])] {
        let cal = Calendar.current
        var today: [TaskRecord] = [], yesterday: [TaskRecord] = [], earlier: [TaskRecord] = []
        for t in tasks {
            if cal.isDateInToday(t.started) {
                today.append(t)
            } else if cal.isDateInYesterday(t.started) {
                yesterday.append(t)
            } else {
                earlier.append(t)
            }
        }
        return [("Today", today), ("Yesterday", yesterday), ("Earlier", earlier)].filter { !$0.1.isEmpty }
    }

    static func detailTask(from tasks: [TaskRecord], matching query: String, selection: String?) -> TaskRecord? {
        let visible = filter(tasks, matching: query)
        return visible.first { $0.id == selection } ?? visible.first { $0.state != "active" } ?? visible.first
    }

    static func meta(_ t: TaskRecord, waited: Double) -> String {
        let cal = Calendar.current
        let day = cal.isDateInToday(t.started) ? "Today" : cal.isDateInYesterday(t.started) ? "Yesterday"
            : t.started.formatted(.dateTime.day().month(.abbreviated))
        let stepsText: String
        if t.steps.isEmpty && !t.landed && t.state != "active" {
            stepsText = "No steps ran"
        } else {
            stepsText = "\(t.steps.count) \(t.steps.count == 1 ? "action" : "actions")"
        }
        var s = "\(day) \(t.started.formatted(date: .omitted, time: .shortened)) · \(t.mode.capitalized) · \(stepsText) · \(String(format: "%.1f s", t.duration))"
        if waited > 0 { s += String(format: ", %.1f s waiting for you", waited / 1000) }
        return s
    }

    struct FailureExplanation: Equatable {
        let reason: String
        let nextStep: String
        let settingsPane: String?
    }

    /// Translates failed-task technical notes (including legacy multi-reason missing-frame
    /// dumps) into one plain, honest reason and actionable next step.
    static func failureExplanation(
        for task: TaskRecord,
        screenRecordingGranted: Bool? = nil,
        accessibilityGranted: Bool? = nil
    ) -> FailureExplanation? {
        guard !task.landed, task.state != "active" else { return nil }
        let joined = task.notes.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = joined.lowercased()

        if lower.contains("no frames captured") || lower.contains("no frame captured") {
            if screenRecordingGranted == false {
                return FailureExplanation(
                    reason: "xdive didn't have Screen Recording permission to see your screen.",
                    nextStep: "Turn on Screen Recording for xdive in System Settings → Privacy & Security, then try again.",
                    settingsPane: "Privacy_ScreenCapture"
                )
            }
            if accessibilityGranted == false {
                return FailureExplanation(
                    reason: "xdive paused screen capture because Accessibility permission is off.",
                    nextStep: "Turn on Accessibility for xdive in System Settings → Privacy & Security, then try again.",
                    settingsPane: "Privacy_Accessibility"
                )
            }
            return FailureExplanation(
                reason: "Couldn't read your screen before this task timed out.",
                nextStep: "Permissions look enabled now. This can also happen if a password field is focused or no window is visible — click outside any password box and try again.",
                settingsPane: nil
            )
        }

        if !joined.isEmpty {
            return FailureExplanation(
                reason: "Task stopped before finishing.",
                nextStep: joined,
                settingsPane: nil
            )
        }

        if task.steps.isEmpty {
            return FailureExplanation(
                reason: "No steps ran before this task stopped.",
                nextStep: "Use Preview replay to test it safely, or ask again.",
                settingsPane: nil
            )
        }
        return nil
    }

    /// Plain human-readable description for a History step — never exposes raw pixel
    /// coordinate wire commands like `"click 852 116"` or `"move 400 200"`.
    static func humanStepLabel(for step: Step) -> String {
        let candidate = step.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty, !looksLikeRawCoordinates(candidate) {
            return candidate
        }
        let raw = step.line.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        if lower.hasPrefix("double_click") || lower.hasPrefix("double-click") { return "Double-clicked on screen" }
        if lower.hasPrefix("right_click") || lower.hasPrefix("right-click") { return "Right-clicked on screen" }
        if lower.hasPrefix("click") { return "Clicked on screen" }
        if lower.hasPrefix("move") { return "Moved the pointer" }
        if lower.hasPrefix("drag") { return "Dragged on screen" }
        if lower.hasPrefix("scroll") { return "Scrolled the screen" }
        if lower.hasPrefix("type") { return "Typed text" }
        if lower.hasPrefix("press") || lower.hasPrefix("key") { return "Pressed a key" }
        return candidate.isEmpty ? "Completed step" : candidate
    }

    private static func looksLikeRawCoordinates(_ text: String) -> Bool {
        let pattern = #"^(click|double[_-]?click|right[_-]?click|move|drag|scroll)\s+\d+(\s+\d+)+"#
        return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
    }

    static let clockNames = ["See", "Send", "Think", "Act", "App", "Check"]
    static let clockColors: [Color] = [P.ink3, P.ink3.opacity(0.5), P.canopy, P.canopyHi.opacity(0.6), P.sky, P.sky.opacity(0.45)]

    var body: some View {
        SettingsView(state: state, initialPane: .history)
    }
}

/// Amber diagonal stripes for time spent waiting on a confirmation.
struct Hatch: View {
    var body: some View {
        Canvas { ctx, size in
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(P.hold.opacity(0.25)))
            var x: CGFloat = -size.height
            while x < size.width {
                var p = Path()
                p.move(to: CGPoint(x: x, y: size.height))
                p.addLine(to: CGPoint(x: x + size.height, y: 0))
                ctx.stroke(p, with: .color(P.hold), lineWidth: 1.6)
                x += 4
            }
        }
    }
}
