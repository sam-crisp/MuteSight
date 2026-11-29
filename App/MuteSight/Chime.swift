import AVFoundation

/// A short two-note chime the phone plays when it hears Sam mute or unmute the TV, so he knows across the room
/// that the press was noticed and will be learned from. Falling notes for "muted", rising notes for "unmuted".
///
/// The tones are synthesized, so there is no sound file to ship. The chime is short (about 0.35 s) and soft so it
/// can't look like the TV's sound coming back to the mute detector, which needs a level change lasting 1.5 s.
@MainActor
final class Chime {
    enum Kind { case muted, unmuted }

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
    private lazy var mutedBuffer = makeBuffer(notes: [880, 660])    // A5 → E5
    private lazy var unmutedBuffer = makeBuffer(notes: [660, 880])  // E5 → A5

    init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        engine.mainMixerNode.outputVolume = 0.6
    }

    func play(_ kind: Kind) {
        let session = AVAudioSession.sharedInstance()
        // The camera's capture session records from the mic; play alongside it, through the loudspeaker
        // (play-and-record otherwise routes to the earpiece) and regardless of the silent switch.
        if session.category != .playAndRecord {
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .mixWithOthers])
        }
        try? session.overrideOutputAudioPort(.speaker)
        try? session.setActive(true)
        if !engine.isRunning {
            do { try engine.start() } catch { return }
        }
        player.scheduleBuffer(kind == .muted ? mutedBuffer : unmutedBuffer, at: nil, options: .interrupts)
        if !player.isPlaying { player.play() }
    }

    /// Two bell-like notes, each with a quick attack and an exponential fade.
    private func makeBuffer(notes: [Double]) -> AVAudioPCMBuffer {
        let rate = format.sampleRate
        let noteSeconds = 0.17
        let perNote = Int(rate * noteSeconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(perNote * notes.count))!
        buffer.frameLength = buffer.frameCapacity
        let samples = buffer.floatChannelData![0]
        for (n, freq) in notes.enumerated() {
            for i in 0..<perNote {
                let t = Double(i) / rate
                let attack = min(1, t / 0.005)
                let envelope = attack * exp(-t * 14)
                // Fundamental plus a soft octave overtone for a chime-like tone.
                let tone = sin(2 * .pi * freq * t) + 0.3 * sin(2 * .pi * freq * 2 * t)
                samples[n * perNote + i] = Float(0.45 * envelope * tone)
            }
        }
        return buffer
    }
}
