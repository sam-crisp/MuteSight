import Foundation

/// What's being watched, carried with every question to the model: the title, what kind of program it is, the
/// service or network, how it looks, and whether it's live TV or on-demand streaming.
///
/// Built by majority vote over the model's "identify" answers, or from what Sam types ("Watching: SNL").
public struct ProgramCard: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case liveSports = "live sports"
        case news
        case sketchComedy = "sketch comedy"
        case sitcom
        case talkShow = "talk show"
        case drama
        case movie
        case kids
        case reality
        case other

        /// Comedy and variety shows run parody commercials and pre-taped sketches inside the program.
        public var hasParodyAds: Bool { self == .sketchComedy || self == .sitcom || self == .talkShow }
    }

    public enum Mode: String, Codable, CaseIterable, Sendable {
        /// Live TV: sports, news, a channel. Commercials are part of the broadcast; the model decides.
        case live
        /// Streaming episodes and movies: ads come with the service's own "Ad" counter; that decides.
        case onDemand = "on-demand"
    }

    public var title: String
    public var kind: Kind
    public var service: String?
    /// A few words on how the program looks (set, cast style, letterbox, network logo).
    public var look: String?
    /// What the model said about live vs on-demand (nil = it didn't say).
    public var modelSaysLive: Bool?
    /// Sam's choice, which wins over everything else.
    public var modeOverride: Mode?
    /// True when Sam typed the title.
    public var fromUser = false

    public init(title: String, kind: Kind = .other, service: String? = nil, look: String? = nil,
                modelSaysLive: Bool? = nil, modeOverride: Mode? = nil, fromUser: Bool = false) {
        self.title = title
        self.kind = kind
        self.service = service
        self.look = look
        self.modelSaysLive = modelSaysLive
        self.modeOverride = modeOverride
        self.fromUser = fromUser
    }

    static let streamingServices = ["peacock", "netflix", "hulu", "max", "hbo", "disney", "prime", "amazon",
                                    "paramount", "apple tv", "youtube", "tubi", "pluto", "roku", "sling", "fubo"]

    public var isStreamingService: Bool {
        guard let s = service?.lowercased() else { return false }
        return Self.streamingServices.contains { s.contains($0) }
    }

    /// Live or on-demand: Sam's choice; else live sports and news are live; else a streaming service means
    /// on-demand (even when the model says "live": "Saturday Night Live" on Peacock is a recording with Peacock ads);
    /// else what the model said; else live.
    public var mode: Mode { modeAndReason.mode }

    /// The mode and a few words on why, for the UI.
    public var modeAndReason: (mode: Mode, reason: String) {
        if let modeOverride { return (modeOverride, "you chose it") }
        if kind == .liveSports { return (.live, "live sports") }
        if kind == .news { return (.live, "news") }
        if isStreamingService, let s = service { return (.onDemand, "\(s) is a streaming service") }
        if let live = modelSaysLive { return (live ? .live : .onDemand, live ? "the model says it's live" : "the model says it's on-demand") }
        return (.live, "no streaming service seen")
    }

    /// The sentences added to every judge prompt. `counterVisible`: whether the ad counter scan sees one right now.
    public func promptContext(audio: [String] = [], counterVisible: Bool? = nil) -> String {
        var s = "The program being watched is \(title)"
        var details: [String] = [kind.rawValue]
        if let service, !service.isEmpty { details.append("on \(service)") }
        details.append(mode == .live ? "live" : "on-demand streaming")
        s += " (" + details.joined(separator: ", ") + ")."
        if let look, !look.isEmpty { s += " It usually looks like: \(look)." }
        if kind == .liveSports {
            s += " Commercials sometimes imitate it (for example insurance ads with athletes or sports scenes); "
                + "if the frame lacks its scorebug, teams or network logo, lean AD."
        }
        if kind.hasParodyAds {
            s += " This program contains parody commercials and pre-taped sketches; these are PART OF THE PROGRAM. "
                + "Only call AD for a real commercial break: the service's ad counter or 'Ad' badge, brand end cards "
                + "with legal fine print, or a product or web address call to action."
        }
        if mode == .onDemand || isStreamingService {
            s += " Streaming ads usually show an on-screen ad counter or 'Ad' label; without one, lean PROGRAM."
        }
        if let counterVisible {
            s += counterVisible ? " An ad counter IS visible on screen right now." : " An ad counter is NOT visible on screen right now."
        }
        if !audio.isEmpty { s += " Audio: " + audio.joined(separator: ", ") + "." }
        return s
    }

    // MARK: - Identify answers

    /// Parses the identify prompt's five lines ("Title: …", "Kind: …", "Service: …", "Live: …", "Look: …").
    public static func parseIdentify(_ reply: String) -> ProgramCard? {
        var fields: [String: String] = [:]
        for line in reply.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*-#"))).lowercased()
            let value = parts[1].trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "*\".")))
            if !value.isEmpty { fields[key] = value }
        }
        func unknown(_ s: String?) -> Bool {
            guard let s = s?.lowercased() else { return true }
            return s.isEmpty || s.contains("unknown") || s.hasPrefix("n/a") || s == "none" || s == "not visible"
        }
        guard let title = fields["title"], !unknown(title) else { return nil }
        let kindText = fields["kind"]?.lowercased() ?? ""
        let kind = Kind.allCases.first { kindText.contains($0.rawValue) }
            ?? (kindText.contains("sport") || kindText.contains("game") ? .liveSports
                : kindText.contains("comedy") ? .sketchComedy : kindText.contains("film") ? .movie : .other)
        let liveText = fields["live"]?.lowercased()
        let live: Bool? = liveText.map { $0.hasPrefix("yes") || $0.contains("live") && !$0.contains("on-demand") && !$0.hasPrefix("no") }
        return ProgramCard(title: title, kind: kind, service: unknown(fields["service"]) ? nil : fields["service"],
                           look: unknown(fields["look"]) ? nil : fields["look"], modelSaysLive: live)
    }

    /// The card most answers agree on: the most common title (case-insensitive), then that title's most common
    /// kind, service and live answer. Ties go to the earliest answer.
    public static func vote(_ cards: [ProgramCard]) -> ProgramCard? {
        guard !cards.isEmpty else { return nil }
        func mode<T: Hashable>(_ values: [T]) -> T? {
            var counts: [T: Int] = [:]
            var order: [T] = []
            for v in values {
                if counts[v] == nil { order.append(v) }
                counts[v, default: 0] += 1
            }
            return order.max { counts[$0]! < counts[$1]! || (counts[$0]! == counts[$1]! && order.firstIndex(of: $0)! > order.firstIndex(of: $1)!) }
        }
        guard let titleKey = mode(cards.map { $0.title.lowercased() }) else { return nil }
        let same = cards.filter { $0.title.lowercased() == titleKey }
        var card = same[0]
        card.kind = mode(same.map(\.kind)) ?? card.kind
        card.service = mode(same.compactMap(\.service)) ?? card.service
        card.look = same.compactMap(\.look).first ?? card.look
        card.modelSaysLive = mode(same.compactMap(\.modelSaysLive))
        return card
    }
}
