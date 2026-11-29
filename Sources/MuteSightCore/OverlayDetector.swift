import Foundation

/// A small grayscale image, row 0 at the top. Values 0...1.
public struct GrayImage: Sendable {
    public let width: Int
    public let height: Int
    public var pixels: [Float]

    public init(width: Int, height: Int, pixels: [Float]) {
        precondition(pixels.count == width * height, "pixel count must be width * height")
        self.width = width
        self.height = height
        self.pixels = pixels
    }

    public init(width: Int, height: Int, fill: Float = 0) {
        self.init(width: width, height: height, pixels: Array(repeating: fill, count: width * height))
    }

    @inline(__always) public subscript(x: Int, y: Int) -> Float {
        get { pixels[y * width + x] }
        set { pixels[y * width + x] = newValue }
    }

    /// Edge strength |dx| + |dy| with a 3x3 max (dilation), so a one-pixel camera wobble still lines up.
    public func edgeMap() -> [Float] {
        var edges = [Float](repeating: 0, count: width * height)
        guard width > 2, height > 2 else { return edges }
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let dx = self[x + 1, y] - self[x - 1, y]
                let dy = self[x, y + 1] - self[x, y - 1]
                edges[y * width + x] = min(1, abs(dx) + abs(dy))
            }
        }
        var dilated = edges
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                var m: Float = 0
                for j in -1...1 { for i in -1...1 { m = max(m, edges[(y + j) * width + x + i]) } }
                dilated[y * width + x] = m
            }
        }
        return dilated
    }
}

/// Finds graphics that stay put while the picture moves underneath them (a network logo, a score bar), then reports
/// how strongly they are present in each new frame. Ads and promos usually drop these overlays.
///
/// How it works: for every pixel in the watched regions it keeps a slow running average of edge strength. Moving
/// content averages out; a static overlay keeps strong edges in the same place. Those pixels become the overlay's
/// "mask". Presence = the share of mask pixels that still show an edge now, minus the share of the region's other
/// pixels that do (so a busy picture, like an ad full of texture, doesn't read as the logo being there).
///
/// It only keeps learning while the overlay is present (or during warm-up), so a long ad break doesn't erase it.
public final class OverlayDetector {
    public struct Region: Sendable {
        public var name: String
        public var rect: NormRect
        public init(name: String, rect: NormRect) {
            self.name = name
            self.rect = rect
        }
    }

    public struct Config: Sendable {
        /// Weight of each new frame in the running edge average (0.03 ≈ the last 30 analyzed frames).
        public var learningRate: Float = 0.03
        /// Frames to learn from unconditionally before trusting the mask.
        public var warmupFrames = 24
        /// A pixel joins the mask when its average edge strength is above this.
        public var maskThreshold: Float = 0.22
        /// Minimum mask size, as a share of the region's pixels, before the region counts as "learned".
        public var minMaskFraction: Double = 0.004
        /// Mask size above which the region is probably just busy content (crowds, grass texture), not an overlay.
        public var maxMaskFraction: Double = 0.45
        /// Keep learning after warm-up only while presence is at least this.
        public var keepLearningAbove: Double = 0.6
        public init() {}
    }

    public let regions: [Region]
    public var config: Config
    public private(set) var framesSeen = 0
    private var average: [[Float]]          // per region, running edge average
    private var bounds: [(x0: Int, y0: Int, x1: Int, y1: Int)] = []
    private var size: (w: Int, h: Int)?

    public init(regions: [Region], config: Config = Config()) {
        self.regions = regions
        self.config = config
        self.average = Array(repeating: [], count: regions.count)
    }

    /// Per-region presence 0...1, or nil for a region that has not learned an overlay yet.
    public struct Result: Sendable {
        public var scores: [String: Double]
        public var maskFractions: [String: Double]
        /// Best score among learned regions, nil when none is learned.
        public var best: Double? { scores.values.max() }
        /// Name of the region that scored best.
        public var bestRegion: String? { scores.max { $0.value < $1.value }?.key }

        public init(scores: [String: Double], maskFractions: [String: Double]) {
            self.scores = scores
            self.maskFractions = maskFractions
        }
    }

    public func reset() {
        framesSeen = 0
        average = Array(repeating: [], count: regions.count)
        size = nil
    }

