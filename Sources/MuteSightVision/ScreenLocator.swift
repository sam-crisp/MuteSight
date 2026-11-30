import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// Four corners of the TV screen in the camera image, normalized with Core Image / Vision's bottom-left origin.
public struct ScreenQuad: Equatable, Sendable {
    /// Corners in top-left-origin normalized coordinates (for drawing in SwiftUI): top-left, top-right, bottom-right, bottom-left.
    public var topLeftOriginPolygon: [CGPoint] {
        [topLeft, topRight, bottomRight, bottomLeft].map { CGPoint(x: $0.x, y: 1 - $0.y) }
    }

    public var topLeft: CGPoint
    public var topRight: CGPoint
    public var bottomLeft: CGPoint
    public var bottomRight: CGPoint

    public init(topLeft: CGPoint, topRight: CGPoint, bottomLeft: CGPoint, bottomRight: CGPoint) {
        self.topLeft = topLeft
        self.topRight = topRight
        self.bottomLeft = bottomLeft
        self.bottomRight = bottomRight
    }

    /// From a top-left-origin rectangle (x, y, width, height), e.g. a manual crop.
    public init(topLeftOriginRect r: CGRect) {
        topLeft = CGPoint(x: r.minX, y: 1 - r.minY)
        topRight = CGPoint(x: r.maxX, y: 1 - r.minY)
        bottomLeft = CGPoint(x: r.minX, y: 1 - r.maxY)
        bottomRight = CGPoint(x: r.maxX, y: 1 - r.maxY)
    }

    init(_ o: VNRectangleObservation) {
        self.init(topLeft: o.topLeft, topRight: o.topRight, bottomLeft: o.bottomLeft, bottomRight: o.bottomRight)
    }

    var points: [CGPoint] { [topLeft, topRight, bottomLeft, bottomRight] }

    func maxDistance(to other: ScreenQuad) -> CGFloat {
        zip(points, other.points).map { hypot($0.x - $1.x, $0.y - $1.y) }.max() ?? 0
    }

    /// Each corner moved toward the opposite corner by `fraction` of the way (trims the TV's bezel off the edges).
    func inset(by fraction: CGFloat) -> ScreenQuad {
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * fraction, y: a.y + (b.y - a.y) * fraction) }
        return ScreenQuad(topLeft: mix(topLeft, bottomRight), topRight: mix(topRight, bottomLeft),
                          bottomLeft: mix(bottomLeft, topRight), bottomRight: mix(bottomRight, topLeft))
    }

    /// Area in normalized units (shoelace formula).
    var area: CGFloat {
        let p = [topLeft, topRight, bottomRight, bottomLeft]
        var sum: CGFloat = 0
        for i in 0..<4 { let a = p[i], b = p[(i + 1) % 4]; sum += a.x * b.y - b.x * a.y }
        return abs(sum) / 2
    }

    func blended(with other: ScreenQuad, weight w: CGFloat) -> ScreenQuad {
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * w, y: a.y + (b.y - a.y) * w) }
        return ScreenQuad(topLeft: mix(topLeft, other.topLeft), topRight: mix(topRight, other.topRight),
                          bottomLeft: mix(bottomLeft, other.bottomLeft), bottomRight: mix(bottomRight, other.bottomRight))
    }
}

/// Finds the TV in the camera frame and straightens it into a flat 16:9 picture.
///
/// Built for a phone (or Continuity Camera) on a stand in a living room, where doors, picture frames and windows
/// are rectangles too. What makes the TV different: it glows (brighter than its surroundings) and its picture keeps
/// changing while the room stays still. So:
/// - Every frame feeds a small motion-energy map (recent frame differences, ~4 s memory) and a brightness map.
/// - Every couple of seconds, Vision's rectangles (plus the current outline, plus the largest moving blob as a
///   fallback) are scored by motion inside vs a ring around them, brightness contrast, closeness to 16:9, size and
///   Vision confidence. A candidate whose inside doesn't move clearly more than its surroundings is never accepted.
/// - Once the same outline wins a few times it is *locked*. A locked outline is replaced only when a different
///   candidate beats it by a clear margin on every check for `switchAfterSeconds`; small corner refinements blend in
///   slowly; a dark or paused TV keeps the lock until it has shown no motion for `lostAfterSeconds`.
/// A manual crop overrides all of this.
public final class ScreenLocator {
    public enum Status: String, Sendable {
        case searching   // no TV found yet
        case found       // a TV outline is in use, not yet confirmed
        case locked      // the same outline won several checks; the crop is fixed
        case manual      // a manual crop is in use
    }

