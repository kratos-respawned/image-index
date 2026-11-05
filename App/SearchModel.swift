import Foundation
import SwiftUI
import ImageIndexCore

/// Debounced semantic search driving the results grid. `results == nil`
/// means browsing mode (show the timeline); `[]` means a query ran dry.
@MainActor
@Observable
final class SearchModel {
    struct Result: Identifiable {
        let stub: AssetStub
        let score: Float
        let time: Double?
        var id: Int64 { stub.id }
    }

    var query: String = "" {
        didSet { if query != oldValue { schedule() } }
    }

    private(set) var results: [Result]?
    private(set) var searching = false
    private(set) var available = false

    private var engine: SearchEngine?
    private var db: LibraryDatabase?
    private var searchTask: Task<Void, Never>?

    func attach(engine: SearchEngine, db: LibraryDatabase) {
        self.engine = engine
        self.db = db
        available = true
        if !query.isEmpty { schedule() }
    }

    private func schedule() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            results = nil
            searching = false
            return
        }
        guard let engine, let db else {
            results = []
            return
        }
        if !searching { searching = true }
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }

            let hits = (try? await engine.search(trimmed))?.hits ?? []
            let ids = hits.map(\.assetID)
            let stubs = await Task.detached(priority: .userInitiated) {
                (try? db.stubs(forIDs: ids)) ?? []
            }.value
            guard !Task.isCancelled else { return }

            let stubsByID = Dictionary(uniqueKeysWithValues: stubs.map { ($0.id, $0) })
            self?.results = hits.compactMap { hit in
                stubsByID[hit.assetID].map { Result(stub: $0, score: hit.score, time: hit.time) }
            }
            self?.searching = false
        }
    }
}
