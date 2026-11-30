import XCTest
@testable import MuteSightCore

final class AdBreakTrackerTests: XCTestCase {
    func v(_ label: JudgeVerdict.Label, _ t: Double, conf: Double = 0.8, cues: JudgeVerdict.Cues = .init()) -> JudgeVerdict {
        JudgeVerdict(label: label, confidence: conf, clues: label.rawValue, time: t, cues: cues)
    }

    /// Feeds verdicts every `step` seconds from `start` and returns the last output.
    @discardableResult
    func feed(_ tracker: inout AdBreakTracker, _ labels: [JudgeVerdict.Label], start: Double, step: Double = 2,
              conf: Double = 0.8) -> AdBreakTracker.Output {
        var out: AdBreakTracker.Output!
        for (i, l) in labels.enumerated() { out = tracker.add(v(l, start + Double(i) * step, conf: conf)) }
        return out
    }

    func testOneOddFrameDoesNotFlipEitherWay() {
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 10), start: 0)
        XCTAssertEqual(t.phase, .program)
        var out = feed(&t, [.ad], start: 20)
        XCTAssertEqual(out.phase, .program, "one ad-looking frame during the show")
        out = feed(&t, Array(repeating: .program, count: 3), start: 22)
        XCTAssertEqual(out.phase, .program)

        // Now a real break, with one show-like frame in the middle (the swimming scene).
        feed(&t, Array(repeating: .ad, count: 10), start: 60)
        XCTAssertEqual(t.phase, .adBreak)
        out = feed(&t, [.program], start: 80)
        XCTAssertEqual(out.phase, .adBreak, "one program-looking frame inside the ad")
        out = feed(&t, [.ad, .ad], start: 82)
        XCTAssertEqual(out.phase, .adBreak)
    }

    func testWarmUpNeedsTwoConfidentAdVerdicts() {
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        var out = t.add(v(.ad, 10, conf: 0.95, cues: .init(brandLogo: true, smallPrint: true)))
        XCTAssertEqual(out.phase, .program, "even a strong single frame waits for a second one")
        out = t.add(v(.ad, 12))
        XCTAssertEqual(out.phase, .adBreak)
        XCTAssertEqual(out.breakElapsed ?? -1, 0, accuracy: 1e-9)
        // Weak ad guesses don't start a break.
        var u = AdBreakTracker()
        feed(&u, Array(repeating: .program, count: 5), start: 0)
        feed(&u, [.ad, .ad, .ad], start: 10, conf: 0.4)
        XCTAssertEqual(u.phase, .program)
    }

    func testCooldownNeedsARunOfProgramVerdicts() {
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        feed(&t, Array(repeating: .ad, count: 30), start: 10)  // a 60 s break
        XCTAssertEqual(t.phase, .adBreak)
        var out = feed(&t, [.program, .program], start: 70)
        XCTAssertEqual(out.phase, .adBreak, "two program frames are not enough without a scorebug")
        out = feed(&t, [.program], start: 74)
        XCTAssertEqual(out.phase, .program)
        XCTAssertTrue(out.reason.hasPrefix("Program back after"))
    }

    func testScorebugMatchShortensTheCooldown() {
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        feed(&t, Array(repeating: .ad, count: 30), start: 10)
        t.add(v(.program, 70, cues: .init(scorebug: true)))
        let out = t.add(v(.program, 72, cues: .init(scorebug: true)))
        XCTAssertEqual(out.phase, .program)
    }

    func testTimingPrior() {
        // Under 30 s into a break, ending it takes one more program verdict.
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        feed(&t, [.ad, .ad, .ad, .ad], start: 10)        // break starts at 12 s
        var out = feed(&t, [.program, .program, .program], start: 18)
        XCTAssertEqual(out.phase, .adBreak, "too early to end")
        out = feed(&t, [.program], start: 24)
        XCTAssertEqual(out.phase, .program)

        // Long breaks get flagged, and ending one gets easier.
        var u = AdBreakTracker()
        feed(&u, Array(repeating: .program, count: 5), start: 0)
        out = feed(&u, Array(repeating: .ad, count: 130), start: 10)  // 260 s
        XCTAssertTrue(out.reason.contains("long break?"))
        feed(&u, [.program], start: 270)
        out = feed(&u, [.program], start: 272)
        XCTAssertEqual(out.phase, .program, "past the typical length, two program frames end it")
    }

    func testReentryRightAfterABreakNeedsMore() {
        var t = AdBreakTracker()
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        feed(&t, Array(repeating: .ad, count: 30), start: 10)
        feed(&t, Array(repeating: .program, count: 3), start: 70)
        XCTAssertEqual(t.phase, .program)
        let out = feed(&t, [.ad, .ad], start: 80)
        XCTAssertEqual(out.phase, .program, "two ad frames right after a break aren't enough")
        XCTAssertEqual(feed(&t, [.ad], start: 84).phase, .adBreak)
    }

    func testLearnsTypicalBreakLength() {
        var t = AdBreakTracker()
        t.programIdentity = "college football"
        feed(&t, Array(repeating: .program, count: 5), start: 0)
        feed(&t, Array(repeating: .ad, count: 45), start: 10)   // ~90 s
        feed(&t, Array(repeating: .program, count: 3), start: 100)
        XCTAssertEqual(t.typicalBreak, 90, accuracy: 4)
    }

    func testParsesRichJSONAnswer() {
        let reply = #"AD {"label": "ad", "confidence": 85, "scorebug": "n", "network_bug": "n", "brand_logo": "y", "small_print_or_url_or_phone": "y", "program_hint": "", "clues": "Allstate logo and fine print"}"#
        let v = JudgeVerdict.parse(reply, time: 3)
        XCTAssertEqual(v?.label, .ad)
        XCTAssertEqual(v?.confidence ?? 0, 0.85, accuracy: 1e-9)
        XCTAssertEqual(v?.cues.brandLogo, true)
        XCTAssertEqual(v?.cues.smallPrint, true)
        XCTAssertEqual(v?.cues.scorebug, false)
        XCTAssertNil(v?.cues.programHint)
        XCTAssertEqual(v?.clues, "Allstate logo and fine print")
        let p = JudgeVerdict.parse(#"PROGRAM {"label":"program","confidence":90,"scorebug":"y","network_bug":"y","brand_logo":"n","small_print_or_url_or_phone":"n","program_hint":"college football ESPN2","clues":"score bar"}"#, time: 0)
        XCTAssertEqual(p?.cues.programHint, "college football ESPN2")
        XCTAssertEqual(p?.cues.scorebug, true)
    }
}

