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
}
