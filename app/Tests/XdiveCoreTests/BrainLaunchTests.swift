import Foundation
import Testing
@testable import XdiveCore

@Suite struct BrainLaunchTests {
    static let fake = "sk-or-v1-" + String(repeating: "x", count: 16)  // synthetic, built at runtime
    /// Everybody whose models can be picked and who needs a key, from the rows that the service reads too.
    @Test func everyCompanyWithModelsHasAPlaceForItsKey() {
        #expect(BrainLaunch.makers.prefix(5).map(\.name) == ["OpenRouter", "OpenAI", "Anthropic", "Gemini", "DeepSeek"])
        #expect(BrainLaunch.makers.contains(BrainLaunch.Maker(name: "Mistral", account: "MISTRAL_API_KEY")))
        #expect(BrainLaunch.keyAccounts.count >= 11 && Set(BrainLaunch.keyAccounts).count == BrainLaunch.keyAccounts.count)
        #expect(!BrainLaunch.makers.contains { ["Ollama", "LM Studio", "vLLM"].contains($0.name) })  // they run here, without a key
    }

    @Test func childEnvironmentCarriesKeychainKeysAndStripsInheritedOnes() {
        // public #1220 (with #1250): only keys saved in the app reach its brain.
        let base = ["PATH": "/usr/bin", "OPENAI_API_KEY": "inherited", "openai_api_key": "lower",
                    "ANTHROPIC_API_KEY": "inherited-a", "TYPESAFE_API_KEY": "inherited-t", "BYO_API_KEY_STUDIO_MAC": "inherited-s",
                    "FREEFALL_DEXTER_KEY": "own-server", "FREEFALL_PROVIDER": "ollama:m"]
        let env = BrainLaunch.childEnvironment(base: base,
                                               keys: ["OPENROUTER_API_KEY": Self.fake, "OPENAI_API_KEY": ""])
        #expect(env["OPENROUTER_API_KEY"] == Self.fake)  // saved in the Keychain: still reaches the brain
        #expect(env["OPENAI_API_KEY"] == nil)  // inherited, and an empty Keychain value adds nothing
        #expect(env["openai_api_key"] == nil && env["ANTHROPIC_API_KEY"] == nil && env["TYPESAFE_API_KEY"] == nil && env["BYO_API_KEY_STUDIO_MAC"] == nil)
        // Not a model key: the user's own pointer server and other settings stay.
        #expect(env["FREEFALL_DEXTER_KEY"] == "own-server" && env["FREEFALL_PROVIDER"] == "ollama:m")
        #expect(env["FREEFALL_APP_KEYS"] == "OPENROUTER_API_KEY")
        #expect(env["FREEFALL_EXIT_WITH_APP"] == "1" && env["PYTHONUNBUFFERED"] == "1" && env["PATH"] == "/usr/bin")
        #expect(BrainLaunch.childEnvironment(base: [:], keys: [:])["FREEFALL_APP_KEYS"] == "")
        // Every Keychain account is a key name that is stripped when inherited.
        #expect(BrainLaunch.keyAccounts.allSatisfy { BrainLaunch.isInheritedAPIKeyEnv($0) })
    }

    @Test func ownerTokenIsFreshAndOnlyInTheChildEnvironment() {
        let a = BrainLaunch.newOwnerToken(), b = BrainLaunch.newOwnerToken()
        #expect(a.count == 64 && b.count == 64 && a != b)
        #expect(a.allSatisfy { $0.isHexDigit })
        let env = BrainLaunch.childEnvironment(base: ["PATH": "/usr/bin"], keys: [:], ownerToken: a)
        #expect(env[BrainLaunch.ownerTokenEnv] == a)
        // A token inherited from the app's own environment never reaches a brain.
        let stale = BrainLaunch.childEnvironment(base: [BrainLaunch.ownerTokenEnv: b], keys: [:])
        #expect(stale[BrainLaunch.ownerTokenEnv] == nil)
        #expect(BrainLaunch.childEnvironment(base: [BrainLaunch.ownerTokenEnv: b], keys: [:], ownerToken: a)[BrainLaunch.ownerTokenEnv] == a)
    }