final class ProgramCardTests: XCTestCase {
    func v(_ label: JudgeVerdict.Label, _ t: Double, conf: Double = 0.8) -> JudgeVerdict {
        JudgeVerdict(label: label, confidence: conf, clues: label.rawValue, time: t)
    }

    func testParsesAndVotes() {
        let a = ProgramCard.parseIdentify("Title: Saturday Night Live\nKind: sketch comedy\nService: Peacock\nLive: no, on-demand\nLook: studio stage, live audience")
        XCTAssertEqual(a?.title, "Saturday Night Live")
        XCTAssertEqual(a?.kind, .sketchComedy)
        XCTAssertEqual(a?.service, "Peacock")
        XCTAssertEqual(a?.modelSaysLive, false)
        XCTAssertEqual(a?.mode, .onDemand)
        XCTAssertNil(ProgramCard.parseIdentify("Title: unknown\nKind: other"))
        let b = ProgramCard.parseIdentify("**Title:** College football: South Carolina vs Clemson\nKind: live sports\nService: ESPN2\nLive: yes\nLook: scorebug at the bottom")
        XCTAssertEqual(b?.kind, .liveSports)
        XCTAssertEqual(b?.mode, .live)
        let c = ProgramCard(title: "saturday night live", kind: .sketchComedy)
        XCTAssertEqual(ProgramCard.vote([a!, b!, c])?.title, "Saturday Night Live")
    }

    func testPromptContextByKind() {
        var snl = ProgramCard(title: "SNL", kind: .sketchComedy, service: "Peacock")
        let p = snl.promptContext(audio: ["laughter", "applause"])
        XCTAssertTrue(p.contains("parody commercials"))
        XCTAssertTrue(p.contains("ad counter or 'Ad' label"))
        XCTAssertTrue(p.contains("Audio: laughter, applause."))
        snl.modeOverride = .live
        XCTAssertEqual(snl.mode, .live)
        let game = ProgramCard(title: "Clemson vs South Carolina", kind: .liveSports, service: "ESPN2")
        XCTAssertTrue(game.promptContext().contains("lean AD"))
        XCTAssertFalse(game.promptContext().contains("parody"))
    }

