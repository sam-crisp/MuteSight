import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import Vision

/// Four corners of the TV screen in the camera image, normalized with Core Image / Vision's bottom-left origin.
public struct ScreenQuad: Equatable, Sendable {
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
/// Uses Vision rectangle detection every couple of seconds and prefers big rectangles close to 16:9. Built for a
/// phone on a stand: once the same TV outline is found a few times in a row it is *locked*, and the crop stops
/// moving. While locked, small detection wobble is ignored; the lock is dropped only when two detections in a row
/// agree on a clearly different outline (the phone or TV moved) or the TV has not been seen for a while.
/// A manual crop overrides detection.
public final class ScreenLocator {
    public enum Status: String, Sendable {
        case searching   // no TV found yet
        case found       // a TV outline is in use, not yet confirmed
        case locked      // the same outline was found several times; the crop is fixed
        case manual      // a manual crop is in use
    }

    public var manualQuad: ScreenQuad?
    public var redetectInterval = 2.0
    /// Detections closer than this (normalized corner distance) count as the same outline.
    public var sameOutline: CGFloat = 0.03
    /// Matching detections in a row needed to lock.
    public var lockAfter = 3
    /// Matching "moved" detections in a row needed to move a locked outline (about 6 s at the default interval).
    /// A move must also keep roughly the TV's size, so a door or picture frame found while the TV shows a dark
    /// scene can't take over.
    public var moveAfter = 3
    public var moveAreaRatio: ClosedRange<CGFloat> = 0.6...1.6
    /// Trim this fraction off each edge when straightening, so the TV's bezel isn't mistaken for a logo.
    public var bezelInset: CGFloat = 0.02
    /// Detections in a row with no TV before a lock is dropped (the outline is still used until a new one is found).
    public var unlockAfterMisses = 5
    public private(set) var quad: ScreenQuad?
    public private(set) var isLocked = false
    /// Confidence of the detection behind the current outline (0...1).
    public private(set) var confidence: Double = 0
    /// Times the outline was replaced (first find, moves).
    public private(set) var changes = 0
    private var lastDetect = -Double.infinity
    private var agreeing = 0
    private var misses = 0
    private var pendingMove: (quad: ScreenQuad, count: Int)?

    public var status: Status {
        if manualQuad != nil { return .manual }
        if quad == nil { return .searching }
        return isLocked ? .locked : .found
    }

    public init(manualQuad: ScreenQuad? = nil) {
        self.manualQuad = manualQuad
    }

    public func locate(_ image: CIImage, at time: Double) -> ScreenQuad? {
        if let manualQuad { return manualQuad }
        guard time - lastDetect >= redetectInterval || quad == nil && time - lastDetect >= 0.5 else { return quad }
        lastDetect = time

        let extent = image.extent
        let scale = min(1, 960 / max(extent.width, extent.height))
        let small = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        let request = VNDetectRectanglesRequest()
        request.minimumAspectRatio = 0.4
        request.maximumAspectRatio = 0.8
        request.minimumSize = 0.15
        request.minimumConfidence = 0.4
        request.quadratureTolerance = 25
        request.maximumObservations = 8
        try? VNImageRequestHandler(ciImage: small, options: [:]).perform([request])

        let candidates = (request.results ?? []).map { ($0, score($0, extent: extent)) }.filter { $0.1 > 0 }
        guard let best = candidates.max(by: { $0.1 < $1.1 })?.0 else {
            misses += 1
            agreeing = 0
            if misses >= unlockAfterMisses { isLocked = false }
            return quad
        }
        misses = 0
        let found = ScreenQuad(best)
        guard let current = quad else {
            adopt(found, confidence: Double(best.confidence))
            return quad
        }
        if current.maxDistance(to: found) < sameOutline {
            pendingMove = nil
            agreeing += 1
            if isLocked { return quad }  // locked: ignore wobble
            quad = current.blended(with: found, weight: 0.4)
            confidence = max(confidence, Double(best.confidence))
            if agreeing >= lockAfter { isLocked = true }
            return quad
        }
        // A different outline: when locked, wait for it to be confirmed before moving.
        if isLocked {
            if let p = pendingMove, p.quad.maxDistance(to: found) < sameOutline {
                pendingMove = (found, p.count + 1)
            } else {
                pendingMove = (found, 1)
            }
            let similarSize = current.area > 0 && moveAreaRatio.contains(found.area / current.area)
            if !similarSize { pendingMove = nil }
            if let p = pendingMove, p.count >= moveAfter {
                adopt(found, confidence: Double(best.confidence))
            }
            return quad
        }
        adopt(found, confidence: Double(best.confidence))
        return quad
    }

    private func adopt(_ q: ScreenQuad, confidence c: Double) {
        quad = q
        confidence = c
        isLocked = false
        agreeing = 1
        pendingMove = nil
        changes += 1
    }

    /// Bigger and closer to 16:9 is better.
    private func score(_ o: VNRectangleObservation, extent: CGRect) -> Double {
        let w = Double(hypot((o.topRight.x - o.topLeft.x) * extent.width, (o.topRight.y - o.topLeft.y) * extent.height))
        let h = Double(hypot((o.topLeft.x - o.bottomLeft.x) * extent.width, (o.topLeft.y - o.bottomLeft.y) * extent.height))
        guard w > 0, h > 0 else { return 0 }
        let aspect = w / h
        guard aspect > 1.3, aspect < 2.3 else { return 0 }  // a TV is landscape, roughly 16:9
        let aspectFit = exp(-pow(log(aspect / (16.0 / 9.0)) / 0.15, 2))
        let area = Double(o.boundingBox.width * o.boundingBox.height)
        return area * aspectFit * Double(o.confidence)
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
