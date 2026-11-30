import XCTest
@testable import MuteSightCore

final class ScreenTextParserTests: XCTestCase {
    func item(_ text: String, x: Double, y: Double, w: Double = 0.06, h: Double = 0.03) -> TextItem {
        TextItem(text: text, box: NormRect(x: x, y: y, width: w, height: h))
    }

    func testCountdownBadgeInTopRight() {
        // Sam's clip: "Ad 2:30" pill in the top-right corner.
        let cues = ScreenTextParser.parse([item("Ad 2:30", x: 0.88, y: 0.05)])
        XCTAssertEqual(cues.adBadge?.remainingSeconds, 150)
    }

    func testBadgeSplitAcrossTwoItems() {
        let cues = ScreenTextParser.parse([item("Ad", x: 0.86, y: 0.05, w: 0.03), item("2:16", x: 0.9, y: 0.05, w: 0.04)])
        XCTAssertNotNil(cues.adBadge)
        XCTAssertEqual(cues.adBadge?.remainingSeconds, 136)
    }

    func testAdOfCounter() {
        let cues = ScreenTextParser.parse([item("Ad 1 of 3 · 0:24", x: 0.03, y: 0.9, w: 0.15)])
        XCTAssertEqual(cues.adBadge?.position?.index, 1)
        XCTAssertEqual(cues.adBadge?.position?.count, 3)
        XCTAssertEqual(cues.adBadge?.remainingSeconds, 24)
    }

    func testNoBadgeForLookalikesOrCenterText() {
        XCTAssertNil(ScreenTextParser.parse([item("Adam Smith", x: 0.88, y: 0.05)]).adBadge)
        XCTAssertNil(ScreenTextParser.parse([item("Ad-free plan", x: 0.88, y: 0.05)]).adBadge)
        XCTAssertNil(ScreenTextParser.parse([item("Ad", x: 0.45, y: 0.45)]).adBadge, "center text is not a corner badge")
    }

    func testSportsScoreBar() {
        // The ESPN score bar in Sam's clip: "SOUTH CAROLINA 0 2ND 6:39 32 7 CLEMSON".
        let cues = ScreenTextParser.parse([
            item("SOUTH CAROLINA", x: 0.25, y: 0.88, w: 0.1),
            item("2ND", x: 0.43, y: 0.9, w: 0.03),
            item("6:39", x: 0.47, y: 0.9, w: 0.04),
        ])
        XCTAssertEqual(cues.gameClock, "6:39")
        XCTAssertEqual(cues.periodMarker, "2ND")
        XCTAssertTrue(cues.looksLikeSportsScoreBar)
        XCTAssertNil(cues.adBadge, "a game clock alone is not an ad badge")
    }

    func testBareCountdownCountsOnlyWhereTheBadgeWas() {
        // Sam's clip at 1:31: OCR read "M 2:15" with no "Ad" word, in the badge's spot.
        let badgeSpot = NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03)
        let bare = [item("M 2:15", x: 0.885, y: 0.052)]
        XCTAssertNil(ScreenTextParser.parse(bare).adBadge, "without a hint a bare timer is not a badge")
        XCTAssertEqual(ScreenTextParser.parse(bare, badgeHint: badgeSpot).adBadge?.remainingSeconds, 135)
        let elsewhere = [item("2:15", x: 0.05, y: 0.9)]
        XCTAssertNil(ScreenTextParser.parse(elsewhere, badgeHint: badgeSpot).adBadge, "a timer in another corner is not the badge")
    }

    func testPreviewWords() {
        let cues = ScreenTextParser.parse([item("ONLY IN THEATERS", x: 0.3, y: 0.8, w: 0.4), item("RATED PG-13", x: 0.4, y: 0.9)])
        XCTAssertGreaterThanOrEqual(cues.previewScore, 1)
    }
}

