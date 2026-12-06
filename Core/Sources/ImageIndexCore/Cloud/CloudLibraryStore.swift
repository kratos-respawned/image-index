import Foundation

/// A library some machine has pushed to the cloud drive: its folder plus
/// the manifest describing the uploaded snapshot.
public struct RemoteLibrary: Sendable, Identifiable, Hashable {
    public var folderPath: String
    public var manifest: SyncManifest

    public var id: String { manifest.libraryID }
    public var displayName: String { manifest.name }
}

/// Read side of the sync: discovers libraries under `imageindex/` and
/// materializes them into a local cache the normal LibrarySession machinery
/// can open — `<cache>/<libraryID>/.imageindex/index.db`, thumbnails filled
/// in lazily by `CloudThumbnailSource` as the UI asks for them.
///
/// The merkle handshake lives in `materialize`: the cached manifest's
/// `indexDBHash` is compared against the remote manifest, and the database
/// is only re-downloaded when they differ.
public actor CloudLibraryStore {
    private let client: CloudClient
    private let cacheRoot: URL

    public init(client: CloudClient, cacheRoot: URL) {
        self.client = client
        self.cacheRoot = cacheRoot
    }

    public static func defaultCacheRoot() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        return base.appending(path: "ImageIndex/cloud", directoryHint: .isDirectory)
    }

    // MARK: Discovery

    public func remoteLibraries() async throws -> [RemoteLibrary] {
        let listing: FileListing
        do {
            listing = try await client.list(path: SyncManifest.remoteRootFolder)
        } catch let error as CloudError where error.isNotFound {
            return []
        }
        var libraries: [RemoteLibrary] = []
        for folder in listing.items where folder.isFolder {
            if let manifest = try? await fetchManifest(inFolder: folder.path) {
                libraries.append(RemoteLibrary(folderPath: folder.path, manifest: manifest))
            }
        }
        return libraries.sorted { $0.displayName.localizedCompare($1.displayName) == .orderedAscending }
    }

    private func fetchManifest(inFolder path: String) async throws -> SyncManifest {
        let listing = try await client.list(path: path)
        guard let entry = listing.items.first(where: { $0.name == SyncManifest.fileName }) else {
            throw CloudError.invalidResponse("no \(SyncManifest.fileName) in \(path)")
        }
        let manifest = try JSONDecoder().decode(SyncManifest.self, from: try await client.data(forID: entry.id))
        guard manifest.filesFolder?.hasPrefix(".") != true else {
            throw CloudError.invalidResponse("library files folder “\(manifest.filesFolder ?? "")” is in the hidden namespace")
        }
        return manifest
    }

    // MARK: Materialize (merkle-gated download)

    /// Returns a directory that `LibraryDatabase.open(at:)` accepts as a
    /// library root, downloading the remote `index.db` only when the cached
    /// copy's hash no longer matches the remote manifest.
    public func materialize(
        _ library: RemoteLibrary,
        onStatus: (@Sendable (String) -> Void)? = nil
    ) async throws -> URL {
        let libraryID = library.manifest.libraryID
        guard !libraryID.contains("/"), let libDir = location(of: libraryID, inside: cacheRoot)
        else { throw CloudError.invalidResponse("library ID “\(libraryID)” is not a plain folder name") }
        let indexDir = libDir.appending(path: LibraryDatabase.indexDirectoryName, directoryHint: .isDirectory)
        let dbURL = indexDir.appending(path: SyncManifest.indexFileName)
        let cachedManifestURL = libDir.appending(path: SyncManifest.fileName)
        let fm = FileManager.default
        try fm.createDirectory(at: indexDir, withIntermediateDirectories: true)

        if fm.fileExists(atPath: dbURL.path),
           let cachedData = try? Data(contentsOf: cachedManifestURL),
           let cached = try? JSONDecoder().decode(SyncManifest.self, from: cachedData),
           cached.indexDBHash == library.manifest.indexDBHash {
            return libDir
        }

        onStatus?("Fetching library index…")
        let listing = try await client.list(path: library.folderPath)
        guard let entry = listing.items.first(where: { $0.name == SyncManifest.indexFileName }) else {
            throw CloudError.invalidResponse("library has no \(SyncManifest.indexFileName)")
        }
        let downloaded = fm.temporaryDirectory.appending(path: "imageindex-index-\(UUID().uuidString).db")
        defer { try? fm.removeItem(at: downloaded) }
        try await client.download(id: entry.id, expectedKey: nil, to: downloaded)

        guard try SyncManifest.sha256(ofFileAt: downloaded) == library.manifest.indexDBHash else {
            throw CloudError.invalidResponse("index.db hash mismatch — sync in progress? try again")
        }

        // Replace the database and any stale WAL/SHM leftovers atomically
        // enough for our single-user cache.
        for suffix in ["", "-wal", "-shm"] {
            try? fm.removeItem(at: indexDir.appending(path: SyncManifest.indexFileName + suffix))
        }
        try fm.moveItem(at: downloaded, to: dbURL)
        try JSONEncoder().encode(library.manifest).write(to: cachedManifestURL, options: .atomic)
        onStatus?("Library ready")
        return libDir
    }

    public func thumbnailSource(for library: RemoteLibrary) -> CloudThumbnailSource {
        CloudThumbnailSource(
            client: client,
            libraryFolder: library.folderPath,
            knownIDs: library.manifest.thumbs ?? [:]
        )
    }

    public func originalSource(for library: RemoteLibrary) -> RemoteOriginalSource {
        RemoteOriginalSource(client: client, refs: library.manifest.originals ?? [:])
    }
}

