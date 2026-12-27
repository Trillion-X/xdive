import AppKit
import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Keychain Storage Abstraction

/// Persists ethös OAuth credentials in the Mac Keychain.
/// Account names use the `ethos.oauth.` prefix — intentionally distinct from `BrainLaunch.keyAccounts`
/// and `BrainLaunch.serverKeys` so they are never handed to the brain or any AI, while still being
/// included in `AppState.diagnosticReport()` redaction via `KeychainStore.accounts()`.
public protocol EthosAuthStorage: Sendable {
    func save(_ value: String, account: String) -> Bool
    func read(account: String) -> String?
    func delete(account: String) -> Bool
}

public struct KeychainEthosStorage: EthosAuthStorage {
    public init() {}

    @discardableResult
    public func save(_ value: String, account: String) -> Bool {
        KeychainStore.save(value, account: account)
    }

    public func read(account: String) -> String? {
        KeychainStore.read(account: account)
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        KeychainStore.delete(account: account)
    }
}

/// Thread-safe in-memory storage for hermetic tests (never touches the user's login Keychain).
public final class InMemoryEthosStorage: EthosAuthStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]

    public init(_ initial: [String: String] = [:]) {
        self.values = initial
    }

    @discardableResult
    public func save(_ value: String, account: String) -> Bool {
        lock.withLock { values[account] = value }
        return true
    }

    public func read(account: String) -> String? {
        lock.withLock { values[account] }
    }

    @discardableResult
    public func delete(account: String) -> Bool {
        lock.withLock { values.removeValue(forKey: account) != nil }
    }

    public var snapshot: [String: String] {
        lock.withLock { values }
    }
}

// MARK: - Models & Calm States

/// A short-lived signed pass from ethös (`POST /api/room-pass`). Never logs or prints the pass string.
public struct EthosRoomPass: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public let pass: String
    public let server: String
    public let expiresIn: Int

    public init(pass: String, server: String, expiresIn: Int) {
        self.pass = pass
        self.server = server
        self.expiresIn = expiresIn
    }

    public var description: String {
        "EthosRoomPass(server: \(server), expiresIn: \(expiresIn), pass: [redacted])"
    }

    public var debugDescription: String { description }
}

/// Every answer from ethös has its own calm, plain-language state.
/// Never carries a key, pass, email address, or raw server error.
public enum EthosMemberState: Equatable, Sendable {
    case signedOut
    case waitingForBrowser
    case member(confirmedAt: Date?)
    case notAMember
    case tooMany
    case offline
    case browserClosed
    case sessionExpired

    /// True only when ethös has actually confirmed active membership.
    public var isConfirmedMember: Bool {
        if case .member = self { return true }
        return false
    }

    /// Plain one-line label for Invite and compact surfaces — written for someone who has never heard of ethös.
    public var inviteLine: String {
        switch self {
        case .signedOut:
            return "Share anywhere with ethös"
        case .waitingForBrowser:
            return "Finish in your browser"
        case .member:
            return "ethös · Ready for any friend"
        case .notAMember:
            return "ethös rooms are for members, and xDive stays free on this Mac."
        case .tooMany:
            return "You've opened too many rooms this hour. Try again in a bit."
        case .offline:
            return "Couldn't reach ethös right now. Check your internet, then try again."
        case .browserClosed:
            return "Sign-in didn't finish in your browser. Try again whenever you're ready."
        case .sessionExpired:
            return "Your ethös sign-in ended. Sign in again to open rooms anywhere."
        }
    }

    /// Plain subtitle shown in Settings > Sharing > ethös.
    public var settingsSubtitle: String {
        switch self {
        case .signedOut:
            return "Open rooms for any friend with one click, no setup."
        case .waitingForBrowser:
            return "Allow xDive in your browser to finish signing in."
        case .member:
            return "Confirmed member · New rooms open on ethös."
        case .notAMember, .tooMany, .offline, .browserClosed, .sessionExpired:
            return inviteLine
        }
    }

    /// Action label when the state offers a direct next step.
    public var actionTitle: String? {
        switch self {
        case .signedOut, .sessionExpired:
            return "Sign in"
        case .waitingForBrowser:
            return "Cancel"
        case .member:
            return "Sign out"
        case .offline, .browserClosed:
            return "Try again"
        case .notAMember, .tooMany:
            return nil
        }
    }