    public var manualQuad: ScreenQuad?
    public var redetectInterval = 2.0
    /// Detections closer than this (normalized corner distance) count as the same outline.
    public var sameOutline: CGFloat = 0.03
    /// Wins in a row needed to lock.
    public var lockAfter = 3
    /// A challenger must score this many times the locked outline, on every check for this long, to take over.
    public var switchMargin = 1.5
    public var switchAfterSeconds = 5.0
    /// A locked outline with no motion inside for this long is dropped (the TV was turned off or the camera moved).
    public var lostAfterSeconds = 10.0
    /// Motion inside ÷ motion in the ring around a candidate must reach this to count as a TV at all.
    public var minMotionRatio = 2.0
    /// Trim this fraction off each edge when straightening, so the TV's bezel isn't mistaken for a logo.
    public var bezelInset: CGFloat = 0.02
    /// Seconds of frames to collect before the first search (the motion map needs a little history).
    public var warmupSeconds = 1.0

    public private(set) var quad: ScreenQuad?
    public private(set) var isLocked = false
    /// Score behind the current outline, and the motion ratio it had (for the UI and tuning).
    public private(set) var confidence: Double = 0
    public private(set) var motionRatio: Double = 0
    /// Times the outline was replaced (first find, moves).
    public private(set) var changes = 0

    public var status: Status {
        if manualQuad != nil { return .manual }
        if quad == nil { return .searching }
        return isLocked ? .locked : .found
    }

    private var lastDetect = -Double.infinity
    private var firstFrameAt: Double?
    private var wins = 0
    private var challenger: (quad: ScreenQuad, since: Double)?
    private var lastMotionInside: Double?
    private let maps = MotionMaps()
    private let resetLock = NSLock()
    private var resetRequested = false

    public init(manualQuad: ScreenQuad? = nil) {
        self.manualQuad = manualQuad
    }

    /// Set MUTESIGHT_LOCATOR_DEBUG=1 to print every candidate the locator scores.
    static let debug = ProcessInfo.processInfo.environment["MUTESIGHT_LOCATOR_DEBUG"] == "1"

    /// Forget the TV and search again (safe to call from any thread; applied on the next frame).
    public func requestReset() {
        resetLock.lock(); resetRequested = true; resetLock.unlock()
    }

    public func locate(_ image: CIImage, at time: Double) -> ScreenQuad? {
        if let manualQuad { return manualQuad }
        resetLock.lock()
        let reset = resetRequested
        resetRequested = false
        resetLock.unlock()
        if reset {
            quad = nil; isLocked = false; wins = 0; challenger = nil; lastMotionInside = nil
            confidence = 0; motionRatio = 0; firstFrameAt = time; lastDetect = -Double.infinity
            maps.reset()
        }

        maps.add(image, at: time)
        if firstFrameAt == nil { firstFrameAt = time }
        guard time - (firstFrameAt ?? time) >= warmupSeconds else { return quad }
        guard time - lastDetect >= redetectInterval || quad == nil && time - lastDetect >= 0.5 else { return quad }
        lastDetect = time
        detect(image, at: time)
        return quad
    }

    private struct Candidate {
        var quad: ScreenQuad
        var score: Double
        var motionRatio: Double
    }

