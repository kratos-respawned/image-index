import Foundation
import Accelerate

public struct SearchHit: Sendable, Identifiable {
    public let assetID: Int64
    public let score: Float
    public var time: Double?
    public var id: Int64 { assetID }
}

public struct SearchResponse: Sendable {
    public let hits: [SearchHit]
    public let parsed: ParsedQuery

    public init(hits: [SearchHit], parsed: ParsedQuery) {
        self.hits = hits
        self.parsed = parsed
    }
}

/// Hybrid search: the query is parsed into free text + optional date range;
/// the date range becomes a hard SQL filter, then three ranked lists are
/// fused with reciprocal-rank fusion:
///   1. CLIP cosine over the in-RAM embedding matrix (semantic)
///   2. FTS5 over Vision tags + filename words (exact keywords)
///   3. FTS5 over OCR text (text inside screenshots/documents)
/// Dates-only queries skip ranking and browse the range newest-first.
public actor SearchEngine {
    public static let scoreFloor: Float = 0.18
    public static let relativeWindow: Float = 0.12
    static let rrfK: Double = 60
    static let semanticWeight: Double = 1.0
    static let tagWeight: Double = 0.5
    static let ocrWeight: Double = 0.7

    private let db: LibraryDatabase
    private let store: ModelStore
    private let parser = QueryParser()
    private var textEncoder: TextEncoder?

    private var ids: [Int64] = []
    private var segmentStarts: [Double?] = []
    private var matrix: [Float] = []
    private var dimension = 0
    private var lastLoadedID: Int64 = 0
    private var lastSegmentID: Int64 = 0

    public init(db: LibraryDatabase, store: ModelStore) {
        self.db = db
        self.store = store
    }

    public func search(_ raw: String, limit: Int = 1000) async throws -> SearchResponse {
        var parsed = await parser.parse(raw)

        // Known person names become a hard face filter and never reach CLIP —
        // to CLIP, "gaurav" is just "portrait of a man" and similar-looking
        // people would leak in through rank fusion.
        let people = (try? db.allPeople()) ?? []
        let (personIDs, remainingText) = Self.extractPersons(from: parsed.freeText, people: people)
        parsed = ParsedQuery(freeText: remainingText, dayRange: parsed.dayRange)

        var candidates: Set<Int64>? = parsed.dayRange.flatMap { try? db.assetIDs(in: $0) }
        if !personIDs.isEmpty {
            let personAssets = (try? db.assetIDs(withAllPersons: Array(personIDs))) ?? []
            candidates = candidates.map { $0.intersection(personAssets) } ?? personAssets
        }

        // Filters-only query ("gaurav", "december 2023", "gaurav 2023") —
        // browse the candidate set newest-first, don't rank.
        if parsed.freeText.isEmpty {
            guard let candidates else {
                return SearchResponse(hits: [], parsed: parsed)
            }
            let browseIDs = try db.newestFirst(ids: candidates, limit: limit)
            let hits = browseIDs.map { SearchHit(assetID: $0, score: 1) }
            return SearchResponse(hits: hits, parsed: parsed)
        }

        // Keyword lists carry every exact tag/OCR match (a Vision-tagged "cat"
        // belongs in "cat" results even if its semantic score is in the tail).
        let (semantic, videoTimes) = try await semanticRanking(parsed.freeText, candidates: candidates, limit: limit)
        let tagMatches = filtered(try db.ftsMatches(in: .tags, query: parsed.freeText, limit: limit), by: candidates)
        let ocrMatches = filtered(try db.ftsMatches(in: .ocr, query: parsed.freeText, limit: limit), by: candidates)

        let fused = Self.fuse(
            lists: [
                (ids: semantic, weight: Self.semanticWeight),
                (ids: tagMatches, weight: Self.tagWeight),
                (ids: ocrMatches, weight: Self.ocrWeight),
            ],
            limit: limit
        )
        let hits = fused.map { SearchHit(assetID: $0.id, score: Float($0.score), time: videoTimes[$0.id]) }
        return SearchResponse(hits: hits, parsed: parsed)
    }

    /// Pure-vector entry point (tests, future "similar photos").
    public func search(vector: [Float], limit: Int = 240) throws -> [SearchHit] {
        let ranked = try vectorScores(vector)
        guard let best = ranked.first?.score else { return [] }
        let floor = max(Self.scoreFloor, best - Self.relativeWindow)
        return ranked.prefix(limit).filter { $0.score >= floor }
            .map { SearchHit(assetID: $0.id, score: $0.score, time: $0.time) }
    }

    public func indexedCount() throws -> Int {
        try refresh()
        return ids.count
    }

    // MARK: Ranked lists

    private func semanticRanking(
        _ text: String,
        candidates: Set<Int64>?,
        limit: Int
    ) async throws -> (ids: [Int64], videoTimes: [Int64: Double]) {
        if textEncoder == nil {
            textEncoder = try await store.loadTextEncoder()
        }
        guard let textEncoder else { return ([], [:]) }
        let vector = try textEncoder.embed(text)
        var ranked = try vectorScores(vector)
        if let candidates {
            ranked.removeAll { !candidates.contains($0.id) }
        }
        let videoTimes = ranked.reduce(into: [Int64: Double]()) { times, item in
            if let time = item.time { times[item.id] = time }
        }
        guard let best = ranked.first?.score else { return ([], videoTimes) }
        let floor = max(Self.scoreFloor, best - Self.relativeWindow)
        return (ranked.prefix(limit).filter { $0.score >= floor }.map(\.id), videoTimes)
    }

    /// A video appears once, at its best segment; lower segments are dropped.
    private func vectorScores(_ vector: [Float]) throws -> [(id: Int64, score: Float, time: Double?)] {
        try refresh()
        guard !ids.isEmpty, vector.count == dimension else { return [] }
        var scores = [Float](repeating: 0, count: ids.count)
        vDSP_mmul(
            matrix, 1, vector, 1, &scores, 1,
            vDSP_Length(ids.count), 1, vDSP_Length(dimension)
        )
        var seen: Set<Int64> = []
        return scores.indices
            .sorted { scores[$0] > scores[$1] }
            .filter { seen.insert(ids[$0]).inserted }
            .map { (ids[$0], scores[$0], segmentStarts[$0]) }
    }

    private func filtered(_ list: [Int64], by candidates: Set<Int64>?) -> [Int64] {
        guard let candidates else { return list }
        return list.filter { candidates.contains($0) }
    }

    /// Whole-word, case-insensitive person-name extraction. Longest names
    /// match first ("Gaurav Bhandari" before "Gaurav"); dangling connectors
    /// ("with", "and") are swept only when a name actually matched.
    static func extractPersons(
        from text: String,
        people: [(id: Int64, name: String)]
    ) -> (ids: Set<Int64>, remaining: String) {
        guard !people.isEmpty, !text.isEmpty else { return ([], text) }
        var remaining = " " + text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ") + " "

        var ids: Set<Int64> = []
        for person in people.sorted(by: { $0.name.count > $1.name.count }) {
            let needle = " " + person.name.lowercased() + " "
            if remaining.contains(needle) {
                ids.insert(person.id)
                remaining = remaining.replacingOccurrences(of: needle, with: " ")
            }
        }
        if !ids.isEmpty {
            for filler in [" with ", " and ", " of ", " together "] {
                remaining = remaining.replacingOccurrences(of: filler, with: " ")
            }
        }
        let cleaned = remaining
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        return (ids, cleaned)
    }

    /// Reciprocal-rank fusion: items high on several lists rise to the top;
    /// an exact keyword hit can outrank a fuzzy semantic one and vice versa.
    static func fuse(lists: [(ids: [Int64], weight: Double)], limit: Int) -> [(id: Int64, score: Double)] {
        var scores: [Int64: Double] = [:]
        for list in lists {
            for (rank, id) in list.ids.enumerated() {
                scores[id, default: 0] += list.weight / (rrfK + Double(rank + 1))
            }
        }
        return scores
            .sorted { $0.value > $1.value }
            .prefix(limit)
            .map { (id: $0.key, score: $0.value) }
    }

    private func refresh() throws {
        while true {
            let rows = try db.embeddingRows(afterAssetID: lastLoadedID, limit: 4096)
            if rows.isEmpty { break }
            for row in rows {
                let vector = EmbeddingMath.floatsFromFloat16Data(row.clip)
                if dimension == 0 { dimension = vector.count }
                lastLoadedID = row.assetID
                guard vector.count == dimension else { continue }
                ids.append(row.assetID)
                segmentStarts.append(nil)
                matrix.append(contentsOf: vector)
            }
        }
        while true {
            let rows = try db.segmentRows(afterID: lastSegmentID, limit: 4096)
            if rows.isEmpty { break }
            for row in rows {
                let vector = EmbeddingMath.floatsFromFloat16Data(row.clip)
                if dimension == 0 { dimension = vector.count }
                lastSegmentID = row.id
                guard vector.count == dimension else { continue }
                ids.append(row.assetID)
                segmentStarts.append(row.start)
                matrix.append(contentsOf: vector)
            }
        }
    }
}
