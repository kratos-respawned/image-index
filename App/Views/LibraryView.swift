import SwiftUI
import AppKit
import ImageIndexCore

struct LibraryView: View {
    let session: LibrarySession
    @Environment(AppModel.self) private var model

    enum SidebarItem: Hashable {
        case photos
        case person(Int64)
        case place(Int64)
    }

    @State private var selection: SidebarItem? = .photos
    @State private var showInspector = false
    @State private var dropTargeted = false
    @State private var confirmingUnencryptedReplace = false

    private var isCloudSession: Bool {
        if case .cloud = session.source { return true }
        return false
    }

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
                SyncStatusView(progress: session.syncProgress)
                ImportStatusView(progress: session.importProgress, isCloud: isCloudSession)
                if case .cloud = session.source {
                    Label("Cloud library", systemImage: "icloud")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                } else {
                    if session.isManagedCloudFolder {
                        Label("Direct cloud folder — synced from this Mac", systemImage: "icloud")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.bottom, 4)
                    }
                    IndexProgressView(progress: session.progress)
                        .padding(10)
                }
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
        .navigationTitle(session.displayName)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    model.closeLibrary()
                } label: {
                    Label("Home", systemImage: "house")
                }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .help("Close this library and go back to the Welcome screen")
            }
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

                switch session.source {
                case .local:
                    Button {
                        session.rescan()
                    } label: {
                        Label("Rescan", systemImage: "arrow.clockwise")
                    }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(![.done, .failed, .idle].contains(session.progress.phase))

                    Button {
                        if session.hasUnencryptedCloudCopy {
                            confirmingUnencryptedReplace = true
                        } else if model.cloud.isReady, let client = model.cloud.client {
                            session.syncToCloud(client: client)
                        }
                    } label: {
                        Label("Sync to Cloud", systemImage: "icloud.and.arrow.up")
                    }
                    .disabled(!model.cloud.isReady || session.isSyncing)
                    .help(model.cloud.isReady
                          ? "Encrypt and upload this library's index and thumbnails to your cloud drive"
                          : "Sign in and enter your recovery key (Welcome screen or Settings) to sync this library")
                    .confirmationDialog("Replace the unencrypted cloud copy?", isPresented: $confirmingUnencryptedReplace) {
                        Button("Delete and Upload Encrypted", role: .destructive) {
                            if model.cloud.isReady, let client = model.cloud.client {
                                session.syncToCloud(client: client, replacingUnencryptedCopy: true)
                            }
                        }
                    } message: {
                        Text("This library was uploaded without encryption. Continuing deletes the unencrypted files this Mac uploaded, removes folders that leaves empty, and uploads the library again encrypted. Other files in those cloud folders are kept, still unencrypted. The originals stay on this Mac.")
                    }

                case .cloud:
                    Button {
                        model.refreshCloudLibrary()
                    } label: {
                        Label("Refresh from Cloud", systemImage: "arrow.triangle.2.circlepath.icloud")
                    }
                    .disabled(model.openingCloudLibrary)
                    .help("Fetch the latest index snapshot if this library changed")
                }
            }
        }
        .overlay {
            if session.timeline.viewerIndex != nil {
                ViewerOverlay(session: session, showInspector: $showInspector)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            handleDrop(urls)
        } isTargeted: { targeted in
            withAnimation(.snappy(duration: 0.15)) {
                dropTargeted = targeted
            }
        }
        .overlay {
            if dropTargeted {
                DropTargetOverlay(session: session)
                    .transition(.opacity)
            }
        }
    }

    /// Finder drops only: copy/move into a local library, upload to the
    /// drive for a cloud one. ⌥ at drop time turns the local copy into a
    /// move, matching the overlay's hint.
    private func handleDrop(_ urls: [URL]) -> Bool {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty, !session.isImporting else { return false }
        switch session.source {
        case .local:
            session.importDropped(fileURLs, move: NSEvent.modifierFlags.contains(.option))
        case .cloud:
            guard let client = model.cloud.client, model.cloud.isReady else {
                model.lastError = "Sign in to your cloud drive and enter your recovery key (Settings) to upload dropped files."
                return false
            }
            session.uploadDropped(fileURLs, client: client)
        }
        return true
    }
}
