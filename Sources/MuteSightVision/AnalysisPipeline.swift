import CoreGraphics
import CoreImage
import Foundation
import MuteSightCore
import Vision

/// Reads on-screen text with Vision (on device, offline).
public final class TextReader {
    public var accurate = true
    public init() {}

    public func read(_ image: CGImage) -> [TextItem] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.012
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let b = observation.boundingBox  // bottom-left origin
            return TextItem(text: candidate.string,
                            box: NormRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height),
                            confidence: Double(candidate.confidence))
        }
    }
}

enum GrayRenderer {
    /// Draws a CGImage into a small grayscale buffer (row 0 = top).
    static func render(_ image: CGImage, width: Int, height: Int) -> GrayImage {
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width, space: CGColorSpaceCreateDeviceGray(),
                                      bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            ctx.interpolationQuality = .medium
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        return GrayImage(width: width, height: height, pixels: bytes.map { Float($0) / 255 })
    }
}

/// Runs every detector on each frame and feeds the status engine.
public final class AnalysisPipeline {
    public struct Options: Sendable {
        /// Run full-screen OCR at most this often (seconds). It only feeds backup cues (promo words, game clock);
        /// the corner marker scan runs every frame.
        public var ocrInterval = 2.0
        /// Read the corners for ad counters and Skip / Continue buttons.
        public var scanMarkers = true
        /// Fingerprint the screen this often (seconds), to match and grow the library.
        public var fingerprintInterval = 0.5
        public var useFingerprints = true
        /// Save at most one fingerprint of each kind this often (seconds).
        public var saveAdEvery = 1.0
        public var saveContentEvery = 5.0
        /// Skip ad fingerprints for this long after an ad label starts.
        public var adOnsetSkipSeconds = 2.0
        /// Size of the straightened screen used for OCR and the preview.
        public var screenSize = CGSize(width: 1920, height: 1080)
        /// Size of the grayscale image used by the logo and score bar detectors.
        public var overlaySize = (width: 192, height: 108)
        /// Ask the judge (vision-language model) about the straightened screen this often (seconds).
        public var judgeInterval = 2.0
        /// Size of the image the judge sees: the straightened screen, 768 px on the long side.
        public var judgeSize = CGSize(width: 768, height: 432)
        /// Also return a small picture of the whole camera frame (for drawing the TV outline on a live view).
        public var cameraPreviewWidth: CGFloat? = nil
        public init() {}
    }

    /// Everything one frame produced, for the UI and the replay tool.
    public struct Output {
        public var snapshot: StatusSnapshot
        public var signals: FrameSignals
        public var screen: CGImage?
        public var screenFound: Bool
        public var logo: OverlayDetector.Result
        public var scoreBar: OverlayDetector.Result
        /// Corners the marker scanner read this frame.
        public var scannedZones: [ScreenZone]
        /// Nearest saved ad and show distances, when fingerprinted this frame (for tuning).
        public var nearestAd: Double?
        public var nearestContent: Double?
        public var processingSeconds: Double
        /// The image sent to the judge this frame (exactly what the model sees), if one was sent.
        public var judgeInput: CGImage?
        /// The judge's latest answer and its latest failure, for the UI.
        public var latestVerdict: JudgeVerdict?
        public var judgeError: String?
        /// Whether the screen locator has locked onto the TV.
        public var screenStatus: ScreenLocator.Status
        /// The TV outline in the camera frame (Core Image / Vision normalized coordinates), and a small picture of the
        /// whole camera frame when `Options.cameraPreviewWidth` is set.
        public var screenQuad: ScreenQuad?
        public var cameraPreview: CGImage?
    }

    public var options: Options
    public let engine: StatusEngine
    public let locator: ScreenLocator
    public let logos = OverlayDetector(regions: OverlayDetector.Region.logoCorners)
    public let scoreBars = OverlayDetector(regions: OverlayDetector.Region.scoreBars)
    public let textReader = TextReader()
    public let markerScanner: MarkerScanner
    public let library: FingerprintLibrary
    private var recentPrints: [(time: Double, print: VNFeaturePrintObservation, overlaysUp: Bool)] = []
    /// When the current run of ad labels began; the first moments of a break are not saved (the cut may not have
    /// happened yet on screen when the counter is first read).
    private var adLabelSince: Double?
    private var lastPrintAt = -Double.infinity
    private var lastSaved: [FrameLabel.Kind: Double] = [:]
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var lastOCR = -Double.infinity
    private var lastPhase: StatusSnapshot.Phase = .unsure
    /// Optional vision-language model. In `process` it runs in the background (at most one call in flight) and its
    /// latest verdict is used when it arrives; `processAwaitingJudge` waits for it, so replays are deterministic.
    public var judge: ScreenJudge?
    private let judgeState = JudgeState()

