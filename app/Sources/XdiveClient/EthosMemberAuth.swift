import AppKit
import CryptoKit
import Darwin
import Foundation
import Security
import struct XdiveRoomKit.RoomFragmentLink

/// A short-lived signed pass from ethös (`POST /api/room-pass`). Never logs or prints the pass string.
public struct EthosRoomPass: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let pass: String
    public let server: String
    public let expiresIn: Int
    public let memberName: String?

    public init(pass: String, server: String, expiresIn: Int, memberName: String? = nil) {
        (self.pass, self.server, self.expiresIn, self.memberName) = (pass, server, expiresIn, memberName)
    }

    public var description: String { "EthosRoomPass(server: \(server), expiresIn: \(expiresIn), pass: [redacted])" }
    public var debugDescription: String { description }
}

/// Every answer from ethös has its own calm, plain-language state. Never carries a key, pass, email, or raw server error.
public enum EthosMemberState: Equatable, Sendable {
    case signedOut
    case waitingForBrowser
    case member(confirmedAt: Date?)
    case notAMember
    case tooMany
    case offline
    case browserClosed
    case sessionExpired

    public var isConfirmedMember: Bool {
        if case .member = self { return true }
        return false
    }

    public var inviteLine: String {
        switch self {
        case .signedOut: return "Friends join from anywhere. ethös runs the room, so there is nothing to set up."
        case .waitingForBrowser: return "Finish in your browser"
        case .member: return "Ready for any friend"
        case .notAMember: return "ethös rooms are for members, and xDive stays free on this Mac."
        case .tooMany: return "You've opened too many rooms this hour. Try again in a bit."
        case .offline: return "Couldn't reach ethös right now. Check your internet, then try again."
        case .browserClosed: return "Sign-in didn't finish in your browser. Try again whenever you're ready."
        case .sessionExpired: return "Your ethös sign-in ended. Sign in again to open rooms anywhere."
        }
    }

    public func line(usesOwnServer: Bool, settings: Bool = false) -> String {
        if usesOwnServer {
            switch self {
            case .member: return "Membership confirmed. Rooms use your own server."
            case .signedOut, .sessionExpired: return "Rooms use your own server. Sign in to see your membership card."
            default: break
            }
        }
        return settings ? settingsSubtitle : inviteLine
    }

    public var settingsSubtitle: String {
        switch self {
        case .waitingForBrowser: return "Allow xDive in your browser to finish signing in."
        case .member: return "Confirmed member · New rooms open on ethös."
        default: return inviteLine
        }
    }

    public var actionTitle: String? {
        switch self {
        case .signedOut, .sessionExpired: return "Sign in"
        case .waitingForBrowser: return "Cancel"
        case .member: return "Sign out"
        case .notAMember: return "See what ethös is"
        case .offline, .browserClosed, .tooMany: return "Try again"
        }
    }

    public var symbol: String {
        switch self {
        case .signedOut, .sessionExpired: return "globe"
        case .waitingForBrowser: return "safari"
        case .member: return "checkmark.circle.fill"
        case .notAMember: return "person.crop.circle"
        case .tooMany: return "clock"
        case .offline: return "wifi.slash"
        case .browserClosed: return "arrow.clockwise"
        }
    }
}

/// Protocol helpers for ethös OAuth (PKCE S256, discovery, actor validation).
/// Keychain accounts use `ethos.oauth.*`: excluded from `AppState.keyAccountsForBrain` (never given to AIs),
/// yet included in `AppState.diagnosticReport()` redaction via `KeychainStore.accounts()`.
public enum EthosMemberAuth {
    public static let defaultOrigin = URL(string: "https://ethos.house")!
    public static let scope = "ethos.rooms offline_access"
    public static let clientIDAccount = "ethos.oauth.client_id"
    public static let accessTokenAccount = "ethos.oauth.access_token"
    public static let refreshTokenAccount = "ethos.oauth.refresh_token"
    public static let tokenEndpointAccount = "ethos.oauth.token_endpoint"
    public static let allKeychainAccounts = [clientIDAccount, accessTokenAccount, refreshTokenAccount, tokenEndpointAccount]