    /// SF Symbol representing this state calmly.
    public var symbol: String {
        switch self {
        case .signedOut, .sessionExpired:
            return "globe"
        case .waitingForBrowser:
            return "safari"
        case .member:
            return "checkmark.circle.fill"
        case .notAMember:
            return "person.crop.circle"
        case .tooMany:
            return "clock"
        case .offline:
            return "wifi.slash"
        case .browserClosed:
            return "arrow.clockwise"
        }
    }
}

// MARK: - Protocol Helpers (Discovery, PKCE, Sanitization)

public enum EthosMemberAuth {
    public static let defaultOrigin = URL(string: "https://ethos.house")!
    public static let scope = "ethos.rooms offline_access"

    public static let clientIDAccount = "ethos.oauth.client_id"
    public static let accessTokenAccount = "ethos.oauth.access_token"
    public static let refreshTokenAccount = "ethos.oauth.refresh_token"
    public static let tokenEndpointAccount = "ethos.oauth.token_endpoint"

    public static let allKeychainAccounts: [String] = [
        clientIDAccount,
        accessTokenAccount,
        refreshTokenAccount,
        tokenEndpointAccount,
    ]

    public static func discoveryURL(origin: URL = defaultOrigin) -> URL {
        trimmedOrigin(origin).appendingPathComponent(".well-known/oauth-authorization-server/api/auth")
    }

    public static func resourceURL(origin: URL = defaultOrigin) -> URL {
        trimmedOrigin(origin).appendingPathComponent("api/room-pass")
    }

    public static func trimmedOrigin(_ origin: URL) -> URL {
        let s = origin.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return URL(string: s) ?? origin
    }

    /// Sanitizes any display/actor string to match ethös's strict `/^[\w.:@-]{1,80}$/` rule.
    public static func validHostActor(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let mapped = trimmed.unicodeScalars.map { scalar -> Character in
            let v = scalar.value
            let isWord = (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x5F
            let isAllowed = isWord || v == 0x2E || v == 0x3A || v == 0x40 || v == 0x2D
            return isAllowed ? Character(scalar) : "-"
        }
        let collapsed = String(mapped)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let bounded = String(collapsed.prefix(80))
        return bounded.isEmpty ? "host" : bounded
    }

    public static func makePKCE() -> (verifier: String, challenge: String) {
        let verifier = randomBase64URL(byteCount: 32)
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(digest))
        return (verifier, challenge)
    }

    public static func makeState() -> String {
        randomBase64URL(byteCount: 24)
    }

    public static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: max(16, byteCount))
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        return base64URLEncode(Data(bytes))
    }

    public static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    public static func formEncode(_ pairs: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let body = pairs.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(body.utf8)
    }

    static func isAllowedEndpoint(_ url: URL, forOrigin origin: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        if scheme == "https" { return true }
        // Plain HTTP is allowed ONLY when the configured origin itself is loopback (for local 127.0.0.1 tests).
        let originHost = origin.host?.lowercased() ?? ""
        let originIsLoopback = originHost == "127.0.0.1" || originHost == "localhost" || originHost == "::1"
        let targetIsLoopback = host == "127.0.0.1" || host == "localhost" || host == "::1"
        return scheme == "http" && originIsLoopback && targetIsLoopback
    }
}

// MARK: - Loopback OAuth Callback Listener (`http://127.0.0.1:<port>/callback`)

enum LoopbackOAuthResult: Sendable, Equatable {
    case code(String, state: String)
    case denied(String)
    case closed
}

final class LoopbackOAuthServer: @unchecked Sendable {
    private let listenFD: Int32
    let port: UInt16
    var redirectURI: String { "http://127.0.0.1:\(port)/callback" }

    private let lock = NSLock()
    private var cancelled = false
    private var closedFD = false

