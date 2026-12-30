import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// Rows exactly as the service sends them for T3 chats: no name, a session title, two connections per chat.
@MainActor
@Suite struct RealRoomTilesTests {
    private func row(_ id: String, session: String, title: String?, name: String? = nil) -> [String: Any] {
        var row: [String: Any] = ["id": id, "session_id": session, "on_call": true, "provider": "mcp-stdio", "harness_id": "mcp-stdio", "lifecycle": "idle_ready"]
        row["session_title"] = title
        row["name"] = name
        return row
    }

    private func room(_ rows: [[String: Any]]) -> [ActorSeen] {
        let meta = Dictionary(uniqueKeysWithValues: ["s1", "s2"].map {
            ($0, HarnessSessionMetadata(title: nil, harnessID: "t3-code", model: "claude-opus-5-6"))
        })
        return ActiveActors.strip(from: ActiveActors.presentable(AppState.parseActors(from: rows), metadata: meta)).visible
    }

    @Test func unnamedChatsShowOnceWithTitleHarnessAndModel() throws {
        let peers = room([
            row("mcp_rust_1a_1", session: "s1", title: "Fix the bug in checkout"),
            row("mcp_rust_1a_2", session: "s1", title: "Fix the bug in checkout"),
            row("mcp_rust_1a_3", session: "s2", title: "Plan the week", name: "Ada"),
            row("mcp_rust_1a_4", session: "s3", title: nil),
        ])
        #expect(peers.map(\.id) == ["mcp_rust_1a_2", "mcp_rust_1a_3"])
        let first = try #require(peers.first), second = try #require(peers.last)
        #expect(ActiveActors.tileRows(for: first) == (nil, "Fix the bug in checkout"))
        #expect(ActiveActors.shortName(for: first.name) == "Fix the bug in checkout")
        #expect(ActiveActors.tileRows(for: second) == ("Ada", "Plan the week"))
        for peer in peers {
            let brands = ActiveActors.harnessAndModel(for: peer)
            #expect(brands.harness == "t3-code")
            #expect(brands.model == "anthropic")
        }
    }

    @Test func aLaterTitleReplacesTheEarlierOne() throws {
        let first = ActiveActors.presentable(AppState.parseActors(from: [row("mcp_rust_1a_1", session: "s1", title: "Old title")]), metadata: [:])
        let meta = ["s1": HarnessSessionMetadata(title: "New title", harnessID: "t3-code", model: nil)]
        let peer = try #require(ActiveActors.presentable(first, metadata: meta).first)
        #expect(peer.name == "New title")
        #expect(peer.sessionTitle == "New title")
    }
}
