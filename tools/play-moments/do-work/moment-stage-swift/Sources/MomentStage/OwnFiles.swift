// The only addresses a page may load: the player's folder, the person's own files, and the pieces the app hands over.
import UniformTypeIdentifiers
import WebKit

/// A piece that is made when a page asks for it, such as the picture of the screen a moment plays on. It never lies in a file.
public struct MomentPiece {
    let type: String
    let make: @MainActor (_ display: CGDirectDisplayID) async -> Data?

    /// `type`: what the bytes are, such as `image/jpeg`. When `make` gives nil, the page shows what stands in for it.
    public init(type: String, make: @escaping @MainActor (_ display: CGDirectDisplayID) async -> Data?) {
        (self.type, self.make) = (type, make)
    }
}

@MainActor final class OwnFiles: NSObject, WKURLSchemeHandler {
    static let scheme = "moments"
    private static let base = "moments://player/"

    private let root: URL
    private let own: URL?
    private enum Handed { case file(URL), made(MomentPiece, CGDirectDisplayID) }
    private var handed: [String: Handed] = [:]
    private var handedOut = 0
    /// Asked for and not made yet. What the page calls off is not answered.
    private var making: Set<ObjectIdentifier> = []

    init(root: URL, own: URL? = nil) {
        self.root = root.resolvingSymlinksInPath().standardizedFileURL
        self.own = own?.resolvingSymlinksInPath().standardizedFileURL
    }

    var start: URL {
        let shown = FileManager.default.fileExists(atPath: root.appendingPathComponent("show/moments.html").path)
        return URL(string: Self.base + (shown ? "show/moments.html" : "moments.html"))!
    }

    /// Gives each handed piece (a file URL, a path or a `MomentPiece`) an address the page can load. Without a `display` there is
    /// nothing to make a piece of: a film and a picture in a menu show what stands in for it.
    func hand(_ pieces: [String: Any], on display: CGDirectDisplayID? = nil) -> [String: String] {
        var addresses: [String: String] = [:]
        for (key, value) in pieces {
            let file: URL
            if let piece = value as? MomentPiece {
                guard let display else { continue }
                handedOut += 1
                handed["handed/\(handedOut)/made"] = .made(piece, display)
                addresses[key] = "\(Self.base)handed/\(handedOut)/made"
                continue
            } else if let url = value as? URL {
                file = url
            } else if let text = value as? String {
                file = text.hasPrefix("file:") ? URL(string: text) ?? URL(fileURLWithPath: text) : URL(fileURLWithPath: text)
            } else {
                continue
            }
            guard file.isFileURL, let name = file.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
            else { continue }
            // The same file keeps its address, however often it is handed over.
            let known = handed.first { if case .file(file) = $0.value { true } else { false } }
            let number = known.flatMap { Int($0.key.split(separator: "/")[1]) } ?? handedOut + 1
            handedOut = max(handedOut, number)
            handed["handed/\(number)/\(file.lastPathComponent)"] = .file(file)
            addresses[key] = "\(Self.base)handed/\(number)/\(name)"
        }
        return addresses
    }

    func forget() { handed = [:] }

    /// The programs that ask something that matters, as the player's rows name them, before any page has said so.
    var shipped: [String: Any] {
        guard inside("built-stored-bytes/data.json") != nil else { return [:] }
        return MomentTables.shipped(in: root)
    }

    func askers() -> Set<String> {
        let rows = shipped
        return Set((rows["askers"] as? [String: Any])?.keys.map { $0 } ?? [])
    }

    private func path(_ address: URL) -> String? {
        address.scheme == Self.scheme && address.host == "player" ? String(address.path.drop(while: { $0 == "/" })) : nil
    }

    func resolve(_ address: URL) -> URL? {
        guard let path = path(address) else { return nil }
        switch handed[path] {
        case .file(let file): return file
        case .made: return nil
        case nil: return inside(path)
        }
    }

    /// A sound as the player names it: one of our addresses, or as a piece's row writes it, by the same rule as
    /// the player's: a path from the folder, or only a name under `pieces/<kind>s`.
    func sound(_ name: String, kind: String) -> URL? {
        if name.hasPrefix("\(Self.scheme):") { return URL(string: name).flatMap(resolve) }
        return inside(name.contains("/") ? name : "pieces/\(kind)s/\(name)")
    }

