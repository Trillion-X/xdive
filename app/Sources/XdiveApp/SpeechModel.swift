import Foundation
import Network
import ScreenLookMacChrome
import XdiveClient
import XdiveCore
import SwiftUI

/// The on-device speech models: asks the brain's `speech-model` command to
/// check, download or remove them, one at a time, and follows its output.
/// The states live in `SpeechInstall` (XdiveCore), which is tested.
/// Used by Settings > Voice, and by the app itself for whoever opens the microphone on a new Mac (`bring`).
final class SpeechModels: ObservableObject {
    @Published private(set) var flow = SpeechInstall()
    @Published var available = true
    @Published var needsRuntime = false  // this brain has no local-stt extra: nothing to download into
    @Published private(set) var removing: String?  // the model being removed
    @Published private(set) var removalErrors: [String: String] = [:]  // why the last remove failed, by model
    /// How many bytes of a group are still to come: "parakeet:v3:speaking".
    @Published private(set) var toCome: [String: Int] = [:]
    /// The voice your AIs speak with, without the model that hears you.
    static let voice = "\(LocalSpeechModel.defaultID):speaking"
    static let ears = "\(LocalSpeechModel.defaultID):speech to text"
    /// Only the app itself fetches what nobody picked. A test never does.
    var mayFetch = false
    /// Why nobody can hear them yet, in one line: how far the download is, or what it waits for. nil: nothing is missing.
    @Published private(set) var soon: String?
    /// Tells how this Mac is on the internet, now and whenever that changes. A made-up one in tests.
    var internet: (@escaping (Internet.Way) -> Void) -> AnyObject = { Internet($0) }
    var triesAgainAfter = 15.0
    private var watch: AnyObject?
    private var way = Internet.Way.gone
    private var whole = 0
    private var fetches = false
    /// What broke off last, and what came whole and was no good.
    private var broke: String?
    private var wrong: Set<String> = []
    private var process: Process?
    /// The brain's command line for `speech-model ...`; a fake tool in tests.
    var tool: ([String]) throws -> (executable: String, arguments: [String]) = {
        let c = try BrainProcess.tool($0)
        return (c.executable, c.arguments)
    }

    init(preview: SpeechInstall? = nil) {
        if let preview { flow = preview }
    }

    func state(_ id: String) -> SpeechModelState { flow.state(id) }
    /// The model being downloaded or removed.
    var working: String? { flow.working ?? removing }

    func refresh(then: @escaping () -> Void = {}) {
        needsRuntime = false
        run(["status"]) { [weak self] line in
            if line == "unavailable" { self?.available = false }
            if line == "needs-runtime" { self?.needsRuntime = true }
            if LocalSpeechModel.status(line: line) != nil { self?.available = true; self?.flow.status(line: line) }
            if let at = line.lastIndex(of: " "), let bytes = Int(line[line.index(after: at)...]) { self?.toCome[String(line[..<at])] = bytes }
        } end: { _ in then() }
    }

    /// Downloads one model (only when the user picked it); `done` gets it once ready.
    func install(_ id: String, then done: @escaping () -> Void) {
        guard process == nil, flow.begin(id) else { return }
        removalErrors[id] = nil
        run(["install", id]) { [weak self] line in
            self?.flow.install(line: line)
        } end: { [weak self] _ in
            if self?.flow.ended() == id { done() }
        }
    }

    /// Fetches what this Mac still needs to speak and to hear, though nobody picked it in Settings. It waits as long as this Mac is on
    /// somebody's phone, and when it breaks off, it says so and goes on by itself.
    func bring() {
        guard mayFetch, watch == nil else { return }
        watch = internet { [weak self] way in
            guard let self else { return }
            self.way = way
            if fetches { stopUnlessThere() } else { goOn() }
        }
    }

    /// Whoever hasn't begun to run yet can't be stopped, so every line that comes asks again.
    private func stopUnlessThere() {
        if way != .there, let process, process.isRunning { process.terminate() }
    }