    @Test func keyFingerprintChangesWithTheKey() {
        let a = BrainLaunch.fingerprint(["OPENROUTER_API_KEY": "one"])
        #expect(a == BrainLaunch.fingerprint(["OPENROUTER_API_KEY": "one", "OPENAI_API_KEY": ""]))
        #expect(a != BrainLaunch.fingerprint(["OPENROUTER_API_KEY": "two"]))
        #expect(a != BrainLaunch.fingerprint([:]))
    }

    @Test func externalBrainNoteSaysKeysStayInTheApp() {
        let note = BrainLaunch.externalBrainNote(brainURL: "ws://127.0.0.1:8765/v1/session", hasKeys: true)
        #expect(note.contains("already running at ws://127.0.0.1:8765/v1/session") && note.contains("doesn't get the keys"))
        #expect(!BrainLaunch.externalBrainNote(brainURL: "u", hasKeys: false).contains("keys"))
    }

    @Test func redactScrubsKeysAndTokenShapes() {
        let key = "plain-synthetic-value-42"
        let t = BrainLaunch.redact("bad \(key) Bearer abcdef123456 sk-or-v1-abcdef123 ?key=AIzaXYZ&alt=sse", secrets: [key, "short"])
        #expect(!t.contains(key) && !t.contains("abcdef123456") && !t.contains("sk-or") && !t.contains("AIzaXYZ"))
        #expect(t.contains("Bearer [redacted]") && t.contains("alt=sse") && t.hasPrefix("bad "))
    }

    @Test func aLongerSecretIsReplacedBeforeAShorterOneItStartsWith() {
        let short = "prefix-value-1234", long = "prefix-value-1234-and-more-5678"
        #expect(BrainLaunch.redact("a \(long) b", secrets: [short, long]) == "a [redacted] b")
    }

