import AppKit
import SwiftUI
import Testing

@testable import XdiveClient
import XdiveCore

// Every row of `agent-harnesses.json` at every size the app draws its icon, and what reading the icons costs.

private struct SheetRow: Decodable, Identifiable {
    let id: String
    let provider: String?
}

private func sheetRows() throws -> [SheetRow] {
    struct File: Decodable { let harnesses: [SheetRow]; let terminal_apps: [SheetRow] }
    let data = try #require(XdiveDataRegistry.discoverJSON(relativePath: "tools/route-model-calls/read-data/agent-harnesses.json"))
    let file = try JSONDecoder().decode(File.self, from: data)
    return file.harnesses + file.terminal_apps
}

private func cameFrom(_ source: AppIconSource) -> String {
    switch source {
    case .app(let path): "own icon of \((path as NSString).lastPathComponent)"
    case .logo(let brand): brand.assetName.map { "bundled logo \($0).png" } ?? "shared logo \(brand.rawValue) (provider-icons.json)"
    case .symbol: "plain symbol: no logo anywhere"
    }
}

/// Settings, setup and the Open-in list draw at 12 to 18 points; the circles beside a face are 20 to 28, the corner badge 13 and 18.
private struct Line: View {
    let row: SheetRow
    private let plain: [CGFloat] = [12, 15, 16, 17, 18]
    private let circles: [CGFloat] = [20, 22, 24, 26, 28]
    private let corners: [CGFloat] = [13, 18]

    var body: some View {
        HStack(spacing: 10) {
            Text(row.id).font(.system(size: 11)).frame(width: 130, alignment: .leading)
            ForEach(plain, id: \.self) { size in
                ProviderLogoView(provider: row.id, maker: row.provider, size: size).frame(width: 20)
            }
            ForEach(circles, id: \.self) { size in
                ProviderCircleBadge(name: row.id, size: size).frame(width: 30)
            }
            ForEach(corners, id: \.self) { size in
                ProviderCornerBadge(brand: ProviderBrand(row.id), badgeSize: size).frame(width: 20)
            }
            Text(cameFrom(AppIcons.shared.source(of: row.id, maker: row.provider)))
                .font(.system(size: 10)).foregroundStyle(Theme.Palette.ink2).frame(width: 270, alignment: .leading)
        }
        .frame(height: 30)
    }
}

private struct Sheet: View {
    let rows: [SheetRow]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(rows) { Line(row: $0) }
        }
        .padding(14)
        .foregroundStyle(Theme.Palette.ink)
        .background(Theme.Palette.surface)
    }
}

/// The circles as the list of AIs, the hover card and the notices show them.
private struct Faces: View {
    private let sizes: [CGFloat] = [22, 24, 28]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(["t3-code", "claude-code", "claude-desktop", "vscode", "cursor", "codex", "com.apple.Safari"], id: \.self) { app in
                HStack(spacing: 16) {
                    Text(app).font(.system(size: 11)).frame(width: 130, alignment: .leading)
                    ForEach(sizes, id: \.self) { size in
                        ActorIdentityStack(actorId: "Ada", size: size, harness: app, model: "openai")
                    }
                    LivingActorAvatar(actorId: "Ada", size: 40, provider: app)
                }
            }
        }
        .padding(14)
        .foregroundStyle(Theme.Palette.ink)
        .background(Theme.Palette.surface)
        .environment(\.livingAvatarStatic, true)
    }
}

/// The view as a window shows it, at two pixels a point. The window is never on the screen.
@MainActor
private func picture(_ view: some View, dark: Bool, to url: URL) async throws {
    _ = NSApplication.shared
    let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    host.display()
    await AppIcons.shared.settle()
    try await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    let bounds = host.bounds
    let bitmap = try #require(NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: Int(bounds.width) * 2, pixelsHigh: Int(bounds.height) * 2, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
    bitmap.size = bounds.size
    host.cacheDisplay(in: bounds, to: bitmap)
    try #require(bitmap.representation(using: .png, properties: [:])).write(to: url)
}

private func threadMs() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e6 }

@Suite(.serialized)
@MainActor
struct AppIconSheetTests {
    @Test func readingIconsNeverHoldsUpTheList() async throws {
        let rows = try sheetRows()
        let icons = AppIcons()
        var began = threadMs()
        let sources = rows.map { icons.source(of: $0.id, maker: $0.provider) }
        let cold = threadMs() - began
        began = threadMs()
        for _ in 0..<100 { for row in rows { _ = icons.source(of: row.id, maker: row.provider) } }
        let warm = (threadMs() - began) / Double(100 * rows.count)
        let paths = Set(sources.compactMap { source -> String? in
            if case .app(let path) = source { return path }
            return nil
        })
        began = threadMs()
        for path in paths { #expect(icons.picture(ofAppAt: path, size: 18) == nil, "read on the thread that draws") }
        let asked = threadMs() - began
        await icons.settle()
        began = threadMs()
        for path in paths {
            let icon = try #require(icons.picture(ofAppAt: path, size: 18))
            #expect(icon.representations.first?.pixelsWide == 36)
        }
        let kept = threadMs() - began
        print(String(format: "MEASURED deciding %d rows: %.1f ms the first time, %.4f ms each after", rows.count, cold, warm))
        print(String(format: "MEASURED %d app icons: %.2f ms of the drawing thread to ask, %.2f ms to take them once read", paths.count, asked, kept))
        #expect(asked < 20)
    }

    @Test(arguments: [false, true])
    func picturesOfEveryRow(_ dark: Bool) async throws {
        let rows = try sheetRows()
        for row in rows where !dark {
            print("MEASURED row \(row.id): \(cameFrom(AppIcons.shared.source(of: row.id, maker: row.provider)))")
        }
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        let scheme = dark ? "dark" : "light"
        for (page, start) in stride(from: 0, to: rows.count, by: 11).enumerated() {
            let some = Array(rows[start..<min(start + 11, rows.count)])
            try await picture(Sheet(rows: some), dark: dark, to: URL(fileURLWithPath: "\(folder)/rows-\(scheme)-\(page + 1).png"))
        }
        try await picture(Faces(), dark: dark, to: URL(fileURLWithPath: "\(folder)/faces-\(scheme).png"))
    }
}
