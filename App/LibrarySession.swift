import Foundation
import AVFoundation
import SwiftUI
import ImageIndexCore

/// Everything that lives for the duration of one opened library:
/// database, thumbnail cache, indexer, and the timeline view model.
///
/// Two flavors, one machinery (the adapter split lives here):
/// - `.local` — a folder or drive on this Mac: full indexing pipeline,
///   plus optional push-to-cloud via `syncToCloud`.
/// - `.cloud` — a library some machine pushed to the drive backend: the
///   downloaded `index.db` is browsed read-only with the exact same
///   timeline/search/people/places models, thumbnails stream in lazily.
@MainActor
@Observable
final class LibrarySession {
    enum Source {
        case local
        case cloud(RemoteLibrary)
    }

    let source: Source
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
    var syncProgress = CloudSyncEngine.Progress()
    var importProgress = DropImportProgress()

    /// True for "direct" cloud folders — a local-flavored session whose
    /// root is app-managed rather than a user-picked folder.
    var isManagedCloudFolder = false
    /// When set, drops pushed into this library sync to the drive on their
    /// own once indexing settles (direct cloud folders).
    var autoSyncClient: CloudClient?

    private var started = false
    private var indexTask: Task<Void, Never>?
    private var progressTask: Task<Void, Never>?
    private var syncTask: Task<Void, Never>?
    private var syncProgressTask: Task<Void, Never>?
    private var importTask: Task<Void, Never>?
    private var importProgressTask: Task<Void, Never>?
    private let holdsSecurityScope: Bool

    var displayName: String {
        switch source {
        case .local: root.lastPathComponent
        case .cloud(let library): library.displayName
        }
    }

    init(root: URL) throws {
        self.source = .local
        self.root = root
        self.holdsSecurityScope = true
        self.db = try LibraryDatabase.open(at: root)
        self.rootID = try db.ensureRoot(pathHint: root.path)
        self.thumbs = ThumbnailStore(root: root, thumbsDir: db.thumbsDirectory)
        self.indexer = Indexer(db: db, root: root, rootID: rootID)
        self.modelStore = try? ModelStore()
    }

    /// `cacheDir` is a materialized cloud cache (CloudLibraryStore) that
    /// already holds `.imageindex/index.db`; no security scope, no indexing.
    init(
        cloudLibrary: RemoteLibrary, cacheDir: URL,
        thumbSource: CloudThumbnailSource, originalSource: RemoteOriginalSource
    ) throws {
        self.source = .cloud(cloudLibrary)
        self.root = cacheDir
        self.holdsSecurityScope = false
        self.db = try LibraryDatabase.open(at: cacheDir)
        self.rootID = try db.ensureRoot(pathHint: cacheDir.path)
        self.thumbs = ThumbnailStore(root: cacheDir, thumbsDir: db.thumbsDirectory, remote: thumbSource)
        self.indexer = Indexer(db: db, root: cacheDir, rootID: rootID)
        self.modelStore = try? ModelStore()
        self.originalSource = originalSource
    }

    private var originalSource: RemoteOriginalSource?

    /// Where the viewer should decode this photo from: the local file, or
    /// in cloud sessions a one-time download and decrypt into the cache.
    func viewerPhotoURL(for stub: AssetStub) async -> URL? {
        if let originalSource {
            return await originalSource.materialize(assetID: stub.id, relPath: stub.relPath, into: root)
        }
        let local = root.appending(path: stub.relPath)
        return FileManager.default.fileExists(atPath: local.path) ? local : nil
    }

    /// Cloud videos are encrypted, so they play through a loader that
    /// fetches and decrypts only the byte ranges the player asks for.
    func viewerVideoItem(for stub: AssetStub) async -> AVPlayerItem? {
        guard let originalSource else {
            let local = root.appending(path: stub.relPath)
            return FileManager.default.fileExists(atPath: local.path) ? AVPlayerItem(url: local) : nil
        }
        guard let reader = await originalSource.rangeReader(forAssetID: stub.id) else { return nil }
        let loader = EncryptedVideoLoader(reader: reader, fileExtension: (stub.relPath as NSString).pathExtension)
        videoLoader = loader
        return AVPlayerItem(asset: loader.asset)
    }

    /// The resource loader only holds its delegate weakly.
    private var videoLoader: EncryptedVideoLoader?

