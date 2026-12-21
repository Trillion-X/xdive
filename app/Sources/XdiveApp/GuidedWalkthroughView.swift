import SwiftUI
import XdiveClient

struct GuidedWalkthroughStep: Identifiable, Equatable {
    let id: String
    let symbol: String
    let title: String
    let detail: String
}

/// Interactive in-app walkthrough shown when the user clicks "Start tour"
/// (and immediately available even when the daemon tour runner is offline).
struct GuidedWalkthroughView: View {
    static let defaultSteps: [GuidedWalkthroughStep] = [
        GuidedWalkthroughStep(
            id: "popover",
            symbol: "sparkles",
            title: "Open xdive from the menu bar",
            detail: "Click the X icon or use your open shortcut to ask by voice or text, check active teammates, or expand Coordinator Chat."
        ),
        GuidedWalkthroughStep(
            id: "chat",
            symbol: "bubble.left.and.bubble.right",
            title: "Chat and mention teammates",
            detail: "Expand Coordinator Chat to follow replies live, mention any connected teammate with @, or resize the panel from its edges."
        ),
        GuidedWalkthroughStep(
            id: "layers",
            symbol: "square.stack.3d.up",
            title: "Organize screen layers",
            detail: "Use Layers in Settings to switch, solo, or drop GIFs, memes, and transparent stickers onto your active screen layer."
        ),
        GuidedWalkthroughStep(
            id: "sharing",
            symbol: "person.2.wave.2",
            title: "Share safely with anyone",
            detail: "Open Sharing to create a live share link, pick what you share, set an end rule, or paste a link to join someone else's screen."
        ),
        GuidedWalkthroughStep(
            id: "privacy",
            symbol: "hand.raised",
            title: "Stay in control of permissions",
            detail: "Review Microphone, Camera, Accessibility, and Screen Recording anytime in Privacy. Press Escape twice to stop immediately."
        ),
    ]

    let steps: [GuidedWalkthroughStep]
    var onClose: () -> Void
    @State private var index: Int = 0

    init(
        steps: [GuidedWalkthroughStep] = GuidedWalkthroughView.defaultSteps,
        onClose: @escaping () -> Void = {}
    ) {
        self.steps = steps.isEmpty ? Self.defaultSteps : steps
        self.onClose = onClose
    }

    private var currentStep: GuidedWalkthroughStep {
        steps[min(max(0, index), steps.count - 1)]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: currentStep.symbol)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(P.canopy)
                    .frame(width: 38, height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                            .fill(P.glassWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: Theme.Radius.button, style: .continuous)
                            .strokeBorder(P.glassBorder, lineWidth: 0.5)
                    )
                VStack(alignment: .leading, spacing: 2) {
                    Text("Guided tour · Step \(index + 1) of \(steps.count)")
                        .font(T.caption)
                        .foregroundStyle(P.ink3)
                    Text(currentStep.title)
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(P.ink)
                }
                Spacer(minLength: 0)
            }

            Text(currentStep.detail)
                .font(.system(size: 13))
                .foregroundStyle(P.ink2)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 6) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { idx, _ in
                    Capsule()
                        .fill(idx == index ? P.canopy : P.glassBorder)
                        .frame(width: idx == index ? 22 : 8, height: 5)
                }
                Spacer(minLength: 8)
                if index > 0 {
                    Button("Back") {
                        index -= 1
                    }
                    .buttonStyle(SecondaryButton())
                }
                if index < steps.count - 1 {
                    Button("Next") {
                        index += 1
                    }
                    .buttonStyle(PrimaryButton())
                } else {
                    Button("Done") {
                        onClose()
                    }
                    .buttonStyle(PrimaryButton())
                }
            }
        }
        .padding(22)
        .frame(width: 440)
        .background(P.surface)
        .animation(Theme.Motion.snappy, value: index)
    }
}