final class MarkerParserTests: XCTestCase {
    func item(_ text: String, x: Double, y: Double, w: Double = 0.08, h: Double = 0.03) -> TextItem {
        TextItem(text: text, box: NormRect(x: x, y: y, width: w, height: h))
    }

    func kinds(_ items: [TextItem], hint: NormRect? = nil) -> [MarkerKind] {
        MarkerParser.parse(items, counterHint: hint).map(\.kind)
    }

    func testAdCounters() {
        XCTAssertEqual(kinds([item("Ad 2:30", x: 0.88, y: 0.05)]), [.adCounter])
        XCTAssertEqual(kinds([item("Ad 1 of 3", x: 0.03, y: 0.9)]), [.adCounter])
        XCTAssertEqual(kinds([item("Ad 2/4 · 0:15", x: 0.03, y: 0.05)]), [.adCounter])
        XCTAssertEqual(kinds([item("Ads 1:45", x: 0.85, y: 0.05)]), [.adCounter])
        XCTAssertEqual(kinds([item("Sponsored", x: 0.03, y: 0.9)]), [.adCounter])
        XCTAssertEqual(kinds([item("Your show will resume in 0:42", x: 0.7, y: 0.05, w: 0.25)]), [.adCounter])
        XCTAssertEqual(kinds([item("Commercial break", x: 0.75, y: 0.05, w: 0.2)]), [.adCounter])
    }

    func testCounterReadsCountdownAndPosition() {
        let m = MarkerParser.parse([item("Ad 1 of 3", x: 0.03, y: 0.9), item("0:24", x: 0.12, y: 0.9, w: 0.04)])
        XCTAssertEqual(m.first?.adIndex, 1)
        XCTAssertEqual(m.first?.adCount, 3)
        XCTAssertEqual(m.first?.remainingSeconds, 24)
    }

    func testCounterLookalikesAreIgnored() {
        XCTAssertEqual(kinds([item("Adam Smith", x: 0.88, y: 0.05)]), [])
        XCTAssertEqual(kinds([item("Ad-free plan", x: 0.88, y: 0.05)]), [])
        XCTAssertEqual(kinds([item("Ad", x: 0.45, y: 0.45)]), [], "an \"Ad\" in the middle of the picture is not a counter")
        XCTAssertEqual(kinds([item("ADVENTURE TIME", x: 0.03, y: 0.05)]), [])
    }

    func testSkipButtons() {
        XCTAssertEqual(kinds([item("Skip Ad", x: 0.85, y: 0.85)]), [.skipAd])
        XCTAssertEqual(kinds([item("Skip Ads", x: 0.85, y: 0.85)]), [.skipAd])
        XCTAssertEqual(kinds([item("Skip ›", x: 0.85, y: 0.85)]), [.skipAd])
        XCTAssertEqual(kinds([item("Skip Intro", x: 0.85, y: 0.85)]), [.skipPreview])
        XCTAssertEqual(kinds([item("SKIP RECAP", x: 0.85, y: 0.85)]), [.skipPreview])
        XCTAssertEqual(kinds([item("Skip Credits", x: 0.85, y: 0.85)]), [.skipPreview])
        XCTAssertEqual(kinds([item("Skip to the end of the line", x: 0.3, y: 0.5, w: 0.4)]), [])
    }

    func testContinuePrompts() {
        XCTAssertEqual(kinds([item("Next Episode", x: 0.85, y: 0.85)]), [.continuePrompt])
        XCTAssertEqual(kinds([item("Up Next", x: 0.7, y: 0.7)]), [.continuePrompt])
        XCTAssertEqual(kinds([item("Are you still watching?", x: 0.3, y: 0.4, w: 0.4)]), [.continuePrompt])
        XCTAssertEqual(kinds([item("Continue Watching", x: 0.4, y: 0.8, w: 0.2)]), [.continuePrompt])
    }

