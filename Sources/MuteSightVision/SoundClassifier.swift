import AVFoundation
import Foundation
import SoundAnalysis

/// Apple's built-in sound classifier (SoundAnalysis, version 1: 300+ sounds) on the microphone, cheaply: 3 s windows
/// with 50% overlap, keeping classes at 0.5 confidence or more. The top classes ("laughter", "applause",
/// "speech", "music") go into the model's prompt; a studio audience is evidence for the program on a comedy show.
public final class SoundClassifier: NSObject, SNResultsObserving, @unchecked Sendable {
    public var minConfidence = 0.5
    public var keepSeconds = 6.0
    private let queue = DispatchQueue(label: "mutesight.sound")
    private var analyzer: SNAudioStreamAnalyzer?
    private var format: AVAudioFormat?
    private var framePosition: AVAudioFramePosition = 0
    private let lock = NSLock()
    private var recent: [(time: Date, classes: [(String, Double)])] = []

    /// Classes worth showing and telling the model about (ignoring vague ones like "silence").
    static let ignored: Set<String> = ["silence", "noise"]

    public override init() {}

    /// Feed microphone audio (from AVCaptureAudioDataOutput).
    public func append(_ sampleBuffer: CMSampleBuffer) {
        guard let desc = CMSampleBufferGetFormatDescription(sampleBuffer) else { return }
        let frames = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frames > 0 else { return }
        let format = AVAudioFormat(cmAudioFormatDescription: desc)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
        buffer.frameLength = frames
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(sampleBuffer, at: 0, frameCount: Int32(frames),
                                                           into: buffer.mutableAudioBufferList) == noErr else { return }
        queue.async { [self] in
            if analyzer == nil || self.format != format {
                self.format = format
                let a = SNAudioStreamAnalyzer(format: format)
                if let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) {
                    request.windowDuration = CMTime(seconds: 3, preferredTimescale: 600)
                    request.overlapFactor = 0.5
                    try? a.add(request, withObserver: self)
                }
                analyzer = a
                framePosition = 0
            }
            analyzer?.analyze(buffer, atAudioFramePosition: framePosition)
            framePosition += AVAudioFramePosition(frames)
        }
    }

    public func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let top = r.classifications.filter { $0.confidence >= minConfidence && !Self.ignored.contains($0.identifier) }
            .prefix(3).map { ($0.identifier.replacingOccurrences(of: "_", with: " "), $0.confidence) }
        lock.lock()
        recent.append((Date(), top))
        recent.removeAll { Date().timeIntervalSince($0.time) > keepSeconds }
        lock.unlock()
    }

    /// The sounds heard in the last few seconds, most confident first.
    public var currentClasses: [String] {
        lock.lock(); defer { lock.unlock() }
        var best: [String: Double] = [:]
        for r in recent where Date().timeIntervalSince(r.time) <= keepSeconds {
            for (name, c) in r.classes { best[name] = max(best[name] ?? 0, c) }
        }
        return best.sorted { $0.value > $1.value }.prefix(3).map(\.key)
    }

    /// Classifies a whole recording up front (for replays): the top classes for each 1.5 s step.
    public static func timeline(of url: URL) -> SoundTimeline {
        let collector = TimelineCollector()
        guard let analyzer = try? SNAudioFileAnalyzer(url: url),
              let request = try? SNClassifySoundRequest(classifierIdentifier: .version1) else { return SoundTimeline(entries: []) }
        request.windowDuration = CMTime(seconds: 3, preferredTimescale: 600)
        request.overlapFactor = 0.5
        guard (try? analyzer.add(request, withObserver: collector)) != nil else { return SoundTimeline(entries: []) }
        analyzer.analyze()
        return SoundTimeline(entries: collector.entries)
    }
}

/// Sound classes over a recording, by time.
public struct SoundTimeline: Sendable {
    public var entries: [(start: Double, end: Double, classes: [String])]
    public func classes(at time: Double) -> [String] {
        // The latest window that ended by `time` (what a live listener would have heard).
        entries.last { $0.end <= time + 0.01 && time - $0.end < 3 }?.classes ?? []
    }
}

final class TimelineCollector: NSObject, SNResultsObserving, @unchecked Sendable {
    var entries: [(start: Double, end: Double, classes: [String])] = []
    func request(_ request: SNRequest, didProduce result: SNResult) {
        guard let r = result as? SNClassificationResult else { return }
        let top = r.classifications.filter { $0.confidence >= 0.5 && !SoundClassifier.ignored.contains($0.identifier) }
            .prefix(3).map { $0.identifier.replacingOccurrences(of: "_", with: " ") }
        entries.append((r.timeRange.start.seconds, r.timeRange.end.seconds, top))
    }
}