    /// - Parameter learn: pass false while an ad is known to be on screen, so ad graphics aren't learned as overlays.
    public func process(_ image: GrayImage, learn: Bool = true) -> Result {
        if size == nil || size!.w != image.width || size!.h != image.height {
            size = (image.width, image.height)
            bounds = regions.map { r in
                let x0 = max(0, Int(r.rect.x * Double(image.width)))
                let y0 = max(0, Int(r.rect.y * Double(image.height)))
                let x1 = min(image.width, Int(r.rect.maxX * Double(image.width)))
                let y1 = min(image.height, Int(r.rect.maxY * Double(image.height)))
                return (x0, y0, x1, y1)
            }
            average = bounds.map { b in [Float](repeating: 0, count: max(0, (b.x1 - b.x0) * (b.y1 - b.y0))) }
            framesSeen = 0
        }
        let edges = image.edgeMap()
        framesSeen += 1
        let warm = framesSeen > config.warmupFrames

        var result = Result(scores: [:], maskFractions: [:])
        for (i, region) in regions.enumerated() {
            let b = bounds[i]
            let w = b.x1 - b.x0
            guard w > 0, b.y1 > b.y0 else { continue }

            // Presence against the current mask, corrected for how busy the rest of the region is.
            var maskCount = 0
            var hits = 0
            var maskSum: Float = 0
            for y in b.y0..<b.y1 {
                for x in b.x0..<b.x1 {
                    let a = average[i][(y - b.y0) * w + (x - b.x0)]
                    guard a > config.maskThreshold else { continue }
                    maskCount += 1
                    maskSum += a
                    if edges[y * image.width + x] > a * 0.5 { hits += 1 }
                }
            }
            var backgroundCount = 0
            var backgroundHits = 0
            if maskCount > 0 {
                let typical = maskSum / Float(maskCount) * 0.5
                for y in b.y0..<b.y1 {
                    for x in b.x0..<b.x1 where average[i][(y - b.y0) * w + (x - b.x0)] <= config.maskThreshold {
                        backgroundCount += 1
                        if edges[y * image.width + x] > typical { backgroundHits += 1 }
                    }
                }
            }
            let fraction = Double(maskCount) / Double(average[i].count)
            result.maskFractions[region.name] = fraction
            let learned = warm && fraction >= config.minMaskFraction && fraction <= config.maxMaskFraction
            let maskRate = maskCount > 0 ? Double(hits) / Double(maskCount) : 0
            let backgroundRate = backgroundCount > 0 ? Double(backgroundHits) / Double(backgroundCount) : 0
            let presence = backgroundRate < 1 ? max(0, min(1, (maskRate - backgroundRate) / (1 - backgroundRate))) : 0
            if learned { result.scores[region.name] = presence }

            // Learn: always during warm-up, then only while the overlay is visible.
            if learn && (!warm || !learned || presence >= config.keepLearningAbove) {
                let rate = warm ? config.learningRate : max(config.learningRate, 1 / Float(framesSeen))
                for y in b.y0..<b.y1 {
                    for x in b.x0..<b.x1 {
                        let k = (y - b.y0) * w + (x - b.x0)
                        average[i][k] += rate * (edges[y * image.width + x] - average[i][k])
                    }
                }
            }
        }
        return result
    }
}

public extension OverlayDetector.Region {
    /// Network logos ("bugs") usually sit in a corner.
    static let logoCorners: [OverlayDetector.Region] = [
        .init(name: "top-left", rect: NormRect(x: 0.02, y: 0.02, width: 0.2, height: 0.15)),
        .init(name: "top-right", rect: NormRect(x: 0.78, y: 0.02, width: 0.2, height: 0.15)),
        .init(name: "bottom-right", rect: NormRect(x: 0.78, y: 0.83, width: 0.2, height: 0.15)),
        .init(name: "bottom-left", rect: NormRect(x: 0.02, y: 0.83, width: 0.2, height: 0.15)),
    ]

    /// Sports score bars run along the bottom (most US broadcasts) or the top edge.
    static let scoreBars: [OverlayDetector.Region] = [
        .init(name: "bottom-bar", rect: NormRect(x: 0.2, y: 0.82, width: 0.6, height: 0.16)),
        .init(name: "top-bar", rect: NormRect(x: 0.2, y: 0.02, width: 0.6, height: 0.1)),
    ]
}
