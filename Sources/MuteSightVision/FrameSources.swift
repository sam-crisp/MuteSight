import AVFoundation
import CoreImage
import Foundation

/// One frame handed to the analysis pipeline.
public struct AnalysisFrame: @unchecked Sendable {
    public var image: CIImage
    /// Seconds since the source started.
    public var time: Double
    /// Room loudness at this moment, dBFS, when the source has audio.
    public var audioLevelDB: Double?
    /// Sounds heard around this moment ("laughter", "music"), when the source classifies its audio.
    public var audioClasses: [String]?

    public init(image: CIImage, time: Double, audioLevelDB: Double?, audioClasses: [String]? = nil) {
        self.image = image
        self.time = time
        self.audioLevelDB = audioLevelDB
        self.audioClasses = audioClasses
    }
}

/// Where frames come from: the live camera, or a recorded clip such as Sam's IMG_2662.MOV.
public protocol FrameSource: AnyObject {
    func frames() -> AsyncStream<AnalysisFrame>
    func stop()
}

// MARK: - Video file

/// Reads a recorded clip at a fixed analysis rate. With `realtime`, frames follow playback speed and skip ahead when
/// analysis falls behind (for the app); without it, every analysis frame is decoded in turn (for the replay tool).
/// Frames are pulled on demand, so a slow consumer never builds up a backlog of decoded images.
public final class VideoFileSource: FrameSource {
    public let url: URL
    public var fps: Double
    public var realtime: Bool
    public var maxDimension: CGFloat
    /// Seconds into the clip to start at.
    public var startAt: Double
    /// Classify the clip's sound (laughter, music, …) up front and attach it to frames.
    public var classifySound = false
    private var reader: FileFrameReader?

    public init(url: URL, fps: Double = 4, realtime: Bool = true, maxDimension: CGFloat = 1920, startAt: Double = 0) {
        self.url = url
        self.fps = fps
        self.realtime = realtime
        self.maxDimension = maxDimension
        self.startAt = startAt
    }

    public func stop() {
        if let reader { Task { await reader.cancel() } }
    }

    public func frames() -> AsyncStream<AnalysisFrame> {
        let reader = FileFrameReader(url: url, fps: fps, realtime: realtime, maxDimension: maxDimension, startAt: startAt,
                                     classifySound: classifySound)
        self.reader = reader
        return AsyncStream(unfolding: { await reader.next() })
    }
}

actor FileFrameReader {
    let url: URL
    let fps: Double
    let realtime: Bool
    let maxDimension: CGFloat
    let startAt: Double
    let classifySound: Bool
    private var sounds = SoundTimeline(entries: [])
    private var prepared = false
    private var cancelled = false
    private var generator: AVAssetImageGenerator?
    private var levels = AudioLevels(window: 0.25, levels: [])
    private var duration = 0.0
    private var nextTime: Double
    private var clock = Date()

    init(url: URL, fps: Double, realtime: Bool, maxDimension: CGFloat, startAt: Double, classifySound: Bool) {
        self.classifySound = classifySound
        self.url = url
        self.fps = fps
        self.realtime = realtime
        self.maxDimension = maxDimension
        self.startAt = startAt
        self.nextTime = startAt
    }

    func cancel() {
        cancelled = true
    }

    func next() async -> AnalysisFrame? {
        if cancelled || Task.isCancelled { return nil }
        do {
            if !prepared {
                prepared = true
                let asset = AVURLAsset(url: url)
                duration = try await asset.load(.duration).seconds
                levels = (try? await AudioLevels.load(asset: asset)) ?? levels
                if classifySound { sounds = SoundClassifier.timeline(of: url) }
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: maxDimension, height: maxDimension)
                let tolerance = CMTime(seconds: 0.4 / fps, preferredTimescale: 600)
                generator.requestedTimeToleranceBefore = tolerance
                generator.requestedTimeToleranceAfter = tolerance
                self.generator = generator
                clock = Date()
            }
            guard let generator else { return nil }
            if realtime {
                let playhead = startAt + Date().timeIntervalSince(clock)
                if nextTime > playhead {
                    try? await Task.sleep(nanoseconds: UInt64((nextTime - playhead) * 1_000_000_000))
                } else {
                    nextTime = playhead  // analysis fell behind: jump to "now"
                }
            }
            guard nextTime < duration, !cancelled else { return nil }
            let (cgImage, actual) = try await generator.image(at: CMTime(seconds: nextTime, preferredTimescale: 600))
            let time = actual.seconds.isFinite ? actual.seconds : nextTime
            nextTime += 1 / fps
            return AnalysisFrame(image: CIImage(cgImage: cgImage), time: time, audioLevelDB: levels.level(at: time),
                                 audioClasses: classifySound ? sounds.classes(at: time) : nil)
        } catch {
            FileHandle.standardError.write(Data("VideoFileSource: \(error)\n".utf8))
            return nil
        }
    }
}

