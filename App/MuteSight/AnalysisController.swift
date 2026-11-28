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
    }

    @Published var snapshot: StatusSnapshot?
    @Published var screen: CGImage?
    @Published var running = false
    @Published var sourceName = ""
    @Published var events: [StatusEvent] = []
    @Published var lastText: [String] = []
    @Published var debug: Debug?
    @Published var errorMessage: String?

    private var source: FrameSource?
    private var camera: CameraSource?
    private var task: Task<Void, Never>?
    private var orientationObserver: NSObjectProtocol?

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
        let pipeline = AnalysisPipeline()

        task = Task.detached(priority: .userInitiated) { [weak self] in
            for await frame in source.frames() {
                if Task.isCancelled { break }
                let out = pipeline.process(frame)
                let text = out.signals.text?.map(\.text)
                let events = pipeline.engine.events
                await MainActor.run { self?.apply(out, text: text, events: events) }
            }
            await MainActor.run {
                onEnd?()
                if self?.source === source { self?.running = false }
            }
        }
    }

    private func apply(_ out: AnalysisPipeline.Output, text: [String]?, events: [StatusEvent]) {
        snapshot = out.snapshot
        screen = out.screen
        self.events = events.suffix(30).reversed()
        if let text { lastText = text }
        debug = Debug(logo: out.signals.logoScore, scoreBar: out.signals.scoreBarScore,
                      audioDB: out.signals.audioLevelDB, milliseconds: out.processingSeconds * 1000,
                      screenFound: out.screenFound)
    }

    private func updateOrientation() {
        if let o = CameraSource.imageOrientation(for: UIDevice.current.orientation) { camera?.orientation = o }
    }
}
