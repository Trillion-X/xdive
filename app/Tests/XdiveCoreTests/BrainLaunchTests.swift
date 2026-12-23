import Foundation
import Testing
@testable import XdiveCore

@Suite struct BrainLaunchTests {
    static let fake = "sk-or-v1-" + String(repeating: "x", count: 16)  // synthetic, built at runtime
    @Test func providerSpecUsesModelOrDefault() {
        #expect(BrainLaunch.spec(provider: "OpenRouter", model: "google/gemini-3.1-flash-lite") == "openrouter:google/gemini-3.1-flash-lite")
        #expect(BrainLaunch.spec(provider: "Anthropic", model: "  ") == "anthropic:claude-haiku-5-5")
        #expect(BrainLaunch.spec(provider: "Local", model: "llava") == "ollama:llava")
        #expect(BrainLaunch.spec(provider: "Demo", model: "") == "fake:demo")
        #expect(BrainLaunch.spec(provider: "openai", model: "gpt-6-luna") == "openai:gpt-6-luna")
        #expect(BrainLaunch.keyAccounts == ["OPENROUTER_API_KEY", "OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY",
                                            "DEEPSEEK_API_KEY"])
        #expect(BrainLaunch.spec(provider: "DeepSeek", model: "") == "deepseek:deepseek-flash")
        #expect(BrainLaunch.provider(named: "Demo").keyAccount == nil)
    }

    @Test func brainGetsTheSelectedProvidersKeyNotEveryKey() {
        #expect(BrainLaunch.brainKeyAccounts(provider: "OpenRouter", liveProvider: "gemini-live:gemini-4-live")
            == ["OPENROUTER_API_KEY", "GEMINI_API_KEY", "OPENAI_API_KEY"])
        #expect(BrainLaunch.brainKeyAccounts(provider: "Anthropic", liveProvider: "openai-realtime:gpt-realtime")
            == ["ANTHROPIC_API_KEY", "OPENAI_API_KEY"])
        #expect(BrainLaunch.brainKeyAccounts(provider: "Demo", liveProvider: "gemini-live:x") == ["GEMINI_API_KEY", "OPENAI_API_KEY"])
        #expect(!BrainLaunch.brainKeyAccounts(provider: "OpenAI", liveProvider: "openai:x").contains("OPENROUTER_API_KEY"))
    }

    @Test func childEnvironmentCarriesKeychainKeysAndStripsInheritedOnes() {
        // public #1220 (with #1250): only keys saved in the app reach its brain.
        let base = ["PATH": "/usr/bin", "OPENAI_API_KEY": "inherited", "openai_api_key": "lower",
                    "ANTHROPIC_API_KEY": "inherited-a", "TYPESAFE_API_KEY": "inherited-t",
                    "FREEFALL_DEXTER_KEY": "own-server", "FREEFALL_PROVIDER": "ollama:m"]
        let env = BrainLaunch.childEnvironment(base: base,
                                               keys: ["OPENROUTER_API_KEY": Self.fake, "OPENAI_API_KEY": ""])
        #expect(env["OPENROUTER_API_KEY"] == Self.fake)  // saved in the Keychain: still reaches the brain
        #expect(env["OPENAI_API_KEY"] == nil)  // inherited, and an empty Keychain value adds nothing
        #expect(env["openai_api_key"] == nil && env["ANTHROPIC_API_KEY"] == nil && env["TYPESAFE_API_KEY"] == nil)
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
        let n = BrainLaunch.externalBrainNote(brainURL: "ws://127.0.0.1:8765/v1/session", provider: "OpenRouter", keySaved: true)
        #expect(n.contains("already running") && n.contains("started outside the app") && n.contains("OPENROUTER_API_KEY"))
        #expect(!BrainLaunch.externalBrainNote(brainURL: "u", provider: "OpenRouter", keySaved: false).contains("outside the app"))
        #expect(!BrainLaunch.externalBrainNote(brainURL: "u", provider: "Demo", keySaved: true).contains("key"))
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

    @Test func demoModelAlwaysGetsADryRun() {
        // Demo picked with Drive allowed: the scripted click and typing must stay a dry run
        // (or Guide, which never acts and refuses those lines in the executor).
        for requested in InputMode.allCases {
            for consent in [false, true] {
                #expect(BrainLaunch.effectiveMode(requested: requested, provider: "Demo", driveConsent: consent)
                        == (requested == .guide ? .guide : .dryRun))
            }
        }
        #expect(BrainLaunch.provider(named: "Demo").scripted)
        #expect(BrainLaunch.providers.filter(\.scripted).map(\.name) == ["Demo"])
        // Real models keep the requested mode; Drive still needs consent.
        #expect(BrainLaunch.effectiveMode(requested: .drive, provider: "OpenAI", driveConsent: true) == .drive)
        #expect(BrainLaunch.effectiveMode(requested: .drive, provider: "OpenAI", driveConsent: false) == .background)
        #expect(BrainLaunch.effectiveMode(requested: .background, provider: "Local", driveConsent: false) == .background)
        #expect(BrainLaunch.effectiveMode(requested: .dryRun, provider: "Gemini", driveConsent: true) == .dryRun)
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
                                host: "127.0.0.1", port: 8765, providerSpec: "fake:demo",
                                environment: environment, exists: { files.contains($0) })
    }

    @Test func prefersBundledRustDaemonThenRepoThenRecordedRoot() throws {
        #expect(BrainLaunch.rootNextTo(bundlePath: app) == "/src/freefall")
        let bundled = BrainLaunch.bundledRustDaemon(bundlePath: app)
        let resDaemon = app + "/" + BrainLaunch.bundledBrainDir + "/xdive-daemon"
        let nearDaemon = "/src/freefall/crates/xdive-daemon/target/release/xdive-daemon"
        let recordedDaemon = "/x/crates/xdive-daemon/target/release/xdive-daemon"

        let cmd = try command(.init(python: "/x/.venv/bin/python", root: "/x"),
                              files: [bundled, resDaemon, nearDaemon, recordedDaemon, "/x/.venv/bin/python", "/x/pyproject.toml"])
        #expect(cmd.executable == bundled && cmd.bundled && cmd.isRustDaemon)
        #expect(cmd.arguments == ["serve", "--host", "127.0.0.1", "--port", "8765", "--app-provider", "fake:demo"])

        let res = try command(.init(root: "/x"), files: [resDaemon, nearDaemon, recordedDaemon])
        #expect(res.executable == resDaemon && res.bundled && res.isRustDaemon)

        let near = try command(.init(root: "/x"), files: [nearDaemon, recordedDaemon])
        #expect(near.executable == nearDaemon && !near.bundled && near.isRustDaemon)

        let recorded = try command(.init(root: "/x"), files: [recordedDaemon])
        #expect(recorded.executable == recordedDaemon && !recorded.bundled && recorded.isRustDaemon)
    }

    @Test func ignoresPythonEngineOverrideAndNeverFallsBackToPythonOrUv() throws {
        let bundled = BrainLaunch.bundledRustDaemon(bundlePath: app)
        let cmd = try command(nil, files: [bundled], environment: ["XDIVE_ENGINE": "python"])
        #expect(cmd.executable == bundled && cmd.isRustDaemon)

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
        #expect(BrainLaunch.explain(logTail: "error: port 8765 is already in use.", port: 8765, bundled: true).hasPrefix("Port 8765"))
    }

    @Test func theBundledBrainGetsTheVoiceArgumentsToo() throws {
        let bundled = BrainLaunch.bundledRustDaemon(bundlePath: app)
        let cmd = try BrainLaunch.command(
            install: nil, bundlePath: app, uvCandidates: [], host: "127.0.0.1", port: 8765, providerSpec: "fake:demo",
            extraArguments: BrainLaunch.Voice(local: true, language: "es").serveArguments, exists: { $0 == bundled })
        #expect(cmd.bundled && cmd.isRustDaemon && cmd.arguments.first == "serve")
        #expect(Array(cmd.arguments.suffix(4)) == ["--stt", "whisper-local", "--stt-language", "es"])
    }

    @Test func voiceSettingsBecomeServeArguments() throws {
        #expect(BrainLaunch.Voice().serveArguments == [])
        #expect(BrainLaunch.Voice(local: true).serveArguments == ["--stt", "whisper-local"])
        #expect(BrainLaunch.Voice(local: true, language: "es").serveArguments
            == ["--stt", "whisper-local", "--stt-language", "es"])
        #expect(BrainLaunch.Voice(language: "ja").serveArguments == ["--stt-language", "ja"])
        // A stored value that is not a known code never reaches the command line.
        #expect(BrainLaunch.Voice(language: "--provider").serveArguments == [])
        #expect(BrainLaunch.Voice(language: "xx").serveArguments == [])
        #expect(BrainLaunch.Voice.localURL.hasPrefix("http://127.0.0.1:"))
        // With the answer routes file found, `local` hears with the row's model in the brain; none found, the Whisper server.
        #expect(BrainLaunch.Voice(local: true, answerRoutes: "/p/tools/route-model-calls/src/model-routes.json").serveArguments
            == ["--stt", "local", "--answer-routes", "/p/tools/route-model-calls/src/model-routes.json"])
        #expect(BrainLaunch.Voice(local: true, language: "es", answerRoutes: "/p/r.json").serveArguments
            == ["--stt", "local", "--answer-routes", "/p/r.json", "--stt-language", "es"])
        #expect(BrainLaunch.Voice(local: true, answerRoutes: "--provider").serveArguments == ["--stt", "whisper-local"])
        #expect(BrainLaunch.Voice(answerRoutes: "/p/r.json").serveArguments == [])  // the routes file alone turns nothing on
    }

    @Test func theAnswerRoutesFileIsTheOneStagedInTheBundle() {
        let bundle = "/Applications/xdive.app"
        let routes = bundle + "/Contents/Resources/brain/tools/route-model-calls/src/model-routes.json"
        #expect(BrainLaunch.bundledAnswerRoutesFile(bundlePath: bundle, exists: { $0 == routes }) == routes)
        // No staged row, or a relative bundle path: nil, and the Whisper server stays.
        #expect(BrainLaunch.bundledAnswerRoutesFile(bundlePath: bundle, exists: { _ in false }) == nil)
        #expect(BrainLaunch.bundledAnswerRoutesFile(bundlePath: "relative/xdive.app", exists: { _ in true }) == nil)
    }

    @Test func voiceLanguagesStillReachTheCommand() throws {
        let codes = BrainLaunch.Voice.languages.map(\.code)
        for c in ["es", "fr", "de", "pt", "ar", "hi", "zh", "ja", "ko", "ru"] { #expect(codes.contains(c)) }
        let daemon = "/x/crates/xdive-daemon/target/release/xdive-daemon"
        let cmd = try BrainLaunch.command(
            install: .init(root: "/x"), bundlePath: app, uvCandidates: [],
            host: "127.0.0.1", port: 8765, providerSpec: "fake:demo",
            extraArguments: BrainLaunch.Voice(local: true, language: "fr").serveArguments,
            exists: { $0 == daemon })
        #expect(cmd.isRustDaemon)
        #expect(Array(cmd.arguments.suffix(4)) == ["--stt", "whisper-local", "--stt-language", "fr"])
    }

    @Test func disclosureSaysVoiceStaysLocalOnlyWhenTheBrainReportsIt() throws {
        // Only the connected brain's report counts: not the setting, not our launch flags.
        #expect(BrainLaunch.Voice.staysLocal(brainReported: true))
        #expect(!BrainLaunch.Voice.staysLocal(brainReported: false))
        #expect(!BrainLaunch.Voice.staysLocal(brainReported: nil))  // not connected yet, or an older brain
        // session.created carries it; older brains leave it out.
        let new = try JSONDecoder().decode(SessionCreated.self, from: Data(#"{"session":"s","brain":"b","voice_local":true}"#.utf8))
        #expect(BrainLaunch.Voice.staysLocal(brainReported: new.voice_local))
        let old = try JSONDecoder().decode(SessionCreated.self, from: Data(#"{"session":"s","brain":"b"}"#.utf8))
        #expect(old.voice_local == nil && !BrainLaunch.Voice.staysLocal(brainReported: old.voice_local))

    }

    @Test func passesTheSpeechToTextChoice() throws {
        let daemon = "/x/crates/xdive-daemon/target/release/xdive-daemon"
        let c = try BrainLaunch.command(install: .init(root: "/x"), bundlePath: app, uvCandidates: [],
                                        host: "127.0.0.1", port: 1, providerSpec: "fake:demo",
                                        extraArguments: BrainLaunch.Voice(local: true, model: LocalSpeechModel.all[0].id).serveArguments,
                                        exists: { $0 == daemon })
        #expect(c.isRustDaemon)
        #expect(Array(c.arguments.suffix(4)) == ["--app-provider", "fake:demo", "--stt", "parakeet:v3"])
    }

    @Test func explainsCommonFailuresInPlainWords() {
        #expect(BrainLaunch.notInstalledMessage.contains("xdive-daemon"))
        #expect(BrainLaunch.explain(logTail: "error: port 8765 is already in use.", port: 8765).hasPrefix("Port 8765 is taken"))
        #expect(BrainLaunch.explain(logTail: "PermissionError: ~/.xdive must be private (0700)", port: 1).contains("chmod 700"))
        #expect(BrainLaunch.explain(logTail: "boom\nValueError: bad provider\n\n", port: 1) == "The brain stopped: ValueError: bad provider")
        #expect(BrainLaunch.explain(logTail: "", port: 1).contains("brain.log"))
    }
}

/// Downloading a speech model was dead in every release without Python: the app must run its own service for it.
@Test func aServiceToolRunsTheProgramInsideTheApp() throws {
    let daemon = "/Applications/xdive.app/Contents/MacOS/xdive-daemon"
    let c = try BrainLaunch.tool(install: nil, bundlePath: "/Applications/xdive.app", uvCandidates: [],
                                 arguments: ["speech-model", "status"], exists: { $0 == daemon })
    #expect(c.executable == daemon && c.arguments == ["speech-model", "status"])
}
