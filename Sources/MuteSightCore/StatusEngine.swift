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
    /// The latest ad counter text, if one is on screen.
    public var adBadgeText: String?
    public var adSecondsRemaining: Int?
    /// Markers currently driving the state (ad counter, Skip buttons, Continue prompts).
    public var activeMarkers: [Marker] = []
    /// One line on what decided the phase, for the UI and the replay log.
    public var reason: String = ""
    /// Sam muted or unmuted the TV on this frame.
    public var muteEvent: MuteEvent?
    /// What this frame should be saved as in the fingerprint library (never decided by the library itself).
    public var frameLabel: FrameLabel?
    /// Earlier frames to label too, after a press.
    public var retroLabel: RetroLabel?
    /// What the app learned from a press on this frame, in words.
    public var feedback: String?
    /// Sam has the TV muted (as far as the app can tell).
    public var userMuted = false
    /// Presses so far that told the app it was wrong.
    public var corrections = 0
    /// The vision-language model's latest verdict, while it still counts.
    public var judge: JudgeVerdict?

    public enum Phase: String, Codable, Sendable { case content, ad, preview, unsure }

    public func dot(_ kind: DotKind) -> Dot { dots.first { $0.kind == kind }! }
}

/// A notable change, for the on-screen log.
public struct StatusEvent: Equatable, Sendable {
    public var time: Double
    public var message: String

    public init(time: Double, message: String) {
        self.time = time
        self.message = message
    }
}

/// Fuses all signals into the seven status dots. Pure logic: feed it `FrameSignals`, get a `StatusSnapshot`.
///
/// Marker-first design (Sam's direction after testing on the TV):
/// - The player's own graphics decide: an ad counter or "Skip Ad" means ad; "Skip Intro/Recap/Preview" or a
///   "Continue Watching / Next Episode" prompt means preview. These act immediately.
/// - An ad counter with a countdown holds the ad state until it runs out, even when OCR misses a read or an end
///   card covers the counter. The hold ends early only when the show's logo and score bar are back for a few seconds.
/// - Logo, score bar and on-screen words are backup evidence. Without a marker they can only suggest an ad
///   (amber), after a longer wait.
/// - Fails toward "content": with no evidence, likelihood sits a little above 50%.
public final class StatusEngine {
    public struct Config: Sendable {
        /// Seconds a marker counts after it was last read.
        public var markerHoldSeconds = 3.0
        public var previewMarkerHoldSeconds = 4.0
        /// After a countdown, stay on ad until it expires plus this grace.
        public var countdownGraceSeconds = 2.0
        /// Logo (and score bar, if learned) above this, for `overlaysBackSeconds`, ends a countdown hold early.
        public var overlaysBackAbove = 0.75
        public var overlaysBackSeconds = 3.0
        /// Without a marker, how long the backup evidence must point to an ad before the phase changes.
        public var inferredAdDwellSeconds = 4.0
        /// Smoothing time constants, seconds.
        public var overlayTau = 1.2
        public var textTau = 3.0
        /// Overlay score above which the logo / score bar counts as present.
        public var presentAbove = 0.5
        /// Weights in the content-likelihood score (log-odds).
        public var prior = 0.6
        public var adMarkerWeight = -6.0
        public var previewMarkerWeight = -3.0
        public var logoWeight = 1.2
        public var scoreBarWeight = 0.9
        public var previewWordsWeight = -1.5
        public var adWordsWeight = -0.6
        public var sportsTextWeight = 0.5
        /// Set false to ignore ad counters and Skip / Continue buttons (to test the other signals on a clip).
        public var useMarkers = true
        /// Live sports rule (show reads ~1.0 with the new presence score, ads ~0.5): logo and score bar both below this for `showGoneSeconds` means an ad, if both were on
        /// screen within `showSeenWithinSeconds`. Stops after `showGoneMaxSeconds` (game over, channel changed).
        public var showGoneBelow = 0.65
        public var showGoneSeconds = 3.0
        public var showSeenWithinSeconds = 600.0
        public var showGoneMaxSeconds = 300.0
        /// Sam's presses. Muting pulls toward ad; unmuting pulls toward content and pauses the inferred-ad rules.
        public var userMuteWeight = -2.0
        public var userUnmuteWeight = 3.0
        public var userUnmuteSeconds = 30.0
        /// A mute also labels this many seconds before it (Sam presses a little after the ad starts).
        public var retroSeconds = 10.0
        /// Fingerprint library matches.
        public var fingerprintAdWeight = -2.5
        public var fingerprintContentWeight = 2.0
        /// A firm ad match decides once this many fingerprinted frames in a row match ads.
        public var fingerprintStreak = 2
        /// Vision-language model verdicts (backup evidence; markers still win, a recent unmute overrides it).
        /// An ad / promo verdict pulls the log-odds down by `judgeAdWeight × confidence`, a program verdict up by
        /// `judgeProgramWeight × confidence`. `judgeStreak` ad or promo verdicts in a row at `judgeDecisiveAbove`
        /// or more decide the phase. A verdict counts for `judgeHoldSeconds` after the frame it judged.
        public var judgeAdWeight = 3.0
        public var judgeProgramWeight = 2.0
        public var judgeDecisiveAbove = 0.7
        public var judgeStreak = 2
        public var judgeHoldSeconds = 5.0
        /// Likelihood thresholds for the overall phase.
        public var contentAbove = 0.65
        public var adBelow = 0.35
        public init() {}
    }

