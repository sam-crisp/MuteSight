import CoreGraphics
import CoreImage
import Foundation
import MuteSightCore

/// The model-first pipeline the Mac app runs: find and lock the TV, know what's on (the program card), and every
/// few seconds ask a vision-language model whether it's the program or an ad. `AdBreakTracker` decides.
///
/// - Program card: at the start the model identifies the program from a few frames (title, kind, service, live or
///   on-demand, look), kept by majority vote; Sam can type it instead. Every question carries it, with rules by
///   kind (parody sketches are part of a comedy show; streaming ads show an ad counter).
/// - Ad counter: a light corner scan (about once a second, one corner at a time, hot corners every time) reads the
///   streaming service's "Ad 0:45" badge. On-demand, only the counter starts a break.
/// - Same-program check: when the model says AD on a program that isn't live sports, it's asked once more with a
///   reference frame from earlier in the program ("same program or a commercial?"); the AD only counts if it agrees.
/// - Sound: laughter, applause and music from Apple's sound classifier go into the prompt and the tracker.
/// - Saving work: the model only runs while the TV is locked; every 5 s while the program is confidently on, 2 s
///   otherwise; an unchanged picture reuses the last answer.
public final class ModelPipeline {
    public struct Options: Sendable {
        public var programInterval = 5.0
        public var suspiciousInterval = 2.0
        /// Size of the image the model sees (the straightened TV). 512 px matched 768 px on IMG_2662 (100% of model
        /// answers right either way) at 0.72 s instead of 1.16 s per answer.
        public var judgeSize = CGSize(width: 512, height: 288)
        /// Mean absolute difference (0...1) of a tiny gray thumbnail below which the picture counts as unchanged.
        public var unchangedBelow = 0.015
        /// Identify answers to collect at the start before voting, and how often to identify again later.
        public var identifyAtStart = 3
        public var identifyEvery = 300.0
        /// Re-identify when the tracker has been unsure this long.
        public var reidentifyWhenUnsure = 20.0
        /// Read the screen's corners for an ad counter this often (seconds); 0 turns it off.
        public var counterScanInterval = 1.0
        /// Also read the whole straightened screen this often (seconds), in case the badge sits outside the corner
        /// zones or the corner scan misses it; 0 turns it off.
        public var fullScanInterval = 3.0
        /// When the ad counter decides (on-demand), don't ask the model program-vs-ad at all (saves the most work);
        /// it's still asked to identify the program now and then.
        public var pauseJudgeWhenCounterDecides = true
        /// Also return the straightened screen every frame (for saving a TV-only video).
        public var straightenedWidth: CGFloat? = nil
        /// Ask "same program or commercial?" with a reference frame before counting an AD (not for live sports).
        public var sameProgramCheck = true
        /// Keep this many reference frames from confident program time, one every `referenceEvery` seconds.
        public var referenceFrames = 5
        public var referenceEvery = 30.0
        /// Also return a small picture of the whole camera frame (for drawing the TV outline).
        public var cameraPreviewWidth: CGFloat? = nil
        public init() {}
    }

    public struct Output {
        public var time: Double
        public var tracker: AdBreakTracker.Output
        /// A verdict that arrived on this frame (new or reused), and the latest one.
        public var verdict: JudgeVerdict?
        public var latestVerdict: JudgeVerdict?
        public var judgeError: String?
        /// The exact image sent to the model on this frame, if one was sent.
        public var judgeInput: CGImage?
        public var screenStatus: ScreenLocator.Status
        public var screenQuad: ScreenQuad?
        public var cameraPreview: CGImage?
        public var card: ProgramCard?
        public var programIdentity: String? { card?.title }
        public var audioClasses: [String]
        public var sound: SoundEstimator.State
        public var soundLevelDB: Double?
        /// Sam pressed mute or unmute (heard as a sharp change in the room's loudness).
        public var muteEvent: MuteEvent?
        public var stats: Stats
        public var processingSeconds: Double
        /// What the counter scans read on this frame (all text, with where it was), for saving and tuning.
        public var scannedText: [TextItem]
        /// The straightened screen, when `Options.straightenedWidth` is set.
        public var straightened: CGImage?
        /// True while the model isn't asked program-vs-ad because the ad counter decides.
        public var judgePaused: Bool
    }

