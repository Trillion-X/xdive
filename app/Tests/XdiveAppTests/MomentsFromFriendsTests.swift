import AppKit
import SwiftUI
import Testing
import MomentMaker
@testable import XdiveApp
@testable import XdiveClient
@testable import XdiveCore

/// What a person sees and does when a moment goes to a friend or comes from one. The service is made up; its own rules have
/// their own tests. No panel here ever reaches a display.
@Suite(.serialized) @MainActor struct MomentsFromFriendsTests {
    private func app() -> MadeUpApp {
        let app = MadeUpApp()
        app.moments.friends.panel.show = { _ in }
        app.moments.friends.panel.screen = { MomentsOnTheRealPageTests.nowhere() }
        app.moments.friends.panel.typing = { nil }
        return app
    }

    private func card(_ from: String = "r/juno", by: String = "Juno", words: String = "Paper planes fly past.", covers: [String] = ["Draws over the screen"], shown: Int = 1, longer: [[String: Any]]? = nil) -> [String: Any] {
        let longer = longer ?? [["id": "always", "words": "Always from \(by)"]]
        let choices: [[String: Any]] = [["id": "once", "words": "Play", "main": true]] + longer + [["id": "no", "words": "Not now", "no": true]]
        return ["from": from, "name": by, "by": by, "words": words, "shown": shown, "covers": covers.map { ["words": $0] }, "choices": choices]
    }

    private var eight: [[String: Any]] { (0..<8).map { ["id": "m\($0)", "name": "Moment \($0)", "words": "A moment.", "do": [["text": "Hi"]]] } }

    private func from(_ id: String = "r/juno", _ name: String = "Juno") -> [String: Any] {
        ["id": id, "name": name, "by": name, "stop": "Stop", "stop_all": "Stop everything from \(name)"]
    }

    @Test func nothingPlaysBeforeTheYesAndTheYesIsForWhatWasShown() async {
        let app = app()
        defer { app.forget() }
        let friends = app.moments.friends
        app.moments.hear("moment:card", card())
        #expect(friends.cards.map(\.by) == ["Juno"] && app.stagesMade == 0 && app.sounds.held.isEmpty, "not even a stage is made")
        #expect(friends.panel.panel != nil && friends.panel.panel?.canBecomeKey == false, "it never takes the keys")
        // More of theirs came: the same card, new.
        app.moments.hear("moment:card", card(words: "Juno sent you 20", shown: 7))
        #expect(friends.cards.count == 1)
        friends.answer(friends.cards[0], friends.cards[0].choices[0])
        #expect(friends.cards.isEmpty && friends.panel.panel == nil)
        #expect(await app.until { app.heard("moment:answer").count == 1 })
        let said = app.heard("moment:answer")[0]
        #expect(said["from"] as? String == "r/juno" && said["shown"] as? Int == 7 && said["choice"] as? String == "once")
    }

    @Test func whilePlayingTheNameAndTheStopAreThere() async {
        let app = app()
        defer { app.forget() }
        let friends = app.moments.friends
        // Typing holds back a surprise, but not what was just said yes to.
        app.busy.hands = { (5, .infinity) }
        app.play("one", on: "sent", ["from": from(), "pressed": true, "pieces": ["picture:from-1-dog": "/nowhere/dog.png"], "data": ["pictures": ["from-1-dog": ["own": true]]]])
        app.play("two", ["from": from("r/sam", "Sam")])
        app.play("mine")
        #expect(app.stage.plays.map { ($0.with["facts"] as? [String: Any])?.count } == [0, 0, 1], "a friend's moment knows nothing of this computer")
        #expect(friends.playing.map(\.by) == ["Juno", "Sam"])
        #expect(app.stage.asked == ["learn", "play one", "play two", "play mine"])
        #expect(app.stage.learned.map { $0["pictures"]?.keys.sorted() } == [["from-1-dog"]])
        #expect(app.moments.own.isEmpty, "a friend's picture is never one of the person's own")
        friends.stopEverything(from: "r/juno")
        #expect(app.stage.asked.last == "stop one", "at once, before the service hears of it")
        #expect(friends.playing.map(\.by) == ["Sam"] && app.moments.running.map(\.key) == ["two", "mine"])
        #expect(await app.until { app.heard("moment:stop-from").count == 1 })
        #expect(app.moments.stops(escape(50)))
        #expect(app.stage.asked.last == "stop" && friends.playing.isEmpty && friends.panel.panel == nil)
    }