    func testOnDemandOnlyTheCounterStartsABreak() {
        var t = AdBreakTracker()
        t.card = ProgramCard(title: "SNL", kind: .sketchComedy, service: "Peacock")
        for i in 0..<5 { t.add(v(.program, Double(i) * 2)) }
        // A parody commercial: the model says AD several times, but there's no counter.
        var out: AdBreakTracker.Output!
        for i in 0..<6 { out = t.add(v(.ad, 10 + Double(i) * 2, conf: 0.9)) }
        XCTAssertEqual(out.phase, .program)
        XCTAssertTrue(out.reason.contains("no ad counter"))
        // A real break: the service's counter.
        out = t.addCounter("Ad 0:30", remainingSeconds: 30, at: 30)
        XCTAssertEqual(out.phase, .adBreak)
        // Program-looking frames inside the countdown don't end it.
        for i in 0..<4 { out = t.add(v(.program, 32 + Double(i) * 2)) }
        XCTAssertEqual(out.phase, .adBreak)
        // Counter gone and the countdown over: back to the program.
        out = t.output(at: 63)
        XCTAssertEqual(out.phase, .program)
    }

    func testLiveNonSportsNeedsThreeAdAnswers() {
        var t = AdBreakTracker()
        t.card = ProgramCard(title: "Evening News", kind: .news, service: "NBC")
        for i in 0..<5 { t.add(v(.program, Double(i) * 2)) }
        t.add(v(.ad, 10)); t.add(v(.ad, 12))
        XCTAssertEqual(t.phase, .program, "two isn't enough for news")
        t.add(v(.ad, 14))
        XCTAssertEqual(t.phase, .adBreak)
    }

    func testLiveCounterStartsABreakAtOnce() {
        var t = AdBreakTracker()
        t.card = ProgramCard(title: "Game", kind: .liveSports)
        for i in 0..<5 { t.add(v(.program, Double(i) * 2)) }
        XCTAssertEqual(t.addCounter("Ad 1 of 3", remainingSeconds: nil, at: 10).phase, .adBreak)
    }
}

final class CounterGateTests: XCTestCase {
    func v(_ label: JudgeVerdict.Label, _ t: Double, conf: Double = 0.9) -> JudgeVerdict {
        JudgeVerdict(label: label, confidence: conf, clues: label.rawValue, time: t)
    }

    func testStreamingServiceMeansOnDemandEvenWhenTheModelSaysLive() {
        // "Saturday Night Live" on Peacock: the model reads "Live" in the title.
        let card = ProgramCard(title: "Saturday Night Live", kind: .sketchComedy, service: "Peacock", modelSaysLive: true)
        XCTAssertEqual(card.mode, .onDemand)
        XCTAssertTrue(card.modeAndReason.reason.contains("Peacock"))
        var choice = card
        choice.modeOverride = .live
        XCTAssertEqual(choice.mode, .live, "Sam's choice still wins")
    }

    func testSeeingACounterSwitchesToCounterModeForGood() {
        var t = AdBreakTracker()
        t.card = ProgramCard(title: "Some show", kind: .drama, modelSaysLive: true)   // identified as live
        XCTAssertEqual(t.mode, .live)
        for i in 0..<5 { t.add(v(.program, Double(i) * 2)) }
        t.addCounter("Ad 1 of 2 · 0:15", remainingSeconds: 15, at: 10)
        XCTAssertEqual(t.mode, .onDemand)
        XCTAssertTrue(t.modeAndReason.reason.contains("ad counter"))
        XCTAssertEqual(t.output(at: 30).phase, .program, "counter gone and countdown over")
        // From now on the model alone can't start a break (a parody sketch).
        var out: AdBreakTracker.Output!
        for i in 0..<8 { out = t.add(v(.ad, 40 + Double(i) * 2)) }
        XCTAssertEqual(out.phase, .program)
        XCTAssertTrue(out.reason.contains("no ad counter"))
    }

    func testPromptSaysWhetherTheCounterIsVisible() {
        let c = ProgramCard(title: "SNL", kind: .sketchComedy, service: "Peacock")
        XCTAssertTrue(c.promptContext(counterVisible: true).contains("IS visible"))
        XCTAssertTrue(c.promptContext(counterVisible: false).contains("is NOT visible"))
    }
}