/// `relativePath` under `root`, or nil when it resolves outside it: paths
/// come from the server and a downloaded database, so they are untrusted.
func location(of relativePath: String, inside root: URL) -> URL? {
    let rootPath = root.standardizedFileURL.path
    let target = root.appending(path: relativePath).standardizedFileURL
    return target.path.hasPrefix(rootPath.hasSuffix("/") ? rootPath : rootPath + "/") ? target : nil
}

/// Fetches missing thumbnails from the cloud drive on demand. The manifest
/// already maps asset IDs to remote object IDs, so the common case is one
/// presign + one download per image; shard-folder listings are only a
/// fallback for manifests that predate the map. ThumbnailStore persists
/// the bytes locally, so each thumb is fetched at most once.
public actor CloudThumbnailSource: RemoteThumbnailSource {
    private let client: CloudClient
    private let libraryFolder: String
    private let knownIDs: [String: Int64]
    private var shardListings: [String: [String: Int64]] = [:]

    public init(client: CloudClient, libraryFolder: String, knownIDs: [String: Int64] = [:]) {
        self.client = client
        self.libraryFolder = libraryFolder
        self.knownIDs = knownIDs
    }

    public func thumbnailData(assetID: Int64) async -> Data? {
        guard let remoteID = await remoteID(for: assetID) else { return nil }
        return try? await client.data(forID: remoteID)
    }

    private func remoteID(for assetID: Int64) async -> Int64? {
        if let known = knownIDs["\(assetID)"] { return known }
        let shard = String(format: "%02x", assetID % 256)
        if shardListings[shard] == nil {
            let path = "\(libraryFolder)/thumbs/\(shard)"
            let items = (try? await client.list(path: path))?.items ?? []
            shardListings[shard] = Dictionary(
                items.map { ($0.name, $0.id) },
                uniquingKeysWith: { first, _ in first }
            )
        }
        return shardListings[shard]?["\(assetID).heic"]
    }
}

/// Anything that can produce thumbnail bytes for an asset that has no local
/// original — the hook ThumbnailStore uses in cloud-browse sessions.
public protocol RemoteThumbnailSource: Sendable {
    func thumbnailData(assetID: Int64) async -> Data?
}

/// Full-resolution originals for cloud-browse sessions, resolved through
/// the manifest's assetID → drive-file map. Photos are downloaded and
/// decrypted once into the cache at their library-relative path, so every
/// existing decode path works untouched; videos are read by range while
/// they play.
public actor RemoteOriginalSource {
    private let client: CloudClient
    private let refs: [String: RemoteObjectRef]
    private var inFlight: [Int64: Task<URL?, Never>] = [:]

    public init(client: CloudClient, refs: [String: RemoteObjectRef]) {
        self.client = client
        self.refs = refs
    }

    /// Whether this library was synced with originals at all.
    public var hasOriginals: Bool { !refs.isEmpty }

    public func rangeReader(forAssetID assetID: Int64) -> EncryptedRangeReader? {
        guard let ref = refs["\(assetID)"] else { return nil }
        return EncryptedRangeReader(client: client, id: ref.id, expectedKey: ref.key)
    }

    /// Download-once materialization into `<root>/<relPath>`. Concurrent
    /// requests for the same asset share one download.
    public func materialize(assetID: Int64, relPath: String, into root: URL) async -> URL? {
        guard let destination = location(of: relPath, inside: root) else { return nil }
        if FileManager.default.fileExists(atPath: destination.path) {
            return destination
        }
        if let task = inFlight[assetID] {
            return await task.value
        }
        guard let ref = refs["\(assetID)"] else { return nil }
        let client = self.client
        let task = Task { () -> URL? in
            guard (try? await client.download(id: ref.id, expectedKey: ref.key, to: destination)) != nil else { return nil }
            return destination
        }
        inFlight[assetID] = task
        let result = await task.value
        inFlight[assetID] = nil
        return result
    }
}
