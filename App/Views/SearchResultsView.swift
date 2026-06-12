import SwiftUI
import ImageIndexCore

struct SearchResultsView: View {
    let session: LibrarySession
    let results: [SearchModel.Result]

    private static let columns = [GridItem(.adaptive(minimum: 160, maximum: 256), spacing: 2)]

    var body: some View {
        Group {
            if results.isEmpty {
                if session.searchModel.available {
                    ContentUnavailableView.search(text: session.searchModel.query)
                } else {
                    ContentUnavailableView {
                        Label("Search is getting ready", systemImage: "sparkles")
                    } description: {
                        Text("The on-device search models are still being prepared. Try again in a moment.")
                    }
                }
            } else {
                let stubs = results.map(\.stub)
                GeometryReader { geometry in
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: Self.columns, spacing: 2) {
                                ForEach(results) { result in
                                    ThumbCell(
                                        stub: result.stub,
                                        store: session.thumbs,
                                        fileURL: session.root.appending(path: result.stub.relPath),
                                        isInspected: session.timeline.inspectedID == result.stub.id,
                                        onInspect: { session.timeline.inspectedID = result.stub.id },
                                        onOpen: { session.timeline.openViewer(stubID: result.stub.id, in: stubs) }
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
        .overlay(alignment: .topTrailing) {
            if session.searchModel.searching {
                ProgressView()
                    .controlSize(.small)
                    .padding(8)
            }
        }
    }
}
