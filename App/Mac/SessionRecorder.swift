import CoreGraphics
import Foundation
import ImageIO
import MuteSightCore
import MuteSightVision
import UniformTypeIdentifiers

/// Saves every watching session so it can be replayed and tuned later:
/// ~/Library/Application Support/MuteSight/Sessions/<date-time>/
///   tv.mov         the straightened TV picture, every analyzed frame (960x540)
///   model/*.png    every image sent to the model
///   log.jsonl      one line per second (decision, mode, counter, card) plus every model answer and every text read
///                  by the ad-counter scans (with where it was on screen)
/// Replay with: mutesight-replay tv.mov --crop 0,0,1,1 --judge
final class SessionRecorder: @unchecked Sendable {
    let directory: URL
    private let queue = DispatchQueue(label: "mutesight.recorder")
    private let video: TVVideoWriter?
    private let log: FileHandle?
    private var lastSecond = -1

    static var root: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("MuteSight/Sessions", isDirectory: true)
    }

    init?(name: String) {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        directory = Self.root.appendingPathComponent(f.string(from: Date()), isDirectory: true)
        let fm = FileManager.default
        do {
            try fm.createDirectory(at: directory.appendingPathComponent("model"), withIntermediateDirectories: true)
        } catch { return nil }
        video = try? TVVideoWriter(url: directory.appendingPathComponent("tv.mov"), size: CGSize(width: 960, height: 540))
        let logURL = directory.appendingPathComponent("log.jsonl")
        fm.createFile(atPath: logURL.path, contents: nil)
        log = try? FileHandle(forWritingTo: logURL)
        write(["event": "start", "source": name])
    }

    func record(_ out: ModelPipeline.Output) {
        let second = Int(out.time)
        let perSecond = second != lastSecond
        lastSecond = second
        queue.async { [self] in
            if let tv = out.straightened { video?.append(tv, at: out.time) }
            if let input = out.judgeInput {
                Self.savePNG(input, to: directory.appendingPathComponent(String(format: "model/%06.1f.png", out.time)))
            }
            if perSecond {
                let t = out.tracker
                var line: [String: Any] = ["t": round1(out.time), "phase": t.phase.rawValue, "mode": t.mode.rawValue,
                                           "modeReason": t.modeReason, "reason": t.reason,
                                           "tv": out.screenStatus.rawValue, "judgePaused": out.judgePaused]
                if let c = t.counterText { line["counter"] = c }
                if let c = out.card {
                    line["card"] = ["title": c.title, "kind": c.kind.rawValue, "service": c.service ?? "", "fromUser": c.fromUser]
                }
                if !out.audioClasses.isEmpty { line["audio"] = out.audioClasses }
                write(line)
            }
            if let v = out.verdict, !v.reused {
                write(["t": round1(out.time), "event": "model", "label": v.label.rawValue, "confidence": v.confidence,
                       "seconds": v.seconds, "clues": v.clues])
            }
            if !out.scannedText.isEmpty {
                write(["t": round1(out.time), "event": "text",
                       "items": out.scannedText.map { ["text": $0.text, "x": round3($0.box.x), "y": round3($0.box.y),
                                                       "w": round3($0.box.width), "h": round3($0.box.height)] }])
            }
        }
    }

    /// Closes the log and the video. `wait`: block until done (when the app is quitting).
    func finish(wait: Bool = false) {
        let done = DispatchSemaphore(value: 0)
        queue.async { [self] in
            write(["event": "end"])
            try? log?.close()
            let videoDone = DispatchSemaphore(value: 0)
            Task.detached { await self.video?.finish(); videoDone.signal() }
            _ = videoDone.wait(timeout: .now() + 5)
            done.signal()
        }
        if wait { _ = done.wait(timeout: .now() + 6) }
    }

    private func write(_ object: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        log?.write(data + Data("\n".utf8))
    }

    private func round1(_ v: Double) -> Double { (v * 10).rounded() / 10 }
    private func round3(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }

    static func savePNG(_ image: CGImage, to url: URL) {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(dest, image, nil)
        CGImageDestinationFinalize(dest)
    }
}
