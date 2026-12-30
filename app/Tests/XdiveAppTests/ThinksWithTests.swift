import Foundation
import Testing
@testable import XdiveApp
@testable import XdiveCore

/// Settings > "Who answers you, and AI keys": who answers when the person talks to xdive itself.
@MainActor @Suite struct ThinksWithTests {
    static let everybody = """
    {"ok": true, "active": {"pick": "anthropic:claude-haiku-5-5", "name": "Claude Haiku 5.5", "company": "Anthropic"},
     "this_mac": {"name": "Gemma 4 E2B", "missing": null},
     "makers": [
       {"id": "ollama", "name": "Ollama", "company": null, "missing": null, "models": [{"id": "qwen3:8b", "name": "qwen3:8b"}]},
       {"id": "own-studio-mac", "name": "Studio Mac", "company": "your server at 192.168.1.20", "missing": "Can't be reached", "models": []},
       {"id": "anthropic", "name": "Anthropic", "company": "Anthropic", "missing": null, "models": [
         {"id": "claude-opus-5-6", "name": "Claude Opus 5.6"}, {"id": "claude-haiku-5-5", "name": "Claude Haiku 5.5"}]},
       {"id": "openai", "name": "OpenAI", "company": "OpenAI", "missing": "Doesn't accept the key", "models": []}],
     "own": [{"id": "own-studio-mac", "label": "Studio Mac", "base_url": "http://192.168.1.20:8080/v1"}]}
    """
    static func list(picking pick: String? = nil) throws -> ThinksWith {
        var list = try JSONDecoder().decode(ThinksWith.self, from: Data(everybody.utf8))
        if let pick { list.active = .init(pick: pick.isEmpty ? nil : pick, name: "Claude Haiku 3", company: nil) }
        return list
    }

    @Test func everybodyIsThereUnderTheirNameAndWhoCantAnswerSaysWhy() throws {
        let options = try Self.list().options
        #expect(options.map(\.value) == ["", "ollama:qwen3:8b", "own-studio-mac:", "anthropic:claude-opus-5-6", "anthropic:claude-haiku-5-5", "openai:"])
        #expect(options.map(\.label) == ["Gemma 4 E2B", "qwen3:8b", "Can't be reached", "Claude Opus 5.6", "Claude Haiku 5.5", "Doesn't accept the key"])
        #expect(options.map(\.group) == ["On this Mac", "Ollama", "Studio Mac", "Anthropic", "Anthropic", "OpenAI"])
        #expect(options.map(\.isEnabled) == [true, true, false, true, true, false])
    }

    @Test func whenThePickedOneCantAnswerItSaysWhy() throws {
        #expect(try Self.list().trouble == nil)
        #expect(try Self.list(picking: "").trouble == nil)
        #expect(try Self.list(picking: "openai:gpt-6").trouble == "OpenAI doesn't accept the key.")
        #expect(try Self.list(picking: "anthropic:claude-haiku-3").trouble == "Claude Haiku 3 isn't there any more. Pick another one.")
        #expect(try Self.list(picking: "own-gone:a").trouble == "Its server is gone. Pick another one.")
        var nothingHere = try Self.list(picking: "")
        nothingHere.this_mac.missing = "Isn't on this Mac yet"
        #expect(nothingHere.options.first?.isEnabled == false)
        #expect(nothingHere.options.contains { $0.isEnabled && $0.value == "ollama:qwen3:8b" })
        #expect(nothingHere.trouble == "Gemma 4 E2B isn't on this Mac yet.")
    }

    @Test func behindARouterEachCompanyIsAskedForByItsName() throws {
        let router = #"{"active":{},"this_mac":{"name":"Gemma"},"own":[],"makers":[{"id":"openrouter","name":"OpenRouter","company":"OpenRouter and the company it picks","models":[{"id":"google/a","name":"A","company":"OpenRouter and Google"},{"id":"openai/b","name":"B","company":"OpenRouter and OpenAI"}]}]}"#
        let list = try JSONDecoder().decode(ThinksWith.self, from: Data(router.utf8))
        let consent = Disclosure.Consent(accepted: ["OpenRouter and Google"])
        #expect(list.asksFor("openrouter:google/a", consent) == nil)
        #expect(list.asksFor("openrouter:openai/b", consent) == "OpenRouter and OpenAI")
    }

