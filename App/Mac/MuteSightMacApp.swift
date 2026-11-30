import AppKit
import AVFoundation
import CoreGraphics
import MuteSightCore
import MuteSightJudge
import MuteSightVision
import os
import SwiftUI
import UniformTypeIdentifiers

/// MuteSight for the Mac: a camera (your iPhone on a stand through Continuity Camera, ideally) watches the TV, the
/// app finds and locks onto the screen, and Qwen2.5-VL-3B running on this Mac decides program vs ad break.
/// Only the model decides here: no OCR, logo or score-bar detectors, fingerprints or break timer.
@main
struct MuteSightMacApp: App {
    @StateObject private var controller = MacController()

    var body: some Scene {
        WindowGroup("MuteSight") {
            MacContentView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
                .frame(minWidth: 980, minHeight: 620)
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
    @Published var tracker: AdBreakTracker.Output?
    @Published var card: ProgramCard?
    @Published var audioClasses: [String] = []
    @Published var stats = ModelPipeline.Stats()
    /// "Watching:" as Sam typed it, and the Live / On-demand / Auto choice. Kept between launches.
    @Published var watchingText: String = UserDefaults.standard.string(forKey: "watching") ?? ""
    @Published var modeChoice: String = UserDefaults.standard.string(forKey: "modeChoice") ?? "auto"
    @Published var judgeInput: CGImage?
    @Published var verdict: JudgeVerdict?
    @Published var judgeError: String?
    @Published var screenStatus: ScreenLocator.Status?
    @Published var cameraPreview: CGImage?
    @Published var screenQuad: ScreenQuad?
    @Published var sound: SoundEstimator.State = .unknown
    @Published var soundLevelDB: Double?
    @Published var callsPerMinute: Double = 0
    @Published var events: [StatusEvent] = []
    @Published var running = false
    @Published var sourceName = ""
    @Published var errorMessage: String?
    @Published var cameras: [AVCaptureDevice] = []
    @Published var selectedCameraID: String?
    @Published var cameraAccess = ""
    /// What the camera is doing, in words ("Camera on, no TV in view yet", …).
    @Published var cameraStatus = ""

    let judge = QwenJudge(style: .shortWithProgram)
    let log = Logger(subsystem: "com.mutesight.mac", category: "camera")
    private var source: FrameSource?
    private var cameraSource: MacCameraSource?
    private var pipeline: ModelPipeline?
    private var task: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?
    private var startedAt = Date()
    private var recorder: SessionRecorder?
    @Published var sessionFolder: URL?
    @Published var judgePaused = false

    init() {
        refreshCameras()
        updateAccessText()
        Task { await loadModel() }
        // Finish the session recording (log and video) when the app quits.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recorder?.finish(wait: true)
                self?.recorder = nil
            }
        }
        // For testing and measuring: `open MuteSight.app --args -autoplay /path/to/clip.mov` plays a recording at launch.
        if let path = UserDefaults.standard.string(forKey: "autoplay") {
            Task { @MainActor in self.startVideo(url: URL(fileURLWithPath: path)) }
        }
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
            pipeline?.judge = judge
        } catch {
            modelState = .failed(error.localizedDescription)
        }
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

    /// Sam's "Watching:" text and mode choice → the program card (empty text and Auto = let the model decide).
    func applyWatching() {
        UserDefaults.standard.set(watchingText, forKey: "watching")
        UserDefaults.standard.set(modeChoice, forKey: "modeChoice")
        pipeline?.setUserCard(userCard)
    }

    var userCard: ProgramCard? {
        let title = watchingText.trimmingCharacters(in: .whitespaces)
        let mode = ProgramCard.Mode(rawValue: modeChoice)
        guard !title.isEmpty || mode != nil else { return nil }
        if title.isEmpty, var c = card { c.modeOverride = mode; return c }
        var c = ProgramCard(title: title.isEmpty ? "unknown program" : title, kind: Self.guessKind(title), modeOverride: mode, fromUser: true)
        if let model = card, model.title.lowercased() == title.lowercased() { c.service = model.service; c.look = model.look }
        return c
    }