    /// What the model and the counter scan cost so far.
    public struct Stats: Sendable {
        public var judgeCalls = 0
        public var reusedAnswers = 0
        public var identifyCalls = 0
        public var sameProgramChecks = 0
        public var sameProgramOverrides = 0
        public var counterScans = 0
        public var counterScanSeconds = 0.0
        public var fullScans = 0
        public var fullScanSeconds = 0.0
        public var counterReads = 0
        public var modelCalls: Int { judgeCalls + identifyCalls + sameProgramChecks }
        public init() {}
    }

    public var options: Options
    public let locator: ScreenLocator
    public var judge: ScreenJudge?
    public private(set) var tracker = AdBreakTracker()
    public private(set) var events: [StatusEvent] = []
    public private(set) var stats = Stats()
    /// The program card in use: Sam's when set, otherwise the model's vote.
    public var card: ProgramCard? { userCard ?? modelCard }
    public private(set) var modelCard: ProgramCard?
    /// What Sam typed ("Watching: SNL") and chose (live / on-demand). Thread-safe to set from the UI.
    public func setUserCard(_ card: ProgramCard?) { userCardBox.set(card) }

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let markerScanner: MarkerScanner
    private let state = AskState()
    private let userCardBox = CardBox()
    private var userCard: ProgramCard?
    private var lastAskedAt = -Double.infinity
    private var lastThumb: [Float]?
    private var lastVerdict: JudgeVerdict?
    private var identifyAnswers: [ProgramCard] = []
    private var lastIdentifyAt: Double?
    private var unsureSince: Double?
    private var references: [(time: Double, image: CGImage)] = []
    private var lastScanAt = -Double.infinity
    private var lastFullScanAt = -Double.infinity
    private var scannedText: [TextItem] = []
    private let textReader = TextReader()
    private var counterSpot: (time: Double, box: NormRect)?
    private var audioClasses: [String] = []
    private var lastPhase: AdBreakTracker.Phase = .unsure
    private var lastMode: ProgramCard.Mode?
    private var sound = SoundEstimator()
    private var muteDetector = MuteStepDetector()

    public init(options: Options = Options(), locator: ScreenLocator = ScreenLocator(), judge: ScreenJudge? = nil) {
        self.options = options
        self.locator = locator
        self.judge = judge
        let scanner = MarkerScanner()
        scanner.renderSize = CGSize(width: 1920, height: 1080)  // light: a 1080p camera has no more detail than this
        self.markerScanner = scanner
    }

    // MARK: - Frames

    /// The model runs in the background; its answers are used on a later frame.
    public func process(_ frame: AnalysisFrame) -> Output {
        let started = Date()
        let quad = prepare(frame)
        var input: CGImage?
        var reused: JudgeVerdict?
        if let question = makeQuestion(frame, quad: quad) {
            switch question {
            case .reuse(let v): reused = v
            case .ask(let q):
                input = q.image
                if let judge, state.tryStart() {
                    let st = state
                    Task.detached(priority: .utility) { st.finish(await Self.ask(q, judge: judge)) }
                }
            }
        }
        let answer: Answer? = state.take()
        return finish(frame, quad: quad, reused: reused, answer: answer, input: input, started: started)
    }

    /// Waits for the model when it's asked, so a replay gives the same answers every time.
    public func processAwaitingJudge(_ frame: AnalysisFrame) async -> Output {
        let started = Date()
        let quad = prepare(frame)
        var input: CGImage?
        var reused: JudgeVerdict?
        var answer: Answer?
        if let question = makeQuestion(frame, quad: quad) {
            switch question {
            case .reuse(let v): reused = v
            case .ask(let q):
                input = q.image
                if let judge { answer = await Self.ask(q, judge: judge) }
            }
        }
        return finish(frame, quad: quad, reused: reused, answer: answer, input: input, started: started)
    }

    private func prepare(_ frame: AnalysisFrame) -> ScreenQuad? {
        if let c = userCardBox.take() {
            userCard = c
            applyCard(at: frame.time)
        }
        if let classes = frame.audioClasses { audioClasses = classes }
        let quad = locator.locate(frame.image, at: frame.time)
        scannedText = []
        scanCounter(frame, quad: quad)
        return quad
    }

