import SwiftUI
import XdiveClient
import XdiveCore

/// BUDAG generic collapsible multi-actor / swarm progress pills ("Alto-Obliterator").
///
/// Zero hardcoded roles, zero domain assumptions, zero inline hex colors:
/// - Renders ANY actor tree (humans, AI subagents, swarms, workflows, hardware) using
///   canonical `Screen Look` tokens (`ScreenLookMetrics`, `P.*`, `T.*`, `Theme.*`).
/// - Goes beyond coordinator-only UIs by letting the user click directly into ANY
///   individual actor to talk/steer it directly or open its live surface.
struct ActorProgressItem: Identifiable, Equatable, Sendable {
    let actor: ActorSeen
    let progress: Double? // nil = indeterminate / queued ("Next")
    let statusLabel: String
    let isActive: Bool

    var id: String { actor.id }

    static func from(actors: [ActorSeen]) -> [ActorProgressItem] {
        actors.compactMap { actor in
            if actor.is_idle_zombie == true { return nil }
            let rawTask = (actor.working_on ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isWorking = actor.speaking || !rawTask.isEmpty
            let pct = extractPercent(from: rawTask)
            let cleanedTask = cleanTaskLabel(rawTask, isSpeaking: actor.speaking, onCall: actor.isOnCall)
            return ActorProgressItem(
                actor: actor,
                progress: pct,
                statusLabel: cleanedTask,
                isActive: isWorking
            )
        }
    }

    static func extractPercent(from text: String) -> Double? {
        guard !text.isEmpty else { return nil }
        let pattern = #"(\d{1,3})\s*%"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text),
              let val = Int(text[range]),
              (0...100).contains(val)
        else { return nil }
        return Double(val) / 100.0
    }

    static func cleanTaskLabel(_ raw: String, isSpeaking: Bool, onCall: Bool) -> String {
        if isSpeaking { return "Speaking" }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty { return trimmed }
        return onCall ? "Standing by" : "Next"
    }
}

struct ActorProgressPillsView: View {
    let actors: [ActorSeen]
    var onFocusActor: (ActorSeen) -> Void
    var onOpenSurface: (ActorSeen) -> Void

    @State private var expanded: Bool = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [ActorProgressItem] {
        ActorProgressItem.from(actors: actors)
    }

    private var activeCount: Int {
        items.filter(\.isActive).count
    }

    var body: some View {
        if items.count >= 2 || activeCount >= 1 {
            VStack(alignment: .leading, spacing: 8) {
                // Compact horizontal pill strip (tap any pill to expand/collapse the full actor breakdown)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(items.prefix(6)) { item in
                            Button {
                                withAnimation(ScreenLookMetrics.confirmationSpring(reduceMotion: reduceMotion)) {
                                    expanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(item.isActive ? P.canopy : P.ink3.opacity(0.55))
                                        .frame(width: 6, height: 6)
                                    Text(item.actor.name)
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(P.ink)
                                        .lineLimit(1)
                                    if let pct = item.progress {
                                        Text("\(Int(round(pct * 100)))%")
                                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                                            .foregroundStyle(P.ink2)
                                    } else {
                                        Text(item.isActive ? "live" : "next")
                                            .font(.system(size: 10.5, weight: .medium))
                                            .foregroundStyle(P.ink3)
                                    }
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                        .fill(expanded ? P.surfaceRaised : P.glassWell)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: ScreenLookMetrics.nestedCornerRadius, style: .continuous)
                                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("\(item.actor.name), \(item.statusLabel)")
                        }
                    }
                }

                // Expandable calm drawer showing every actor/subagent with radial ring + direct factory-floor access
                if expanded {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Text("\(items.count) \(items.count == 1 ? "actor" : "actors")")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(P.ink)
                            if activeCount > 0 {
                                Text("· \(activeCount) working")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(P.ink2)
                            }
                            Spacer()
                            Button {
                                withAnimation(ScreenLookMetrics.confirmationSpring(reduceMotion: reduceMotion)) {
                                    expanded = false
                                }
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(P.ink3)
                                    .frame(width: 22, height: 22)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Collapse actor progress")
                        }

                        Divider()
                            .overlay(P.glassBorder)

                        VStack(spacing: 6) {
                            ForEach(items) { item in
                                HStack(spacing: 8) {
                                    Button {
                                        onFocusActor(item.actor)
                                    } label: {
                                        HStack(spacing: 8) {
                                            Text(item.actor.name)
                                                .font(.system(size: 12, weight: .semibold))
                                                .foregroundStyle(P.ink)
                                                .lineLimit(1)
                                            Text(item.statusLabel)
                                                .font(.system(size: 11.5))
                                                .foregroundStyle(P.ink2)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer(minLength: 4)
                                            progressRing(for: item)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Talk directly to \(item.actor.name)")

                                    Button {
                                        onOpenSurface(item.actor)
                                    } label: {
                                        Image(systemName: "macwindow")
                                            .font(.system(size: 11, weight: .medium))
                                            .foregroundStyle(P.ink2)
                                            .frame(width: 24, height: 24)
                                            .background(
                                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                    .fill(P.glassWell)
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .help("Open \(item.actor.name)'s live surface")
                                    .accessibilityLabel("Open \(item.actor.name)'s live surface")
                                }
                            }
                        }

                        Text("Each piece arrives as it lands — you are only interrupted when a decision needs you.")
                            .font(.system(size: 11))
                            .foregroundStyle(P.ink3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .background(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .fill(P.surfaceRaised)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: ScreenLookMetrics.cornerRadius, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.75)
                    )
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    @ViewBuilder
    private func progressRing(for item: ActorProgressItem) -> some View {
        HStack(spacing: 5) {
            if let pct = item.progress {
                Text("\(Int(round(pct * 100)))%")
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(P.ink2)
                ZStack {
                    Circle()
                        .stroke(P.glassBorder, lineWidth: 2)
                    Circle()
                        .trim(from: 0, to: max(0.05, min(1.0, pct)))
                        .stroke(P.canopy, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }
                .frame(width: 14, height: 14)
            } else if item.isActive {
                Circle()
                    .fill(P.canopy)
                    .frame(width: 7, height: 7)
            } else {
                Text("Next")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(P.ink3)
                Circle()
                    .stroke(P.ink3.opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [2, 2]))
                    .frame(width: 13, height: 13)
            }
        }
    }
}
