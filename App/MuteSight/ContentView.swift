import MuteSightCore
import SwiftUI
import UniformTypeIdentifiers

@main
struct MuteSightApp: App {
    @StateObject private var controller = AnalysisController()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(controller)
                .preferredColorScheme(.dark)
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var controller: AnalysisController
    @State private var pickingVideo = false
    @State private var showDebug = false

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let layout = wide ? AnyLayout(HStackLayout(alignment: .top, spacing: 16)) : AnyLayout(VStackLayout(spacing: 16))
            layout {
                VStack(alignment: .leading, spacing: 12) {
                    ScreenPreview(image: controller.screen, running: controller.running)
                        .overlay(alignment: .topLeading) {
                            if controller.running { TVStatusBadge(status: controller.screenStatus).padding(8) }
                        }
                    sourceButtons
                    if showDebug { DebugPanel() }
                }
                .frame(maxWidth: wide ? geo.size.width * 0.5 : .infinity)

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        StatusDotsView(snapshot: controller.snapshot)
                        EventLog(events: controller.events)
                    }
                }
            }
            .padding(16)
        }
        .background(Color.black.ignoresSafeArea())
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

                Button {
                    pickingVideo = true
                } label: {
                    Label("Play a recording", systemImage: "film")
                }
                .buttonStyle(.bordered)

                if controller.running {
                    Button(role: .destructive) { controller.stop() } label: { Label("Stop", systemImage: "stop.fill") }
                        .buttonStyle(.bordered)
                }
            }
            HStack {
                Text(controller.running ? "Watching: \(controller.sourceName)" : "Not watching")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Toggle("Signals", isOn: $showDebug)
                    .toggleStyle(.button)
                    .font(.footnote)
            }
            if let error = controller.errorMessage {
                Text(error).font(.footnote).foregroundStyle(.red)
            }
        }
    }
}

/// The straightened TV screen the detectors see.
struct ScreenPreview: View {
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
                    Text(running ? "Looking for the TV…" : "Point the camera at the TV, or play a recording")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding()
            }
        }
        .aspectRatio(16 / 9, contentMode: .fit)
    }
}

struct EventLog: View {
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

struct DebugPanel: View {
    @EnvironmentObject var controller: AnalysisController

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let d = controller.debug {
                Text(String(format: "Logo %@ · Score bar %@ · Audio %@ · %.0f ms%@",
                            fmt(d.logo), fmt(d.scoreBar), d.audioDB.map { String(format: "%.0f dB", $0) } ?? "–",
                            d.milliseconds, d.screenFound ? "" : " · TV not found, using whole frame"))
                Text("Learned \(d.learnedAds) ad frames, \(d.learnedShow) show frames · \(d.corrections) corrections from your mute presses")
            }
            if !controller.lastText.isEmpty {
                Text("Text: " + controller.lastText.prefix(12).joined(separator: " | "))
                    .lineLimit(3)
            }
        }
        .font(.caption.monospaced())
        .foregroundStyle(.secondary)
    }

    private func fmt(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "–" }
}