/// Loudness of a clip's audio track in fixed windows, computed once up front.
public struct AudioLevels: Sendable {
    public var window: Double
    public var levels: [Double]

    public func level(at time: Double) -> Double? {
        guard !levels.isEmpty, time >= 0 else { return nil }
        let i = min(levels.count - 1, Int(time / window))
        return levels[i]
    }

    public static func load(asset: AVAsset, window: Double = 0.25) async throws -> AudioLevels {
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else {
            return AudioLevels(window: window, levels: [])
        }
        let sampleRate = 16_000.0
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
        ])
        reader.add(output)
        reader.startReading()

        let perWindow = Int(sampleRate * window)
        var levels: [Double] = []
        var sumSquares = 0.0
        var count = 0
        while let buffer = output.copyNextSampleBuffer() {
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            var samples = [Float](repeating: 0, count: length / MemoryLayout<Float>.size)
            samples.withUnsafeMutableBytes { raw in
                _ = CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: raw.baseAddress!)
            }
            for s in samples {
                sumSquares += Double(s * s)
                count += 1
                if count == perWindow {
                    levels.append(10 * log10(max(sumSquares / Double(count), 1e-12)))
                    sumSquares = 0
                    count = 0
                }
            }
        }
        return AudioLevels(window: window, levels: levels)
    }
}

// MARK: - Camera

#if os(iOS)
import UIKit

/// The iPhone's back camera plus microphone level, delivered at the analysis rate.
public final class CameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate {
    public let session = AVCaptureSession()
    public var fps: Double
    /// Set from the device orientation so the TV image is upright for OCR.
    public var orientation: CGImagePropertyOrientation = .up

    private let videoQueue = DispatchQueue(label: "mutesight.camera")
    private let audioQueue = DispatchQueue(label: "mutesight.mic")
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalysisFrame>.Continuation?
    private var startTime: Double?
    private var lastYield = -Double.infinity
    private var micDB: Double?

    public init(fps: Double = 4) {
        self.fps = fps
    }

    public func configure(prefer4K: Bool = true) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = prefer4K && session.canSetSessionPreset(.hd4K3840x2160) ? .hd4K3840x2160 : .hd1920x1080

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw NSError(domain: "MuteSight", code: 1, userInfo: [NSLocalizedDescriptionKey: "No back camera"])
        }
        let input = try AVCaptureDeviceInput(device: camera)
        if session.canAddInput(input) { session.addInput(input) }

        let video = AVCaptureVideoDataOutput()
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: videoQueue)
        if session.canAddOutput(video) { session.addOutput(video) }

        if let mic = AVCaptureDevice.default(for: .audio),
           let micInput = try? AVCaptureDeviceInput(device: mic), session.canAddInput(micInput) {
            session.addInput(micInput)
            let audio = AVCaptureAudioDataOutput()
            audio.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audio) { session.addOutput(audio) }
        }
    }

    public func frames() -> AsyncStream<AnalysisFrame> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            self.lock.withLock {
                self.continuation = continuation
                self.startTime = nil
                self.lastYield = -.infinity
            }
            self.videoQueue.async { self.session.startRunning() }
            continuation.onTermination = { [weak self] _ in self?.stop() }
        }
    }

    public func stop() {
        videoQueue.async { [session] in if session.isRunning { session.stopRunning() } }
        lock.withLock {
            continuation?.finish()
            continuation = nil
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            let power = connection.audioChannels.map { Double($0.averagePowerLevel) }
            if let loudest = power.max() { lock.withLock { micDB = loudest } }
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let (cont, time, db, orientation): (AsyncStream<AnalysisFrame>.Continuation?, Double, Double?, CGImagePropertyOrientation) =
            lock.withLock {
                if startTime == nil { startTime = pts }
                let t = pts - (startTime ?? pts)
                guard t - lastYield >= 1 / fps else { return (nil, t, nil, self.orientation) }
                lastYield = t
                return (continuation, t, micDB, self.orientation)
            }
        guard let cont else { return }
        let image = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
        cont.yield(AnalysisFrame(image: image, time: time, audioLevelDB: db))
    }

    /// Maps the phone's physical orientation to the camera buffer orientation (back camera).
    public static func imageOrientation(for device: UIDeviceOrientation) -> CGImagePropertyOrientation? {
        switch device {
        case .landscapeLeft: return .up
        case .landscapeRight: return .down
        case .portrait: return .right
        case .portraitUpsideDown: return .left
        default: return nil
        }
    }
}
#endif

