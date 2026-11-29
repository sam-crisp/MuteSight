import AVFoundation
import CoreGraphics
import MuteSightCore
import MuteSightVision
import SwiftUI
import UIKit

/// Runs the analysis pipeline off the main thread and publishes what the UI shows.
@MainActor
final class AnalysisController: ObservableObject {
    struct Debug {
        var logo: Double?
        var scoreBar: Double?
        var audioDB: Double?
        var milliseconds: Double
        var screenFound: Bool
        var learnedAds: Int
        var learnedShow: Int
        var corrections: Int
    }

    @Published var snapshot: StatusSnapshot?
    @Published var screen: CGImage?
    @Published var running = false
    @Published var sourceName = ""
    @Published var events: [StatusEvent] = []
    @Published var lastText: [String] = []
    @Published var debug: Debug?
    @Published var errorMessage: String?
    @Published var screenStatus: ScreenLocator.Status?

    private var source: FrameSource?
    private var camera: CameraSource?
    private var task: Task<Void, Never>?
    private var orientationObserver: NSObjectProtocol?
    private let chime = Chime()

    init() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.updateOrientation() }
        }
    }

    func startCamera() async {
        stop()
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            errorMessage = "Camera access is off. Turn it on in Settings > MuteSight."
            return
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        let camera = CameraSource(fps: 4)
        do {
            try camera.configure()
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        self.camera = camera
        updateOrientation()
        run(source: camera, name: "Camera")
    }

    func startVideo(url: URL) {
        stop()
        let scoped = url.startAccessingSecurityScopedResource()
        run(source: VideoFileSource(url: url, fps: 4, realtime: true), name: url.lastPathComponent) {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    func stop() {
        task?.cancel()
        source?.stop()
        task = nil
        source = nil
        camera = nil
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
    }

    private func run(source: FrameSource, name: String, onEnd: (() -> Void)? = nil) {
        self.source = source
        sourceName = name
        running = true
        errorMessage = nil
        snapshot = nil
        events = []
        UIApplication.shared.isIdleTimerDisabled = true  // keep watching; the phone should be on a stand and plugged in
        // The fingerprint library lives on the phone and grows every time the app watches.
        let library = FingerprintLibrary()
        let libraryURL = Self.libraryURL
        try? library.load(from: libraryURL)
        let pipeline = AnalysisPipeline(library: library)

        task = Task.detached(priority: .userInitiated) { [weak self] in
            var lastSave = Date()
            for await frame in source.frames() {
                if Task.isCancelled { break }
                let out = pipeline.process(frame)
                if Date().timeIntervalSince(lastSave) > 60 {
                    lastSave = Date()
                    try? library.save(to: libraryURL)
                }
                let text = out.signals.text?.map(\.text)
                let events = pipeline.engine.events
                let learned = (ads: library.adCount, show: library.contentCount)
                await MainActor.run { self?.apply(out, text: text, events: events, learned: learned) }
            }
            try? library.save(to: libraryURL)
            await MainActor.run {
                onEnd?()
                if self?.source === source { self?.running = false }
            }
        }
    }

    private func apply(_ out: AnalysisPipeline.Output, text: [String]?, events: [StatusEvent], learned: (ads: Int, show: Int)) {
        snapshot = out.snapshot
        screen = out.screen
        screenStatus = out.screenStatus
        // One chime per press the app is learning from (the engine only writes feedback for presses it acts on).
        if let press = out.snapshot.muteEvent, out.snapshot.feedback != nil {
            chime.play(press.change == .muted ? .muted : .unmuted)
        }
        self.events = events.suffix(30).reversed()
        if let text { lastText = text }
        debug = Debug(logo: out.signals.logoScore, scoreBar: out.signals.scoreBarScore,
                      audioDB: out.signals.audioLevelDB, milliseconds: out.processingSeconds * 1000,
                      screenFound: out.screenFound, learnedAds: learned.ads, learnedShow: learned.show,
                      corrections: out.snapshot.corrections)
    }

    nonisolated static var libraryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("Fingerprints", isDirectory: true)
    }

    private func updateOrientation() {
        if let o = CameraSource.imageOrientation(for: UIDevice.current.orientation) { camera?.orientation = o }
    }
}