    @Test func urlCredentialsAreScrubbedAndTheHostStays() {
        let proxy = "socks5://" + "bob" + ":" + "p@ss/w0rd" + "@10.0.0.2:1080"  // built at run time for scanners
        #expect(BrainLaunch.redact("via \(proxy) down", secrets: [])
            == "via socks5://[redacted]@10.0.0.2:1080 down")
        #expect(BrainLaunch.redact("see https://example.com/path@v2 ok", secrets: [])
            == "see https://[redacted]@v2 ok", "the last @ of the token: the same rule as the brain")
        #expect(BrainLaunch.redact("plain https://example.com/a", secrets: []) == "plain https://example.com/a")
    }

    @Test func driveNeedsConsent() {
        for requested in InputMode.allCases {
            #expect(BrainLaunch.effectiveMode(requested: requested, driveConsent: true) == requested)
            #expect(BrainLaunch.effectiveMode(requested: requested, driveConsent: false) == (requested == .drive ? .background : requested))
        }
    }

    @Test func onlyLocalURLsAreStarted() {
        let a = BrainLaunch.localEndpoint("ws://127.0.0.1:8765/v1/session")
        #expect(a?.host == "127.0.0.1" && a?.port == 8765)
        let b = BrainLaunch.localEndpoint("ws://localhost:9000/v1/session")
        #expect(b?.host == "127.0.0.1" && b?.port == 9000)
        #expect(BrainLaunch.localEndpoint("ws://localhost/v1/session")!.port == 8765)
        #expect(BrainLaunch.localEndpoint("wss://brain.example.com/v1/session") == nil)
        #expect(BrainLaunch.localEndpoint("not a url") == nil)
    }

    let app = "/src/freefall/app/build/xdive.app"

    func command(_ install: BrainLaunch.Install?, files: Set<String>,
                 environment: [String: String] = [:]) throws -> BrainLaunch.Command {
        try BrainLaunch.command(install: install, bundlePath: app, uvCandidates: ["/u/.local/bin/uv", "/opt/homebrew/bin/uv"],
                                host: "127.0.0.1", port: 8765,
                                environment: environment, exists: { files.contains($0) })
    }

    @Test func prefersBundledRustServiceThenRepoThenRecordedRoot() throws {
        #expect(BrainLaunch.rootNextTo(bundlePath: app) == "/src/freefall")
        let bundled = BrainLaunch.bundledRustService(bundlePath: app)
        let resService = app + "/" + BrainLaunch.bundledBrainDir + "/xdive-service"
        let nearService = "/src/freefall/crates/xdive-service/target/release/xdive-service"
        let recordedService = "/x/crates/xdive-service/target/release/xdive-service"

        let cmd = try command(.init(python: "/x/.venv/bin/python", root: "/x"),
                              files: [bundled, resService, nearService, recordedService, "/x/.venv/bin/python", "/x/pyproject.toml"])
        #expect(cmd.executable == bundled && cmd.bundled && cmd.isRustService)
        #expect(cmd.arguments == ["serve", "--host", "127.0.0.1", "--port", "8765"])

        let res = try command(.init(root: "/x"), files: [resService, nearService, recordedService])
        #expect(res.executable == resService && res.bundled && res.isRustService)

        let near = try command(.init(root: "/x"), files: [nearService, recordedService])
        #expect(near.executable == nearService && !near.bundled && near.isRustService)

        let recorded = try command(.init(root: "/x"), files: [recordedService])
        #expect(recorded.executable == recordedService && !recorded.bundled && recorded.isRustService)
    }

    @Test func ignoresPythonEngineOverrideAndNeverFallsBackToPythonOrUv() throws {
        let bundled = BrainLaunch.bundledRustService(bundlePath: app)
        let cmd = try command(nil, files: [bundled], environment: ["XDIVE_ENGINE": "python"])
        #expect(cmd.executable == bundled && cmd.isRustService)

        let legacyPy = app + "/Contents/Resources/brain/python/bin/python3"
        #expect(throws: BrainLaunch.LaunchError.notInstalled) {
            try command(.init(python: "/x/.venv/bin/python", root: "/x"),
                        files: [legacyPy, "/x/.venv/bin/python", "/x/pyproject.toml", "/src/freefall/pyproject.toml",
                                "/src/freefall/.venv/bin/python", "/opt/homebrew/bin/uv"])
        }
        #expect(throws: BrainLaunch.LaunchError.notInstalled) {
            try command(nil, files: ["/src/freefall/pyproject.toml", "/opt/homebrew/bin/uv"])
        }
        #expect(throws: BrainLaunch.LaunchError.notInstalled) {
            try command(.init(python: "/gone/python"), files: [])
        }
    }

    @Test func aDamagedBundledBrainAsksForAFreshDownload() {
        #expect(BrainLaunch.explain(logTail: "dyld: Library not loaded: @rpath/libaction_gate.dylib",
                                    port: 8765, bundled: true).contains("Download xdive again"))
        #expect(BrainLaunch.explain(logTail: "code signature invalid",
                                    port: 8765, bundled: true).contains("Download xdive again"))
        #expect(BrainLaunch.explain(logTail: "error: port 8765 is already in use.", port: 8765, bundled: true) == BrainLaunch.foreignListenerNote())
    }

    @Test func theServiceSaysWhetherYourVoiceStays() throws {
        let new = try JSONDecoder().decode(SessionCreated.self, from: Data(#"{"session":"s","brain":"b","voice_local":true}"#.utf8))
        let old = try JSONDecoder().decode(SessionCreated.self, from: Data(#"{"session":"s","brain":"b"}"#.utf8))
        #expect(new.voice_local == true && old.voice_local == nil)
    }

    @Test func explainsCommonFailuresInPlainWords() {
        #expect(BrainLaunch.notInstalledMessage == "A part of xdive is missing. Download xdive again.")
        #expect(BrainLaunch.explain(logTail: "error: port 8765 is already in use.", port: 8765) == BrainLaunch.foreignListenerNote())
        #expect(BrainLaunch.explain(logTail: "PermissionError: ~/.xdive must be private (0700)", port: 1).contains("chmod 700"))
        #expect(BrainLaunch.explain(logTail: "boom\nValueError: bad provider\n\n", port: 1) == "xdive's service stopped: ValueError: bad provider")
        #expect(BrainLaunch.explain(logTail: "", port: 1).contains("brain.log"))
    }
}

/// Downloading a speech model was dead in every release without Python: the app must run its own service for it.
@Test func aServiceToolRunsTheProgramInsideTheApp() throws {
    let service = "/Applications/xdive.app/Contents/MacOS/xdive-service"
    let c = try BrainLaunch.tool(install: nil, bundlePath: "/Applications/xdive.app", uvCandidates: [],
                                 arguments: ["speech-model", "status"], exists: { $0 == service })
    #expect(c.executable == service && c.arguments == ["speech-model", "status"])
}
