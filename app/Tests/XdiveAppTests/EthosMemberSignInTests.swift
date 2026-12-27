import AppKit
import CryptoKit
import Darwin
import Foundation
import ScreenLookMacChrome
import SwiftUI
import Testing
@testable import XdiveApp
@testable import XdiveClient
import XdiveCore

// MARK: - Local 127.0.0.1 Fake ethös Server (Hermetic — Zero External Requests)

/// Minimal HTTP/1.1 ethös test server on 127.0.0.1 implementing the exact live contract from
/// `ethos-world` (`api/auth.ts`, `api/_lib/auth.ts`, `tests/connect-ai.test.mjs`):
/// - `GET /.well-known/oauth-authorization-server/api/auth`
/// - `POST /api/auth/oauth2/register`
/// - `POST /api/auth/oauth2/token` (authorization_code with PKCE S256 + rotating refresh_token)
/// - `POST /api/room-pass` (200 pass, 401 signed_out, 403 not_a_member, 429 too_many, 503 offline)
private final class FakeEthosServer: @unchecked Sendable {
    enum PassBehavior {
        case member(server: String)
        case signedOutOnceThenMember(server: String)
        case signedOutAlways
        case notAMember
        case tooMany
        case serverDown
    }

    struct RecordedRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: String
    }

    private let listenFD: Int32
    let port: UInt16
    var origin: URL { URL(string: "http://127.0.0.1:\(port)")! }

    private let lock = NSLock()
    private var stopped = false
    private var requests: [RecordedRequest] = []
    private var registeredClients: [String: String] = [:] // client_id -> redirect_uri
    private var issuedCodes: [String: (clientID: String, challenge: String, redirectURI: String, resource: String)] = [:]
    private var activeAccessTokens: Set<String> = []
    private var validRefreshTokens: Set<String> = []
    private var usedRefreshTokens: Set<String> = []
    private var refreshCounter = 0
    private var passCalls = 0
    private var passBehavior: PassBehavior = .member(server: "https://join.ethos.test")
    private var failRefresh = false
    private var failDiscovery = false
    let memberEmail = "secret-member@ethos.test"

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeEthosServer", code: 1) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "FakeEthosServer", code: 2)
        }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard ok == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "FakeEthosServer", code: 3)
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: actual.sin_port)

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serveLoop()
        }
    }

    deinit { stop() }

    func stop() {
        let shouldClose = lock.withLock { () -> Bool in
            if stopped { return false }
            stopped = true
            return true
        }
        if shouldClose {
            Darwin.close(listenFD)
        }
    }

    func setPassBehavior(_ behavior: PassBehavior) {
        lock.withLock {
            passBehavior = behavior
            passCalls = 0
        }
    }

    func setFailRefresh(_ fail: Bool) {
        lock.withLock { failRefresh = fail }
    }

    func setFailDiscovery(_ fail: Bool) {
        lock.withLock { failDiscovery = fail }
    }

    var recorded: [RecordedRequest] {
        lock.withLock { requests }
    }

    /// Simulates the user approving the consent page in their browser and being redirected back to `redirect_uri`.
    func simulateBrowserApprove(authorizeURL: URL, denyError: String? = nil) throws -> URL {
        guard let comps = URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false) else {
            throw NSError(domain: "FakeEthosServer", code: 10)
        }
        let params = Dictionary(
            (comps.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let v = item.value else { return nil }
                return (item.name, v)
            },
            uniquingKeysWith: { first, _ in first }
        )
        let redirectURI = try #require(params["redirect_uri"])
        let state = try #require(params["state"])
        let clientID = try #require(params["client_id"])
        let challenge = try #require(params["code_challenge"])
        let method = try #require(params["code_challenge_method"])
        let scope = try #require(params["scope"])
        let resource = try #require(params["resource"])

        #expect(method == "S256")
        #expect(scope == "ethos.rooms offline_access")
        #expect(resource == "\(origin.absoluteString)/api/room-pass")

        var callbackComps = try #require(URLComponents(string: redirectURI))
        if let denyError {
            callbackComps.queryItems = [
                URLQueryItem(name: "error", value: denyError),
                URLQueryItem(name: "state", value: state),
            ]
        } else {
            let code = "code-\(UUID().uuidString.prefix(8))"
            lock.withLock {
                issuedCodes[code] = (clientID, challenge, redirectURI, resource)
            }
            callbackComps.queryItems = [
                URLQueryItem(name: "code", value: code),
                URLQueryItem(name: "state", value: state),
            ]
        }
        return try #require(callbackComps.url)
    }

    private func serveLoop() {
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            if Darwin.poll(&pfd, 1, 50) <= 0 { continue }
            var caddr = sockaddr_in()
            var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clen)
                }
            }
            if cfd < 0 { continue }
            handleConnection(cfd)
        }
    }

    private func handleConnection(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var expectedBodyLength: Int? = nil
        var headerEndIndex: Int? = nil

        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            data.append(chunk, count: n)
            if headerEndIndex == nil, let range = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEndIndex = range.upperBound
                let headerText = String(decoding: data[..<range.lowerBound], as: UTF8.self)
                for line in headerText.split(separator: "\r\n") {
                    let parts = line.split(separator: ":", maxSplits: 1)
                    if parts.count == 2 && parts[0].lowercased() == "content-length" {
                        expectedBodyLength = Int(parts[1].trimmingCharacters(in: .whitespaces))
                    }
                }
            }
            if let end = headerEndIndex {
                let bodyLen = data.count - end
                if bodyLen >= (expectedBodyLength ?? 0) { break }
            }
        }

        guard let end = headerEndIndex else { return }
        let headerText = String(decoding: data[..<(end - 4)], as: UTF8.self)
        let bodyText = String(decoding: data[end...], as: UTF8.self)
        let lines = headerText.split(separator: "\r\n")
        guard let reqLine = lines.first else { return }
        let parts = reqLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0])
        let path = String(parts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 {
                headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces)
            }
        }

        lock.withLock {
            requests.append(RecordedRequest(method: method, path: path, headers: headers, body: bodyText))
        }

        let (status, json) = route(method: method, path: path, headers: headers, body: bodyText)
        let payload = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let respHeader = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json",
            "Content-Length: \(payload.count)",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        var out = Data(respHeader.utf8)
        out.append(payload)
        _ = out.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, raw.count, 0)
        }
    }

    private func route(method: String, path: String, headers: [String: String], body: String) -> (String, [String: Any]) {
        let base = origin.absoluteString

        if method == "GET" && path == "/.well-known/oauth-authorization-server/api/auth" {
            if lock.withLock({ failDiscovery }) {
                return ("503 Service Unavailable", ["error": "offline"])
            }
            return ("200 OK", [
                "issuer": "\(base)/api/auth",
                "registration_endpoint": "\(base)/api/auth/oauth2/register",
                "authorization_endpoint": "\(base)/api/auth/oauth2/authorize",
                "token_endpoint": "\(base)/api/auth/oauth2/token",
                "name": "ethös",
            ])
        }

        if method == "POST" && path == "/api/auth/oauth2/register" {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
                  json["client_name"] as? String == "xDive",
                  json["application_type"] as? String == "native",
                  json["token_endpoint_auth_method"] as? String == "none",
                  let redirects = json["redirect_uris"] as? [String],
                  let firstRedirect = redirects.first,
                  firstRedirect.hasPrefix("http://127.0.0.1:") else {
                return ("400 Bad Request", ["error": "invalid_client_metadata"])
            }
            let clientID = "client-\(UUID().uuidString.prefix(8))"
            lock.withLock { registeredClients[clientID] = firstRedirect }
            return ("201 Created", ["client_id": clientID, "redirect_uris": redirects])
        }

        if method == "POST" && path == "/api/auth/oauth2/token" {
            let form = parseForm(body)
            let grantType = form["grant_type"] ?? ""
            let resource = form["resource"] ?? ""
            guard resource == "\(base)/api/room-pass" else {
                return ("400 Bad Request", ["error": "invalid_target"])
            }

            if grantType == "authorization_code" {
                guard let code = form["code"],
                      let verifier = form["code_verifier"],
                      let clientID = form["client_id"],
                      let redirectURI = form["redirect_uri"],
                      let issued = lock.withLock({ issuedCodes.removeValue(forKey: code) }),
                      issued.clientID == clientID,
                      issued.redirectURI == redirectURI else {
                    return ("400 Bad Request", ["error": "invalid_grant"])
                }
                let expectedChallenge = EthosMemberAuth.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8))))
                guard expectedChallenge == issued.challenge else {
                    return ("400 Bad Request", ["error": "invalid_grant", "error_description": "pkce mismatch"])
                }
                return lock.withLock {
                    refreshCounter += 1
                    let access = "atk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
                    let refresh = "rtk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
                    activeAccessTokens.insert(access)
                    validRefreshTokens.insert(refresh)
                    return ("200 OK", [
                        "access_token": access,
                        "refresh_token": refresh,
                        "token_type": "Bearer",
                        "expires_in": 900,
                        "scope": "ethos.rooms offline_access",
                    ])
                }
            }

            if grantType == "refresh_token" {
                if lock.withLock({ failRefresh }) {
                    return ("400 Bad Request", ["error": "invalid_grant"])
                }
                guard let oldRefresh = form["refresh_token"] else {
                    return ("400 Bad Request", ["error": "invalid_request"])
                }
                return lock.withLock {
                    guard validRefreshTokens.remove(oldRefresh) != nil else {
                        return ("400 Bad Request", ["error": "invalid_grant"])
                    }
                    usedRefreshTokens.insert(oldRefresh)
                    refreshCounter += 1
                    let access = "atk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
                    let nextRefresh = "rtk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
                    activeAccessTokens.insert(access)
                    validRefreshTokens.insert(nextRefresh)
                    return ("200 OK", [
                        "access_token": access,
                        "refresh_token": nextRefresh,
                        "token_type": "Bearer",
                        "expires_in": 900,
                        "scope": "ethos.rooms offline_access",
                    ])
                }
            }
            return ("400 Bad Request", ["error": "unsupported_grant_type"])
        }

        if method == "POST" && path == "/api/room-pass" {
            let authHeader = headers["authorization"] ?? ""
            guard authHeader.hasPrefix("Bearer ") else {
                return ("401 Unauthorized", ["error": "Sign in to ethös again.", "code": "signed_out"])
            }
            let token = String(authHeader.dropFirst("Bearer ".count))
            guard let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
                  let hostActor = json["host_actor"] as? String,
                  hostActor.range(of: #"^[\w.:@-]{1,80}$"#, options: .regularExpression) != nil else {
                return ("400 Bad Request", ["error": "bad host_actor", "code": "bad_host_actor"])
            }

            let decision: (String, [String: Any]) = lock.withLock {
                guard activeAccessTokens.contains(token) else {
                    return ("401 Unauthorized", ["error": "Sign in to ethös again.", "code": "signed_out"])
                }
                passCalls += 1
                switch passBehavior {
                case .member(let server):
                    return ("200 OK", [
                        "pass": "jws-secret-pass-\(passCalls).\(hostActor).sig",
                        "server": server,
                        "expires_in": 300,
                    ])
                case .signedOutOnceThenMember(let server):
                    if passCalls == 1 {
                        return ("401 Unauthorized", ["error": "Sign in to ethös again.", "code": "signed_out"])
                    }
                    return ("200 OK", [
                        "pass": "jws-secret-pass-\(passCalls).\(hostActor).sig",
                        "server": server,
                        "expires_in": 300,
                    ])
                case .signedOutAlways:
                    return ("401 Unauthorized", ["error": "Sign in to ethös again.", "code": "signed_out"])
                case .notAMember:
                    return ("403 Forbidden", ["error": "Rooms on ethös are for members. Join at ethos.house/join.", "code": "not_a_member"])
                case .tooMany:
                    return ("429 Too Many Requests", ["error": "Too many rooms in an hour. Try again later.", "code": "too_many"])
                case .serverDown:
                    return ("503 Service Unavailable", ["error": "Could not make a room pass. Try again.", "code": "pass_failed"])
                }
            }
            return decision
        }

        return ("404 Not Found", ["error": "not_found"])
    }

    private func parseForm(_ body: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in body.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            guard kv.count == 2 else { continue }
            let k = String(kv[0]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[0])
            let v = String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? String(kv[1])
            result[k] = v
        }
        return result
    }
}

