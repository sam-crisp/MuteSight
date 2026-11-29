import CoreGraphics
import Foundation
import MuteSightCore
import Vision

/// Small on-device fingerprints of what was on screen, labeled ad or show, so repeat commercials are recognized
/// with or without an ad counter.
///
/// Each fingerprint is a Vision feature print (`VNGenerateImageFeaturePrintRequest`) of the straightened screen.
/// Matching is nearest neighbor: a frame matches ads when its nearest ad is closer than `matchBelow` and clearly
/// closer than the nearest show frame. Thresholds are first guesses; the replay tool prints distances to tune them.
public final class FingerprintLibrary {
    public struct Entry {
        public var print: VNFeaturePrintObservation
        public var kind: FrameLabel.Kind
        public var firm: Bool
        public var source: String
        public var added: Date
        /// Times this entry was matched while other evidence agreed. Two or more makes a soft entry firm.
        public var hits: Int
        /// Entries from the current run are not matched against frames close in time (the same ad a second
        /// later would match itself).
        var session: UUID
        var time: Double

        public var isFirm: Bool { firm || hits >= 2 }
    }

    public var matchBelow = 0.45
    /// The nearest match must be at most this fraction of the other kind's nearest distance.
    public var clearMargin = 0.85
    /// A new frame this close to a saved one of the same kind is not saved again (it bumps nothing).
    public var duplicateBelow = 0.12
    public var maxAds = 1500
    public var maxContent = 600
    /// Ignore same-run entries this close in time when matching.
    public var sameRunExclusionSeconds = 45.0

    public private(set) var entries: [Entry] = []
    private let session = UUID()

    public init() {}

    public var adCount: Int { entries.filter { $0.kind == .ad }.count }
    public var contentCount: Int { entries.filter { $0.kind == .content }.count }

    public static func featurePrint(of image: CGImage) -> VNFeaturePrintObservation? {
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFill
        try? VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return request.results?.first
    }

    /// Nearest distances to each kind, ignoring entries from this run that are close in time.
    public func nearest(_ print: VNFeaturePrintObservation, at time: Double) -> (ad: (Double, Int)?, content: (Double, Int)?) {
        var best: [FrameLabel.Kind: (Double, Int)] = [:]
        for (i, e) in entries.enumerated() {
            if e.session == session && abs(e.time - time) < sameRunExclusionSeconds { continue }
            var d: Float = 0
            guard (try? print.computeDistance(&d, to: e.print)) != nil else { continue }
            if best[e.kind].map({ Double(d) < $0.0 }) ?? true { best[e.kind] = (Double(d), i) }
        }
        return (best[.ad], best[.content])
    }

    public func match(_ print: VNFeaturePrintObservation, at time: Double) -> FingerprintMatch? {
        let n = nearest(print, at: time)
        func verdict(_ kind: FrameLabel.Kind, _ mine: (Double, Int)?, _ other: (Double, Int)?) -> FingerprintMatch? {
            guard let mine, mine.0 < matchBelow, other.map({ mine.0 <= $0.0 * clearMargin }) ?? true else { return nil }
            return FingerprintMatch(kind: kind, distance: mine.0, otherDistance: other?.0, firm: entries[mine.1].isFirm)
        }
        return verdict(.ad, n.ad, n.content) ?? verdict(.content, n.content, n.ad)
    }

    /// Saves `print` under `label`, unless it duplicates a saved frame. A firm label makes a duplicate firm. A soft
    /// label counts as a hit only when it comes from another moment (another run, or a minute apart), so one mistaken
    /// mute can't confirm itself. A firm label overrides a soft entry of the other kind that it duplicates.
    public func add(_ print: VNFeaturePrintObservation, label: FrameLabel, at time: Double) {
        let n = nearest(print, at: .infinity)  // include this run's entries for de-duplication
        let same = label.kind == .ad ? n.ad : n.content
        let other = label.kind == .ad ? n.content : n.ad
        if let same, same.0 < duplicateBelow {
            let e = entries[same.1]
            if label.firm {
                entries[same.1].firm = true
            } else if e.session != session || abs(e.time - time) > 60 {
                entries[same.1].hits += 1
            }
        } else {
            entries.append(Entry(print: print, kind: label.kind, firm: label.firm, source: label.source, added: Date(),
                                 hits: 0, session: session, time: time))
        }
        if let other, other.0 < duplicateBelow, label.firm, !entries[other.1].isFirm {
            entries.remove(at: other.1)
        }
        trim()
    }

    /// Keeps the library bounded: drops the oldest soft entries first, then the oldest.
    private func trim() {
        for (kind, cap) in [(FrameLabel.Kind.ad, maxAds), (.content, maxContent)] {
            while entries.filter({ $0.kind == kind }).count > cap {
                let i = entries.firstIndex { $0.kind == kind && !$0.isFirm } ?? entries.firstIndex { $0.kind == kind }!
                entries.remove(at: i)
            }
        }
    }

    // MARK: - Saving

    private struct Meta: Codable {
        var kind: FrameLabel.Kind
        var firm: Bool
        var source: String
        var added: Date
        var hits: Int
    }

    public func save(to url: URL) throws {
        // One archive per print: archiving the whole array nests the prints' timeRange dictionaries too deep
        // for NSKeyedUnarchiver to read back ("contains too many nested (NSDictionary)s").
        let blobs = try entries.map { try NSKeyedArchiver.archivedData(withRootObject: $0.print, requiringSecureCoding: true) }
        let data = try PropertyListEncoder().encode(blobs)
        let meta = try JSONEncoder().encode(entries.map { Meta(kind: $0.kind, firm: $0.firm, source: $0.source, added: $0.added, hits: $0.hits) })
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try data.write(to: url.appendingPathComponent("prints.archive"), options: .atomic)
        try meta.write(to: url.appendingPathComponent("entries.json"), options: .atomic)
    }

    /// Loads a library saved with `save(to:)`. Missing files mean an empty library.
    public func load(from url: URL) throws {
        let printsURL = url.appendingPathComponent("prints.archive")
        let metaURL = url.appendingPathComponent("entries.json")
        guard FileManager.default.fileExists(atPath: printsURL.path),
              FileManager.default.fileExists(atPath: metaURL.path) else { return }
        let blobs = try PropertyListDecoder().decode([Data].self, from: Data(contentsOf: printsURL))
        let prints = try blobs.map { blob -> VNFeaturePrintObservation in
            guard let p = try NSKeyedUnarchiver.unarchivedObject(ofClass: VNFeaturePrintObservation.self, from: blob) else {
                throw CocoaError(.coderReadCorrupt)
            }
            return p
        }
        let meta = try JSONDecoder().decode([Meta].self, from: Data(contentsOf: metaURL))
        let other = UUID()  // loaded entries are never "this run"
        entries = zip(prints, meta).map { p, m in
            Entry(print: p, kind: m.kind, firm: m.firm, source: m.source, added: m.added, hits: m.hits,
                  session: other, time: 0)
        }
    }
}
