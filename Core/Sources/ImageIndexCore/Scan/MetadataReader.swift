import Foundation
import ImageIO
import CryptoKit

/// Metadata pass: header-only ImageIO reads — EXIF capture date (+tz offset),
/// GPS, pixel dimensions (orientation-corrected), camera — plus a cheap
/// content hash for move/rename/copy dedup. No pixel decode.
public enum MetadataReader {
    public static func read(assetID: Int64, fileURL: URL) -> MetadataUpdate {
        var update = MetadataUpdate(assetID: assetID)
        update.contentHash = contentHash(of: fileURL)
        let sourceOptions = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, sourceOptions) as? [String: Any]
        else {
            update.failed = true
            return update
        }

        var width = props[kCGImagePropertyPixelWidth as String] as? Int
        var height = props[kCGImagePropertyPixelHeight as String] as? Int
        if let orientation = props[kCGImagePropertyOrientation as String] as? UInt32,
           (5...8).contains(orientation) {
            swap(&width, &height)
        }
        update.width = width
        update.height = height

        let exif = props[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let tiff = props[kCGImagePropertyTIFFDictionary as String] as? [String: Any]

        let dateString = (exif?[kCGImagePropertyExifDateTimeOriginal as String] as? String)
            ?? (exif?[kCGImagePropertyExifDateTimeDigitized as String] as? String)
            ?? (tiff?[kCGImagePropertyTIFFDateTime as String] as? String)
        if let dateString {
            let offset = exif?[kCGImagePropertyExifOffsetTimeOriginal as String] as? String
            let tz = offset.flatMap(timeZone(fromOffset:))
            if let date = parseExifDate(dateString, timeZone: tz ?? .current) {
                update.takenAt = date
                update.tzOffsetMinutes = tz.map { $0.secondsFromGMT(for: date) / 60 }
                update.dayKey = DayKey.make(from: date, timeZone: tz ?? .current)
            }
        }

        if let gps = props[kCGImagePropertyGPSDictionary as String] as? [String: Any],
           var lat = gps[kCGImagePropertyGPSLatitude as String] as? Double,
           var lon = gps[kCGImagePropertyGPSLongitude as String] as? Double {
            if (gps[kCGImagePropertyGPSLatitudeRef as String] as? String)?.uppercased() == "S" { lat = -lat }
            if (gps[kCGImagePropertyGPSLongitudeRef as String] as? String)?.uppercased() == "W" { lon = -lon }
            if abs(lat) <= 90, abs(lon) <= 180, !(lat == 0 && lon == 0) {
                update.lat = lat
                update.lon = lon
            }
        }

        let make = (tiff?[kCGImagePropertyTIFFMake as String] as? String)?.trimmingCharacters(in: .whitespaces)
        let model = (tiff?[kCGImagePropertyTIFFModel as String] as? String)?.trimmingCharacters(in: .whitespaces)
        let camera = [make, model].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
        update.camera = camera.isEmpty ? nil : camera

        return update
    }

    /// Identity from size + first 128 KB + last 32 KB — identical for a file
    /// that was renamed, moved, or copied, without reading whole files.
    static func contentHash(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        guard let size = try? handle.seekToEnd() else { return nil }
        withUnsafeBytes(of: size.littleEndian) { hasher.update(bufferPointer: $0) }
        try? handle.seek(toOffset: 0)
        if let head = try? handle.read(upToCount: 131_072) {
            hasher.update(data: head)
        }
        if size > 163_840 {
            try? handle.seek(toOffset: size - 32_768)
            if let tail = try? handle.read(upToCount: 32_768) {
                hasher.update(data: tail)
            }
        }
        return hasher.finalize().prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// EXIF dates are fixed-format "yyyy:MM:dd HH:mm:ss" with no timezone.
    /// Hand-parsed: DateFormatter is neither cheap nor Sendable.
    static func parseExifDate(_ string: String, timeZone: TimeZone) -> Date? {
        let parts = string.split(separator: " ")
        guard parts.count >= 2 else { return nil }
        let d = parts[0].split(separator: ":")
        let t = parts[1].split(separator: ":")
        guard d.count == 3, t.count >= 2,
              let year = Int(d[0]), let month = Int(d[1]), let day = Int(d[2]),
              let hour = Int(t[0]), let minute = Int(t[1])
        else { return nil }
        let second = t.count > 2 ? Int(t[2].prefix(2)) ?? 0 : 0
        guard year > 1900, (1...12).contains(month), (1...31).contains(day) else { return nil }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour, minute: minute, second: second
        ))
    }

    /// EXIF OffsetTime like "+05:30", "-08:00", or "Z".
    static func timeZone(fromOffset string: String) -> TimeZone? {
        if string == "Z" { return TimeZone(secondsFromGMT: 0) }
        let sign: Int
        if string.hasPrefix("+") { sign = 1 }
        else if string.hasPrefix("-") { sign = -1 }
        else { return nil }
        let comps = string.dropFirst().split(separator: ":")
        guard let hours = comps.first.flatMap({ Int($0) }) else { return nil }
        let minutes = comps.count > 1 ? Int(comps[1]) ?? 0 : 0
        return TimeZone(secondsFromGMT: sign * (hours * 3600 + minutes * 60))
    }
}
