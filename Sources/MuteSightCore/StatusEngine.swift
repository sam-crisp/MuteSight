import Foundation

/// The seven things the app reports about the TV, in display order.
public enum DotKind: String, CaseIterable, Codable, Sendable {
    case sound          // 1. Sound on (unmuted) or off (muted)
    case ad             // 2. Ad playing
    case preview        // 3. Preview / promo playing
    case breakSoon      // 4. Ad break likely soon
    case sports         // 5. Live sports on (score bar shown)
    case network        // 6. Content on (network logo shown)
    case content        // 7. Likelihood that wanted content is playing

    public var title: String {
        switch self {
        case .sound: return "Sound"
        case .ad: return "Ad playing"
        case .preview: return "Preview or promo"
        case .breakSoon: return "Ad break soon"
        case .sports: return "Live sports"
        case .network: return "Network logo"
        case .content: return "Content likelihood"
        }
    }
}

public enum DotLevel: String, Codable, Sendable {
    case on, off, uncertain, unknown
}

public struct Dot: Equatable, Codable, Sendable {
    public var kind: DotKind
    public var level: DotLevel
    /// 0...1, how sure the app is about `level`.
    public var confidence: Double
    /// For `.content`, the likelihood itself (0...1). For `.breakSoon`, the break likelihood.
    public var value: Double?
    public var detail: String
}

/// The app's belief about the TV at one moment.
public struct StatusSnapshot: Equatable, Sendable {
    public var time: Double
    public var dots: [Dot]
    /// 0...1 likelihood that the content Sam wants unmuted is on screen.
    public var contentLikelihood: Double
    public var phase: Phase
    /// The latest ad badge, if one is on screen.
    public var adBadgeText: String?
    public var adSecondsRemaining: Int?

    public enum Phase: String, Codable, Sendable { case content, ad, preview, unsure }

    public func dot(_ kind: DotKind) -> Dot { dots.first { $0.kind == kind }! }
}

/// A notable change, for the on-screen log.
public struct StatusEvent: Equatable, Sendable {
    public var time: Double
    public var message: String
}

/// Fuses all signals into the seven status dots. Pure logic: feed it `FrameSignals`, get a `StatusSnapshot`.
///
/// Design notes:
/// - Fails toward "content": with no evidence, likelihood sits a little above 50%, so a later auto-mute stays off.
/// - Every cue decays over a few seconds, so one bad OCR read or one dark frame can't flip the state.
/// - The streaming "Ad" badge is decisive; logo and score bar are strong; text cues are supporting evidence.
public final class StatusEngine {
    public struct Config: Sendable {
        /// Seconds an "Ad" badge counts after it was last read (OCR runs about once a second).
        public var badgeHoldSeconds = 3.0
        /// Smoothing time constants, seconds.
        public var overlayTau = 1.2
        public var textTau = 3.0
        /// After a badge shows a countdown, keep treating the screen as an ad until the countdown runs out (plus this
        /// grace), even if the badge isn't read or an end card hides it. Cleared early when the show's overlays return.
        public var countdownGraceSeconds = 2.0
        /// Logo (and score bar, if one was learned) above this means the show is clearly back, ending a countdown hold.
        public var overlaysBackAbove = 0.75
        /// Overlay score above which the logo / score bar counts as present.
        public var presentAbove = 0.5
        /// Weights in the content-likelihood score (log-odds).
        public var prior = 0.6
        public var badgeWeight = -6.0
        public var logoWeight = 2.4
        public var scoreBarWeight = 1.8
        public var previewWeight = -2.2
        public var adTextWeight = -1.0
        /// Likelihood thresholds for the overall phase.
        public var contentAbove = 0.65
        public var adBelow = 0.35
        public init() {}
    }

    public var config: Config
    public private(set) var events: [StatusEvent] = []

    private var logo = TimeSmoother(timeConstant: 1.2)
    private var scoreBar = TimeSmoother(timeConstant: 1.2)
    private var preview = TimeSmoother(timeConstant: 3)
    private var adText = TimeSmoother(timeConstant: 3)
    private var lastBadge: (time: Double, badge: AdBadge)?
    /// When the last countdown said the ad break ends.
    private var adEndsAt: Double?
    private var lastSportsTextAt: Double?
    private var logoEverSeen = false
    private var scoreBarEverSeen = false
    private var sound = SoundEstimator()
    private var breakTimer = BreakTimer()
    private var phaseCandidate: (phase: StatusSnapshot.Phase, since: Double)?
    private var stablePhase: StatusSnapshot.Phase = .unsure