    private func detect(_ image: CIImage, at time: Double) {
        let extent = image.extent
        var quads: [(ScreenQuad, Double)] = visionRectangles(image).map { (ScreenQuad($0), Double($0.confidence)) }
        if let blob = maps.largestMovingBlob() {
            quads.append((blob, 0.5))
            // Look again for a precise outline inside the moving area (finds a strongly angled TV's real corners).
            quads += visionRectangles(image, in: MotionMaps.boundingBox(blob)).map { (ScreenQuad($0), Double($0.confidence)) }
        }
        if let current = quad { quads.append((current, 0.9)) }

        let candidates = quads.compactMap { q, conf -> Candidate? in
            guard let m = score(q, visionConfidence: conf, extent: extent) else { return nil }
            return m
        }
        let currentScore = quad.flatMap { q in candidates.first { $0.quad == q } }
        // The current outline's own motion, to notice a TV that went dark or was switched off.
        if let current = quad {
            let inside = maps.meanMotion(inside: current)
            if inside > maps.noiseFloor * 1.5 { lastMotionInside = time }
        }

        let best = candidates.filter { $0.motionRatio >= minMotionRatio }.max { $0.score < $1.score }
        if Self.debug {
            print(String(format: "  [locator %.1fs] noise %.4f", time, maps.noiseFloor) + candidates.map { c in
                let b = c.quad
                return String(format: " | (%.2f,%.2f)-(%.2f,%.2f) ratio %.2f score %.3f", b.topLeft.x, 1 - b.topLeft.y, b.bottomRight.x, 1 - b.bottomRight.y, c.motionRatio, c.score)
            }.joined())
        }

        guard let current = quad else {
            if let best { adopt(best, at: time) }
            return
        }
        // Lost: nothing has moved inside the locked outline for a long time.
        if let last = lastMotionInside, time - last >= lostAfterSeconds {
            isLocked = false
            if let best, best.quad.maxDistance(to: current) >= sameOutline { adopt(best, at: time) }
            return
        }
        guard let best else { return }  // keep the current outline (dark or paused TV, nothing better)

        if best.quad.maxDistance(to: current) < sameOutline || best.quad == current {
            challenger = nil
            wins += 1
            if !isLocked {
                quad = current.blended(with: best.quad, weight: 0.4)
                if wins >= lockAfter { isLocked = true }
            } else if best.quad != current {
                quad = current.blended(with: best.quad, weight: 0.1)  // slow refinement
            }
            confidence = best.score
            motionRatio = best.motionRatio
            return
        }
        // A different outline wins this check.
        let currentValue = currentScore?.score ?? 0
        if !isLocked && best.score > currentValue {
            adopt(best, at: time)
            return
        }
        guard best.score >= currentValue * switchMargin else { challenger = nil; return }
        if let c = challenger, c.quad.maxDistance(to: best.quad) < sameOutline {
            if time - c.since >= switchAfterSeconds { adopt(best, at: time) }
        } else {
            challenger = (best.quad, time)
        }
    }

    private func adopt(_ c: Candidate, at time: Double) {
        quad = c.quad
        confidence = c.score
        motionRatio = c.motionRatio
        isLocked = false
        wins = 1
        challenger = nil
        lastMotionInside = time
        changes += 1
    }

    private func visionRectangles(_ image: CIImage, in region: CGRect? = nil) -> [VNRectangleObservation] {
        let extent = image.extent
        let scale = min(1, 960 / max(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.4
        request.maximumAspectRatio = 0.8
        request.minimumSize = 0.1
        request.minimumConfidence = 0.3
        request.quadratureTolerance = 25
        request.maximumObservations = 12
        if let region {
            // Top-left origin → Vision's bottom-left origin, grown 10% so the TV's edges are inside.
            let r = region.insetBy(dx: -region.width * 0.1, dy: -region.height * 0.1)
                .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
            request.regionOfInterest = CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
            request.minimumSize = 0.5
        }
        try? VNImageRequestHandler(ciImage: small, options: [:]).perform([request])
        return request.results ?? []
    }

    /// nil when the shape can't be a TV (not landscape-ish). Higher is better.
    private func score(_ q: ScreenQuad, visionConfidence: Double, extent: CGRect) -> Candidate? {
        func px(_ a: CGPoint, _ b: CGPoint) -> Double {
            Double(hypot((a.x - b.x) * extent.width, (a.y - b.y) * extent.height))
        }
        let w = (px(q.topLeft, q.topRight) + px(q.bottomLeft, q.bottomRight)) / 2
        let h = (px(q.topLeft, q.bottomLeft) + px(q.topRight, q.bottomRight)) / 2
        guard w > 0, h > 0 else { return nil }
        let aspect = w / h
        guard aspect > 1.2, aspect < 2.5 else { return nil }
        let area = Double(q.area)
        guard area > 0.01, area < 0.95 else { return nil }
        let aspectFit = exp(-pow(log(aspect / (16.0 / 9.0)) / 0.2, 2))
        let (ratio, brightness) = maps.contrast(of: q)
        let motionTerm = log(max(ratio, 1))           // 0 at no extra motion
        let brightTerm = max(0, min(1, brightness * 4)) // brighter than surroundings
        let s = motionTerm * (0.5 + aspectFit) * (0.6 + 0.4 * brightTerm) * sqrt(area) * (0.5 + 0.5 * visionConfidence)
        return Candidate(quad: q, score: s, motionRatio: ratio)
    }

    /// Straightens the screen (or passes the frame through when no screen is known) and scales it to `size`.
    public func rectify(_ image: CIImage, quad: ScreenQuad?, size: CGSize) -> CIImage {
        var output = image
        if let quad = quad.map({ $0.inset(by: bezelInset) }) {
            let e = image.extent
            func px(_ p: CGPoint) -> CGPoint { CGPoint(x: e.minX + p.x * e.width, y: e.minY + p.y * e.height) }
            let filter = CIFilter.perspectiveCorrection()
            filter.inputImage = image
            filter.topLeft = px(quad.topLeft)
            filter.topRight = px(quad.topRight)
            filter.bottomLeft = px(quad.bottomLeft)
            filter.bottomRight = px(quad.bottomRight)
            if let corrected = filter.outputImage { output = corrected }
        }
        let e = output.extent
        return output
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: size.width / e.width, y: size.height / e.height))
            .cropped(to: CGRect(origin: .zero, size: size))
    }
}