    /// Direct `KeychainStore` read/write/delete hooks (overridable in tests so tests never touch the login Keychain).
    public struct KeyStore: Sendable {
        public let save: @Sendable (String, String) -> Bool
        public let read: @Sendable (String) -> String?
        public let delete: @Sendable (String) -> Bool

        public init(
            save: @escaping @Sendable (String, String) -> Bool = { KeychainStore.save($0, account: $1) },
            read: @escaping @Sendable (String) -> String? = { KeychainStore.read(account: $0) },
            delete: @escaping @Sendable (String) -> Bool = { KeychainStore.delete(account: $0) }
        ) {
            (self.save, self.read, self.delete) = (save, read, delete)
        }
    }

    public static func trimmedOrigin(_ origin: URL) -> URL {
        URL(string: origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) ?? origin
    }

    public static func discoveryURL(origin: URL = defaultOrigin) -> URL {
        trimmedOrigin(origin).appendingPathComponent(".well-known/oauth-authorization-server/api/auth")
    }

    public static func resourceURL(origin: URL = defaultOrigin) -> URL {
        trimmedOrigin(origin).appendingPathComponent("api/room-pass")
    }

    /// Matches ethös's `/^[\w.:@-]{1,80}$/` rule.
    public static func validHostActor(_ raw: String) -> String {
        let mapped = raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.map { s -> Character in
            let v = s.value
            let ok = (v >= 0x30 && v <= 0x39) || (v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F || v == 0x2E || v == 0x3A || v == 0x40 || v == 0x2D
            return ok ? Character(s) : "-"
        }
        let clean = String(mapped)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return clean.isEmpty ? "host" : String(clean.prefix(80))
    }

    /// Rejects empty values or email addresses so an email is never shown on screen.
    public static func sanitizedMemberName(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty, !trimmed.contains("@") else { return nil }
        return String(trimmed.prefix(60))
    }

    public static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return RoomFragmentLink.base64URLEncode(Data(bytes))
    }

    public static func makePKCE() -> (verifier: String, challenge: String) {
        let verifier = randomBase64URL(byteCount: 32)
        return (verifier, RoomFragmentLink.base64URLEncode(Data(SHA256.hash(data: Data(verifier.utf8)))))
    }

    public static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { k, v in
            "\(k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k)=\(v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func isAllowedEndpoint(_ url: URL, forOrigin origin: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else { return false }
        if scheme == "https" { return true }
        let local: Set<String> = ["127.0.0.1", "localhost", "::1"]
        return scheme == "http" && local.contains(origin.host?.lowercased() ?? "") && local.contains(host)
    }
}

// MARK: - Loopback OAuth Callback Listener (`http://127.0.0.1:<port>/callback`)

private enum LoopbackOAuthResult: Sendable { case code(String), denied(String), closed }