    init() throws {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: "xdive.ethos.oauth", code: 1)
        }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "xdive.ethos.oauth", code: 2)
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameOK = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        guard nameOK == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "xdive.ethos.oauth", code: 3)
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)
    }

    deinit {
        closeSocket()
    }

    func cancel() {
        lock.withLock { cancelled = true }
        closeSocket()
    }

    private func closeSocket() {
        let shouldClose = lock.withLock { () -> Bool in
            if closedFD { return false }
            closedFD = true
            return true
        }
        if shouldClose {
            Darwin.close(listenFD)
        }
    }

    private var isCancelled: Bool {
        lock.withLock { cancelled }
    }

    func waitForCallback(timeout: TimeInterval) async -> LoopbackOAuthResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                let result = self.runLoop(timeout: timeout)
                self.closeSocket()
                continuation.resume(returning: result)
            }
        }
    }

    private func runLoop(timeout: TimeInterval) -> LoopbackOAuthResult {
        let deadline = Date().addingTimeInterval(max(0.05, timeout))
        while !isCancelled && Date() < deadline {
            var pfd = pollfd(fd: listenFD, events: Int16(POLLIN), revents: 0)
            let remainingMs = Int32(max(10, min(100, deadline.timeIntervalSinceNow * 1000)))
            let rc = Darwin.poll(&pfd, 1, remainingMs)
            if rc <= 0 { continue }
            if (pfd.revents & Int16(POLLIN)) == 0 { continue }

            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 { continue }

            if let parsed = handleClient(clientFD) {
                return parsed
            }
        }
        return .closed
    }

    private func handleClient(_ clientFD: Int32) -> LoopbackOAuthResult? {
        defer { Darwin.close(clientFD) }
        var tv = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var buffer = [UInt8](repeating: 0, count: 16_384)
        let n = Darwin.recv(clientFD, &buffer, buffer.count, 0)
        guard n > 0 else { return nil }

        let requestText = String(decoding: buffer.prefix(n), as: UTF8.self)
        guard let firstLine = requestText.split(separator: "\r\n", maxSplits: 1).first ?? requestText.split(separator: "\n", maxSplits: 1).first else {
            sendResponse(clientFD, status: "400 Bad Request", html: Self.closedHTML)
            return nil
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2, parts[0].uppercased() == "GET" else {
            sendResponse(clientFD, status: "405 Method Not Allowed", html: Self.closedHTML)
            return nil
        }
        let target = String(parts[1])
        guard let components = URLComponents(string: "http://127.0.0.1\(target)") else {
            sendResponse(clientFD, status: "400 Bad Request", html: Self.closedHTML)
            return nil
        }
        guard components.path == "/callback" else {
            sendResponse(clientFD, status: "404 Not Found", html: "<!doctype html><title>Not found</title>")
            return nil
        }

        let items = Dictionary(
            (components.queryItems ?? []).compactMap { item -> (String, String)? in
                guard let value = item.value else { return nil }
                return (item.name, value)
            },
            uniquingKeysWith: { first, _ in first }
        )

        if let error = items["error"], !error.isEmpty {
            sendResponse(clientFD, status: "200 OK", html: Self.deniedHTML)
            return .denied(error)
        }
        if let code = items["code"], !code.isEmpty, let state = items["state"], !state.isEmpty {
            sendResponse(clientFD, status: "200 OK", html: Self.successHTML)
            return .code(code, state: state)
        }
        sendResponse(clientFD, status: "400 Bad Request", html: Self.closedHTML)
        return .closed
    }

    private func sendResponse(_ fd: Int32, status: String, html: String) {
        let body = Data(html.utf8)
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(body)
        _ = payload.withUnsafeBytes { raw in
            Darwin.send(fd, raw.baseAddress, raw.count, 0)
        }
    }

    private static let successHTML = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><title>xDive</title>
    <style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;background:#f4f0e8;color:#191919}@media(prefers-color-scheme:dark){body{background:#0d0d0d;color:#f4f0e8}}.card{max-width:340px;text-align:center;padding:28px}</style>
    </head><body><div class="card"><h2>You're signed in.</h2><p>You can close this tab and return to xDive.</p></div></body></html>
    """

    private static let deniedHTML = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><title>xDive</title>
    <style>body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;display:grid;place-items:center;min-height:100vh;margin:0;background:#f4f0e8;color:#191919}@media(prefers-color-scheme:dark){body{background:#0d0d0d;color:#f4f0e8}}.card{max-width:340px;text-align:center;padding:28px}</style>
    </head><body><div class="card"><h2>No problem.</h2><p>You can close this tab. xDive stays free on your Mac.</p></div></body></html>
    """

    private static let closedHTML = """
    <!doctype html><html lang="en"><head><meta charset="utf-8"><meta name="referrer" content="no-referrer"><title>xDive</title></head>
    <body><p>You can close this tab and return to xDive.</p></body></html>
    """
}

// MARK: - Ethös Auth Controller

