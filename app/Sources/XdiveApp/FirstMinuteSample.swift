import CoreGraphics
import XdiveCore

/// A made-up computer, for pictures of the first minute and for its tests.
@MainActor final class SampleFirstMinute: FirstMinuteWorld {
    var facts = FirstMinute.Facts()
    var person = "Sam"
    var sent = Disclosure.text(capture: .screen, targetApp: nil, goesTo: [:])
    var here: [AIApp] = []
    /// Why an app does not let it in, by its id.
    var troubles: [String: String] = [:]
    var somebody: AIHere?
    var chats: (apps: [String], knowMe: Bool) = (["Claude Code", "Codex"], true)
    var voiceToCome = 176_000_000
    var isWriting = false, hasCircled = false, isInRoom = false
    var opensAtLogin = false { didSet { did.append(opensAtLogin ? "open at login" : "don't open at login") } }
    var macSwitch: CGRect?
    var keysToTalk = Shortcut.modifierOnly([.control, .option]).keyCaps, keysToTheRoom = StepBack.keys.keyCaps
    var icon: CGRect? = CGRect(x: 1180, y: 5, width: 30, height: 24)
    var popover: CGRect?
    var screens = [CGRect(x: 0, y: 37, width: 1470, height: 860)]
    /// What it was asked to do, in order.
    private(set) var did: [String] = []

    init(apps: Int = 3) {
        here = Array(HarnessCatalog.loadOrDefault().filter { HarnessMCPInstaller.spec(for: $0.id) != nil }.map(AIApp.init).prefix(apps))
    }

    func apps() -> [AIApp] { here }
    func join(_ app: AIApp) async -> String? {
        did.append("join \(app.id)")
        return troubles[app.id]
    }
    func copyTheCall() { did.append("copy") }
    func bringTheVoice() { did.append("voice") }
    func agree() {
        did.append("agree")
        facts.agreed = true
    }
    func ask(for beat: FirstMinute.Beat) { did.append("ask \(beat)") }
    func remember(_ beat: FirstMinute.Beat?) { did.append("remember \(beat?.rawValue ?? "nothing")") }

    /// The guide as it stands when this card shows.
    static func guide(showing card: String, apps: Int = 3) -> FirstMinuteGuide {
        let beat = String(card.prefix { $0 != "-" }), then = card.dropFirst(beat.count + 1)
        let world = SampleFirstMinute(apps: then == "ready" ? 0 : apps)
        if then == "anew" { world.chats = (["Claude Desktop"], false) }
        if ["circle", "room", "bye"].contains(beat) { world.facts = .init(agreed: true, hands: true, eyes: true, ears: true) }
        if beat == "hi" {
            world.somebody = AIHere(name: "Juno", app: "Claude Code", says: "Hi Sam! Nice to see you.", at: CGRect(x: 420, y: 330, width: 190, height: 60))
            world.facts.somebodyIsHere = true
        }
        let guide = FirstMinuteGuide(world: world, saved: beat)
        guide.begin(now: 0)
        arrive(guide)
        switch then {
        case "on":
            world.macSwitch = CGRect(x: 900, y: 300, width: 38, height: 22)
            guide.press()
        case "done":
            world.hasCircled = true
            guide.said(to: "Juno")
            guide.look(now: 0)
        default: break
        }
        arrive(guide)
        return guide
    }

    /// Lets it fly until it stands. How long that took.
    @discardableResult static func arrive(_ guide: FirstMinuteGuide, from start: Double = 0) -> Double {
        var now = start
        while guide.fly(by: 1 / 60, now: now), now - start < 10 { now += 1 / 60 }
        return now
    }
}
