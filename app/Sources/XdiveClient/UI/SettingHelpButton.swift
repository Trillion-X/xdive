import ScreenLookMacChrome
import SwiftUI
import TrillionScreens

/// One of the choices a setting has: its picture, its name and what it does.
public struct SettingHelpItem: Sendable, Equatable, Identifiable {
    public var id: String { label }
    public let symbol: String
    public let label: String
    public let detail: String

    public init(symbol: String, label: String, detail: String) {
        (self.symbol, self.label, self.detail) = (symbol, label, detail)
    }
}

/// What the `?` beside a setting says, in plain words.
public struct SettingHelpContent: Sendable, Equatable, Identifiable {
    public let id: String
    public let title: String
    public let summary: String?
    public let items: [SettingHelpItem]

    public init(id: String, title: String, summary: String? = nil, items: [SettingHelpItem] = []) {
        (self.id, self.title, self.summary, self.items) = (id, title, summary, items)
    }
}

public struct SettingHelpPopoverCard: View {
    public let content: SettingHelpContent

    public init(content: SettingHelpContent) {
        self.content = content
    }

    public var body: some View {
        MenuCard(content.title) {
            if let summary = content.summary {
                words(summary)
            }
            ForEach(content.items) { item in
                HStack(spacing: Theme.Space.s12) {
                    Image(systemName: item.symbol)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(Theme.Palette.ink)
                        .frame(width: 24)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.label).font(Theme.Typography.headline).foregroundStyle(Theme.Palette.ink)
                        words(item.detail)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func words(_ text: String) -> some View {
        Text(text).font(Theme.Typography.callout).foregroundStyle(Theme.Palette.ink2).fixedSize(horizontal: false, vertical: true)
    }
}

/// The `?` beside a setting. Its card opens under the pointer, and a click keeps it open.
public struct SettingHelpButton: View {
    public let content: SettingHelpContent

    /// One card at a time, across all pages.
    @ObservedObject private var group = Self.cards
    private static let cards = ScreenLookHoverPopoverGroup.xdive()

    @Environment(\.livingAvatarStatic) private var staticShot

    public init(_ content: SettingHelpContent) {
        self.content = content
    }

    public var body: some View {
        let isOpen = group.activeID == content.id
        Button { group.toggleClickPin(id: content.id) } label: {
            Image(systemName: isOpen ? "questionmark.circle.fill" : "questionmark.circle")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isOpen ? Theme.Palette.ink : Theme.Palette.ink3)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .screenLookHoverPopover(id: content.id, group: group, enabled: !staticShot, handlesTap: false) {
            ScreenOpener.open("screen:xdive/setting-help") { SettingHelpPopoverCard(content: content) }
        }
        .accessibilityLabel("Help for \(content.title)")
        .accessibilityHint(content.summary ?? content.items.map { "\($0.label): \($0.detail)" }.joined(separator: " "))
    }
}