    // MARK: - Ad counter

    private func scanCounter(_ frame: AnalysisFrame, quad: ScreenQuad?) {
        guard quad != nil, locator.status == .locked || locator.status == .manual else { return }
        var items: [TextItem] = []
        if options.counterScanInterval > 0, frame.time - lastScanAt >= options.counterScanInterval {
            lastScanAt = frame.time
            let started = Date()
            let screen = locator.rectify(frame.image, quad: quad, size: markerScanner.renderSize)
            items += markerScanner.scan(screen, at: frame.time).items
            stats.counterScans += 1
            stats.counterScanSeconds += Date().timeIntervalSince(started)
        }
        if options.fullScanInterval > 0, frame.time - lastFullScanAt >= options.fullScanInterval {
            lastFullScanAt = frame.time
            let started = Date()
            let size = CGSize(width: 1920, height: 1080)
            let screen = locator.rectify(frame.image, quad: quad, size: size)
            if let cg = context.createCGImage(screen, from: CGRect(origin: .zero, size: size)) {
                items += textReader.read(cg)
            }
            stats.fullScans += 1
            stats.fullScanSeconds += Date().timeIntervalSince(started)
        }
        guard !items.isEmpty else { return }
        scannedText = items
        let hint = counterSpot.flatMap { frame.time - $0.time < 60 ? $0.box : nil }
        if let m = MarkerParser.parse(items, counterHint: hint).first(where: { $0.kind == .adCounter || $0.kind == .skipAd }) {
            if m.kind == .adCounter { counterSpot = (frame.time, m.box) }
            stats.counterReads += 1
            let wasGated = tracker.counterGated
            tracker.addCounter(m.summary, remainingSeconds: m.remainingSeconds, at: frame.time)
            if !wasGated {
                events.append(StatusEvent(time: frame.time, message: "Ad counter seen (\(m.summary)): from now on the counter decides"))
            }
        }
    }

    // MARK: - Questions

    private struct Question: @unchecked Sendable {
        var image: CGImage
        var time: Double
        var context: String?
        var identify: Bool
        /// Set when the answer should be double-checked against a reference frame if it says AD.
        var reference: CGImage?
        var title: String?
    }

    private struct Answer: @unchecked Sendable {
        var verdict: JudgeVerdict?
        var error: String?
        var identified: ProgramCard?
        var identifyAsked = false
        var sameChecked = false
        var overridden = false
    }

    private enum Next { case ask(Question), reuse(JudgeVerdict) }

    private func makeQuestion(_ frame: AnalysisFrame, quad: ScreenQuad?) -> Next? {
        guard judge != nil, quad != nil, locator.status == .locked || locator.status == .manual else { return nil }
        let out = tracker.output(at: frame.time)
        let identifyNow = identifyDue(at: frame.time, phase: out.phase)
        if judgePaused && !identifyNow { return nil }
        let calm = out.phase == .program && out.evidence < -0.3
        let interval = calm ? options.programInterval : options.suspiciousInterval
        guard frame.time - lastAskedAt >= interval else { return nil }
        let size = options.judgeSize
        let screen = locator.rectify(frame.image, quad: quad, size: size)
        guard let image = context.createCGImage(screen, from: CGRect(origin: .zero, size: size)) else { return nil }
        lastAskedAt = frame.time
        let thumb = Self.thumbnail(image)
        defer { lastThumb = thumb }
        let identify = identifyNow
        if !identify, let last = lastThumb, let v = lastVerdict, Self.difference(last, thumb) < options.unchangedBelow {
            stats.reusedAnswers += 1
            var again = v
            again.time = frame.time
            again.seconds = 0
            again.reused = true
            return .reuse(again)
        }
        let card = self.card
        // Not for live sports (the scorebug decides), and not on-demand (there only the ad counter starts a break).
        let check = options.sameProgramCheck && card != nil && card?.kind != .liveSports && card?.mode == .live
        return .ask(Question(image: image, time: frame.time,
                             context: card?.promptContext(audio: audioClasses, counterVisible: tracker.counterText != nil),
                             identify: identify,
                             reference: check ? references.last?.image : nil,
                             title: card?.title))
    }

