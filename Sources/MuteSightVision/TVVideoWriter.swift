import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation

/// Writes the straightened TV picture (what the detectors and the model see) to an H.264 movie, so a clip of just
/// the TV screen can be sent to any model later.
public final class TVVideoWriter {
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    public let size: CGSize
    private var started = false
    private var lastTime = -Double.infinity

    public init(url: URL, size: CGSize = CGSize(width: 768, height: 432)) throws {
        try? FileManager.default.removeItem(at: url)
        self.size = size
        writer = try AVAssetWriter(outputURL: url, fileType: url.pathExtension.lowercased() == "mov" ? .mov : .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: Int(size.width),
            AVVideoHeightKey: Int(size.height),
        ])
        input.expectsMediaDataInRealTime = false
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: Int(size.width),
            kCVPixelBufferHeightKey as String: Int(size.height),
        ])
        writer.add(input)
        // Write in 10 s fragments, so a file cut short (the app quit, a crash) still plays up to its last fragment.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
    }

    public func append(_ image: CGImage, at time: Double) {
        guard time > lastTime else { return }
        if !started {
            writer.startWriting()
            writer.startSession(atSourceTime: CMTime(seconds: time, preferredTimescale: 600))
            started = true
        }
        guard let pool = adaptor.pixelBufferPool else { return }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { return }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let ctx = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                               bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                               space: CGColorSpaceCreateDeviceRGB(),
                               bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(origin: .zero, size: size))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
        adaptor.append(buffer, withPresentationTime: CMTime(seconds: time, preferredTimescale: 600))
        lastTime = time
    }

    public func finish() async {
        guard started else { return }
        input.markAsFinished()
        await writer.finishWriting()
    }
}