    public var config: Config
    public private(set) var events: [StatusEvent] = []

    private var logo = TimeSmoother(timeConstant: 1.2)
    private var scoreBar = TimeSmoother(timeConstant: 1.2)
    private var previewWords = TimeSmoother(timeConstant: 3)
    private var adWords = TimeSmoother(timeConstant: 3)
    private var lastMarker: [MarkerKind: (time: Double, marker: Marker)] = [:]
    /// Where the ad counter was last seen; a bare countdown there counts as the counter.
    private var counterSpot: (time: Double, box: NormRect)?
    private var adEndsAt: Double?
    private var overlaysBackSince: Double?
    private var lastSportsTextAt: Double?
    private var logoEverSeen = false
    private var scoreBarEverSeen = false
    private var sound = SoundEstimator()
    private var breakTimer = BreakTimer()
    private var muteDetector = MuteStepDetector()
    private var pendingMuteEvents: [MuteEvent] = []
    private var userMutedSince: Double?
    private var lastUnmuteAt: Double?
    private var corrections = 0
    private var showGoneSince: Double?
    private var lastShowSeenAt: Double?
    private var lastFingerprint: (time: Double, match: FingerprintMatch?)?
    private var adPrintStreak = 0
    private var lastJudge: JudgeVerdict?
    private var judgeAdStreak = 0
    private var phaseCandidate: (phase: StatusSnapshot.Phase, since: Double)?
    private var stablePhase: StatusSnapshot.Phase = .unsure

    public init(config: Config = Config()) {
        self.config = config
        logo = TimeSmoother(timeConstant: config.overlayTau)
        scoreBar = TimeSmoother(timeConstant: config.overlayTau)
        previewWords = TimeSmoother(timeConstant: config.textTau)
        adWords = TimeSmoother(timeConstant: config.textTau)
    }

    /// A mute change reported by something other than the mic (the TV's own API, later). Applied on the next frame.
    public func noteMuteChange(_ event: MuteEvent) {
        pendingMuteEvents.append(event)
    }

