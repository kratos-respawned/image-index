import SwiftUI
import ImageIndexCore

struct TimelineGridView: View {
    let session: LibrarySession

    /// Live cell size while pinching — drives the REAL layout, so cards slide
    /// and resize into their new positions instead of the viewport scaling as
    /// a bitmap and jumping at commit. `nil` = derive from the zoom ladder.
    @State private var pinchCellSize: CGFloat?

    /// Width quantized to 64px buckets: when the inspector slides in/out the
    /// width animates through dozens of values per second, and relayouting a
    /// huge grid each frame is the lag — buckets cut that to a few reflows.
    @State private var layoutWidth: CGFloat = 1024

    var body: some View {
        if session.timeline.sections.isEmpty {
            emptyState
        } else {
            ScrollViewReader { proxy in
                    let width = layoutWidth
                    let cellSize = pinchCellSize
                        ?? Self.cellSize(forColumns: session.timeline.zoom.columns, width: width)

                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: cellSize, maximum: cellSize * 1.6), spacing: 2)],
                            spacing: 2,
                            pinnedViews: [.sectionHeaders]
                        ) {
                            ForEach(session.timeline.sections) { section in
                                Section {
                                    ForEach(section.items) { stub in
                                        ThumbCell(
                                            stub: stub,
                                            store: session.thumbs,
                                            fileURL: session.root.appending(path: stub.relPath),
                                            isInspected: session.timeline.inspectedID == stub.id,
                                            onInspect: { session.timeline.inspectedID = stub.id },
                                            onOpen: { session.timeline.openViewer(stubID: stub.id) }
                                        )
                                    }
                                } header: {
                                    DayHeaderView(title: section.title, count: section.items.count)
                                }
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .defaultScrollAnchor(.bottom)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { newWidth in
                        let bucketed = max(256, (newWidth / 64).rounded() * 64)
                        if bucketed != layoutWidth { layoutWidth = bucketed }
                    }
                    .onScrollTargetVisibilityChange(idType: Int64.self, threshold: 0.3) { visibleIDs in
                        session.timeline.scrollAnchorID = visibleIDs.first
                        session.timeline.visibleIDs = Set(visibleIDs)
                    }
                    .modifier(GridKeyNavigation(
                        session: session,
                        items: session.timeline.flat,
                        columns: session.timeline.zoom.columns,
                        selectLastWhenEmpty: true,
                        scrollTo: { proxy.scrollTo($0) }
                    ))
                    .simultaneousGesture(magnifyGesture(width: width))
                    .onChange(of: session.timeline.anchorRestoreToken) {
                        guard let anchorID = session.timeline.consumePendingAnchor() else { return }
                        // Already on screen → leave the scroll position alone.
                        guard !session.timeline.visibleIDs.contains(anchorID) else { return }
                        Task { @MainActor in
                            await Task.yield()
                            // ~25% from the top keeps it clear of pinned headers.
                            proxy.scrollTo(anchorID, anchor: UnitPoint(x: 0.5, y: 0.25))
                        }
                    }
            }
        }
    }

    static func cellSize(forColumns columns: Int, width: CGFloat) -> CGFloat {
        let count = CGFloat(max(columns, 1))
        return max(40, (width - 2 * (count - 1)) / count)
    }

    /// Pinch drives layout directly: cells reflow every frame following the
    /// fingers, and on release the size settles (animated) onto the nearest
    /// ladder level — or back where it started if nothing was crossed.
    private func magnifyGesture(width: CGFloat) -> some Gesture {
        MagnifyGesture()
            .onChanged { value in
                // Guard the non-finite trap class (log/Int of 0 or inf).
                let magnification = Double(value.magnification)
                guard magnification.isFinite, magnification > 0.01 else { return }
                let base = Self.cellSize(forColumns: session.timeline.zoom.columns, width: width)
                let damped = pow(min(max(magnification, 0.3), 3.0), 0.85)
                let smallest = Self.cellSize(forColumns: TimelineModel.zoomLadder.last!.columns, width: width) * 0.8
                let largest = Self.cellSize(forColumns: TimelineModel.zoomLadder.first!.columns, width: width) * 1.15
                pinchCellSize = min(max(base * CGFloat(damped), smallest), largest)
            }
            .onEnded { _ in
                guard let liveSize = pinchCellSize else { return }
                var bestIndex = session.timeline.zoomIndex
                var bestDiff = CGFloat.greatestFiniteMagnitude
                for (index, level) in TimelineModel.zoomLadder.enumerated() {
                    let diff = abs(Self.cellSize(forColumns: level.columns, width: width) - liveSize)
                    if diff < bestDiff {
                        bestDiff = diff
                        bestIndex = index
                    }
                }
                withAnimation(.snappy(duration: 0.3)) {
                    session.timeline.setZoom(index: bestIndex)
                    pinchCellSize = nil
                }
            }
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label(
                session.progress.phase == .discovering ? "Scanning…" : "No photos yet",
                systemImage: "photo.on.rectangle.angled"
            )
        } description: {
            Text(
                session.progress.phase == .discovering
                    ? "Found \(session.progress.discovered.formatted()) files so far."
                    : "Photos will appear here as soon as the scan finds them."
            )
        }
    }
}

struct DayHeaderView: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.headline)
            Text(count.formatted())
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.regularMaterial)
    }
}