    func testBareCountdownOnlyAtTheCounterSpot() {
        let spot = NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03)
        XCTAssertEqual(kinds([item("2:15", x: 0.885, y: 0.052)]), [])
        XCTAssertEqual(kinds([item("2:15", x: 0.885, y: 0.052)], hint: spot), [.adCounter])
        XCTAssertEqual(kinds([item("2:15", x: 0.05, y: 0.9)], hint: spot), [])
    }

    func testZones() {
        XCTAssertEqual(ScreenZone.containing(NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03)), .topRight)
        XCTAssertEqual(ScreenZone.containing(NormRect(x: 0.03, y: 0.9, width: 0.08, height: 0.03)), .bottomLeft)
        XCTAssertNil(ScreenZone.containing(NormRect(x: 0.45, y: 0.45, width: 0.1, height: 0.1)))
    }
}

final class OverlayDetectorTests: XCTestCase {
    /// Random "moving picture" with an optional bright logo box in the top-left corner.
    func frame(seed: inout UInt64, logo: Bool) -> GrayImage {
        var img = GrayImage(width: 192, height: 108)
        for i in img.pixels.indices {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            img.pixels[i] = Float(seed >> 40 & 0xFF) / 255 * 0.05 + 0.3  // soft noise, weak edges
        }
        if logo {
            for y in 6...11 { for x in 8...20 { img[x, y] = (x + y) % 4 < 2 ? 1.0 : 0.0 } }
        }
        return img
    }

    func testLearnsLogoAndNoticesWhenItDisappears() {
        let detector = OverlayDetector(regions: OverlayDetector.Region.logoCorners)
        var seed: UInt64 = 42
        var last: OverlayDetector.Result?
        for _ in 0..<60 { last = detector.process(frame(seed: &seed, logo: true)) }
        let present = last?.scores["top-left"]
        XCTAssertNotNil(present, "logo region should be learned")
        XCTAssertGreaterThan(present ?? 0, 0.8)

        var gone: Double = 1
        for _ in 0..<12 { gone = detector.process(frame(seed: &seed, logo: false)).scores["top-left"] ?? 1 }
        XCTAssertLessThan(gone, 0.3, "logo gone during the ad")

        // A long break must not erase the learned logo.
        for _ in 0..<200 { _ = detector.process(frame(seed: &seed, logo: false)) }
        let back = detector.process(frame(seed: &seed, logo: true)).scores["top-left"]
        XCTAssertGreaterThan(back ?? 0, 0.8, "logo recognized again after the break")
    }

    func testBusyPictureIsNotTheLogo() {
        // Sam's clip: a busy ad behind the corner kept the old score at 55-99%.
        let detector = OverlayDetector(regions: OverlayDetector.Region.logoCorners)
        var seed: UInt64 = 11
        for _ in 0..<60 { _ = detector.process(frame(seed: &seed, logo: true)) }
        var busy = GrayImage(width: 192, height: 108)
        var score: Double = 1
        for _ in 0..<12 {
            for i in busy.pixels.indices {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                busy.pixels[i] = (seed >> 40) & 1 == 0 ? 0.1 : 0.9  // strong edges everywhere
            }
            score = detector.process(busy).scores["top-left"] ?? 0
        }
        XCTAssertLessThan(score, 0.4, "edges everywhere are not the logo")
    }

        func testNoLogoMeansNoScore() {
        let detector = OverlayDetector(regions: OverlayDetector.Region.logoCorners)
        var seed: UInt64 = 7
        var last: OverlayDetector.Result?
        for _ in 0..<60 { last = detector.process(frame(seed: &seed, logo: false)) }
        XCTAssertNil(last?.best)
    }
}