    func start() {
        guard !started else { return }
        started = true

        timeline.scheduleReload(db: db, delay: .zero)
        places.scheduleReload(db: db, delay: .zero)

        if case .cloud = source {
            startCloudBrowse()
            return
        }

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

    /// Cloud browse never indexes or geocodes — the downloaded database is
    /// someone else's finished work. Only the text encoder is needed, so
    /// semantic search runs against the embeddings that came with it.
    private func startCloudBrowse() {
        people.scheduleReload(db: db)
        guard let store = modelStore else { return }
        indexTask = Task {
            do {
                try await store.ensureModels { note in
                    Task { @MainActor [weak self] in self?.modelNote = note }
                }
                searchModel.attach(engine: SearchEngine(db: db, store: store), db: db)
                modelNote = nil
            } catch {
                modelNote = "Search unavailable: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Cloud push

    var isSyncing: Bool {
        switch syncProgress.phase {
        case .idle, .done, .failed: false
        default: true
        }
    }

    /// Push this local library's thumbnails + index snapshot + manifest to
    /// the signed-in cloud drive. A fresh engine per run reloads the ledger
    /// from disk, so repeat pushes only upload what changed.
    var hasUnencryptedCloudCopy: Bool {
        CloudSyncState.hasUnencryptedCopy(indexDirectory: db.indexDirectory)
    }

    func syncToCloud(client: CloudClient, replacingUnencryptedCopy: Bool = false) {
        guard case .local = source, !isSyncing else { return }
        let engine = CloudSyncEngine(
            client: client, db: db, root: root, rootID: rootID,
            libraryName: root.lastPathComponent
        )
        syncProgressTask?.cancel()
        syncProgressTask = Task { [weak self] in
            for await p in await engine.progressUpdates() {
                guard let self else { return }
                self.syncProgress = p
            }
        }
        syncTask = Task {
            try? await engine.sync(replacingUnencryptedCopy: replacingUnencryptedCopy)
        }
    }

    // MARK: Drag-and-drop import

    var isImporting: Bool {
        switch importProgress.phase {
        case .idle, .done, .failed: false
        default: true
        }
    }

    /// Drop into a local library: copy (⌥: move) the dropped files and
    /// folders into the library root, then index whatever arrived.
    func importDropped(_ urls: [URL], move: Bool) {
        guard case .local = source, !isImporting, !urls.isEmpty else { return }
        let engine = LocalImportEngine()
        watchImportProgress { await engine.progressUpdates() }
        let root = self.root
        importTask = Task { [weak self] in
            let scoped = urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
            defer {
                for (url, accessing) in scoped where accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let result = await engine.run(items: urls, into: root, move: move)
            guard let self, !Task.isCancelled, result.filesDone > 0 else { return }
            await self.indexAfterImport()
        }
    }

    /// Drop into a cloud library: upload straight to this library's
    /// user-visible drive folder. The timeline here shows the new files
    /// only after the machine that owns the library re-indexes and syncs.
    func uploadDropped(_ urls: [URL], client: CloudClient) {
        guard case .cloud(let library) = source, !isImporting, !urls.isEmpty else { return }
        let engine = CloudDropUploadEngine(client: client, library: library)
        watchImportProgress { await engine.progressUpdates() }
        importTask = Task {
            let scoped = urls.map { ($0, $0.startAccessingSecurityScopedResource()) }
            defer {
                for (url, accessing) in scoped where accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            await engine.run(items: urls)
        }
    }

    private func watchImportProgress(_ makeStream: @escaping @Sendable () async -> AsyncStream<DropImportProgress>) {
        importProgressTask?.cancel()
        importProgressTask = Task { [weak self] in
            for await p in await makeStream() {
                guard let self else { return }
                self.importProgress = p
            }
        }
    }

    /// Freshly imported files should get metadata/thumbs/embeddings without
    /// a manual Rescan click; if a round is already running it may have
    /// walked past the new files, so wait it out and run again. Direct
    /// cloud folders then push the result to the drive unprompted.
    private func indexAfterImport() async {
        while await indexer.isRunning {
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .seconds(1))
        }
        try? await indexer.run()
        if !Task.isCancelled, let client = autoSyncClient {
            syncToCloud(client: client)
        }
    }

    /// Manual re-verification (e.g. after the SSD came back from a phone).
    /// The merkle walk makes this cheap: unchanged folders are skipped.
    func rescan() {
        guard case .local = source else { return }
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
        syncTask?.cancel()
        syncProgressTask?.cancel()
        importTask?.cancel()
        importProgressTask?.cancel()
        if holdsSecurityScope {
            root.stopAccessingSecurityScopedResource()
        }
    }
}
