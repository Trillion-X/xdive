import AppKit
import ScreenLookMacChrome
import SwiftUI
import XdiveClient
import XdiveCore

/// A made-up computer, for pictures of the first minute and for its tests.
@MainActor final class SampleFirstMinute: FirstMinuteWorld {
    var facts = FirstMinute.Facts()
    var person = "Sam" { didSet { did.append("called \(person)") } }
    var sent = Disclosure.text(capture: .screen, targetApp: nil, goesTo: [:])
    var here: [AIApp] = []
    /// Why an app does not let it in, by its id.
    var troubles: [String: String] = [:]
    /// The AI apps it can start, and what comes of it.
    var starts: [String] = []
    var calls: (AIApp) async -> String? = { _ in nil }
    var somebody: AIHere?
    var chats: (apps: [AIApp], knowMe: Bool) = ([], true)
    var isWriting = false
    var asks: Asked?, asksOnStage = false
    func answer(_ yes: Bool, to question: String) {
        did.append("\(yes ? "allowed" : "not allowed"): \(question)")
        asks = nil
    }
    /// What ends the tour that shows them round, while there is one.
    private(set) var showsRound: (@MainActor () -> Void)?
    /// What that tour was given to go on in.
    private(set) var dark: [DarkScreen] = []
    var macSwitch: CGRect?
    var macWindows: [CGRect] = []
    var asksWhichApps = false
    var icon: CGRect? = CGRect(x: 1180, y: 5, width: 30, height: 24)
    var popover: CGRect?
    var screens = [GuideScreen(all: CGRect(x: 0, y: 0, width: 1470, height: 956), free: CGRect(x: 0, y: 37, width: 1470, height: 860))]
    /// What it was asked to do, in order.
    private(set) var did: [String] = []
    func forget() { did = [] }

    init(apps: Int = 3) {
        here = Array(HarnessCatalog.loadOrDefault().filter { HarnessMCPInstaller.spec(for: $0.id) != nil }.map { AIApp($0) }.prefix(apps))
        chats.apps = here.filter { ["claude-code", "codex"].contains($0.id) }
    }

    func apps() -> [AIApp] { here }
    func join(_ app: AIApp) async -> String? {
        did.append("join \(app.id)")
        return troubles[app.id]
    }
    func get(_ first: FirstMinuteLook.First) { did.append("get \(first.id)") }
    func callable(_ ids: [String]) -> [AIApp] { ids.filter(starts.contains).compactMap { id in here.first { $0.id == id } } }
    func call(_ app: AIApp, _ words: String) async -> String? {
        did.append("call \(app.id)")
        return await calls(app)
    }
    /// Who is on the stage, and whoever is here goes where they are to stand.
    private(set) var stands: OnStage?, stood = 0
    func stand(_ who: OnStage?) {
        (stands, stood) = (who, stood + 1)
        guard case .them(let at, let size) = who, let one = somebody else { return }
        let look: CursorLook = MacLook.current.rows(), wide = ShowPicture.wide(one.name, says: one.says, look, size: size)
        let high = (look.card.y + look.card.height + (one.says == nil ? 0 : look.card.says.size * 1.4)) * size
        somebody?.at = CGRect(x: at.x - wide / 2, y: at.y - high / 2, width: wide, height: high)
    }
    var sample: () async -> Void = {}
    func say(_ words: String, in voice: String) async {
        did.append("say \(words) in \(voice)")
        await sample()
    }
    func stopSample() { did.append("stop sample") }
    func keep(voice: String) { did.append("keep \(voice)") }
    func tidy() { did.append("tidy") }
    func letGo() { did.append("let go") }
    func copyTheCall() { did.append("copy") }
    let line = "Say hi to me on my screen with xdive, in your own words, and wait for my answer."
    /// Whether what they write goes out.
    var goesOut = true
    var others: [String] = []
    private(set) var recipient: String?
    func write(_ words: String, to actorId: String) async -> Bool {
        guard somebody?.actorId == actorId || others.contains(actorId) else { return false }
        recipient = actorId
        did.append("write \(words)")
        return goesOut
    }
    func bringTheVoice() { did.append("voice") }
    func agree() {
        did.append("agree")
        facts.agreed = true
    }
    func ask(for beat: FirstMinute.Beat) { did.append("ask \(beat)") }
    func showRound(with pointer: GuideCursor, in dark: [DarkScreen], then: @escaping @MainActor () -> Void) {
        did.append("show round")
        (showsRound, self.dark) = (then, dark)
    }
    func clearTheIcon() { popover = nil }
    func remember(_ beat: FirstMinute.Beat?) { did.append("remember \(beat?.rawValue ?? "nothing")") }