private final class LoopbackOAuthServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    var redirectURI: String { "http://127.0.0.1:\(port)/callback" }
    private let lock = NSLock()
    private var cancelled = false, closedFD = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "xdive.ethos.oauth", code: 1) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
                               sin_port: 0, sin_addr: in_addr(s_addr: inet_addr("127.0.0.1")), sin_zero: (0,0,0,0,0,0,0,0))
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, Darwin.listen(fd, 8) == 0 else { Darwin.close(fd); throw NSError(domain: "xdive.ethos.oauth", code: 2) }
        var actual = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard withUnsafeMutablePointer(to: &actual, {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.getsockname(fd, $0, &len) }
        }) == 0 else { Darwin.close(fd); throw NSError(domain: "xdive.ethos.oauth", code: 3) }
        (self.listenFD, self.port) = (fd, UInt16(bigEndian: actual.sin_port))
    }

    deinit { closeSocket() }
    func cancel() { lock.withLock { cancelled = true }; closeSocket() }
    private func closeSocket() { if lock.withLock({ let ok = !closedFD; closedFD = true; return ok }) { Darwin.close(listenFD) } }

    func waitForCallback(state: String, timeout: TimeInterval) async -> LoopbackOAuthResult {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let deadline = Date().addingTimeInterval(max(0.05, timeout))
                var result: LoopbackOAuthResult = .closed
                while !self.lock.withLock({ self.cancelled }) && Date() < deadline {
                    var pfd = pollfd(fd: self.listenFD, events: Int16(POLLIN), revents: 0)
                    guard Darwin.poll(&pfd, 1, Int32(max(10, min(100, deadline.timeIntervalSinceNow * 1000)))) > 0,
                          (pfd.revents & Int16(POLLIN)) != 0 else { continue }
                    var caddr = sockaddr_in(); var clen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let cfd = withUnsafeMutablePointer(to: &caddr) {
                        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.accept(self.listenFD, $0, &clen) }
                    }
                    if cfd >= 0, let parsed = self.handleClient(cfd, state: state) { result = parsed; break }
                }
                self.closeSocket()
                cont.resume(returning: result)
            }
        }
    }

    private func handleClient(_ fd: Int32, state: String) -> LoopbackOAuthResult? {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var buf = [UInt8](repeating: 0, count: 16_384)
        let n = Darwin.recv(fd, &buf, buf.count, 0)
        guard n > 0, let line = String(decoding: buf.prefix(n), as: UTF8.self).split(whereSeparator: \.isNewline).first else { return nil }
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0].uppercased() == "GET",
              let comps = URLComponents(string: "http://127.0.0.1\(parts[1])") else {
            send(fd, status: "400 Bad Request", title: "xDive", message: "You can close this tab and return to xDive.")
            return nil
        }
        guard comps.path == "/callback" else {
            send(fd, status: "400 Bad Request", title: "xDive", message: "Return to the tab where you started signing in.")
            return nil
        }
        let items = comps.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        let results = items.filter { $0.name == "code" || $0.name == "error" }
        guard states.count == 1, states[0].value == state,
              results.count == 1, let value = results[0].value, !value.isEmpty else {
            send(fd, status: "400 Bad Request", title: "xDive", message: "Return to the tab where you started signing in.")
            return nil
        }
        if results[0].name == "error" {
            send(fd, status: "200 OK", title: "No problem.", message: "You can close this tab. xDive stays free on your Mac.")
            return .denied(value)
        }
        send(fd, status: "200 OK", title: "Return to xDive", message: "You can close this tab.")
        return .code(value)
    }

    private func send(_ fd: Int32, status: String, title: String, message: String) {
        let html = "<!doctype html><html lang=en><head><meta charset=utf-8><meta name=referrer content=no-referrer><title>xDive</title>"
            + "<style>body{font-family:-apple-system,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;background:#f4f0e8;color:#191919}@media(prefers-color-scheme:dark){body{background:#0d0d0d;color:#f4f0e8}}</style>"
            + "</head><body><div style=text-align:center;max-width:340px><h2>\(title)</h2><p>\(message)</p></div></body></html>"
        let body = Data(html.utf8)
        let header = "HTTP/1.1 \(status)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n"
        var out = Data(header.utf8); out.append(body)
        _ = out.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    }
}

// MARK: - Ethös Auth Controller

/// Manages ethös OAuth sign-in, Keychain credential rotation, and short-lived room passes.
@MainActor
public final class EthosAuthController: ObservableObject {
    public typealias BrowserOpener = @MainActor (URL) -> Bool
    public typealias AppActivator = @MainActor () -> Void

    private static let confirmedAtKey = "xdive.ethos.membershipConfirmedAt"
    private static let confirmedServerKey = "xdive.ethos.confirmedServer"
    private static let memberNameKey = "xdive.ethos.memberName"

    @Published public private(set) var state: EthosMemberState
    @Published public private(set) var confirmedServer: String?
    /// Confirmed display name from ethös (never an email, never invented locally).
    @Published public private(set) var memberName: String?
    @Published public private(set) var prefersLocalFallback = false
    public var onSignedIn: (@MainActor (String, EthosRoomPass?) async -> Void)?

    /// A temporary failure to get a pass says nothing about the last confirmed membership.
    public var membership: EthosMemberState {
        guard state == .offline || state == .tooMany else { return state }
        let ts = defaults.double(forKey: Self.confirmedAtKey)
        return ts > 0 && hasSavedCredentials ? .member(confirmedAt: Date(timeIntervalSince1970: ts)) : state
    }

