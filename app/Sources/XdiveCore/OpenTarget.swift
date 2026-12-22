import Foundation
#if os(macOS) && canImport(AppKit)
import AppKit
#endif

/// An app, plain folder, web link or mail draft.
///
/// Pure: the file system is injected, so tests need no real apps. Paths
/// resolve only to existing plain folders (never a file, a package or a
/// program); names resolve to a well-known home folder ("downloads",
/// "desktop") or to `<name>.app` in the usual application folders,
/// case-insensitively. The client opens folders in Finder and apps with
/// NSWorkspace; nothing here launches anything.
public enum OpenTarget: Equatable, Sendable {
    case folder(path: String)
    case app(path: String)
    case link(url: URL, browser: URL?)

    public enum LinkError: String, Error {
        case scheme = "open_scheme_refused"
        case invalid = "open_invalid_url"
    }

    /// Default web/mail schemes always accepted by `linkURL(_:)`.
    public static let defaultSchemes: Set<String> = ["http", "https", "mailto"]

    /// Schemes unconditionally refused even if passed in `allowedSchemes` or registered with Launch Services.
    public static let refusedSchemes: Set<String> = [
        "file", "javascript", "data", "vbscript", "blob", "about",
        "ftp", "ssh", "smb", "afp", "vnc", "telnet",
        "tel", "facetime", "x-apple.systempreferences", "shortcuts",
        "applescript", "osascript", "sh", "zsh", "bash", "terminal",
    ]

    /// Validates a URL string against built-in schemes (`http`, `https`, `mailto`) plus optional
    /// DATA-declared `allowedSchemes` (and optional Launch Services `verifyRegisteredHandler`).
    /// Unsafe schemes (`file:`, `javascript:`, etc.) are unconditionally refused and never fall
    /// through to an application lookup.
    public static func linkURL(
        _ name: String,
        allowedSchemes: Set<String> = [],
        verifyRegisteredHandler: ((URL) -> URL?)? = nil
    ) throws -> URL? {
        let text = name.trimmingCharacters(in: .whitespaces)
        guard text.range(of: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#, options: .regularExpression) != nil else { return nil }
        let scheme = text.prefix { $0 != ":" }.lowercased()
        guard !refusedSchemes.contains(scheme) else { throw LinkError.scheme }

        let normalizedAllowed = Set(
            allowedSchemes
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty && !refusedSchemes.contains($0) }
        )
        let isBuiltin = defaultSchemes.contains(scheme)
        let isAllowedCustom = !isBuiltin && normalizedAllowed.contains(scheme)
        let isVerifiedCustom = !isBuiltin && !isAllowedCustom && verifyRegisteredHandler != nil

        guard isBuiltin || isAllowedCustom || isVerifiedCustom else { throw LinkError.scheme }

        let maxLength = isBuiltin ? 200 : 1024
        guard text.count <= maxLength, !text.contains("\\"),
              text.rangeOfCharacter(from: .controlCharacters) == nil,
              let decoded = text.removingPercentEncoding,
              decoded.rangeOfCharacter(from: .controlCharacters) == nil,
              let url = URL(string: text, encodingInvalidCharacters: false),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.user == nil, parts.password == nil else { throw LinkError.invalid }

        if scheme == "mailto" {
            guard parts.host == nil, parts.fragment == nil,
                  parts.percentEncodedPath.range(of: #"^[^@/:,;?&%]+@[\w.-]+$"#, options: .regularExpression) != nil,
                  (parts.queryItems ?? []).allSatisfy({ ["subject", "body"].contains($0.name.lowercased()) && $0.value != nil })
            else { throw LinkError.invalid }
        } else if isBuiltin {
            guard let host = parts.percentEncodedHost, !host.isEmpty, !host.contains("%"),
                  parts.port.map({ (1...65535).contains($0) }) ?? true else { throw LinkError.invalid }
        } else {
            let hasHost = !(parts.percentEncodedHost ?? "").isEmpty
            let hasPath = !parts.percentEncodedPath.isEmpty
            guard hasHost || hasPath,
                  !(parts.percentEncodedHost ?? "").contains("%"),
                  parts.port.map({ (1...65535).contains($0) }) ?? true else { throw LinkError.invalid }
            if let verifyRegisteredHandler {
                guard verifyRegisteredHandler(url) != nil else { throw LinkError.scheme }
            }
        }
        return url
    }

    #if os(macOS) && canImport(AppKit)
    /// Validates a DATA-declared custom harness URL and verifies macOS Launch Services has a
    /// registered application handler via `NSWorkspace.shared.urlForApplication(toOpen:)`.
    public static func verifiedHarnessURL(
        _ name: String,
        allowedSchemes: Set<String> = []
    ) throws -> URL? {
        try linkURL(
            name,
            allowedSchemes: allowedSchemes,
            verifyRegisteredHandler: { NSWorkspace.shared.urlForApplication(toOpen: $0) }
        )
    }
    #endif

    /// Spoken folder names -> path under the home folder ("" = home itself),
    /// or an absolute path.
    public static let folders: [String: String] = [
        "home": "", "home folder": "", "desktop": "Desktop", "documents": "Documents", "downloads": "Downloads",
        "pictures": "Pictures", "music": "Music", "movies": "Movies", "public": "Public",
        "applications": "/Applications",
    ]

    public static func appDirectories(home: String) -> [String] {
        ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
         home + "/Applications"]
    }

    /// - Parameters:
    ///   - isFolder: true when `path` is an existing plain folder (not a package).
    ///   - list: the entry names of a directory.
    public static func resolve(_ name: String, home: String, isFolder: (String) -> Bool,
                               list: (String) -> [String]) -> OpenTarget? {
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty, !n.contains("\0") else { return nil }
        if n.hasPrefix("/") || n == "~" || n.hasPrefix("~/") {
            let raw = n.hasPrefix("~") ? home + n.dropFirst() : n
            let path = (raw as NSString).standardizingPath
            return isFolder(path) ? .folder(path: path) : nil
        }
        let low = n.lowercased()
        if let sub = folders[low] {
            let path = sub.hasPrefix("/") ? sub : sub.isEmpty ? home : home + "/" + sub
            if isFolder(path) { return .folder(path: path) }
        }
        guard !n.contains("/") else { return nil }
        let want = low.hasSuffix(".app") ? low : low + ".app"
        for dir in appDirectories(home: home) {
            if let hit = list(dir).first(where: { $0.lowercased() == want }) { return .app(path: dir + "/" + hit) }
        }
        return nil
    }
}
