import Foundation
import AVFoundation
import CoreGraphics

/// Video metadata via AVFoundation: creation date, GPS (ISO 6709), duration,
/// orientation-corrected dimensions, plus the same content hash photos get.
/// Videos join the timeline/places through this; the video pass analyses their frames.
public enum VideoMetadataReader {
    public static func read(assetID: Int64, fileURL: URL) async -> MetadataUpdate {
        var update = MetadataUpdate(assetID: assetID)
        update.contentHash = MetadataReader.contentHash(of: fileURL)

        let asset = AVURLAsset(url: fileURL)

        if let duration = try? await asset.load(.duration), duration.isNumeric {
            update.duration = duration.seconds
        }

        if let creationItem = try? await asset.load(.creationDate),
           let date = try? await creationItem.load(.dateValue) {
            update.takenAt = date
            update.dayKey = DayKey.make(from: date)
        }

        if let metadata = try? await asset.load(.metadata) {
            let locationItems = AVMetadataItem.metadataItems(
                from: metadata,
                filteredByIdentifier: .commonIdentifierLocation
            )
            if let item = locationItems.first,
               let iso6709 = try? await item.load(.stringValue),
               let coordinate = parseISO6709(iso6709) {
                update.lat = coordinate.lat
                update.lon = coordinate.lon
            }
        }

        if let tracks = try? await asset.loadTracks(withMediaType: .video), let track = tracks.first {
            if let size = try? await track.load(.naturalSize),
               let transform = try? await track.load(.preferredTransform) {
                let transformed = CGRect(origin: .zero, size: size).applying(transform)
                update.width = Int(abs(transformed.width).rounded())
                update.height = Int(abs(transformed.height).rounded())
            }
        }

        if update.takenAt == nil && update.duration == nil && update.width == nil {
            // Unreadable container; don't retry forever.
            update.failed = true
        }
        return update
    }

    /// "+15.4989+073.8278+007.000/" → (15.4989, 73.8278)
    static func parseISO6709(_ string: String) -> (lat: Double, lon: Double)? {
        let pattern = "^([+-][0-9]+(?:\\.[0-9]+)?)([+-][0-9]+(?:\\.[0-9]+)?)"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: string, range: NSRange(string.startIndex..., in: string)),
              let latRange = Range(match.range(at: 1), in: string),
              let lonRange = Range(match.range(at: 2), in: string),
              let lat = Double(string[latRange]),
              let lon = Double(string[lonRange]),
              abs(lat) <= 90, abs(lon) <= 180, !(lat == 0 && lon == 0)
        else { return nil }
        return (lat, lon)
    }
}

/// Poster frame for video thumbnails — same HEIC disk cache as photos.
public enum VideoThumbnailer {
    public static func poster(url: URL, maxPixel: CGFloat) async -> CGImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        // One second in gives nicer frames than black first-frames; short
        // clips fall back to the very start.
        if let result = try? await generator.image(at: CMTime(seconds: 1, preferredTimescale: 600)) {
            return result.image
        }
        return (try? await generator.image(at: .zero))?.image
    }

    public static func frame(url: URL, at seconds: Double, maxPixel: CGFloat) async -> CGImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
    }
}
