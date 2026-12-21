import Foundation

/// The first-run flow as a pure state machine, so its gates are tested.
///
/// Five steps on screen (Welcome, Agent, Permissions, Voice, Personalize), then an optional
/// practice run. The Agent tab has two pages: pick the agent, then what is
/// sent and to whom, because who receives data depends on the agent.
///
/// Two pages are gates that never let a user send data before consent:
/// - `share`: the disclosure (what is sent, and to whom). Nothing moves past
///   it until the consent covers every company that would receive data.
/// - `permissions`: Accessibility, Screen Recording, Microphone. Continue works
///   without a grant, because macOS cannot be forced and each one can be
///   turned on later. When all three are already allowed it is passed over
///   (counted as shown): finished setup is never asked again.
/// The only thing that may send a frame (the dry run on your own screen on
/// the practice page) comes after both, and needs the consent at that moment.
public enum OnboardingStep: Int, CaseIterable, Sendable, Comparable {
    case welcome, agent, share, permissions, voice, personalize, practice

    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    /// The short name of the page.
    public var name: String {
        switch self {
        case .welcome: return "Welcome"
        case .agent: return "Agent"
        case .share: return "What is sent"
        case .permissions: return "Permissions"
        case .voice: return "Voice"
        case .personalize: return "Personalize"
        case .practice: return "Practice"
        }
    }

    /// The tab this page belongs to; the practice page has none.
    public var tab: OnboardingTab? {
        switch self {
        case .welcome: return .welcome
        case .agent, .share: return .agent
        case .permissions: return .permissions
        case .voice: return .voice
        case .personalize: return .personalize
        case .practice: return nil
        }
    }

    /// Saved between launches (`OnboardingFlow.resume`). Stable words, not raw values.
    public var key: String {
        switch self {
        case .welcome: return "welcome"
        case .agent: return "agent"
        case .share: return "share"
        case .permissions: return "permissions"
        case .voice: return "voice"
        case .personalize: return "personalize"
        case .practice: return "practice"
        }
    }

    public init?(key: String) {
        guard let s = Self.allCases.first(where: { $0.key == key }) else { return nil }
        self = s
    }

    /// Gates that must be passed before finishing or sending data.
    public var isGate: Bool { self == .share || self == .permissions }
}

/// The five steps shown at the top of every page.
public enum OnboardingTab: Int, CaseIterable, Sendable {
    case welcome, agent, permissions, voice, personalize

    public var name: String {
        switch self {
        case .welcome: return "Welcome"
        case .agent: return "Agent"
        case .permissions: return "Permissions"
        case .voice: return "Voice"
        case .personalize: return "Personalize"
        }
    }

    public var number: Int { rawValue + 1 }
}

public struct OnboardingFlow: Equatable, Sendable {
    /// What the app knows right now. Read fresh on every move.
    public struct Facts: Equatable, Sendable {
        /// The accepted consent covers everyone who would receive data now
        /// (`AppState.disclosureAccepted`).
        public var consentCovered: Bool
        /// Accessibility, Screen Recording and Microphone are all allowed now.
        public var permissionsGranted: Bool
        public init(consentCovered: Bool, permissionsGranted: Bool = false) {
            self.consentCovered = consentCovered
            self.permissionsGranted = permissionsGranted
        }
    }

    public private(set) var step: OnboardingStep
    /// Pages shown at least once (or passed over because they were already done).
    public private(set) var seen: Set<OnboardingStep>
    public private(set) var finished = false

    public init(step: OnboardingStep = .welcome) {
        self.step = step
        seen = [step]
    }

    public static let tabCount = OnboardingTab.allCases.count

    /// "Step 2 of 5", or "Practice, optional" after the five steps.
    public var position: String {
        guard let tab = step.tab else { return "Practice, optional" }
        return "Step \(tab.number) of \(Self.tabCount)"
    }

    public var canGoBack: Bool { step != .welcome && !finished }

    /// No onboarding step shows a Skip button; Continue advances with clean defaults.
    public var canSkip: Bool { false }

