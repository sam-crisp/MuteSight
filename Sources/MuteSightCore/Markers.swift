import Foundation

/// On-screen player graphics that streaming services show during ads and previews. These are the primary signal:
/// almost every ad-supported service draws a fixed ad counter, and previews and recaps come with Skip / Continue
/// buttons.
public enum MarkerKind: String, Codable, CaseIterable, Sendable {
    /// "Ad", "Ad 1 of 3", "Ad · 0:24", "Ads 2:30", "Sponsored", "Your video will play after ad", or a bare countdown
    /// sitting where a counter was just seen.
    case adCounter
    /// "Skip Ad", "Skip Ads", or a bare "Skip" button (YouTube-style skippable ads).
    case skipAd
    /// "Skip Intro", "Skip Recap", "Skip Preview", "Skip Trailer", "Skip Credits".
    case skipPreview
    /// "Continue Watching", "Next Episode", "Up Next", "Watch Credits", "Play Next", "Are you still watching?".
    case continuePrompt

    public var isAd: Bool { self == .adCounter || self == .skipAd }
}

public struct Marker: Equatable, Sendable {
    public var kind: MarkerKind
    public var text: String
    /// Where it sits on the TV screen (top-left origin, normalized).
    public var box: NormRect
    /// Seconds left in the ad break, when the counter shows a countdown.
    public var remainingSeconds: Int?
    /// "Ad 1 of 3" → 1 and 3.
    public var adIndex: Int?
    public var adCount: Int?

    public init(kind: MarkerKind, text: String, box: NormRect, remainingSeconds: Int? = nil,
                adIndex: Int? = nil, adCount: Int? = nil) {
        self.kind = kind
        self.text = text
        self.box = box
        self.remainingSeconds = remainingSeconds
        self.adIndex = adIndex
        self.adCount = adCount
    }

    public var summary: String {
        var s = "\"\(text)\""
        if let i = adIndex, let n = adCount { s += ", ad \(i) of \(n)" }
        if let r = remainingSeconds { s += String(format: ", %d:%02d left", r / 60, r % 60) }
        return s
    }
}

/// Where a service's markers usually sit, used to decide which parts of the screen to read first.
///
/// These are starting points, not rules: the scanner reads every corner anyway, and it learns the exact spot the
/// first time a marker shows up. Only YouTube TV's top-right counter has been confirmed on Sam's own TV
/// (IMG_2662.MOV). The others are unverified guesses until we have a clip from each service.
public struct PlatformHint: Sendable {
    public var name: String
    public var counterZone: ScreenZone
    public var skipZone: ScreenZone
    public var verified: Bool

    public static let all: [PlatformHint] = [
        .init(name: "YouTube TV", counterZone: .topRight, skipZone: .bottomRight, verified: true),
        .init(name: "YouTube", counterZone: .bottomLeft, skipZone: .bottomRight, verified: false),
        .init(name: "Hulu", counterZone: .topRight, skipZone: .bottomRight, verified: false),
        .init(name: "Peacock", counterZone: .topRight, skipZone: .bottomRight, verified: false),
        .init(name: "Netflix", counterZone: .topRight, skipZone: .bottomRight, verified: false),
        .init(name: "Prime Video", counterZone: .bottomLeft, skipZone: .bottomRight, verified: false),
        .init(name: "Max", counterZone: .topRight, skipZone: .bottomRight, verified: false),
        .init(name: "Tubi", counterZone: .topLeft, skipZone: .bottomRight, verified: false),
        .init(name: "Paramount+", counterZone: .topRight, skipZone: .bottomRight, verified: false),
        .init(name: "Disney+ / ESPN", counterZone: .topRight, skipZone: .bottomRight, verified: false),
    ]
}

/// The parts of the screen the marker scanner reads, at higher zoom than a full-screen OCR pass.
public enum ScreenZone: String, CaseIterable, Codable, Sendable {
    case topLeft, topRight, bottomLeft, bottomRight

