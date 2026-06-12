import SwiftUI
import ImageIndexCore

struct LibraryView: View {
    let session: LibrarySession

    enum SidebarItem: Hashable {
        case photos
        case person(Int64)
        case place(Int64)
    }

    @State private var selection: SidebarItem? = .photos
    @State private var showInspector = false

    private var groupingBinding: Binding<TimelineGrouping> {
        Binding(
            get: { session.timeline.zoom.grouping },
            set: { grouping in
                withAnimation(.snappy(duration: 0.25)) {
                    session.timeline.setGrouping(grouping)
                }
            }
        )
    }


    var body: some View {
        @Bindable var searchModel = session.searchModel
        NavigationSplitView {
            VStack(spacing: 0) {
                List(selection: $selection) {
                    Section("Library") {
                        Label("Photos", systemImage: "photo.on.rectangle.angled")
                            .tag(SidebarItem.photos)
                    }
                    if !session.people.summaries.isEmpty {
                        Section("People") {
                            ForEach(session.people.summaries.prefix(15)) { cluster in
                                HStack(spacing: 8) {
                                    FaceAvatar(summary: cluster, store: session.thumbs)
                                    Text(cluster.personName ?? "Unnamed")
                                        .italic(cluster.personName == nil)
                                        .foregroundStyle(cluster.personName == nil ? .secondary : .primary)
                                    Spacer()
                                    Text(cluster.photoCount.formatted())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .tag(SidebarItem.person(cluster.id))
                            }
                        }
                    }
                    if !session.places.summaries.isEmpty {
                        Section("Places") {
                            ForEach(session.places.summaries.prefix(15)) { place in
                                Label {
                                    HStack {
                                        VStack(alignment: .leading, spacing: 1) {
                                            Text(place.name)
                                            if !place.detail.isEmpty {
                                                Text(place.detail)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                        Spacer()
                                        Text(place.count.formatted())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                } icon: {
                                    Image(systemName: "mappin.and.ellipse")
                                }
                                .tag(SidebarItem.place(place.id))
                            }
                        }
                    }
                }
                if let note = session.modelNote {
                    Label(note, systemImage: "sparkles")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 4)
                }
                IndexProgressView(progress: session.progress)
                    .padding(10)
            }
            .navigationSplitViewColumnWidth(min: 200, ideal: 230)
        } detail: {
            // Layered, not swapped: the timeline stays mounted under search
            // results (clearing search is instant), and the inspector floats
            // over the grid instead of pushing it (no relayout at all).
            ZStack(alignment: .trailing) {
                Group {
                    if case .place(let placeID) = selection {
                        PlaceGridView(session: session, placeID: placeID)
                    } else if case .person(let clusterID) = selection {
                        PersonGridView(session: session, clusterID: clusterID)
                    } else {
                        TimelineGridView(session: session)
                    }
                }
                if let results = session.searchModel.results {
                    SearchResultsView(session: session, results: results)
                        .background(Color(nsColor: .windowBackgroundColor))
                }
                if showInspector, session.timeline.viewerIndex == nil {
                    InspectorView(session: session)
                        .frame(width: 300)
                        .frame(maxHeight: .infinity)
                        .background(.regularMaterial)
                        .overlay(alignment: .leading) { Divider() }
                        .transition(.move(edge: .trailing))
                }
            }
        }
        .searchable(text: $searchModel.query, placement: .toolbar, prompt: "Search photos — try “blue sky”")
        .navigationTitle(session.root.lastPathComponent)
        .toolbar {
            ToolbarItemGroup {
                Picker("Group by", selection: groupingBinding) {
                    Text("Days").tag(TimelineGrouping.day)
                    Text("Weeks").tag(TimelineGrouping.week)
                    Text("Months").tag(TimelineGrouping.month)
                }
                .pickerStyle(.segmented)

                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        session.timeline.zoomStep(-1)
                    }
                } label: {
                    Label("Zoom In", systemImage: "plus.magnifyingglass")
                }
                .keyboardShortcut("+", modifiers: .command)

                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        session.timeline.zoomStep(1)
                    }
                } label: {
                    Label("Zoom Out", systemImage: "minus.magnifyingglass")
                }
                .keyboardShortcut("-", modifiers: .command)

                Button {
                    withAnimation(.snappy(duration: 0.25)) {
                        showInspector.toggle()
                    }
                } label: {
                    Label("Info", systemImage: "info.circle")
                }
                .keyboardShortcut("i", modifiers: .command)

                Button {
                    session.rescan()
                } label: {
                    Label("Rescan", systemImage: "arrow.clockwise")
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(![.done, .failed, .idle].contains(session.progress.phase))
            }
        }
        .overlay {
            if session.timeline.viewerIndex != nil {
                ViewerOverlay(session: session, showInspector: $showInspector)
            }
        }
    }
}