    public func ingest(_ s: FrameSignals) -> StatusSnapshot {
        let t = s.time
        var muteEvent: MuteEvent?
        var retro: RetroLabel?
        var feedback: String?

        // 1. Update cues.
        if let l = s.logoScore {
            logo.update(l, at: t)
            if l > config.presentAbove { logoEverSeen = true }
        }
        if let b = s.scoreBarScore {
            scoreBar.update(b, at: t)
            if b > config.presentAbove { scoreBarEverSeen = true }
        }
        if config.useMarkers, s.text != nil || s.markerText != nil {
            let hint = counterSpot.flatMap { t - $0.time < 60 ? $0.box : nil }
            for m in MarkerParser.parse((s.markerText ?? []) + (s.text ?? []), counterHint: hint) {
                lastMarker[m.kind] = (t, m)
                if m.kind == .adCounter {
                    counterSpot = (t, m.box)
                    if let left = m.remainingSeconds { adEndsAt = t + Double(left) }
                }
            }
        }
        if let items = s.text {
            let cues = ScreenTextParser.parse(items)
            previewWords.update(cues.previewScore, at: t)
            adWords.update(cues.adTextScore, at: t)
            if cues.looksLikeSportsScoreBar { lastSportsTextAt = t }
            breakTimer.observeGameClock(cues.gameClock, at: t)
        } else {
            if let p = previewWords.value { previewWords.update(p * 0.98, at: t) }
            if let a = adWords.value { adWords.update(a * 0.98, at: t) }
        }
        if let db = s.audioLevelDB {
            sound.update(db: db, at: t)
            if let e = muteDetector.update(db: db, at: t) { pendingMuteEvents.append(e) }
        }
        if s.muteIconVisible == true, userMutedSince == nil {
            pendingMuteEvents.append(MuteEvent(time: t, change: .muted, source: "icon"))
        }
        if let f = s.fingerprint {
            lastFingerprint = (t, f)
            adPrintStreak = f.kind == .ad ? adPrintStreak + 1 : 0
        } else if s.fingerprintChecked {
            lastFingerprint = (t, nil)
            adPrintStreak = 0
        }

        // Sam's presses: what the app thought at that moment decides what they teach.
        for e in pendingMuteEvents {
            muteEvent = e
            var said: String?
            switch e.change {
            case .muted where userMutedSince == nil:
                userMutedSince = e.time
                let agreed = stablePhase == .ad || stablePhase == .preview
                if !agreed { corrections += 1 }
                retro = RetroLabel(from: e.time - config.retroSeconds, to: e.time,
                                   label: FrameLabel(kind: .ad, firm: agreed, source: "you muted"))
                said = agreed
                    ? "You muted during the \(stablePhase == .ad ? "ad" : "promo"): agreed."
                    : "You muted while I thought the show was on. Remembering this as an ad."
            case .unmuted:
                let wasWrong = stablePhase == .ad
                if wasWrong { corrections += 1 }
                userMutedSince = nil
                lastUnmuteAt = e.time
                adEndsAt = nil
                showGoneSince = nil
                said = wasWrong
                    ? "You unmuted while I thought an ad was on. Ending the ad and remembering this as the show."
                    : "You unmuted: the show is on."
            default:
                break
            }
            if let said {
                feedback = said
                events.append(StatusEvent(time: t, message: said))
            }
        }
        pendingMuteEvents.removeAll()
        let recentUnmute = lastUnmuteAt.map { t - $0 < config.userUnmuteSeconds } ?? false
        if let v = s.judge {
            judgeAdStreak = v.label != .program && v.confidence >= config.judgeDecisiveAbove ? judgeAdStreak + 1 : 0
            lastJudge = v
        }

        func active(_ kind: MarkerKind, within hold: Double) -> Marker? {
            lastMarker[kind].flatMap { t - $0.time <= hold ? $0.marker : nil }
        }
        let counter = active(.adCounter, within: config.markerHoldSeconds)
        let skipAd = active(.skipAd, within: config.markerHoldSeconds)
        let skipPreview = active(.skipPreview, within: config.previewMarkerHoldSeconds)
        let continuePrompt = active(.continuePrompt, within: config.previewMarkerHoldSeconds)
        let logoNow = logo.value
        let barNow = scoreBar.value
        let previewNow = previewWords.value ?? 0
        let adWordsNow = adWords.value ?? 0
        let sportsText = lastSportsTextAt.map { t - $0 < 6 } ?? false

        // 2. Countdown hold, ended early only by the show's overlays being back for a few seconds.
        let overlaysBackNow = logoEverSeen && (logoNow ?? 0) > config.overlaysBackAbove
            && (!scoreBarEverSeen || (barNow ?? 0) > config.overlaysBackAbove)
        if overlaysBackNow { overlaysBackSince = overlaysBackSince ?? t } else { overlaysBackSince = nil }
        let overlaysBack = overlaysBackSince.map { t - $0 >= config.overlaysBackSeconds } ?? false
        var countdownHold = false
        if let end = adEndsAt {
            if t > end + config.countdownGraceSeconds || (counter == nil && skipAd == nil && overlaysBack) {
                adEndsAt = nil
            } else {
                countdownHold = counter == nil && skipAd == nil
            }
        }
        // Live sports rule: the show's logo and score bar both gone.
        let bothPresent = logoEverSeen && scoreBarEverSeen && (logoNow ?? 0) > config.presentAbove
            && (barNow ?? 0) > config.presentAbove
        if bothPresent { lastShowSeenAt = t }
        let bothGone = logoEverSeen && scoreBarEverSeen
            && (logoNow ?? 1) < config.showGoneBelow && (barNow ?? 1) < config.showGoneBelow
            && (lastShowSeenAt.map { t - $0 < config.showSeenWithinSeconds } ?? false)
        if bothGone, !recentUnmute { showGoneSince = showGoneSince ?? t } else { showGoneSince = nil }
        let goneFor = showGoneSince.map { t - $0 } ?? 0
        let showGone = goneFor >= config.showGoneSeconds && goneFor <= config.showGoneMaxSeconds

        let fp = lastFingerprint.flatMap { t - $0.time <= 1.5 ? $0.match : nil }
        let printAd = fp?.kind == .ad && fp?.firm == true && adPrintStreak >= config.fingerprintStreak && !recentUnmute

        let judgeNow = lastJudge.flatMap { t - $0.time <= config.judgeHoldSeconds ? $0 : nil }
        // Two confident ad / promo verdicts in a row decide, unless Sam just unmuted.
        let judgeDecides = judgeNow.map { $0.label != .program } ?? false
            && judgeAdStreak >= config.judgeStreak && !recentUnmute

        let adMarker = counter != nil || skipAd != nil || countdownHold
        let previewMarker = !adMarker && (skipPreview != nil || continuePrompt != nil)

        // 3. Content likelihood (log-odds sum).
        var z = config.prior
        if adMarker { z += config.adMarkerWeight }
        if previewMarker { z += config.previewMarkerWeight }
        if userMutedSince != nil { z += config.userMuteWeight }
        if recentUnmute { z += config.userUnmuteWeight }
        if let p = fp { z += p.kind == .ad ? config.fingerprintAdWeight : config.fingerprintContentWeight }
        if let v = judgeNow {
            if v.label == .program { z += config.judgeProgramWeight * v.confidence }
            else if !recentUnmute { z -= config.judgeAdWeight * v.confidence }
        }
        if let l = logoNow, logoEverSeen { z += config.logoWeight * (l - 0.5) * 2 }
        if let b = barNow, scoreBarEverSeen { z += config.scoreBarWeight * (b - 0.5) * 2 }
        if sportsText { z += config.sportsTextWeight }
        z += config.previewWordsWeight * previewNow
        z += config.adWordsWeight * adWordsNow
        let likelihood = 1 / (1 + exp(-z))

        // 4. Phase. Markers act at once; inferred states wait.
        let raw: StatusSnapshot.Phase
        let reason: String
        if let m = counter ?? skipAd {
            raw = .ad
            reason = (m.kind == .skipAd ? "Skip Ad button " : "Ad counter ") + m.summary
        } else if countdownHold, let end = adEndsAt {
            raw = .ad
            reason = "Ad counter countdown: about \(BreakTimer.mmss(max(0, end - t))) left"
        } else if let m = skipPreview ?? continuePrompt {
            raw = .preview
            reason = (m.kind == .skipPreview ? "Skip button " : "Continue prompt ") + m.summary
        } else if judgeDecides, let v = judgeNow {
            raw = v.label == .promo ? .preview : .ad
            reason = "Model: " + (v.clues.isEmpty ? v.label.rawValue : v.clues)
        } else if printAd, let p = fp {
            raw = .ad
            reason = String(format: "Matches an ad seen before (distance %.2f)", p.distance)
        } else if showGone {
            raw = .ad
            reason = String(format: "Logo and score bar gone for %.0f s", goneFor)
        } else if likelihood >= config.contentAbove {
            raw = .content
            if recentUnmute { reason = "You unmuted" }
            else if fp?.kind == .content { reason = String(format: "Looks like the show (distance %.2f)", fp!.distance) }
            else { reason = logoNow.map { String(format: "Logo %.0f%%", $0 * 100) } ?? "No ad markers" }
        } else if previewNow >= 0.5 {
            raw = .preview
            reason = String(format: "Promo words (%.0f%%)", previewNow * 100)
        } else if likelihood <= config.adBelow {
            raw = .ad
            if userMutedSince != nil { reason = "You muted the TV" }
            else if fp?.kind == .ad { reason = String(format: "Looks like an ad seen before (distance %.2f)", fp!.distance) }
            else { reason = "No marker; logo and score bar gone" }
        } else {
            raw = .unsure
            reason = "Not enough evidence"
        }
        let judgeAd = judgeDecides && judgeNow?.label == .ad
        let judgePromo = judgeDecides && judgeNow?.label == .promo && !adMarker && !previewMarker
        let markerDriven = adMarker || previewMarker || judgeDecides || printAd || showGone
        let dwell: Double
        switch raw {
        case _ where markerDriven: dwell = 0
        case .ad: dwell = config.inferredAdDwellSeconds
        case .preview: dwell = 2
        case .content: dwell = 1.5
        case .unsure: dwell = 3
        }
        updatePhase(raw, at: t, dwell: dwell)

        // 5. Dots.
        var dots: [Dot] = []

        let (soundState, soundConf, soundDetail) = sound.state(muteIconVisible: s.muteIconVisible)
        dots.append(Dot(kind: .sound, level: soundState == .on ? .on : soundState == .off ? .off : .unknown,
                        confidence: soundConf, value: sound.levelDB, detail: soundDetail))

        let decisiveAd = adMarker || judgeAd || printAd || showGone
        let adLevel: DotLevel = decisiveAd ? .on : stablePhase == .ad || (raw == .ad) ? .uncertain : .off
        dots.append(Dot(kind: .ad, level: adLevel,
                        confidence: decisiveAd ? 0.9 : abs(likelihood - 0.5) * 2, value: nil,
                        detail: decisiveAd || raw == .ad ? reason : "No ad counter or Skip Ad button"))

        let previewLevel: DotLevel = previewMarker || judgePromo ? .on : (stablePhase == .preview || previewNow >= 0.25) ? .uncertain : .off
        let previewDetail: String
        if previewMarker || judgePromo { previewDetail = reason }
        else if previewNow > 0.05 { previewDetail = String(format: "Promo words (%.0f%%)", previewNow * 100) }
        else { previewDetail = "No Skip or Continue button" }
        dots.append(Dot(kind: .preview, level: previewLevel, confidence: previewMarker ? 0.9 : previewNow,
                        value: previewNow, detail: previewDetail))

        let (breakP, breakReason) = breakTimer.likelihood(at: t)
        let inBreak = stablePhase == .ad
        let breakLevel: DotLevel = inBreak ? .off : breakP >= 0.6 ? .on : breakP >= 0.3 ? .uncertain : .off
        dots.append(Dot(kind: .breakSoon, level: breakLevel, confidence: breakP, value: breakP,
                        detail: inBreak ? "In a break now" : breakReason))

        let barPresent = (barNow.map { $0 > config.presentAbove } ?? false) && scoreBarEverSeen
        let sportsLevel: DotLevel = barNow == nil && !sportsText ? (scoreBarEverSeen ? .off : .unknown)
            : (barPresent || sportsText) ? .on : .off
        let sportsDetail = barNow.map { String(format: "Score bar %.0f%%", $0 * 100) + (sportsText ? ", clock read" : "") }
            ?? (sportsText ? "Game clock read" : "No score bar learned yet")
        dots.append(Dot(kind: .sports, level: sportsLevel, confidence: barNow ?? (sportsText ? 0.7 : 0),
                        value: barNow, detail: sportsDetail))

        let networkLevel: DotLevel = logoNow == nil ? .unknown : logoNow! > config.presentAbove ? .on : .off
        let networkDetail = logoNow.map { String(format: "Logo %.0f%%", $0 * 100) } ?? "No logo learned yet"
        dots.append(Dot(kind: .network, level: networkLevel, confidence: logoNow ?? 0, value: logoNow, detail: networkDetail))

        let contentLevel: DotLevel = likelihood >= config.contentAbove ? .on : likelihood <= config.adBelow ? .off : .uncertain
        dots.append(Dot(kind: .content, level: contentLevel, confidence: abs(likelihood - 0.5) * 2, value: likelihood,
                        detail: String(format: "%.0f%% likely content. ", likelihood * 100) + reason))

        // What to save this frame as. Never decided by the fingerprint library, so it can't teach itself.
        var label: FrameLabel?
        if adMarker {
            label = FrameLabel(kind: .ad, firm: true, source: "ad counter")
        } else if showGone {
            label = FrameLabel(kind: .ad, firm: true, source: "logo and score bar gone")
        } else if userMutedSince != nil, !previewMarker {
            // Muted with the show's logo and score bar still up: maybe a phone call, so nothing is learned (not even
            // "show", in case the overlays are misread during an ad). Firm only when the overlays agree the show is gone.
            if !bothPresent {
                label = FrameLabel(kind: .ad, firm: (logoNow ?? 1) < config.presentAbove, source: "you muted")
            }
        } else if recentUnmute, !previewMarker {
            label = FrameLabel(kind: .content, firm: bothPresent || (!scoreBarEverSeen && (logoNow ?? 0) > config.overlaysBackAbove),
                               source: "you unmuted")
        } else if !previewMarker, (logoNow ?? 0) > config.overlaysBackAbove,
                  !scoreBarEverSeen || (barNow ?? 0) > config.overlaysBackAbove, previewNow < 0.25, !judgeDecides {
            label = FrameLabel(kind: .content, firm: true, source: "show overlays")
        } else if judgeAd {
            // The model never teaches the library firmly: a soft label needs confirmation from another moment.
            label = FrameLabel(kind: .ad, firm: false, source: "model")
        }

        let active = [counter, skipAd, skipPreview, continuePrompt].compactMap { $0 }
        let shownCounter = counter
        var snapshot = StatusSnapshot(
            time: t, dots: dots, contentLikelihood: likelihood, phase: stablePhase,
            adBadgeText: shownCounter?.text,
            adSecondsRemaining: shownCounter?.remainingSeconds
                ?? (countdownHold ? adEndsAt.map { Int(max(0, $0 - t).rounded()) } : nil),
            activeMarkers: active, reason: reason, muteEvent: muteEvent, frameLabel: label, retroLabel: retro,
            feedback: feedback, userMuted: userMutedSince != nil, corrections: corrections)
        snapshot.judge = judgeNow
        return snapshot
    }

    private func updatePhase(_ raw: StatusSnapshot.Phase, at t: Double, dwell: Double) {
        if raw == stablePhase {
            phaseCandidate = nil
            return
        }
        if phaseCandidate?.phase != raw { phaseCandidate = (raw, t) }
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
