import CoreGraphics
import CoreImage
import Foundation
import MuteSightCore

/// The lightweight, model-only pipeline: find and lock the TV, and every few seconds ask a vision-language model
/// whether it's showing the program or an ad. The decision comes only from `AdBreakTracker` fed by the model's
/// verdicts; no OCR, overlay detectors or fingerprints run here. The room's sound level is still tracked (cheap) so
/// the sound dot and mute-press feedback keep working.
///
/// Saving work:
/// - The model runs only while the TV is locked.
/// - It's asked every `programInterval` s while the program is confidently on, every `suspiciousInterval` s otherwise.
/// - If the TV picture has barely changed since the last question, the last answer is reused (no model call).
public final class ModelPipeline {
    public struct Options: Sendable {
        public var programInterval = 5.0
        public var suspiciousInterval = 2.0
        /// Size of the image the model sees (the straightened TV). 512 px matched 768 px on IMG_2662 (100% of model
        /// answers right either way) at 0.72 s instead of 1.16 s per answer.
        public var judgeSize = CGSize(width: 512, height: 288)
        /// Mean absolute difference (0...1) of a tiny gray thumbnail below which the picture counts as unchanged.
        public var unchangedBelow = 0.015
        /// How often to settle the program identity from the model's hints (seconds).
        public var identityEvery = 60.0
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
        public var programIdentity: String?
        public var sound: SoundEstimator.State
        public var soundLevelDB: Double?
        /// Sam pressed mute or unmute (heard as a sharp change in the room's loudness).
        public var muteEvent: MuteEvent?
        public var modelCalls: Int
        public var reusedAnswers: Int
        public var processingSeconds: Double
    }

    public var options: Options
    public let locator: ScreenLocator
    public var judge: ScreenJudge?
    public private(set) var tracker = AdBreakTracker()
    public private(set) var events: [StatusEvent] = []
    public private(set) var modelCalls = 0
    public private(set) var reusedAnswers = 0
    public private(set) var programIdentity: String?

    private let context = CIContext(options: [.cacheIntermediates: false])
    private let state = JudgeState()
    private var lastAskedAt = -Double.infinity
    private var lastThumb: [Float]?
    private var lastVerdict: JudgeVerdict?
    private var hints: [(time: Double, hint: String)] = []
    private var lastAskedImage: CGImage?
    private let pendingDescription = DescriptionBox()
    private var lastIdentityAt: Double?
    private var lastPhase: AdBreakTracker.Phase = .unsure
    private var sound = SoundEstimator()
    private var muteDetector = MuteStepDetector()

    public init(options: Options = Options(), locator: ScreenLocator = ScreenLocator(), judge: ScreenJudge? = nil) {
        self.options = options
        self.locator = locator
        self.judge = judge
    }

    /// The judge runs in the background; its answer is used on a later frame.
    public func process(_ frame: AnalysisFrame) -> Output {
        let started = Date()
        let quad = locator.locate(frame.image, at: frame.time)
        var input: CGImage?
        var verdict: JudgeVerdict?
        if let ask = prepareQuestion(frame, quad: quad) {
            switch ask {
            case .reuse(let v): verdict = v
            case .ask(let image):
                input = image
                if let judge, state.tryStart(at: frame.time, interval: 0) {
                    modelCalls += 1
                    let st = state, time = frame.time
                    Task.detached(priority: .utility) {
                        do { st.finish(verdict: try await judge.judge(image, at: time), error: nil) }
                        catch { st.finish(verdict: nil, error: error.localizedDescription) }
                    }
                }
            }
        }
        if verdict == nil { verdict = state.takeNew() }
        let out = finish(frame, quad: quad, verdict: verdict, input: input, started: started)
        if let judge, let image = identityImageIfDue(out) {
            modelCalls += 1
            let box = pendingDescription
            Task.detached(priority: .utility) { box.set(try? await judge.describeProgram(image)) }
        }
        return out
    }

    /// Waits for the model when it's asked, so a replay gives the same answers every time.
    public func processAwaitingJudge(_ frame: AnalysisFrame) async -> Output {
        let started = Date()
        let quad = locator.locate(frame.image, at: frame.time)
        var input: CGImage?
        var verdict: JudgeVerdict?
        if let ask = prepareQuestion(frame, quad: quad) {
            switch ask {
            case .reuse(let v): verdict = v
            case .ask(let image):
                input = image
                if let judge, state.tryStart(at: frame.time, interval: 0) {
                    modelCalls += 1
                    do { state.finish(verdict: try await judge.judge(image, at: frame.time), error: nil) }
                    catch { state.finish(verdict: nil, error: error.localizedDescription) }
                    verdict = state.takeNew()
                }
            }
        }
        let out = finish(frame, quad: quad, verdict: verdict, input: input, started: started)
        if let judge, let image = identityImageIfDue(out) {
            modelCalls += 1
            pendingDescription.set(try? await judge.describeProgram(image))
        }
        return out
    }