#if os(macOS)
/// A Mac camera plus microphone level, delivered at the analysis rate. Prefers an iPhone through Continuity Camera
/// (on a stand, pointed at the TV), then an external camera, then the built-in one. The microphone prefers the
/// same iPhone's microphone when it shows up as an audio device.
public final class MacCameraSource: NSObject, FrameSource, AVCaptureVideoDataOutputSampleBufferDelegate,
    AVCaptureAudioDataOutputSampleBufferDelegate {
    public let session = AVCaptureSession()
    public var fps: Double
    public private(set) var cameraName = ""
    public private(set) var microphoneName = ""
    /// Classifies the microphone's sound (laughter, applause, music) for the model's prompt.
    public let sounds = SoundClassifier()
    /// Video frames the camera has delivered (for the UI: shows whether the camera is really running).
    public var framesReceived: Int { lock.withLock { received } }
    private var received = 0

    private let videoQueue = DispatchQueue(label: "mutesight.mac.camera")
    private let audioQueue = DispatchQueue(label: "mutesight.mac.mic")
    private let lock = NSLock()
    private var continuation: AsyncStream<AnalysisFrame>.Continuation?
    private var startTime: Double?
    private var lastYield = -Double.infinity
    private var micDB: Double?

    public init(fps: Double = 4) {
        self.fps = fps
    }

    /// Cameras in order of preference: Continuity Camera (iPhone), external, built-in.
    public static func availableCameras() -> [AVCaptureDevice] {
        let session = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.continuityCamera, .external, .builtInWideAngleCamera], mediaType: .video, position: .unspecified)
        func rank(_ d: AVCaptureDevice) -> Int {
            switch d.deviceType {
            case .continuityCamera: return 0
            case .external: return 1
            default: return 2
            }
        }
        return session.devices.sorted { rank($0) < rank($1) }
    }

    public func configure(camera preferred: AVCaptureDevice? = nil) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        guard let camera = preferred ?? Self.availableCameras().first else {
            throw NSError(domain: "MuteSight", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "No camera found. Put your iPhone on a stand near the Mac (Continuity Camera), or connect a camera."])
        }
        cameraName = camera.localizedName
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else {
            throw NSError(domain: "MuteSight", code: 2, userInfo: [NSLocalizedDescriptionKey: "Can't use the camera \(camera.localizedName)"])
        }
        session.addInput(input)
        // Choose the preset after the camera is attached. 1080p is plenty for the model (it sees 512 px) and costs less than 4K.
        for preset in [AVCaptureSession.Preset.hd1920x1080, .high] where session.canSetSessionPreset(preset) {
            session.sessionPreset = preset
            break
        }

        let video = AVCaptureVideoDataOutput()
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        video.alwaysDiscardsLateVideoFrames = true
        video.setSampleBufferDelegate(self, queue: videoQueue)
        guard session.canAddOutput(video) else {
            throw NSError(domain: "MuteSight", code: 3, userInfo: [NSLocalizedDescriptionKey: "Can't read video from \(camera.localizedName)"])
        }
        session.addOutput(video)

        let mics = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        let mic = mics.first { $0.localizedName.localizedCaseInsensitiveContains("iphone") }
            ?? AVCaptureDevice.default(for: .audio)
        if let mic, let micInput = try? AVCaptureDeviceInput(device: mic), session.canAddInput(micInput) {
            microphoneName = mic.localizedName
            session.addInput(micInput)
            let audio = AVCaptureAudioDataOutput()
            audio.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(audio) { session.addOutput(audio) }
        }
    }

    public func frames() -> AsyncStream<AnalysisFrame> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { continuation in
            self.lock.withLock {
                self.continuation = continuation
                self.startTime = nil
                self.lastYield = -.infinity
            }
            self.videoQueue.async { self.session.startRunning() }
            continuation.onTermination = { [weak self] _ in self?.stop() }
        }
    }

    public func stop() {
        videoQueue.async { [session] in if session.isRunning { session.stopRunning() } }
        lock.withLock {
            continuation?.finish()
            continuation = nil
        }
    }

    public func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                              from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            let power = connection.audioChannels.map { Double($0.averagePowerLevel) }
            if let loudest = power.max() { lock.withLock { micDB = loudest } }
            sounds.append(sampleBuffer)
            return
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let (cont, time, db): (AsyncStream<AnalysisFrame>.Continuation?, Double, Double?) = lock.withLock {
            received += 1
            if startTime == nil { startTime = pts }
            let t = pts - (startTime ?? pts)
            guard t - lastYield >= 1 / fps else { return (nil, t, nil) }
            lastYield = t
            return (continuation, t, micDB)
        }
        guard let cont else { return }
        cont.yield(AnalysisFrame(image: CIImage(cvPixelBuffer: pixelBuffer), time: time, audioLevelDB: db,
                                 audioClasses: sounds.currentClasses))
    }
}
#endif
