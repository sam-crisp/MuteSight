import Foundation

/// Exponential smoothing that respects real time between samples (frames can arrive unevenly).
public struct TimeSmoother: Sendable {
    /// Seconds for the value to move ~63% of the way to a new steady input.
    public var timeConstant: Double
    public private(set) var value: Double?
    private var lastTime: Double?

    public init(timeConstant: Double) {
        self.timeConstant = timeConstant
    }

    @discardableResult
    public mutating func update(_ x: Double, at time: Double) -> Double {
        guard let v = value, let t0 = lastTime else {
            value = x
            lastTime = time
            return x
        }
        let dt = max(0, time - t0)
        let a = 1 - exp(-dt / max(timeConstant, 0.001))
        let next = v + a * (x - v)
        value = next
        lastTime = time
        return next
    }

    public mutating func reset() {
        value = nil
        lastTime = nil
    }
}

/// Decides whether the TV's sound is on from room loudness.
///
/// It tracks the room's quiet floor (a low percentile of recent levels). Sound clearly above that floor means the TV
/// is audible. Version 0 uses only the microphone (or the clip's audio track); TV API state and the on-screen mute
/// icon join later.
public struct SoundEstimator: Sendable {
    public enum State: Equatable, Sendable { case on, off, unknown }

    /// How far above the quiet floor counts as "TV audible".
    public var onMarginDB = 12.0
    /// Below this (absolute dBFS) the room is treated as silent no matter the floor. Guess; tune on real recordings.
    public var silenceDB = -58.0
    /// At or above this (absolute dBFS) the TV is treated as audible. Guess; tune on real recordings.
    public var audibleDB = -45.0
    public var windowSeconds = 90.0

    private var history: [(time: Double, db: Double)] = []
    private var smoothed = TimeSmoother(timeConstant: 0.8)

    public init() {}

    public private(set) var floorDB: Double?
    public private(set) var levelDB: Double?

    public mutating func update(db: Double, at time: Double) {
        let level = smoothed.update(db, at: time)
        levelDB = level
        history.append((time, db))
        history.removeAll { $0.time < time - windowSeconds }
        let sorted = history.map(\.db).sorted()
        floorDB = sorted[Int(Double(sorted.count - 1) * 0.1)]
    }

    public func state(muteIconVisible: Bool?) -> (State, confidence: Double, detail: String) {
        if muteIconVisible == true { return (.off, 0.95, "TV mute icon on screen") }
        guard let level = levelDB else { return (.unknown, 0, "No audio yet") }
        if level < silenceDB { return (.off, 0.8, String(format: "Room silent (%.0f dB)", level)) }
        if level >= audibleDB { return (.on, min(1, 0.6 + (level - audibleDB) / 30), String(format: "Sound audible (%.0f dB)", level)) }
        guard let floor = floorDB, history.count > 8 else {
            return (.unknown, 0.3, String(format: "Learning room level (%.0f dB)", level))
        }
        let above = level - floor
        if above >= onMarginDB {
            return (.on, min(1, 0.5 + above / 40), String(format: "%.0f dB, %.0f dB above room floor", level, above))
        }
        // Near the floor: either muted, or a quiet scene. Stay modest.
        return (.off, 0.5, String(format: "%.0f dB, near room floor", level))
    }
}

/// Predicts the next ad break from how long show segments have been running.
public struct BreakTimer: Sendable {
    /// Guess for a typical show segment before any break has been observed: 8 minutes.
    /// Football and most US cable run roughly 6 to 12 minutes between breaks; it adapts once breaks are seen.
    public var defaultSegmentSeconds = 8.0 * 60
    /// A frozen game clock for this long hints that a break may be coming (timeouts, reviews, quarter ends).
    public var clockStoppedSeconds = 20.0

    public private(set) var segmentLengths: [Double] = []
    public private(set) var contentStartedAt: Double?
    public private(set) var lastBreakEndedAt: Double?
    private var lastClock: String?
    private var clockSince: Double?

    public init() {}

    public var typicalSegment: Double {
        guard !segmentLengths.isEmpty else { return defaultSegmentSeconds }
        let s = segmentLengths.sorted()
        return s[s.count / 2]
    }

    public mutating func contentStarted(at time: Double) {
        if contentStartedAt == nil { contentStartedAt = time }
    }

    public mutating func adBreakStarted(at time: Double) {
        if let start = contentStartedAt, time - start > 60 { segmentLengths.append(time - start) }
        contentStartedAt = nil
    }

    public mutating func adBreakEnded(at time: Double) {
        lastBreakEndedAt = time
        contentStartedAt = time
    }

    public mutating func observeGameClock(_ clock: String?, at time: Double) {
        guard let clock else { return }
        if clock != lastClock {
            lastClock = clock
            clockSince = time
        }
    }

    public func clockFrozen(at time: Double) -> Bool {
        guard let since = clockSince else { return false }
        return time - since >= clockStoppedSeconds
    }

    /// 0...1 chance an ad break starts soon, with a human-readable reason.
    public func likelihood(at time: Double) -> (Double, String) {
        var p = 0.0
        var reasons: [String] = []
        if let start = contentStartedAt {
            let elapsed = time - start
            let typical = typicalSegment
            p = min(1, max(0, (elapsed - 0.6 * typical) / (0.4 * typical)))
            let known = lastBreakEndedAt != nil ? "since last break" : "of program seen"
            reasons.append(String(format: "%@ %@, typical %@", Self.mmss(elapsed), known, Self.mmss(typical)))
        }
        if clockFrozen(at: time) {
            p = min(1, p + 0.3)
            reasons.append("game clock stopped")
        }
        return (p, reasons.isEmpty ? "No program timing yet" : reasons.joined(separator: "; "))
    }

    static func mmss(_ s: Double) -> String {
        let t = Int(s.rounded())
        return String(format: "%d:%02d", t / 60, t % 60)
    }
}