/// Manages ethös OAuth sign-in, Keychain credential lifecycle, refresh-token rotation,
/// and short-lived room passes for opening rooms on ethös's server.
@MainActor
public final class EthosAuthController: ObservableObject {
    public typealias BrowserOpener = @MainActor (URL) -> Bool
    public typealias AppActivator = @MainActor () -> Void

    private static let confirmedAtDefaultsKey = "xdive.ethos.membershipConfirmedAt"
    private static let confirmedServerDefaultsKey = "xdive.ethos.confirmedServer"

    @Published public private(set) var state: EthosMemberState
    @Published public private(set) var confirmedServer: String?
    /// True after the person explicitly signed out or ethös ended their session/membership,
    /// so the next room opens on this Mac instead of retrying ethös.
    @Published public private(set) var prefersLocalFallback: Bool = false

    /// Called right after browser sign-in completes and tokens are saved in Keychain.
    /// Wired by `LiveSurfaceShareController` so signing in immediately opens the room on ethös.
    public var onSignedIn: (@MainActor () async -> Void)?

    public let origin: URL
    private let storage: EthosAuthStorage
    private let defaults: UserDefaults
    private let session: URLSession
    private let openBrowser: BrowserOpener
    private let activateApp: AppActivator
    private let browserTimeout: TimeInterval

    private var activeServer: LoopbackOAuthServer?
    private var activeSignInTask: Task<Bool, Never>?
    private var inFlightRefresh: Task<String?, Never>?

    public init(
        origin: URL = EthosMemberAuth.defaultOrigin,
        storage: EthosAuthStorage = KeychainEthosStorage(),
        defaults: UserDefaults = .standard,
        session: URLSession = .shared,
        openBrowser: @escaping BrowserOpener = { NSWorkspace.shared.open($0) },
        activateApp: @escaping AppActivator = { NSApp.activate(ignoringOtherApps: true) },
        browserTimeout: TimeInterval = 180
    ) {
        self.origin = EthosMemberAuth.trimmedOrigin(origin)
        self.storage = storage
        self.defaults = defaults
        self.session = session
        self.openBrowser = openBrowser
        self.activateApp = activateApp
        self.browserTimeout = browserTimeout

        let hasCreds = (storage.read(account: EthosMemberAuth.accessTokenAccount)?.isEmpty == false)
            || (storage.read(account: EthosMemberAuth.refreshTokenAccount)?.isEmpty == false)
        let confirmedTS = defaults.double(forKey: Self.confirmedAtDefaultsKey)
        if hasCreds && confirmedTS > 0 {
            self.state = .member(confirmedAt: Date(timeIntervalSince1970: confirmedTS))
            self.confirmedServer = defaults.string(forKey: Self.confirmedServerDefaultsKey)
        } else {
            self.state = .signedOut
            self.confirmedServer = nil
        }
    }

    /// True whenever the Mac Keychain currently holds an ethös access or refresh key.
    public var hasSavedCredentials: Bool {
        (storage.read(account: EthosMemberAuth.accessTokenAccount)?.isEmpty == false)
            || (storage.read(account: EthosMemberAuth.refreshTokenAccount)?.isEmpty == false)
    }

    /// Preview helper for static snapshots and tests.
    public static func preview(state: EthosMemberState) -> EthosAuthController {
        let controller = EthosAuthController(
            storage: InMemoryEthosStorage(),
            defaults: UserDefaults(suiteName: "ai.xdive.ethos.preview.\(UUID().uuidString)") ?? .standard,
            openBrowser: { _ in false },
            activateApp: {}
        )
        controller.state = state
        return controller
    }

    /// Starts the one-press browser sign-in flow.
    /// Two presses at once: ignores the second press while a sign-in is already waiting for the browser.
    @discardableResult
    public func signIn(hostActor: String = "host") async -> Bool {
        guard activeSignInTask == nil, state != .waitingForBrowser else {
            return false
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            return await self.performSignIn(hostActor: hostActor)
        }
        activeSignInTask = task
        let ok = await task.value
        if activeSignInTask == task {
            activeSignInTask = nil
        }
        return ok
    }

    /// Cancels an in-flight browser sign-in calmly.
    public func cancelSignIn() {
        activeServer?.cancel()
        activeServer = nil
        activeSignInTask?.cancel()
        activeSignInTask = nil
        if state == .waitingForBrowser {
            state = hasSavedCredentials && defaults.double(forKey: Self.confirmedAtDefaultsKey) > 0
                ? .member(confirmedAt: Date(timeIntervalSince1970: defaults.double(forKey: Self.confirmedAtDefaultsKey)))
                : .signedOut
        }
    }

