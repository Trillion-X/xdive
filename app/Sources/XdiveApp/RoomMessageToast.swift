import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

/// Lightweight, immediately clickable top-right Liquid Glass notification toast for live room peer messages.
/// Never click-through (`ignoresMouseEvents = false`) so the user can click Reply or Dismiss without `⌘⇧D`.
struct RoomToastMessage: Equatable, Identifiable {
    let id: String
    let speakerID: String
    let speakerName: String
    let provider: String?
    let text: String
    let timestamp: Date
}

@MainActor
final class RoomMessageToastModel: ObservableObject {
    @Published var current: RoomToastMessage?
    @Published var isHovered: Bool = false
}

final class RoomMessageToastPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class RoomMessageToastController {
    static let shared = RoomMessageToastController()

    private let model = RoomMessageToastModel()
    private var panel: RoomMessageToastPanel?
    private var dismissTask: Task<Void, Never>?
    var onReply: ((RoomToastMessage) -> Void)?

    private init() {}

    func show(
        id: String,
        speakerID: String,
        speakerName: String,
        provider: String?,
        text: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let cleanName = ActiveActors.shortName(for: speakerName)
        let msg = RoomToastMessage(
            id: id.isEmpty ? UUID().uuidString : id,
            speakerID: speakerID,
            speakerName: cleanName.isEmpty ? "Peer" : cleanName,
            provider: provider,
            text: trimmed,
            timestamp: Date()
        )
        model.current = msg
        presentPanel()
        scheduleDismiss()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        model.current = nil
        panel?.orderOut(nil)
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard let self, !Task.isCancelled else { return }
            if self.model.isHovered {
                self.scheduleDismiss()
                return
            }
            self.dismiss()
        }
    }

    private func presentPanel() {
        let screen = NSScreen.main ?? NSScreen.screens.first
        let visible = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 332
        let height: CGFloat = 112
        let margin: CGFloat = 16
        let origin = CGPoint(
            x: visible.maxX - width - margin,
            y: visible.maxY - height - margin
        )
        let frame = NSRect(origin: origin, size: NSSize(width: width, height: height))

        if panel == nil {
            let p = RoomMessageToastPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.ignoresMouseEvents = false
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
            p.hidesOnDeactivate = false
            let root = RoomMessageToastView(
                model: model,
                onReply: { [weak self] msg in
                    self?.dismiss()
                    self?.onReply?(msg)
                },
                onDismiss: { [weak self] in
                    self?.dismiss()
                },
                onHoverChanged: { [weak self] hovered in
                    self?.model.isHovered = hovered
                    if !hovered {
                        self?.scheduleDismiss()
                    }
                }
            )
            let host = NSHostingController(rootView: root)
            p.contentViewController = host
            panel = p
        }

        if let p = panel {
            p.setFrame(frame, display: true)
            p.orderFrontRegardless()
        }
    }
}

private struct RoomMessageToastView: View {
    @ObservedObject var model: RoomMessageToastModel
    let onReply: (RoomToastMessage) -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let msg = model.current {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    LivingActorAvatar(
                        actorId: msg.speakerID.isEmpty ? msg.speakerName : msg.speakerID,
                        size: 22,
                        speaking: true,
                        showCornerBadge: false
                    )

                    Text(msg.speakerName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(P.ink)
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Button {
                        onReply(msg)
                    } label: {
                        Text("Reply")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(P.canopy)
                            .padding(.horizontal, 8)
                            .frame(height: 22)
                            .glassControlFace(elevated: true, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle())

                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(P.ink3)
                            .frame(width: 22, height: 22)
                            .glassControlFace(elevated: false, cornerRadius: Theme.Radius.chip)
                    }
                    .buttonStyle(TactilePressStyle(isIcon: true))
                    .accessibilityLabel("Dismiss message")
                }

                Text(msg.text)
                    .font(.system(size: 12, weight: .regular))
                    .foregroundStyle(P.ink2)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.ultraThinMaterial)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(colorScheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.65))
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(P.hairline, lineWidth: 1)
                    )
            }
            .onHover(perform: onHoverChanged)
            .padding(4)
        }
    }
}