    /// The guide as it stands when this card shows, on a stage of this size.
    static func guide(showing card: String, apps: Int = 3, stage: CGSize = CGSize(width: 1470, height: 956)) -> FirstMinuteGuide {
        let says = String(card.prefix { $0 != "-" }), then = card.dropFirst(says.count + 1)
        // Two of them are said by day: their first AI is here, or they are on their way to it from the first step.
        let beat = then == "here" ? FirstMinuteGuide.here : then == "get" ? "hello" : says
        let world = SampleFirstMinute(apps: ["none", "get"].contains(then) ? 0 : then == "here" ? 1 : apps)
        if then == "ready" || ["hands", "eyes", "voice", "ready"].contains(beat) { world.here = world.here.map { var app = $0; app.isIn = true; return app } }
        if then == "anew" { world.chats = ([AIApp(HarnessDefinition(id: "claude-desktop", name: "Claude Desktop", category: "app"))], false) }
        if ["comes", "next", "failed"].contains(then) { world.starts = world.here.prefix(then == "next" ? 2 : 1).map(\.id) }
        if ["voice", "you", "ready", "bye"].contains(beat) { world.facts = .init(agreed: true, hands: true, eyes: true, hasVoices: true) }
        if ["hi", "voice", "ready"].contains(beat) {
            world.somebody = AIHere(actorId: "juno", appId: "claude-code", name: "Juno", app: "Claude Code",
                                    says: beat == "hi" ? "Hi Sam! Nice to see you." : nil, at: CGRect(x: 640, y: 350, width: 190, height: 60))
            world.facts.somebodyIsHere = true
        }
        let guide = FirstMinuteGuide(world: world, saved: beat)
        if guide.look.lights[beat] != nil { guide.stage = CGRect(origin: .zero, size: stage) }
        guide.begin(now: 0)
        arrive(guide)
        switch then {
        case "left-out":
            if let app = guide.apps.last { guide.leave(app) }
        case "on", "apps":
            world.asksWhichApps = then == "apps"
            world.macWindows = [CGRect(x: 500, y: 200, width: 480, height: 400)]
            world.macSwitch = world.asksWhichApps ? CGRect(x: 536, y: 404, width: 22, height: 22) : CGRect(x: 896, y: 300, width: 44, height: 22)
            guide.press()
        case "yes": guide.press()
        case "asks":
            guide.said(to: "Juno", id: "juno")
            world.asks = Asked(id: "one", words: "Juno wants to list files in Downloads.", exactly: "ls -lt ~/Downloads")
            guide.look(now: 0)
        case "get":
            guide.press()
            guide.stage = nil
        case "done", "answered":
            guide.said(to: "Juno", id: "juno")
            if then == "answered" { world.somebody?.says = "Let’s start small: what’s on your list today?" }
            guide.look(now: 0)
        case "next", "failed": guide.couldNot("It says: Not logged in. Open it, sign in, and try again.")
        default: break
        }
        arrive(guide)
        return guide
    }