    /// `own/…` is one of the person's own files, everything else lies in the player's folder.
    func inside(_ path: String) -> URL? {
        let isOwn = own != nil && path.hasPrefix("own/")
        let (root, path) = (isOwn ? own! : self.root, isOwn ? String(path.dropFirst(4)) : path)
        guard !path.isEmpty, !path.hasPrefix("/"), !path.split(separator: "/").contains("..") else { return nil }
        // Links are followed before the check, so one that points outside is refused.
        let file = root.appendingPathComponent(path).resolvingSymlinksInPath().standardizedFileURL
        var folder: ObjCBool = false
        guard file.path.hasPrefix(root.path + "/"),
              FileManager.default.fileExists(atPath: file.path, isDirectory: &folder), !folder.boolValue else { return nil }
        return file
    }

    private static let kinds = [
        "html": "text/html; charset=utf-8", "mjs": "text/javascript; charset=utf-8", "js": "text/javascript; charset=utf-8",
        "json": "application/json", "wasm": "application/wasm", "css": "text/css; charset=utf-8",
        "glsl": "text/plain; charset=utf-8", "svg": "image/svg+xml", "woff2": "font/woff2", "glb": "model/gltf-binary",
    ]

    func webView(_ webView: WKWebView, start task: any WKURLSchemeTask) {
        guard let address = task.request.url else { return }
        if let path = path(address), case .made(let piece, let display) = handed[path] {
            let asked = ObjectIdentifier(task)
            making.insert(asked)
            Task {
                let data = await piece.make(display)
                guard making.remove(asked) != nil else { return }
                answer(task, address, data == nil ? 404 : 200, ["Content-Type": piece.type], data ?? Data())
            }
            return
        }
        var status = 404
        var headers: [String: String] = [:]
        var body = Data()
        if let file = resolve(address), let data = path(address) == "built-stored-bytes/data.json" ? MomentTables.bytes(file) : (try? Data(contentsOf: file, options: .mappedIfSafe)) {
            status = 200
            body = data
            let kind = file.pathExtension.lowercased()
            headers["Content-Type"] = Self.kinds[kind]
                ?? UTType(filenameExtension: kind)?.preferredMIMEType ?? "application/octet-stream"
            headers["Accept-Ranges"] = "bytes"
            // Video asks for parts of a file.
            if let range = Self.part(task.request.value(forHTTPHeaderField: "Range"), of: data.count) {
                status = 206
                body = data.subdata(in: range)
                headers["Content-Range"] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(data.count)"
            }
        }
        answer(task, address, status, headers, body)
    }

    private func answer(_ task: any WKURLSchemeTask, _ address: URL, _ status: Int, _ headers: [String: String], _ body: Data) {
        let headers = headers.merging(["Content-Length": "\(body.count)"]) { $1 }
        task.didReceive(HTTPURLResponse(url: address, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        task.didReceive(body)
        task.didFinish()
    }

    /// A file is answered at once. Only what is still being made can be called off.
    func webView(_ webView: WKWebView, stop task: any WKURLSchemeTask) { making.remove(ObjectIdentifier(task)) }

    static func part(_ header: String?, of count: Int) -> Range<Int>? {
        guard let header, header.hasPrefix("bytes="), count > 0 else { return nil }
        let ends = header.dropFirst(6).split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).map { Int($0) }
        guard ends.count == 2 else { return nil }
        switch (ends[0], ends[1]) {
        case let (from?, to?) where from <= to && from < count: return from..<min(to, count - 1) + 1
        case let (from?, nil) where from < count: return from..<count
        case let (nil, last?) where last > 0: return max(0, count - last)..<count
        default: return nil
        }
    }
}

/// The rule that blocks every address that isn't ours, made once.
@MainActor enum OwnOnly {
    private static var made: WKContentRuleList?
    private static var waiting: [(WKContentRuleList?) -> Void] = []

    private static let rules = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^moments://player/"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^blob:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
    """

    static func load(_ done: @escaping (WKContentRuleList?) -> Void) {
        if let made { return done(made) }
        waiting.append(done)
        guard waiting.count == 1 else { return }
        WKContentRuleListStore.default().compileContentRuleList(
            forIdentifier: "moment-stage-own-only", encodedContentRuleList: rules
        ) { list, _ in
            made = list
            let callers = waiting
            waiting = []
            callers.forEach { $0(list) }
        }
    }
}
