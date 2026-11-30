import CoreGraphics
import CoreImage
import XCTest
@testable import MuteSightVision

final class ScreenLocatorTests: XCTestCase {
    /// A 640x360 "room": a static bright 16:9 door-like panel on the left and a TV on the right whose picture
    /// changes every frame. Rectangles are given top-left origin, normalized.
    func room(seed: inout UInt64, tv: CGRect, door: CGRect, tvOn: Bool = true) -> CIImage {
        let w = 640, h = 360
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        func flip(_ r: CGRect) -> CGRect {
            CGRect(x: r.minX * CGFloat(w), y: (1 - r.maxY) * CGFloat(h), width: r.width * CGFloat(w), height: r.height * CGFloat(h))
        }
        ctx.setFillColor(gray: 0.45, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        // Door: bright panel with a dark frame. Static, but a perfect rectangle.
        ctx.setFillColor(gray: 0.1, alpha: 1)
        ctx.fill(flip(door).insetBy(dx: -6, dy: -6))
        ctx.setFillColor(gray: 0.95, alpha: 1)
        ctx.fill(flip(door))
        // TV: dark bezel, then a moving picture of random blocks.
        let screen = flip(tv)
        ctx.setFillColor(gray: 0.02, alpha: 1)
        ctx.fill(screen.insetBy(dx: -6, dy: -6))
        let blocks = 12
        for by in 0..<blocks {
            for bx in 0..<blocks {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let v = tvOn ? 0.3 + Double(seed >> 40 & 0xFF) / 255 * 0.7 : 0.02
                ctx.setFillColor(red: v, green: v * 0.9, blue: v * 0.8, alpha: 1)
                ctx.fill(CGRect(x: screen.minX + screen.width * CGFloat(bx) / CGFloat(blocks),
                                y: screen.minY + screen.height * CGFloat(by) / CGFloat(blocks),
                                width: screen.width / CGFloat(blocks) + 1, height: screen.height / CGFloat(blocks) + 1))
            }
        }
        return CIImage(cgImage: ctx.makeImage()!)
    }

    private func center(_ q: ScreenQuad?) -> CGPoint? {
        guard let q else { return nil }
        let p = q.topLeftOriginPolygon
        return CGPoint(x: p.map(\.x).reduce(0, +) / 4, y: p.map(\.y).reduce(0, +) / 4)
    }

    func testPicksTheMovingScreenNotTheStaticDoor() {
        let tv = CGRect(x: 0.5, y: 0.2, width: 0.4, height: 0.4 * 9 / 16 * 640 / 360)
        let door = CGRect(x: 0.06, y: 0.15, width: 0.32, height: 0.32 * 9 / 16 * 640 / 360)
        let locator = ScreenLocator()
        var seed: UInt64 = 1
        var t = 0.0
        while t < 12 {
            _ = locator.locate(room(seed: &seed, tv: tv, door: door), at: t)
            t += 0.25
        }
        let c = center(locator.quad)
        XCTAssertNotNil(c, "found a TV")
        XCTAssertTrue(tv.insetBy(dx: -0.03, dy: -0.03).contains(c ?? .zero), "outline is on the moving screen, not the door: \(String(describing: c))")
        XCTAssertEqual(locator.status, .locked)
        XCTAssertEqual(locator.changes, 1, "found once, never jumped")
    }

    func testKeepsTheLockWhileTheTVGoesDarkBriefly() {
        let tv = CGRect(x: 0.5, y: 0.2, width: 0.4, height: 0.4 * 9 / 16 * 640 / 360)
        let door = CGRect(x: 0.06, y: 0.15, width: 0.32, height: 0.32 * 9 / 16 * 640 / 360)
        let locator = ScreenLocator()
        var seed: UInt64 = 2
        var t = 0.0
        while t < 10 { _ = locator.locate(room(seed: &seed, tv: tv, door: door), at: t); t += 0.25 }
        XCTAssertEqual(locator.status, .locked)
        let locked = locator.quad
        // 6 s of black (an ad's fade to black): the door is now the only bright rectangle.
        while t < 16 { _ = locator.locate(room(seed: &seed, tv: tv, door: door, tvOn: false), at: t); t += 0.25 }
        XCTAssertLessThan(locator.quad!.maxDistance(to: locked!), 0.01, "a dark TV keeps its lock (small refinements allowed)")
        XCTAssertEqual(locator.status, .locked)
        XCTAssertEqual(locator.changes, 1)
    }

    func testFindTVAgainClearsTheLock() {
        let tv = CGRect(x: 0.5, y: 0.2, width: 0.4, height: 0.4 * 9 / 16 * 640 / 360)
        let door = CGRect(x: 0.06, y: 0.15, width: 0.32, height: 0.32 * 9 / 16 * 640 / 360)
        let locator = ScreenLocator()
        var seed: UInt64 = 3
        var t = 0.0
        while t < 10 { _ = locator.locate(room(seed: &seed, tv: tv, door: door), at: t); t += 0.25 }
        locator.requestReset()
        _ = locator.locate(room(seed: &seed, tv: tv, door: door), at: t)
        XCTAssertEqual(locator.status, .searching)
        while t < 20 { t += 0.25; _ = locator.locate(room(seed: &seed, tv: tv, door: door), at: t) }
        XCTAssertTrue(tv.insetBy(dx: -0.03, dy: -0.03).contains(center(locator.quad) ?? .zero))
    }
}

final class SkewedTVTests: XCTestCase {
    /// A TV seen strongly from the side: a keystone-shaped moving picture (corners given top-left origin).
    func room(seed: inout UInt64, corners: [CGPoint]) -> CIImage {
        let w = 640, h = 360
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(gray: 0.45, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        let pts = corners.map { CGPoint(x: $0.x * CGFloat(w), y: (1 - $0.y) * CGFloat(h)) }
        ctx.saveGState()
        ctx.addLines(between: pts)
        ctx.closePath()
        ctx.clip()
        for by in 0..<24 {
            for bx in 0..<24 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let v = 0.3 + Double(seed >> 40 & 0xFF) / 255 * 0.7
                ctx.setFillColor(red: v, green: v, blue: v * 0.8, alpha: 1)
                ctx.fill(CGRect(x: CGFloat(bx) * CGFloat(w) / 24, y: CGFloat(by) * CGFloat(h) / 24,
                                width: CGFloat(w) / 24 + 1, height: CGFloat(h) / 24 + 1))
            }
        }
        ctx.restoreGState()
        return CIImage(cgImage: ctx.makeImage()!)
    }

    func testStronglyAngledTVGetsItsRealCorners() {
        // Left edge tall, right edge short: the TV is turned away to the right.
        let truth = [CGPoint(x: 0.2, y: 0.15), CGPoint(x: 0.75, y: 0.3), CGPoint(x: 0.75, y: 0.7), CGPoint(x: 0.2, y: 0.85)]
        let locator = ScreenLocator()
        var seed: UInt64 = 9
        var t = 0.0
        while t < 10 { _ = locator.locate(room(seed: &seed, corners: truth), at: t); t += 0.25 }
        guard let q = locator.quad else { return XCTFail("no TV found") }
        let found = q.topLeftOriginPolygon  // TL, TR, BR, BL
        for (f, e) in zip(found, truth) {
            XCTAssertLessThan(hypot(f.x - e.x, f.y - e.y), 0.04, "corner \(f) should be near \(e)")
        }
        XCTAssertEqual(locator.status, .locked)
    }
}
