import AppKit
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

/// The keys of a shortcut, each as the key it is.
struct ShortcutKeys: View {
    private let keys: [String], lit: Bool

    init(_ keys: [String], lit: Bool = false) { (self.keys, self.lit) = (keys, lit) }

    /// "⌥⌘K" is three keys, "⇧⌘Space" too.
    static func apart(_ shortcut: String) -> [String] {
        let signs = shortcut.prefix { "⌃⌥⇧⌘".contains($0) }, key = shortcut.dropFirst(signs.count)
        return signs.map(String.init) + (key.isEmpty ? [] : [String(key)])
    }

    var body: some View {
        HStack(spacing: Theme.Space.s4) {
            ForEach(Array(keys.enumerated()), id: \.offset) { Keycap(text: $1, lit: lit, raised: true, compact: true) }
        }
        .fixedSize()
        .accessibilityElement(children: .combine)
    }
}

/// Shows a shortcut and records a new one: press Change, then either a key combo
/// (e.g. ⌥⌘K) or a modifier-only chord (e.g. ⌃⌥ and release).
/// Esc cancels. A shortcut macOS already uses is refused with the reason;
/// a soft conflict (input source switching) is kept with a warning.
struct ShortcutRecorder: View {
    /// What it is for, said with each button, because "Change" alone stands on the page three times.
    var spokenName: String?
    var current: Shortcut?
    /// The other xdive shortcuts: a new one must differ from each.
    var others: [Shortcut?]
    var clearable: Bool
    /// Without a shortcut it listens as soon as it's there.
    var startsAtOnce = false
    var onSet: (Shortcut?) -> Void

    /// True while any recorder is actively listening for keys, so modifier-only
    /// hotkeys like ⌃⌥ do not fire while the user is re-recording them.
    static var isRecording = false

    @ViewState private var recording = false
    @ViewState private var monitor: Any?
    @ViewState private var problem: ShortcutRules.Conflict?
    @ViewState private var heldModifiers: Set<Shortcut.Modifier> = []
    @ViewState private var peakModifiers: Set<Shortcut.Modifier> = []

    private var displayedText: String {
        if recording {
            if !heldModifiers.isEmpty {
                return heldModifiers.sorted().map(\.symbol).joined()
            }
            return "Press keys"
        }
        return current?.display ?? "None"
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            HStack(spacing: 8) {
                if recording || current != nil {
                    ShortcutKeys(recording && heldModifiers.isEmpty ? ["Press keys"] : ShortcutKeys.apart(displayedText), lit: recording)
                }
                ScreenLookTactileButton(title: recording ? "Cancel" : current == nil ? "Add" : "Change", variant: .secondary, accessibilityLabelText: spokenName.map { "\(recording ? "Cancel" : current == nil ? "Add" : "Change") \($0)" }) { recording ? stop() : start() }
                if clearable, current != nil, !recording {
                    ScreenLookTactileButton(title: "Remove", variant: .secondary) {
                        problem = nil
                        onSet(nil)
                    }
                }
            }
            if let p = problem ?? current.flatMap({ ShortcutRules.conflict($0, others: others.compactMap { $0 }) }) {
                Text(p.message).font(T.caption).foregroundStyle(p.blocking ? P.cutaway : P.hold)
                    .multilineTextAlignment(.trailing).frame(maxWidth: 280, alignment: .trailing)
            }
        }
        .onAppear { if startsAtOnce, current == nil { start() } }
        .onDisappear { stop() }
    }

    func start() {
        problem = nil
        recording = true
        heldModifiers = []
        peakModifiers = []
        Self.isRecording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { e in
            let mods = Shortcut.modifiers(fromFlags: UInt64(e.modifierFlags.rawValue))
            if e.type == .flagsChanged {
                heldModifiers = mods
                if mods.count >= peakModifiers.count && !mods.isEmpty {
                    peakModifiers = mods
                } else if mods.isEmpty, peakModifiers.count >= 2 {
                    commit(Shortcut.modifierOnly(peakModifiers))
                } else if mods.isEmpty {
                    peakModifiers = []
                }
                return e
            }
            let s = Shortcut(keyCode: e.keyCode, modifiers: mods)
            if s.keyCode == Shortcut.escapeKeyCode && s.modifiers.isEmpty {
                stop()
                return nil
            }
            commit(s)
            return nil  // the recorded keys go nowhere else
        }
    }

    private func commit(_ s: Shortcut) {
        let c = ShortcutRules.conflict(s, others: others.compactMap { $0 })
        problem = c
        if !(c?.blocking ?? false) { onSet(s) }
        stop()
    }

    func stop() {
        recording = false
        heldModifiers = []
        peakModifiers = []
        Self.isRecording = false
        if let m = monitor { NSEvent.removeMonitor(m) }
        monitor = nil
    }
}
