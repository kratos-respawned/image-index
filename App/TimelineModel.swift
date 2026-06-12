import Foundation
import SwiftUI
import ImageIndexCore

/// Grouped snapshot of the library for the grid, plus zoom and viewer state.
///
/// Zoom is a discrete ladder: zooming in shrinks the column count (bigger
/// cells); zooming out adds columns, then coarsens the grouping day → week →
/// month. Reloads are debounced because the indexer reports progress far more
/// often than a full snapshot of a large library can be rebuilt.
@MainActor
@Observable
final class TimelineModel {
    struct ZoomLevel: Equatable {
        let grouping: TimelineGrouping
        let columns: Int
    }

    static let zoomLadder: [ZoomLevel] = [
        ZoomLevel(grouping: .day, columns: 3),
        ZoomLevel(grouping: .day, columns: 5),
        ZoomLevel(grouping: .day, columns: 7),
        ZoomLevel(grouping: .day, columns: 9),
        ZoomLevel(grouping: .week, columns: 12),
        ZoomLevel(grouping: .month, columns: 16),
    ]
    private static let defaultZoomIndex = 2
    private static let zoomDefaultsKey = "timelineZoomIndex"

    private(set) var zoomIndex: Int
    var zoom: ZoomLevel { Self.zoomLadder[zoomIndex] }

    private(set) var sections: [TimelineSection] = []
    private(set) var flat: [AssetStub] = []
    private var indexByID: [Int64: Int] = [:]

    /// Top-left visible asset, kept current by the grid. Written on scroll but
    /// never read in a view body, so updates don't invalidate anything.
    var scrollAnchorID: Int64?

    /// Currently visible assets in whichever grid is showing — used to skip
    /// the close-viewer scroll when the photo is already on screen.
    var visibleIDs: Set<Int64> = []

    /// Bumped after a grouping change rebuilds sections; the grid observes it
    /// and scrolls `pendingAnchorID` back to the top to hold the time position.
    private(set) var anchorRestoreToken = 0
    private(set) var pendingAnchorID: Int64?

    /// The collection the viewer navigates — the full timeline, or the scoped
    /// grid it was opened from (search results, a place, a person).
    private(set) var viewerItems: [AssetStub] = []
    var viewerIndex: Int?
    var viewerStub: AssetStub? {
        guard let viewerIndex, viewerItems.indices.contains(viewerIndex) else { return nil }
        return viewerItems[viewerIndex]
    }

    /// Single-clicked photo, driving the info inspector. The viewer keeps it
    /// in sync while navigating.
    var inspectedID: Int64?

    private var reloadScheduled = false
    private var rebuildGeneration = 0

    init() {
        let saved = UserDefaults.standard.object(forKey: Self.zoomDefaultsKey) as? Int
        zoomIndex = saved.flatMap { Self.zoomLadder.indices.contains($0) ? $0 : nil } ?? Self.defaultZoomIndex
    }

    // MARK: Zoom

    func zoomStep(_ delta: Int) {
        setZoom(index: zoomIndex + delta)
    }

    func setGrouping(_ grouping: TimelineGrouping) {
        guard grouping != zoom.grouping else { return }
        let index = grouping == .day
            ? Self.defaultZoomIndex
            : (Self.zoomLadder.firstIndex { $0.grouping == grouping } ?? zoomIndex)
        setZoom(index: index)
    }

    func setZoom(index: Int) {
        let clamped = min(max(index, 0), Self.zoomLadder.count - 1)
        guard clamped != zoomIndex else { return }
        let oldGrouping = zoom.grouping
        zoomIndex = clamped
        UserDefaults.standard.set(clamped, forKey: Self.zoomDefaultsKey)
        if Self.zoomLadder[clamped].grouping != oldGrouping {
            rebuildSections(anchorID: scrollAnchorID)
        }
    }

    private func rebuildSections(anchorID: Int64?) {
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let stubs = flat
        let grouping = zoom.grouping
        Task {
            let newSections = await Task.detached(priority: .userInitiated) {
                TimelineSectionBuilder.build(stubs: stubs, grouping: grouping)
            }.value
            guard generation == self.rebuildGeneration else { return }
            self.sections = newSections
            if let anchorID {
                self.pendingAnchorID = anchorID
                self.anchorRestoreToken += 1
            }
        }
    }

    func consumePendingAnchor() -> Int64? {
        defer { pendingAnchorID = nil }
        return pendingAnchorID
    }

    // MARK: Viewer

    /// Open the viewer scoped to `items` (a search-result/place/person grid);
    /// without them it navigates the whole timeline.
    func openViewer(stubID: Int64, in items: [AssetStub]? = nil) {
        if let items {
            guard let index = items.firstIndex(where: { $0.id == stubID }) else { return }
            viewerItems = items
            viewerIndex = index
        } else {
            guard let index = indexByID[stubID] else { return }
            viewerItems = flat
            viewerIndex = index
        }
        inspectedID = stubID
    }

    /// Closing scrolls the underlying grid back to the photo that was open,
    /// so ←/→ then Esc lands the selection where you left off.
    func closeViewer() {
        viewerIndex = nil
        viewerItems = []
        if let inspectedID {
            pendingAnchorID = inspectedID
            anchorRestoreToken += 1
        }
    }

    func step(_ delta: Int) {
        guard let viewerIndex, !viewerItems.isEmpty else { return }
        let next = min(max(0, viewerIndex + delta), viewerItems.count - 1)
        self.viewerIndex = next
        inspectedID = viewerItems[next].id
    }

    // MARK: Reload from database

    func scheduleReload(db: LibraryDatabase, delay: Duration = .seconds(1)) {
        guard !reloadScheduled else { return }
        reloadScheduled = true
        Task { [weak self] in
            try? await Task.sleep(for: delay)
            await self?.performReload(db: db)
        }
    }

    private func performReload(db: LibraryDatabase) async {
        reloadScheduled = false
        rebuildGeneration += 1
        let generation = rebuildGeneration
        let grouping = zoom.grouping
        let result = await Task.detached(priority: .userInitiated) { () -> ([AssetStub], [TimelineSection]) in
            let stubs = (try? db.timelineStubs()) ?? []
            return (stubs, TimelineSectionBuilder.build(stubs: stubs, grouping: grouping))
        }.value
        guard generation == rebuildGeneration else { return }
        flat = result.0
        indexByID = Dictionary(uniqueKeysWithValues: result.0.enumerated().map { ($0.element.id, $0.offset) })
        sections = result.1
    }
}