    public let origin: URL
    private let keys: EthosMemberAuth.KeyStore
    private let defaults: UserDefaults
    let session: URLSession
    private let openBrowser: BrowserOpener
    private let activateApp: AppActivator
    private let browserTimeout: TimeInterval

    private var activeServer: LoopbackOAuthServer?
    private var activeSignInTask: Task<Bool, Never>?
    private var inFlightRefresh: Task<String?, Never>?

    public init(
        origin: URL = EthosMemberAuth.defaultOrigin,
        keys: EthosMemberAuth.KeyStore = .init(),
        defaults: UserDefaults = .standard,
        session: URLSession = URLSession(configuration: .ephemeral),
        openBrowser: @escaping BrowserOpener = { NSWorkspace.shared.open($0) },
        activateApp: @escaping AppActivator = { NSApp.activate(ignoringOtherApps: true) },
        browserTimeout: TimeInterval = 180
    ) {
        self.origin = EthosMemberAuth.trimmedOrigin(origin)
        (self.keys, self.defaults, self.session) = (keys, defaults, session)
        (self.openBrowser, self.activateApp, self.browserTimeout) = (openBrowser, activateApp, browserTimeout)

        let hasCreds = (keys.read(EthosMemberAuth.accessTokenAccount)?.isEmpty == false)
            || (keys.read(EthosMemberAuth.refreshTokenAccount)?.isEmpty == false)
        let ts = defaults.double(forKey: Self.confirmedAtKey)
        if hasCreds && ts > 0 {
            self.state = .member(confirmedAt: Date(timeIntervalSince1970: ts))
            self.confirmedServer = defaults.string(forKey: Self.confirmedServerKey)
            self.memberName = EthosMemberAuth.sanitizedMemberName(defaults.string(forKey: Self.memberNameKey))
        } else {
            self.state = .signedOut
        }
    }

    public var hasSavedCredentials: Bool {
        (keys.read(EthosMemberAuth.accessTokenAccount)?.isEmpty == false)
            || (keys.read(EthosMemberAuth.refreshTokenAccount)?.isEmpty == false)
    }

    public static func preview(state: EthosMemberState, memberName: String? = nil) -> EthosAuthController {
        let c = EthosAuthController(
            keys: .init(save: { _, _ in false }, read: { _ in nil }, delete: { _ in false }),
            defaults: UserDefaults(suiteName: "ai.xdive.ethos.preview.\(UUID().uuidString)") ?? .standard,
            openBrowser: { _ in false },
            activateApp: {}
        )
        c.state = state
        c.memberName = EthosMemberAuth.sanitizedMemberName(memberName)
        return c
    }

    /// Opens https://ethos.house in the person's browser ("See what ethös is").
    @discardableResult
    public func openAboutEthos() -> Bool { openBrowser(origin) }