    /// Nothing leaves this Mac before the person has said yes to who gets it. What runs here needs no question.
    @Test func whoeverGetsTheWordsIsAskedForOnce() throws {
        let list = try Self.list()
        var consent = Disclosure.Consent(accepted: [])
        #expect(list.asksFor("anthropic:claude-opus-5-6", consent) == "Anthropic")
        #expect(list.asksFor("own-studio-mac:a", consent) == "your server at 192.168.1.20")
        #expect(list.asksFor("", consent) == nil && list.asksFor("ollama:qwen3:8b", consent) == nil)
        consent.accept(["Anthropic"])
        #expect(list.asksFor("anthropic:claude-haiku-5-5", consent) == nil && list.asksFor("openai:a", consent) == "OpenAI")
        #expect(list.asksFor("anthropic:claude-opus-5-6", Disclosure.Consent()) == "Anthropic")  // before the first yes
    }

    /// The service with `picked` from now on, as it answers every change.
    static func snapshot(_ picked: String, goesTo: String = "{}") -> String {
        #"{"ok": true, "active": {"thinks_with": \#(picked)}, "goes_to": \#(goesTo)}"#
    }

    @Test func aPickGoesToTheServiceAndTheListFollows() async throws {
        let haiku = #"{"pick": "anthropic:claude-haiku-5-5", "name": "Claude Haiku 5.5", "company": "Anthropic"}"#
        let service = try MadeUpService { question in
            switch question.line {
            case "GET /api/voice-stack/thinks-with": (200, Self.everybody)
            case "POST /api/voice-stack" where question.body["thinks_with"] is NSNull: (200, Self.snapshot(#"{"pick": null, "name": "Gemma 4 E2B", "company": null}"#))
            default: (200, Self.snapshot(haiku, goesTo: #"{"words": "Anthropic"}"#))
            }
        }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        store.ownerConnection = { ($0, "made-up-token") }
        await store.refresh()
        #expect(store.snapshot?.active.thinks_with?.name == "Claude Haiku 5.5")  // known before anybody is asked for a list
        await store.refreshThinkers()
        await store.update(["thinks_with": nil])
        #expect(store.thinkers?.active.pick == nil && store.snapshot?.goes_to == [:] && store.errorMessage == nil)
        await store.update(["thinks_with": "anthropic:claude-haiku-5-5"])
        #expect(store.thinkers?.active.pick == "anthropic:claude-haiku-5-5" && store.snapshot?.goes_to == ["words": "Anthropic"])
        #expect(service.questions.map(\.line) == ["GET /api/voice-stack", "GET /api/voice-stack/thinks-with", "POST /api/voice-stack", "POST /api/voice-stack"])
        #expect(service.questions.last?.body["thinks_with"] as? String == "anthropic:claude-haiku-5-5")
        #expect(service.questions.allSatisfy { $0.token == "Bearer made-up-token" })  // so the service knows it's the person
    }

    @Test func whatTheServiceCantDoItSaysInItsOwnWords() async throws {
        let service = try MadeUpService { question in
            question.line.hasPrefix("GET") ? (200, Self.everybody) : (400, #"{"ok": false, "error": "OpenAI has no model called a that can talk."}"#)
        }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        await store.refreshThinkers()
        await store.update(["thinks_with": "openai:a"])
        #expect(store.errorMessage == "OpenAI has no model called a that can talk.")
        #expect(store.thinkers?.active.pick == "anthropic:claude-haiku-5-5", "the picked one stays")
        let nobody = VoiceStackStore(serviceBaseURL: URL(string: "http://127.0.0.1:9"))
        await nobody.refresh()
        #expect(nobody.errorMessage == "xdive isn't answering.")
    }

    @Test func aServerOfOnesOwnComesAndGoes() async throws {
        let service = try MadeUpService { $0.line.hasPrefix("GET") ? (200, Self.everybody) : (200, Self.snapshot("null")) }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        let id = try #require(await store.addServer("maker", name: " Studio Mac ", address: " http://192.168.1.20:8080/v1 ", ["has_key": false]))
        #expect(id.hasPrefix("own-studio-mac-"))
        #expect(store.thinkers?.own.map(\.label) == ["Studio Mac"], "the new list is there")
        #expect(await store.removeServer("maker", "own-studio-mac"))
        let asked = service.questions.filter { $0.line == "POST /api/voice-stack/register" }.map(\.body)
        #expect(NSDictionary(dictionary: asked[0]) == ["kind": "maker", "id": id, "label": "Studio Mac", "base_url": "http://192.168.1.20:8080/v1", "has_key": false])
        #expect(asked[1]["remove"] as? Bool == true && asked[1]["id"] as? String == "own-studio-mac")
        let nobody = VoiceStackStore(serviceBaseURL: URL(string: "http://127.0.0.1:9"))
        #expect(await nobody.removeServer("maker", "own-studio-mac") == false, "so its key stays, too")
    }

    /// A key goes by the id of its server. The next one with the same name would get it.
    @Test func twoServersWithOneNameNeverShareAKey() async throws {
        let service = try MadeUpService { $0.line.hasPrefix("GET") ? (200, Self.everybody) : (200, Self.snapshot("null")) }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        let first = await store.addServer("maker", name: "Studio Mac", address: "https://one.example.com/v1", ["has_key": true])
        let second = await store.addServer("maker", name: "Studio Mac", address: "https://two.example.com/v1", ["has_key": true])
        #expect(try BrainLaunch.keyAccount(ofServer: #require(first)) != BrainLaunch.keyAccount(ofServer: #require(second)))
    }

    @Test func removingAServerOnlyDeletesItsOwnUnsharedKey() throws {
        var server = try #require(try Self.list().own.first)
        #expect(server.keyToDelete(remaining: []) == nil)
        server.has_key = false
        #expect(server.keyToDelete(remaining: []) == nil)
        server.has_key = true
        var other = server
        other.id = "OWN_STUDIO_MAC"
        #expect(server.keyToDelete(remaining: [other]) == nil)
        other.has_key = false
        #expect(server.keyToDelete(remaining: [other]) == nil)
        other.id = "own-other"
        #expect(server.keyToDelete(remaining: [other]) == "BYO_API_KEY_OWN_STUDIO_MAC")
        #expect(server.keyToDelete(remaining: [server, other]) == "BYO_API_KEY_OWN_STUDIO_MAC", "a list from before the removal")
    }

    @Test func addingAnEngineNeverReplacesOneWithASimilarName() async throws {
        let service = try MadeUpService { _ in (200, Self.snapshot("null")) }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        for label in ["Studio Voice", "Studio-Voice", "Studio Voice"] {
            #expect(await store.addServer("tts", name: label, address: "http://127.0.0.1:9/v1", ["model": "a"]) != nil)
        }
        let ids = service.questions.compactMap { $0.body["id"] as? String }
        #expect(Set(ids).count == 3)
        #expect(!ids.contains("own-studio-voice"), "the id of an engine saved before the update")
    }

    /// Without its key it would never answer, and the next try would add it a second time.
    @Test func aServerWhoseKeyCannotBeKeptGoesAgain() async throws {
        let service = try MadeUpService { $0.line.hasPrefix("GET") ? (200, Self.everybody) : (200, Self.snapshot("null")) }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        func add(_ isKept: Bool) async -> String? { await store.addServer(name: "Mine", address: "https://one.example.com/v1", key: "k", keep: { _, _ in isKept }) }
        #expect(await add(false) == "Your Mac didn't save the key. Try again.")
        #expect(await add(true) == nil)
        let asked = service.questions.filter { $0.line == "POST /api/voice-stack/register" }.map(\.body)
        #expect(asked.count == 3 && asked[1]["remove"] as? Bool == true && asked[1]["id"] as? String == asked[0]["id"] as? String)
    }

    @Test func failedRemovalNamesTheServer() async throws {
        let service = try MadeUpService { question in
            if question.line.hasPrefix("GET") { return (200, Self.everybody) }
            return question.body["remove"] as? Bool == true ? (400, #"{"ok": false, "error": "No."}"#) : (200, Self.snapshot("null"))
        }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        let problem = await store.addServer(name: "Studio Mac", address: "https://one.example.com/v1", key: "k", keep: { _, _ in false })
        #expect(problem == "Your Mac didn't save the key of Studio Mac. Remove it below, then add it again.")
    }

    /// One from an earlier version says what keeps xdive from asking it. One that was turned off can be turned on.
    @Test func aServerThatIsNotAskedSaysWhy() async throws {
        let own = #"[{"id": "open", "label": "Open", "base_url": "http://a.example.com/v1", "has_key": true, "why": "A key only goes to an address that starts with https."}, {"id": "off", "label": "Off", "base_url": "https://b.example.com/v1", "has_key": true, "why": null, "is_off": true}]"#
        let list = Self.everybody.replacingOccurrences(of: #"[{"id": "own-studio-mac", "label": "Studio Mac", "base_url": "http://192.168.1.20:8080/v1"}]"#, with: own)
        let service = try MadeUpService { $0.line.hasPrefix("GET") ? (200, list) : (200, Self.snapshot("null")) }
        let store = VoiceStackStore(serviceBaseURL: service.url)
        await store.refreshThinkers()
        let rows = try #require(store.thinkers?.own)
        #expect(rows.map(\.why) == ["A key only goes to an address that starts with https.", nil] && rows.map(\.is_off) == [nil, true])
        #expect(await store.turnOn(rows[1]) == nil)
        let asked = try #require(service.questions.first { $0.line == "POST /api/voice-stack/register" }?.body)
        #expect(NSDictionary(dictionary: asked) == ["kind": "maker", "id": "off", "label": "Off", "base_url": "https://b.example.com/v1", "has_key": true])
    }

    /// The service gets every key at its start, so a server can be picked without another one.
    @Test func theKeyOfAServerOfOnesOwnReachesTheService() throws {
        let state = try OpenedScreensTests().sampleState(in: "ai.xdive.tests.thinks-with")
        let account = BrainLaunch.keyAccount(ofServer: "own-studio-mac")
        #expect(account == "BYO_API_KEY_OWN_STUDIO_MAC")
        state.savedKeyAccounts = { [account, "SOMETHING_ELSE"] }
        #expect(state.keyAccountsForBrain == BrainLaunch.keyAccounts + [account])
    }

    @Test func whatWasPickedOnTheOldPageIsExplainedUntilItsRead() throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.tests.earlier-setup"))
        defer { store.removePersistentDomain(forName: "ai.xdive.tests.earlier-setup") }
        #expect(EarlierSetup.provider(in: store) == nil)
        store.set("ChatGPT plan", forKey: "provider")
        #expect(EarlierSetup.provider(in: store) == "ChatGPT plan")
        store.set("Local", forKey: "provider")
        #expect(EarlierSetup.provider(in: store) == "Ollama", "the list above calls it that")
        var now = try Self.list(picking: "")
        #expect(EarlierSetup.whatBecame(of: "ChatGPT plan", now: now) == "xdive can't use it. Gemma 4 E2B on this Mac answers you. Your saved keys are still here.")
        now.this_mac.missing = "Isn't on this Mac yet"
        #expect(EarlierSetup.whatBecame(of: "Anthropic", now: now) == "Nobody answers you until you pick somebody. To use Anthropic, pick it above. Your saved keys are still here.")
        store.set(true, forKey: "providerPickedForMe")
        #expect(EarlierSetup.provider(in: store) == nil, "xdive had picked that one")
        store.set(false, forKey: "providerPickedForMe")
        store.set("typed by hand", forKey: "model")
        store.set("Anthropic", forKey: "providerBeforeChatGPT")
        store.set("another model", forKey: "modelBeforeChatGPT")
        EarlierSetup.forget(in: store)
        #expect(EarlierSetup.provider(in: store) == nil)
        #expect(store.string(forKey: "provider") == "Local")
        #expect(store.string(forKey: "model") == "typed by hand")
        #expect(store.object(forKey: "providerPickedForMe") as? Bool == false)
        #expect(store.string(forKey: "providerBeforeChatGPT") == "Anthropic")
        #expect(store.string(forKey: "modelBeforeChatGPT") == "another model")
    }

    /// The page goes on saying what was picked before until another pick counts.
    @Test func aPickThatFailsChangesNothing() async throws {
        let store = try #require(UserDefaults(suiteName: "ai.xdive.tests.a-pick-that-fails"))
        defer { store.removePersistentDomain(forName: "ai.xdive.tests.a-pick-that-fails") }
        store.set("Anthropic", forKey: "provider")
        store.set("typed by hand", forKey: "model")
        let refuses = try MadeUpService { _ in (400, #"{"error": "OpenAI didn't accept your key."}"#) }
        #expect(await EarlierSetup.replace(with: "openai:a", in: VoiceStackStore(serviceBaseURL: refuses.url), store) == "OpenAI didn't accept your key.")
        #expect(EarlierSetup.provider(in: store) == "Anthropic")
        let takes = try MadeUpService { _ in (200, Self.snapshot(#"{"pick": "openai:a", "name": "A", "company": "OpenAI"}"#)) }
        #expect(await EarlierSetup.replace(with: "openai:a", in: VoiceStackStore(serviceBaseURL: takes.url), store) == nil)
        #expect(EarlierSetup.provider(in: store) == nil)
        #expect(store.string(forKey: "model") == "typed by hand")
    }
}

/// A service that only one test knows, on a port of its own. It keeps what it was asked.
final class MadeUpService: @unchecked Sendable {
    struct Question {
        var line: String
        var token: String?
        var body: [String: Any]
    }

    let url: URL
    private let door: Int32
    private let lock = NSLock()
    private var heard: [Question] = []
    var questions: [Question] { lock.withLock { heard } }

    init(_ answer: @escaping (Question) -> (Int, String)) throws {
        let door = socket(AF_INET, SOCK_STREAM, 0)
        var here = sockaddr_in(), size = socklen_t(MemoryLayout<sockaddr_in>.size)
        here.sin_family = sa_family_t(AF_INET)
        here.sin_addr.s_addr = inet_addr("127.0.0.1")
        try withUnsafeMutablePointer(to: &here) {
            try $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try #require(bind(door, $0, size) == 0 && listen(door, 8) == 0 && getsockname(door, $0, &size) == 0)
            }
        }
        self.door = door
        url = try #require(URL(string: "http://127.0.0.1:\(UInt16(bigEndian: here.sin_port))"))
        Thread.detachNewThread { [weak self] in
            while case let line = accept(door, nil, nil), line >= 0 {
                defer { close(line) }
                guard let question = Self.read(line) else { continue }
                self?.lock.withLock { self?.heard.append(question) }
                let (status, json) = answer(question)
                let text = "HTTP/1.1 \(status) -\r\nContent-Type: application/json\r\nContent-Length: \(json.utf8.count)\r\nConnection: close\r\n\r\n\(json)"
                _ = text.withCString { write(line, $0, strlen($0)) }
            }
        }
    }

    deinit { close(door) }

    private static func read(_ line: Int32) -> Question? {
        var raw = Data(), buffer = [UInt8](repeating: 0, count: 65_536)
        while case let n = Darwin.read(line, &buffer, buffer.count), n > 0 {
            raw.append(contentsOf: buffer[..<n])
            guard let end = raw.range(of: Data("\r\n\r\n".utf8)) else { continue }
            let head = String(decoding: raw[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            func header(_ name: String) -> String? { head.first { $0.lowercased().hasPrefix(name + ": ") }.map { String($0.dropFirst(name.count + 2)) } }
            let body = raw[end.upperBound...]
            guard body.count >= Int(header("content-length") ?? "0") ?? 0 else { continue }
            let said = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
            return Question(line: head[0].components(separatedBy: " HTTP").first ?? "", token: header("authorization"), body: said)
        }
        return nil
    }
}