/// Small grayscale maps of the camera picture: where it keeps changing (motion energy, a few seconds of memory)
/// and how bright it is. A TV picture moves and glows; walls, doors and frames don't.
final class MotionMaps {
    let width = 160
    let height = 90
    var tau = 4.0
    private(set) var motion: [Float]
    private(set) var brightness: [Float]
    private var previous: [Float]?
    private var lastTime: Double?
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull(), .cacheIntermediates: false])

    init() {
        motion = Array(repeating: 0, count: 160 * 90)
        brightness = Array(repeating: 0, count: 160 * 90)
    }

    func reset() {
        motion = Array(repeating: 0, count: width * height)
        brightness = Array(repeating: 0, count: width * height)
        previous = nil
        lastTime = nil
    }

    func add(_ image: CIImage, at time: Double) {
        let e = image.extent
        guard e.width > 0, e.height > 0 else { return }
        let scaled = image
            .transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(width) / e.width, y: CGFloat(height) / e.height))
        var bytes = [UInt8](repeating: 0, count: width * height)
        bytes.withUnsafeMutableBytes { raw in
            context.render(scaled, toBitmap: raw.baseAddress!, rowBytes: width,
                           bounds: CGRect(x: 0, y: 0, width: width, height: height), format: .L8, colorSpace: nil)
        }
        // CIContext.render(toBitmap:) writes the top row first, so row 0 is the top.
        var gray = [Float](repeating: 0, count: width * height)
        for y in 0..<height {
            for x in 0..<width { gray[y * width + x] = Float(bytes[y * width + x]) / 255 }
        }
        let dt = lastTime.map { max(0.01, time - $0) } ?? 0.25
        let keep = Float(exp(-dt / tau))
        if let previous {
            for i in 0..<gray.count {
                motion[i] = motion[i] * keep + abs(gray[i] - previous[i])
                brightness[i] = brightness[i] * keep + gray[i] * (1 - keep)
            }
        } else {
            brightness = gray
        }
        previous = gray
        lastTime = time
    }

    /// Typical motion of the whole picture (camera noise level).
    var noiseFloor: Double {
        let sorted = motion.sorted()
        return Double(sorted[sorted.count / 2])
    }

    private func point(_ x: Int, _ y: Int) -> CGPoint {
        CGPoint(x: (CGFloat(x) + 0.5) / CGFloat(width), y: 1 - (CGFloat(y) + 0.5) / CGFloat(height))
    }

    /// Pixels inside the quad, and in a ring around it (the quad grown by 35% about its center, minus the quad).
    private func regions(_ q: ScreenQuad) -> (inside: [Int], ring: [Int]) {
        let poly = [q.topLeft, q.topRight, q.bottomRight, q.bottomLeft]
        let cx = poly.map(\.x).reduce(0, +) / 4, cy = poly.map(\.y).reduce(0, +) / 4
        let grown = poly.map { CGPoint(x: cx + ($0.x - cx) * 1.35, y: cy + ($0.y - cy) * 1.35) }
        var inside: [Int] = [], ring: [Int] = []
        for y in 0..<height {
            for x in 0..<width {
                let p = point(x, y)
                if Self.contains(poly, p) { inside.append(y * width + x) }
                else if Self.contains(grown, p) { ring.append(y * width + x) }
            }
        }
        return (inside, ring)
    }

    static func contains(_ poly: [CGPoint], _ p: CGPoint) -> Bool {
        var inside = false
        var j = poly.count - 1
        for i in 0..<poly.count {
            let a = poly[i], b = poly[j]
            if (a.y > p.y) != (b.y > p.y), p.x < (b.x - a.x) * (p.y - a.y) / (b.y - a.y) + a.x { inside.toggle() }
            j = i
        }
        return inside
    }

    func meanMotion(inside q: ScreenQuad) -> Double {
        let r = regions(q).inside
        guard !r.isEmpty else { return 0 }
        return Double(r.reduce(Float(0)) { $0 + motion[$1] }) / Double(r.count)
    }

    /// (motion inside ÷ motion in the ring, brightness inside − brightness in the ring).
    func contrast(of q: ScreenQuad) -> (Double, Double) {
        let (inside, ring) = regions(q)
        guard !inside.isEmpty else { return (0, 0) }
        func mean(_ idx: [Int], _ m: [Float]) -> Double {
            idx.isEmpty ? 0 : Double(idx.reduce(Float(0)) { $0 + m[$1] }) / Double(idx.count)
        }
        let eps = max(noiseFloor, 0.002)
        let ratio = (mean(inside, motion) + eps) / (mean(ring, motion) + eps)
        return (ratio, mean(inside, brightness) - mean(ring, brightness))
    }

    /// The bounding box of the largest connected region that keeps moving, as a fallback outline.
    func largestMovingBlob() -> ScreenQuad? {
        guard let peak = motion.max(), peak > 0 else { return nil }
        let threshold = max(Float(noiseFloor) * 3, peak * 0.25)
        var label = [Int](repeating: 0, count: motion.count)
        var best: (count: Int, minX: Int, minY: Int, maxX: Int, maxY: Int, label: Int)?
        var next = 1
        for start in 0..<motion.count where motion[start] >= threshold && label[start] == 0 {
            var stack = [start]
            label[start] = next
            var count = 0, minX = width, minY = height, maxX = 0, maxY = 0
            while let i = stack.popLast() {
                count += 1
                let x = i % width, y = i / width
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
                where nx >= 0 && ny >= 0 && nx < width && ny < height {
                    let j = ny * width + nx
                    if label[j] == 0 && motion[j] >= threshold { label[j] = next; stack.append(j) }
                }
            }
            next += 1
            if count > (best?.count ?? 0) { best = (count, minX, minY, maxX, maxY, next - 1) }
        }
        guard let b = best, b.count >= width * height / 100 else { return nil }
        // Fit a 4-corner polygon, not a box: the blob's extreme points along the two diagonals are its corners,
        // so a TV seen at an angle still comes out as its real (skewed) outline.
        var tl = (v: Int.max, x: 0, y: 0), br = (v: Int.min, x: 0, y: 0)
        var tr = (v: Int.min, x: 0, y: 0), bl = (v: Int.max, x: 0, y: 0)
        for y in b.minY...b.maxY {
            for x in b.minX...b.maxX where label[y * width + x] == b.label {
                if x + y < tl.v { tl = (x + y, x, y) }
                if x + y > br.v { br = (x + y, x, y) }
                if x - y > tr.v { tr = (x - y, x, y) }
                if x - y < bl.v { bl = (x - y, x, y) }
            }
        }
        // Pixel corners → normalized, bottom-left origin, pushed half a pixel outward.
        func n(_ x: Int, _ y: Int, _ dx: CGFloat, _ dy: CGFloat) -> CGPoint {
            CGPoint(x: (CGFloat(x) + 0.5 + dx) / CGFloat(width), y: 1 - (CGFloat(y) + 0.5 + dy) / CGFloat(height))
        }
        return ScreenQuad(topLeft: n(tl.x, tl.y, -0.5, -0.5), topRight: n(tr.x, tr.y, 0.5, -0.5),
                          bottomLeft: n(bl.x, bl.y, -0.5, 0.5), bottomRight: n(br.x, br.y, 0.5, 0.5))
    }

    /// The bounding box of a quad, top-left origin, normalized.
    static func boundingBox(_ q: ScreenQuad) -> CGRect {
        let p = q.topLeftOriginPolygon
        let xs = p.map(\.x), ys = p.map(\.y)
        return CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
    }
}