    private func goOn() {
        guard watch != nil, !fetches else { return }
        // The first minute may be looking what is here at this very moment.
        guard process == nil else { return DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.goOn() } }
        refresh { [weak self] in self?.bringNext() }
    }

    /// The voice, then the smallest. What just broke off lets the others go first.
    private func bringNext() {
        let missing = toCome.filter { $0.key.hasPrefix(LocalSpeechModel.defaultID + ":") && $0.value > 0 && !wrong.contains($0.key) }
        func rank(_ group: (key: String, value: Int)) -> Int { group.key == broke ? .max : group.key == Self.voice ? 0 : group.value }
        func tell(_ line: String?) { soon = toCome[Self.ears] == 0 ? nil : line }
        guard let next = missing.min(by: { rank($0) < rank($1) }) else {
            tell(wrong.isEmpty ? nil : soon)
            return (watch, whole, broke, wrong) = (nil, 0, nil, [])
        }
        let left = missing.values.reduce(0, +), all = max(whole, left), before = all - left
        whole = all
        switch way {
        case .gone: return tell("No internet, so nobody can hear you yet…")
        case .somebodysPhone: return tell("To hear you, xDive needs Wi-Fi once. Or type…")
        case .there: break
        }
        var why = "The download stopped.", came = 0.0
        fetches = true
        run(["install", LocalSpeechModel.defaultID, String(next.key.dropFirst(LocalSpeechModel.defaultID.count + 1))]) { [self] line in
            stopUnlessThere()
            switch SpeechModelState(line: line) {
            case .downloading(let far):
                came = far
                tell("Getting ready to hear you: \((before + Int(Double(next.value) * far)) / 1_000_000) of \(all / 1_000_000) MB. Or type…")
            case .failed(let reason): why = reason
            default: break
            }
        } end: { [weak self] ok in
            guard let self else { return }
            fetches = false
            guard !ok, way == .there else { return goOn() }
            broke = next.key
            if came >= 1 { wrong.insert(next.key) }  // it all came and is no good: nobody's internet is used up for it again and again
            tell(why)
            DispatchQueue.main.asyncAfter(deadline: .now() + triesAgainAfter) { [weak self] in self?.goOn() }
        }
    }

    func remove(_ id: String) {
        guard process == nil, working == nil else { return }
        removing = id
        removalErrors[id] = nil
        var output: [String] = []
        run(["remove", id]) { output.append($0) } end: { [weak self] ok in
            self?.removing = nil
            if let why = SpeechModelState.removalError(succeeded: ok, output: output) {
                // Files may remain: show why, and re-read what is really on disk.
                self?.removalErrors[id] = why
                self?.refresh()
            } else {
                self?.flow.removed(id)
            }
        }
    }

    func cancel() {
        process?.terminate()
        process = nil
        removing = nil
        flow.cancel()
    }

    /// Runs the tool off the main thread; `line` and `end` come on it, and
    /// not at all once cancelled.
    private func run(_ action: [String], line: @escaping (String) -> Void, end: @escaping (Bool) -> Void) {
        guard process == nil else { return }
        guard let cmd = try? tool(["speech-model"] + action) else {
            available = false
            return end(false)
        }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: cmd.executable)
        p.arguments = cmd.arguments
        var env = ProcessInfo.processInfo.environment
        env["PYTHONDONTWRITEBYTECODE"] = "1"
        p.environment = env
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        p.standardInput = FileHandle.nullDevice
        process = p
        func onMain(_ f: @escaping () -> Void) {
            DispatchQueue.main.async { [weak self] in if self?.process === p { f() } }
        }
        DispatchQueue.global().async {
            var ok = false
            if (try? p.run()) != nil {
                var buffer = Data()
                while case let d = out.fileHandleForReading.availableData, !d.isEmpty {
                    buffer.append(d)
                    while let nl = buffer.firstIndex(of: 10) {
                        let text = String(decoding: buffer[..<nl], as: UTF8.self)
                        buffer.removeSubrange(...nl)
                        onMain { line(text) }
                    }
                }
                p.waitUntilExit()
                ok = p.terminationStatus == 0
            }
            onMain { [weak self] in
                self?.process = nil
                end(ok)
            }
        }
    }
}

/// Settings > Voice: who turns speech into text.
struct SpeechRecognitionSection: View {
    @ObservedObject var state: AppState
    @StateObject private var models = SpeechModels()

    /// True only when at least one cloud speech-to-text API key is actually configured.
    static func isCloudSTTConfigured(using keyIsSaved: (String) -> Bool) -> Bool {
        keyIsSaved("OPENAI_API_KEY") || keyIsSaved("DEEPGRAM_API_KEY") || keyIsSaved("GROQ_API_KEY")
    }

    /// Builds dropdown options for `Understand speech with`, hiding phantom `Cloud`
    /// unless a cloud STT provider key is actually configured.
    static func recognitionOptions(
        cloudConfigured: Bool,
        readyModels: [LocalSpeechModel],
        selectedModelID: String
    ) -> [ScreenLookDropdownOption<String>] {
        var options: [ScreenLookDropdownOption<String>] = []
        if cloudConfigured {
            options.append(ScreenLookDropdownOption(
                value: "",
                label: "Cloud",
                subtitle: "Streams speech to your configured cloud provider",
                symbol: "cloud"
            ))
        }
        for model in readyModels {
            options.append(ScreenLookDropdownOption(
                value: model.id,
                label: "\(model.name) (on this computer)",
                subtitle: model.size,
                symbol: "desktopcomputer"
            ))
        }
        if options.isEmpty || (!cloudConfigured && selectedModelID.isEmpty && !options.contains(where: { $0.value == "" })) {
            options.insert(
                ScreenLookDropdownOption(
                    value: "",
                    label: "On-device default",
                    subtitle: "Runs locally on this computer; download a model below for higher accuracy",
                    symbol: "desktopcomputer"
                ),
                at: 0
            )
        }
        return options
    }

