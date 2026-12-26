import AppKit
import SwiftUI
import Testing

@testable import XdiveClient
import XdiveCore

// What is really drawn for an app, measured on its pixels against the icon macOS itself has for it.

private struct Catalog: Decodable {
    struct Row: Decodable {
        let id: String
        let category: String?
        let bundle_ids: [String]?
        let app_bundles: [String]?
    }
    let harnesses: [Row]
    let terminal_apps: [Row]
}

private let side: CGFloat = 32
private let pixels = 64

/// An image as 64×64 sRGB pixels, so two pictures can be compared byte for byte.
private func bytes(_ image: CGImage) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: pixels * pixels * 4)
    out.withUnsafeMutableBytes { raw in
        let context = CGContext(
            data: raw.baseAddress, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: pixels * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.draw(image, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    }
    return out
}

private func ownIcon(of app: URL) throws -> [UInt8] {
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
        hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSWorkspace.shared.icon(forFile: app.resolvingSymlinksInPath().path).draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    return bytes(try #require(bitmap.cgImage))
}

@MainActor
private func drawn(_ name: String) throws -> [UInt8] {
    let renderer = ImageRenderer(content: ProviderLogoView(provider: name, size: side).environment(\.colorScheme, .light))
    renderer.scale = 2
    return bytes(try #require(renderer.cgImage))
}

/// How far what is drawn for `name` is from the app's own icon, 0 to 255 a byte. An icon is read off the main thread, so it
/// is given a while to arrive.
@MainActor
private func distance(_ name: String, from app: URL) async throws -> Double {
    let own = try ownIcon(of: app)
    var distance = 255.0
    for _ in 0..<60 {
        let now = try drawn(name)
        distance = Double(zip(now, own).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }) / Double(own.count)
        if distance < 6 { break }
        try await Task.sleep(for: .milliseconds(50))
    }
    return distance
}

@Suite(.serialized)
@MainActor
struct AppIconTruthTests {
    @Test func bareMarksStayBareEvenWhenTheAppIsInstalled() throws {
        let path = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator")).path
        for (name, mark) in [("antigravity", ProviderBrand.antigravity), ("claude-desktop", .anthropic)] {
            #expect(AppIcons.shared.source(of: name, appPath: path) == .logo(mark))
        }
    }

    @Test func otherInstalledAppsShowTheirOwnIcon() async throws {
        let file = try #require(XdiveDataRegistry.discoverJSON(relativePath: "tools/route-model-calls/read-data/agent-harnesses.json"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: file)
        // Apps of the rows that are apps, and two that have no row at all.
        var apps: [(name: String, url: URL)] = []
        for row in catalog.harnesses + catalog.terminal_apps where row.category != "cli" || row.app_bundles?.isEmpty == false {
            if ["antigravity", "claude-desktop"].contains(row.id) { continue }
            if let url = (row.bundle_ids ?? []).compactMap({ NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }).first {
                apps.append((row.id, url))
            }
        }
        for unlisted in ["com.apple.calculator", "com.apple.Safari"] {
            apps.append((unlisted, try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: unlisted))))
        }
        var wrong: [String] = []
        for app in apps {
            let off = try await distance(app.name, from: app.url)
            print(String(format: "MEASURED %@ against %@: %.1f of 255 a byte", app.name, app.url.lastPathComponent, off))
            if off >= 6 { wrong.append(app.name) }
        }
        print("MEASURED installed apps showing their own icon: \(apps.count - wrong.count) of \(apps.count)")
        #expect(wrong.isEmpty)
    }

    /// Safari stands in the Applications folder as a link, and macOS puts an arrow on a link's icon.
    @Test func anAppReachedThroughALinkHasNoArrow() async throws {
        let app = try #require(NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.calculator"))
        let link = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).app")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: app)
        defer { try? FileManager.default.removeItem(at: link) }
        _ = AppIcons.shared.picture(ofAppAt: link.path, size: side)
        await AppIcons.shared.settle()
        let picture = try #require(AppIcons.shared.picture(ofAppAt: link.path, size: side)?.cgImage(forProposedRect: nil, context: nil, hints: nil))
        #expect(try bytes(picture) == ownIcon(of: app))
    }

    @Test func nothingIsEverLettersOnAColour() throws {
        // No logo of these exists anywhere in the app: they get a plain symbol.
        var coloured: [String] = []
        let names = ["Zorblax Studio", "harnessrouter-uhp", "custom-a2a", "custom-mcp"]
        for name in names {
            let now = try drawn(name)
            let tinted = stride(from: 0, to: now.count, by: 4).filter { at in
                let colour = now[at..<at + 3]
                return now[at + 3] > 20 && Int(colour.max()!) - Int(colour.min()!) > 40
            }
            print("MEASURED \(name): \(tinted.count) coloured pixels")
            if tinted.count > 40 { coloured.append(name) }
        }
        #expect(coloured.isEmpty)
    }

    @Test func theLogosAllToolsShareAreDrawnHereToo() {
        for name in ["cline", "roo-code", "mastra", "amp", "github-copilot-cli"] {
            #expect(ProviderBrand.resolve(name).flatMap { ProviderLogoAssets.image(for: $0) } != nil, "\(name)")
        }
    }
}