    /// A quick guess at the kind from a typed title (the model's own card fills in more when it agrees).
    static func guessKind(_ title: String) -> ProgramCard.Kind {
        let t = title.lowercased()
        if ["snl", "saturday night live", "sketch", "mad tv", "key & peele", "portlandia"].contains(where: { t.contains($0) }) { return .sketchComedy }
        if ["tonight show", "late show", "late night", "daily show", "kimmel", "fallon", "colbert"].contains(where: { t.contains($0) }) { return .talkShow }
        if [" vs ", " vs.", "football", "basketball", "baseball", "hockey", "soccer", "nfl", "nba", "mlb", "nhl", "game"].contains(where: { t.contains($0) }) { return .liveSports }
        if ["news"].contains(where: { t.contains($0) }) { return .news }
        if ["office", "friends", "seinfeld", "sitcom", "brooklyn", "parks and rec", "modern family"].contains(where: { t.contains($0) }) { return .sitcom }
        if ["movie", "film"].contains(where: { t.contains($0) }) { return .movie }
        return .other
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
        if status == .denied || status == .restricted {
            errorMessage = "Camera access is off for MuteSight. Turn it on in System Settings > Privacy & Security > Camera, then press Watch TV again."
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            updateAccessText()
            return
        }
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        _ = await AVCaptureDevice.requestAccess(for: .audio)
        updateAccessText()
        guard granted else {
            errorMessage = "Camera access is off. Turn it on in System Settings > Privacy & Security > Camera."
            return
        }
        refreshCameras()
        let device = cameras.first { $0.uniqueID == selectedCameraID } ?? cameras.first
        let camera = MacCameraSource(fps: 2)
        do {
            try camera.configure(camera: device)
        } catch {
            log.error("Camera setup failed: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
            return
        }
        let mic = camera.microphoneName.isEmpty ? "" : " · mic: \(camera.microphoneName)"
        cameraSource = camera
        run(source: camera, name: camera.cameraName + mic)
        cameraStatus = "Starting \(camera.cameraName)…"
        watchdog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, let cam = self.cameraSource, self.running else { return }
                let n = cam.framesReceived
                if n == 0 {
                    self.cameraStatus = "No video from \(cam.cameraName) yet. If this lasts, pick another camera or reconnect it."
                } else if self.screenStatus == .searching || self.screenStatus == nil {
                    self.cameraStatus = "Camera is on, but no TV in view yet: point the camera at the TV."
                } else if self.screenStatus == .found {
                    self.cameraStatus = "TV found, confirming… (the model starts once it's locked)"
                } else {
                    self.cameraStatus = ""
                }
            }
        }
    }

    func startVideo(url: URL) {
        stop()
        let scoped = url.startAccessingSecurityScopedResource()
        run(source: VideoFileSource(url: url, fps: 2, realtime: true), name: url.lastPathComponent) {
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
        recorder?.finish()
        recorder = nil
    }

    private func run(source: FrameSource, name: String, onEnd: (() -> Void)? = nil) {
        self.source = source
        sourceName = name
        running = true
        errorMessage = nil
        tracker = nil
        events = []
        verdict = nil
        judgeInput = nil
        cameraPreview = nil
        screenQuad = nil
        card = nil
        startedAt = Date()
        var options = ModelPipeline.Options()
        options.cameraPreviewWidth = 640
        options.straightenedWidth = 960
        recorder = SessionRecorder(name: name)
        sessionFolder = recorder?.directory
        let recorder = self.recorder
        let pipeline = ModelPipeline(options: options, judge: modelState == .ready ? judge : nil)
        self.pipeline = pipeline
        pipeline.setUserCard(userCard)

        task = Task.detached(priority: .userInitiated) { [weak self] in
            for await frame in source.frames() {
                if Task.isCancelled { break }
                let out = pipeline.process(frame)
                recorder?.record(out)
                let events = pipeline.events
                await MainActor.run { self?.apply(out, events: events) }
            }
            await MainActor.run {
                onEnd?()
                if self?.source === source { self?.running = false }
            }
        }
    }

    private func apply(_ out: ModelPipeline.Output, events: [StatusEvent]) {
        tracker = out.tracker
        card = out.card
        judgePaused = out.judgePaused
        audioClasses = out.audioClasses
        stats = out.stats
        screenStatus = out.screenStatus
        cameraPreview = out.cameraPreview
        screenQuad = out.screenQuad
        if let input = out.judgeInput { judgeInput = input }
        verdict = out.latestVerdict
        judgeError = out.judgeError
        sound = out.sound
        soundLevelDB = out.soundLevelDB
        let minutes = max(1.0 / 60, Date().timeIntervalSince(startedAt) / 60)
        callsPerMinute = Double(out.stats.modelCalls) / minutes
        self.events = events.suffix(30).reversed()
        if let press = out.muteEvent {
            // A short sound when a mute or unmute press is noticed.
            NSSound(named: press.change == .muted ? "Bottle" : "Glass")?.play()
        }
    }
}

struct MacContentView: View {
    @EnvironmentObject var controller: MacController
    @State private var pickingVideo = false

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                CameraOutlineView(image: controller.cameraPreview, quad: controller.screenQuad,
                                  locked: controller.screenStatus == .locked)
                    .overlay(alignment: .topLeading) {
                        if controller.running { TVStatusBadge(status: controller.screenStatus).padding(8) }
                    }
                sourceButtons
                ModelPanel()
            }
            .frame(maxWidth: .infinity)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    BreakStateView()
                    MacEventLog(events: controller.events)
                }
            }
            .frame(width: 360)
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
                Button { controller.refreshCameras() } label: { Image(systemName: "arrow.clockwise") }
                    .help("Look for cameras again (your iPhone appears when it's locked, still, and in landscape)")

                Button { pickingVideo = true } label: { Label("Play a recording", systemImage: "film") }

                if controller.running {
                    Button { controller.findTVAgain() } label: { Label("Find TV again", systemImage: "viewfinder") }
                        .help("Forget the TV outline and look for it again")
                    Button(role: .destructive) { controller.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                }
            }
            Text(controller.running ? "Watching: \(controller.sourceName)" : "Not watching. The iPhone on a stand shows up as a Continuity Camera.")
                .font(.footnote)
                .foregroundStyle(.secondary)
            if !controller.cameraStatus.isEmpty {
                Text(controller.cameraStatus).font(.callout.weight(.semibold)).foregroundStyle(.yellow)
            }
            Text(controller.cameraAccess).font(.footnote).foregroundStyle(.secondary)
            if let folder = controller.sessionFolder {
                Button("Show this session's recording") { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
                    .buttonStyle(.link).font(.footnote)
            }
            if let error = controller.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }
}

