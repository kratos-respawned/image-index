import Foundation
import CoreGraphics

/// Links detections of one person across neighbouring frames by box overlap
/// and keeps only the best few sightings, so a person on screen for a minute
/// costs a few embeddings instead of sixty.
struct VideoFaceTracks<Face: Sendable>: Sendable {
    struct Sighting: Sendable {
        let rect: CGRect
        let time: Double
        let score: Float
        let face: Face
    }

    struct Track: Sendable {
        var lastRect: CGRect
        var lastTime: Double
        var best: [Sighting]
    }

    static var bestSightingCount: Int { 3 }
    static var maxGapSeconds: Double { 2.5 }
    static var minOverlap: CGFloat { 0.3 }

    private(set) var tracks: [Track] = []

    mutating func add(_ sightings: [Sighting]) {
        var claimed: Set<Int> = []
        var frameTime = sightings.first?.time
        for sighting in sightings {
            if sighting.time != frameTime {
                claimed = []
                frameTime = sighting.time
            }
            let match = tracks.indices
                .filter { !claimed.contains($0) && sighting.time - tracks[$0].lastTime <= Self.maxGapSeconds }
                .map { (index: $0, overlap: Self.overlap(tracks[$0].lastRect, sighting.rect)) }
                .filter { $0.overlap >= Self.minOverlap }
                .max { $0.overlap < $1.overlap }

            guard let match else {
                claimed.insert(tracks.count)
                tracks.append(Track(lastRect: sighting.rect, lastTime: sighting.time, best: [sighting]))
                continue
            }
            claimed.insert(match.index)
            tracks[match.index].lastRect = sighting.rect
            tracks[match.index].lastTime = sighting.time
            tracks[match.index].best.append(sighting)
            tracks[match.index].best.sort { $0.score > $1.score }
            tracks[match.index].best = Array(tracks[match.index].best.prefix(Self.bestSightingCount))
        }
    }

    private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let shared = a.intersection(b)
        guard !shared.isNull else { return 0 }
        let sharedArea = shared.width * shared.height
        return sharedArea / (a.width * a.height + b.width * b.height - sharedArea)
    }
}
