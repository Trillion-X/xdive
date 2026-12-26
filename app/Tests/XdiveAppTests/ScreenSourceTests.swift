import Foundation
import Testing
import TrillionScreens
@testable import XdiveApp
import XdiveClient

/// The list promises something about the code, so these tests read the code.
@Suite struct ScreenSourceTests {
    private typealias Site = (address: String, file: String, range: NSRange)

    /// Draw a screen with sample data for a picture, and never for a person.
    private static let pictureTools: Set = ["Shots.swift", "FirstMinuteSample.swift", "TourSample.swift"]
    /// The row names the button or the view, and the opener is given this instead.
    private static let drawnBy = ["screen:xdive/filter-popover": "kindFilterRow", "screen:xdive/floating-command-panel": "commandView"]

    @MainActor @Test func theCodeOpensEveryAddressAndNoOther() throws {
        let sources = try Self.sources()
        let opened = Set(try Self.sites(in: sources).map(\.address))
        let known = Set(ScreenOpener.xdiveAddresses)
        #expect(known.subtracting(opened).sorted() == [], "nothing opens these")
        #expect(opened.subtracting(known).sorted() == [], "these are opened but are not in xdiveAddresses")
        // Also where an address is only passed on, as in the list of windows.
        for (file, text) in sources {
            for address in try Self.matches(#""(screen:[^"\\]+)""#, in: text).map({ text.substring(with: $0.range(at: 1)) }) {
                #expect(known.contains(address), "\(file) names \(address)")
            }
        }
    }

    @MainActor @Test func eachAddressOpensTheScreenItsRowNamesAndNothingElseDrawsThatScreen() throws {
        let list = try ScreenList.load(from: ScreenListTests.listFile)
        let sources = try Self.sources()
        let sites = try Self.sites(in: sources)
        let parts = try Self.parts()
        var symbols: [String: String] = [:]
        var home: [String: String] = [:]
        for row in list.screens {
            if case .finished(let file, let symbol) = row.madeFrom {
                symbols[row.address] = symbol
                home[symbol] = (file as NSString).lastPathComponent
            }
        }
        for site in sites {
            let text = try #require(sources[site.file])
            let names = [Self.drawnBy[site.address] ?? symbols[site.address]].compactMap { $0 } + (parts[site.address] ?? [])
            let drawn = text.substring(with: site.range)
            #expect(try names.contains { try !Self.matches(#"\b\#($0)\b"#, in: drawn as NSString).isEmpty },
                    "\(site.file):\(Self.line(of: site.range.location, in: text)) opens \(site.address) with something else: \(drawn.prefix(80))")
        }

        // The popover and Settings are drawn in several windows, so this looks at the screens inside them.
        let windows = Set(AppWindows.frames.keys).union(Self.drawnBy.keys).union(["screen:xdive/menu-bar-popover"])
        let inside = symbols.filter { ScreenOpener.xdiveAddresses.contains($0.key) && !windows.contains($0.key) }
        let addresses = Dictionary(uniqueKeysWithValues: inside.map { ($0.value, $0.key) })
        let uses = #"(?<![\w."])(?<!func )(?<!var )(?<!struct )(\#(addresses.keys.sorted().joined(separator: "|")))(?=\(|[ \t]*$)"#
        for (file, text) in sources where !Self.pictureTools.contains(file) {
            for use in try Self.matches(uses, in: text) {
                let symbol = text.substring(with: use.range)
                let address = try #require(addresses[symbol])
                // A property or function such as `now` is a common word anywhere else.
                if symbol.first?.isLowercase == true, home[symbol] != file { continue }
                if sites.contains(where: { $0.file == file && $0.address == address && NSLocationInRange(use.range.location, $0.range) }) { continue }
                // A part of the screen may hold it, as the view that a panel measures.
                let holder = try Self.matches(#"struct (\w+)"#, in: text.substring(to: use.range.location) as NSString).last
                if let holder, parts[address]?.contains(text.substring(with: holder.range(at: 1))) == true { continue }
                Issue.record("\(file):\(Self.line(of: use.range.location, in: text)) draws \(symbol) without opening \(address)")
            }
        }
    }