final class StatusEngineTests: XCTestCase {
    func testContentThenBadgeAd() {
        let engine = StatusEngine()
        var snap: StatusSnapshot!
        for i in 0..<40 { snap = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        XCTAssertEqual(snap.phase, .content)
        XCTAssertEqual(snap.dot(.network).level, .on)
        XCTAssertEqual(snap.dot(.sports).level, .on)
        XCTAssertGreaterThan(snap.contentLikelihood, 0.8)

        let badge = TextItem(text: "Ad 2:30", box: NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03))
        snap = engine.ingest(FrameSignals(time: 10.25, text: [badge], logoScore: 0.2, scoreBarScore: 0.2))
        XCTAssertEqual(snap.phase, .ad, "a badge switches to ad immediately")
        XCTAssertEqual(snap.dot(.ad).level, .on)
        XCTAssertEqual(snap.adSecondsRemaining, 150)
        XCTAssertLessThan(snap.contentLikelihood, 0.1)
    }

    /// Content with logo and score bar, then an ad with an "Ad 2:30" badge (logo and bar gone). Returns the engine at t = 20 s.
    private func engineInAdBreak() -> StatusEngine {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        let badge = TextItem(text: "Ad 2:30", box: NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03))
        for i in 0..<40 {
            let t = 10 + Double(i) * 0.25
            _ = engine.ingest(FrameSignals(time: t, text: i % 4 == 0 ? [badge] : nil, logoScore: 0.1, scoreBarScore: 0.1))
        }
        return engine
    }

    func testCountdownHoldsAdThroughEndCard() {
        // Sam's clip at 1:41: the badge disappears under an advertiser's end card and the corner logo score bounces.
        let engine = engineInAdBreak()
        var snap: StatusSnapshot!
        for i in 0..<24 {
            let t = 20 + Double(i) * 0.25
            snap = engine.ingest(FrameSignals(time: t, text: i % 4 == 0 ? [] : nil, logoScore: 0.89, scoreBarScore: 0.1))
            XCTAssertEqual(snap.phase, .ad, "still ad at \(t)s: the countdown has about 2 minutes left")
        }
        XCTAssertNotNil(snap.adSecondsRemaining)
    }

    func testShowReturningEndsTheHoldEarly() {
        let engine = engineInAdBreak()
        var snap: StatusSnapshot!
        // Smoothed overlays cross 0.75 at about 21.75 s, must stay back 3 s (24.75 s), then content needs its 1.5 s dwell.
        for i in 0..<32 { snap = engine.ingest(FrameSignals(time: 20 + Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        XCTAssertEqual(snap.phase, .content, "logo and score bar back means the show is back")
    }

    func testHoldEndsWhenCountdownRunsOut() {
        let engine = StatusEngine()
        let badge = TextItem(text: "Ad 0:05", box: NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03))
        _ = engine.ingest(FrameSignals(time: 0, text: [badge]))
        XCTAssertEqual(engine.ingest(FrameSignals(time: 4)).phase, .ad)
        var snap: StatusSnapshot!
        for i in 0..<20 { snap = engine.ingest(FrameSignals(time: 8 + Double(i) * 0.25)) }
        XCTAssertNotEqual(snap.phase, .ad, "no evidence left after the countdown and grace")
    }

    func testLogoAndScoreBarGoneMeansAdOnSports() {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        var snap = engine.ingest(FrameSignals(time: 10.25, logoScore: 0.1, scoreBarScore: 0.1))
        XCTAssertEqual(snap.phase, .content, "one frame without the overlays is not enough")
        for i in 1...12 { snap = engine.ingest(FrameSignals(time: 10.25 + Double(i) * 0.25, logoScore: 0.1, scoreBarScore: 0.1)) }
        XCTAssertNotEqual(snap.phase, .ad, "both overlays must be gone for a few seconds")
        for i in 13...32 { snap = engine.ingest(FrameSignals(time: 10.25 + Double(i) * 0.25, logoScore: 0.1, scoreBarScore: 0.1)) }
        XCTAssertEqual(snap.phase, .ad)
        XCTAssertEqual(snap.dot(.ad).level, .on, "live sports rule: the show's logo and score bar both gone is an ad")
        XCTAssertTrue(snap.reason.contains("Logo and score bar gone"), snap.reason)
        XCTAssertEqual(snap.frameLabel?.kind, .ad)
        XCTAssertEqual(snap.frameLabel?.firm, true)
    }

    func testLogoLossAloneIsNotAnAd() {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95)) }
        var snap: StatusSnapshot!
        for i in 1...40 { snap = engine.ingest(FrameSignals(time: 10 + Double(i) * 0.25, logoScore: 0.1)) }
        XCTAssertNotEqual(snap.phase, .ad, "a missing logo alone is backup evidence only")
    }

    func testCounterFromCornerScanWins() {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        // Logo still on screen (some services keep the network bug during ads); the counter alone decides.
        let counter = TextItem(text: "Ad 1 of 2", box: NormRect(x: 0.03, y: 0.9, width: 0.08, height: 0.03))
        let snap = engine.ingest(FrameSignals(time: 10.25, markerText: [counter], logoScore: 0.95, scoreBarScore: 0.9))
        XCTAssertEqual(snap.phase, .ad)
        XCTAssertEqual(snap.dot(.ad).level, .on)
        XCTAssertEqual(snap.activeMarkers.first?.adCount, 2)
        XCTAssertTrue(snap.reason.contains("Ad counter"))
    }

    func testSkipIntroMeansPreview() {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95)) }
        let skip = TextItem(text: "Skip Intro", box: NormRect(x: 0.82, y: 0.85, width: 0.1, height: 0.04))
        var snap = engine.ingest(FrameSignals(time: 10.25, markerText: [skip], logoScore: 0.95))
        XCTAssertEqual(snap.phase, .preview)
        XCTAssertEqual(snap.dot(.preview).level, .on)
        XCTAssertNotEqual(snap.dot(.ad).level, .on)
        // Button gone: back to content after the hold and a short dwell.
        for i in 1...30 { snap = engine.ingest(FrameSignals(time: 10.25 + Double(i) * 0.25, markerText: [], logoScore: 0.95)) }
        XCTAssertEqual(snap.phase, .content)
    }

    func testSkipAdButtonMeansAd() {
        let engine = StatusEngine()
        let skip = TextItem(text: "Skip Ad", box: NormRect(x: 0.85, y: 0.82, width: 0.08, height: 0.04))
        let snap = engine.ingest(FrameSignals(time: 0, markerText: [skip]))
        XCTAssertEqual(snap.phase, .ad)
        XCTAssertEqual(snap.dot(.ad).level, .on)
    }

    func testNoEvidenceStaysUnsureNotAd() {
        let engine = StatusEngine()
        var snap: StatusSnapshot!
        for i in 0..<20 { snap = engine.ingest(FrameSignals(time: Double(i) * 0.25)) }
        XCTAssertNotEqual(snap.phase, .ad)
        XCTAssertEqual(snap.dot(.network).level, .unknown)
        XCTAssertGreaterThan(snap.contentLikelihood, 0.5, "fails toward content")
    }

    func testSoundDotFromRoomLevel() {
        let engine = StatusEngine()
        var snap: StatusSnapshot!
        for i in 0..<20 { snap = engine.ingest(FrameSignals(time: Double(i) * 0.25, audioLevelDB: -67)) }
        XCTAssertEqual(snap.dot(.sound).level, .off)
        for i in 20..<40 { snap = engine.ingest(FrameSignals(time: Double(i) * 0.25, audioLevelDB: -30)) }
        XCTAssertEqual(snap.dot(.sound).level, .on)
    }
}

