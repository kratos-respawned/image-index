import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

public enum ImageDecoder {
    public enum ImageError: Error {
        case destinationCreationFailed
        case encodeFailed
    }

    /// Decode an image downsampled to `maxPixel` on its longest side.
    /// `kCGImageSourceShouldCache: false` keeps the full-resolution bitmap out
    /// of memory; the thumbnail is decoded eagerly so render never blocks.
    public static func downsampled(at url: URL, maxPixel: CGFloat) -> CGImage? {
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Aspect-preserving downscale of an already-decoded image (used to write
    /// thumbnails from the embedding pass's 1024px decode without re-reading
    /// the original file).
    public static func resized(_ image: CGImage, maxPixel: Int) -> CGImage? {
        let width = image.width
        let height = image.height
        guard max(width, height) > maxPixel else { return image }
        let scale = Double(maxPixel) / Double(max(width, height))
        let newWidth = max(1, Int((Double(width) * scale).rounded()))
        let newHeight = max(1, Int((Double(height) * scale).rounded()))
        guard let context = CGContext(
            data: nil, width: newWidth, height: newHeight,
            bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: newWidth, height: newHeight))
        return context.makeImage()
    }

    public static func writeHEIC(_ image: CGImage, to url: URL, quality: Double = 0.75) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL, UTType.heic.identifier as CFString, 1, nil
        ) else {
            throw ImageError.destinationCreationFailed
        }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, image, options)
        guard CGImageDestinationFinalize(destination) else {
            throw ImageError.encodeFailed
        }
    }
}
