import Foundation
import CoreGraphics

/// Three-layer thumbnail cache: NSCache in memory → HEIC files on the drive
/// (`.imageindex/thumbs/`) → on-demand downsampled decode of the original.
/// Concurrent requests for the same asset share one in-flight decode.
public actor ThumbnailStore {
    public static let maxPixel: CGFloat = 512

    private let root: URL
    private let thumbsDir: URL
    private let remote: (any RemoteThumbnailSource)?
    private let memory = NSCache<NSNumber, CGImage>()
    private var inFlight: [Int64: Task<CGImage?, Never>] = [:]

    /// `remote` is the cloud-browse fallback: when neither a cached thumb
    /// nor the original exists locally, its bytes are fetched once, written
    /// into the on-disk cache, and decoded like any local thumbnail.
    public init(root: URL, thumbsDir: URL, remote: (any RemoteThumbnailSource)? = nil) {
        self.root = root
        self.thumbsDir = thumbsDir
        self.remote = remote
        memory.countLimit = 3000
    }

    public func thumbnail(assetID: Int64, relPath: String, kind: AssetKind = .photo) async -> CGImage? {
        if let cached = memory.object(forKey: NSNumber(value: assetID)) {
            return cached
        }
        if let task = inFlight[assetID] {
            return await task.value
        }

        let (rootURL, thumbsDirURL, remote) = (root, thumbsDir, remote)
        let task = Task.detached(priority: .userInitiated) { () -> CGImage? in
            let diskURL = Self.diskURL(thumbsDir: thumbsDirURL, assetID: assetID)
            if let image = ImageDecoder.downsampled(at: diskURL, maxPixel: Self.maxPixel) {
                return image
            }
            let original = rootURL.appending(path: relPath)
            let image: CGImage?
            switch kind {
            case .photo:
                image = ImageDecoder.downsampled(at: original, maxPixel: Self.maxPixel)
            case .video:
                image = await VideoThumbnailer.poster(url: original, maxPixel: Self.maxPixel)
            }
            if let image {
                try? ImageDecoder.writeHEIC(image, to: diskURL)
                return image
            }
            // Cloud-browse session: no original on this machine.
            if let remote, let data = await remote.thumbnailData(assetID: assetID) {
                let fm = FileManager.default
                try? fm.createDirectory(
                    at: diskURL.deletingLastPathComponent(), withIntermediateDirectories: true
                )
                try? data.write(to: diskURL, options: .atomic)
                return ImageDecoder.downsampled(at: diskURL, maxPixel: Self.maxPixel)
            }
            return nil
        }

        inFlight[assetID] = task
        let image = await task.value
        inFlight[assetID] = nil
        if let image {
            memory.setObject(image, forKey: NSNumber(value: assetID))
        }
        return image
    }

    public func videoFrame(relPath: String, at seconds: Double) async -> CGImage? {
        await VideoThumbnailer.frame(url: root.appending(path: relPath), at: seconds, maxPixel: VideoFrameReader.maxPixel)
    }

    public nonisolated static func diskURL(thumbsDir: URL, assetID: Int64) -> URL {
        let shard = String(format: "%02x", assetID % 256)
        return thumbsDir.appending(path: shard).appending(path: "\(assetID).heic")
    }
}
