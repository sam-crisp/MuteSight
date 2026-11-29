import Foundation

/// A streaming service's ad indicator, e.g. "Ad 2:30", "Ad 1 of 3 · 0:24", "Sponsored".
public struct AdBadge: Equatable, Sendable {
    public var text: String
    /// Seconds left in the ad break, when the badge shows a countdown.
    public var remainingSeconds: Int?
    /// "Ad 1 of 3" → (1, 3).
    public var position: (index: Int, count: Int)?
    public var box: NormRect

    public static func == (a: AdBadge, b: AdBadge) -> Bool {
        a.text == b.text && a.remainingSeconds == b.remainingSeconds
            && a.position?.index == b.position?.index && a.position?.count == b.position?.count
            && a.box == b.box
    }
}

/// What the on-screen text says about the current moment.
public struct TextCues: Equatable, Sendable {
    public var adBadge: AdBadge?
    /// 0...1, words typical of trailers and promos ("in theaters", "rated PG-13", "next on", "8/7c").
    public var previewScore: Double = 0
    /// 0...1, words typical of ads ("$", ".com", "terms apply", "visit").
    public var adTextScore: Double = 0
    /// A game clock seen in a score bar region, e.g. "6:35".
    public var gameClock: String?
    /// A period marker near the clock, e.g. "2ND", "4TH", "QTR", "HALF".
    public var periodMarker: String?
    public var previewMatches: [String] = []
    public var adTextMatches: [String] = []

    public init() {}

    public var looksLikeSportsScoreBar: Bool { gameClock != nil && periodMarker != nil }
}

/// Turns raw OCR output into ad / preview / sports cues. Service-agnostic: it looks for any "Ad" badge in any corner,
/// because every streaming service draws its badge differently (see the README and the plan doc).
public enum ScreenTextParser {
    /// How close to an edge (normalized) a badge must sit to count as a corner badge.
    public static let cornerMargin = 0.28

    /// - Parameter badgeHint: where an "Ad" badge was seen recently. A bare countdown ("2:13") at that spot counts as
    ///   the badge, because OCR sometimes drops the small "Ad" word next to the timer.
    public static func parse(_ items: [TextItem], badgeHint: NormRect? = nil) -> TextCues {
        var cues = TextCues()
        cues.adBadge = findAdBadge(items) ?? badgeHint.flatMap { findBareCountdown(items, near: $0) }

        let allText = items.map { $0.text.lowercased() }.joined(separator: " \u{2022} ")
        cues.previewMatches = matches(in: allText, patterns: previewPatterns)
        cues.adTextMatches = matches(in: allText, patterns: adTextPatterns)
        cues.previewScore = min(1, Double(cues.previewMatches.count) / 2)
        cues.adTextScore = min(1, Double(cues.adTextMatches.count) / 3)

        // Score bars live along the bottom or top edge.
        let bands = items.filter { $0.box.midY > 0.72 || $0.box.midY < 0.2 }
        for item in bands {
            let t = item.text
            if cues.gameClock == nil, let clock = firstMatch(t, #"(?<![\d:])([0-5]?\d:[0-5]\d)(?![\d:])"#) {
                cues.gameClock = clock
            }
            if cues.periodMarker == nil,
               let period = firstMatch(t.uppercased(), #"\b(1ST|2ND|3RD|4TH|OT|QTR|HALF|HALFTIME|TOP|BOT|END|FINAL|P[1-3])\b"#) {
                cues.periodMarker = period
            }
        }
        return cues
    }

    // MARK: - Ad badge