    private func identifyDue(at t: Double, phase: AdBreakTracker.Phase) -> Bool {
        guard userCard == nil else { return false }
        if phase == .unsure { unsureSince = unsureSince ?? t } else { unsureSince = nil }
        if identifyAnswers.count < options.identifyAtStart { return true }
        if let u = unsureSince, t - u >= options.reidentifyWhenUnsure, (lastIdentifyAt.map { t - $0 >= options.reidentifyWhenUnsure } ?? true) {
            return true
        }
        if phase == .program, let last = lastIdentifyAt, t - last >= options.identifyEvery { return true }
        return false
    }

    /// Runs one round of questions (no pipeline state is touched here, so it can run in the background).
    private static func ask(_ q: Question, judge: ScreenJudge) async -> Answer {
        var a = Answer()
        await judge.setContext(q.context)
        do {
            var v = try await judge.judge(q.image, at: q.time)
            if v.label != .program, let reference = q.reference, let title = q.title {
                a.sameChecked = true
                if (try? await judge.sameProgram(reference: reference, current: q.image, title: title)) == true {
                    // Same program (a sketch or parody): don't count this AD.
                    v = JudgeVerdict(label: .program, confidence: 0.6, clues: "Same program as earlier: " + v.clues,
                                     time: v.time, seconds: v.seconds, cues: v.cues)
                    a.overridden = true
                }
            }
            a.verdict = v
        } catch {
            a.error = error.localizedDescription
        }
        if q.identify {
            a.identifyAsked = true
            a.identified = try? await judge.identify(q.image)
        }
        return a
    }

    // MARK: - Results

    private func finish(_ frame: AnalysisFrame, quad: ScreenQuad?, reused: JudgeVerdict?, answer: Answer?,
                        input: CGImage?, started: Date) -> Output {
        let t = frame.time
        if let a = answer {
            if a.verdict != nil || a.error != nil { stats.judgeCalls += 1 }
            if a.sameChecked { stats.sameProgramChecks += 1 }
            if a.overridden {
                stats.sameProgramOverrides += 1
                events.append(StatusEvent(time: t, message: "Model said AD; same-program check says it's part of the show"))
            }
            if a.identifyAsked {
                stats.identifyCalls += 1
                lastIdentifyAt = t
                if let c = a.identified { addIdentifyAnswer(c, at: t) }
            }
        }
        let verdict = reused ?? answer?.verdict
        var trackerOut: AdBreakTracker.Output
        if let v = verdict {
            if !v.reused { lastVerdict = v }
            let audience = audioClasses.contains { $0.contains("laugh") || $0.contains("applause") }
            if v.cues.adBadge == true, v.label == .ad, v.confidence >= 0.8, !v.reused {
                tracker.addCounter("Ad badge (seen by the model)", remainingSeconds: nil, at: t)
            }
            trackerOut = tracker.add(v, matchesProgram: matchesProgram(v.cues.programHint ?? v.clues), audience: audience)
            if trackerOut.phase == .program, v.label == .program, v.confidence >= 0.8, !v.reused, let image = input,
               references.last.map({ t - $0.time >= options.referenceEvery }) ?? true {
                references.append((t, image))
                if references.count > options.referenceFrames { references.removeFirst() }
            }
        } else {
            trackerOut = tracker.output(at: t)
        }
        if trackerOut.phase != lastPhase {
            events.append(StatusEvent(time: t, message: "\(lastPhase.rawValue) → \(trackerOut.phase.rawValue): \(trackerOut.reason)"))
            lastPhase = trackerOut.phase
        }
        var muteEvent: MuteEvent?
        if let db = frame.audioLevelDB {
            sound.update(db: db, at: t)
            muteEvent = muteDetector.update(db: db, at: t)
            if let e = muteEvent {
                events.append(StatusEvent(time: t, message: e.change == .muted ? "You muted the TV" : "You unmuted the TV"))
            }
        }
        let (soundState, _, _) = sound.state(muteIconVisible: nil)
        return Output(time: t, tracker: trackerOut, verdict: verdict, latestVerdict: lastVerdict,
                      judgeError: answer?.error, judgeInput: input, screenStatus: locator.status, screenQuad: quad,
                      cameraPreview: cameraPreview(frame.image), card: card, audioClasses: audioClasses,
                      sound: soundState, soundLevelDB: sound.levelDB, muteEvent: muteEvent, stats: stats,
                      processingSeconds: Date().timeIntervalSince(started), scannedText: scannedText,
                      straightened: straightened(frame, quad: quad), judgePaused: judgePaused)
    }

