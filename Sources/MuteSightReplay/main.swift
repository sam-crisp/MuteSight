import CoreGraphics
import Foundation
import ImageIO
import MuteSightCore
import MuteSightVision
import UniformTypeIdentifiers

// mutesight-replay: run the Version 0 pipeline over a recorded clip and print what the app would show.
//
//   swift run mutesight-replay ~/Movies/IMG_2662.MOV --labels Fixtures/IMG_2662.labels.json
//
// Options:
//   --fps N             analysis frames per second (default 4)
//   --labels FILE       ground-truth segments; prints per-second agreement at the end, exits 1 below --min-accuracy
//   --min-accuracy X    0...1, default 0.9
//   --crop x,y,w,h      manual TV crop, normalized, top-left origin (skips automatic screen detection)
//   --start S           seconds into the clip to start
//   --snapshots DIR     save the straightened screen once per 5 s, to check the crop
//   --library DIR       load the fingerprint library from DIR first and save it back at the end
//   --no-markers        ignore ad counters and Skip / Continue buttons (to test the other signals)
//   --presses LIST      pretend Sam pressed mute / unmute, e.g. "80:mute,104:unmute"
//   --verbose           print OCR text when it is read (full screen and corner scans)

struct Segment: Decodable {
    var start: Double
    var end: Double
    var label: String   // "content", "ad", or "preview"
}