    public init(config: Config = Config()) {
        self.config = config
        logo = TimeSmoother(timeConstant: config.overlayTau)
        scoreBar = TimeSmoother(timeConstant: config.overlayTau)
        preview = TimeSmoother(timeConstant: config.textTau)
        adText = TimeSmoother(timeConstant: config.textTau)
    }

    public func ingest(_ s: FrameSignals) -> StatusSnapshot {
        let t = s.time

        // 1. Update cues.
        if let l = s.logoScore {
            logo.update(l, at: t)
            if l > config.presentAbove { logoEverSeen = true }
        }
        if let b = s.scoreBarScore {
            scoreBar.update(b, at: t)
            if b > config.presentAbove { scoreBarEverSeen = true }
        }
        if let items = s.text {
            let hint = lastBadge.flatMap { t - $0.time < 30 ? $0.badge.box : nil }
            let cues = ScreenTextParser.parse(items, badgeHint: hint)
            if let badge = cues.adBadge {
                lastBadge = (t, badge)
                if let left = badge.remainingSeconds { adEndsAt = t + Double(left) }
            }
            preview.update(cues.previewScore, at: t)
            adText.update(cues.adTextScore, at: t)
            if cues.looksLikeSportsScoreBar { lastSportsTextAt = t }
            breakTimer.observeGameClock(cues.gameClock, at: t)
        } else {
            // Let text cues decay between OCR runs.
            if let p = preview.value { preview.update(p * 0.98, at: t) }
            if let a = adText.value { adText.update(a * 0.98, at: t) }
        }
        if let db = s.audioLevelDB { sound.update(db: db, at: t) }

        let badge = lastBadge.flatMap { t - $0.time <= config.badgeHoldSeconds ? $0.badge : nil }
        let logoNow = logo.value
        let barNow = scoreBar.value
        let previewNow = preview.value ?? 0
        let adTextNow = adText.value ?? 0
        let sportsText = lastSportsTextAt.map { t - $0 < 6 } ?? false

        // Countdown hold: the badge said how long the break lasts, so stay on "ad" until then.
        let overlaysBack = logoEverSeen && (logoNow ?? 0) > config.overlaysBackAbove
            && (!scoreBarEverSeen || (barNow ?? 0) > config.overlaysBackAbove)
        var countdownHold = false
        if let end = adEndsAt {
            if t > end + config.countdownGraceSeconds || (badge == nil && overlaysBack) {
                adEndsAt = nil
            } else {
                countdownHold = badge == nil
            }
        }
        let adEvidence = badge != nil || countdownHold

        // 2. Content likelihood (log-odds sum).
        var z = config.prior
        if adEvidence { z += config.badgeWeight }
        if let l = logoNow, logoEverSeen { z += config.logoWeight * (l - 0.5) * 2 }
        if let b = barNow, scoreBarEverSeen { z += config.scoreBarWeight * (b - 0.5) * 2 }
        if sportsText { z += 0.8 }
        z += config.previewWeight * previewNow
        z += config.adTextWeight * adTextNow
        let likelihood = 1 / (1 + exp(-z))

        // 3. Phase, with a short dwell so it doesn't flicker.
        let raw: StatusSnapshot.Phase
        if adEvidence { raw = .ad }
        else if likelihood >= config.contentAbove { raw = .content }
        else if previewNow >= 0.5 { raw = .preview }
        else if likelihood <= config.adBelow { raw = .ad }
        else { raw = .unsure }
        updatePhase(raw, at: t, immediate: adEvidence)

        // 4. Dots.
        var dots: [Dot] = []

        let (soundState, soundConf, soundDetail) = sound.state(muteIconVisible: s.muteIconVisible)
        dots.append(Dot(kind: .sound, level: soundState == .on ? .on : soundState == .off ? .off : .unknown,
                        confidence: soundConf, value: sound.levelDB, detail: soundDetail))

        let adDetail: String
        if let badge {
            adDetail = "Badge \"\(badge.text)\"" + (badge.remainingSeconds.map { ", \(BreakTimer.mmss(Double($0))) left" } ?? "")
        } else if countdownHold, let end = adEndsAt {
            adDetail = "Badge countdown: about \(BreakTimer.mmss(max(0, end - t))) left"
        } else if stablePhase == .ad {
            adDetail = "Logo and score bar gone"
        } else {
            adDetail = "No ad cues"
        }
        dots.append(Dot(kind: .ad,
                        level: stablePhase == .ad ? .on : (raw == .ad || raw == .unsure) && likelihood < 0.5 ? .uncertain : .off,
                        confidence: badge != nil ? 0.95 : countdownHold ? 0.85 : abs(likelihood - 0.5) * 2, value: nil, detail: adDetail))

        let previewLevel: DotLevel = stablePhase == .preview ? .on : previewNow >= 0.25 ? .uncertain : .off
        let previewDetail = previewNow > 0.05 ? String(format: "Promo words (%.0f%%)", previewNow * 100) : "No promo words"
        dots.append(Dot(kind: .preview, level: previewLevel, confidence: previewNow, value: previewNow, detail: previewDetail))

        let (breakP, breakReason) = breakTimer.likelihood(at: t)
        let breakLevel: DotLevel = stablePhase == .ad ? .off : breakP >= 0.6 ? .on : breakP >= 0.3 ? .uncertain : .off
        dots.append(Dot(kind: .breakSoon, level: breakLevel, confidence: breakP, value: breakP,
                        detail: stablePhase == .ad ? "In a break now" : breakReason))

        let sportsOn = (barNow.map { $0 > config.presentAbove } ?? false && scoreBarEverSeen) || sportsText
        let sportsLevel: DotLevel = barNow == nil && !sportsText ? (scoreBarEverSeen ? .off : .unknown) : sportsOn ? .on : .off
        let sportsDetail = barNow.map { String(format: "Score bar %.0f%%", $0 * 100) + (sportsText ? ", clock read" : "") }
            ?? (sportsText ? "Game clock read" : "No score bar learned yet")
        dots.append(Dot(kind: .sports, level: sportsLevel, confidence: barNow ?? (sportsText ? 0.7 : 0), value: barNow, detail: sportsDetail))

        let networkLevel: DotLevel = logoNow == nil ? .unknown : logoNow! > config.presentAbove ? .on : .off
        let networkDetail = logoNow.map { String(format: "Logo %.0f%%", $0 * 100) } ?? "No logo learned yet"
        dots.append(Dot(kind: .network, level: networkLevel, confidence: logoNow ?? 0, value: logoNow, detail: networkDetail))

        let contentLevel: DotLevel = likelihood >= config.contentAbove ? .on : likelihood <= config.adBelow ? .off : .uncertain
        dots.append(Dot(kind: .content, level: contentLevel, confidence: abs(likelihood - 0.5) * 2, value: likelihood,
                        detail: String(format: "%.0f%% likely content", likelihood * 100)))

        return StatusSnapshot(time: t, dots: dots, contentLikelihood: likelihood, phase: stablePhase,
                              adBadgeText: badge?.text,
                              adSecondsRemaining: badge?.remainingSeconds
                                ?? (countdownHold ? adEndsAt.map { Int(max(0, $0 - t).rounded()) } : nil))
    }

    private func updatePhase(_ raw: StatusSnapshot.Phase, at t: Double, immediate: Bool) {
        if raw == stablePhase {
            phaseCandidate = nil
            return
        }
        if phaseCandidate?.phase != raw { phaseCandidate = (raw, t) }
        let dwell = immediate ? 0 : (raw == .unsure ? 3.0 : 1.5)
        guard let c = phaseCandidate, t - c.since >= dwell else { return }
        let old = stablePhase
        stablePhase = raw
        phaseCandidate = nil
        switch (old, raw) {
        case (_, .content) where old != .content:
            if old == .ad || old == .preview { breakTimer.adBreakEnded(at: t) } else { breakTimer.contentStarted(at: t) }
        case (_, .ad) where old != .ad:
            breakTimer.adBreakStarted(at: t)
        default:
            break
        }
        events.append(StatusEvent(time: t, message: "\(old.rawValue) → \(raw.rawValue)"))
    }
}
