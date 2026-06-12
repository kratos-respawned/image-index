import SwiftUI
import ImageIndexCore

struct PersonGridView: View {
    let session: LibrarySession
    let clusterID: Int64

    @State private var stubs: [AssetStub] = []
    @State private var nameDraft = ""

    private static let columns = [GridItem(.adaptive(minimum: 160, maximum: 256), spacing: 2)]

    private var summary: ClusterSummary? {
        session.people.summaries.first { $0.id == clusterID }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(12)
            Divider()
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
        .task(id: clusterID) {
            nameDraft = summary?.personName ?? ""
            let db = session.db
            let id = clusterID
            stubs = await Task.detached(priority: .userInitiated) {
                (try? db.stubs(forClusterID: id)) ?? []
            }.value
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if let summary {
                FaceAvatar(summary: summary, store: session.thumbs, diameter: 44)
            }
            VStack(alignment: .leading, spacing: 2) {
                TextField("Add a name", text: $nameDraft)
                    .textFieldStyle(.plain)
                    .font(.title3.bold())
                    .onSubmit { commitName() }
                Text("\(stubs.count.formatted()) photos · \(summary?.faceCount.formatted() ?? "0") faces")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu {
                ForEach(session.people.summaries.filter { $0.id != clusterID }) { other in
                    Button(other.personName ?? "Unnamed (\(other.faceCount) faces)") {
                        merge(into: other.id)
                    }
                }
            } label: {
                Label("Merge into…", systemImage: "person.2.badge.plus")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }

    private func commitName() {
        let name = nameDraft
        let db = session.db
        let id = clusterID
        Task {
            await Task.detached(priority: .userInitiated) {
                try? db.assignPersonName(clusterID: id, name: name)
            }.value
            session.people.scheduleReload(db: db, delay: .zero)
        }
    }

    /// This cluster's faces move into the chosen one.
    private func merge(into targetID: Int64) {
        let db = session.db
        let id = clusterID
        Task {
            await Task.detached(priority: .userInitiated) {
                try? db.mergeClusters(id, into: targetID)
            }.value
            session.people.scheduleReload(db: db, delay: .zero)
        }
    }
}
