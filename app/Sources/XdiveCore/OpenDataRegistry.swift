import Foundation

/// Single canonical Open-DATA JSON loader for `XdiveCore` (and downstream `XdiveClient` / `XdiveApp`).
/// Discovers registries from the packaged app bundle (`Contents/Resources/brain/...`), repo checkout
/// (`tools/...`), or user overlay (`~/.xdive/...`) so zero model/provider/engine lists live in Swift code.
public enum XdiveDataRegistry {
    public static func discoverJSON(relativePath: String) -> Data? {
        find(relativePath).flatMap { try? Data(contentsOf: $0) }
    }

    /// Where a data file is: in the installed app first, then the checkout.
    public static func find(_ relativePath: String, resources: URL? = Bundle.main.resourceURL) -> URL? {
        let fm = FileManager.default
        var roots: [URL] = []
        if let resURL = resources {
            roots.append(resURL.appendingPathComponent("brain"))
            roots.append(resURL)
        }
        #if DEBUG
        roots.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())
        #endif
        roots.append(URL(fileURLWithPath: BrainLaunch.rootNextTo(bundlePath: Bundle.main.bundlePath)))
        roots.append(URL(fileURLWithPath: fm.currentDirectoryPath))
        roots.append(Bundle.main.bundleURL)

        for start in roots {
            var dir = start
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(relativePath)
                if fm.isReadableFile(atPath: candidate.path) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }

    /// The line that calls an AI to this screen, whatever chat it is pasted into.
    public static func callPrompt() -> String? {
        let data = discoverJSON(relativePath: "tools/bootstrap-a-workspace-in-one-step/read-data/bootstrap-manifest.json")
        let rows = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
        let program = HarnessMCPInstaller.defaultMCPCommand()?.command ?? Bundle.main.bundlePath + "/Contents/MacOS/xdive-daemon"
        return (rows?["ai_call_prompt"] as? String)?.replacingOccurrences(of: "{xdive}", with: program.contains(" ") ? "\"\(program)\"" : program)
    }

    /// Loads `tools/route-model-calls/read-data/vendors.json` as a raw JSON dictionary.
    public static func loadVendorsDocument() -> [String: Any] {
        guard let data = discoverJSON(relativePath: "tools/route-model-calls/read-data/vendors.json"),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return obj
    }

    /// The company with models whose key is saved under `account`.
    static func maker(withKey account: String) -> [String: Any]? {
        (loadVendorsDocument()["vendors"] as? [String: [String: Any]])?.values
            .first { $0["chat_path"] != nil && ($0["key_env"] as? [String])?.contains(account) == true }
    }

    /// Returns JSON-declared `suggested_models` for `vendor` from `vendors.json`.
    public static func suggestedModels(forVendor vendor: String) -> [String] {
        let doc = loadVendorsDocument()
        guard let vendors = doc["vendors"] as? [String: [String: Any]],
              let entry = vendors[vendor.lowercased()] ?? vendors[vendor],
              let list = entry["suggested_models"] as? [String] else {
            return []
        }
        return list
    }

    /// Returns JSON-declared `live` vendor IDs and default live spec from `vendors.json`.
    public static func liveProviderDefaults() -> (defaultSpec: String, vendors: Set<String>, keyEnvByVendor: [String: String]) {
        let doc = loadVendorsDocument()
        guard let vendors = doc["vendors"] as? [String: [String: Any]] else {
            return ("gemini-live:gemini-live-1", ["gemini-live", "gemini", "gemini-duplex", "openai-realtime", "realtime", "openai"], [:])
        }
        var allowed: Set<String> = []
        var keyByVendor: [String: String] = [:]
        var defaultSpec: String?
        for (vendorID, row) in vendors {
            guard let liveKind = row["live"] as? String, !liveKind.isEmpty else { continue }
            let low = vendorID.lowercased()
            if liveKind == "fake" || liveKind == "qwen" { continue }
            allowed.insert(low)
            if low == "gemini-live" { allowed.insert("gemini-duplex") }
            if let defModel = row["live_default_model"] as? String, !defModel.isEmpty, defaultSpec == nil {
                defaultSpec = "\(low):\(defModel)"
            }
            if let envs = row["key_env"] as? [String], let first = envs.first {
                keyByVendor[low] = first
            } else if let kv = row["key_vendor"] as? String,
                      let parent = vendors[kv],
                      let envs = parent["key_env"] as? [String],
                      let first = envs.first {
                keyByVendor[low] = first
                if low == "gemini-live" { keyByVendor["gemini-duplex"] = first }
            }
        }
        if allowed.isEmpty {
            allowed = ["gemini-live", "gemini", "gemini-duplex", "openai-realtime", "realtime", "openai"]
        }
        return (defaultSpec ?? "gemini-live:gemini-live-1", allowed, keyByVendor)
    }
}