    private func straightened(_ frame: AnalysisFrame, quad: ScreenQuad?) -> CGImage? {
        guard let w = options.straightenedWidth, quad != nil else { return nil }
        let size = CGSize(width: w, height: (w * 9 / 16).rounded())
        let screen = locator.rectify(frame.image, quad: quad, size: size)
        return context.createCGImage(screen, from: CGRect(origin: .zero, size: size))
    }

    /// The ad counter decides (on-demand), so the model isn't asked program-vs-ad.
    private var judgePaused: Bool { options.pauseJudgeWhenCounterDecides && tracker.mode == .onDemand }

    // MARK: - Program card

    private func addIdentifyAnswer(_ c: ProgramCard, at t: Double) {
        identifyAnswers.append(c)
        if identifyAnswers.count > 7 { identifyAnswers.removeFirst() }
        guard identifyAnswers.count >= min(2, options.identifyAtStart), let voted = ProgramCard.vote(identifyAnswers),
              voted != modelCard else { return }
        let changedTitle = voted.title.lowercased() != modelCard?.title.lowercased()
        if changedTitle, modelCard != nil { tracker.resetCounterGate() }  // a different program: re-learn its ads
        modelCard = voted
        if changedTitle, userCard == nil {
            events.append(StatusEvent(time: t, message: "Watching: \(voted.title) (\(voted.kind.rawValue), \(voted.mode.rawValue))"))
        }
        applyCard(at: t)
    }

    private func applyCard(at t: Double) {
        tracker.card = card
        if let mode = card?.mode, mode != lastMode {
            if lastMode != nil { events.append(StatusEvent(time: t, message: "Mode: \(mode.rawValue)")) }
            lastMode = mode
        }
    }

    /// Whether a model hint names the same program (enough shared words).
    func matchesProgram(_ hint: String?) -> Bool {
        guard let hint, let id = card?.title else { return false }
        func words(_ s: String) -> Set<String> {
            Set(s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init).filter { $0.count >= 3 })
        }
        let a = words(hint), b = words(id)
        guard !a.isEmpty, !b.isEmpty else { return false }
        return Double(a.intersection(b).count) / Double(min(a.count, b.count)) >= 0.5
    }

    // MARK: - Images

    private func cameraPreview(_ image: CIImage) -> CGImage? {
        guard let width = options.cameraPreviewWidth else { return nil }
        let e = image.extent
        guard e.width > 0 else { return nil }
        let scale = width / e.width
        let scaled = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: width, height: (e.height * scale).rounded()))
    }

    /// A 32x18 grayscale thumbnail, for "has the picture changed?".
    static func thumbnail(_ image: CGImage) -> [Float] {
        let w = 32, h = 18
        var bytes = [UInt8](repeating: 0, count: w * h)
        bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        }
        return bytes.map { Float($0) / 255 }
    }

    static func difference(_ a: [Float], _ b: [Float]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 1 }
        return Double(zip(a, b).reduce(Float(0)) { $0 + abs($1.0 - $1.1) }) / Double(a.count)
    }
}

/// One background round of questions at a time; its answer is handed to the next frame.
final class AskState: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false
    private var answer: Any?
    func tryStart() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !inFlight else { return false }
        inFlight = true
        return true
    }
    func finish(_ a: Any) { lock.lock(); answer = a; inFlight = false; lock.unlock() }
    func take<T>() -> T? {
        lock.lock(); defer { lock.unlock() }
        defer { answer = nil }
        return answer as? T
    }
}

/// Sam's program card, set from the UI thread and picked up on the next frame.
final class CardBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ProgramCard??
    func set(_ c: ProgramCard?) { lock.lock(); value = .some(c); lock.unlock() }
    func take() -> ProgramCard?? {
        lock.lock(); defer { lock.unlock() }
        defer { value = nil }
        return value
    }
}
