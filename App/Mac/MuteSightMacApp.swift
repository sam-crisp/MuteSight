import AppKit
import AVFoundation
import CoreGraphics
import MuteSightCore
import MuteSightJudge
import MuteSightVision
import os
import SwiftUI
import UniformTypeIdentifiers

/// MuteSight for the Mac, for testing: an iPhone on a stand (Continuity Camera) watches the TV, and Qwen2.5-VL-3B
/// runs on the Mac as an extra judge of program vs ad.
@main
struct MuteSightMacApp: App {
    @StateObject private var controller = MacController()

    var body: some Scene {
        WindowGroup("MuteSight") {
            MacContentView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 640)
        }
    }
}

@MainActor
final class MacController: ObservableObject {
    enum ModelState: Equatable {
        case checking
        case downloading(Double)
        case loading
        case ready
        case failed(String)

        var text: String {
            switch self {
            case .checking: return "Checking for the model…"
            case .downloading(let p): return String(format: "Downloading Qwen2.5-VL-3B (about 3 GB): %.0f%%", p * 100)
            case .loading: return "Loading Qwen2.5-VL-3B…"
            case .ready: return "Model ready: Qwen2.5-VL-3B (on this Mac)"
            case .failed(let e): return "Model unavailable: \(e)"
            }
        }
    }

    @Published var modelState: ModelState = .checking
    @Published var snapshot: StatusSnapshot?
    @Published var screen: CGImage?
    @Published var judgeInput: CGImage?
    @Published var verdict: JudgeVerdict?
    @Published var judgeError: String?
    @Published var screenStatus: ScreenLocator.Status?
    @Published var cameraPreview: CGImage?
    @Published var screenQuad: ScreenQuad?
    private var pipeline: AnalysisPipeline?
    @Published var events: [StatusEvent] = []
    @Published var running = false
    @Published var sourceName = ""
    @Published var errorMessage: String?
    @Published var cameras: [AVCaptureDevice] = []
    @Published var useJudge = true
    @Published var selectedCameraID: String?
    @Published var cameraAccess = ""
    /// What the camera is doing, in words ("Camera on, no TV in view yet", …).
    @Published var cameraStatus = ""
    private var cameraSource: MacCameraSource?
    private var watchdog: Task<Void, Never>?
    let log = Logger(subsystem: "com.mutesight.mac", category: "camera")

    let judge = QwenJudge()
    private var source: FrameSource?
    private var task: Task<Void, Never>?

    init() {
        refreshCameras()
        updateAccessText()
        Task { await loadModel() }
    }

    func updateAccessText() {
        func text(_ s: AVAuthorizationStatus) -> String {
            switch s {
            case .authorized: return "allowed"
            case .denied: return "denied"
            case .restricted: return "restricted"
            case .notDetermined: return "not asked yet"
            @unknown default: return "unknown"
            }
        }
        cameraAccess = "Camera: \(text(AVCaptureDevice.authorizationStatus(for: .video))) · Microphone: \(text(AVCaptureDevice.authorizationStatus(for: .audio)))"
    }

    func loadModel() async {
        modelState = QwenJudge.isDownloaded() ? .loading : .downloading(0)
        do {
            try await judge.load { fraction in
                Task { @MainActor in
                    if case .downloading = self.modelState { self.modelState = .downloading(fraction) }
                    if fraction >= 1 { self.modelState = .loading }
                }
            }
            modelState = .ready
        } catch {
            modelState = .failed(error.localizedDescription)
        }
    }

    /// Forget the TV outline and look for it again.
    func findTVAgain() { pipeline?.locator.requestReset() }

    func refreshCameras() {
        cameras = MacCameraSource.availableCameras()
        if selectedCameraID == nil || !cameras.contains(where: { $0.uniqueID == selectedCameraID }) {
            selectedCameraID = cameras.first?.uniqueID
        }
        log.info("Cameras: \(self.cameras.map(\.localizedName).joined(separator: ", "), privacy: .public)")
    }

