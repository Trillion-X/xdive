import AppKit
import SwiftUI
import XdiveClient
import XdiveCore

/// Lightweight, borderless, immediately clickable top-right Liquid Glass notification toast
/// with canonical 3-icon `[Avatar]⫘[Harness]⫘[Model]`, agent + session thread name,
/// tactile white buttons, and smooth slide/fade motion.
struct RoomToastMessage: Equatable, Identifiable {
    let id: String
    let speakerID: String
    let speakerName: String
    let provider: String?
    let harness: String?
    let model: String?
    let sessionTitle: String?
    let text: String
    let timestamp: Date
}

@MainActor
final class RoomMessageToastModel: ObservableObject {
    @Published var current: RoomToastMessage?
    @Published var isPresented: Bool = false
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
    private var hideOrderOutTask: Task<Void, Never>?
    var onReply: ((RoomToastMessage) -> Void)?

    private init() {}

    func show(
        id: String,
        speakerID: String,
        speakerName: String,
        provider: String?,
        harness: String? = nil,
        model: String? = nil,
        sessionTitle: String? = nil,
        text: String
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Never pop a toast for internal routing receipts, raw transport IDs, or dead-end stream stubs (L101).
        if trimmed.hasPrefix("Sent to ")
            || trimmed.localizedCaseInsensitiveContains("Start a live voice model or add a key")
            || trimmed.localizedCaseInsensitiveContains("no live stream server is listening") {
            return
        }
        let cleanName = ActiveActors.shortName(for: speakerName)
        let msg = RoomToastMessage(
            id: id.isEmpty ? UUID().uuidString : id,
            speakerID: speakerID,
            speakerName: cleanName.isEmpty ? "Peer" : cleanName,
            provider: provider,
            harness: harness,
            model: model,
            sessionTitle: sessionTitle,
            text: trimmed,
            timestamp: Date()
        )
        hideOrderOutTask?.cancel()
        hideOrderOutTask = nil
        self.model.current = msg
        presentPanel()
        withAnimation(.spring(response: 0.34, dampingFraction: 0.86)) {
            self.model.isPresented = true
        }
        scheduleDismiss()
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        withAnimation(.easeInOut(duration: 0.22)) {
            model.isPresented = false
        }
        hideOrderOutTask?.cancel()
        hideOrderOutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(240))
            guard let self, !Task.isCancelled, !self.model.isPresented else { return }
            self.model.current = nil
            self.panel?.orderOut(nil)
        }
    }

    private func scheduleDismiss() {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(12))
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
        let width: CGFloat = 368
        let height: CGFloat = 128
        let margin: CGFloat = 14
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
            p.hasShadow = false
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
        ZStack(alignment: .topTrailing) {
            if let msg = model.current {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        ActorIdentityStack(
                            actorId: msg.speakerID.isEmpty ? msg.speakerName : msg.speakerID,
                            size: 24,
                            status: .speaking,
                            provider: msg.provider,
                            harness: msg.harness,
                            model: msg.model
                        )

                        HStack(spacing: 4) {
                            Text(msg.speakerName)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .lineLimit(1)
                                .layoutPriority(2)
                            if let session = msg.sessionTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !session.isEmpty {
                                Text("· \(session)")
                                    .font(.system(size: 11, weight: .regular))
                                    .foregroundStyle(P.ink2)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(1)
                            }
                        }

                        Spacer(minLength: 4)

                        Button {
                            onReply(msg)
                        } label: {
                            Text("Reply")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(P.ink)
                                .padding(.horizontal, 10)
                                .frame(height: 24)
                                .background {
                                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                                }
                        }
                        .buttonStyle(TactilePressStyle())

                        Button(action: onDismiss) {
                            Image(systemName: "xmark")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(P.ink2)
                                .frame(width: 24, height: 24)
                                .background {
                                    TactileButtonFace(primary: false, pressed: false, cornerRadius: Theme.Radius.chip)
                                }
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
                .padding(.horizontal, 13)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .fill(colorScheme == .dark ? Color.black.opacity(0.46) : Color.white.opacity(0.72))
                        )
                        .shadow(
                            color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16),
                            radius: 16,
                            x: 0,
                            y: 8
                        )
                }
                .onHover(perform: onHoverChanged)
                .offset(x: model.isPresented ? 0 : 28)
                .opacity(model.isPresented ? 1 : 0)
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
    }
}