    var body: some View {
        let cloudConfigured = Self.isCloudSTTConfigured(using: state.keyIsSaved)
        let readyModels = LocalSpeechModel.all.filter { models.state($0.id) == .ready || $0.id == state.speechModel }
        let dropdownOptions = Self.recognitionOptions(
            cloudConfigured: cloudConfigured,
            readyModels: readyModels,
            selectedModelID: state.speechModel
        )

        let languageOptions = BrainLaunch.Voice.languages.map {
            ScreenLookDropdownOption(value: $0.code, label: $0.name, symbol: "globe")
        }

        VStack(alignment: .leading, spacing: SettingsMetrics.sectionSpacing) {
            SettingsSection(title: "Speech") {
                SettingsToggleRow(
                    title: "Voice stays on this computer",
                    subtitle: LocalSpeechModel.named(state.speechModel).map { "Using \($0.name) on this computer" },
                    help: SettingsHelpCatalog.voiceLocal,
                    isOn: Binding(get: { state.voiceLocal }, set: { on in state.setVoiceLocal(on) })
                )

                SettingsRow(
                    title: "Language",
                    help: SettingsHelpCatalog.voiceLanguage
                ) {
                    ScreenLookDropdown(
                        selection: Binding(get: { state.voiceLanguage }, set: { code in
                            state.voiceLanguage = code
                            state.brainSettingsChanged()
                        }),
                        options: languageOptions,
                        placeholder: "English",
                        minWidth: 150,
                        maxWidth: 220,
                        accessibilityLabel: "Language"
                    )
                }

                SettingsRow(
                    title: "Understand speech with",
                    subtitle: cloudConfigured ? nil : "Cloud hidden until an OpenAI, Deepgram, or Groq key is saved",
                    help: SettingsHelpCatalog.speechRecognition
                ) {
                    ScreenLookDropdown(
                        selection: $state.speechModel,
                        options: dropdownOptions,
                        placeholder: "On-device default",
                        minWidth: 180,
                        maxWidth: 256,
                        popoverMinWidth: 256,
                        accessibilityLabel: "Understand speech with"
                    )
                }
            }
            .onAppear { models.refresh() }

            SettingsSection(title: "Models on this computer") {
                if models.available {
                    if models.needsRuntime {
                        SettingsRow(
                            title: "On-device speech runtime",
                            subtitle: "Included in xdive.dmg; for source builds run: make app"
                        ) {
                            Text("Unavailable")
                                .font(T.caption)
                                .foregroundStyle(P.ink3)
                        }
                    }
                    ForEach(LocalSpeechModel.all) { row($0) }
                } else {
                    SettingsRow(
                        title: "On-device speech runtime",
                        subtitle: "Built natively in Rust + Swift — run: make app"
                    ) {
                        Text("Unavailable")
                            .font(T.caption)
                            .foregroundStyle(P.ink3)
                    }
                }
            }
        }
    }

    func row(_ m: LocalSpeechModel) -> some View {
        let modelHelp = SettingHelpContent(
            id: "settings.speech-model.\(m.id)",
            title: m.name,
            summary: m.note
        )
        let errorLine: String? = {
            if case .failed(let why) = models.state(m.id) { return why }
            return models.removalErrors[m.id]
        }()

        return SettingsRow(
            title: m.name,
            subtitle: errorLine ?? m.size,
            subtitleColor: errorLine != nil ? P.cutaway : P.ink3,
            help: modelHelp
        ) {
            HStack(spacing: ScreenLookMetrics.actionClusterSpacing) {
                switch models.state(m.id) {
                case .checking, .unavailable:
                    ProgressView().controlSize(.small)
                case .missing, .failed:
                    ScreenLookTactileButton(title: "Download", variant: .secondary) {
                        models.install(m.id) { state.speechModel = m.id }
                    }
                    .disabled(models.working != nil || models.needsRuntime)
                case .downloading(let p):
                    ProgressView(value: p).frame(width: 90)
                    Text("\(Int(p * 100))%")
                        .font(T.mono.monospacedDigit())
                        .foregroundStyle(P.ink2)
                    ScreenLookTactileButton(title: "Cancel", variant: .secondary) {
                        models.cancel()
                    }
                case .ready:
                    if state.speechModel == m.id {
                        StatusPill("In use", tone: P.landed)
                    }
                    ScreenLookTactileButton(title: "Remove", variant: .destructive) {
                        if state.speechModel == m.id { state.speechModel = "" }
                        models.remove(m.id)
                    }
                    .disabledWhen(models.working != nil)
                }
            }
        }
    }
}

/// How this Mac is on the internet, now and whenever that changes.
final class Internet {
    enum Way { case there, somebodysPhone, gone }
    private let monitor = NWPathMonitor()

    init(_ tell: @escaping (Way) -> Void) {
        monitor.pathUpdateHandler = { path in tell(path.status != .satisfied ? .gone : path.isExpensive || path.isConstrained ? .somebodysPhone : .there) }
        monitor.start(queue: .main)
    }
    deinit { monitor.cancel() }
}
