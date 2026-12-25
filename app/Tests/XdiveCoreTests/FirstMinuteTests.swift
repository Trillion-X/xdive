import Testing
@testable import XdiveCore

/// What is asked, and when. Nobody is asked for what is there already, and nobody is asked twice.
@Suite struct FirstMinuteTests {
    typealias Facts = FirstMinute.Facts

    /// Goes through all of it: each beat happens, and `then` says what is true after it.
    private func walk(_ minute: FirstMinute, _ facts: Facts, then: (FirstMinute.Beat, inout Facts) -> Void = { _, _ in }) -> [FirstMinute.Beat] {
        var (minute, facts, beats) = (minute, facts, [FirstMinute.Beat]())
        while let beat = minute.beat, beats.count < 20 {
            beats.append(beat)
            then(beat, &facts)
            minute.look(facts)
            minute.goOn(from: beat, facts)
        }
        return beats
    }

    private func allows(_ beat: FirstMinute.Beat, _ facts: inout Facts) {
        switch beat {
        case .call: facts.somebodyIsHere = true
        case .hands: facts.hands = true
        case .eyes: (facts.agreed, facts.eyes) = (true, true)
        case .ears: facts.ears = true
        case .ready: facts.wantsRound = true
        default: break
        }
    }

    @Test func aNewPersonMeetsTheirAIsBeforeAnythingIsAskedOfThem() {
        let facts = Facts(somebodyIsHere: true, hasVoices: true)
        #expect(walk(FirstMinute(facts), facts, then: allows) == [.hello, .hi, .hands, .eyes, .ears, .voice, .you, .ready, .circle, .room, .bye])
    }

    @Test func whoWantsNoRoundIsDoneWhenTheLightsAreUp() {
        let all = Facts(somebodyIsHere: true, agreed: true, hands: true, eyes: true, ears: true)
        #expect(walk(FirstMinute(all), all) == [.hello, .hi, .you, .ready, .bye])
    }

    @Test func theirVoiceIsTriedBeforeItGoesOn() {
        var facts = Facts(somebodyIsHere: true), minute = FirstMinute(saved: "ears", facts)
        (facts.ears, facts.isTrying) = (true, true)
        minute.look(facts)
        #expect(minute.beat == .ears)
        facts.isTrying = false
        minute.look(facts)
        #expect(minute.beat == .you)
    }

    @Test func whenNobodyIsAtWorkOneIsCalledAndThenGreeted() {
        #expect(walk(FirstMinute(Facts()), Facts(), then: allows).prefix(3) == [.hello, .call, .hi])
        // Nobody comes: it goes on without them.
        #expect(walk(FirstMinute(Facts()), Facts()).prefix(3) == [.hello, .call, .hands])
    }

    @Test func whatIsAllowedAlreadyIsNotAsked() {
        let all = Facts(somebodyIsHere: true, agreed: true, hands: true, eyes: true, ears: true)
        #expect(walk(FirstMinute(all), all, then: allows) == [.hello, .hi, .you, .ready, .circle, .room, .bye])
        // The Mac allows it, but nobody was told yet who gets the pictures.
        var facts = all
        facts.agreed = false
        #expect(walk(FirstMinute(facts), facts, then: allows) == [.hello, .hi, .eyes, .you, .ready, .circle, .room, .bye])
    }

    @Test func laterLeavesOutWhatNeedsIt() {
        let nothing = Facts(somebodyIsHere: true)
        #expect(walk(FirstMinute(nothing), nothing) == [.hello, .hi, .hands, .eyes, .ears, .you, .ready, .bye])
        let noHands = Facts(somebodyIsHere: true, agreed: true, eyes: true, ears: true)
        let round = walk(FirstMinute(noHands), noHands) { beat, facts in if beat == .ready { facts.wantsRound = true } }
        #expect(round == [.hello, .hi, .hands, .you, .ready, .bye], "nothing to circle and nobody to see without hands")
    }

    @Test func afterMacOSClosedItItGoesOnWhereItWas() {
        #expect(FirstMinute(saved: "eyes", Facts(agreed: true, hands: true)).beat == .eyes)
        #expect(FirstMinute(saved: "eyes", Facts(agreed: true, hands: true, eyes: true)).beat == .ears)
        // A word of an older version, or none: from the start.
        #expect(FirstMinute(saved: "permissions", Facts()).beat == .hello)
    }

    @Test func aBeatThatIsOverNeverComesBack() {
        var minute = FirstMinute(Facts(somebodyIsHere: true))
        minute.goOn(from: .hello, Facts(somebodyIsHere: true))
        #expect(minute.beat == .hi)
        // They finished and went before the person clicked: nobody is called now, it goes on.
        minute.look(Facts())
        #expect(minute.beat == .hands)
        // A click that came too late does nothing.
        minute.goOn(from: .hello, Facts())
        #expect(minute.beat == .hands)
    }

    @Test func itEnds() {
        var minute = FirstMinute(saved: "bye", Facts())
        minute.goOn(from: .bye, Facts())
        #expect(minute.beat == nil)
        minute.look(Facts(somebodyIsHere: true))
        #expect(minute.beat == nil)
    }
}
