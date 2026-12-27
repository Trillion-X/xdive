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
import struct XdiveRoomKit.RoomFragmentLink

// MARK: - Local 127.0.0.1 Fake ethös Server (Hermetic — Zero External Requests)

private final class FakeEthosServer: @unchecked Sendable {
    enum PassBehavior {
        case member(server: String, name: String?)
        case signedOutOnceThenMember(server: String, name: String?)
        case signedOutAlways, notAMember, tooMany, serverDown
    }

    private let listenFD: Int32
    let port: UInt16
    var origin: URL { URL(string: "http://127.0.0.1:\(port)")! }
    let memberEmail = "secret-member@ethos.test"

    private let lock = NSLock()
    private var stopped = false, failRefresh = false
    private var issuedCodes: [String: (clientID: String, challenge: String, redirectURI: String)] = [:]
    private var activeAccess: Set<String> = [], validRefresh: Set<String> = []
    private var refreshCounter = 0, passCalls = 0
    private var passBehavior: PassBehavior = .member(server: "https://join.ethos.test", name: "Ana")

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "FakeEthosServer", code: 1) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else { Darwin.close(fd); throw NSError(domain: "FakeEthosServer", code: 2) }
        var actual = sockaddr_in(); var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }) == 0 else { Darwin.close(fd); throw NSError(domain: "FakeEthosServer", code: 3) }
        (self.listenFD, self.port) = (fd, UInt16(bigEndian: actual.sin_port))
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in self?.serveLoop() }
    }

    deinit { stop() }
    func stop() { if lock.withLock({ let ok = !stopped; stopped = true; return ok }) { Darwin.close(listenFD) } }
    func setPassBehavior(_ b: PassBehavior) { lock.withLock { passBehavior = b; passCalls = 0 } }
    var requests: Int { lock.withLock { passCalls } }
    func setFailRefresh(_ v: Bool) { lock.withLock { failRefresh = v } }

    func simulateBrowserApprove(authorizeURL: URL, denyError: String? = nil) throws -> URL {
        let comps = try #require(URLComponents(url: authorizeURL, resolvingAgainstBaseURL: false))
        let q = Dictionary((comps.queryItems ?? []).compactMap { i in i.value.map { (i.name, $0) } }, uniquingKeysWith: { a, _ in a })
        let redirectURI = try #require(q["redirect_uri"]), state = try #require(q["state"])
        let clientID = try #require(q["client_id"]), challenge = try #require(q["code_challenge"])
        #expect(q["code_challenge_method"] == "S256")
        #expect(q["scope"] == "ethos.rooms offline_access")
        #expect(q["resource"] == "\(origin.absoluteString)/api/room-pass")
        var cb = try #require(URLComponents(string: redirectURI))
        if let denyError {
            cb.queryItems = [URLQueryItem(name: "error", value: denyError), URLQueryItem(name: "state", value: state)]
        } else {
            let code = "code-\(UUID().uuidString.prefix(8))"
            lock.withLock { issuedCodes[code] = (clientID, challenge, redirectURI) }
            cb.queryItems = [URLQueryItem(name: "code", value: code), URLQueryItem(name: "state", value: state)]
        }
        return try #require(cb.url)
    }

    private func serveLoop() {
        while !lock.withLock({ stopped }) {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            guard Darwin.poll(&pfd, 1, 50) > 0 else { continue }
            var caddr = sockaddr_in(); var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &caddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(listenFD, $0, &clen) }
            }
            if cfd >= 0 { handleConnection(cfd) }
        }
    }

    private func handleConnection(_ fd: Int32) {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var data = Data(), chunk = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Int? = nil, contentLen = 0
        while true {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { break }
            data.append(chunk, count: n)
            if headerEnd == nil, let r = data.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = r.upperBound
                for line in String(decoding: data[..<r.lowerBound], as: UTF8.self).split(separator: "\r\n") {
                    let kv = line.split(separator: ":", maxSplits: 1)
                    if kv.count == 2 && kv[0].lowercased() == "content-length" {
                        contentLen = Int(kv[1].trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let end = headerEnd, data.count - end >= contentLen { break }
        }
        guard let end = headerEnd else { return }
        let lines = String(decoding: data[..<(end - 4)], as: UTF8.self).split(separator: "\r\n")
        let reqParts = (lines.first ?? "").split(separator: " ")
        guard reqParts.count >= 2 else { return }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let kv = line.split(separator: ":", maxSplits: 1)
            if kv.count == 2 { headers[kv[0].lowercased()] = kv[1].trimmingCharacters(in: .whitespaces) }
        }
        let (status, json) = route(String(reqParts[0]), String(reqParts[1]), headers, String(decoding: data[end...], as: UTF8.self))
        let payload = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        let resp = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(payload.count)\r\nConnection: close\r\n\r\n"
        var out = Data(resp.utf8); out.append(payload)
        _ = out.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }

    private func route(_ method: String, _ path: String, _ headers: [String: String], _ body: String) -> (String, [String: Any]) {
        let base = origin.absoluteString
        if method == "GET" && path == "/.well-known/oauth-authorization-server/api/auth" {
            return ("200 OK", [
                "issuer": "\(base)/api/auth", "registration_endpoint": "\(base)/api/auth/oauth2/register",
                "authorization_endpoint": "\(base)/api/auth/oauth2/authorize", "token_endpoint": "\(base)/api/auth/oauth2/token",
            ])
        }
        if method == "POST" && path == "/api/auth/oauth2/register" {
            guard let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
                  json["client_name"] as? String == "xDive", json["application_type"] as? String == "native",
                  json["token_endpoint_auth_method"] as? String == "none",
                  let uris = json["redirect_uris"] as? [String], uris.first?.hasPrefix("http://127.0.0.1:") == true else {
                return ("400 Bad Request", ["error": "invalid_client_metadata"])
            }
            return ("201 Created", ["client_id": "client-\(UUID().uuidString.prefix(8))", "redirect_uris": uris])
        }
        if method == "POST" && path == "/api/auth/oauth2/token" {
            let form = Dictionary(body.split(separator: "&").compactMap { pair -> (String, String)? in
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2 else { return nil }
                return (String(kv[0]).removingPercentEncoding ?? "", String(kv[1]).replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? "")
            }, uniquingKeysWith: { a, _ in a })
            guard form["resource"] == "\(base)/api/room-pass" else { return ("400 Bad Request", ["error": "invalid_target"]) }
            if form["grant_type"] == "authorization_code" {
                guard let code = form["code"], let verifier = form["code_verifier"],
                      let issued = lock.withLock({ issuedCodes.removeValue(forKey: code) }),
                      issued.clientID == form["client_id"], issued.redirectURI == form["redirect_uri"],
                      RoomFragmentLink.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8)))) == issued.challenge else {
                    return ("400 Bad Request", ["error": "invalid_grant"])
                }
                return lock.withLock { mintTokensLocked() }
            }
            if form["grant_type"] == "refresh_token" {
                guard !lock.withLock({ failRefresh }), let old = form["refresh_token"] else { return ("400 Bad Request", ["error": "invalid_grant"]) }
                return lock.withLock {
                    guard validRefresh.remove(old) != nil else { return ("400 Bad Request", ["error": "invalid_grant"]) }
                    return mintTokensLocked()
                }
            }
            return ("400 Bad Request", ["error": "unsupported_grant_type"])
        }
        if method == "POST" && path == "/api/room-pass" {
            let auth = headers["authorization"] ?? ""
            guard auth.hasPrefix("Bearer ") else { return ("401 Unauthorized", ["code": "signed_out"]) }
            let token = String(auth.dropFirst("Bearer ".count))
            guard let json = (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any],
                  let actor = json["host_actor"] as? String, actor.range(of: #"^[\w.:@-]{1,80}$"#, options: .regularExpression) != nil else {
                return ("400 Bad Request", ["code": "bad_host_actor"])
            }
            return lock.withLock {
                guard activeAccess.contains(token) else { return ("401 Unauthorized", ["code": "signed_out"]) }
                passCalls += 1
                func passReply(_ server: String, _ name: String?) -> (String, [String: Any]) {
                    var body: [String: Any] = ["pass": "jws-secret-pass-\(passCalls).\(actor).sig", "server": server, "expires_in": 300]
                    if let name { body["name"] = name }
                    return ("200 OK", body)
                }
                switch passBehavior {
                case .member(let s, let n): return passReply(s, n)
                case .signedOutOnceThenMember(let s, let n): return passCalls == 1 ? ("401 Unauthorized", ["code": "signed_out"]) : passReply(s, n)
                case .signedOutAlways: return ("401 Unauthorized", ["code": "signed_out"])
                case .notAMember: return ("403 Forbidden", ["code": "not_a_member"])
                case .tooMany: return ("429 Too Many Requests", ["code": "too_many"])
                case .serverDown: return ("503 Service Unavailable", ["code": "pass_failed"])
                }
            }
        }
        return ("404 Not Found", ["error": "not_found"])
    }

    private func mintTokensLocked() -> (String, [String: Any]) {
        refreshCounter += 1
        let access = "atk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
        let refresh = "rtk-secret-\(refreshCounter)-\(UUID().uuidString.prefix(6))"
        activeAccess.insert(access); validRefresh.insert(refresh)
        return ("200 OK", ["access_token": access, "refresh_token": refresh, "token_type": "Bearer", "expires_in": 900, "scope": "ethos.rooms offline_access"])
    }
}

