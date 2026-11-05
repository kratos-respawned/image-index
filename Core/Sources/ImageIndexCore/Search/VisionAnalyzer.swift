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
    public var mayHaveText: Bool = true
}

/// Apple Vision wrappers used by the indexing passes: scene/object
/// classification, aesthetics scoring, and OCR. All on-device.
public enum VisionAnalyzer {
    public static let maxTags = 20
    public static let minTagConfidence: Float = 0.25
    public static let textDecodeMaxPixel: CGFloat = 2400

    static let textCarryingLabels: Set<String> = [
        "banner", "billboards", "book", "bookshelf", "calendar", "cardboard_box", "carton", "chalkboard",
        "checkbook", "computer", "computer_monitor", "consumer_electronics", "credit_card", "currency",
        "dashboard", "document", "envelope", "gift_card", "graffiti", "handwriting", "interior_shop",
        "laptop", "license_plate", "magazine", "map", "newspaper", "passport", "phone", "printed_page",
        "receipt", "scoreboard", "screenshot", "sign", "sticky_note", "storefront", "street_sign",
        "television", "ticket", "whiteboard",
    ]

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

        analysis.mayHaveText = await mayHaveText(image, tags: analysis.tags)
        return analysis
    }

    /// The detector alone misses half of all text and labels alone miss stray
    /// text in photos, so either one keeps the image for OCR.
    private static func mayHaveText(_ image: CGImage, tags: [TagScore]) async -> Bool {
        if tags.isEmpty || tags.contains(where: { textCarryingLabels.contains($0.label) }) { return true }
        return (try? await DetectTextRectanglesRequest().perform(on: image))?.isEmpty != true
    }

    /// Recognized lines joined into one searchable string.
    public static func recognizeText(_ image: CGImage) async -> String? {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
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