    /// A step as a person sees it: their desktop, the light over it, and what stands there. Nothing opens for it. `passed`: so long after
    /// it began, or after they pressed "Allow" in it.
    static func picture(showing card: String, after passed: Double? = nil, on size: CGSize, desk: CGImage? = nil, isDark: Bool = false, scale: CGFloat = 1) -> CGImage? {
        let guide = guide(showing: card, stage: size)
        guard let sheet = Sheet(size, desk: desk, isDark: isDark, scale: scale, settings: guide.macWindows.first) else { return nil }
        let (show, stage) = (sheet.show, sheet.stage), places = StepsPlaces(stage: stage)
        var now = ShowNow(show, at: show.ends, alive: 70, on: stage, name: ""), steps = StepsLight(after: now, isLit: true)
        if guide.stage == nil { steps.rise(at: -100) }
        func go(_ guide: FirstMinuteGuide, by seconds: Double) { steps.go(to: .init(guide, after: now, show, places, at: StepsPlaces.still, onStage: { $0 }), at: 0, by: seconds, home: .zero, unit: stage.unit) }
        if let passed {
            go(Self.guide(showing: card.replacingOccurrences(of: "-yes", with: ""), stage: size), by: 100)
            for _ in 0..<Int(passed * 60) { go(guide, by: 1 / 60) }
        } else { go(guide, by: 100) }
        steps.paint(&now, at: 0, motion: LivingCursorAssets.motion)
        if let window = guide.macWindows.first {
            sheet.settings(window, eyes: guide.minute.beat == .eyes, add: guide.world.asksWhichApps)
        }
        let stepDaylight = now.trio.daylight * (1 - 0.88 * steps.shade)
        return sheet.picture(now, soft: steps.soft, atLeast: steps.light.dark, shade: steps.shade, ZStack(alignment: .topLeading) {
            ShowSkyHoleView(layer: .daylightGround, stageSize: size, holeOpen: now.trio.holeOpen, daylight: stepDaylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            if let world = guide.world as? SampleFirstMinute, let somebody = world.somebody {
                if case .them(_, let size) = world.stands { cursor(of: somebody, size: size).environment(\.colorScheme, .dark) } else if world.stands == nil { cursor(of: somebody) }
            }
            StepsView(guide: guide, places: places, isStill: true, passed: passed ?? 10)
            ShowSkyHoleView(layer: .skyBehind, stageSize: size, holeOpen: now.trio.holeOpen, daylight: stepDaylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            ShowTrioView(trio: now.trio, stageSize: size, unit: stage.unit, isStill: true)
            ShowSkyHoleView(layer: .edgeInFront, stageSize: size, holeOpen: now.trio.holeOpen, daylight: stepDaylight, lampFactor: now.trio.lampFactor, alive: now.alive, isCalm: now.trio.isCalm)
            GuideView.placed(guide.pointer).environment(\.colorScheme, isDark ? .dark : .light)
        })
    }

    /// One moment of the film before the steps, over their desktop. `waited`: so long it has waited there for their click.
    static func film(at time: Double, waited: Double? = nil, isCalm: Bool = false, on size: CGSize, desk: CGImage? = nil, isDark: Bool = false, scale: CGFloat = 1) -> CGImage? {
        guard let sheet = Sheet(size, desk: desk, isDark: isDark, scale: scale) else { return nil }
        var now = ShowNow(sheet.show, at: time, on: sheet.stage, name: "Sam", isCalm: isCalm, motion: LivingCursorAssets.motion)
        now.waited = waited
        if now.hall != nil { sheet.light.hang(ShowDesks.pictures(sheet.show, stage: sheet.stage, wallpaper: desk, windows: [], isDark: isDark)) }
        let soft: LightOnNow
        let dark: Double
        let shade: Double
        if let spot = now.spotlight, spot.share > 0.002 {
            if let frame = spot.frame {
                var spotMotion = LightOnMotion(MacLook.current.rows(), isCalm: true)
                spotMotion.go(to: [LitThing(frame, corner: spot.corner)], by: 100)
                var current = spotMotion.now
                current.share = max(now.light.soft, spot.share)
                soft = current
                dark = now.light.dark
                shade = spot.share
                now.light.dark = max(0, 1 - (1 - dark) / max(1 - soft.share * shade * dark, 0.001))
            } else {
                (soft, dark, shade) = (LightOnNow(share: max(now.light.soft, spot.share)), 0, 0)
            }
        } else {
            (soft, dark, shade) = (LightOnNow(share: now.light.soft), 0, 0)
        }
        return sheet.picture(now, soft: soft, atLeast: dark, shade: shade, ZStack {
            ShowPicture(show: sheet.show, now: now, isStill: true)
            ShowCue(cue: sheet.show.cue, now: now, isCalm: isCalm)
            ShowButton(button: sheet.show.button, now: now) {}
        }.environment(\.macLook, .stage).environment(\.colorScheme, .dark))
    }

    /// A desktop to draw on: the one that is handed to it, or one that is made up.
    @MainActor private struct Sheet {
        let show: Show, light: ShowLight, stage: ShowStage, page: CGContext, all: CGRect, isDark: Bool, scale: CGFloat

        init?(_ size: CGSize, desk: CGImage?, isDark: Bool, scale: CGFloat, settings: CGRect? = nil) {
            func share(_ x: Double, _ y: Double, _ wide: Double, _ high: Double) -> CGRect { CGRect(x: x * size.width, y: y * size.height, width: wide * size.width, height: high * size.height) }
            let windows = [share(0.32, 0.19, 0.47, 0.55), share(0.07, 0.11, 0.32, 0.38), share(0.68, 0.47, 0.25, 0.38)]
            guard let file = Bundle.xdiveClient.file("show.json", in: "mac-look-app"), let data = try? Data(contentsOf: file), let show = try? JSONDecoder().decode(Show.self, from: data), ShowType.isHere,
                  let light = ShowLight(source: Bundle.xdiveApp.url(forResource: "ShowLight", withExtension: "metal")), let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let page = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
            (self.show, self.light, self.page, self.isDark, self.scale) = (show, light, page, isDark, scale)
            stage = ShowStage(size: size, pointer: CGPoint(x: size.width * 0.4, y: size.height * 0.42), windows: windows)
            all = CGRect(x: 0, y: 0, width: page.width, height: page.height)
            page.interpolationQuality = .high
            if let under = desk ?? paint(ShowOwnDesk(size: size, wallpaper: nil, windows: windows.filter { settings?.intersects($0) != true }.map { .init(frame: $0, app: "", icon: nil) }, isDark: isDark)) { page.draw(under, in: all) }
        }

        /// The title bar and the control the guide points to share the window's lit bounds.
        func settings(_ window: CGRect, eyes: Bool, add: Bool) {
            let pane = VStack(spacing: 0) {
                Text("System Settings").font(.headline).frame(height: 40)
                Divider()
                VStack(alignment: .leading, spacing: 12) {
                    Text(eyes ? "Screen & System Audio Recording" : add ? ControlPermission.overrideName : "Accessibility").font(.title3.bold())
                    VStack(alignment: .leading, spacing: 0) {
                        HStack {
                            Text(add ? "Choose Apps" : "xdive")
                            Spacer()
                            if !add { CanopySwitchTrack(isOn: false) }
                        }
                        .padding(.horizontal, 16).frame(height: 44)
                        if add {
                            Divider()
                            Text("No apps selected").foregroundStyle(.secondary).frame(maxWidth: .infinity).frame(height: 64)
                            Divider()
                            Image(systemName: "plus").padding(.horizontal, 16).frame(height: 36)
                        }
                    }
                    .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
                }
                .padding(.horizontal, 24).padding(.top, 16)
                Spacer()
            }
            .frame(width: window.width, height: window.height)
            .modifier(ShowWindowFrame(isDark: isDark, corner: LitThing.windowCorner))
            .environment(\.colorScheme, isDark ? .dark : .light)
            .offset(x: window.minX, y: window.minY)
            if let image = paint(pane) { page.draw(image, in: all) }
        }

        private func paint(_ view: some View) -> CGImage? {
            let painter = ImageRenderer(content: view.frame(width: stage.size.width, height: stage.size.height, alignment: .topLeading).environment(\.livingAvatarStatic, true))
            painter.scale = scale
            return painter.cgImage
        }

        /// What macOS's soft layer lets through of the light behind it: measured in 60 frames of a real screen (macOS 15.7), so that a file is
        /// as dark as what somebody sees.
        private static let keeps = 0.53

        /// The softness, the light, and on top of both whoever is there.
        func picture(_ now: ShowNow, soft: LightOnNow, atLeast dark: Double, shade: Double, _ top: some View) -> CGImage? {
            if soft.share > 0, let softly = page.makeImage().flatMap({ soft.over($0, area: CGRect(origin: .zero, size: stage.size), isDark: isDark, atLeast: dark, shade: shade, keeps: Self.keeps) }) { page.draw(softly, in: all) }
            if let lit = page.makeImage().flatMap({ light.picture(now, over: $0, scale: scale) }) { page.draw(lit, in: all) }
            if let top = paint(top) { page.draw(top, in: all) }
            return page.makeImage()
        }
    }

    /// Whoever is here, as the app's own cursors draw them: over everything else.
    static func cursor(of somebody: AIHere, size: CGFloat = 1) -> some View {
        CursorWithCard(pointer: CursorPointer(colour: tint(of: somebody)), card: card(of: somebody, size: size), size: size).offset(x: somebody.at.minX, y: somebody.at.minY)
    }
    /// The logo beside a face says which app an AI is in. A friend has none.
    static func card(of somebody: AIHere, size: CGFloat = 1) -> CursorCard<ActorIdentityStack> {
        let look: CursorLook = MacLook.current.rows(), card = look.sized(size).card
        let face = ActorIdentityStack(actorId: somebody.name, size: card.face, provider: somebody.app == nil ? nil : "claude", cutOut: FaceCutOut(card.figure, status: .working, look: .current))
        return CursorCard(name: somebody.name, says: somebody.says, open: true, faceWidth: face.totalWidth, light: tint(of: somebody)) { face }
    }
    static func cardSize(of somebody: AIHere) -> CGSize {
        let look: CursorLook = MacLook.current.rows(), drawn = card(of: somebody), most = look.card.maxWidth
        let high = NSHostingView(rootView: drawn.frame(width: most, alignment: .leading).fixedSize()).fittingSize.height
        return CGSize(width: min(NSHostingView(rootView: drawn.fixedSize()).fittingSize.width, most), height: high)
    }
    private static func tint(of somebody: AIHere) -> Color {
        let minute: FirstMinuteLook = MacLook.current.rows()
        return Color(hex: somebody.colour ?? minute.tints["claude-code"] ?? "")
    }

    /// Lets it fly until it stands. How long that took.
    @discardableResult static func arrive(_ guide: FirstMinuteGuide, from start: Double = 0) -> Double {
        var now = start
        guide.look(now: now)
        while guide.pointer.fly(by: 1 / 60, now: now), now - start < 10 { now += 1 / 60 }
        return now
    }
}

extension GuideView {
    /// Where it stands on a picture of the whole screen.
    static func placed(_ guide: GuideCursor) -> some View {
        let tip = tip(onLeft: guide.onLeft)
        return GuideView(guide: guide).offset(x: guide.glide.current.x - tip.x, y: guide.glide.current.y - tip.y)
    }
}