    /// May the user leave this page forward?
    public func canContinue(_ f: Facts) -> Bool {
        guard !finished else { return false }
        switch step {
        case .share: return f.consentCovered
        case .practice: return canFinish(f)
        default: return true
        }
    }

    /// The first look on the agent page: an instant command ("scroll down")
    /// in a dry run, before the disclosure and before any permission, so a new
    /// user sees xdive work first. It is the one session allowed before the
    /// consent because nothing can leave the Mac: the app starts its own brain
    /// on this Mac with the Demo model and no keys, the session captures
    /// nothing (blank frames, no microphone, no input tap) and the instant
    /// command runs before any model call. So it is offered only when the app
    /// can start that brain itself (auto-start on, a local brain address) and
    /// no session is open; a brain it did not start is never used for it.
    public static func firstLookAllowed(autoStartBrain: Bool, brainURL: String, sessionOpen: Bool) -> Bool {
        autoStartBrain && BrainLaunch.localEndpoint(brainURL) != nil && !sessionOpen
    }

    /// The model the first look's brain runs: scripted, no key, no network.
    public static let firstLookProvider = "Demo"

    /// May anything be sent (a frame, audio, a request to the model)? Only
    /// after the share page was shown and with the consent covering everyone.
    public func maySend(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && step > .share
    }

    /// Done needs the consent and the permissions page shown (or passed over
    /// because everything was already allowed).
    public func canFinish(_ f: Facts) -> Bool {
        f.consentCovered && seen.contains(.share) && seen.contains(.permissions)
    }

    /// Can a page be entered from here with these facts? Everything after the
    /// share page needs the consent.
    public func canEnter(_ s: OnboardingStep, _ f: Facts) -> Bool {
        s <= .share || (f.consentCovered && seen.contains(.share))
    }

    private mutating func go(_ s: OnboardingStep) {
        step = s
        seen.insert(s)
    }

    /// Continue. On the last page it finishes. Returns false when refused.
    /// Leaving the disclosure with every permission already allowed goes
    /// straight to Voice: the permissions page has nothing left to do.
    @discardableResult
    public mutating func next(_ f: Facts) -> Bool {
        guard canContinue(f) else { return false }
        guard var n = OnboardingStep(rawValue: step.rawValue + 1) else {
            finished = true
            return true
        }
        guard canEnter(n, f) else { return false }
        if n == .permissions && f.permissionsGranted {
            seen.insert(.permissions)
            n = .voice
        }
        go(n)
        return true
    }

    @discardableResult
    public mutating func back() -> Bool {
        guard canGoBack, let p = OnboardingStep(rawValue: step.rawValue - 1) else { return false }
        go(p)
        return true
    }

    /// Where Skip goes: the next gate, else the practice page. Never past a gate.
    public func skipTarget(_ f: Facts) -> OnboardingStep? {
        guard canSkip else { return nil }
        return OnboardingStep.allCases.first { $0 > step && $0.isGate } ?? .practice
    }

    @discardableResult
    public mutating func skip(_ f: Facts) -> Bool {
        guard let target = skipTarget(f), canEnter(target, f) else { return false }
        go(target)
        return true
    }

    /// A flow that reached `step` through every page before it, with the
    /// consent given (screenshots and previews).
    public static func walked(to step: OnboardingStep) -> OnboardingFlow {
        var f = OnboardingFlow()
        while f.step < step, f.next(Facts(consentCovered: true)) {}
        return f
    }

    /// Where a first run left off (`saved` is `OnboardingStep.key`), reached
    /// through the same moves and gates as by hand: without the consent it
    /// stops at the disclosure, and allowed permissions are passed over. A
    /// relaunch after macOS asked to quit and reopen (Screen Recording) lands
    /// back on the page the user was on, with nothing finished asked again.
    public static func resume(saved: String?, _ f: Facts) -> OnboardingFlow {
        var flow = OnboardingFlow()
        guard let target = saved.flatMap(OnboardingStep.init(key:)) else { return flow }
        while flow.step < target, flow.next(f) {}
        return flow
    }
}

/// The permissions page: allowed ones fold into one line, the first missing
/// one is open with its button, the rest wait below it.
public enum PermissionFocus: Equatable, Sendable {
    case done, current, waiting

