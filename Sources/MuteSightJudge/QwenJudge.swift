import CoreGraphics
import CoreImage
import Foundation
import HuggingFace
import MLX
import MLXLMCommon
import MLXVLM
import MuteSightCore
import MuteSightVision
import Tokenizers

/// Judges a straightened TV frame with Qwen2.5-VL-3B-Instruct (4-bit) running locally through MLX Swift.
///
/// Uses the prompt that scored best in Tools/vlm-bench (answer word first, then a reason): 94% on IMG_2662 with a
/// single frame at 768 px, about 1.1 s per frame on an M4 Pro. Weights come from the Hugging Face cache
/// (`~/.cache/huggingface/hub`, shared with Python) and are downloaded on first use (about 3 GB).
///
/// License note: Qwen2.5-VL-3B is under the Qwen research license (no commercial use).
public actor QwenJudge: ScreenJudge {
    public static let modelID = "mlx-community/Qwen2.5-VL-3B-Instruct-4bit"
    /// The bench's best prompt (answer word first, then a reason).
    public static let shortPrompt =
        "These frames are consecutive moments from a TV, filmed by a phone. Is the TV showing the PROGRAM "
        + "(the show or live game), an AD (commercial), or a PROMO (trailer / network promo)? Answer with exactly one "
        + "word first: PROGRAM, AD or PROMO. Then give a short reason."

    /// Answer word first, then one line of JSON with what the model saw.
    public static func prompt(programIdentity: String?) -> String {
        var p = "These frames are consecutive moments from a TV, filmed by a phone. Is the TV showing the PROGRAM "
            + "(the show or live game), an AD (commercial), or a PROMO (trailer / network promo)? "
        if let id = programIdentity, !id.isEmpty {
            p += "The program being watched is \(id). Commercials sometimes imitate it (for example insurance ads "
                + "with athletes or sports scenes). If the frame lacks \(id)'s scorebug, teams or network bug, lean AD. "
        }
        p += "Answer with exactly one word first: PROGRAM, AD or PROMO. Then one line of JSON: "
            + #"{"label":"program|ad|promo","confidence":0-100,"scorebug":"y|n","network_bug":"y|n","brand_logo":"y|n","#
            + #""small_print_or_url_or_phone":"y|n","program_hint":"sport, teams, show or network if visible","#
            + #""clues":"at most 12 words"}"#
        return p
    }

    /// The short prompt plus what's being watched, when known.
    public static func shortPrompt(programIdentity: String?) -> String {
        guard let id = programIdentity, !id.isEmpty else { return shortPrompt }
        return "These frames are consecutive moments from a TV, filmed by a phone. The program being watched is \(id). "
            + "Commercials sometimes imitate it (for example insurance ads with athletes or sports scenes); if the frame "
            + "lacks its scorebug, teams or network logo, lean AD. Is the TV showing the PROGRAM, an AD (commercial), "
            + "or a PROMO (trailer / network promo)? Answer with exactly one word first: PROGRAM, AD or PROMO. "
            + "Then give a short reason."
    }

    /// Program card context (title, kind, service, rules by kind, audio), when known. Replaces programIdentity.
    public var context: String?
    public func setContext(_ context: String?) { self.context = context }

    static func contextPrompt(_ context: String) -> String {
        "These frames are consecutive moments from a TV, filmed by a phone. " + context
            + " Is the TV showing the PROGRAM, an AD (commercial), or a PROMO (trailer / network promo)? "
            + "Answer with exactly one word first: PROGRAM, AD or PROMO. Then give a short reason."
    }

    public static let identifyPrompt =
        "This is a TV screen filmed by a phone. Identify what is on. Read any title card, the streaming service's "
        + "menus or logo, and the channel logo. Answer in exactly five short lines:\n"
        + "Title: the show or movie name, or the sport and teams\n"
        + "Kind: one of live sports, news, sketch comedy, sitcom, talk show, drama, movie, kids, reality, other\n"
        + "Service: the streaming service or channel, or unknown\n"
        + "Live: yes if it is a live broadcast (LIVE badge, scorebug, channel logo), no if on-demand streaming\n"
        + "Look: a few words on how it looks (set, cast, letterbox, logos)"

    public static func samePrompt(title: String) -> String {
        "Two pictures of the same TV, filmed by a phone. The first is from the program \(title). Is the second one "
            + "still the SAME program (including its sketches, parodies or scenes), or a real COMMERCIAL break? "
            + "Answer with exactly one word first: SAME or COMMERCIAL. Then give a short reason."
    }

    /// Reads the title, kind, service, live / on-demand and look from one frame.
    public func identify(_ image: CGImage) async throws -> ProgramCard? {
        try await load()
        guard let container else { return nil }
        let session = ChatSession(container, generateParameters: GenerateParameters(maxTokens: 80, temperature: 0),
                                  processing: .init(resize: CGSize(width: image.width, height: image.height)))
        let reply = try await session.respond(to: Self.identifyPrompt, image: .ciImage(CIImage(cgImage: image)))
        return ProgramCard.parseIdentify(reply)
    }

    /// Compares a reference frame from confident program time with the current frame. True = same program.
    public func sameProgram(reference: CGImage, current: CGImage, title: String) async throws -> Bool? {
        try await load()
        guard let container else { return nil }
        let session = ChatSession(container, generateParameters: GenerateParameters(maxTokens: 24, temperature: 0),
                                  processing: .init(resize: CGSize(width: current.width, height: current.height)))
        let reply = try await session.respond(to: Self.samePrompt(title: title),
                                              images: [.ciImage(CIImage(cgImage: reference)), .ciImage(CIImage(cgImage: current))],
                                              videos: [], audios: [])
        let lower = reply.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("same") { return true }
        if lower.hasPrefix("commercial") { return false }
        return nil
    }

    public static let describePrompt =
        "This is a TV screen filmed by a phone. In at most 8 words, what program is on: the sport and teams, or the "
        + "show's name, and the network if a logo is visible? Answer with just those words."

    /// "short" (word first + reason; best on IMG_2662), "shortWithProgram" (adds what's being watched once known),
    /// or "rich" (word first + JSON cues; the model copied the template and missed ads, so not the default).
    public enum Style: Sendable { case short, shortWithProgram, rich }
    public var style: Style = .short
    /// Set by the caller once the program is known; added to the prompt.
    public var programIdentity: String?

    public enum JudgeError: LocalizedError {
        case unparsable(String)
        case badRepoID(String)
        public var errorDescription: String? {
            switch self {
            case .unparsable(let reply): return "The model's reply had no PROGRAM / AD / PROMO answer: \(reply)"
            case .badRepoID(let id): return "Not a Hugging Face model id: \(id)"
            }
        }
    }

    /// Long side of the image the model sees.
    public var longSide: CGFloat = 512
    public var maxTokens = 90
    private var container: ModelContainer?

    public init(style: Style = .short, longSide: CGFloat = 512) {
        self.style = style
        self.longSide = longSide
        self.maxTokens = style == .rich ? 90 : 40
        // Keep MLX's GPU buffer cache small: the model is ~2 GB; cached buffers beyond that only cost memory.
        Memory.cacheLimit = 256 * 1024 * 1024
    }

    public func setProgramIdentity(_ identity: String?) { programIdentity = identity }

    /// True when the model's weights are already in the Hugging Face cache.
    public nonisolated static func isDownloaded() -> Bool {
        let fm = FileManager.default
        let env = ProcessInfo.processInfo.environment
        let hub = env["HF_HUB_CACHE"].map { URL(fileURLWithPath: $0) }
            ?? env["HF_HOME"].map { URL(fileURLWithPath: $0).appendingPathComponent("hub") }
            ?? fm.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
        let snapshots = hub.appendingPathComponent("models--" + modelID.replacingOccurrences(of: "/", with: "--"))
            .appendingPathComponent("snapshots")
        guard let dirs = try? fm.contentsOfDirectory(at: snapshots, includingPropertiesForKeys: nil) else { return false }
        return dirs.contains { dir in
            ((try? fm.contentsOfDirectory(atPath: dir.path)) ?? []).contains { $0.hasSuffix(".safetensors") }
        }
    }

    /// Loads (downloading first if needed). `progress` gets 0...1 while downloading.
    public func load(progress: @Sendable @escaping (Double) -> Void = { _ in }) async throws {
        if container != nil { return }
        container = try await VLMModelFactory.shared.loadContainer(
            from: HubDownloader(), using: TransformersTokenizerLoader(),
            configuration: VLMRegistry.qwen2_5VL3BInstruct4Bit,
            progressHandler: { p in progress(p.fractionCompleted) })
    }

    public func judge(_ image: CGImage, at time: Double) async throws -> JudgeVerdict {
        try await load()
        guard let container else { throw JudgeError.unparsable("model not loaded") }
        let started = Date()
        let scale = longSide / CGFloat(max(image.width, image.height))
        let size = CGSize(width: (CGFloat(image.width) * scale).rounded(), height: (CGFloat(image.height) * scale).rounded())
        let session = ChatSession(container,
                                  generateParameters: GenerateParameters(maxTokens: maxTokens, temperature: 0),
                                  processing: .init(resize: size))
        let prompt: String
        switch style {
        case .rich: prompt = Self.prompt(programIdentity: programIdentity)
        case .short: prompt = Self.shortPrompt
        case .shortWithProgram:
            prompt = context.map(Self.contextPrompt) ?? Self.shortPrompt(programIdentity: programIdentity)
        }
        let reply = try await session.respond(to: prompt, image: .ciImage(CIImage(cgImage: image)))
        let seconds = Date().timeIntervalSince(started)
        guard var verdict = JudgeVerdict.parse(reply, time: time, seconds: seconds) else {
            throw JudgeError.unparsable(reply)
        }
        verdict.cues = verdict.cues.fillingIn(from: verdict.clues)
        return verdict
    }

    /// A few words on what's on (e.g. "college football, Clemson vs South Carolina, ESPN2").
    public func describeProgram(_ image: CGImage) async throws -> String? {
        try await load()
        guard let container else { return nil }
        let session = ChatSession(container, generateParameters: GenerateParameters(maxTokens: 24, temperature: 0),
                                  processing: .init(resize: CGSize(width: image.width, height: image.height)))
        let reply = try await session.respond(to: Self.describePrompt, image: .ciImage(CIImage(cgImage: image)))
        let line = reply.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".\"*"))) ?? ""
        return line.isEmpty ? nil : line
    }
}