    /// A look that was still to come once read what was gone, and that ended the whole program.
    @Test func aLookAfterEverythingWentAwayDoesNothing() async {
        weak var gone: Moments?
        do {
            let app = app()
            defer { app.forget() }
            gone = app.moments
            app.moments.friends.meet([RoomVideoSender()])
        }
        // The first look comes after 300 ms.
        try? await Task.sleep(for: .milliseconds(450))
        #expect(gone == nil)
    }

    /// Or whoever is in a room already would be greeted as if they had just come, each time somebody goes into one.
    @Test func inNoRoomIsAnotherThingThanAloneInOne() async {
        let app = app()
        defer { app.forget() }
        let friends = app.moments.friends
        var isIn = false
        friends.isIn = { _ in isIn }
        friends.here = { _ in [] }
        friends.meet([RoomVideoSender()])
        let last = { app.heard("moment:people").last?["people"] }
        friends.tellWhoIsHere()
        #expect(await app.until { last() is NSNull })
        isIn = true
        friends.tellWhoIsHere(again: false)
        #expect(await app.until { (last() as? [Any])?.isEmpty == true })
        friends.here = { _ in [.init(id: "juno", name: "Juno", key: "k", may: true)] }
        friends.tellWhoIsHere(again: false)
        #expect(await app.until { (last() as? [Any])?.count == 1 })
        let told = app.heard("moment:people").count
        friends.tellWhoIsHere(again: false)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(app.heard("moment:people").count == told, "The same people are told once.")
    }

    /// A game waits while somebody who doesn't play watches the person's own room. Whoever is only in the room they visit sees nothing of it.
    @Test func whoSeesWhatThePersonSharesIsTold() async {
        let app = app()
        defer { app.forget() }
        let own = RoomVideoSender(), visited = RoomVideoSender(), friends = app.moments.friends
        friends.isIn = { _ in true }
        friends.here = { $0 === own ? [.init(id: "juno", name: "Juno", key: "k", may: true)] : [.init(id: "pax", name: "Pax", key: "p", may: false)] }
        friends.meet([own, visited])
        friends.tellWhoIsHere()
        #expect(await app.until { !app.heard("moment:people").isEmpty })
        let people = app.heard("moment:people").last?["people"] as? [[String: Any]] ?? []
        #expect(people.map { $0["name"] as? String } == ["Juno", "Pax"] && people.map { $0["watches"] as? Bool } == [true, false])
    }