private final class TestKeyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var map: [String: String] = [:]
    var store: EthosMemberAuth.KeyStore {
        .init(
            save: { [self] v, k in lock.withLock { map[k] = v }; return true },
            read: { [self] k in lock.withLock { map[k] } },
            delete: { [self] k in lock.withLock { map.removeValue(forKey: k) != nil } }
        )
    }
    func read(_ k: String) -> String? { lock.withLock { map[k] } }
}

private func makeIsolatedDefaults(_ tag: String) -> (UserDefaults, String) {
    let suite = "ai.xdive.tests.ethos.\(tag).\(UUID().uuidString)"
    let store = UserDefaults(suiteName: suite)!
    store.removePersistentDomain(forName: suite)
    return (store, suite)
}

private func approvingOpener(server: FakeEthosServer, record: @escaping @MainActor (URL) -> Void = { _ in }) -> EthosAuthController.BrowserOpener {
    { url in
        record(url)
        Task.detached {
            if let cb = try? server.simulateBrowserApprove(authorizeURL: url) {
                _ = try? await URLSession.shared.data(from: cb)
            }
        }
        return true
    }
}

// MARK: - Complete R18 Proof Suite

@Suite(.serialized) struct EthosMemberSignInTests {

    @MainActor @Test func onlyTheExpectedCallbackCanFinishSignIn() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let (defaults, suite) = makeIsolatedDefaults("callback"); defer { defaults.removePersistentDomain(forName: suite) }
        var statuses = [Int]()
        let auth = EthosAuthController(origin: server.origin, keys: TestKeyBox().store, defaults: defaults, openBrowser: { url in
            Task { @MainActor in
                let good = try server.simulateBrowserApprove(authorizeURL: url)
                var callback = try #require(URLComponents(url: good, resolvingAgainstBaseURL: false))
                let state = try #require(callback.queryItems?.first(where: { $0.name == "state" })?.value)
                let session = URLSession(configuration: .ephemeral)
                for query in ["error=not_a_member", "state=wrong&error=not_a_member", "state=wrong&code=no",
                              "state=\(state)", "state=\(state)&state=wrong&code=no", "state=\(state)&code=no&error=denied"] {
                    callback.query = query
                    let url = try #require(callback.url)
                    let (_, response) = try await session.data(from: url)
                    statuses.append((response as? HTTPURLResponse)?.statusCode ?? 0)
                }
                _ = try await session.data(from: good)
            }
            return true
        }, activateApp: {}, browserTimeout: 5)
        #expect(await auth.signIn())
        #expect(statuses == Array(repeating: 400, count: 6))
        #expect((auth.session.configuration.urlCache?.diskCapacity ?? 0) == 0)
        #expect(auth.session.configuration.httpCookieStorage !== HTTPCookieStorage.shared)
        #expect(server.requests == 1)
    }

    @MainActor @Test func membershipIsIndependentOfTheRoom() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let (defaults, suite) = makeIsolatedDefaults("independent"); defer { defaults.removePersistentDomain(forName: suite) }
        let auth = EthosAuthController(origin: server.origin, keys: TestKeyBox().store, defaults: defaults,
                                       openBrowser: approvingOpener(server: server), activateApp: {}, browserTimeout: 5)
        var changes = [String]()
        var alreadyOpen = false
        let share = LiveSurfaceShareController(ethosAuth: auth, transport: { p in
            let op = p["op"] as? String ?? ""
            if op == "surface_list" {
                #expect(p["status_only"] as? Bool == true)
                return ["active": alreadyOpen]
            }
            #expect(p["custom_origin"] as? String == "https://relay.test")
            #expect(p["room_pass"] == nil && p["signal_url"] == nil)
            changes.append(op)
            return ["room_id": "ready", "reach_scope": "global", "public_url": "https://relay.test/r/ready#t=a&k=b"]
        }, defaults: defaults)
        #expect(await auth.signIn())
        #expect(changes.isEmpty)
        auth.signOut()
        share.isBusy = true
        #expect(await auth.signIn(hostActor: share.ethosHostActorID))
        share.isBusy = false
        auth.signOut()
        share.selectedScopeID = "window"
        #expect(await auth.signIn(hostActor: share.ethosHostActorID))
        #expect(server.requests == 3 && changes.isEmpty)
        auth.signOut()
        share.selectedScopeID = "entire_screen"
        share.ownServer = "relay.test"
        #expect(await auth.signIn(hostActor: share.ethosHostActorID))
        #expect(server.requests == 4 && changes == ["surface_share"])
        let link = share.shareLink
        for handedOut in [false, true] {
            if handedOut { share.linkHandedOut() }
            auth.signOut()
            #expect(await auth.signIn(hostActor: share.ethosHostActorID))
            #expect(share.shareLink == link && share.isLive == handedOut)
            #expect(changes == ["surface_share"])
        }
        #expect(server.requests == 6)
        alreadyOpen = true
        share.roomID = nil
        share.isSharing = false
        auth.signOut()
        #expect(await auth.signIn(hostActor: share.ethosHostActorID))
        #expect(server.requests == 7 && changes == ["surface_share"])
    }

    @MainActor @Test func theServerAndPrivacyHelpMatchTheRoom() {
        let member = EthosMemberState.member(confirmedAt: nil)
        for state in [member, .signedOut, .sessionExpired] {
            for settings in [true, false] {
                #expect(state.line(usesOwnServer: true, settings: settings).contains("your own server"))
            }
        }
        #expect(member.line(usesOwnServer: false, settings: true).contains("ethös"))
        #expect(LiveShareHelp.ownServer.summary?.contains("ethös") == true)
        let privacy = LiveShareHelp.membership.summary ?? ""
        for word in ["who", "when", "invitations", "picture"] { #expect(privacy.contains(word)) }
    }

    @MainActor @Test func temporaryFailuresKeepTheCardAndRetryWithoutTheBrowser() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let (defaults, suite) = makeIsolatedDefaults("retry"); defer { defaults.removePersistentDomain(forName: suite) }
        var opens = 0
        let state = AppState(store: defaults)
        let auth = EthosAuthController(origin: server.origin, keys: TestKeyBox().store, defaults: defaults,
                                       openBrowser: approvingOpener(server: server) { _ in opens += 1 }, activateApp: {}, browserTimeout: 5)
        state.ethosAuth = auth
        #expect(await auth.signIn())
        for failure in [FakeEthosServer.PassBehavior.serverDown, .tooMany] {
            server.setPassBehavior(failure)
            #expect(await auth.requestRoomPass(hostActor: "host") == nil)
            let card = HoloMembershipCardModel.build(from: state, store: defaults)
            #expect(card.isConfirmedMember && card.memberName == auth.memberName)
            #expect(auth.state.actionTitle == "Try again")
            server.setPassBehavior(.member(server: "https://relay.test", name: nil))
            runEthosStateAction(auth)
            for _ in 0..<100 where !auth.state.isConfirmedMember { try await Task.sleep(for: .milliseconds(10)) }
            #expect(auth.state.isConfirmedMember && opens == 1 && server.requests == 1)
        }
    }

    @MainActor @Test func aRoomPassRefusalExplainsWhyTheInviteCannotBeSent() async {
        let share = LiveSurfaceShareController(ethosAuth: .preview(state: .signedOut), transport: { _ in
            ["room_id": "local", "reach_scope": "loopback", "allow_default_copy_link": false, "room_pass_needed": true,
             "invites": ["link": ["join_url": "xdive-local://this-mac-only/r/local"]]]
        })
        #expect(await share.startSharing(linkOnly: true))
        #expect(share.isLoopbackRefused && share.shareLink == nil)
        #expect(share.plainReachStatus.contains("ethös") && share.plainReachStatus.contains("server"))
        #expect(!share.refusal.contains("internet"))
        share.linkHandedOut()
        #expect(!share.isLive)
    }

    // 1. One press, browser opens, allow, xDive returns to front, room opens on ethös, name & sign-in persist after restart.
    @MainActor @Test func point1SignInBringsAppForwardOpensRoomOnEthosAndSurvivesRestart() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p1"); defer { defaults.removePersistentDomain(forName: suite) }
        var activated = 0, opened: [URL] = []
        let auth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                       openBrowser: approvingOpener(server: server) { opened.append($0) },
                                       activateApp: { activated += 1 }, browserTimeout: 5)
        var payloads: [[String: Any]] = []
        let share = LiveSurfaceShareController(ethosAuth: auth, transport: { p in
            if (p["op"] as? String) == "surface_share" {
                payloads.append(p)
                let origin = (p["signal_url"] as? String) ?? "https://join.ethos.test"
                return ["ok": true, "room_id": "room-ethos-live", "signal_url": origin,
                        "public_url": "\(origin)/r/room-ethos-live#t=cap1&k=key1", "reach_scope": "global", "allow_default_copy_link": true]
            }
            return ["ok": true]
        }, defaults: defaults)

        #expect(await auth.signIn(hostActor: share.ethosHostActorID))
        #expect(opened.count == 1 && activated == 1)
        #expect(server.requests == 1)
        #expect(auth.state.isConfirmedMember && auth.memberName == "Ana")
        #expect(share.isSharing && share.shareLink == "https://join.ethos.test/r/room-ethos-live#t=cap1&k=key1")
        let sent = try #require(payloads.last)
        #expect(sent["signal_url"] as? String == "https://join.ethos.test")
        #expect((sent["room_pass"] as? String)?.hasPrefix("jws-secret-pass-") == true)
        #expect(sent["host_actor"] as? String == share.ethosHostActorID)

        let restarted = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                            openBrowser: { _ in Issue.record("Restarted app must not reopen browser"); return false }, activateApp: {})
        #expect(restarted.state.isConfirmedMember && restarted.memberName == "Ana" && restarted.hasSavedCredentials)
    }

    // 2. Non-member hears one plain sentence, gets "See what ethös is" opening ethos.house (no price/buying), and opens room on this Mac.
    @MainActor @Test func point2NonMemberGetsCalmWayOnAndOpensRoomOnThisMac() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        server.setPassBehavior(.notAMember)
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p2"); defer { defaults.removePersistentDomain(forName: suite) }
        var openedURLs: [URL] = []
        let auth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                       openBrowser: { url in
                                           openedURLs.append(url)
                                           if url.path.contains("/authorize") {
                                               Task.detached { if let cb = try? server.simulateBrowserApprove(authorizeURL: url) { _ = try? await URLSession.shared.data(from: cb) } }
                                           }
                                           return true
                                       }, activateApp: {}, browserTimeout: 5)
        var lastPayload: [String: Any] = [:]
        let share = LiveSurfaceShareController(ethosAuth: auth, transport: { p in
            if (p["op"] as? String) == "surface_share" {
                lastPayload = p
                return ["ok": true, "room_id": "room-local-free", "signal_url": "", "reach_scope": "loopback", "allow_default_copy_link": false]
            }
            return ["ok": true]
        }, defaults: defaults)

        #expect(await auth.signIn(hostActor: share.ethosHostActorID) == false)
        #expect(auth.state == .notAMember && auth.state.actionTitle == "See what ethös is")
        #expect(auth.state.inviteLine.filter({ $0 == "." }).count == 1)
        #expect(!auth.state.inviteLine.lowercased().contains("$") && !auth.state.inviteLine.lowercased().contains("buy"))
        #expect(lastPayload["room_pass"] == nil && lastPayload["preferred_route_id"] as? String == "loopback_this_mac_only")
        #expect(share.isSharing)

        #expect(!auth.hasSavedCredentials)
        for account in EthosMemberAuth.allKeychainAccounts { #expect(box.read(account) == nil) }
        _ = await share.ensureShareLink()
        #expect(server.requests == 1)
        runEthosStateAction(auth)
        #expect(openedURLs.last == server.origin)
    }

    // 3. Sign out or membership lapse never cuts off a running room; the next room opens on this Mac.
    @MainActor @Test func point3SignOutAndLapseKeepRunningRoomAliveAndNextRoomOpensLocally() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p3"); defer { defaults.removePersistentDomain(forName: suite) }
        let auth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                       openBrowser: approvingOpener(server: server), activateApp: {}, browserTimeout: 5)
        var payloads: [[String: Any]] = [], stops = 0
        let share = LiveSurfaceShareController(ethosAuth: auth, transport: { p in
            let op = p["op"] as? String ?? ""
            if op == "surface_stop" { stops += 1; return ["ok": true] }
            if op == "surface_share" {
                payloads.append(p)
                let isEthos = p["room_pass"] != nil
                return ["ok": true, "room_id": "room-\(payloads.count)", "signal_url": isEthos ? "https://join.ethos.test" : "",
                        "public_url": isEthos ? "https://join.ethos.test/r/room-\(payloads.count)#t=c&k=k" : NSNull(),
                        "reach_scope": isEthos ? "global" : "loopback", "allow_default_copy_link": isEthos]
            }
            return ["ok": true]
        }, defaults: defaults)

        _ = await auth.signIn(hostActor: "ana"); share.linkHandedOut()
        auth.signOut()
        #expect(share.isLive && share.roomID == "room-1" && stops == 0)
        _ = await share.stopSharing(); _ = await share.startSharing()
        #expect(payloads.last?["room_pass"] == nil && payloads.last?["preferred_route_id"] as? String == "loopback_this_mac_only")

        _ = await auth.signIn(hostActor: "ana"); share.linkHandedOut()
        let running = share.roomID
        server.setPassBehavior(.notAMember)
        #expect(share.isLive && share.roomID == running)
        _ = await share.stopSharing(); _ = await share.startSharing()
        #expect(auth.state == .notAMember && payloads.last?["room_pass"] == nil && payloads.last?["preferred_route_id"] as? String == "loopback_this_mac_only")
    }

    // 4. Refresh key rotates & saves anew in Keychain each use; zero secrets in defaults, descriptions, brain keys, or report.
    @MainActor @Test func point4RefreshTokenRotatesInKeychainAndNoSecretLeaks() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p4"); defer { defaults.removePersistentDomain(forName: suite) }
        let auth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                       openBrowser: approvingOpener(server: server), activateApp: {}, browserTimeout: 5)
        #expect(await auth.signIn(hostActor: "ana"))
        let a1 = try #require(box.read(EthosMemberAuth.accessTokenAccount)), r1 = try #require(box.read(EthosMemberAuth.refreshTokenAccount))

        server.setPassBehavior(.signedOutOnceThenMember(server: "https://join.ethos.test", name: "Ana"))
        let pass = try #require(await auth.requestRoomPass(hostActor: "ana"))
        let a2 = try #require(box.read(EthosMemberAuth.accessTokenAccount)), r2 = try #require(box.read(EthosMemberAuth.refreshTokenAccount))
        #expect(a2 != a1 && r2 != r1)
        let a3 = try #require(await auth.refreshTokens()), r3 = try #require(box.read(EthosMemberAuth.refreshTokenAccount))
        #expect(a3 != a2 && r3 != r2)

        let state = AppState(store: defaults)
        state.savedKeyAccounts = { EthosMemberAuth.allKeychainAccounts }
        state.brainKeys = { accs in Dictionary(uniqueKeysWithValues: accs.compactMap { a in box.read(a).map { (a, $0) } }) }
        for acc in EthosMemberAuth.allKeychainAccounts { #expect(!state.keyAccountsForBrain.contains(acc)) }
        let dumps = [String(describing: defaults.dictionaryRepresentation()), String(describing: pass),
                     auth.state.inviteLine, auth.state.settingsSubtitle, state.diagnosticReport()].joined(separator: "\n")
        for secret in [a1, r1, a2, r2, a3, r3, pass.pass, server.memberEmail] { #expect(!dumps.contains(secret)) }
    }

    // 5. Every answer has its own calm state, and two presses at once open the browser only once.
    @MainActor @Test func point5CalmStatesAndTwoPressesDedup() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p5"); defer { defaults.removePersistentDomain(forName: suite) }

        let closed = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults, openBrowser: { _ in true }, activateApp: {}, browserTimeout: 0.15)
        let closedOK = await closed.signIn()
        #expect(!closedOK && closed.state == .browserClosed)

        var openCount = 0; var release: (() -> Void)?
        let auth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults, openBrowser: { url in
            openCount += 1
            release = { Task.detached { if let cb = try? server.simulateBrowserApprove(authorizeURL: url) { _ = try? await URLSession.shared.data(from: cb) } } }
            return true
        }, activateApp: {}, browserTimeout: 5)
        let first = Task { @MainActor in await auth.signIn() }
        for _ in 0..<40 where openCount == 0 { try? await Task.sleep(for: .milliseconds(15)) }
        let second = await auth.signIn()
        #expect(auth.state == .waitingForBrowser && !second && openCount == 1)
        release?()
        let firstOK = await first.value
        #expect(firstOK && auth.state.isConfirmedMember)

        server.setPassBehavior(.tooMany); let pTooMany = await auth.requestRoomPass(hostActor: "ana")
        #expect(pTooMany == nil && auth.state == .tooMany)
        server.setPassBehavior(.serverDown); let pOffline = await auth.requestRoomPass(hostActor: "ana")
        #expect(pOffline == nil && auth.state == .offline && auth.hasSavedCredentials)
        server.setPassBehavior(.signedOutAlways); server.setFailRefresh(true)
        let pExpired = await auth.requestRoomPass(hostActor: "ana")
        #expect(pExpired == nil && auth.state == .sessionExpired && !auth.hasSavedCredentials)
    }

    // 6. Member card shows only what ethös confirmed (never invented locally).
    @MainActor @Test func point6MemberCardShowsOnlyWhatEthosConfirmed() async throws {
        let server = try FakeEthosServer(); defer { server.stop() }
        let box = TestKeyBox()
        let (defaults, suite) = makeIsolatedDefaults("p6"); defer { defaults.removePersistentDomain(forName: suite) }
        let state = AppState(store: defaults)
        state.ethosAuth = EthosAuthController(origin: server.origin, keys: box.store, defaults: defaults,
                                              openBrowser: approvingOpener(server: server), activateApp: {}, browserTimeout: 5)
        let before = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(!before.isConfirmedMember && before.memberNumber == nil && before.memberName.isEmpty)

        #expect(await state.ethosAuth.signIn())
        let confirmed = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(confirmed.isConfirmedMember && confirmed.memberName == "Ana" && confirmed.memberNumber == nil)

        // When ethös omits name, card still confirms membership without fabricating a Mac username or #0001
        state.ethosAuth.signOut()
        server.setPassBehavior(.member(server: "https://join.ethos.test", name: nil))
        #expect(await state.ethosAuth.signIn())
        let nameless = HoloMembershipCardModel.build(from: state, store: defaults)
        #expect(nameless.isConfirmedMember && nameless.memberName == "ethös member" && nameless.memberNumber == nil)

        state.ethosAuth.signOut()
        #expect(!HoloMembershipCardModel.build(from: state, store: defaults).isConfirmedMember)
    }

    // Visual Proof: Render light & dark PNG pictures straight from InviteHoverPopoverView (no windows opened).
    @MainActor @Test func visualProofRendersAllFiveStatesLightAndDark() throws {
        _ = NSApplication.shared
        let shotsDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("proof-shots")
        try FileManager.default.createDirectory(at: shotsDir, withIntermediateDirectories: true)

        let sampleLink = LiveSurfaceShareController.previewSample(active: true).shareLink
        let cases: [(String, EthosMemberState, String?)] = [
            ("invite-signed-out", .signedOut, nil),
            ("invite-waiting", .waitingForBrowser, nil),
            ("invite-signed-in", .member(confirmedAt: Date()), "Ana"),
            ("invite-not-a-member", .notAMember, nil),
            ("invite-offline", .offline, nil),
        ]

        for (name, memberState, displayName) in cases {
            let share = LiveSurfaceShareController(ethosAuth: .preview(state: memberState, memberName: displayName),
                                                   openWindows: { [] }, openApps: { ScreenKeepOutSnapshot(apps: [], windows: []) })
            share.isSharing = true; share.shareLink = sampleLink; share.reachScope = "global"; share.allowDefaultCopyLink = true
            for isDark in [false, true] {
                let appearance = NSAppearance(named: isDark ? .darkAqua : .aqua)
                let card = InviteHoverPopoverView(surfaceShare: share, roomDisplayName: "Main", controlSocketPort: 8765,
                                                  inviteCopied: .constant(false), showShareQRPopover: .constant(false), staticSnapshot: true)
                    .background(P.surface)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: Theme.Radius.window, style: .continuous).strokeBorder(P.glassBorder, lineWidth: 0.75))
                    .shadow(color: Color.black.opacity(isDark ? 0.5 : 0.14), radius: 14, y: 8)
                    .padding(20)
                    .background(isDark ? Color(red: 0.08, green: 0.09, blue: 0.11) : Color(red: 0.91, green: 0.89, blue: 0.85))
                    .environment(\.colorScheme, isDark ? .dark : .light)
                let host = NSHostingView(rootView: card); host.appearance = appearance
                let fit = host.fittingSize
                let bounds = NSRect(origin: .zero, size: NSSize(width: max(240, ceil(fit.width)), height: max(160, ceil(fit.height))))
                host.frame = bounds; host.layoutSubtreeIfNeeded()
                let rep = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2),
                                                        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                                        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
                rep.size = bounds.size
                (appearance ?? NSAppearance.currentDrawing()).performAsCurrentDrawingAppearance { host.cacheDisplay(in: bounds, to: rep) }
                let png = try #require(rep.representation(using: .png, properties: [:]))
                try png.write(to: shotsDir.appendingPathComponent("\(name)-\(isDark ? "dark" : "light").png"), options: .atomic)
                #expect(png.count > 4_000)
            }
        }
    }
}
