import CoreGraphics
import CoreImage
import Foundation
import MuteSightCore
import Vision

/// Reads the screen corners up close, where players draw ad counters and Skip / Continue buttons.
///
/// A counter is small (often 2-3% of the screen height), so a full-screen OCR pass at 1920 px misses or garbles it.
/// Cropping one corner and reading it on its own makes that text about four times larger to Vision.
///
/// Scheduling, so each frame stays cheap:
/// - "Hot" zones, where a marker was read in the last `hotSeconds`, are read every frame.
/// - One more zone per frame comes from a rotation that favors the corners most services use.
public final class MarkerScanner {
    /// How long a zone stays hot after a marker was read there.
    public var hotSeconds = 20.0
    /// Rotation order. Top-right and bottom-right come up twice: most counters and nearly all Skip buttons live there.
    public var rotation: [ScreenZone] = [.topRight, .bottomRight, .topLeft, .topRight, .bottomRight, .bottomLeft]
    /// Size the straightened screen is rendered at before a corner is cut out.
    public var renderSize = CGSize(width: 3840, height: 2160)

    private var hot: [ScreenZone: Double] = [:]
    private var next = 0
    private let context: CIContext

    public init(context: CIContext = CIContext(options: [.cacheIntermediates: false])) {
        self.context = context
    }

    /// Zones to read at `time`.
    public func zones(at time: Double) -> [ScreenZone] {
        var zones = ScreenZone.allCases.filter { z in hot[z].map { time - $0 <= hotSeconds } ?? false }
        // One rotating zone that isn't already hot (skip ahead at most one full rotation).
        for _ in 0..<rotation.count {
            let z = rotation[next % rotation.count]
            next += 1
            if !zones.contains(z) {
                zones.append(z)
                break
            }
        }
        return zones
    }

    /// Reads the chosen zones of `screen` (a straightened screen image of any size, origin at 0,0) and returns the
    /// text in full-screen, top-left normalized coordinates.
    public func scan(_ screen: CIImage, at time: Double) -> (items: [TextItem], zones: [ScreenZone]) {
        let e = screen.extent
        guard e.width > 0, e.height > 0 else { return ([], []) }
        let scaled = screen.transformed(by: CGAffineTransform(scaleX: renderSize.width / e.width,
                                                              y: renderSize.height / e.height))
        let zones = zones(at: time)
        var items: [TextItem] = []
        for zone in zones {
            let r = zone.rect
            // Core Image has a bottom-left origin.
            let ciRect = CGRect(x: r.x * renderSize.width, y: (1 - r.y - r.height) * renderSize.height,
                                width: r.width * renderSize.width, height: r.height * renderSize.height).integral
            guard let crop = context.createCGImage(scaled, from: ciRect) else { continue }
            let found = Self.read(crop).map { item -> TextItem in
                var out = item
                out.box = NormRect(x: r.x + item.box.x * r.width, y: r.y + item.box.y * r.height,
                                   width: item.box.width * r.width, height: item.box.height * r.height)
                return out
            }
            if !MarkerParser.parse(found).isEmpty || (hot[zone] != nil && found.contains { ScreenTextParser.countdownSeconds($0.text) != nil }) {
                hot[zone] = time
            }
            items += found
        }
        return (items, zones)
    }

    static func read(_ image: CGImage) -> [TextItem] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = 0.03
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let b = observation.boundingBox  // bottom-left origin, relative to the crop
            return TextItem(text: candidate.string,
                            box: NormRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height),
                            confidence: Double(candidate.confidence))
        }
    }
}
