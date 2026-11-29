import Foundation

/// A rectangle in normalized screen coordinates: origin at the top-left of the TV screen, 0...1 on both axes.
public struct NormRect: Codable, Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }
    public var maxX: Double { x + width }
    public var maxY: Double { y + height }

    public func contains(x px: Double, y py: Double) -> Bool {
        px >= x && px <= maxX && py >= y && py <= maxY
    }
}

/// One piece of recognized text on the TV screen.
public struct TextItem: Codable, Equatable, Sendable {
    public var text: String
    /// Where the text sits on the screen (top-left origin, normalized).
    public var box: NormRect
    public var confidence: Double

    public init(text: String, box: NormRect, confidence: Double = 1) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

/// Everything the detectors measured for one analyzed frame. `nil` means "not measured this frame".
public struct FrameSignals: Sendable {
    /// Seconds since the source started.
    public var time: Double
    /// Full-screen OCR output. `nil` when it did not run on this frame (it runs every couple of seconds).
    public var text: [TextItem]?
    /// Zoomed OCR of the marker zones (corners), in screen coordinates. `nil` when no zone was read this frame.
    public var markerText: [TextItem]?
    /// 0...1, how strongly the learned corner logo (network "bug") is present. `nil` until a logo has been learned.
    public var logoScore: Double?
    /// 0...1, how strongly the learned score bar is present. `nil` until a score bar has been learned.
    public var scoreBarScore: Double?
    /// Room loudness from the microphone (or the clip's audio track), in dBFS.
    public var audioLevelDB: Double?
    /// Whether the TV's own mute icon is on screen. Not detected in Version 0.
    public var muteIconVisible: Bool?
    /// The fingerprint library's verdict, when it was checked this frame and found a close match.
    public var fingerprint: FingerprintMatch?
    /// The library was checked this frame (so a `nil` fingerprint means "no match", not "not checked").
    public var fingerprintChecked: Bool

    public init(
        time: Double,
        text: [TextItem]? = nil,
        markerText: [TextItem]? = nil,
        logoScore: Double? = nil,
        scoreBarScore: Double? = nil,
        audioLevelDB: Double? = nil,
        muteIconVisible: Bool? = nil,
        fingerprint: FingerprintMatch? = nil,
        fingerprintChecked: Bool = false
    ) {
        self.time = time
        self.text = text
        self.markerText = markerText
        self.logoScore = logoScore
        self.scoreBarScore = scoreBarScore
        self.audioLevelDB = audioLevelDB
        self.muteIconVisible = muteIconVisible
        self.fingerprint = fingerprint
        self.fingerprintChecked = fingerprintChecked || fingerprint != nil
    }
}