    /// One row per permission, in page order (Accessibility, Screen Recording, Microphone).
    public static func rows(_ granted: [Bool]) -> [PermissionFocus] {
        let first = granted.firstIndex(of: false)
        return granted.indices.map { i in granted[i] ? .done : (i == first ? .current : .waiting) }
    }
}

// MARK: - <12s / 0-Click Express Onboarding (Canonical bootstrap-manifest.json DATA)

/// Presentation mode for `OnboardingView`: defaults to the single-screen `<12s` Express Setup
/// for real launches, while preserving the optional granular Customize drawer / step views.
public enum OnboardingPresentationMode: String, Equatable, Sendable {
    case express
    case customizeWizard
}

/// Canonical DATA model decoded directly from `tools/bootstrap-a-workspace-in-one-step/read-data/bootstrap-manifest.json`.
/// Zero hardcoded prompt copy or harness lists in Swift code.
public struct BootstrapManifestData: Codable, Equatable, Sendable {
    public struct ContextSource: Codable, Equatable, Sendable, Identifiable {
        public let id: String
        public let kind: String
        public let path: String
        public let trustTier: String

        enum CodingKeys: String, CodingKey {
            case id, kind, path
            case trustTier = "trust_tier"
        }

        public init(id: String, kind: String, path: String, trustTier: String) {
            self.id = id
            self.kind = kind
            self.path = path
            self.trustTier = trustTier
        }
    }

    public struct ContextDiscovery: Codable, Equatable, Sendable {
        public let mode: String
        public let unifyHarnessesByDefault: Bool?
        public let perHarnessOptInOnly: Bool?
        public let maxDiscoveryMs: Int?
        public let denyGlobs: [String]?
        public let sources: [ContextSource]

        enum CodingKeys: String, CodingKey {
            case mode
            case unifyHarnessesByDefault = "unify_harnesses_by_default"
            case perHarnessOptInOnly = "per_harness_opt_in_only"
            case maxDiscoveryMs = "max_discovery_ms"
            case denyGlobs = "deny_globs"
            case sources
        }
    }

    public struct ExpressCopy: Codable, Equatable, Sendable {
        public let ctaTitle: String
        public let handoffBadge: String
        public let disclosureSummary: String

        enum CodingKeys: String, CodingKey {
            case ctaTitle = "cta_title"
            case handoffBadge = "handoff_badge"
            case disclosureSummary = "disclosure_summary"
        }
    }

    public let schema: String
    public let version: String
    public let aiSetupPrompt: String
    public let contextDiscovery: ContextDiscovery
    public let expressOnboarding: ExpressCopy

    enum CodingKeys: String, CodingKey {
        case schema, version
        case aiSetupPrompt = "ai_setup_prompt"
        case contextDiscovery = "context_discovery"
        case expressOnboarding = "express_onboarding"
    }
}

/// Loads `bootstrap-manifest.json` from the app bundle, environment, or repo checkout
/// with zero hardcoded user home paths.
public enum BootstrapManifestLoader {
    public static let manifestRelPath = "tools/bootstrap-a-workspace-in-one-step/read-data/bootstrap-manifest.json"

