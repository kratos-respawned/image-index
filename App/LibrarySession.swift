import Foundation
import SwiftUI
import ImageIndexCore

/// Everything that lives for the duration of one opened library:
/// database, thumbnail cache, indexer, and the timeline view model.
@MainActor
@Observable
final class LibrarySession {
    let root: URL
    let db: LibraryDatabase
    let thumbs: ThumbnailStore
    let indexer: Indexer
    let rootID: Int64
    let timeline = TimelineModel()
    let searchModel = SearchModel()
    let places = PlacesModel()
    let people = PeopleModel()
    private let modelStore: ModelStore?
    private let faceStore = FaceModelStore()

    var progress = Indexer.Progress()
    var modelNote: String?

    private var started = false
    private var indexTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?

    init(root: URL) throws {
        self.root = root
        self.db = try LibraryDatabase.open(at: root)
        self.rootID = try db.ensureRoot(pathHint: root.path)
        self.thumbs = ThumbnailStore(root: root, thumbsDir: db.thumbsDirectory)
        self.indexer = Indexer(db: db, root: root, rootID: rootID)
        self.modelStore = try? ModelStore()
    }

    func start() {
        guard !started else { return }
        started = true

        timeline.scheduleReload(db: db, delay: .zero)
        places.scheduleReload(db: db, delay: .zero)

        let indexer = self.indexer
        indexTask = Task {
            // Models first (download is one-time, sha256-pinned), so the
            // embedding pass can run as part of this indexing round. If they
            // can't be prepared (offline), indexing still proceeds and the
            // embedding pass resumes on a later launch.
            if let store = modelStore {
                do {
                    try await store.ensureModels { note in
                        Task { @MainActor [weak self] in self?.modelNote = note }
                    }
                    let encoder = try await store.loadImageEncoder()
                    await indexer.setEmbedder(encoder)
                    searchModel.attach(engine: SearchEngine(db: db, store: store), db: db)
                    modelNote = nil
                } catch {
                    modelNote = "Search unavailable: \(error.localizedDescription)"
                }
            }
            // People needs the locally-generated face model (see
            // tools/convert_sface_model.py); without it the pass waits.
            if faceStore.isAvailable, let faceEncoder = try? await faceStore.loadEncoder() {
                await indexer.setFaceEncoder(faceEncoder)
            } else {
                modelNote = modelNote ?? "People disabled — run tools/convert_sface_model.py once"
            }
            await indexer.setOptions(.saved())
            try? await indexer.run()

            // After indexing settles, upgrade offline place names via Apple's
            // geocoder — rate-limited, capped per session, resumes next launch.
            guard !Task.isCancelled else { return }
            let db = self.db
            let refiner = PlaceRefiner(db: db)
            await refiner.refine(maxPlaces: 300) { [weak self] in
                Task { @MainActor in self?.places.scheduleReload(db: db, delay: .seconds(5)) }
            }
            places.scheduleReload(db: db, delay: .zero)
        }
        progressTask = Task { [weak self] in
            guard let stream = await self?.indexer.progressUpdates() else { return }
            for await p in stream {
                guard let self else { return }
                self.progress = p
                self.timeline.scheduleReload(db: self.db)
                if p.phase == .geocoding || p.phase == .done {
                    self.places.scheduleReload(db: self.db)
                }
                if p.phase == .faces || p.phase == .done {
                    self.people.scheduleReload(db: self.db)
                }
            }
        }
    }

    /// Manual re-verification (e.g. after the SSD came back from a phone).
    /// The merkle walk makes this cheap: unchanged folders are skipped.
    func rescan() {
        Task { [weak self] in
            guard let self else { return }
            guard await !self.indexer.isRunning else { return }
            try? await self.indexer.run()
        }
    }

    func apply(_ options: IndexOptions) {
        Task { [weak self] in
            await self?.indexer.setOptions(options)
            self?.rescan()
        }
    }

    func shutdown() {
        indexTask?.cancel()
        progressTask?.cancel()
        root.stopAccessingSecurityScopedResource()
    }
}
