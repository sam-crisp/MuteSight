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

    func blended(with other: ScreenQuad, weight w: CGFloat) -> ScreenQuad {
        func mix(_ a: CGPoint, _ b: CGPoint) -> CGPoint { CGPoint(x: a.x + (b.x - a.x) * w, y: a.y + (b.y - a.y) * w) }
        return ScreenQuad(topLeft: mix(topLeft, other.topLeft), topRight: mix(topRight, other.topRight),
                          bottomLeft: mix(bottomLeft, other.bottomLeft), bottomRight: mix(bottomRight, other.bottomRight))
    }
}

/// Finds the TV in the camera frame and straightens it into a flat 16:9 picture.
///
/// Uses Vision rectangle detection every couple of seconds, prefers big rectangles close to 16:9, and smooths the
/// corners so the crop doesn't jitter. A manual crop overrides detection when the automatic one picks the wrong thing.
public final class ScreenLocator {
    public var manualQuad: ScreenQuad?
    public var redetectInterval = 2.0
    public private(set) var quad: ScreenQuad?
    private var lastDetect = -Double.infinity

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
        guard let best = candidates.max(by: { $0.1 < $1.1 })?.0 else { return quad }
        let found = ScreenQuad(best)
        if let current = quad, current.maxDistance(to: found) < 0.08 {
            quad = current.blended(with: found, weight: 0.4)
        } else {
            quad = found
        }
        return quad
    }

    /// Bigger and closer to 16:9 is better.
    private func score(_ o: VNRectangleObservation, extent: CGRect) -> Double {
        let w = Double(hypot((o.topRight.x - o.topLeft.x) * extent.width, (o.topRight.y - o.topLeft.y) * extent.height))
        let h = Double(hypot((o.topLeft.x - o.bottomLeft.x) * extent.width, (o.topLeft.y - o.bottomLeft.y) * extent.height))
        guard w > 0, h > 0 else { return 0 }
        let aspect = w / h
        let aspectFit = exp(-pow(log(aspect / (16.0 / 9.0)) / 0.15, 2))
        let area = Double(o.boundingBox.width * o.boundingBox.height)
        return area * aspectFit * Double(o.confidence)
    }

    /// Straightens the screen (or passes the frame through when no screen is known) and scales it to `size`.
    public func rectify(_ image: CIImage, quad: ScreenQuad?, size: CGSize) -> CIImage {
        var output = image
        if let quad {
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
