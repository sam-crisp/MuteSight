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
        /// Size of the straightened screen used for OCR and the preview.
        public var screenSize = CGSize(width: 1920, height: 1080)
        /// Size of the grayscale image used by the logo and score bar detectors.
        public var overlaySize = (width: 192, height: 108)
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
        public var processingSeconds: Double
    }

    public var options: Options
    public let engine: StatusEngine
    public let locator: ScreenLocator
    public let logos = OverlayDetector(regions: OverlayDetector.Region.logoCorners)
    public let scoreBars = OverlayDetector(regions: OverlayDetector.Region.scoreBars)
    public let textReader = TextReader()
    public let markerScanner: MarkerScanner
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var lastOCR = -Double.infinity
    private var lastPhase: StatusSnapshot.Phase = .unsure

    public init(options: Options = Options(), engine: StatusEngine = StatusEngine(), locator: ScreenLocator = ScreenLocator()) {
        self.options = options
        self.engine = engine
        self.locator = locator
        self.markerScanner = MarkerScanner()
    }

    public func process(_ frame: AnalysisFrame) -> Output {
        let started = Date()
        let quad = locator.locate(frame.image, at: frame.time)
        let screen = locator.rectify(frame.image, quad: quad, size: options.screenSize)
        let cgScreen = context.createCGImage(screen, from: CGRect(origin: .zero, size: options.screenSize))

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

        let signals = FrameSignals(time: frame.time, text: text, markerText: markerText, logoScore: logo.best,
                                   scoreBarScore: bar.best, audioLevelDB: frame.audioLevelDB)
        let snapshot = engine.ingest(signals)
        lastPhase = snapshot.phase
        return Output(snapshot: snapshot, signals: signals, screen: cgScreen, screenFound: quad != nil,
                      logo: logo, scoreBar: bar, scannedZones: zones, processingSeconds: Date().timeIntervalSince(started))
    }
}
