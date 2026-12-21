import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One-time, idempotent migration and read-only fallback helpers for legacy Freefall data/support/log/config folders
/// and environment variables during upgrade to xdive (V58 / Wave C1).
/// This is the ONLY file in `app/Sources/` that references legacy Freefall paths or environment names.
public enum XdiveDataMove {
    @discardableResult
    public static func migrateFolder(from old: URL, to new: URL, fm: FileManager = .default) -> Bool {
        guard !fm.fileExists(atPath: new.path), fm.fileExists(atPath: old.path) else {
            return false
        }
        do {
            try fm.createDirectory(at: new.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.moveItem(at: old, to: new)
            return true
        } catch {
            return false
        }
    }

    /// Rewrites stale local-model `:8182` (Muse Glimmer idle server) references to live Splash `:8181`
    /// (`mlx-community/Qwen4-35B-A3B-4bit`) when migrating `config.toml`.
    public static func rewriteStaleLocalModelConfig(_ raw: String) -> String {
        var out = raw
        out = out.replacingOccurrences(
            of: "http://127.0.0.1:8182/v1",
            with: "http://127.0.0.1:8181/v1"
        )
        out = out.replacingOccurrences(
            of: "http://localhost:8182/v1",
            with: "http://127.0.0.1:8181/v1"
        )
        out = out.replacingOccurrences(
            of: "openai-compatible:muse-glimmer-1.5-30b",
            with: "openai-compatible:mlx-community/Qwen4-35B-A3B-4bit"
        )
        out = out.replacingOccurrences(
            of: "# Local Meta Muse Glimmer 1.5 (30B) on M5 Max (:8182)",
            with: "# Local Splash Qwen4-35B-A3B-4bit on M5 Max (:8181)"
        )
        return out
    }

    /// Idempotently copies legacy `~/.config/freefall/*` files into `~/.config/xdive/` when missing,
    /// preserving all user files (including all seat names in `seat-names.json`, `seats.json`,
    /// `speech-speed.json`, and `config.toml`), updating stale `:8182` config pointers to `:8181`,
    /// and writing a non-destructive `.migrated-to-xdive` receipt in `~/.config/freefall/`.
    @discardableResult
    public static func migrateConfigDir(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                        fm: FileManager = .default) -> Bool {
        let oldDir = home.appendingPathComponent(".config/freefall", isDirectory: true)
        let newDir = home.appendingPathComponent(".config/xdive", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: oldDir.path, isDirectory: &isDir), isDir.boolValue else {
            return false
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: oldDir,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }
        if entries.isEmpty {
            return false
        }
        do {
            try fm.createDirectory(at: newDir, withIntermediateDirectories: true)
        } catch {
            return false
        }

        var migratedAny = false
        for src in entries {
            let name = src.lastPathComponent
            if name.hasPrefix(".") { continue }
            let dst = newDir.appendingPathComponent(name)
            if fm.fileExists(atPath: dst.path) { continue }
            do {
                if name == "config.toml", let raw = try? String(contentsOf: src, encoding: .utf8) {
                    let updated = rewriteStaleLocalModelConfig(raw)
                    try updated.write(to: dst, atomically: true, encoding: .utf8)
                } else {
                    try fm.copyItem(at: src, to: dst)
                }
                migratedAny = true
            } catch {
                // Keep going for remaining config files so one error never drops seat names.
                continue
            }
        }

        let receiptURL = oldDir.appendingPathComponent(".migrated-to-xdive")
        if migratedAny || !fm.fileExists(atPath: receiptURL.path) {
            let stamp = ISO8601DateFormatter().string(from: Date())
            let body = "migrated_to=\(newDir.path)\nmigrated_at=\(stamp)\n"
            try? body.write(to: receiptURL, atomically: true, encoding: .utf8)
        }
        return migratedAny
    }

    /// Removes dead/orphaned `control-*.sock` Unix domain sockets in `~/.xdive/` whose owning daemon
    /// is no longer listening (`ECONNREFUSED`), leaving active listening sockets and all other files untouched.
    @discardableResult
    public static func sweepStaleControlSockets(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                                fm: FileManager = .default) -> Int {
        let xdiveDir = home.appendingPathComponent(".xdive", isDirectory: true)
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: xdiveDir.path, isDirectory: &isDir), isDir.boolValue else {
            return 0
        }
        guard let entries = try? fm.contentsOfDirectory(
            at: xdiveDir,
            includingPropertiesForKeys: nil,
            options: []
        ) else {
            return 0
        }

        var removed = 0
        for url in entries {
            let name = url.lastPathComponent
            guard name.hasPrefix("control-"), name.hasSuffix(".sock") else { continue }
            guard isStaleUnixSocket(path: url.path) else { continue }
            do {
                try fm.removeItem(at: url)
                removed += 1
            } catch {
                continue
            }
        }
        return removed
    }