    public init(options: Options = Options(), engine: StatusEngine = StatusEngine(), locator: ScreenLocator = ScreenLocator(),
                library: FingerprintLibrary = FingerprintLibrary()) {
        self.library = library
        self.options = options
        self.engine = engine
        self.locator = locator
        self.markerScanner = MarkerScanner()
    }

    /// Analyzes one frame. A judge, if set, runs in the background; its verdict joins a later frame.
    public func process(_ frame: AnalysisFrame) -> Output {
        let started = Date()
        let prep = prepare(frame)
        var judgeInput: CGImage?
        if let judge, let input = judgeImage(prep, at: frame.time), judgeState.tryStart(at: frame.time, interval: options.judgeInterval) {
            judgeInput = input
            let state = judgeState
            let time = frame.time
            Task.detached(priority: .utility) {
                do { state.finish(verdict: try await judge.judge(input, at: time), error: nil) }
                catch { state.finish(verdict: nil, error: error.localizedDescription) }
            }
        }
        return finish(frame, prep, judgeVerdict: judgeState.takeNew(), judgeInput: judgeInput, started: started)
    }

    /// Like `process`, but when the judge is due it waits for the verdict and uses it on this same frame.
    public func processAwaitingJudge(_ frame: AnalysisFrame) async -> Output {
        let started = Date()
        let prep = prepare(frame)
        var verdict: JudgeVerdict?
        var judgeInput: CGImage?
        if let judge, let input = judgeImage(prep, at: frame.time), judgeState.tryStart(at: frame.time, interval: options.judgeInterval) {
            judgeInput = input
            do { judgeState.finish(verdict: try await judge.judge(input, at: frame.time), error: nil) }
            catch { judgeState.finish(verdict: nil, error: error.localizedDescription) }
            verdict = judgeState.takeNew()
        }
        return finish(frame, prep, judgeVerdict: verdict, judgeInput: judgeInput, started: started)
    }

    private func cameraPreview(_ image: CIImage) -> CGImage? {
        guard let width = options.cameraPreviewWidth else { return nil }
        let e = image.extent
        guard e.width > 0 else { return nil }
        let scale = width / e.width
        let scaled = image.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        return context.createCGImage(scaled, from: CGRect(x: 0, y: 0, width: width, height: (e.height * scale).rounded()))
    }

    private struct Prepared {
        var quad: ScreenQuad?
        var screen: CIImage
        var cgScreen: CGImage?
    }

    private func prepare(_ frame: AnalysisFrame) -> Prepared {
        let quad = locator.locate(frame.image, at: frame.time)
        let screen = locator.rectify(frame.image, quad: quad, size: options.screenSize)
        return Prepared(quad: quad, screen: screen,
                        cgScreen: context.createCGImage(screen, from: CGRect(origin: .zero, size: options.screenSize)))
    }

    /// The straightened screen at the judge's size, when a TV has been found (never the whole camera frame).
    private func judgeImage(_ prep: Prepared, at time: Double) -> CGImage? {
        guard prep.quad != nil else { return nil }
        let size = options.judgeSize
        let scaled = prep.screen.transformed(by: CGAffineTransform(scaleX: size.width / options.screenSize.width,
                                                                   y: size.height / options.screenSize.height))
        return context.createCGImage(scaled, from: CGRect(origin: .zero, size: size))
    }

