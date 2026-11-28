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
        for i in 0..<24 { snap = engine.ingest(FrameSignals(time: 20 + Double(i) * 0.25, logoScore: 0.95, scoreBarScore: 0.9)) }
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

    func testLogoLossAloneTakesAMoment() {
        let engine = StatusEngine()
        for i in 0..<40 { _ = engine.ingest(FrameSignals(time: Double(i) * 0.25, logoScore: 0.95)) }
        var snap = engine.ingest(FrameSignals(time: 10.25, logoScore: 0.1))
        XCTAssertEqual(snap.phase, .content, "one frame without the logo is not enough")
        for i in 1...16 { snap = engine.ingest(FrameSignals(time: 10.25 + Double(i) * 0.25, logoScore: 0.1)) }
        XCTAssertEqual(snap.phase, .ad)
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