    /// Returns `true` ONLY when `path` is a Unix domain socket (`S_IFSOCK`) and a non-blocking
    /// `connect()` fails with `ECONNREFUSED` or `ENOENT`. Active sockets and ambiguous errors fail safe (`false`).
    static func isStaleUnixSocket(path: String) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else {
            return false
        }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else {
            return false
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(path.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else {
            return false
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { rawBuf in
            for i in 0..<pathBytes.count {
                rawBuf[i] = UInt8(bitPattern: pathBytes[i])
            }
        }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            return false
        }
        defer { close(fd) }

        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                connect(fd, saPtr, addrLen)
            }
        }
        if res == 0 {
            return false
        }
        let err = errno
        return err == ECONNREFUSED || err == ENOENT
    }

    @discardableResult
    public static func migrateHomeDirs(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                       fm: FileManager = .default) -> [String: Bool] {
        let dataMigrated = migrateFolder(
            from: home.appendingPathComponent(".freefall"),
            to: home.appendingPathComponent(".xdive"),
            fm: fm
        )
        let supportMigrated = migrateFolder(
            from: home.appendingPathComponent("Library/Application Support/Freefall"),
            to: home.appendingPathComponent("Library/Application Support/xdive"),
            fm: fm
        )
        let logsMigrated = migrateFolder(
            from: home.appendingPathComponent("Library/Logs/Freefall"),
            to: home.appendingPathComponent("Library/Logs/xdive"),
            fm: fm
        )
        let configMigrated = migrateConfigDir(home: home, fm: fm)
        let sweptSockets = sweepStaleControlSockets(home: home, fm: fm) > 0
        return [
            "data": dataMigrated,
            "support": supportMigrated,
            "logs": logsMigrated,
            "config": configMigrated,
            "staleSockets": sweptSockets,
        ]
    }

    // MARK: - Read-only legacy upgrade fallbacks

    public static func legacyHistoryURL(appSupport: URL) -> URL {
        appSupport.appendingPathComponent("Freefall/history.json")
    }

    public static func legacyBrainInstallURL(appSupport: URL) -> URL {
        appSupport.appendingPathComponent("Freefall/brain.json")
    }

    public static func legacyConfigURL(home: URL = FileManager.default.homeDirectoryForCurrentUser,
                                       fileName: String) -> URL {
        home.appendingPathComponent(".config/freefall/\(fileName)")
    }

    public static func legacyEnv(_ suffix: String, in env: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        env["FREEFALL_\(suffix)"]
    }

    /// Mirrors xdive child-brain control env vars under legacy names during the transition window
    /// so any running brain binary accepts them seamlessly.
    public static func mirrorLegacyBrainEnv(_ env: inout [String: String], appKeys: String, ownerToken: String?) {
        env.removeValue(forKey: "FREEFALL_OWNER_TOKEN")
        if let ownerToken { env["FREEFALL_OWNER_TOKEN"] = ownerToken }
        env["FREEFALL_APP_KEYS"] = appKeys
        env["FREEFALL_EXIT_WITH_APP"] = "1"
    }
}
