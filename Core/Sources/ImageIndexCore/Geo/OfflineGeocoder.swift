import Foundation

public struct PlaceName: Sendable, Equatable {
    public var city: String?
    public var admin: String?
    public var country: String?

    public init(city: String? = nil, admin: String? = nil, country: String? = nil) {
        self.city = city
        self.admin = admin
        self.country = country
    }

    /// "Panaji, Goa, India" (skipping empty parts).
    public var display: String {
        [city, admin, country].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
    }
}

/// Nearest-city reverse geocoding from a bundled GeoNames extract
/// (cities1000: ~170k places). Fully offline; CLGeocoder refines these
/// names lazily over the network when available.
public final class OfflineGeocoder: Sendable {
    private struct City {
        let name: String
        let lat: Double
        let lon: Double
        let countryCode: String
        let admin1Key: String
    }

    /// 0.5° buckets (~55 km); a 3×3 neighborhood comfortably covers the
    /// nearest city for any photo taken on land.
    private let buckets: [Int: [City]]
    private let admin1Names: [String: String]

    public enum GeocoderError: Error {
        case resourcesMissing
    }

    /// Loaded once per process; parsing ~170k rows takes around a second,
    /// so touch this off the main actor.
    public static let shared: OfflineGeocoder? = try? OfflineGeocoder()

    public convenience init() throws {
        guard let citiesURL = Bundle.module.url(forResource: "geonames-cities", withExtension: "tsv"),
              let adminURL = Bundle.module.url(forResource: "geonames-admin1", withExtension: "tsv"),
              let cities = try? String(contentsOf: citiesURL, encoding: .utf8),
              let admin = try? String(contentsOf: adminURL, encoding: .utf8)
        else { throw GeocoderError.resourcesMissing }
        self.init(citiesTSV: cities, admin1TSV: admin)
    }

    public init(citiesTSV: String, admin1TSV: String) {
        var admin1Names: [String: String] = [:]
        for line in admin1TSV.split(separator: "\n") {
            let parts = line.split(separator: "\t")
            if parts.count >= 2 {
                admin1Names[String(parts[0])] = String(parts[1])
            }
        }
        self.admin1Names = admin1Names

        var buckets: [Int: [City]] = [:]
        for line in citiesTSV.split(separator: "\n") {
            let parts = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard parts.count >= 5,
                  let lat = Double(parts[1]),
                  let lon = Double(parts[2])
            else { continue }
            let city = City(
                name: String(parts[0]),
                lat: lat,
                lon: lon,
                countryCode: String(parts[3]),
                admin1Key: "\(parts[3]).\(parts[4])"
            )
            buckets[Self.bucketKey(lat: lat, lon: lon), default: []].append(city)
        }
        self.buckets = buckets
    }

    public func nearest(lat: Double, lon: Double) -> PlaceName? {
        guard let city = nearestCity(lat: lat, lon: lon) else { return nil }
        let country = Locale.current.localizedString(forRegionCode: city.countryCode) ?? city.countryCode
        return PlaceName(city: city.name, admin: admin1Names[city.admin1Key], country: country)
    }

    private func nearestCity(lat: Double, lon: Double) -> City? {
        for radius in [1, 4, 12] {
            var best: City?
            var bestDistance = Double.greatestFiniteMagnitude
            let latIndex = Self.index(lat)
            let lonIndex = Self.index(lon)
            for dLat in -radius...radius {
                for dLon in -radius...radius {
                    guard let candidates = buckets[Self.combine(latIndex + dLat, lonIndex + dLon)] else { continue }
                    for city in candidates {
                        let distance = Self.squaredApproxDistance(lat1: lat, lon1: lon, lat2: city.lat, lon2: city.lon)
                        if distance < bestDistance {
                            bestDistance = distance
                            best = city
                        }
                    }
                }
            }
            if let best { return best }
        }
        return nil
    }

    /// Equirectangular approximation — fine for "which city is closest".
    private static func squaredApproxDistance(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let meanLat = (lat1 + lat2) / 2 * .pi / 180
        let dLat = lat2 - lat1
        let dLon = (lon2 - lon1) * cos(meanLat)
        return dLat * dLat + dLon * dLon
    }

    private static func index(_ degrees: Double) -> Int {
        Int(floor(degrees * 2))
    }

    static func bucketKey(lat: Double, lon: Double) -> Int {
        combine(index(lat), index(lon))
    }

    private static func combine(_ latIndex: Int, _ lonIndex: Int) -> Int {
        (latIndex + 200) * 2000 + (lonIndex + 400)
    }

    /// ~1.1 km grid cell key — photos in the same cell share one place row.
    public static func gridKey(lat: Double, lon: Double) -> String {
        String(format: "%.2f,%.2f", lat, lon)
    }
}