    private func finish(_ frame: AnalysisFrame, _ prep: Prepared, judgeVerdict: JudgeVerdict?, judgeInput: CGImage?,
                        started: Date) -> Output {
        let quad = prep.quad
        let cgScreen = prep.cgScreen

        var logo = OverlayDetector.Result(scores: [:], maskFractions: [:])
        var bar = OverlayDetector.Result(scores: [:], maskFractions: [:])
        var text: [TextItem]?
        var markerText: [TextItem]?
        var zones: [ScreenZone] = []
        if options.scanMarkers {
            // Straighten again at the scanner's larger size, straight from the camera frame, so corner text keeps
            // all the detail the camera captured. Core Image only renders the corners that are cut out.
            let zoomed = locator.rectify(frame.image, quad: quad, size: markerScanner.renderSize)
            let scan = markerScanner.scan(zoomed, at: frame.time)
            markerText = scan.items
            zones = scan.zones
        }
        if let cgScreen {
            let gray = GrayRenderer.render(cgScreen, width: options.overlaySize.width, height: options.overlaySize.height)
            // Don't learn overlays during an ad: the streaming "Ad" badge would be learned as a logo.
            let learn = lastPhase != .ad
            logo = logos.process(gray, learn: learn)
            bar = scoreBars.process(gray, learn: learn)
            if frame.time - lastOCR >= options.ocrInterval {
                lastOCR = frame.time
                text = textReader.read(cgScreen)
            }
        }

        var print: VNFeaturePrintObservation?
        var match: FingerprintMatch?
        var nearestAd: Double?, nearestContent: Double?
        if options.useFingerprints, let cgScreen, frame.time - lastPrintAt >= options.fingerprintInterval {
            lastPrintAt = frame.time
            print = FingerprintLibrary.featurePrint(of: cgScreen)
            if let print {
                let n = library.nearest(print, at: frame.time)
                nearestAd = n.ad?.0
                nearestContent = n.content?.0
                match = library.match(print, at: frame.time)
                let overlaysUp = (logo.best ?? 0) > 0.5 && (bar.best ?? (logo.best ?? 0)) > 0.5
                recentPrints.append((frame.time, print, overlaysUp))
                recentPrints.removeAll { $0.time < frame.time - 20 }
            }
        }

        let signals = FrameSignals(time: frame.time, text: text, markerText: markerText, logoScore: logo.best,
                                   scoreBarScore: bar.best, audioLevelDB: frame.audioLevelDB,
                                   fingerprint: match, fingerprintChecked: print != nil, judge: judgeVerdict)
        let snapshot = engine.ingest(signals)
        learn(from: snapshot, print: print, at: frame.time)
        lastPhase = snapshot.phase
        return Output(snapshot: snapshot, signals: signals, screen: cgScreen, screenFound: quad != nil,
                      logo: logo, scoreBar: bar, scannedZones: zones, nearestAd: nearestAd, nearestContent: nearestContent,
                      processingSeconds: Date().timeIntervalSince(started), judgeInput: judgeInput,
                      latestVerdict: judgeState.latest, judgeError: judgeState.lastError, screenStatus: locator.status,
                      screenQuad: quad, cameraPreview: cameraPreview(frame.image))
    }

    /// Grows the fingerprint library from the engine's labels (ad counter, overlays gone, Sam's presses).
    private func learn(from snapshot: StatusSnapshot, print: VNFeaturePrintObservation?, at t: Double) {
        guard options.useFingerprints else { return }
        if let retro = snapshot.retroLabel {
            // Frames where the show's overlays were plainly up are not taught as ads.
            for p in recentPrints where p.time >= retro.from && p.time <= retro.to && !(retro.label.kind == .ad && p.overlaysUp) {
                library.add(p.print, label: retro.label, at: p.time)
            }
        }
        if snapshot.frameLabel?.kind == .ad { adLabelSince = adLabelSince ?? t } else { adLabelSince = nil }
        guard let print, let label = snapshot.frameLabel else { return }
        if label.kind == .ad {
            if t - (adLabelSince ?? t) < options.adOnsetSkipSeconds { return }
            if recentPrints.last?.time == t, recentPrints.last?.overlaysUp == true { return }
        }
        let every = label.kind == .ad ? options.saveAdEvery : options.saveContentEvery
        guard t - (lastSaved[label.kind] ?? -Double.infinity) >= every else { return }
        lastSaved[label.kind] = t
        library.add(print, label: label, at: t)
    }
}

/// Judge bookkeeping shared with the background task: one call in flight, newest verdict delivered once.
final class JudgeState: @unchecked Sendable {
    private let lock = NSLock()
    private var inFlight = false
    private var lastStart = -Double.infinity
    private var fresh: JudgeVerdict?
    private(set) var latest: JudgeVerdict?
    private(set) var lastError: String?

    func tryStart(at t: Double, interval: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard !inFlight, t - lastStart >= interval else { return false }
        inFlight = true
        lastStart = t
        return true
    }

    func finish(verdict: JudgeVerdict?, error: String?) {
        lock.lock(); defer { lock.unlock() }
        inFlight = false
        if let verdict { fresh = verdict; latest = verdict; lastError = nil }
        if let error { lastError = error }
    }

    func takeNew() -> JudgeVerdict? {
        lock.lock(); defer { lock.unlock() }
        defer { fresh = nil }
        return fresh
    }
}
