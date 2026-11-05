import Foundation
import AVFoundation

public struct VideoFrame: Sendable {
    public let time: Double
    public let image: CGImage
}

public enum VideoReadError: Error {
    case noVideoTrack
    case noFrames
}

/// About one frame per second, upright and at most `maxPixel` on the long side.
/// AVAssetImageGenerator beat a full AVAssetReader decode 2x to 7x on 4K HEVC,
/// even with keyframes 13 s apart.
public final class VideoFrameReader: @unchecked Sendable {
    public static let maxPixel: CGFloat = 1600
    static let secondsBetweenFrames = 1.0
    static let timeTolerance = CMTime(seconds: 0.5, preferredTimescale: 600)

    public let duration: Double

    private let generator: AVAssetImageGenerator
    private var nextFrameTime = 0.0
    private var lastFrameTime = -Double.infinity

    public init(url: URL) async throws {
        let asset = AVURLAsset(url: url)
        guard try await !asset.loadTracks(withMediaType: .video).isEmpty else {
            throw VideoReadError.noVideoTrack
        }
        duration = try await asset.load(.duration).seconds
        generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Self.maxPixel, height: Self.maxPixel)
        generator.requestedTimeToleranceBefore = Self.timeTolerance
        generator.requestedTimeToleranceAfter = Self.timeTolerance
    }

    public func nextFrames(_ count: Int) async throws -> [VideoFrame] {
        var times: [CMTime] = []
        while times.count < count, nextFrameTime < duration {
            times.append(CMTime(seconds: nextFrameTime, preferredTimescale: 600))
            nextFrameTime += Self.secondsBetweenFrames
        }
        guard !times.isEmpty else { return [] }

        var frames: [VideoFrame] = []
        for await result in generator.images(for: times) {
            guard let image = try? result.image, let actual = try? result.actualTime else { continue }
            let time = actual.seconds
            guard time > lastFrameTime else { continue }
            lastFrameTime = time
            frames.append(VideoFrame(time: time, image: image))
        }
        if lastFrameTime == -.infinity { throw VideoReadError.noFrames }
        return frames
    }
}