    /// While the program is confidently on, ask "what program is this?" about once a minute.
    private func identityImageIfDue(_ out: Output) -> CGImage? {
        guard let v = out.verdict, !v.reused, v.label == .program, v.confidence >= 0.7, out.tracker.phase == .program,
              let image = lastAskedImage else { return nil }
        if let last = lastIdentityAt, out.time - last < options.identityEvery { return nil }
        lastIdentityAt = out.time
        return image
    }

    private enum Question { case ask(CGImage), reuse(JudgeVerdict) }

    /// Whether to ask the model on this frame, and with what image (or reuse the last answer).
    private func prepareQuestion(_ frame: AnalysisFrame, quad: ScreenQuad?) -> Question? {
        guard judge != nil, quad != nil, locator.status == .locked else { return nil }
        let out = tracker.output(at: frame.time)
        let calm = out.phase == .program && out.evidence < -0.3
        let interval = calm ? options.programInterval : options.suspiciousInterval
        guard frame.time - lastAskedAt >= interval else { return nil }
        let size = options.judgeSize
        let screen = locator.rectify(frame.image, quad: quad, size: size)
        guard let image = context.createCGImage(screen, from: CGRect(origin: .zero, size: size)) else { return nil }
        lastAskedAt = frame.time
        let thumb = Self.thumbnail(image)
        defer { lastThumb = thumb }
        if let last = lastThumb, let v = lastVerdict, Self.difference(last, thumb) < options.unchangedBelow {
            reusedAnswers += 1
            var again = v
            again.time = frame.time
            again.seconds = 0
            again.reused = true
            return .reuse(again)
        }
        lastAskedImage = image
        return .ask(image)
    }

    private func finish(_ frame: AnalysisFrame, quad: ScreenQuad?, verdict: JudgeVerdict?, input: CGImage?,
                        started: Date) -> Output {
        let t = frame.time
        if let description = pendingDescription.take() { settleIdentity(description, at: t) }
        var trackerOut: AdBreakTracker.Output
        if let v = verdict {
            if !v.reused { lastVerdict = v }
            trackerOut = tracker.add(v, matchesProgram: matchesProgram(v.cues.programHint ?? v.clues))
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
        return Output(time: t, tracker: trackerOut, verdict: verdict, latestVerdict: lastVerdict ?? state.latest,
                      judgeError: state.lastError, judgeInput: input, screenStatus: locator.status, screenQuad: quad,
                      cameraPreview: cameraPreview(frame.image), programIdentity: programIdentity,
                      sound: soundState, soundLevelDB: sound.levelDB, muteEvent: muteEvent,
                      modelCalls: modelCalls, reusedAnswers: reusedAnswers,
                      processingSeconds: Date().timeIntervalSince(started))
    }

    // MARK: - Program identity

    private func settleIdentity(_ description: String?, at t: Double) {
        guard let description, description.count >= 3 else { return }
        hints.append((t, description))
        hints.removeAll { t - $0.time > 600 }
        // The most common description over the last ten minutes (ties: the latest).
        var counts: [String: (count: Int, latest: Double, original: String)] = [:]
        for h in hints {
            let key = h.hint.lowercased()
            let c = counts[key]
            counts[key] = ((c?.count ?? 0) + 1, h.time, h.hint)
        }
        guard let top = counts.values.max(by: { ($0.count, $0.latest) < ($1.count, $1.latest) }),
              top.original != programIdentity else { return }
        // Keep the current identity unless another description has been given more often.
        if let current = programIdentity, let c = counts[current.lowercased()], c.count >= top.count { return }
        let best = top.original
        programIdentity = best
        tracker.programIdentity = best
        events.append(StatusEvent(time: t, message: "Watching: \(best)"))
        if let judge { Task { await judge.setProgramIdentity(best) } }
    }

    /// Whether a model hint names the same program (enough shared words).
    func matchesProgram(_ hint: String?) -> Bool {
        guard let hint, let id = programIdentity else { return false }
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

/// The latest "what program is this?" answer, handed from the background task to the next frame.
final class DescriptionBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String??
    func set(_ v: String?) { lock.lock(); value = .some(v); lock.unlock() }
    func take() -> String? {
        lock.lock(); defer { lock.unlock() }
        defer { value = nil }
        return value ?? nil
    }
}
