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
    /// A new verdict from the vision-language model, delivered on the first frame after it arrived.
    public var judge: JudgeVerdict?

    public init(
        time: Double,
        text: [TextItem]? = nil,
        markerText: [TextItem]? = nil,
        logoScore: Double? = nil,
        scoreBarScore: Double? = nil,
        audioLevelDB: Double? = nil,
        muteIconVisible: Bool? = nil,
        fingerprint: FingerprintMatch? = nil,
        fingerprintChecked: Bool = false,
        judge: JudgeVerdict? = nil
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
        self.judge = judge
    }
}

/// What an on-device vision-language model said about one straightened TV frame.
public struct JudgeVerdict: Equatable, Codable, Sendable {
    public enum Label: String, Codable, Sendable { case program, ad, promo }
    public var label: Label
    /// 0...1. The model's own confidence when it gives one, otherwise a default for a clean one-word answer.
    public var confidence: Double
    /// The model's short reason, e.g. "The text 'Allstate' … typical of an advertisement".
    public var clues: String
    /// Clip / session time of the frame the model looked at (seconds).
    public var time: Double
    /// How long the model took to answer (seconds).
    public var seconds: Double
    /// What the model saw on screen, when it was asked (nil = not answered).
    public var cues = Cues()
    /// True when this verdict was reused for a frame that hadn't changed (no model call was made).
    public var reused = false

    public struct Cues: Equatable, Codable, Sendable {
        /// A sports score bar / scorebug.
        public var scorebug: Bool?
        /// A channel logo in a corner (e.g. "ESPN2").
        public var networkBug: Bool?
        /// An advertiser's brand logo.
        public var brandLogo: Bool?
        /// Fine print, a web address or a phone number.
        public var smallPrint: Bool?
        /// A few words on what program this is (sport, teams, show, network), when visible.
        public var programHint: String?
        /// The model mentioned the streaming service's "Ad" badge or countdown.
        public var adBadge: Bool?
        /// Cues the model didn't answer directly, read from its reason ("…a scoreboard…", "…the Allstate logo…").
        public func fillingIn(from reason: String) -> Cues {
            let r = reason.lowercased()
            func has(_ words: [String]) -> Bool { words.contains { r.contains($0) } }
            var c = self
            if c.scorebug == nil, has(["scoreboard", "score bar", "scorebug", "score bug", "game clock"]) { c.scorebug = true }
            if c.networkBug == nil, has(["espn", "network logo", "channel logo"]) { c.networkBug = true }
            if c.brandLogo == nil, has(["logo", "brand", "tagline", "slogan"]), !has(["network logo", "channel logo"]) { c.brandLogo = true }
            if c.smallPrint == nil, has(["$", "www", ".com", "phone number", "price", "fine print", "disclaimer", "offer"]) { c.smallPrint = true }
            // Only a positive mention ("shows the 'Ad' badge"), not "no ad counter" or "without an ad label".
            if c.adBadge == nil, has(["ad counter", "ad badge", "'ad'", "\"ad\"", "ad label", "ad countdown", "ad timer"]),
               !has(["no ad", "without", "not ", "lacks", "absence", "isn't", "there is no", "no visible"]) { c.adBadge = true }
            return c
        }

        public init(scorebug: Bool? = nil, networkBug: Bool? = nil, brandLogo: Bool? = nil, smallPrint: Bool? = nil,
                    programHint: String? = nil) {
            self.scorebug = scorebug
            self.networkBug = networkBug
            self.brandLogo = brandLogo
            self.smallPrint = smallPrint
            self.programHint = programHint
        }
    }

    public init(label: Label, confidence: Double, clues: String, time: Double, seconds: Double = 0, cues: Cues = Cues()) {
        self.label = label
        self.confidence = min(1, max(0, confidence))
        self.clues = clues
        self.time = time
        self.seconds = seconds
        self.cues = cues
    }

    /// Parses a reply to the "answer word first" prompt ("AD\n\nThe text 'Allstate' …"), or a JSON reply
    /// ({"label": "ad", "confidence": 90, "clues": "…"}). Returns nil when no label can be found.
    public static func parse(_ reply: String, time: Double, seconds: Double = 0, defaultConfidence: Double = 0.8) -> JudgeVerdict? {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        func firstMatch(_ pattern: String, in s: String) -> [String]? {
            guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
                  let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
            return (0..<m.numberOfRanges).map { i in
                Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
            }
        }
        func yesNo(_ key: String) -> Bool? {
            guard let m = firstMatch("\"\(key)\"\\s*:\\s*\"?(y|n|yes|no|true|false)\\b", in: lower) else { return nil }
            return m[1].hasPrefix("y") || m[1] == "true"
        }
        let cues = Cues(scorebug: yesNo("scorebug"), networkBug: yesNo("network_bug"), brandLogo: yesNo("brand_logo"),
                        smallPrint: yesNo("small_print_or_url_or_phone") ?? yesNo("small_print"),
                        programHint: firstMatch(#""program_hint"\s*:\s*"([^"]*)"#, in: text)?[1]
                            .trimmingCharacters(in: .whitespaces).nilIfEmpty)
        let jsonLabel = firstMatch(#""label"\s*:\s*"(program|ad|promo)""#, in: lower).flatMap { Label(rawValue: $0[1]) }
        let leadWord = firstMatch(#"^[\W_]*(program|ad|advertisement|commercial|promo)\b"#, in: lower)
            .map { $0[1] == "program" ? Label.program : $0[1] == "promo" ? Label.promo : Label.ad }
        if let label = leadWord ?? jsonLabel, jsonLabel != nil || lower.contains("{") {
            // Word-first answer followed by JSON, or JSON alone. The leading word wins when both are there.
            var conf = defaultConfidence
            if let c = firstMatch(#""confidence"\s*:\s*([0-9.]+)"#, in: lower), let v = Double(c[1]) {
                conf = v > 1 ? v / 100 : v
            }
            let clues = firstMatch(#""clues"\s*:\s*\[?\s*"([^"]*)"#, in: text)?[1] ?? ""
            return JudgeVerdict(label: label, confidence: conf, clues: clues, time: time, seconds: seconds, cues: cues)
        }
        guard let m = firstMatch(#"^[\W_]*(program|ad|advertisement|commercial|promo)\b"#, in: lower) else { return nil }
        let label: Label = m[1] == "program" ? .program : m[1] == "promo" ? .promo : .ad
        var clues = String(text.dropFirst(m[0].count)).trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        if clues.lowercased().hasPrefix("reason") {
            clues = String(clues.dropFirst(6)).trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
        }
        return JudgeVerdict(label: label, confidence: defaultConfidence, clues: clues, time: time, seconds: seconds)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
