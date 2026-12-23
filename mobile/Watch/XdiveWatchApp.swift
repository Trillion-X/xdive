import SwiftUI
import WatchConnectivity
import XdiveRoomKit

@main
struct XdiveWatchApp: App {
    private static let hostConfig = XdiveHostConfig(
        appDisplayName: "xdive",
        urlScheme: "xdive",
        defaultJoinOrigin: URL(string: "https://join.goxdive.com")!
    )

    private let vault = WatchRoomTokenVault(service: hostConfig.keychainService)
    @StateObject private var transport: RoomTransportClient
    @StateObject private var bridge: WatchTokenHandoffBridge

    init() {
        let transport = RoomTransportClient(hostConfig: Self.hostConfig)
        let vault = WatchRoomTokenVault(service: Self.hostConfig.keychainService)
        _transport = StateObject(wrappedValue: transport)
        _bridge = StateObject(wrappedValue: WatchTokenHandoffBridge(vault: vault, transport: transport))
    }

    var body: some Scene {
        WindowGroup {
            WatchRoomDeckView(transport: transport, vault: vault)
                .xdiveHostConfig(Self.hostConfig)
                .onAppear {
                    let isDemo = CommandLine.arguments.contains("-xdive-watch-demo")
                    if isDemo || (transport.snapshot == nil && transport.phase == .idle) {
                        transport.loadInteractivePreview()
                    }
                    bridge.activate()
                }
        }
    }
}

private final class WatchTokenHandoffBridge: NSObject, ObservableObject, WCSessionDelegate {
    private let vault: WatchRoomTokenVault
    private let transport: RoomTransportClient

    init(vault: WatchRoomTokenVault, transport: RoomTransportClient) {
        self.vault = vault
        self.transport = transport
    }

    func activate() {
        guard WCSession.isSupported() else { return }
        let session = WCSession.default
        session.delegate = self
        session.activate()
    }

    func session(_ session: WCSession, activationDidCompleteWith activationState: WCSessionActivationState, error: Error?) {}

    func session(_ session: WCSession, didReceiveUserInfo userInfo: [String: Any] = [:]) {
        guard let record = WatchRoomTokenRecord.from(userInfo: userInfo),
              let origin = URL(string: record.originURL) else { return }
        _ = vault.save(record)
        Task { @MainActor in
            await transport.connect(roomID: record.roomID, origin: origin, bearerToken: record.watchRoomToken)
        }
    }
}