/// Hugging Face hub downloads (cached in the Python-compatible cache) for mlx-swift-lm.
struct HubDownloader: MLXLMCommon.Downloader {
    let upstream = HubClient()

    func download(id: String, revision: String?, matching patterns: [String], useLatest: Bool,
                  progressHandler: @Sendable @escaping (Progress) -> Void) async throws -> URL {
        guard let repo = Repo.ID(rawValue: id) else { throw QwenJudge.JudgeError.badRepoID(id) }
        return try await upstream.downloadSnapshot(of: repo, revision: revision ?? "main", matching: patterns,
                                                   progressHandler: { @MainActor progress in progressHandler(progress) })
    }
}

/// swift-transformers tokenizers for mlx-swift-lm.
struct TransformersTokenizerLoader: MLXLMCommon.TokenizerLoader {
    func load(from directory: URL) async throws -> any MLXLMCommon.Tokenizer {
        TokenizerBridge(upstream: try await AutoTokenizer.from(modelFolder: directory))
    }
}

struct TokenizerBridge: MLXLMCommon.Tokenizer {
    let upstream: any Tokenizers.Tokenizer

    func encode(text: String, addSpecialTokens: Bool) -> [Int] {
        upstream.encode(text: text, addSpecialTokens: addSpecialTokens)
    }
    func decode(tokenIds: [Int], skipSpecialTokens: Bool) -> String {
        upstream.decode(tokens: tokenIds, skipSpecialTokens: skipSpecialTokens)
    }
    func convertTokenToId(_ token: String) -> Int? { upstream.convertTokenToId(token) }
    func convertIdToToken(_ id: Int) -> String? { upstream.convertIdToToken(id) }
    var bosToken: String? { upstream.bosToken }
    var eosToken: String? { upstream.eosToken }
    var unknownToken: String? { upstream.unknownToken }

    func applyChatTemplate(messages: [[String: any Sendable]], tools: [[String: any Sendable]]?,
                           additionalContext: [String: any Sendable]?) throws -> [Int] {
        do {
            return try upstream.applyChatTemplate(messages: messages, tools: tools, additionalContext: additionalContext)
        } catch Tokenizers.TokenizerError.missingChatTemplate {
            throw MLXLMCommon.TokenizerError.missingChatTemplate
        }
    }
}