final class LearningTests: XCTestCase {
    /// Feeds `levels` (dBFS) at 4 per second from `start`, returning the events.
    func feed(_ detector: inout MuteStepDetector, _ levels: [(seconds: Double, db: Double)], start: Double = 0) -> [MuteEvent] {
        var t = start
        var events: [MuteEvent] = []
        for (seconds, db) in levels {
            for _ in 0..<Int(seconds * 4) {
                if let e = detector.update(db: db, at: t) { events.append(e) }
                t += 0.25
            }
        }
        return events
    }

    func testMuteAndUnmuteSteps() {
        var d = MuteStepDetector()
        let events = feed(&d, [(5, -30), (4, -66), (4, -31)])
        XCTAssertEqual(events.map(\.change), [.muted, .unmuted])
        XCTAssertEqual(events.first?.time ?? 0, 5, accuracy: 0.5, "time of the press, not of the detection")
        XCTAssertEqual(events.last?.time ?? 0, 9, accuracy: 0.5)
    }

    func testShortSilenceBetweenAdsIsNotAMute() {
        var d = MuteStepDetector()
        XCTAssertEqual(feed(&d, [(5, -30), (0.75, -66), (5, -30)]).count, 0)
    }

    func testFadeIsNotAMute() {
        var d = MuteStepDetector()
        var levels: [(Double, Double)] = [(4, -30)]
        for i in 0..<40 { levels.append((0.25, -30 - Double(i))) }  // 40 dB over 10 s
        levels.append((4, -70))
        XCTAssertEqual(feed(&d, levels.map { (seconds: $0.0, db: $0.1) }).count, 0)
    }