struct Labels: Decodable {
    var clip: String?
    /// Seconds around each boundary that are not scored.
    var tolerance: Double?
    /// Seconds at the start that are not scored, while the detectors learn the logo and score bar.
    var warmup: Double?
    /// Expected sound dot for the whole clip ("on" or "off"), when known.
    var sound: String?
    var segments: [Segment]
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

var args = Array(CommandLine.arguments.dropFirst())
guard let path = args.first, !path.hasPrefix("--") else {
    fail("usage: mutesight-replay <clip> [--fps N] [--labels FILE] [--min-accuracy X] [--crop x,y,w,h] [--start S] [--snapshots DIR] [--verbose]")
}
args.removeFirst()

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let fps = option("--fps").flatMap(Double.init) ?? 4
let minAccuracy = option("--min-accuracy").flatMap(Double.init) ?? 0.9
let verbose = args.contains("--verbose")
let labels: Labels? = option("--labels").map { file in
    guard let data = FileManager.default.contents(atPath: file),
          let decoded = try? JSONDecoder().decode(Labels.self, from: data) else { fail("Could not read labels \(file)") }
    return decoded
}
let snapshotDir = option("--snapshots")
if let snapshotDir { try? FileManager.default.createDirectory(atPath: snapshotDir, withIntermediateDirectories: true) }

let locator = ScreenLocator()
if let crop = option("--crop") {
    let v = crop.split(separator: ",").compactMap { Double($0) }
    guard v.count == 4 else { fail("--crop needs x,y,w,h") }
    locator.manualQuad = ScreenQuad(topLeftOriginRect: CGRect(x: v[0], y: v[1], width: v[2], height: v[3]))
}

var engineConfig = StatusEngine.Config()
var pipelineOptions = AnalysisPipeline.Options()
if args.contains("--no-markers") {
    engineConfig.useMarkers = false
    pipelineOptions.scanMarkers = false
}
let library = FingerprintLibrary()
let libraryDir = option("--library").map { URL(fileURLWithPath: $0) }
if let libraryDir {
    do { try library.load(from: libraryDir) } catch { fail("Could not load library: \(error)") }
    print("Fingerprint library: \(library.adCount) ads, \(library.contentCount) show frames loaded")
}
var presses: [MuteEvent] = (option("--presses") ?? "").split(separator: ",").compactMap { part in
    let bits = part.split(separator: ":")
    guard bits.count == 2, let t = Double(bits[0]) else { return nil }
    return MuteEvent(time: t, change: bits[1].hasPrefix("un") ? .unmuted : .muted, source: "replay")
}
let pipeline = AnalysisPipeline(options: pipelineOptions, engine: StatusEngine(config: engineConfig), locator: locator,
                                library: library)
let source = VideoFileSource(url: URL(fileURLWithPath: path), fps: fps, realtime: false,
                             startAt: option("--start").flatMap(Double.init) ?? 0)

func symbol(_ d: Dot) -> String {
    switch d.level {
    case .on: return "●"
    case .off: return "○"
    case .uncertain: return "◐"
    case .unknown: return "·"
    }
}

func savePNG(_ image: CGImage, to path: String) {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let dest = CGImageDestinationCreateWithURL(url, UTType.png.identifier as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
}

print("time   phase    content  snd ad  prv brk spt net  logo  bar   audio  why")
var lastPrintedSecond = -1
var scored = 0
var agreed = 0
var mismatches: [String] = []
var processing: [Double] = []
var soundScored = 0
var soundAgreed = 0
var lastSnapshotAt = -Double.infinity
var nearestAdBy: [String: [Double]] = [:]
var nearestContentBy: [String: [Double]] = [:]
var markerSeconds: [MarkerKind: Set<Int>] = [:]

let done = DispatchSemaphore(value: 0)
Task.detached {
    for await frame in source.frames() {
        while let p = presses.first, p.time <= frame.time {
            pipeline.engine.noteMuteChange(p)
            presses.removeFirst()
        }
        let out = pipeline.process(frame)
        processing.append(out.processingSeconds)
        let s = out.snapshot
        if let f = s.feedback { print(String(format: "  [%.1fs] ", s.time) + f) }
        if let truth = labels?.segments.first(where: { s.time >= $0.start && s.time < $0.end }) {
            if let d = out.nearestAd { nearestAdBy[truth.label, default: []].append(d) }
            if let d = out.nearestContent { nearestContentBy[truth.label, default: []].append(d) }
        }
        for m in s.activeMarkers { markerSeconds[m.kind, default: []].insert(Int(s.time)) }

        if verbose, let text = out.signals.text, !text.isEmpty {
            print(String(format: "  [%.1fs] OCR: ", s.time) + text.map(\.text).joined(separator: " | "))
        }
        if verbose, let text = out.signals.markerText, !text.isEmpty {
            let zones = out.scannedZones.map(\.rawValue).joined(separator: ",")
            print(String(format: "  [%.1fs] corners (%@): ", s.time, zones as NSString) + text.map(\.text).joined(separator: " | "))
        }
        if let snapshotDir, let screen = out.screen, s.time - lastSnapshotAt >= 5 {
            lastSnapshotAt = s.time
            savePNG(screen, to: "\(snapshotDir)/screen_\(String(format: "%05.1f", s.time)).png")
        }

        let second = Int(s.time)
        guard second != lastPrintedSecond else { continue }
        lastPrintedSecond = second

        let dots = DotKind.allCases.filter { $0 != .content }.map { symbol(s.dot($0)) }.joined(separator: "   ")
        let logo = out.signals.logoScore.map { String(format: "%.2f", $0) } ?? "  - "
        let bar = out.signals.scoreBarScore.map { String(format: "%.2f", $0) } ?? "  - "
        let audio = out.signals.audioLevelDB.map { String(format: "%4.0f", $0) } ?? "   -"
        print(String(format: "%5.1f  %-8@ %5.0f%%   ", s.time, s.phase.rawValue as NSString, s.contentLikelihood * 100)
              + dots + "  \(logo)  \(bar)  \(audio)  \(s.reason)" + (out.screenFound ? "" : "  (no TV found)"))

        if let labels, let truth = labels.segments.first(where: { s.time >= $0.start && s.time < $0.end }) {
            let tol = labels.tolerance ?? 2
            let nearBoundary = labels.segments.contains { abs(s.time - $0.start) < tol || abs(s.time - $0.end) < tol }
            if let expected = labels.sound, s.time >= (labels.warmup ?? 8) {
                soundScored += 1
                if s.dot(.sound).level.rawValue == expected { soundAgreed += 1 }
            }
            if !nearBoundary && s.time >= (labels.warmup ?? 8) {
                scored += 1
                let predicted: String
                switch s.phase {
                case .ad: predicted = "ad"
                case .preview: predicted = "preview"
                case .content: predicted = "content"
                case .unsure: predicted = "unsure"
                }
                if predicted == truth.label { agreed += 1 } else {
                    mismatches.append(String(format: "%.0fs: expected %@, got %@", s.time, truth.label as NSString, predicted as NSString))
                }
            }
        }
    }
    done.signal()
}
done.wait()

print("\nPhase changes:")
for e in pipeline.engine.events { print(String(format: "  %6.1fs  %@", e.time, e.message as NSString)) }

print("\nMarkers seen (seconds of the clip):")
if markerSeconds.isEmpty { print("  none") }
for kind in MarkerKind.allCases {
    guard let secs = markerSeconds[kind]?.sorted(), let first = secs.first, let last = secs.last else { continue }
    print("  \(kind.rawValue): \(secs.count) s, from \(first)s to \(last)s")
}

func median(_ v: [Double]) -> String {
    guard !v.isEmpty else { return "-" }
    return String(format: "%.2f", v.sorted()[v.count / 2])
}
print("\nFingerprints: library now \(library.adCount) ads, \(library.contentCount) show frames; \(pipeline.engine.events.count) events")
for label in ["content", "ad", "preview"] where nearestAdBy[label] != nil || nearestContentBy[label] != nil {
    print("  during \(label): median distance to nearest saved ad \(median(nearestAdBy[label] ?? [])), to nearest show frame \(median(nearestContentBy[label] ?? []))")
}
if let libraryDir {
    do { try library.save(to: libraryDir) } catch { print("Could not save library: \(error)") }
}

let sorted = processing.sorted()
if !sorted.isEmpty {
    print(String(format: "\nProcessing per frame: median %.0f ms, p95 %.0f ms (%d frames)",
                 sorted[sorted.count / 2] * 1000, sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))] * 1000, sorted.count))
}

if labels != nil {
    let accuracy = scored > 0 ? Double(agreed) / Double(scored) : 0
    print(String(format: "\nAgreement with labels: %d of %d seconds (%.0f%%)", agreed, scored, accuracy * 100))
    for m in mismatches.prefix(20) { print("  " + m) }
    if soundScored > 0 {
        print(String(format: "Sound dot matched \"%@\" for %d of %d seconds", labels!.sound! as NSString, soundAgreed, soundScored))
    }
    exit(accuracy >= minAccuracy ? 0 : 1)
}