    func startCamera() async {
        stop()
        errorMessage = nil
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        log.info("Watch TV pressed; camera authorization \(status.rawValue)")
        if status == .denied || status == .restricted {
            errorMessage = "Camera access is off for MuteSight. Turn it on in System Settings > Privacy & Security > Camera, then press Watch TV again."
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            updateAccessText()
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        updateAccessText()
        log.info("Camera access granted: \(granted)")
        guard granted else {
            errorMessage = "Camera access is off. Turn it on in System Settings > Privacy & Security > Camera."
            return
        }
        refreshCameras()
        let device = cameras.first { $0.uniqueID == selectedCameraID } ?? cameras.first
        let camera = MacCameraSource(fps: 4)
        do {
            try camera.configure(camera: device)
        } catch {
            log.error("Camera setup failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
            return
        }
        log.info("Watching with \(camera.cameraName, privacy: .public), mic \(camera.microphoneName, privacy: .public)")
        let mic = camera.microphoneName.isEmpty ? "" : " · mic: \(camera.microphoneName)"
        cameraSource = camera
        run(source: camera, name: camera.cameraName + mic)
        cameraStatus = "Starting \(camera.cameraName)…"
        watchdog = Task { [weak self] in
            // Report whether frames really arrive, so a silent camera can't look like "looking for the TV".
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let cam = self.cameraSource, self.running else { return }
                let n = cam.framesReceived
                if n == 0 {
                    self.cameraStatus = "No video from \(cam.cameraName) yet. If this lasts, pick another camera or reconnect it."
                } else if self.screenStatus == .searching || self.screenStatus == nil {
                    self.cameraStatus = "Camera is on (\(n) frames), but no TV in view: point the camera at the TV."
                } else {
                    self.cameraStatus = "Camera is on (\(n) frames)."
                }
            }
        }
    }

    func startVideo(url: URL) {
        stop()
        let scoped = url.startAccessingSecurityScopedResource()
        run(source: VideoFileSource(url: url, fps: 4, realtime: true), name: url.lastPathComponent) {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    func stop() {
        watchdog?.cancel()
        watchdog = nil
        cameraSource = nil
        cameraStatus = ""
        task?.cancel()
        source?.stop()
        task = nil
        source = nil
        running = false
    }

    private func run(source: FrameSource, name: String, onEnd: (() -> Void)? = nil) {
        self.source = source
        sourceName = name
        running = true
        errorMessage = nil
        snapshot = nil
        events = []
        verdict = nil
        judgeInput = nil
        let library = FingerprintLibrary()
        let libraryURL = Self.libraryURL
        try? library.load(from: libraryURL)
        var options = AnalysisPipeline.Options()
        options.cameraPreviewWidth = 640
        let pipeline = AnalysisPipeline(options: options, library: library)
        self.pipeline = pipeline
        cameraPreview = nil
        screenQuad = nil
        if useJudge, modelState == .ready { pipeline.judge = judge }

        task = Task.detached(priority: .userInitiated) { [weak self] in
            var lastSave = Date()
            for await frame in source.frames() {
                if Task.isCancelled { break }
                let out = pipeline.process(frame)
                if Date().timeIntervalSince(lastSave) > 60 {
                    lastSave = Date()
                    try? library.save(to: libraryURL)
                }
                let events = pipeline.engine.events
                await MainActor.run { self?.apply(out, events: events) }
            }
            try? library.save(to: libraryURL)
            await MainActor.run {
                onEnd?()
                if self?.source === source { self?.running = false }
            }
        }
    }

    private func apply(_ out: AnalysisPipeline.Output, events: [StatusEvent]) {
        snapshot = out.snapshot
        screen = out.screen
        screenStatus = out.screenStatus
        cameraPreview = out.cameraPreview
        screenQuad = out.screenQuad
        if let input = out.judgeInput { judgeInput = input }
        verdict = out.latestVerdict
        judgeError = out.judgeError
        self.events = events.suffix(30).reversed()
        if let press = out.snapshot.muteEvent, out.snapshot.feedback != nil {
            // Same idea as the iPhone chime: a short sound when a mute or unmute press is noticed.
            NSSound(named: press.change == .muted ? "Bottle" : "Glass")?.play()
        }
    }

    nonisolated static var libraryURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("MuteSight/Fingerprints", isDirectory: true)
    }
}

struct MacContentView: View {
    @EnvironmentObject var controller: MacController
    @State private var pickingVideo = false

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .top, spacing: 12) {
                    CameraOutlineView(image: controller.cameraPreview, quad: controller.screenQuad,
                                      locked: controller.screenStatus == .locked)
                        .overlay(alignment: .topLeading) {
                            if controller.running { TVStatusBadge(status: controller.screenStatus).padding(8) }
                        }
                    MacScreenPreview(image: controller.screenQuad == nil ? nil : controller.screen, running: controller.running)
                }
                sourceButtons
                ModelPanel()
            }
            .frame(maxWidth: .infinity)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    StatusDotsView(snapshot: controller.snapshot)
                    MacEventLog(events: controller.events)
                }
            }
            .frame(width: 380)
        }
        .padding(20)
        .background(Color.black)
        .fileImporter(isPresented: $pickingVideo, allowedContentTypes: [.movie, .quickTimeMovie, .mpeg4Movie]) { result in
            if case let .success(url) = result { controller.startVideo(url: url) }
        }
    }

    private var sourceButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    Task { await controller.startCamera() }
                } label: {
                    Label("Watch TV", systemImage: "camera.viewfinder")
                }
                .buttonStyle(.borderedProminent)

                Picker("Camera", selection: $controller.selectedCameraID) {
                    ForEach(controller.cameras, id: \.uniqueID) { camera in
                        Text(camera.localizedName).tag(Optional(camera.uniqueID))
                    }
                }
                .fixedSize()
                if controller.running {
                    Button { controller.findTVAgain() } label: { Label("Find TV again", systemImage: "viewfinder") }
                        .help("Forget the TV outline and look for it again")
                }
                Button { controller.refreshCameras() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Look for cameras again (your iPhone appears when it's locked, still, and in landscape)")

                Button { pickingVideo = true } label: { Label("Play a recording", systemImage: "film") }

                if controller.running {
                    Button(role: .destructive) { controller.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                }
                Spacer()
                Toggle("Use model", isOn: $controller.useJudge)
                    .help("Ask Qwen2.5-VL-3B about the TV every 2 s (applies when you start watching)")
            }
            Text(controller.running ? "Watching: \(controller.sourceName)" : "Not watching. The iPhone on a stand shows up as a Continuity Camera.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !controller.cameraStatus.isEmpty {
                Text(controller.cameraStatus).font(.callout.weight(.semibold)).foregroundStyle(.yellow)
            }
            Text(controller.cameraAccess).font(.footnote).foregroundStyle(.secondary)
            if let error = controller.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }
}