    func testStartingMutedIsNotAPress() {
        var d = MuteStepDetector()
        XCTAssertEqual(feed(&d, [(20, -67)]).count, 0, "Sam's clip: muted the whole time")
    }

    private func contentEngine() -> StatusEngine {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9, audioLevelDB: -30)) }
        return engine
    }

    func testMuteDuringShowIsACorrection() {
        let engine = contentEngine()
        var snaps: [StatusSnapshot] = []
        for i in 0..<16 {
            snaps.append(engine.ingest(FrameSignals(time: 10 + Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9, audioLevelDB: -66)))
        }
        let pressed = snaps.first { $0.muteEvent != nil }
        XCTAssertEqual(pressed?.muteEvent?.change, .muted)
        XCTAssertEqual(pressed?.corrections, 1)
        XCTAssertEqual(pressed?.retroLabel?.label.kind, .ad)
        XCTAssertEqual(pressed?.retroLabel?.label.firm, false, "logo and score bar still up: maybe a phone call, so soft")
        XCTAssertNotNil(pressed?.feedback)
        XCTAssertTrue(snaps.last!.userMuted)
        XCTAssertNil(snaps.last?.frameLabel, "logo and score bar plainly up: maybe a phone call, so nothing is learned")
    }

    func testUnmuteEndsAnInferredAd() {
        let engine = contentEngine()
        var snap: StatusSnapshot!
        // Overlays gone: the sports rule calls an ad.
        for i in 0..<30 { snap = engine.ingest(FrameSignals(time: 10 + Double(i) * 0.25, logoScore: 0.1, scoreBarScore: 0.1)) }
        XCTAssertEqual(snap.phase, .ad)
        engine.noteMuteChange(MuteEvent(time: 17.5, change: .unmuted, source: "test"))
        snap = engine.ingest(FrameSignals(time: 17.5, logoScore: 0.1, scoreBarScore: 0.1))
        XCTAssertEqual(snap.corrections, 1)
        for i in 1...12 { snap = engine.ingest(FrameSignals(time: 17.5 + Double(i) * 0.25, logoScore: 0.1, scoreBarScore: 0.1)) }
        XCTAssertNotEqual(snap.phase, .ad, "Sam unmuted: the app was wrong")
        XCTAssertEqual(snap.frameLabel?.kind, .content)
    }

    func testUnmuteDoesNotOverrideAVisibleCounter() {
        let engine = StatusEngine()
        engine.noteMuteChange(MuteEvent(time: 0, change: .unmuted, source: "test"))
        let badge = TextItem(text: "Ad 0:30", box: NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03))
        XCTAssertEqual(engine.ingest(FrameSignals(time: 0.25, markerText: [badge])).phase, .ad,
                       "Sam may want to hear an ad; it is still an ad")
    }

    func testFirmFingerprintStreakMeansAd() {
        let engine = contentEngine()
        let ad = FingerprintMatch(kind: .ad, distance: 0.2, otherDistance: 0.6, firm: true)
        var snap = engine.ingest(FrameSignals(time: 10.25, logoScore: 0.95, scoreBarScore: 0.9, fingerprint: ad))
        XCTAssertNotEqual(snap.phase, .ad, "one match is not enough")
        snap = engine.ingest(FrameSignals(time: 10.75, logoScore: 0.9, scoreBarScore: 0.9, fingerprint: ad))
        XCTAssertEqual(snap.phase, .ad)
        XCTAssertTrue(snap.reason.contains("Matches an ad"), snap.reason)
        XCTAssertNil(snap.frameLabel.flatMap { $0.kind == .ad ? $0 : nil }, "a fingerprint match never labels frames itself")
    }

    func testSoftFingerprintOnlyNudges() {
        let engine = contentEngine()
        let soft = FingerprintMatch(kind: .ad, distance: 0.2, otherDistance: 0.6, firm: false)
        var snap: StatusSnapshot!
        for i in 0..<12 { snap = engine.ingest(FrameSignals(time: 10 + Double(i) * 0.5, logoScore: 0.95, scoreBarScore: 0.9, fingerprint: soft)) }
        XCTAssertNotEqual(snap.dot(.ad).level, .on)
    }
}