private func makeIsolatedDefaults(_ tag: String) -> (UserDefaults, String) {
    let suite = "ai.xdive.tests.ethos.\(tag).\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    return (store, suite)
}

// MARK: - Complete R18 Proof Suite (All 7 Requirements + Light & Dark View Pictures)

@Suite(.serialized) struct EthosMemberSignInTests {

    // 1. One press, browser opens, allow, xDive in front again, room opens on ethös's server, persists after restart.
    @MainActor
    @Test func point1SignInBringsAppForwardOpensRoomOnEthosAndSurvivesRestart() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point1")
        defer { defaults.removePersistentDomain(forName: suite) }

        var activatedCount = 0
        var openedAuthURLs: [URL] = []

        let auth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                openedAuthURLs.append(url)
                Task.detached {
                    if let callbackURL = try? server.simulateBrowserApprove(authorizeURL: url) {
                        _ = try? await URLSession.shared.data(from: callbackURL)
                    }
                }
                return true
            },
            activateApp: { activatedCount += 1 },
            browserTimeout: 5
        )

        var sharePayloads: [[String: Any]] = []
        let share = LiveSurfaceShareController(
            ethosAuth: auth,
            transport: { payload in
                if (payload["op"] as? String) == "surface_share" {
                    sharePayloads.append(payload)
                    let origin = (payload["signal_url"] as? String) ?? "https://join.ethos.test"
                    return [
                        "ok": true,
                        "room_id": "room-ethos-live",
                        "signal_url": origin,
                        "public_url": "\(origin)/r/room-ethos-live#t=cap1&k=key1",
                        "reach_scope": "global",
                        "allow_default_copy_link": true,
                        "invites": ["link": ["join_url": "\(origin)/r/room-ethos-live#t=cap1&k=key1"]],
                    ]
                }
                return ["ok": true]
            },
            defaults: defaults
        )

        #expect(auth.state == .signedOut)
        let ok = await auth.signIn(hostActor: share.ethosHostActorID)
        #expect(ok)
        #expect(openedAuthURLs.count == 1)
        #expect(activatedCount == 1, "xDive must come back to front by itself after browser approval")
        #expect(auth.state.isConfirmedMember)
        #expect(share.isSharing)
        #expect(share.shareLink == "https://join.ethos.test/r/room-ethos-live#t=cap1&k=key1")

        let sent = try #require(sharePayloads.last)
        #expect(sent["signal_url"] as? String == "https://join.ethos.test")
        let sentPass = try #require(sent["room_pass"] as? String)
        #expect(sentPass.hasPrefix("jws-secret-pass-"))
        #expect(sent["host_actor"] as? String == share.ethosHostActorID)

        // Simulate app restart: brand new controller reading the same Keychain storage + defaults.
        let restarted = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { _ in Issue.record("Restarted app must not reopen browser"); return false },
            activateApp: {}
        )
        #expect(restarted.state.isConfirmedMember, "Member stays signed in after restart")
        #expect(restarted.hasSavedCredentials)
    }

    // 2. Non-member hears it in one plain sentence, keeps every free feature, room opens on this Mac.
    @MainActor
    @Test func point2NonMemberGetsOnePlainSentenceAndOpensRoomOnThisMac() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        server.setPassBehavior(.notAMember)
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point2")
        defer { defaults.removePersistentDomain(forName: suite) }

        let auth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                Task.detached {
                    if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                        _ = try? await URLSession.shared.data(from: cb)
                    }
                }
                return true
            },
            activateApp: {},
            browserTimeout: 5
        )

        var lastPayload: [String: Any] = [:]
        let share = LiveSurfaceShareController(
            ethosAuth: auth,
            transport: { payload in
                if (payload["op"] as? String) == "surface_share" {
                    lastPayload = payload
                    return [
                        "ok": true,
                        "room_id": "room-local-free",
                        "signal_url": "",
                        "reach_scope": "loopback",
                        "allow_default_copy_link": false,
                    ]
                }
                return ["ok": true]
            },
            defaults: defaults
        )

        let ok = await auth.signIn(hostActor: share.ethosHostActorID)
        #expect(!ok)
        #expect(auth.state == .notAMember)
        // One plain sentence, zero jargon
        let sentence = auth.state.inviteLine
        #expect(sentence.filter({ $0 == "." }).count == 1)
        #expect(sentence.lowercased().contains("free"))
        #expect(sentence.lowercased().contains("this mac"))
        #expect(lastPayload["room_pass"] == nil)
        #expect(lastPayload["signal_url"] == nil)
        #expect(lastPayload["preferred_route_id"] as? String == "loopback_this_mac_only")
        #expect(share.isSharing, "Non-member room still opens on this Mac as today")
    }

    // 3. When membership ends or user signs out, running room is NEVER cut off; next room opens on this Mac.
    @MainActor
    @Test func point3SignOutAndMembershipEndNeverCutOffRunningRoomAndNextRoomOpensLocally() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point3")
        defer { defaults.removePersistentDomain(forName: suite) }

        let auth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                Task.detached {
                    if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                        _ = try? await URLSession.shared.data(from: cb)
                    }
                }
                return true
            },
            activateApp: {},
            browserTimeout: 5
        )

        var sharePayloads: [[String: Any]] = []
        var stopCalls = 0
        let share = LiveSurfaceShareController(
            ethosAuth: auth,
            transport: { payload in
                let op = payload["op"] as? String ?? ""
                if op == "surface_stop" { stopCalls += 1; return ["ok": true] }
                if op == "surface_share" {
                    sharePayloads.append(payload)
                    let idx = sharePayloads.count
                    let isEthos = payload["room_pass"] != nil
                    return [
                        "ok": true,
                        "room_id": "room-\(idx)",
                        "signal_url": isEthos ? "https://join.ethos.test" : "",
                        "public_url": isEthos ? "https://join.ethos.test/r/room-\(idx)#t=c&k=k" : NSNull(),
                        "reach_scope": isEthos ? "global" : "loopback",
                        "allow_default_copy_link": isEthos,
                    ]
                }
                return ["ok": true]
            },
            defaults: defaults
        )

        // Start a live room as a member on ethös
        _ = await auth.signIn(hostActor: "ana")
        share.linkHandedOut()
        #expect(share.isLive)
        #expect(share.roomID == "room-1")

        // Sign out while room is running: room stays live and untouched!
        auth.signOut()
        #expect(share.isLive, "Signing out must never cut off a running room")
        #expect(share.roomID == "room-1")
        #expect(stopCalls == 0)

        // Next room opens on this Mac (no room_pass, preferred_route_id = loopback_this_mac_only)
        _ = await share.stopSharing()
        _ = await share.startSharing()
        let afterSignOut = try #require(sharePayloads.last)
        #expect(afterSignOut["room_pass"] == nil)
        #expect(afterSignOut["signal_url"] == nil)
        #expect(afterSignOut["preferred_route_id"] as? String == "loopback_this_mac_only")

        // Now test membership ending while a room is running
        _ = await auth.signIn(hostActor: "ana")
        share.linkHandedOut()
        let liveRoomID = share.roomID
        server.setPassBehavior(.notAMember)
        // Running room stays open while membership ended server-side
        #expect(share.isLive && share.roomID == liveRoomID)

        // Next room detects 403 not_a_member and falls back to this Mac cleanly
        _ = await share.stopSharing()
        _ = await share.startSharing()
        #expect(auth.state == .notAMember)
        let afterLapse = try #require(sharePayloads.last)
        #expect(afterLapse["room_pass"] == nil)
        #expect(afterLapse["preferred_route_id"] as? String == "loopback_this_mac_only")
    }

    // 4. Refresh key rotates & saves anew in Keychain each use; zero secrets in defaults, errors, brain keys, or report.
    @MainActor
    @Test func point4RefreshTokenRotatesInKeychainAndNoSecretEverLeaks() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point4")
        defer { defaults.removePersistentDomain(forName: suite) }

        let auth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                Task.detached {
                    if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                        _ = try? await URLSession.shared.data(from: cb)
                    }
                }
                return true
            },
            activateApp: {},
            browserTimeout: 5
        )

        #expect(await auth.signIn(hostActor: "ana"))
        let firstAccess = try #require(storage.read(account: EthosMemberAuth.accessTokenAccount))
        let firstRefresh = try #require(storage.read(account: EthosMemberAuth.refreshTokenAccount))

        // Trigger 401 once -> must refresh once, rotate refresh token in Keychain, and retry room-pass once!
        server.setPassBehavior(.signedOutOnceThenMember(server: "https://join.ethos.test"))
        let pass = try #require(await auth.requestRoomPass(hostActor: "ana"))
        let secondAccess = try #require(storage.read(account: EthosMemberAuth.accessTokenAccount))
        let secondRefresh = try #require(storage.read(account: EthosMemberAuth.refreshTokenAccount))

        #expect(secondAccess != firstAccess)
        #expect(secondRefresh != firstRefresh, "Rotated refresh token must be saved anew in Keychain")
        #expect(pass.server == "https://join.ethos.test")

        // Second consecutive refresh proves the newly saved refresh token is used and rotated again!
        let thirdAccess = try #require(await auth.refreshTokens())
        let thirdRefresh = try #require(storage.read(account: EthosMemberAuth.refreshTokenAccount))
        #expect(thirdAccess != secondAccess)
        #expect(thirdRefresh != secondRefresh)

        // Check zero leakage in UserDefaults, description, UI strings, brain env keys, and diagnostic report
        let defaultsDump = String(describing: defaults.dictionaryRepresentation())
        let secrets = [firstAccess, firstRefresh, secondAccess, secondRefresh, thirdAccess, thirdRefresh, pass.pass, server.memberEmail]
        for secret in secrets {
            #expect(!defaultsDump.contains(secret), "Secret leaked into UserDefaults")
            #expect(!String(describing: pass).contains(secret), "Secret leaked into EthosRoomPass.description")
            #expect(!auth.state.inviteLine.contains(secret), "Secret leaked into inviteLine")
            #expect(!auth.state.settingsSubtitle.contains(secret), "Secret leaked into settingsSubtitle")
        }

        // Keychain accounts must NEVER be passed to the brain / any AI, yet MUST be scrubbed from diagnostic reports!
        let state = AppState(store: defaults)
        state.savedKeyAccounts = { EthosMemberAuth.allKeychainAccounts }
        state.brainKeys = { accounts in
            Dictionary(uniqueKeysWithValues: accounts.compactMap { acc in
                storage.read(account: acc).map { (acc, $0) }
            })
        }
        for acc in EthosMemberAuth.allKeychainAccounts {
            #expect(!state.keyAccountsForBrain.contains(acc), "AI/brain must never receive ethös Keychain account \(acc)")
        }
        let report = state.diagnosticReport()
        for secret in secrets {
            #expect(!report.contains(secret), "Secret leaked into diagnosticReport")
        }
    }

    // 5. Calm state for every single outcome: signed out, not a member, too many, no connection, browser closed halfway, two presses at once.
    @MainActor
    @Test func point5EveryAnswerHasItsOwnCalmStateAndTwoPressesDedup() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point5")
        defer { defaults.removePersistentDomain(forName: suite) }

        // A. Browser closed halfway (timeout)
        let slowAuth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { _ in true }, // user closes browser tab; callback never arrives
            activateApp: {},
            browserTimeout: 0.15
        )
        #expect(await slowAuth.signIn() == false)
        #expect(slowAuth.state == .browserClosed)

        // B. Two presses at once: opens browser ONLY ONCE
        var openCount = 0
        var releaseCallback: (() -> Void)?
        let raceAuth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                openCount += 1
                releaseCallback = {
                    Task.detached {
                        if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                            _ = try? await URLSession.shared.data(from: cb)
                        }
                    }
                }
                return true
            },
            activateApp: {},
            browserTimeout: 5
        )
        let first = Task { @MainActor in await raceAuth.signIn() }
        for _ in 0..<40 where openCount == 0 {
            try? await Task.sleep(for: .milliseconds(15))
        }
        #expect(raceAuth.state == .waitingForBrowser)
        let second = await raceAuth.signIn()
        #expect(second == false, "Second concurrent press must not start a second flow")
        #expect(openCount == 1, "Browser must open only once for two presses at once")
        releaseCallback?()
        #expect(await first.value == true)
        #expect(raceAuth.state.isConfirmedMember)

        // C. 429 too_many
        server.setPassBehavior(.tooMany)
        #expect(await raceAuth.requestRoomPass(hostActor: "ana") == nil)
        #expect(raceAuth.state == .tooMany)

        // D. No connection / 503 offline (must preserve Keychain tokens!)
        server.setPassBehavior(.serverDown)
        #expect(await raceAuth.requestRoomPass(hostActor: "ana") == nil)
        #expect(raceAuth.state == .offline)
        #expect(raceAuth.hasSavedCredentials, "Temporary offline state must preserve saved Keychain keys")

        // E. 401 signed_out when refresh also fails -> sessionExpired (asks to sign in again)
        server.setPassBehavior(.signedOutAlways)
        server.setFailRefresh(true)
        #expect(await raceAuth.requestRoomPass(hostActor: "ana") == nil)
        #expect(raceAuth.state == .sessionExpired)
        #expect(!raceAuth.hasSavedCredentials)
    }

    // 6. Member card shows ONLY what ethös has confirmed — never fabricated locally on this Mac.
    @MainActor
    @Test func point6MemberCardShowsOnlyWhatEthosConfirmed() async throws {
        let server = try FakeEthosServer()
        defer { server.stop() }
        let storage = InMemoryEthosStorage()
        let (defaults, suite) = makeIsolatedDefaults("point6")
        defer { defaults.removePersistentDomain(forName: suite) }

        let state = AppState(store: defaults)
        state.ethosAuth = EthosAuthController(
            origin: server.origin,
            storage: storage,
            defaults: defaults,
            openBrowser: { url in
                Task.detached {
                    if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                        _ = try? await URLSession.shared.data(from: cb)
                    }
                }
                return true
            },
            activateApp: {},
            browserTimeout: 5
        )

        // Before signing in: card model MUST NOT claim membership or invent #0001
        let unconfirmed = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(!unconfirmed.isConfirmedMember)
        #expect(unconfirmed.memberNumber == nil)
        #expect(unconfirmed.memberName.isEmpty)

        // After ethös confirms via /api/room-pass: card reflects confirmed membership, still no fake #0001
        #expect(await state.ethosAuth.signIn())
        let confirmed = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(confirmed.isConfirmedMember)
        #expect(confirmed.memberName == "ethös member")
        #expect(confirmed.memberNumber == nil)

        // After sign-out: card immediately stops claiming membership
        state.ethosAuth.signOut()
        let signedOut = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(!signedOut.isConfirmedMember)
        #expect(signedOut.memberName.isEmpty)
    }

    // Visual Proof: Draw light & dark PNG pictures straight from the real SwiftUI views (no windows opened).
    @MainActor
    @Test func visualProofRendersAllFiveStatesLightAndDark() throws {
        _ = NSApplication.shared
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let shotsDir = repoRoot.appendingPathComponent("proof-shots")
        try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)

        let cases: [(name: String, state: EthosMemberState)] = [
            ("invite-signed-out", .signedOut),
            ("invite-waiting", .waitingForBrowser),
            ("invite-signed-in", .member(confirmedAt: Date())),
            ("invite-not-a-member", .notAMember),
            ("invite-offline", .offline),
        ]

        for entry in cases {
            let auth = EthosAuthController.preview(state: entry.state)
            let share = LiveSurfaceShareController.previewSample(active: true)
            let wiredShare = LiveSurfaceShareController(ethosAuth: auth, openWindows: { [] }, openApps: { ScreenKeepOutSnapshot(apps: [], windows: []) })
            wiredShare.isSharing = true
            wiredShare.shareLink = share.shareLink
            wiredShare.reachScope = "global"
            wiredShare.allowDefaultCopyLink = true

            for isDark in [false, true] {
                let scheme: ColorScheme = isDark ? .dark : .light
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                let card = InviteHoverPopoverView(
                    surfaceShare: wiredShare,
                    roomDisplayName: "Main",
                    controlSocketPort: 8765,
                    inviteCopied: .constant(false),
                    showShareQRPopover: .constant(false),
                    staticSnapshot: true
                )
                .background(P.surface)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous)
                        .strokeBorder(P.glassBorder, lineWidth: 0.75)
                )
                .shadow(color: Color.black.opacity(isDark ? 0.5 : 0.14), radius: 14, y: 8)
                .padding(20)
                .background(isDark ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color(red: 0.91, green: 0.89, blue: 0.85))
                .environment(\.colorScheme, scheme)

                // Use NSHostingView + cacheDisplay (same headless path as Shots.swift) so AppKit-backed
                // tooltip/anchor wrappers render cleanly without opening any window.
                let host = NSHostingView(rootView: card)
                host.appearance = appearance
                let fit = host.fittingSize
                let bounds = NSRect(origin: .zero, size: NSSize(width: max(240, ceil(fit.width)), height: max(160, ceil(fit.height))))
                host.frame = bounds
                host.layoutSubtreeIfNeeded()
                let rep = try #require(
                    NSBitmapImageRep(
                        bitmapDataPlanes: nil,
                        pixelsWide: Int(bounds.width * 2),
                        pixelsHigh: Int(bounds.height * 2),
                        bitsPerSample: 8,
                        samplesPerPixel: 4,
                        hasAlpha: true,
                        isPlanar: false,
                        colorSpaceName: .deviceRGB,
                        bytesPerRow: 0,
                        bitsPerPixel: 0
                    )
                )
                rep.size = bounds.size
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance {
                    host.cacheDisplay(in: bounds, to: rep)
                }
                let png = try #require(rep.representation(using: .png, properties: [:]))
                let file = shotsDir.appendingPathComponent("\(entry.name)-\(isDark ? "dark" : "light").png")
                try png.write(to: file, options: .atomic)
                #expect(png.count > 4_000)
            }
        }
    }
}