    /// Each zone covers a corner generously (a third of the width, a quarter of the height), so a counter or button
    /// anywhere near that corner is caught.
    public var rect: NormRect {
        switch self {
        case .topLeft: return NormRect(x: 0, y: 0, width: 0.34, height: 0.25)
        case .topRight: return NormRect(x: 0.66, y: 0, width: 0.34, height: 0.25)
        case .bottomLeft: return NormRect(x: 0, y: 0.75, width: 0.34, height: 0.25)
        case .bottomRight: return NormRect(x: 0.66, y: 0.75, width: 0.34, height: 0.25)
        }
    }

    public static func containing(_ box: NormRect) -> ScreenZone? {
        allCases.first { $0.rect.contains(x: box.midX, y: box.midY) }
    }
}

/// Recognizes markers in OCR text. Service-agnostic wording; positions are only used to accept a bare countdown.
public enum MarkerParser {
    /// - Parameter counterHint: where an ad counter was seen recently. A bare countdown ("2:13") there counts as the
    ///   counter, because OCR often drops the small "Ad" word next to the timer.
    public static func parse(_ items: [TextItem], counterHint: NormRect? = nil) -> [Marker] {
        var markers: [Marker] = []
        for item in items {
            if let m = classify(item, in: items) { markers.append(m) }
        }
        if !markers.contains(where: { $0.kind == .adCounter }), let hint = counterHint {
            for item in items {
                guard abs(item.box.midX - hint.midX) < 0.1, abs(item.box.midY - hint.midY) < 0.06,
                      let seconds = ScreenTextParser.countdownSeconds(item.text) else { continue }
                markers.append(Marker(kind: .adCounter, text: item.text, box: item.box, remainingSeconds: seconds))
                break
            }
        }
        return markers
    }

    static func classify(_ item: TextItem, in items: [TextItem]) -> Marker? {
        let raw = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = raw.lowercased()
        func has(_ pattern: String) -> Bool { lower.range(of: pattern, options: .regularExpression) != nil }

        // Order matters: "Skip Intro" before bare "Skip".
        if has(#"\bskip\s*(the\s*)?(intro|recap|preview|previews|trailer|credits|opening|summary)\b"#) {
            return Marker(kind: .skipPreview, text: raw, box: item.box)
        }
        if has(#"\bskip\s*ads?\b"#) || has(#"^skip\s*[›>»]?$"#) {
            return Marker(kind: .skipAd, text: raw, box: item.box)
        }
        if has(#"\b(continue watching|next episode|up next|watch credits|play next|are you still watching|episode starts in|next episode in)\b"#) {
            return Marker(kind: .continuePrompt, text: raw, box: item.box)
        }

        // Ad counters live near an edge; the same words in the middle of the picture are usually part of an ad's
        // own creative or the show itself.
        guard ScreenTextParser.isInCorner(item.box) else { return nil }
        let isCounter =
            has(#"^ads?\b(?!-)"#)
            || has(#"\bad\s*\d+\s*(of|/)\s*\d+"#)
            || has(#"^(sponsored|advertisement|commercial)\b"#)
            || has(#"\b(ad break|ads? will end|commercial break|video will play after ads?)\b"#)
            || has(#"\byour (show|video|program|movie|episode) will (resume|return|play|continue)\b"#)
        guard isCounter else { return nil }

        var marker = Marker(kind: .adCounter, text: raw, box: item.box)
        marker.remainingSeconds = ScreenTextParser.countdownSeconds(raw)
            ?? ScreenTextParser.neighbors(of: item, in: items).lazy.compactMap { ScreenTextParser.countdownSeconds($0.text) }.first
        if let m = ScreenTextParser.captures(lower, #"ad\s*(\d+)\s*(?:of|/)\s*(\d+)"#), m.count == 2 {
            marker.adIndex = Int(m[0])
            marker.adCount = Int(m[1])
        }
        return marker
    }
}