    static func findAdBadge(_ items: [TextItem]) -> AdBadge? {
        for item in items where isInCorner(item.box) {
            let raw = item.text.trimmingCharacters(in: .whitespaces)
            let lower = raw.lowercased()
            let isBadge =
                lower.range(of: #"^ads?\b(?!-)"#, options: .regularExpression) != nil
                || lower.range(of: #"\bad\s*\d+\s*of\s*\d+"#, options: .regularExpression) != nil
                || lower.range(of: #"^(sponsored|advertisement|commercial)\b"#, options: .regularExpression) != nil
                || lower.range(of: #"\b(ad break|ads? will end|video will play after ad)\b"#, options: .regularExpression) != nil
            guard isBadge else { continue }

            var badge = AdBadge(text: raw, remainingSeconds: nil, position: nil, box: item.box)
            badge.remainingSeconds = countdownSeconds(raw)
                ?? neighbors(of: item, in: items).lazy.compactMap { countdownSeconds($0.text) }.first
            if let m = captures(lower, #"ad\s*(\d+)\s*of\s*(\d+)"#), m.count == 2, let i = Int(m[0]), let n = Int(m[1]) {
                badge.position = (i, n)
            }
            return badge
        }
        return nil
    }

    /// A countdown alone, sitting where the badge was.
    static func findBareCountdown(_ items: [TextItem], near hint: NormRect) -> AdBadge? {
        for item in items where isInCorner(item.box) {
            guard abs(item.box.midX - hint.midX) < 0.1, abs(item.box.midY - hint.midY) < 0.06,
                  let seconds = countdownSeconds(item.text) else { continue }
            return AdBadge(text: item.text, remainingSeconds: seconds, position: nil, box: item.box)
        }
        return nil
    }

    static func isInCorner(_ box: NormRect) -> Bool {
        let nearSide = box.x < cornerMargin || box.maxX > 1 - cornerMargin
        let nearTopOrBottom = box.y < cornerMargin || box.maxY > 1 - cornerMargin
        return nearSide && nearTopOrBottom
    }

    /// Text on the same line, just beside the badge (OCR often splits "Ad" and "2:30").
    static func neighbors(of item: TextItem, in items: [TextItem]) -> [TextItem] {
        items.filter { other in
            other != item
                && abs(other.box.midY - item.box.midY) < max(item.box.height, 0.02)
                && abs(other.box.midX - item.box.midX) < 0.15
        }
    }

    /// "2:30" → 150. Ignores clock-like strings longer than an hour.
    public static func countdownSeconds(_ text: String) -> Int? {
        guard let m = captures(text, #"(?<![\d:])(\d{1,2}):([0-5]\d)(?![\d:])"#), m.count == 2,
              let minutes = Int(m[0]), let seconds = Int(m[1]), minutes < 60 else { return nil }
        return minutes * 60 + seconds
    }

    // MARK: - Keyword lists (tunable)

    static let previewPatterns: [String] = [
        #"\bin theaters\b"#, #"\bonly in theaters\b"#, #"\bcoming soon\b"#, #"\brated (g|pg|pg-13|r|tv-\w+)\b"#,
        #"\bpg-13\b"#, #"\bnow streaming\b"#, #"\bstreaming (now|soon)\b"#, #"\bpremieres?\b"#, #"\bseries premiere\b"#,
        #"\bseason premiere\b"#, #"\bnew episodes?\b"#, #"\bnext on\b"#, #"\bup next\b"#, #"\btonight\b"#,
        #"\bthis (fall|winter|spring|summer)\b"#, #"\b\d{1,2}(/\d{1,2})?c\b"#, #"\btrailer\b"#, #"\bonly on\b"#,
        #"\bwatch (it )?(now|live)\b"#, #"\b(sunday|monday|tuesday|wednesday|thursday|friday|saturday)s?\b"#,
    ]

    static let adTextPatterns: [String] = [
        #"\$\s?\d"#, #"\d+%\s*off\b"#, #"\.com\b"#, #"\bwww\."#, #"\bterms apply\b"#, #"\brestrictions apply\b"#,
        #"\bcall now\b"#, #"\bvisit\b"#, #"\bdownload the app\b"#, #"\bsign up\b"#, #"\blimited time\b"#,
        #"\bapr\b"#, #"\boffer\b"#, #"\bsave (up to|big)\b"#, #"\bavailable at\b"#, #"\bask your doctor\b"#,
    ]

    // MARK: - Regex helpers

    static func matches(in text: String, patterns: [String]) -> [String] {
        patterns.compactMap { p in
            text.range(of: p, options: .regularExpression).map { String(text[$0]) }
        }
    }

    static func firstMatch(_ text: String, _ pattern: String) -> String? {
        captures(text, pattern)?.first
    }

    /// Returns capture groups (or the whole match when the pattern has none).
    static func captures(_ text: String, _ pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let ns = text as NSString
        guard let m = regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if m.numberOfRanges == 1 { return [ns.substring(with: m.range)] }
        return (1..<m.numberOfRanges).compactMap { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }
}
