import Foundation
import SwiftUI
import ImageIndexCore

@MainActor
@Observable
final class PeopleModel {
    private(set) var summaries: [ClusterSummary] = []
    private var reloadScheduled = false

    func scheduleReload(db: LibraryDatabase, delay: Duration = .seconds(2)) {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.performReload(db: db)
        }
    }

    private func performReload(db: LibraryDatabase) async {
        reloadScheduled = false
        summaries = await Task.detached(priority: .utility) {
            (try? db.clusterSummaries(minFaces: 3, limit: 40)) ?? []
        }.value
    }
}
