import Foundation

/// Decides "program" vs "ad break" from the vision-language model's verdicts alone.
///
/// Each verdict adds signed evidence (ad / promo positive, program negative, weighted by confidence, plus small
/// bonuses for what the model saw: an advertiser's logo or fine print point to an ad, the program's scorebug or
/// network bug point to the program). Evidence fades with a ~10 s time constant. On top of that:
/// - Warm-up: an ad break starts only after at least two ad verdicts within a few seconds (one odd frame never flips it).
/// - Cooldown: the break ends only after a run of program verdicts (three, or two when the scorebug / program
///   matches), so a single show-like frame inside an ad doesn't end it.
/// - Timing prior: breaks run 30 s to 3 min. Early in a break, ending it takes more; past the typical length it
///   takes less; past ~4 min the reason says "long break?". Right after a break, a new one needs more evidence.
///   The typical break length is learned per program from completed breaks.
public struct AdBreakTracker: Sendable {
    public enum Phase: String, Codable, Sendable { case unsure, program, adBreak }

    public struct Config: Sendable {
        public var decaySeconds = 10.0
        public var adWeight = 1.0
        public var promoWeight = 0.8
        public var programWeight = 1.0
        public var brandLogoBonus = 0.25
        public var smallPrintBonus = 0.25
        public var scorebugBonus = 0.3
        public var networkBugBonus = 0.15
        /// A verdict counts as "confident" at or above this.
        public var confidentAbove = 0.6
        /// Evidence is kept within ±this, so a long stretch of one kind can't make the other slow to show.
        public var evidenceLimit = 1.0
        /// Enter: evidence above this, from at least `enterVerdicts` ad / promo verdicts within `enterWindow` s.
        public var enterEvidence = 0.0
        public var enterVerdicts = 2
        public var enterWindow = 8.0
        /// Right after a break (within `reentrySeconds`), entering again needs this many verdicts.
        public var reentrySeconds = 60.0
        public var reentryVerdicts = 3
        /// Exit: this many program verdicts in a row (fewer when the scorebug or program identity matches).
        public var exitVerdicts = 3
        public var exitVerdictsWhenMatched = 2
        /// Timing prior (seconds into a break).
        public var minBreak = 30.0
        public var typicalBreak = 180.0
        public var longBreak = 240.0
        public init() {}
    }

    public struct Output: Equatable, Sendable {
        public var phase: Phase
        /// 0...1, how sure the tracker is about `phase`.
        public var confidence: Double
        /// Seconds since the current break started (nil when not in a break).
        public var breakElapsed: Double?
        /// One line on why, for the UI and the replay log.
        public var reason: String
        /// Positive means "ad", negative "program".
        public var evidence: Double
    }

    public var config: Config
    public private(set) var phase: Phase = .unsure
    public private(set) var evidence = 0.0
    /// What's being watched, e.g. "college football, Clemson vs South Carolina, ESPN2" (set by the caller).
    public var programIdentity: String?
    /// Learned typical break length per program identity (median of completed breaks).
    public private(set) var breakLengths: [String: [Double]] = [:]

    private var lastTime: Double?
    private var recentAd: [Double] = []
    private var programRun = 0
    private var programRunMatched = 0
    private var breakStart: Double?
    private var lastBreakEnd: Double?
    private var lastReason = "Waiting for the model"

    public init(config: Config = Config()) {
        self.config = config
    }

    /// The typical break length for the current program (learned), or the default.
    public var typicalBreak: Double {
        guard let id = programIdentity, let lengths = breakLengths[id], !lengths.isEmpty else { return config.typicalBreak }
        return lengths.sorted()[lengths.count / 2]
    }

    /// Adds one verdict. `matchesProgram` is true when the model's program hint matches the program identity.
    @discardableResult
    public mutating func add(_ v: JudgeVerdict, matchesProgram: Bool = false) -> Output {
        decay(to: v.time)
        let c = v.confidence
        var delta: Double
        switch v.label {
        case .ad: delta = config.adWeight * c
        case .promo: delta = config.promoWeight * c
        case .program: delta = -config.programWeight * c
        }
        if v.cues.brandLogo == true { delta += config.brandLogoBonus }
        if v.cues.smallPrint == true { delta += config.smallPrintBonus }
        if v.cues.scorebug == true { delta -= config.scorebugBonus }
        if v.cues.networkBug == true, matchesProgram { delta -= config.networkBugBonus }
        evidence = max(-config.evidenceLimit, min(config.evidenceLimit, evidence + delta))

        let adLike = v.label != .program && c >= config.confidentAbove
        if adLike {
            recentAd.append(v.time)
            programRun = 0
            programRunMatched = 0
        } else if v.label == .program && c >= config.confidentAbove {
            programRun += 1
            if v.cues.scorebug == true || matchesProgram { programRunMatched += 1 }
        }
        recentAd.removeAll { v.time - $0 > config.enterWindow }

        let clue = v.clues.isEmpty ? v.label.rawValue : v.clues
        switch phase {
        case .unsure, .program:
            let recentlyEnded = lastBreakEnd.map { v.time - $0 < config.reentrySeconds } ?? false
            let needed = recentlyEnded ? config.reentryVerdicts : config.enterVerdicts
            if evidence > config.enterEvidence && recentAd.count >= needed {
                phase = .adBreak
                breakStart = v.time
                programRun = 0
                programRunMatched = 0
                lastReason = "Ad break: \(clue)"
            } else if phase == .unsure && programRun >= 2 {
                phase = .program
                lastReason = "Program: \(clue)"
            } else if phase == .program {
                lastReason = adLike ? "Program (one ad-like frame: \(clue))" : "Program: \(clue)"
            } else {
                lastReason = "Not sure yet: \(clue)"
            }
        case .adBreak:
            let elapsed = v.time - (breakStart ?? v.time)
            var needed = programRunMatched >= config.exitVerdictsWhenMatched && programRunMatched == programRun
                ? config.exitVerdictsWhenMatched : config.exitVerdicts
            if elapsed < config.minBreak { needed += 1 }
            if elapsed > typicalBreak { needed = max(1, needed - 1) }
            if programRun >= needed && evidence < 0 {
                phase = .program
                if let start = breakStart {
                    let key = programIdentity ?? "unknown"
                    breakLengths[key, default: []].append(v.time - start)
                }
                breakStart = nil
                lastBreakEnd = v.time
                recentAd.removeAll()
                lastReason = String(format: "Program back after %.0f s: %@", elapsed, clue)
            } else {
                let long = elapsed > config.longBreak ? " (long break?)" : ""
                lastReason = String(format: "Ad break, %.0f s%@: %@", elapsed, long, clue)
            }
        }
        lastTime = v.time
        return output(at: v.time)
    }

    /// The current state at `time` (evidence fades between verdicts).
    public mutating func output(at time: Double) -> Output {
        decay(to: time)
        let conf: Double
        switch phase {
        case .adBreak: conf = min(1, max(0.5, 0.5 + evidence / 4))
        case .program: conf = min(1, max(0.5, 0.5 - evidence / 4))
        case .unsure: conf = 0.3
        }
        return Output(phase: phase, confidence: conf, breakElapsed: breakStart.map { time - $0 },
                      reason: lastReason, evidence: evidence)
    }

    private mutating func decay(to time: Double) {
        if let last = lastTime, time > last {
            evidence *= exp(-(time - last) / config.decaySeconds)
            lastTime = time
        } else if lastTime == nil {
            lastTime = time
        }
    }
}