/// The decision: program or ad break, with how long the break has run, why, and what's being watched.
struct BreakStateView: View {
    @EnvironmentObject var controller: MacController

    var body: some View {
        let t = controller.tracker
        let phase = t?.phase ?? .unsure
        let (title, color): (String, Color) = {
            switch phase {
            case .program: return ("PROGRAM", .green)
            case .adBreak:
                let s = Int(t?.breakElapsed ?? 0)
                return (String(format: "AD BREAK  %d:%02d", s / 60, s % 60), .red)
            case .unsure: return (controller.running ? "Not sure yet" : "Not watching", .gray)
            }
        }()
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Circle().fill(color).frame(width: 14, height: 14)
                Text(title).font(.title2.weight(.bold)).foregroundStyle(color)
                Spacer()
                if let t { Text(String(format: "%.0f%%", t.confidence * 100)).font(.callout.monospacedDigit()).foregroundStyle(.secondary) }
            }
            if let reason = t?.reason {
                Text(reason).font(.callout).foregroundStyle(.secondary).lineLimit(4)
            }
            if let counter = t?.counterText {
                Label(counter, systemImage: "timer").font(.callout.weight(.semibold)).foregroundStyle(.red)
            }
            if let t {
                HStack(spacing: 6) {
                    Text(t.mode == .live ? "LIVE MODE" : "COUNTER MODE")
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Capsule().fill((t.mode == .live ? Color.orange : Color.blue).opacity(0.25)))
                    Text(t.mode == .live ? "the model decides, because \(t.modeReason)"
                                         : "only the ad counter starts a break, because \(t.modeReason)")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Divider()
            ProgramCardView()
            Divider()
            LabeledContent("TV sound") {
                Text(soundText).foregroundStyle(.secondary)
            }
            LabeledContent("Hearing") {
                Text(controller.audioClasses.isEmpty ? "–" : controller.audioClasses.joined(separator: ", "))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.white.opacity(0.06)))
    }

    private var soundText: String {
        let level = controller.soundLevelDB.map { String(format: " (%.0f dB)", $0) } ?? ""
        switch controller.sound {
        case .on: return "On" + level
        case .off: return "Off / muted" + level
        case .unknown: return "Unknown" + level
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
                Spacer()
                if controller.running {
                    let st = controller.stats
                    Text(String(format: "%.0f calls/min · %d reused · %d identify · %d same-show checks",
                                controller.callsPerMinute, st.reusedAnswers, st.identifyCalls, st.sameProgramChecks))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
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
                        Text("No answer yet (the model starts once the TV is locked)").foregroundStyle(.secondary)
                    }
                    if controller.judgePaused {
                        Text("Paused: the ad counter decides now (the model only re-identifies the program now and then)")
                            .font(.caption).foregroundStyle(.blue)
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
                        .lineLimit(3)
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
                    Text("Watch the TV through your iPhone, or play a recording").font(.footnote)
                }
                .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}

/// What's being watched: the model's program card, plus Sam's "Watching:" field and the Live / On-demand / Auto choice.
struct ProgramCardView: View {
    @EnvironmentObject var controller: MacController

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Watching:").font(.callout.weight(.semibold))
                TextField("type the show to override (e.g. SNL)", text: $controller.watchingText)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { controller.applyWatching() }
            }
            Picker("Mode", selection: $controller.modeChoice) {
                Text("Auto").tag("auto")
                Text("Live").tag(ProgramCard.Mode.live.rawValue)
                Text("On-demand").tag(ProgramCard.Mode.onDemand.rawValue)
            }
            .pickerStyle(.segmented)
            .onChange(of: controller.modeChoice) { _, _ in controller.applyWatching() }
            if let c = controller.card {
                VStack(alignment: .leading, spacing: 3) {
                    Text(c.title).font(.headline)
                    Text([c.kind.rawValue, c.service, c.mode == .live ? "LIVE" : "ON-DEMAND"].compactMap { $0 }.joined(separator: " · "))
                        .font(.callout).foregroundStyle(c.mode == .live ? .orange : .blue)
                    if let look = c.look { Text(look).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                    Text(c.fromUser ? "From what you typed" : "Identified by the model")
                        .font(.caption2).foregroundStyle(.secondary)
                    if c.mode == .onDemand {
                        Text("On-demand: only the service's Ad counter starts a break.").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            } else {
                Text(controller.running ? "Identifying the program…" : "Not watching").font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}