    /// Signs out locally: wipes all ethös keys from Keychain and clears confirmed status.
    /// Never cuts off a room that is already running; only the next room opens on this Mac.
    public func signOut() {
        activeServer?.cancel()
        activeServer = nil
        activeSignInTask?.cancel()
        activeSignInTask = nil
        inFlightRefresh?.cancel()
        inFlightRefresh = nil
        clearStoredCredentials()
        confirmedServer = nil
        prefersLocalFallback = true
        state = .signedOut
    }

    /// Asks ethös for a short-lived room pass (`POST /api/room-pass`) for `hostActor`.
    /// On 401 `signed_out`: refreshes once, rotates the refresh key in Keychain, and retries once.
    /// On 403 `not_a_member`: transitions calmly to `.notAMember` so the next room opens on this Mac.
    public func requestRoomPass(hostActor rawHostActor: String) async -> EthosRoomPass? {
        let hostActor = EthosMemberAuth.validHostActor(rawHostActor)
        let accessToken: String
        if let stored = storage.read(account: EthosMemberAuth.accessTokenAccount), !stored.isEmpty {
            accessToken = stored
        } else if let refreshed = await refreshTokens() {
            accessToken = refreshed
        } else {
            return nil
        }

        let first = await postRoomPass(accessToken: accessToken, hostActor: hostActor)
        switch first {
        case .pass(let roomPass):
            markMemberConfirmed(server: roomPass.server)
            return roomPass

        case .signedOut:
            // Refresh ONCE, saving rotated refresh token in Keychain, then retry once.
            guard let refreshed = await refreshTokens() else {
                if state != .offline {
                    clearStoredCredentials()
                    prefersLocalFallback = true
                    state = .sessionExpired
                }
                return nil
            }
            let second = await postRoomPass(accessToken: refreshed, hostActor: hostActor)
            switch second {
            case .pass(let roomPass):
                markMemberConfirmed(server: roomPass.server)
                return roomPass
            case .signedOut:
                clearStoredCredentials()
                prefersLocalFallback = true
                state = .sessionExpired
                return nil
            case .notAMember:
                markNotAMember()
                return nil
            case .tooMany:
                state = .tooMany
                return nil
            case .offline:
                state = .offline
                return nil
            }

        case .notAMember:
            markNotAMember()
            return nil

        case .tooMany:
            state = .tooMany
            return nil

        case .offline:
            state = .offline
            return nil
        }
    }

    /// Refreshes the OAuth access key using the stored refresh key, saving the newly rotated
    /// refresh key to the Mac Keychain on every use. Concurrent callers share one request.
    public func refreshTokens() async -> String? {
        if let existing = inFlightRefresh {
            return await existing.value
        }
        let task = Task<String?, Never> { @MainActor [weak self] in
            guard let self else { return nil }
            return await self.performRefresh()
        }
        inFlightRefresh = task
        let result = await task.value
        inFlightRefresh = nil
        return result
    }

    // MARK: - Private OAuth Mechanics

    private struct DiscoveryDocument: Decodable {
        let registration_endpoint: String?
        let authorization_endpoint: String?
        let token_endpoint: String?
    }

    private struct RegistrationResponse: Decodable {
        let client_id: String
    }

    private struct TokenResponse: Decodable {
        let access_token: String
        let refresh_token: String?
        let expires_in: Int?
    }

    private struct RoomPassResponse: Decodable {
        let pass: String
        let server: String
        let expires_in: Int?
    }

    private enum RoomPassOutcome {
        case pass(EthosRoomPass)
        case signedOut
        case notAMember
        case tooMany
        case offline
    }

