// ScreenLookMacChrome/SoundFiles.swift
//
// Finds the sound files for an event and plans, in order, where a sound comes from. Pure: it only looks at folders
// it is given and at the catalog it is given. Nothing here opens a file for playing.

import Foundation

/// Where the places a sound file may live come from, given by the app.
public struct SoundPlaces: Equatable, Sendable {
    /// The person's own folder. `<event>.<ext>` files here are the event's sound unless the rule names a sound.
    public var root: URL
    /// Where imported sound files are copied.
    public var customFolder: URL
    /// The person's own packs: one folder per pack, holding `<event>.<ext>` files.
    public var packsFolder: URL?
    /// Folders the sound list shows, in the order given.
    public var scans: [SoundScan]

    public init(root: URL, customFolder: URL, packsFolder: URL?, scans: [SoundScan]) {
        self.root = root
        self.customFolder = customFolder
        self.packsFolder = packsFolder
        self.scans = scans
    }
}

/// One folder the sound list shows. When `eachSubfolderIsPack` is true, each subfolder is a pack.
public struct SoundScan: Equatable, Sendable {
    public var folder: URL
    public var sourceId: String
    public var description: String
    public var eachSubfolderIsPack: Bool

    public init(folder: URL, sourceId: String, description: String, eachSubfolderIsPack: Bool = false) {
        self.folder = folder
        self.sourceId = sourceId
        self.description = description
        self.eachSubfolderIsPack = eachSubfolderIsPack
    }
}

/// Where a planned sound comes from. The player tries the steps in order and plays the first that loads.
public enum SoundPlanStep: Equatable, Sendable {
    /// True for a step that is a file the person or the rule names (not a made-up or preset sound).
    public var isFile: Bool {
        switch self {
        case .explicitFile, .eventFile, .packFile, .fallbackFile: return true
        case .preset, .madeUp: return false
        }
    }

    /// A file named by the rule (uri or path). Used even if it is missing, so the player can report it.
    case explicitFile(URL)
    /// A file named `<event>.<ext>` in the person's own folder.
    case eventFile(URL)
    /// A file named `<event>.<ext>` in the pack folder.
    case packFile(URL)
    /// The pack's fallback file (named in settings) in the active pack, or in the default pack.
    case fallbackFile(URL, pack: String)
    /// A chime preset by its uri, in the set the app plays.
    case preset(String)
    /// Made-up notes for the event (or the set's default preset when the event has none).
    case madeUp(event: String)
}

public enum SoundFiles {
    /// The file stems an event may use, in the order they are looked for: `chat.message`, `chat_message`, `chat-message`.
    public static func candidateStems(for event: String) -> [String] {
        var stems = [event, event.replacingOccurrences(of: ".", with: "_"), event.replacingOccurrences(of: ".", with: "-")]
        if event.contains("_") {
            stems.append(event.replacingOccurrences(of: "_", with: "."))
            stems.append(event.replacingOccurrences(of: "_", with: "-"))
        }
        var unique: [String] = []
        for stem in stems where !unique.contains(stem) {
            unique.append(stem)
        }
        return unique
    }

    /// The first existing `<stem>.<ext>` in `folder`. Stems are tried first, then the file kinds in catalog order.
    public static func find(stems: [String], in folder: URL, kinds: [String]) -> URL? {
        let fm = FileManager.default
        for stem in stems {
            for kind in kinds {
                let candidate = folder.appendingPathComponent("\(stem).\(kind)")
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// The audio files directly in `folder`, by name, skipping hidden files and anything that is not a regular file.
    public static func audioFiles(in folder: URL, kinds: [String]) -> [URL] {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: folder,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { url in
                guard kinds.contains(url.pathExtension.lowercased()) else { return false }
                return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
            }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }

    /// The steps for one event, in the order a sound is looked for. `presetURI` is the set's preset the rule names, if any.
    public static func plan(
        eventId: String,
        uri: String,
        presetURI: String?,
        pack: String,
        defaultPack: String,
        places: SoundPlaces,
        sharedPackRoots: [URL],
        fallbackFileName: String,
        kinds: [String]
    ) -> [SoundPlanStep] {
        var steps: [SoundPlanStep] = []
        let fm = FileManager.default
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)

        if let presetURI {
            steps.append(.preset(presetURI))
        } else if !trimmed.isEmpty, !isSpecialURI(trimmed) {
            if let url = explicitFileURL(for: trimmed, sharedPackRoots: sharedPackRoots, places: places, fm: fm) {
                steps.append(.explicitFile(url))
            }
        }

        if let drop = find(stems: candidateStems(for: eventId), in: places.root, kinds: kinds) {
            steps.append(.eventFile(drop))
        }

        var packFolders = sharedPackRoots.map { $0.appendingPathComponent(pack, isDirectory: true) }
        if let packsFolder = places.packsFolder {
            packFolders.append(packsFolder.appendingPathComponent(pack, isDirectory: true))
        }
        if let packFile = packFolders.lazy.compactMap({ find(stems: candidateStems(for: eventId), in: $0, kinds: kinds) }).first {
            steps.append(.packFile(packFile))
        }

        if !fallbackFileName.isEmpty {
            var fallbackFolders: [(pack: String, folder: URL)] = packFolders.map { (pack: pack, folder: $0) }
            if let root = sharedPackRoots.first {
                fallbackFolders.append((defaultPack, root.appendingPathComponent(defaultPack, isDirectory: true)))
            }
            for entry in fallbackFolders {
                if let fallback = find(stems: [fallbackFileName], in: entry.folder, kinds: kinds) {
                    steps.append(.fallbackFile(fallback, pack: entry.pack))
                    break
                }
            }
        }

        steps.append(.madeUp(event: eventId))
        return steps
    }

    /// A uri that is not a file: a preset, silence or speech.
    static func isSpecialURI(_ uri: String) -> Bool {
        let lower = uri.lowercased()
        return lower == "silent" || lower == "tts:say" || lower.hasPrefix("chime:")
    }

    /// The file a rule's uri names: `pack:<pack>/<file>` is looked for in the shared packs, then the person's packs,
    /// then the person's folder; a path, `file://` or `~/` path is used as it is.
    static func explicitFileURL(for uri: String, sharedPackRoots: [URL], places: SoundPlaces, fm: FileManager) -> URL? {
        if uri.hasPrefix("pack:") {
            let rel = String(uri.dropFirst("pack:".count))
            let parts = rel.split(separator: "/", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let packId = parts[0]
            let filename = parts[1]
            var candidates = sharedPackRoots.map { $0.appendingPathComponent(packId, isDirectory: true).appendingPathComponent(filename) }
            if let packsFolder = places.packsFolder {
                candidates.append(packsFolder.appendingPathComponent(packId, isDirectory: true).appendingPathComponent(filename))
            }
            candidates.append(places.root.appendingPathComponent(filename))
            if let found = candidates.first(where: { fm.fileExists(atPath: $0.path) }) {
                return found
            }
            return sharedPackRoots.first.map { $0.appendingPathComponent(packId, isDirectory: true).appendingPathComponent(filename) }
        }
        if uri.hasPrefix("file://") {
            if let url = URL(string: uri), url.isFileURL {
                return url
            }
            return URL(fileURLWithPath: String(uri.dropFirst("file://".count)))
        }
        if uri.hasPrefix("/") {
            return URL(fileURLWithPath: uri)
        }
        if uri.hasPrefix("~/") {
            return URL(fileURLWithPath: NSString(string: uri).expandingTildeInPath)
        }
        return nil
    }
}