final class BreakTimerTests: XCTestCase {
    func testBreakBecomesLikelyLateInASegment() {
        var timer = BreakTimer()
        timer.contentStarted(at: 0)
        XCTAssertLessThan(timer.likelihood(at: 60).0, 0.1)
        XCTAssertGreaterThan(timer.likelihood(at: 7.5 * 60).0, 0.7)
    }

    func testLearnsSegmentLength() {
        var timer = BreakTimer()
        timer.contentStarted(at: 0)
        timer.adBreakStarted(at: 300)
        timer.adBreakEnded(at: 420)
        XCTAssertEqual(timer.typicalSegment, 300)
        XCTAssertGreaterThan(timer.likelihood(at: 420 + 290).0, 0.8)
    }

    func testFrozenGameClock() {
        var timer = BreakTimer()
        timer.observeGameClock("6:35", at: 0)
        timer.observeGameClock("6:35", at: 25)
        XCTAssertTrue(timer.clockFrozen(at: 25))
        timer.observeGameClock("6:34", at: 26)
        XCTAssertFalse(timer.clockFrozen(at: 26))
    }
}

final class JudgeTests: XCTestCase {
    func testParsesWordFirstAndJSONReplies() {
        let a = JudgeVerdict.parse("AD\n\nReason: The text 'Allstate' is typical of an advertisement.", time: 3)
        XCTAssertEqual(a?.label, .ad)
        XCTAssertEqual(a?.clues, "The text 'Allstate' is typical of an advertisement")
        XCTAssertEqual(JudgeVerdict.parse("PROGRAM\n\nA live football game.", time: 0)?.label, .program)
        XCTAssertEqual(JudgeVerdict.parse("**PROMO** - a trailer", time: 0)?.label, .promo)
        let j = JudgeVerdict.parse(#"```json {"label": "ad", "confidence": 90, "clues": ["A commercial"]}"#, time: 0)
        XCTAssertEqual(j?.label, .ad)
        XCTAssertEqual(j?.confidence ?? 0, 0.9, accuracy: 1e-9)
        XCTAssertEqual(j?.clues, "A commercial")
        XCTAssertNil(JudgeVerdict.parse("The image shows a football game.", time: 0), "no answer word first")
    }

    /// Show with logo and score bar up for 10 s.
    private func showEngine() -> StatusEngine {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
        return engine
    }

    private func verdict(_ label: JudgeVerdict.Label, _ conf: Double, at t: Double) -> JudgeVerdict {
        JudgeVerdict(label: label, confidence: conf, clues: "Allstate logo", time: t)
    }

    func testTwoConfidentAdVerdictsDecide() {
        let engine = showEngine()
        // The logo is misread as present during the ad (as on Sam's clip), so only the model can tell.
        var snap = engine.ingest(FrameSignals(time: 10, logoScore: 0.8, scoreBarScore: 0.5, judge: verdict(.ad, 0.8, at: 10)))
        XCTAssertNotEqual(snap.phase, .ad, "one verdict is not enough")
        snap = engine.ingest(FrameSignals(time: 12, logoScore: 0.8, scoreBarScore: 0.5, judge: verdict(.ad, 0.8, at: 12)))
        XCTAssertEqual(snap.phase, .ad)
        XCTAssertEqual(snap.dot(.ad).level, .on)
        XCTAssertEqual(snap.reason, "Model: Allstate logo")
        XCTAssertEqual(snap.frameLabel?.firm, false, "the model never teaches the library firmly")
    }

    func testLowConfidenceOrProgramDoesNotDecide() {
        let engine = showEngine()
        var snap: StatusSnapshot!
        for (i, v) in [verdict(.ad, 0.5, at: 10), verdict(.ad, 0.6, at: 12), verdict(.program, 0.9, at: 14)].enumerated() {
            snap = engine.ingest(FrameSignals(time: 10 + Double(i) * 2, logoScore: 0.95, scoreBarScore: 0.9, judge: v))
        }
        XCTAssertEqual(snap.phase, .content)
        XCTAssertNotEqual(snap.dot(.ad).level, .on)
    }

    func testMarkersStillWin() {
        let engine = showEngine()
        let badge = TextItem(text: "Ad 0:30", box: NormRect(x: 0.88, y: 0.05, width: 0.06, height: 0.03))
        var snap = engine.ingest(FrameSignals(time: 10, text: [badge], judge: verdict(.program, 0.9, at: 10)))
        snap = engine.ingest(FrameSignals(time: 12, text: [badge], judge: verdict(.program, 0.9, at: 12)))
        XCTAssertEqual(snap.phase, .ad, "the ad counter beats a program verdict")
        XCTAssertTrue(snap.reason.hasPrefix("Ad counter"))
    }

    func testRecentUnmuteOverridesTheModel() {
        let engine = StatusEngine()
        for i in 0..<40 {
            _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9, audioLevelDB: -66))
        }
        engine.noteMuteChange(MuteEvent(time: 10, change: .unmuted, source: "tv"))
        var snap = engine.ingest(FrameSignals(time: 10, logoScore: 0.95, scoreBarScore: 0.9, audioLevelDB: -30))
        for k in 1...3 {
            let t = 10 + Double(k) * 2
            snap = engine.ingest(FrameSignals(time: t, logoScore: 0.95, scoreBarScore: 0.9, audioLevelDB: -30, judge: verdict(.ad, 0.9, at: t)))
        }
        XCTAssertNotEqual(snap.phase, .ad, "Sam unmuted: the model can't call it an ad")
    }

    func testVerdictExpires() {
        let engine = showEngine()
        _ = engine.ingest(FrameSignals(time: 10, logoScore: 0.8, scoreBarScore: 0.5, judge: verdict(.ad, 0.9, at: 10)))
        var snap = engine.ingest(FrameSignals(time: 12, logoScore: 0.8, scoreBarScore: 0.5, judge: verdict(.ad, 0.9, at: 12)))
        XCTAssertNotNil(snap.judge)
        snap = engine.ingest(FrameSignals(time: 30, logoScore: 0.95, scoreBarScore: 0.9))
        XCTAssertNil(snap.judge, "a verdict counts for a few seconds only")
    }
}
