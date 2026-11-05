import Foundation

public struct VideoSegment: Sendable {
    public let start: Double
    public var end: Double
    public let vector: [Float]
    public var tags: [TagScore] = []
    public var text: String?
}

/// Frames join the current segment while they stay close to its first frame.
/// Comparing with the first frame, not the previous one, stops a slow pan
/// from drifting into a different scene without a split.
struct VideoSegmenter {
    static let sameSceneSimilarity: Float = 0.8

    private(set) var segments: [VideoSegment] = []

    mutating func startsNewSegment(time: Double, vector: [Float]) -> Bool {
        if let current = segments.last, EmbeddingMath.dot(current.vector, vector) >= Self.sameSceneSimilarity {
            return false
        }
        if !segments.isEmpty { segments[segments.count - 1].end = time }
        segments.append(VideoSegment(start: time, end: time, vector: vector))
        return true
    }

    mutating func describeLastSegment(tags: [TagScore], text: String?) {
        segments[segments.count - 1].tags = tags
        segments[segments.count - 1].text = text
    }

    mutating func finish(duration: Double) -> [VideoSegment] {
        if !segments.isEmpty {
            segments[segments.count - 1].end = max(segments[segments.count - 1].start, duration)
        }
        return segments
    }

    /// A label's score is its confidence weighted by the share of the video it covers.
    static func videoTags(from segments: [VideoSegment]) -> [TagScore] {
        guard let last = segments.last, let first = segments.first, last.end > first.start else {
            return segments.first?.tags ?? []
        }
        let total = last.end - first.start
        var scores: [String: Float] = [:]
        for segment in segments {
            let share = Float((segment.end - segment.start) / total)
            for tag in segment.tags {
                scores[tag.label, default: 0] += tag.confidence * share
            }
        }
        return scores
            .map { TagScore(label: $0.key, confidence: $0.value) }
            .sorted { $0.confidence > $1.confidence }
    }
}