    public static func resolveManifestURL(
        explicitPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> URL? {
        let fm = FileManager.default
        if let explicit = explicitPath, !explicit.isEmpty, fm.fileExists(atPath: explicit) {
            return URL(fileURLWithPath: explicit)
        }
        let env = ProcessInfo.processInfo.environment
        if let envManifest = env["XDIVE_BOOTSTRAP_MANIFEST"], !envManifest.isEmpty, fm.fileExists(atPath: envManifest) {
            return URL(fileURLWithPath: envManifest)
        }
        if let envReg = env["XDIVE_TOOL_REGISTRY"] ?? env["TOOL_REGISTRY_DIR"], !envReg.isEmpty {
            let candidate = (envReg as NSString).appendingPathComponent(manifestRelPath)
            if fm.fileExists(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        let bundledInMain = (bundlePath as NSString)
            .appendingPathComponent("Contents/Resources/brain/\(manifestRelPath)")
        if bundlePath.hasPrefix("/"), fm.fileExists(atPath: bundledInMain) {
            return URL(fileURLWithPath: bundledInMain)
        }
        let bundledDirect = (bundlePath as NSString)
            .appendingPathComponent("Contents/Resources/bootstrap-manifest.json")
        if bundlePath.hasPrefix("/"), fm.fileExists(atPath: bundledDirect) {
            return URL(fileURLWithPath: bundledDirect)
        }
        for startURL in [URL(fileURLWithPath: fm.currentDirectoryPath), URL(fileURLWithPath: bundlePath)] {
            var dir = startURL.standardizedFileURL
            for _ in 0..<10 {
                let candidate = dir.appendingPathComponent(manifestRelPath)
                if fm.fileExists(atPath: candidate.path) {
                    return candidate
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        let installedApp = "/Applications/xdive.app/Contents/Resources/brain/\(manifestRelPath)"
        if fm.fileExists(atPath: installedApp) {
            return URL(fileURLWithPath: installedApp)
        }
        return nil
    }

    public static func load(
        explicitPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> BootstrapManifestData? {
        guard let url = resolveManifestURL(explicitPath: explicitPath, bundlePath: bundlePath),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(BootstrapManifestData.self, from: data)
    }

    /// Canonical AI setup prompt read verbatim from `bootstrap-manifest.json` (never hardcoded).
    public static func canonicalSetupPrompt(
        explicitPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> String? {
        guard let prompt = load(explicitPath: explicitPath, bundlePath: bundlePath)?.aiSetupPrompt
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !prompt.isEmpty else {
            return nil
        }
        return prompt
    }
}

/// Verified receipt written to `~/.xdive/bootstrap-receipt.json` by `xdive-daemon bootstrap --apply`
/// (Entry A `goxdive.com` AI prompt or Entry B DMG `Copy AI Setup Prompt.app`).
public struct BootstrapReceiptData: Codable, Equatable, Sendable {
    public static let expectedSchema = "trillion.bootstrap-receipt.v1"

    public struct AttachedHarness: Codable, Equatable, Sendable {
        public let harnessId: String
        public let configPath: String
        public let status: String
        public let reason: String?

        enum CodingKeys: String, CodingKey {
            case harnessId = "harness_id"
            case configPath = "config_path"
            case status, reason
        }
    }

    public struct MountedPointer: Codable, Equatable, Sendable {
        public let id: String
        public let kind: String
        public let path: String
        public let trustTier: String
        public let disposition: String
        public let blake3: String?
        public let bytes: UInt64?
        public let itemCount: Int?

        enum CodingKeys: String, CodingKey {
            case id, kind, path, disposition, blake3, bytes
            case trustTier = "trust_tier"
            case itemCount = "item_count"
        }
    }

    public let schema: String
    public let txnId: String
    public let appliedAtEpochMs: UInt64
    public let manifestBlake3: String
    public let planBlake3: String
    public let daemonBinary: String
    public let cliShimPath: String
    public let mcpCommand: String
    public let mcpArgs: [String]
    public let attachedHarnesses: [AttachedHarness]
    public let mountedContextPointers: [MountedPointer]
    public let backupManifestPath: String

    enum CodingKeys: String, CodingKey {
        case schema
        case txnId = "txn_id"
        case appliedAtEpochMs = "applied_at_epoch_ms"
        case manifestBlake3 = "manifest_blake3"
        case planBlake3 = "plan_blake3"
        case daemonBinary = "daemon_binary"
        case cliShimPath = "cli_shim_path"
        case mcpCommand = "mcp_command"
        case mcpArgs = "mcp_args"
        case attachedHarnesses = "attached_harnesses"
        case mountedContextPointers = "mounted_context_pointers"
        case backupManifestPath = "backup_manifest_path"
    }

    /// True when the receipt matches the v1 schema, uses native pure-Rust `xdive-daemon mcp`
    /// (zero legacy Python MCP), and records at least one attached harness or mounted context pointer.
    public var isVerified: Bool {
        guard schema == Self.expectedSchema else { return false }
        let cmdLower = mcpCommand.lowercased()
        let argsJoined = mcpArgs.joined(separator: " ").lowercased()
        if cmdLower.contains("python") || argsJoined.contains("xdive.cli") {
            return false
        }
        let connectedCount = attachedHarnesses.filter {
            $0.status == "attached" || $0.status == "already_attached" || $0.status == "upgraded"
        }.count
        let mountedCount = mountedContextPointers.filter { $0.disposition == "mounted_pointer" }.count
        return connectedCount > 0 || mountedCount > 0
    }

    public var connectedHarnessIDs: [String] {
        attachedHarnesses
            .filter { $0.status == "attached" || $0.status == "already_attached" || $0.status == "upgraded" }
            .map(\.harnessId)
    }

    public var activeMountedPointers: [MountedPointer] {
        mountedContextPointers.filter { $0.disposition == "mounted_pointer" }
    }

    public static func defaultReceiptURL(home: String = NSHomeDirectory()) -> URL {
        URL(fileURLWithPath: home)
            .appendingPathComponent(".xdive")
            .appendingPathComponent("bootstrap-receipt.json")
    }

    /// Reads and validates `~/.xdive/bootstrap-receipt.json` (or a custom `dataDir` in tests).
    public static func loadVerified(dataDir: URL) -> BootstrapReceiptData? {
        let url = dataDir.appendingPathComponent("bootstrap-receipt.json")
        guard let data = try? Data(contentsOf: url),
              let receipt = try? JSONDecoder().decode(BootstrapReceiptData.self, from: data),
              receipt.isVerified else {
            return nil
        }
        return receipt
    }
}

/// One detected read-only system-context pointer file or skills directory shown in Express Onboarding.
public struct ExpressContextPointerItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let kind: String // "rules_file" | "skills_dir"
    public let path: String
    public let trustTier: String // "owner_trusted" | "workspace_untrusted"
    public let itemCount: Int?

    public init(id: String, displayName: String, kind: String, path: String, trustTier: String, itemCount: Int? = nil) {
        self.id = id
        self.displayName = displayName
        self.kind = kind
        self.path = path
        self.trustTier = trustTier
        self.itemCount = itemCount
    }

    public var isSkillsDirectory: Bool { kind == "skills_dir" }
}

/// One detected local AI harness row with its own independent opt-in toggle.
public struct ExpressHarnessItem: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let providerKey: String
    public let installed: Bool
    public let alreadyConnected: Bool

    public init(id: String, name: String, providerKey: String, installed: Bool, alreadyConnected: Bool) {
        self.id = id
        self.name = name
        self.providerKey = providerKey
        self.installed = installed
        self.alreadyConnected = alreadyConnected
    }
}

/// Pure, testable state snapshot for the 1-screen `<12s` / 0-click Express Onboarding experience.
public struct ExpressOnboardingSnapshot: Equatable, Sendable {
    public static let readyHandoffTitle = "Your stack & harnesses are already locked in — Ready!"
    public static let primaryConnectCTA = "Connect selected & lock in my stack"
    public static let copyPromptCTA = "Copy setup prompt for my AI"
    public static let unifyRulesLabel = "Unify rules across selected harnesses"
    public static let unifyRollbackNote = "Opt-in only. Saves a verified backup in ~/.xdive/backups before linking — reversible anytime."

    public var receipt: BootstrapReceiptData?
    public var discoveryMs: Int
    public var planBlake3: String?
    public var contextPointers: [ExpressContextPointerItem]
    public var harnesses: [ExpressHarnessItem]
    /// Individual per-harness opt-in selection — users toggle each harness independently.
    public var selectedHarnessIDs: Set<String>
    /// Strictly OFF by default (never forces unifying harness rules).
    public var unifyHarnesses: Bool = false
    /// Canonical AI setup prompt loaded from `bootstrap-manifest.json`.
    public var aiSetupPrompt: String
    public var disclosureSummary: String

    public init(
        receipt: BootstrapReceiptData? = nil,
        discoveryMs: Int = 0,
        planBlake3: String? = nil,
        contextPointers: [ExpressContextPointerItem] = [],
        harnesses: [ExpressHarnessItem] = [],
        selectedHarnessIDs: Set<String> = [],
        unifyHarnesses: Bool = false,
        aiSetupPrompt: String = "",
        disclosureSummary: String = ""
    ) {
        self.receipt = receipt
        self.discoveryMs = discoveryMs
        self.planBlake3 = planBlake3
        self.contextPointers = contextPointers
        self.harnesses = harnesses
        self.selectedHarnessIDs = selectedHarnessIDs
        self.unifyHarnesses = unifyHarnesses
        self.aiSetupPrompt = aiSetupPrompt
        self.disclosureSummary = disclosureSummary
    }

    /// True when `~/.xdive/bootstrap-receipt.json` was written by Entry A/B and verified (0-click handoff!).
    public var isZeroClickHandoffReady: Bool {
        receipt?.isVerified == true
    }

    public mutating func toggleHarness(_ harnessID: String) {
        if selectedHarnessIDs.contains(harnessID) {
            selectedHarnessIDs.remove(harnessID)
        } else {
            selectedHarnessIDs.insert(harnessID)
        }
    }

    public var sortedSelectedHarnesses: [String] {
        selectedHarnessIDs.sorted()
    }

    /// Exact CLI arguments passed to `xdive-daemon bootstrap --apply --harnesses <selected>`.
    public func bootstrapApplyArguments(workspace: String? = nil, home: String? = nil) -> [String] {
        var args = ["bootstrap", "--apply", "--json"]
        let selected = sortedSelectedHarnesses
        if !selected.isEmpty {
            args.append(contentsOf: ["--harnesses", selected.joined(separator: ",")])
        }
        if let planBlake3, !planBlake3.isEmpty {
            args.append(contentsOf: ["--plan-hash", planBlake3])
        }
        if let workspace, !workspace.isEmpty {
            args.append(contentsOf: ["--workspace", workspace])
        }
        if let home, !home.isEmpty {
            args.append(contentsOf: ["--home", home])
        }
        return args
    }
}

/// Fast (`<80 ms` bounded) read-only discovery & non-destructive apply engine for Express Onboarding.
public enum ExpressOnboardingEngine {
    /// Discovers verified `bootstrap-receipt.json` (0-click handoff), read-only system-context pointers,
    /// and installed local harnesses from canonical DATA within the `<80 ms` budget.
    public static func discover(
        home: String = NSHomeDirectory(),
        dataDir: URL? = nil,
        workspace: String? = nil,
        manifestPath: String? = nil,
        catalogPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> ExpressOnboardingSnapshot {
        let start = CFAbsoluteTimeGetCurrent()
        let resolvedDataDir = dataDir ?? URL(fileURLWithPath: home).appendingPathComponent(".xdive")
        let manifest = BootstrapManifestLoader.load(explicitPath: manifestPath, bundlePath: bundlePath)
        let receipt = BootstrapReceiptData.loadVerified(dataDir: resolvedDataDir)

        let maxMs = Double(manifest?.contextDiscovery.maxDiscoveryMs ?? 80)
        let deadline = start + (maxMs / 1000.0)
        let denyGlobs = manifest?.contextDiscovery.denyGlobs ?? [".env*", "*.pem", "*.key", "*id_rsa*", "*credentials*", "*secret*"]

        // 1. Discover read-only system-context pointers (ZERO copy drift).
        var pointers: [ExpressContextPointerItem] = []
        var seenPaths = Set<String>()
        let fm = FileManager.default

        func addPointerIfPresent(id: String, kind: String, rawPath: String, trustTier: String) {
            guard CFAbsoluteTimeGetCurrent() < deadline else { return }
            let expanded = expandTokens(rawPath, home: home, dataDir: resolvedDataDir.path, workspace: workspace)
            guard !expanded.isEmpty, !seenPaths.contains(expanded) else { return }
            let fileName = (expanded as NSString).lastPathComponent
            guard !matchesDenyGlob(fileName, denyGlobs: denyGlobs) else { return }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else { return }
            seenPaths.insert(expanded)
            let count: Int? = isDir.boolValue ? ((try? fm.contentsOfDirectory(atPath: expanded))?.filter { !$0.hasPrefix(".") }.count) : nil
            let label = displayLabel(forPath: expanded, kind: kind, home: home, workspace: workspace)
            pointers.append(ExpressContextPointerItem(
                id: id,
                displayName: label,
                kind: isDir.boolValue ? "skills_dir" : kind,
                path: expanded,
                trustTier: trustTier,
                itemCount: count
            ))
        }

        if let sources = manifest?.contextDiscovery.sources {
            for src in sources {
                addPointerIfPresent(id: src.id, kind: src.kind, rawPath: src.path, trustTier: src.trustTier)
            }
        }
        // Also surface `how-our-stack-works` pointer docs if present in workspace or dataDir.
        if let ws = workspace, !ws.isEmpty {
            addPointerIfPresent(id: "workspace-how-our-stack-works", kind: "rules_file", rawPath: "\(ws)/how-our-stack-works.md", trustTier: "workspace_untrusted")
        }
        addPointerIfPresent(id: "data-how-our-stack-works", kind: "rules_file", rawPath: "\(resolvedDataDir.path)/how-our-stack-works.md", trustTier: "owner_trusted")

        // Include any pointers recorded in a verified receipt that weren't already listed.
        if let receipt {
            for mp in receipt.activeMountedPointers where !seenPaths.contains(mp.path) {
                seenPaths.insert(mp.path)
                pointers.append(ExpressContextPointerItem(
                    id: mp.id,
                    displayName: displayLabel(forPath: mp.path, kind: mp.kind, home: home, workspace: workspace),
                    kind: mp.kind,
                    path: mp.path,
                    trustTier: mp.trustTier,
                    itemCount: mp.itemCount
                ))
            }
        }

        // 2. Discover local AI harnesses from canonical open DATA (`agent-harnesses.json`).
        let detected = HarnessCatalog.detectInstalled(home: home)
        let receiptConnectedSet = Set(receipt?.connectedHarnessIDs ?? [])
        var harnesses: [ExpressHarnessItem] = []
        var selected = Set<String>()
        for status in detected where status.installed {
            let connected = receiptConnectedSet.contains(status.id)
                || HarnessMCPInstaller.isConnected(harnessID: status.id, home: home, catalogPath: catalogPath)
            let item = ExpressHarnessItem(
                id: status.id,
                name: status.definition.name,
                providerKey: status.definition.provider ?? status.id,
                installed: true,
                alreadyConnected: connected
            )
            harnesses.append(item)
            selected.insert(status.id)
        }

        let elapsedMs = max(1, Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded()))
        let prompt = manifest?.aiSetupPrompt ?? ""
        let disclosureSummary = manifest?.expressOnboarding.disclosureSummary
            ?? "Each AI harness keeps its own rules and config untouched. Existing rules and skills stay in place and are mounted read-only by live pointer — unifying harnesses is strictly opt-in."
        let unifyDefault = manifest?.contextDiscovery.unifyHarnessesByDefault ?? false

        return ExpressOnboardingSnapshot(
            receipt: receipt,
            discoveryMs: elapsedMs,
            planBlake3: receipt?.planBlake3,
            contextPointers: pointers,
            harnesses: harnesses,
            selectedHarnessIDs: selected,
            unifyHarnesses: unifyDefault,
            aiSetupPrompt: prompt,
            disclosureSummary: disclosureSummary
        )
    }

    /// Runs `xdive-daemon bootstrap --apply --harnesses <selected>` non-destructively when the daemon binary
    /// is available, with a safe local fallback via `HarnessMCPInstaller.connectAll` when running in tests.
    public struct ApplyOutcome: Equatable, Sendable {
        public let ok: Bool
        public let connectedHarnessIDs: [String]
        public let usedDaemonCLI: Bool
        public let note: String?

        public init(ok: Bool, connectedHarnessIDs: [String], usedDaemonCLI: Bool, note: String?) {
            self.ok = ok
            self.connectedHarnessIDs = connectedHarnessIDs
            self.usedDaemonCLI = usedDaemonCLI
            self.note = note
        }
    }

    public static func apply(
        snapshot: ExpressOnboardingSnapshot,
        home: String = NSHomeDirectory(),
        workspace: String? = nil,
        daemonBinaryOverride: String? = nil,
        catalogPath: String? = nil,
        bundlePath: String = Bundle.main.bundlePath
    ) -> ApplyOutcome {
        let selected = snapshot.sortedSelectedHarnesses
        let fm = FileManager.default
        let resolvedDaemon: String? = {
            if let override = daemonBinaryOverride, !override.isEmpty, fm.isExecutableFile(atPath: override) {
                return override
            }
            let (cmd, _) = HarnessMCPInstaller.defaultMCPCommand(bundlePath: bundlePath, home: home)
            if cmd.hasPrefix("/"), fm.isExecutableFile(atPath: cmd) {
                return cmd
            }
            return nil
        }()

        if let daemon = resolvedDaemon {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: daemon)
            proc.arguments = snapshot.bootstrapApplyArguments(workspace: workspace, home: home)
            let outPipe = Pipe()
            let errPipe = Pipe()
            proc.standardOutput = outPipe
            proc.standardError = errPipe
            do {
                try proc.run()
                proc.waitUntilExit()
                if proc.terminationStatus == 0 {
                    return ApplyOutcome(
                        ok: true,
                        connectedHarnessIDs: selected,
                        usedDaemonCLI: true,
                        note: "Connected via xdive-daemon bootstrap"
                    )
                }
            } catch {
                // Fall through to non-destructive local installer below.
            }
        }

        guard !selected.isEmpty else {
            return ApplyOutcome(ok: true, connectedHarnessIDs: [], usedDaemonCLI: false, note: "Read-only stack pointers locked in")
        }
        let outcomes = HarnessMCPInstaller.connectAll(
            harnessIDs: selected,
            home: home,
            catalogPath: catalogPath
        )
        let connected = outcomes.filter(\.connected).map(\.harnessID)
        return ApplyOutcome(
            ok: !connected.isEmpty || selected.isEmpty,
            connectedHarnessIDs: connected,
            usedDaemonCLI: false,
            note: connected.isEmpty ? "No harness configs modified" : "Connected \(connected.count) selected harness(es)"
        )
    }

    private static func expandTokens(_ template: String, home: String, dataDir: String, workspace: String?) -> String {
        var out = template
            .replacingOccurrences(of: "{home}", with: home)
            .replacingOccurrences(of: "{data_dir}", with: dataDir)
        if out.contains("{workspace}") {
            guard let workspace, !workspace.isEmpty else { return "" }
            out = out.replacingOccurrences(of: "{workspace}", with: workspace)
        }
        return out
    }

    private static func matchesDenyGlob(_ name: String, denyGlobs: [String]) -> Bool {
        let lower = name.lowercased()
        for glob in denyGlobs {
            let g = glob.lowercased()
            if g == lower { return true }
            if g.hasPrefix("*") && g.hasSuffix("*") {
                let mid = String(g.dropFirst().dropLast())
                if !mid.isEmpty && lower.contains(mid) { return true }
            } else if g.hasPrefix("*") {
                let suffix = String(g.dropFirst())
                if lower.hasSuffix(suffix) { return true }
            } else if g.hasSuffix("*") {
                let prefix = String(g.dropLast())
                if lower.hasPrefix(prefix) { return true }
            }
        }
        return false
    }

    private static func displayLabel(forPath path: String, kind: String, home: String, workspace: String?) -> String {
        let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        if let ws = workspace, !ws.isEmpty {
            let trimmedWS = ws.hasSuffix("/") ? String(ws.dropLast()) : ws
            if path.hasPrefix(trimmedWS + "/") {
                return String(path.dropFirst(trimmedWS.count + 1))
            }
        }
        if path.hasPrefix(trimmedHome + "/") {
            return "~/" + String(path.dropFirst(trimmedHome.count + 1))
        }
        let base = (path as NSString).lastPathComponent
        return base.isEmpty ? (kind == "skills_dir" ? "skills" : "rules") : base
    }
}