    /// Only Invite and Sharing supply a host. The card checks membership on its own.
    @discardableResult
    public func signIn(hostActor: String? = nil) async -> Bool {
        guard activeSignInTask == nil, state != .waitingForBrowser else { return false }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return false }
            if (self.state == .offline || self.state == .tooMany) && self.hasSavedCredentials {
                return await self.confirmMembership(hostActor: hostActor)
            }
            return await self.performSignIn(hostActor: hostActor)
        }
        activeSignInTask = task
        let ok = await task.value
        if activeSignInTask == task { activeSignInTask = nil }
        return ok
    }

    public func cancelSignIn() {
        activeServer?.cancel(); activeServer = nil
        activeSignInTask?.cancel(); activeSignInTask = nil
        if state == .waitingForBrowser {
            let ts = defaults.double(forKey: Self.confirmedAtKey)
            state = hasSavedCredentials && ts > 0 ? .member(confirmedAt: Date(timeIntervalSince1970: ts)) : .signedOut
        }
    }

    /// Wipes ethös keys from Keychain. Never cuts off a running room; only the next room opens on this Mac.
    public func signOut() {
        activeServer?.cancel(); activeServer = nil
        activeSignInTask?.cancel(); activeSignInTask = nil
        inFlightRefresh?.cancel(); inFlightRefresh = nil
        clearStoredCredentials()
        (confirmedServer, memberName, prefersLocalFallback, state) = (nil, nil, true, .signedOut)
    }

    /// Asks ethös for a short-lived room pass (`POST /api/room-pass`). Refreshes once on 401.
    public func requestRoomPass(hostActor rawHostActor: String) async -> EthosRoomPass? {
        let hostActor = EthosMemberAuth.validHostActor(rawHostActor)
        let access: String
        if let stored = keys.read(EthosMemberAuth.accessTokenAccount), !stored.isEmpty {
            access = stored
        } else if let refreshed = await refreshTokens() {
            access = refreshed
        } else {
            return nil
        }

        var answer = await postRoomPass(accessToken: access, hostActor: hostActor)
        guard !Task.isCancelled, keys.read(EthosMemberAuth.accessTokenAccount) == access else { return nil }
        if case .signedOut = answer {
            guard let refreshed = await refreshTokens() else {
                if !Task.isCancelled && state != .offline && hasSavedCredentials {
                    clearStoredCredentials(); prefersLocalFallback = true; state = .sessionExpired
                }
                return nil
            }
            answer = await postRoomPass(accessToken: refreshed, hostActor: hostActor)
            guard !Task.isCancelled, keys.read(EthosMemberAuth.accessTokenAccount) == refreshed else { return nil }
        }
        switch answer {
        case .pass(let p): markMemberConfirmed(server: p.server, name: p.memberName); return p
        case .notAMember: markNotAMember(); return nil
        case .tooMany: state = .tooMany; return nil
        case .offline: state = .offline; return nil
        case .signedOut: clearStoredCredentials(); prefersLocalFallback = true; state = .sessionExpired; return nil
        }
    }

    /// Refreshes tokens using the stored refresh key, saving the newly rotated refresh key to Keychain on every use.
    public func refreshTokens() async -> String? {
        if let existing = inFlightRefresh { return await existing.value }
        let task = Task<String?, Never> { @MainActor [weak self] in await self?.performRefresh() }
        inFlightRefresh = task
        let value = await task.value
        if inFlightRefresh == task { inFlightRefresh = nil }
        return value
    }

    // MARK: - Private OAuth & HTTP Helpers

    private struct DiscoveryDoc: Decodable { let registration_endpoint, authorization_endpoint, token_endpoint: String? }
    private struct RegResp: Decodable { let client_id: String }
    private struct TokenResp: Decodable { let access_token: String; let refresh_token, name, member_name: String? }
    private struct PassResp: Decodable { let pass, server: String; let expires_in: Int?; let name, member_name: String? }
    private enum PassResult { case pass(EthosRoomPass), signedOut, notAMember, tooMany, offline }

    private func http(_ method: String, _ url: URL, headers: [String: String] = [:], body: Data? = nil) async -> (Int, Data)? {
        var req = URLRequest(url: url)
        req.httpMethod = method; req.timeoutInterval = 10; req.httpBody = body
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        guard let (data, resp) = try? await session.data(for: req), let h = resp as? HTTPURLResponse else { return nil }
        return (h.statusCode, data)
    }

    private func fetchDiscovery() async -> (reg: URL, auth: URL, tok: URL)? {
        guard let (code, data) = await http("GET", EthosMemberAuth.discoveryURL(origin: origin)), (200...299).contains(code),
              let doc = try? JSONDecoder().decode(DiscoveryDoc.self, from: data) else { return nil }
        let reg = doc.registration_endpoint.flatMap(URL.init) ?? origin.appendingPathComponent("api/auth/oauth2/register")
        let auth = doc.authorization_endpoint.flatMap(URL.init) ?? origin.appendingPathComponent("api/auth/oauth2/authorize")
        let tok = doc.token_endpoint.flatMap(URL.init) ?? origin.appendingPathComponent("api/auth/oauth2/token")
        guard [reg, auth, tok].allSatisfy({ EthosMemberAuth.isAllowedEndpoint($0, forOrigin: origin) }) else { return nil }
        return (reg, auth, tok)
    }

    private func confirmMembership(hostActor: String?) async -> Bool {
        let actor = EthosMemberAuth.validHostActor(hostActor ?? "host")
        let pass = await requestRoomPass(hostActor: actor)
        guard !Task.isCancelled else { return false }
        if state == .waitingForBrowser { state = .offline }
        if hostActor != nil, pass != nil || state == .notAMember {
            await onSignedIn?(actor, pass)
        }
        return state.isConfirmedMember
    }

    private func performSignIn(hostActor: String?) async -> Bool {
        (prefersLocalFallback, state) = (false, .waitingForBrowser)
        guard let endpoints = await fetchDiscovery(), let server = try? LoopbackOAuthServer() else {
            if !Task.isCancelled && state == .waitingForBrowser { state = .offline }
            return false
        }
        activeServer = server
        defer { server.cancel(); if activeServer === server { activeServer = nil } }

        let regBody = try? JSONSerialization.data(withJSONObject: [
            "client_name": "xDive", "application_type": "native", "redirect_uris": [server.redirectURI],
            "response_types": ["code"], "grant_types": ["authorization_code", "refresh_token"],
            "token_endpoint_auth_method": "none", "scope": EthosMemberAuth.scope,
        ])
        guard let (rc, rdata) = await http("POST", endpoints.reg, headers: ["Content-Type": "application/json"], body: regBody),
              (200...299).contains(rc), let reg = try? JSONDecoder().decode(RegResp.self, from: rdata), !reg.client_id.isEmpty else {
            if !Task.isCancelled && state == .waitingForBrowser { state = .offline }
            return false
        }

        let pkce = EthosMemberAuth.makePKCE(), oauthState = EthosMemberAuth.randomBase64URL(byteCount: 24)
        let resource = EthosMemberAuth.resourceURL(origin: origin).absoluteString
        var comps = URLComponents(url: endpoints.auth, resolvingAgainstBaseURL: false)
        comps?.queryItems = [
            ("response_type", "code"), ("client_id", reg.client_id), ("redirect_uri", server.redirectURI),
            ("code_challenge", pkce.challenge), ("code_challenge_method", "S256"),
            ("scope", EthosMemberAuth.scope), ("resource", resource), ("state", oauthState),
        ].map(URLQueryItem.init)
        guard !Task.isCancelled else { return false }
        guard let authURL = comps?.url, openBrowser(authURL) else {
            state = .browserClosed
            return false
        }

        let callback = await server.waitForCallback(state: oauthState, timeout: browserTimeout)
        if Task.isCancelled { return false }
        switch callback {
        case .closed:
            if state == .waitingForBrowser { state = .browserClosed }
            return false
        case .denied(let err):
            activateApp()
            if err == "not_a_member" { markNotAMember() } else { state = .browserClosed }
            return false
        case .code(let code):
            activateApp()
            let form = EthosMemberAuth.formEncode([
                ("grant_type", "authorization_code"), ("code", code), ("redirect_uri", server.redirectURI),
                ("client_id", reg.client_id), ("code_verifier", pkce.verifier), ("resource", resource),
            ])
            guard let (tc, tdata) = await http("POST", endpoints.tok, headers: ["Content-Type": "application/x-www-form-urlencoded"], body: form),
                  (200...299).contains(tc), let tokens = try? JSONDecoder().decode(TokenResp.self, from: tdata),
                  !tokens.access_token.isEmpty else {
                if !Task.isCancelled && state == .waitingForBrowser { state = .offline }
                return false
            }
            guard !Task.isCancelled else { return false }
            let saved = keys.save(reg.client_id, EthosMemberAuth.clientIDAccount)
                && keys.save(tokens.access_token, EthosMemberAuth.accessTokenAccount)
                && keys.save(endpoints.tok.absoluteString, EthosMemberAuth.tokenEndpointAccount)
            if let r = tokens.refresh_token, !r.isEmpty { _ = keys.save(r, EthosMemberAuth.refreshTokenAccount) }
            guard saved else { clearStoredCredentials(); state = .offline; return false }
            if let name = EthosMemberAuth.sanitizedMemberName(tokens.member_name ?? tokens.name) {
                memberName = name
                defaults.set(name, forKey: Self.memberNameKey)
            }
            return await confirmMembership(hostActor: hostActor)
        }
    }

    private func performRefresh() async -> String? {
        guard let refresh = keys.read(EthosMemberAuth.refreshTokenAccount), !refresh.isEmpty,
              let clientID = keys.read(EthosMemberAuth.clientIDAccount), !clientID.isEmpty else { return nil }
        let tokenURL: URL
        if let saved = keys.read(EthosMemberAuth.tokenEndpointAccount), let u = URL(string: saved),
           EthosMemberAuth.isAllowedEndpoint(u, forOrigin: origin) {
            tokenURL = u
        } else if let discovered = await fetchDiscovery() {
            guard !Task.isCancelled else { return nil }
            tokenURL = discovered.tok
            _ = keys.save(tokenURL.absoluteString, EthosMemberAuth.tokenEndpointAccount)
        } else {
            if !Task.isCancelled { state = .offline }
            return nil
        }
        let form = EthosMemberAuth.formEncode([
            ("grant_type", "refresh_token"), ("refresh_token", refresh),
            ("client_id", clientID), ("resource", EthosMemberAuth.resourceURL(origin: origin).absoluteString),
        ])
        guard let (code, data) = await http("POST", tokenURL, headers: ["Content-Type": "application/x-www-form-urlencoded"], body: form) else {
            if !Task.isCancelled { state = .offline }
            return nil
        }
        guard !Task.isCancelled else { return nil }
        if (200...299).contains(code), let t = try? JSONDecoder().decode(TokenResp.self, from: data), !t.access_token.isEmpty {
            _ = keys.save(t.access_token, EthosMemberAuth.accessTokenAccount)
            if let rotated = t.refresh_token, !rotated.isEmpty { _ = keys.save(rotated, EthosMemberAuth.refreshTokenAccount) }
            return t.access_token
        }
        if code == 400 || code == 401 { clearStoredCredentials(); prefersLocalFallback = true; state = .sessionExpired }
        else { state = .offline }
        return nil
    }

    private func postRoomPass(accessToken: String, hostActor: String) async -> PassResult {
        guard let body = try? JSONSerialization.data(withJSONObject: ["host_actor": hostActor]),
              let (code, data) = await http("POST", EthosMemberAuth.resourceURL(origin: origin),
                                            headers: ["Authorization": "Bearer \(accessToken)", "Content-Type": "application/json"], body: body) else {
            return .offline
        }
        switch code {
        case 200...299:
            guard let p = try? JSONDecoder().decode(PassResp.self, from: data), !p.pass.isEmpty, !p.server.isEmpty else { return .offline }
            return .pass(EthosRoomPass(pass: p.pass, server: p.server, expiresIn: p.expires_in ?? 300,
                                       memberName: EthosMemberAuth.sanitizedMemberName(p.member_name ?? p.name)))
        case 401: return .signedOut
        case 403: return .notAMember
        case 429: return .tooMany
        default: return .offline
        }
    }

    private func markMemberConfirmed(server: String, name: String?) {
        let now = Date()
        defaults.set(now.timeIntervalSince1970, forKey: Self.confirmedAtKey)
        defaults.set(server, forKey: Self.confirmedServerKey)
        if let name = EthosMemberAuth.sanitizedMemberName(name) {
            defaults.set(name, forKey: Self.memberNameKey)
            memberName = name
        }
        (confirmedServer, prefersLocalFallback, state) = (server, false, .member(confirmedAt: now))
    }

    private func markNotAMember() {
        inFlightRefresh?.cancel(); inFlightRefresh = nil
        clearStoredCredentials()
        (confirmedServer, memberName, prefersLocalFallback, state) = (nil, nil, true, .notAMember)
    }

    private func clearStoredCredentials() {
        for a in EthosMemberAuth.allKeychainAccounts { _ = keys.delete(a) }
        for k in [Self.confirmedAtKey, Self.confirmedServerKey, Self.memberNameKey] { defaults.removeObject(forKey: k) }
    }
}