/// The model's status, what it saw last, and what it said.
struct ModelPanel: View {
    @EnvironmentObject var controller: MacController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(controller.modelState.text).font(.callout)
                if case .downloading(let p) = controller.modelState {
                    ProgressView(value: p).frame(width: 160)
                }
                if case .failed = controller.modelState {
                    Button("Retry") { Task { await controller.loadModel() } }
                }
            }
            HStack(alignment: .top, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("What the model sees").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ZStack {
                        RoundedRectangle(cornerRadius: 6).fill(Color.white.opacity(0.06))
                        if let image = controller.judgeInput {
                            Image(decorative: image, scale: 1).resizable().aspectRatio(16 / 9, contentMode: .fit)
                        } else {
                            Image(systemName: "eye.slash").foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 256, height: 144)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Model's last answer").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    if let v = controller.verdict {
                        Text("\(v.label.rawValue.uppercased())  ·  \(String(format: "%.1f s", v.seconds))  ·  at \(String(format: "%.0f s", v.time))")
                            .font(.headline)
                            .foregroundStyle(v.label == .program ? .green : .red)
                        Text(v.clues).font(.callout).foregroundStyle(.secondary).lineLimit(5)
                    } else {
                        Text(controller.useJudge ? "No answer yet" : "Model off").foregroundStyle(.secondary)
                    }
                    if let e = controller.judgeError {
                        Text(e).font(.caption).foregroundStyle(.orange).lineLimit(2)
                    }
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.05)))
    }
}

struct MacScreenPreview: View {
    let image: CGImage?
    let running: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "tv").font(.largeTitle)
                    Text(running ? "Waiting for the first camera picture…" : "Watch the TV through your iPhone, or play a recording")
                        .font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}

struct MacEventLog: View {
    let events: [StatusEvent]

    var body: some View {
        if !events.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Changes").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(Array(events.enumerated()), id: \.offset) { _, e in
                    Text(String(format: "%6.1fs  ", e.time) + e.message)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// The whole camera picture with the TV outline drawn on it (green when locked, yellow while still deciding).
struct CameraOutlineView: View {
    let image: CGImage?
    let quad: ScreenQuad?
    let locked: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .overlay {
                        GeometryReader { geo in
                            if let quad {
                                Path { p in
                                    let pts = quad.topLeftOriginPolygon.map {
                                        CGPoint(x: $0.x * geo.size.width, y: $0.y * geo.size.height)
                                    }
                                    p.addLines(pts)
                                    p.closeSubpath()
                                }
                                .stroke(locked ? Color.green : Color.yellow, lineWidth: 3)
                            }
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else {
                VStack(spacing: 6) {
                    Image(systemName: "camera").font(.largeTitle)
                    Text("Camera view").font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}
