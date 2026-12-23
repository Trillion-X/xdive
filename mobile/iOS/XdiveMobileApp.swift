import SwiftUI
import XdiveRoomKit

@main
struct XdiveMobileApp: App {
    private static let hostConfig = XdiveHostConfig(
        appDisplayName: "xdive",
        urlScheme: "xdive",
        defaultJoinOrigin: URL(string: "https://join.goxdive.com")!
    )

    @StateObject private var transport = RoomTransportClient(hostConfig: hostConfig)

    var body: some Scene {
        WindowGroup {
            LiveRoomStageView(transport: transport)
                .xdiveHostConfig(Self.hostConfig)
                .onAppear(perform: configureSession)
                .onOpenURL(perform: handleIncomingURL)
        }
    }

    private func configureSession() {
        let isDemo = CommandLine.arguments.contains("-xdive-room-demo")
        if isDemo {
            transport.loadInteractivePreview()
            return
        }
        transport.startPathMonitoring()
        if transport.snapshot == nil && transport.phase == .idle {
            transport.loadInteractivePreview()
        }
    }

    private func handleIncomingURL(_ url: URL) {
        Task {
            do {
                let link = try RoomFragmentLink.parse(url, defaultOrigin: Self.hostConfig.defaultJoinOrigin)
                try await transport.join(link: link)
            } catch {
                // Keep room stage open so the user can paste a valid fragment link or retry.
            }
        }
    }
}