    /// A screen added without a row fails here, with the check's own file and line.
    @Test func everyScreenInTheSourceIsInTheList() throws {
        let root = ScreenListTests.listFile.deletingLastPathComponent()
        let script = root.appendingPathComponent("tools/screen-list-check/screens/do-work/check-screen-list.mjs")
        let check = Process()
        let output = Pipe()
        check.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        check.arguments = ["node", script.path, root.path]
        check.standardOutput = output
        check.standardError = output
        try check.run()
        var said = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        check.waitUntilExit()
        // env exits 127 when it finds no such program.
        if check.terminationStatus == 127 { said = "The screen list check needs Node.js, and no `node` is on PATH." }
        #expect(check.terminationStatus == 0, "\(said)")
    }

    /// Every file of the app and its client, without comment lines. The file that holds the addresses is left out.
    private static func sources() throws -> [String: NSString] {
        let root = ScreenListTests.listFile.deletingLastPathComponent().appendingPathComponent("app/Sources")
        var sources: [String: NSString] = [:]
        for folder in ["XdiveApp", "XdiveClient", "xdive-client"] {
            let files = try #require(FileManager.default.enumerator(at: root.appendingPathComponent(folder), includingPropertiesForKeys: nil))
            for case let file as URL in files where file.pathExtension == "swift" && file.lastPathComponent != "XdiveScreens.swift" {
                let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
                let code = lines.map { $0.trimmingCharacters(in: .whitespaces).hasPrefix("//") ? "" : $0 }
                sources[folder == "XdiveApp" ? file.lastPathComponent : "\(folder)/\(file.lastPathComponent)"] = code.joined(separator: "\n") as NSString
            }
        }
        #expect(sources.count > 80)
        return sources
    }

    /// Each place that gives a screen to the opener, with the code it gives. A bare name stands for its `let`.
    private static func sites(in sources: [String: NSString]) throws -> [Site] {
        var sites: [Site] = []
        for (file, text) in sources {
            for call in try matches(#"(?:ScreenOpener\.open|AppWindows\.host|\.finished)\("(screen:[^"\\]+)"\)\s*\{"#, in: text) {
                var end = NSMaxRange(call.range), depth = 1
                while depth > 0, end < text.length {
                    switch text.character(at: end) {
                    case 0x7B: depth += 1
                    case 0x7D: depth -= 1
                    default: break
                    }
                    end += 1
                }
                var start = NSMaxRange(call.range)
                let given = text.substring(with: NSRange(start..<end - 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if given.range(of: #"^\w+$"#, options: .regularExpression) != nil {
                    let named = text.range(of: "let \(given) = ", options: .backwards, range: NSRange(0..<start))
                    if named.location != NSNotFound { start = named.location }
                }
                sites.append((text.substring(with: call.range(at: 1)), file, NSRange(start..<end)))
            }
        }
        #expect(sites.count >= ScreenOpener.xdiveAddresses.count)
        return sites
    }

    private static func parts() throws -> [String: [String]] {
        let list = try JSONSerialization.jsonObject(with: Data(contentsOf: ScreenListTests.listFile)) as? [String: Any]
        let parts = try #require(list?["parts"] as? [[String: String]])
        return Dictionary(grouping: parts) { $0["part_of"] ?? "" }.mapValues { $0.compactMap { $0["symbol"] } }
    }

    private static func matches(_ pattern: String, in text: NSString) throws -> [NSTextCheckingResult] {
        try NSRegularExpression(pattern: pattern, options: .anchorsMatchLines)
            .matches(in: text as String, range: NSRange(location: 0, length: text.length))
    }

    private static func line(of location: Int, in text: NSString) -> Int {
        text.substring(to: location).components(separatedBy: "\n").count
    }
}
