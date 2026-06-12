import Foundation
import CoreLocation

/// Upgrades offline nearest-city names to Apple's geocoder names (the same
/// service Photos uses), strictly rate-limited and cached forever in the
/// `places` table. Most-photographed cells refine first; going offline just
/// pauses the queue until a later session.
public actor PlaceRefiner {
    public static let throttle: Duration = .milliseconds(1300)

    private let db: LibraryDatabase
    private let geocoder = CLGeocoder()

    public init(db: LibraryDatabase) {
        self.db = db
    }

    /// Returns the number of places refined this round.
    @discardableResult
    public func refine(maxPlaces: Int = 300, onRefine: (@Sendable () -> Void)? = nil) async -> Int {
        var refined = 0
        while refined < maxPlaces, !Task.isCancelled {
            guard let target = (try? db.placesToRefine(limit: 1))?.first else { break }
            do {
                let location = CLLocation(latitude: target.lat, longitude: target.lon)
                let placemarks = try await geocoder.reverseGeocodeLocation(location)
                if let mark = placemarks.first {
                    let name = PlaceName(
                        city: mark.locality ?? mark.subLocality ?? mark.name,
                        admin: mark.administrativeArea,
                        country: mark.country
                    )
                    try? db.applyRefinedPlace(id: target.id, name: name)
                } else {
                    try? db.markRefineAttempt(id: target.id)
                }
            } catch {
                let nsError = error as NSError
                if nsError.domain == kCLErrorDomain, nsError.code == CLError.network.rawValue {
                    break // offline — resume in a later session
                }
                try? db.markRefineAttempt(id: target.id)
            }
            refined += 1
            onRefine?()
            try? await Task.sleep(for: Self.throttle)
        }
        return refined
    }
}