    private func performSignIn(hostActor: String) async -> Bool {
        prefersLocalFallback = false
        state = .waitingForBrowser

        guard let endpoints = await fetchDiscovery() else {
            if state == .waitingForBrowser { state = .offline }
            return false
        }

        let server: LoopbackOAuthServer
        do {
            server = try LoopbackOAuthServer()
        } catch {
            state = .offline
            return false
        }
        activeServer = server
        defer {
            server.cancel()
            if activeServer === server { activeServer = nil }
        }

        guard let clientID = await registerClient(at: endpoints.registration, redirectURI: server.redirectURI) else {
            if state == .waitingForBrowser { state = .offline }
            return false
        }

        let pkce = EthosMemberAuth.makePKCE()
        let oauthState = EthosMemberAuth.makeState()
        let resource = EthosMemberAuth.resourceURL(origin: origin).absoluteString

        guard var authComponents = URLComponents(url: endpoints.authorization, resolvingAgainstBaseURL: false) else {
            state = .offline
            return false
        }
        authComponents.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "redirect_uri", value: server.redirectURI),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "scope", value: EthosMemberAuth.scope),
            URLQueryItem(name: "resource", value: resource),
            URLQueryItem(name: "state", value: oauthState),
        ]
        guard let authorizeURL = authComponents.url else {
            state = .offline
            return false
        }

        guard openBrowser(authorizeURL) else {
            state = .browserClosed
            return false
        }

        let callback = await server.waitForCallback(timeout: browserTimeout)
        if Task.isCancelled { return false }

        switch callback {
        case .closed:
            if state == .waitingForBrowser { state = .browserClosed }
            return false

        case .denied(let error):
            activateApp()
            if error == "not_a_member" {
                markNotAMember()
            } else {
                state = .browserClosed
            }
            return false

        case .code(let code, let returnedState):
            activateApp()
            guard returnedState == oauthState else {
                state = .browserClosed
                return false
            }

            let exchanged = await exchangeCode(
                at: endpoints.token,
                code: code,
                redirectURI: server.redirectURI,
                clientID: clientID,
                codeVerifier: pkce.verifier,
                resource: resource
            )
            guard let tokens = exchanged else {
                if state == .waitingForBrowser { state = .offline }
                return false
            }

            let savedClient = storage.save(clientID, account: EthosMemberAuth.clientIDAccount)
            let savedAccess = storage.save(tokens.access_token, account: EthosMemberAuth.accessTokenAccount)
            let savedEndpoint = storage.save(endpoints.token.absoluteString, account: EthosMemberAuth.tokenEndpointAccount)
            if let refresh = tokens.refresh_token, !refresh.isEmpty {
                _ = storage.save(refresh, account: EthosMemberAuth.refreshTokenAccount)
            }
            guard savedClient && savedAccess && savedEndpoint else {
                state = .offline
                return false
            }

            if let onSignedIn {
                await onSignedIn()
            } else {
                _ = await requestRoomPass(hostActor: hostActor)
            }
            return state.isConfirmedMember
        }
    }

    private func fetchDiscovery() async -> (registration: URL, authorization: URL, token: URL)? {
        let url = EthosMemberAuth.discoveryURL(origin: origin)
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let doc = try? JSONDecoder().decode(DiscoveryDocument.self, from: data) else {
            return nil
        }

        let regURL = doc.registration_endpoint.flatMap(URL.init(string:))
            ?? origin.appendingPathComponent("api/auth/oauth2/register")
        let authURL = doc.authorization_endpoint.flatMap(URL.init(string:))
            ?? origin.appendingPathComponent("api/auth/oauth2/authorize")
        let tokURL = doc.token_endpoint.flatMap(URL.init(string:))
            ?? origin.appendingPathComponent("api/auth/oauth2/token")

        guard EthosMemberAuth.isAllowedEndpoint(regURL, forOrigin: origin),
              EthosMemberAuth.isAllowedEndpoint(authURL, forOrigin: origin),
              EthosMemberAuth.isAllowedEndpoint(tokURL, forOrigin: origin) else {
            return nil
        }
        return (regURL, authURL, tokURL)
    }

    private func registerClient(at url: URL, redirectURI: String) async -> String? {
        let body: [String: Any] = [
            "client_name": "xDive",
            "application_type": "native",
            "redirect_uris": [redirectURI],
            "response_types": ["code"],
            "grant_types": ["authorization_code", "refresh_token"],
            "token_endpoint_auth_method": "none",
            "scope": EthosMemberAuth.scope,
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = bodyData

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let reg = try? JSONDecoder().decode(RegistrationResponse.self, from: data),
              !reg.client_id.isEmpty else {
            return nil
        }
        return reg.client_id
    }

    private func exchangeCode(
        at url: URL,
        code: String,
        redirectURI: String,
        clientID: String,
        codeVerifier: String,
        resource: String
    ) async -> TokenResponse? {
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = EthosMemberAuth.formEncode([
            ("grant_type", "authorization_code"),
            ("code", code),
            ("redirect_uri", redirectURI),
            ("client_id", clientID),
            ("code_verifier", codeVerifier),
            ("resource", resource),
        ])

        guard let (data, response) = try? await session.data(for: req),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              let tokens = try? JSONDecoder().decode(TokenResponse.self, from: data),
              !tokens.access_token.isEmpty else {
            return nil
        }
        return tokens
    }

    private func performRefresh() async -> String? {
        guard let refreshToken = storage.read(account: EthosMemberAuth.refreshTokenAccount), !refreshToken.isEmpty,
              let clientID = storage.read(account: EthosMemberAuth.clientIDAccount), !clientID.isEmpty else {
            return nil
        }
        let tokenURL: URL
        if let saved = storage.read(account: EthosMemberAuth.tokenEndpointAccount),
           let parsed = URL(string: saved),
           EthosMemberAuth.isAllowedEndpoint(parsed, forOrigin: origin) {
            tokenURL = parsed
        } else if let discovered = await fetchDiscovery() {
            tokenURL = discovered.token
            _ = storage.save(tokenURL.absoluteString, account: EthosMemberAuth.tokenEndpointAccount)
        } else {
            state = .offline
            return nil
        }

        let resource = EthosMemberAuth.resourceURL(origin: origin).absoluteString
        var req = URLRequest(url: tokenURL)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = EthosMemberAuth.formEncode([
            ("grant_type", "refresh_token"),
            ("refresh_token", refreshToken),
            ("client_id", clientID),
            ("resource", resource),
        ])

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else {
                state = .offline
                return nil
            }
            if (200...299).contains(http.statusCode),
               let tokens = try? JSONDecoder().decode(TokenResponse.self, from: data),
               !tokens.access_token.isEmpty {
                _ = storage.save(tokens.access_token, account: EthosMemberAuth.accessTokenAccount)
                // Always save the newly rotated refresh token in Keychain on every use.
                if let rotated = tokens.refresh_token, !rotated.isEmpty {
                    _ = storage.save(rotated, account: EthosMemberAuth.refreshTokenAccount)
                }
                return tokens.access_token
            }
            if http.statusCode == 400 || http.statusCode == 401 {
                clearStoredCredentials()
                prefersLocalFallback = true
                state = .sessionExpired
                return nil
            }
            state = .offline
            return nil
        } catch {
            state = .offline
            return nil
        }
    }

    private func postRoomPass(accessToken: String, hostActor: String) async -> RoomPassOutcome {
        let url = EthosMemberAuth.resourceURL(origin: origin)
        guard let bodyData = try? JSONSerialization.data(withJSONObject: ["host_actor": hostActor]) else {
            return .offline
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 10
        req.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = bodyData

        do {
            let (data, response) = try await session.data(for: req)
            guard let http = response as? HTTPURLResponse else { return .offline }
            switch http.statusCode {
            case 200...299:
                guard let decoded = try? JSONDecoder().decode(RoomPassResponse.self, from: data),
                      !decoded.pass.isEmpty,
                      !decoded.server.isEmpty else {
                    return .offline
                }
                return .pass(EthosRoomPass(
                    pass: decoded.pass,
                    server: decoded.server,
                    expiresIn: decoded.expires_in ?? 300
                ))
            case 401:
                return .signedOut
            case 403:
                return .notAMember
            case 429:
                return .tooMany
            default:
                return .offline
            }
        } catch {
            return .offline
        }
    }

    private func markMemberConfirmed(server: String) {
        let now = Date()
        defaults.set(now.timeIntervalSince1970, forKey: Self.confirmedAtDefaultsKey)
        defaults.set(server, forKey: Self.confirmedServerDefaultsKey)
        confirmedServer = server
        prefersLocalFallback = false
        state = .member(confirmedAt: now)
    }

    private func markNotAMember() {
        defaults.removeObject(forKey: Self.confirmedAtDefaultsKey)
        defaults.removeObject(forKey: Self.confirmedServerDefaultsKey)
        confirmedServer = nil
        prefersLocalFallback = true
        state = .notAMember
    }

    private func clearStoredCredentials() {
        for account in EthosMemberAuth.allKeychainAccounts {
            _ = storage.delete(account: account)
        }
        defaults.removeObject(forKey: Self.confirmedAtDefaultsKey)
        defaults.removeObject(forKey: Self.confirmedServerDefaultsKey)
    }
}
