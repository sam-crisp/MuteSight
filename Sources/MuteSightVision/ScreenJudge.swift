import CoreGraphics
import Foundation
import MuteSightCore

/// Something that looks at one straightened TV frame and says program, ad or promo: an on-device
/// vision-language model, for example. Defined here so the pipeline can use one without depending on MLX.
public protocol ScreenJudge: Sendable {
    /// - Parameters:
    ///   - image: the straightened TV screen, exactly as the pipeline found it (never a manual crop).
    ///   - time: the frame's time, copied into the verdict.
    func judge(_ image: CGImage, at time: Double) async throws -> JudgeVerdict
    func setProgramIdentity(_ identity: String?) async
    /// A few words on what program is on, or nil when the judge can't say.
    func describeProgram(_ image: CGImage) async throws -> String?
    /// The program card's sentences for the prompt (title, kind, rules, audio).
    func setContext(_ context: String?) async
    /// Title, kind, service, live / on-demand and look, read from one frame.
    func identify(_ image: CGImage) async throws -> ProgramCard?
    /// A reference frame from confident program time vs the current one. True = same program, false = commercial.
    func sameProgram(reference: CGImage, current: CGImage, title: String) async throws -> Bool?
}

extension ScreenJudge {
    /// Tells the judge what program is being watched (e.g. "college football, Clemson vs South Carolina, ESPN2").
    /// Judges that can't use it ignore it.
    public func setProgramIdentity(_ identity: String?) async {}
    public func describeProgram(_ image: CGImage) async throws -> String? { nil }
    public func setContext(_ context: String?) async {}
    public func identify(_ image: CGImage) async throws -> ProgramCard? { nil }
    public func sameProgram(reference: CGImage, current: CGImage, title: String) async throws -> Bool? { nil }
}
