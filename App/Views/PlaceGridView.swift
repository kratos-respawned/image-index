import SwiftUI
import ImageIndexCore

struct PlaceGridView: View {
    let session: LibrarySession
    let placeID: Int64

    @State private var stubs: [AssetStub] = []

    private static let columns = [GridItem(.adaptive(minimum: 160, maximum: 256), spacing: 2)]

    var body: some View {
        Group {
            if stubs.isEmpty {
                ContentUnavailableView {
                    Label("No photos here yet", systemImage: "mappin.and.ellipse")
                }
            } else {
                GeometryReader { geometry in
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Self.columns, spacing: 2) {
                                ForEach(stubs) { stub in
                                    ThumbCell(
                                        stub: stub,
                                        store: session.thumbs,
                                        fileURL: session.root.appending(path: stub.relPath),
                                        isInspected: session.timeline.inspectedID == stub.id,
                                        onInspect: { session.timeline.inspectedID = stub.id },
                                        onOpen: { session.timeline.openViewer(stubID: stub.id, in: stubs) }
                                    )
                                }
                            }
                            .scrollTargetLayout()
                        }
                        .onScrollTargetVisibilityChange(idType: Int64.self, threshold: 0.3) { ids in
                            session.timeline.visibleIDs = Set(ids)
                        }
                        .modifier(GridKeyNavigation(
                            session: session,
                            items: stubs,
                            columns: estimatedGridColumns(for: geometry.size.width),
                            selectLastWhenEmpty: false,
                            scrollTo: { proxy.scrollTo($0) }
                        ))
                        .onChange(of: session.timeline.anchorRestoreToken) {
                            guard let anchor = session.timeline.consumePendingAnchor() else { return }
                            guard !session.timeline.visibleIDs.contains(anchor) else { return }
                            Task { @MainActor in
                                await Task.yield()
                                proxy.scrollTo(anchor, anchor: UnitPoint(x: 0.5, y: 0.25))
                            }
                        }
                    }
                }
            }
        }
        .task(id: placeID) {
            let db = session.db
            let id = placeID
            stubs = await Task.detached(priority: .userInitiated) {
                (try? db.stubs(forPlaceID: id)) ?? []
            }.value
        }
    }
}
