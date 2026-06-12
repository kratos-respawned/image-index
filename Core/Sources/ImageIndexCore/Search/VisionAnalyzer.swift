import Foundation
import CoreGraphics
import Vision

public struct TagScore: Sendable, Equatable, Codable {
    public let label: String
    public let confidence: Float

    public init(label: String, confidence: Float) {
        self.label = label
        self.confidence = confidence
    }
}

public struct VisionAnalysis: Sendable {
    public var tags: [TagScore] = []
    public var aesthetic: Float?
    public var isUtility: Bool = false
}

/// Apple Vision wrappers used by the indexing passes: scene/object
/// classification, aesthetics scoring, and OCR. All on-device.
public enum VisionAnalyzer {
    public static let maxTags = 20
    public static let minTagConfidence: Float = 0.25

    public static func analyze(_ image: CGImage) async -> VisionAnalysis {
        var analysis = VisionAnalysis()

        if let observations = try? await ClassifyImageRequest().perform(on: image) {
            analysis.tags = observations
                .filter { $0.confidence >= minTagConfidence }
                .prefix(maxTags)
                .map { TagScore(label: $0.identifier.lowercased(), confidence: $0.confidence) }
        }

        if let scores = try? await CalculateImageAestheticsScoresRequest().perform(on: image) {
            analysis.aesthetic = scores.overallScore
            analysis.isUtility = scores.isUtility
        }

        return analysis
    }

    /// Fast-path OCR; recognized lines joined into one searchable string.
    public static func recognizeText(_ image: CGImage) async -> String? {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = true
        guard let observations = try? await request.perform(on: image) else { return nil }
        let text = observations
            .compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return String(text.prefix(8000))
    }
}
