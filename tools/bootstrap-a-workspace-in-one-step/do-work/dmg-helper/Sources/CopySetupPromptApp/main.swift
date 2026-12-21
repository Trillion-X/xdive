import AppKit
import Foundation

/// Tiny (<80 KB) pure-Swift translocation-safe macOS helper shipped inside the 2-step DMG.
///
/// Works cleanly when macOS App Translocation runs the bundle from a randomized read-only path:
/// 1. Reads `ai_setup_prompt` from `Contents/Resources/bootstrap-manifest.json` if present,
///    falling back unconditionally to the compiled canonical prompt literal.
/// 2. Copies the prompt straight to `NSPasteboard.general` with zero Terminal windows,
///    zero network calls, and zero disk writes.
/// 3. Shows a crisp native macOS floating HUD confirmation pill that auto-dismisses.
private let compiledFallbackPrompt =
    "Set up xdive from https://goxdive.com/setup.md — verify the signed app, run xdive bootstrap --apply to wire native 34-tool Rust MCP and pointer-mount my existing rules/skills without copying, launch xdive, join my screen, and say hi out loud."

private struct ManifestSnippet: Decodable {
    let ai_setup_prompt: String?
}

private func canonicalSetupPrompt() -> String {
    if let resURL = Bundle.main.url(forResource: "bootstrap-manifest", withExtension: "json"),
       let data = try? Data(contentsOf: resURL),
       let parsed = try? JSONDecoder().decode(ManifestSnippet.self, from: data),
       let prompt = parsed.ai_setup_prompt?.trimmingCharacters(in: .whitespacesAndNewlines),
       !prompt.isEmpty {
        return prompt
    }
    return compiledFallbackPrompt
}

private func copyPromptToPasteboard(_ prompt: String) {
    let pb = NSPasteboard.general
    pb.clearContents()
    pb.setString(prompt, forType: .string)
}

private func installedXdiveAppURL() -> URL? {
    let fm = FileManager.default
    let candidates = [
        "/Applications/xdive.app",
        (NSHomeDirectory() as NSString).appendingPathComponent("Applications/xdive.app"),
    ]
    for path in candidates {
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
            return URL(fileURLWithPath: path)
        }
    }
    return nil
}

final class HUDAppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSPanel?
    private let prompt: String

    init(prompt: String) {
        self.prompt = prompt
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        copyPromptToPasteboard(prompt)

        let width: CGFloat = 396
        let height: CGFloat = 112
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        let origin = NSPoint(
            x: screenFrame.midX - width / 2,
            y: screenFrame.midY - height / 2 + 40
        )

        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: NSSize(width: width, height: height)),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .transient]

        let blur = NSVisualEffectView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        blur.material = .hudWindow
        blur.blendingMode = .behindWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = 18
        blur.layer?.masksToBounds = true
        blur.layer?.borderWidth = 0.75
        blur.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        let badge = NSImageView(frame: NSRect(x: 20, y: 38, width: 34, height: 34))
        if let sym = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: "Copied") {
            let cfg = NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)
            badge.image = sym.withSymbolConfiguration(cfg)
            badge.contentTintColor = .systemGreen
        }
        blur.addSubview(badge)

        let title = NSTextField(labelWithString: "AI setup prompt copied")
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.textColor = .labelColor
        title.frame = NSRect(x: 64, y: 64, width: width - 84, height: 22)
        blur.addSubview(title)

        let sub = NSTextField(wrappingLabelWithString: "Paste into Claude, Codex, Cursor, Antigravity, or any AI chat to finish setup.")
        sub.font = .systemFont(ofSize: 12.5, weight: .regular)
        sub.textColor = .secondaryLabelColor
        sub.frame = NSRect(x: 64, y: 20, width: width - 84, height: 38)
        blur.addSubview(sub)

        if let appURL = installedXdiveAppURL() {
            let btn = NSButton(title: "Open xdive", target: self, action: #selector(openXdive))
            btn.bezelStyle = .rounded
            btn.controlSize = .small
            btn.frame = NSRect(x: width - 106, y: 62, width: 88, height: 24)
            btn.toolTip = appURL.path
            blur.addSubview(btn)
        }

        p.contentView = blur
        p.alphaValue = 0
        p.orderFrontRegardless()
        self.panel = p

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            p.animator().alphaValue = 1
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.22
                p.animator().alphaValue = 0
            }, completionHandler: {
                NSApp.terminate(nil)
            })
        }
    }

    @objc private func openXdive() {
        if let url = installedXdiveAppURL() {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        }
        NSApp.terminate(nil)
    }
}

let args = Array(CommandLine.arguments.dropFirst())
let prompt = canonicalSetupPrompt()

if args.contains("--print-prompt") {
    FileHandle.standardOutput.write(Data((prompt + "\n").utf8))
    exit(0)
}

if args.contains("--copy-headless") {
    copyPromptToPasteboard(prompt)
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = HUDAppDelegate(prompt: prompt)
app.delegate = delegate
app.run()