    @Test func theSenderHearsItWhereTheyPressedSend() async throws {
        let app = app()
        defer { app.forget() }
        app.answer = { question in
            switch question["op"] as? String {
            case "moments_people": ["people": [["id": "r/juno", "name": "Juno", "says": "Juno is asked first"], ["id": "r/sam", "name": "Sam", "says": "Sam is asked first"]]]
            case "moments_send": ["id": "m-\(app.heard("moments_send").count)", "to": ["r/juno"]]
            default: [:]
            }
        }
        let moments = app.moments!
        let planes = MomentItem(moment: MomentValue(any: ["id": "planes", "name": "Planes", "words": "Planes.", "do": [["text": "Hi"]]]))
        moments.friends.send(planes)
        #expect(await app.until { moments.maker.card?.friends?.count == 3 })
        let card = try #require(moments.maker.card)
        #expect(moments.makerOpen && card.friends?.last?.name == "Everybody here")
        card.send(to: try #require(card.friends?.first))
        try #require(await app.until { app.heard("moments_send").count == 1 })
        #expect(app.heard("moments_send")[0]["to"] as? [String] == ["r/juno"])
        await app.quiet()
        for (word, words) in [("playing", "Playing for Juno"), ("stopped", "Stopped")] {
            #expect(moments.friends.sent.count == 1)
            moments.hear("moment:answer", ["id": "m-1", "to": "r/juno", "name": "Juno", "answer": word, "words": words, "last": word == "stopped"])
            #expect(card.answers["r/juno"] == MomentAnswer(words, plays: word == "playing"))
        }
        #expect(moments.friends.sent.isEmpty, "nothing comes after the last answer")
        moments.hear("moment:answer", ["id": "somebody-elses", "answer": "playing", "words": "Playing for you"])
        #expect(card.answers.count == 1 && app.notes.isEmpty)
        // The menu is closed: one line, and only for the one who sent it.
        card.send(to: try #require(card.friends?.first))
        #expect(await app.until { !moments.friends.sent.isEmpty })
        moments.makerOpen = false
        moments.hear("moment:answer", ["id": "m-2", "to": "r/juno", "answer": "not-now", "words": "Not now", "last": true])
        #expect(app.notes == ["Not now"])
    }

    /// The looks after a change end after a few seconds. A connection that is checked later still counts.
    @Test func whoSendsOneIsKnownBeforeItIsHeard() async {
        let app = app()
        defer { app.forget() }
        let room = RoomVideoSender(), friends = app.moments.friends
        friends.here = { _ in [] }
        friends.meet([room])
        #expect(await app.until { app.heard("moment:people").count == 1 })
        friends.here = { _ in [.init(id: "juno", name: "Juno", key: "k", may: true)] }
        room.onMoment?("r", "juno", ["type": "moment", "say": "ask", "id": "m1"])
        #expect(await app.until(1) { app.heard("moment:heard").count == 1 })
        #expect(app.ops.suffix(2) == ["moment:people", "moment:heard"])
        #expect((app.heard("moment:people").last?["people"] as? [[String: Any]])?.first?["name"] as? String == "Juno")
    }

    @Test func sendOneBackOpensTheWheelWithTheFriend() async {
        let app = app()
        defer { app.forget() }
        let moments = app.moments!
        moments.hear("moment:back", ["from": "r/juno", "name": "Juno", "words": "Send one back", "rows": eight, "ms": 150])
        #expect(moments.friends.back?.name == "Juno")
        #expect(await app.until { moments.friends.back == nil }, "it goes by itself")
        moments.hear("moment:back", ["from": "r/juno", "name": "Juno", "words": "Send one back", "rows": eight, "ms": 8000])
        app.numbers = nil
        moments.friends.sendOneBack()
        #expect(moments.wheel.friend?.name == "Juno" && moments.wheel.model?.items.count == 8 && app.numbers == nil)
        #expect(moments.wheel.panel?.ignoresMouseEvents == false)
        let start = NSEvent.mouseLocation
        moments.wheel.pointer = { CGPoint(x: start.x, y: start.y + 300) }
        moments.wheel.letGo()
        #expect(await app.until { app.heard("moments_send").count == 1 })
        #expect(app.heard("moments_send")[0]["to"] as? [String] == ["r/juno"] && app.heard("moments_play").isEmpty)
        // Escape closes it.
        moments.hear("moment:back", ["from": "r/juno", "name": "Juno", "words": "Send one back", "rows": eight, "ms": 8000])
        moments.friends.sendOneBack()
        #expect(moments.stops(escape(80)) && moments.wheel.panel == nil)
    }

    @Test func theCardGoesWhereNobodyWrites() {
        let screen = CGRect(x: 0, y: 0, width: 1440, height: 900), size = CGSize(width: 380, height: 220)
        let icon = CGRect(x: 1000, y: 900, width: 30, height: 24)
        func spot(_ typing: CGRect?) -> Int { FriendPanel.spot(for: size, on: screen, icon: icon, typing: typing) }
        #expect(spot(nil) == 0)
        #expect(spot(CGRect(x: 1000, y: 800, width: 400, height: 30)) == 1)
        #expect(spot(CGRect(x: 0, y: 840, width: 1440, height: 40)) == 2)
        #expect(spot(screen) == 0)
        // Under xDive's icon, clear of the Mac's own notifications. The card of somebody who joins hangs below it.
        let card = FriendPanel.place(0, size, screen, icon: icon)
        #expect(card.maxX <= screen.maxX - 376 && card.maxY == screen.maxY)
        let joined = RoomMessageToastController.place(CGSize(width: 368, height: 128), icon: icon, on: RoomMessageToastController.room(on: screen, below: card))
        #expect(joined.maxY == card.minY)
        #expect(RoomMessageToastController.room(on: screen, below: nil) == screen)
        // The score of a game hangs in the middle of the top: what stops the game leaves it to be read, also on a small screen.
        for wide in [1280.0, 1440, 1728, 2560] {
            let screen = CGRect(x: 0, y: 0, width: wide, height: 860), bar = CGSize(width: 398, height: 84)
            for icon in [nil, CGRect(x: wide / 2, y: 870, width: 24, height: 24), CGRect(x: wide - 60, y: 870, width: 24, height: 24)] {
                let place = FriendPanel.place(0, bar, screen, icon: icon, game: true)
                #expect(place.minX + FriendPanel.shade >= wide * 2 / 3 && place.maxX <= wide && place.maxY == screen.maxY, "\(wide): \(place)")
            }
        }
    }

    // MARK: Looking at it

    @Test(arguments: [false, true]) func picturesOfEveryState(_ dark: Bool) async throws {
        guard let folder = ProcessInfo.processInfo.environment["XDIVE_WORLD_PICTURES"] else { return }
        let look = dark ? "dark" : "light"
        let forHowLong: [[String: Any]] = [["id": "ten-minutes", "words": "10 minutes"], ["id": "one-hour", "words": "1 hour"], ["id": "today", "words": "Today"]]
        let states: [(String, (Moments) -> Void)] = [
            ("1-asks-small", { $0.hear("moment:card", self.card()) }),
            ("2-asks-sound", { $0.hear("moment:card", self.card(words: "A high five, with a clap.", covers: ["Draws over the screen", "Plays a sound"])) }),
            ("3-asks-whole-screen", { $0.hear("moment:card", self.card(by: "Juno’s Nova", words: "The whole screen turns into a disco for 20 seconds.", covers: ["Takes the whole screen", "Plays a sound"], longer: forHowLong)) }),
            ("4-asks-twenty", { $0.hear("moment:card", self.card(words: "Juno sent you 20")) }),
            ("5-plays", { $0.hear("moment:play", ["run_key": "k", "row": ["id": "a", "do": []], "event": ["on": "tap"], "from": self.from()]) }),
            ("6-plays-and-another-asks", {
                $0.hear("moment:play", ["run_key": "k", "row": ["id": "a", "do": []], "event": ["on": "tap"], "from": self.from()])
                $0.hear("moment:card", self.card("r/sam", by: "Sam", words: "A paper plane with a note."))
            }),
            ("7-send-one-back", { $0.hear("moment:back", ["from": "r/juno", "name": "Juno", "words": "Send one back", "rows": eight, "ms": 8000]) }),
        ]
        for (name, make) in states {
            let app = app()
            defer { app.forget() }
            make(app.moments)
            try await draw(FriendCards(friends: app.moments.friends), dark: dark, to: "\(folder)/friends-\(name)-\(look).png")
        }
        // The faces in the maker: somebody there, with answers, and nobody.
        for (name, people) in [("8-choosing", ["Juno", "Sam", "Maya"]), ("9-nobody", [])] {
            let app = app()
            defer { app.forget() }
            app.answer = { question in
                question["op"] as? String == "moments_people" ? ["people": people.map { ["id": "r/\($0)", "name": $0, "says": "\($0) is asked first"] }] : ["id": "m-\(question["to"] ?? "")"]
            }
            let moments = app.moments!
            let row = try #require((Moments.rows["moments"] as? [String: Any])?["high-five"])
            moments.makerOpen = true
            moments.maker.send(MomentItem(moment: MomentValue(any: row)))
            #expect(await app.until { moments.maker.card?.friends != nil })
            for (friend, answer) in zip(people, [MomentAnswer("Playing for Juno", plays: true), MomentAnswer("Sam is busy, it waits"), MomentAnswer("Not now")]) { moments.maker.card?.heard("r/\(friend)", answer) }
            try await draw(MomentMakerPanel(model: moments.maker, size: CGSize(width: 548, height: 620)).background(Color(nsColor: .windowBackgroundColor)), dark: dark, to: "\(folder)/friends-\(name)-\(look).png")
        }
    }

    private func draw(_ view: some View, dark: Bool, to file: String) async throws {
        let scale: CGFloat = 2
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light)
            .background(LinearGradient(colors: dark ? [.indigo, .black] : [.cyan.opacity(0.5), .orange.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing)))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let size = host.fittingSize
        let window = NSWindow(contentRect: CGRect(origin: MomentsOnTheRealPageTests.nowhere().origin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        try await Task.sleep(for: .milliseconds(700))
        host.layoutSubtreeIfNeeded()
        let bits = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        bits.size = size
        host.cacheDisplay(in: host.bounds, to: bits)
        try #require(bits.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: file))
        window.close()
    }
}
