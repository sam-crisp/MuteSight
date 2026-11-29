import Foundation

// Learning from Sam: his own mute and unmute presses are the feedback signal (the phone is out of reach, so there
// are no buttons to tap). The app saves small visual fingerprints of what was on screen, labeled by the ad counter,
// by the show's overlays being gone, and by those presses, so repeat commercials are recognized without a counter.

public enum MuteChange: String, Codable, Sendable { case muted, unmuted }

/// Sam (not the app) muted or unmuted the TV.
public struct MuteEvent: Equatable, Sendable {
    public var time: Double
    public var change: MuteChange
    /// "mic" (room loudness jumped), "icon" (TV's mute icon), or "tv" (the TV reported it).
    public var source: String
    public var stepDB: Double?

    public init(time: Double, change: MuteChange, source: String, stepDB: Double? = nil) {
        self.time = time
        self.change = change
        self.source = source
        self.stepDB = stepDB
    }
}

/// Spots a mute or unmute in the room loudness: a sharp step, not a fade.
///
/// A mute is the level dropping by `stepDB` or more between the 1.5 s before and the 1.5 s after, ending below
/// `quietBelow`. Unmute is the reverse. Quiet scenes fade, and the short silence between two ads is shorter than the
/// "after" window, so neither counts. Thresholds are first guesses; tune them on a recording with real presses.
public struct MuteStepDetector: Sendable {
    public var stepDB = 15.0
    public var quietBelow = -52.0
    public var beforeSeconds = 1.5
    public var afterSeconds = 1.5
    /// No second event this soon after one.
    public var refractorySeconds = 2.0

    public private(set) var state: MuteChange?
    private var history: [(time: Double, db: Double)] = []
    private var lastEventAt = -Double.infinity

    public init() {}

    public mutating func update(db: Double, at t: Double) -> MuteEvent? {
        history.append((t, db))
        history.removeAll { $0.time < t - beforeSeconds - afterSeconds - 0.5 }
        guard t - lastEventAt >= refractorySeconds else { return nil }
        let split = t - afterSeconds
        let before = history.filter { $0.time < split && $0.time >= split - beforeSeconds }.map(\.db)
        let after = history.filter { $0.time >= split }.map(\.db)
        guard before.count >= 3, after.count >= 3 else { return nil }
        // After: every sample must agree, so a single loud or quiet blip can't trigger.
        let beforeLevel = Self.median(before)
        let afterMax = after.max()!, afterMin = after.min()!

        guard let current = state else {
            // Settle the starting state without an event.
            state = beforeLevel < quietBelow ? .muted : .unmuted
            return nil
        }
        if current == .unmuted, beforeLevel - afterMax >= stepDB, afterMax < quietBelow {
            return fire(.muted, at: split, step: beforeLevel - afterMax)
        }
        if current == .muted, afterMin - beforeLevel >= stepDB, beforeLevel < quietBelow {
            return fire(.unmuted, at: split, step: afterMin - beforeLevel)
        }
        // Sound crept back without a clear step (volume turned up slowly): just follow it.
        if current == .muted, Self.median(history.map(\.db)) > quietBelow + 6 { state = .unmuted }
        return nil
    }

    private mutating func fire(_ change: MuteChange, at t: Double, step: Double) -> MuteEvent {
        state = change
        lastEventAt = t + afterSeconds
        return MuteEvent(time: t, change: change, source: "mic", stepDB: step)
    }

    static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s[s.count / 2]
    }
}

/// What a frame should be remembered as.
public struct FrameLabel: Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case ad, content }
    public var kind: Kind
    /// Firm: the ad counter, a Skip Ad button, the show's overlays gone for a while, or a press that agrees with
    /// other evidence. Soft: a press alone (Sam might mute for a phone call).
    public var firm: Bool
    public var source: String

    public init(kind: Kind, firm: Bool, source: String) {
        self.kind = kind
        self.firm = firm
        self.source = source
    }
}

/// "Also label what was on screen from `from` to `to`", sent when a press arrives after the fact.
public struct RetroLabel: Equatable, Sendable {
    public var from: Double
    public var to: Double
    public var label: FrameLabel
}

/// The fingerprint library's verdict on the current frame.
public struct FingerprintMatch: Equatable, Sendable {
    public var kind: FrameLabel.Kind
    /// Distance to the nearest saved frame of that kind (smaller = more alike).
    public var distance: Double
    /// Distance to the nearest saved frame of the other kind, if any.
    public var otherDistance: Double?
    /// The matched frame was firmly labeled, or has been matched again since.
    public var firm: Bool

    public init(kind: FrameLabel.Kind, distance: Double, otherDistance: Double?, firm: Bool) {
        self.kind = kind
        self.distance = distance
        self.otherDistance = otherDistance
        self.firm = firm
    }
}
