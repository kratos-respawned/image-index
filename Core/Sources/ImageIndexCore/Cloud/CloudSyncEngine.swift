import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// Pushes one local library to the cloud drive: thumbnails and (in gdrive
/// mode) the original files that changed since the last push, then a
/// consistent `index.db` snapshot, then the merkle manifest — in that
/// order, so a manifest is only ever visible once everything it describes
/// is already uploaded.
///
/// Remote layout:
///
///     <Library Name>/<dir>/<file.jpg>                user-visible originals mirror,
///                                                    each image with a JPEG companion at
///                                                    thumb/<key> so the web UI shows previews
///     .imageindex/<libraryID>/manifest.json          system namespace (hidden from web
///     .imageindex/<libraryID>/index.db                listings once backend W1 lands)
///     .imageindex/<libraryID>/thumbs/<shard>/<id>.heic
///
/// Change detection never re-reads the remote: the local ledger
/// (`cloud-sync.json`) remembers each uploaded object's size+mtime and the
/// last uploaded database hash. If the ledger is lost, uploads that collide
/// with existing remote objects heal by list-delete-retry; a remote wiped
/// of its manifest resets the ledger for a clean full re-upload.
public actor CloudSyncEngine {
    public struct Progress: Sendable, Equatable {
        public enum Phase: String, Sendable {
            case idle, preparing, thumbnails, originals, index, manifest, done, failed
        }

        public var phase: Phase = .idle
        public var thumbsUploaded = 0
        public var thumbsTotal = 0
        public var thumbsDeleted = 0
        public var originalsUploaded = 0
        public var originalsTotal = 0
        public var uploadedBytes: Int64 = 0
        public var indexDBUploaded = false
        public var errorMessage: String?

        public init() {}
    }

    private struct UploadedObject: Sendable {
        var assetID: Int64
        var version: String
        var remoteID: Int64
        var remoteKey: String?
        var bytes: Int64
    }

    private static let uploadConcurrency = 4
    /// Persist the ledger every N uploads so a crash loses little.
    private static let ledgerCheckpointEvery = 50

    private let client: CloudClient
    private let db: LibraryDatabase
    private let root: URL
    private let rootID: Int64
    private let libraryName: String
    /// gdrive mode: mirror the actual files, not just derived data.
    private let includeOriginals: Bool

    private var progress = Progress()
    private var continuations: [UUID: AsyncStream<Progress>.Continuation] = [:]
    private var running = false
    /// The persisted upload ledger; lives on the actor so the task-group
    /// collection loops can update it without smuggling a mutable local
    /// across isolation regions.
    private var state: CloudSyncState?
    /// Folders confirmed this run only — deliberately not persisted, so a
    /// remote wiped between runs can't leave us trusting ghost folders
    /// (the backend 404s uploads whose parent folder is gone).
    private var ensuredFolders: Set<String> = []
    /// requested path → actual server path (folder names may be normalized
    /// server-side; the created row / parent listing is the truth).
    private var resolvedFolders: [String: String] = [:]

    public init(
        client: CloudClient, db: LibraryDatabase, root: URL, rootID: Int64,
        libraryName: String, includeOriginals: Bool = true
    ) {
        self.client = client
        self.db = db
        self.root = root
        self.rootID = rootID
        self.libraryName = libraryName
        self.includeOriginals = includeOriginals
    }

    // MARK: Progress (same shape as Indexer's stream)

    public var isRunning: Bool { running }

    public func progressUpdates() -> AsyncStream<Progress> {
        AsyncStream { continuation in
            let id = UUID()
            continuations[id] = continuation
            continuation.yield(progress)
            continuation.onTermination = { _ in
                Task { [weak self] in await self?.removeContinuation(id) }
            }
        }
    }

    private func removeContinuation(_ id: UUID) {
        continuations[id] = nil
    }

    private func publish() {
        for continuation in continuations.values {
            continuation.yield(progress)
        }
    }

    // MARK: Sync

    public func sync() async throws {
        guard !running else { return }
        running = true
        defer { running = false }

        progress = Progress()
        progress.phase = .preparing
        publish()

        do {
            try await performSync()
            progress.phase = .done
            publish()
        } catch {
            progress.phase = .failed
            progress.errorMessage = error.localizedDescription
            publish()
            throw error
        }
    }

    private func performSync() async throws {
        var loaded = state ?? CloudSyncState.loadOrCreate(
            indexDirectory: db.indexDirectory, libraryName: libraryName
        )
        loaded.libraryName = libraryName
        ensuredFolders = []
        resolvedFolders = [:]
        let libFolder = "\(SyncManifest.remoteRootFolder)/\(loaded.libraryID)"

        state = loaded
        try await ensureFolder(libFolder)

        // If the remote library folder holds no manifest, either this is the
        // first sync or someone wiped the folder from another client — in
        // both cases the ledger's remote IDs are fiction, so start clean.
        if loaded.manifestRemoteID != nil {
            let existing = try await client.list(path: libFolder)
            if !existing.items.contains(where: { $0.name == SyncManifest.fileName }) {
                loaded.resetRemoteKnowledge()
                state = loaded
            }
        }
        loaded = state ?? loaded

        let present = try db.presentAssetIDs()
        try await syncThumbnails(libFolder: libFolder, ledger: loaded, present: present)
        if includeOriginals {
            try await syncOriginals(present: present)
        }
        let dbHash = try await syncIndexDB(libFolder: libFolder)
        try await publishManifest(libFolder: libFolder, dbHash: dbHash, assetCount: present.count)
    }

    // MARK: Thumbnails (system namespace, HEIC, app-consumed)

    private func syncThumbnails(libFolder: String, ledger: CloudSyncState, present: Set<Int64>) async throws {
        let local = localThumbs(presentAssets: present)

        var toUpload: [(assetID: Int64, url: URL, version: String)] = []
        for thumb in local where ledger.thumbs["\(thumb.assetID)"]?.version != thumb.version {
            toUpload.append(thumb)
        }
        // Thumbs are generated lazily, so absence on disk means nothing —
        // only assets gone from the index retire their remote thumbnails.
        let stale = ledger.thumbs.keys.filter { Int64($0).map { !present.contains($0) } ?? true }

        progress.phase = .thumbnails
        progress.thumbsTotal = toUpload.count
        publish()

        // Folders first, so the upload tasks touch no shared state at all.
        for shard in Set(toUpload.map { Self.shard(of: $0.assetID) }).sorted() {
            try await ensureFolder("\(libFolder)/thumbs/\(shard)")
        }
        let previousIDs: [Int64: Int64] = ledger.thumbs.reduce(into: [:]) { acc, entry in
            if let id = Int64(entry.key) { acc[id] = entry.value.remoteID }
        }

        let client = self.client
        try await runUploads(items: toUpload, makeTask: { next in
            let shardFolder = "\(libFolder)/thumbs/\(Self.shard(of: next.assetID))"
            let replacing = previousIDs[next.assetID]
            return {
                let data = try Data(contentsOf: next.url)
                let remote = try await Self.uploadObject(
                    client: client,
                    name: "\(next.assetID).heic",
                    contentType: "image/heic",
                    data: data,
                    parentPath: shardFolder,
                    replacingID: replacing
                )
                return UploadedObject(
                    assetID: next.assetID, version: next.version,
                    remoteID: remote.id, remoteKey: remote.key, bytes: Int64(data.count)
                )
            }
        }, onDone: { done in
            self.state?.thumbs["\(done.assetID)"] = .init(
                version: done.version, remoteID: done.remoteID, remoteKey: done.remoteKey
            )
            self.progress.thumbsUploaded += 1
            self.progress.uploadedBytes += done.bytes
        })

        for key in stale {
            if let record = state?.thumbs[key] {
                do { try await client.deleteObject(id: record.remoteID) }
                catch let error as CloudError where error.isNotFound {}
            }
            state?.thumbs[key] = nil
            progress.thumbsDeleted += 1
        }
        saveState()
    }

    // MARK: Originals mirror (user-visible drive files, gdrive mode)

    private func syncOriginals(present: Set<Int64>) async throws {
        progress.phase = .originals
        publish()

        let candidates = try db.assetSyncCandidates()
        let ledger = state?.originals ?? [:]

        // Resolve (or adopt) the user-visible root folder for this library.
        let filesFolder: String
        if let known = state?.remoteFilesFolder {
            filesFolder = known
        } else {
            filesFolder = try await resolveFolder(name: libraryName, requestedPath: libraryName, parentActual: "")
            state?.remoteFilesFolder = filesFolder
        }

        var toUpload = candidates.filter { ledger["\($0.id)"]?.version != $0.version }
        toUpload.sort { $0.fileSize < $1.fileSize } // quick wins first
        let stale = ledger.keys.filter { Int64($0).map { !present.contains($0) } ?? true }

        progress.originalsTotal = toUpload.count
        publish()

        // Resolve every directory up front so upload tasks are pure.
        var dirActual: [String: String] = ["": filesFolder]
        for dirPath in Set(toUpload.map(\.dirPath)).sorted() {
            guard dirActual[dirPath] == nil else { continue }
            var requested = ""
            var parentActual = filesFolder
            for segment in dirPath.split(separator: "/").map(String.init) {
                requested = requested.isEmpty ? segment : "\(requested)/\(segment)"
                if let hit = dirActual[requested] {
                    parentActual = hit
                    continue
                }
                let actual = try await resolveFolder(
                    name: segment,
                    requestedPath: "\(libraryName)/\(requested)",
                    parentActual: parentActual
                )
                dirActual[requested] = actual
                parentActual = actual
            }
        }

        let previousIDs: [Int64: Int64] = ledger.reduce(into: [:]) { acc, entry in
            if let id = Int64(entry.key) { acc[id] = entry.value.remoteID }
        }
        let client = self.client
        let root = self.root
        let thumbsDir = db.thumbsDirectory

        try await runUploads(items: toUpload, makeTask: { asset in
            guard let parent = dirActual[asset.dirPath] else { return nil }
            let replacing = previousIDs[asset.id]
            return {
                let fileURL = root.appending(path: asset.relPath)
                let sizeBytes = Int(asset.fileSize)
                // JPEG companion so the web drive shows real previews
                // (browsers can't decode our HEIC thumbs).
                let companion: (data: Data, contentType: String)? = asset.kind == .photo
                    ? Self.jpegPreview(fromImageAt: ThumbnailStore.diskURL(thumbsDir: thumbsDir, assetID: asset.id))
                        .map { (data: $0, contentType: "image/jpeg") }
                    : nil
                let remote = try await Self.uploadFile(
                    client: client,
                    name: asset.fileName,
                    contentType: Self.mimeType(forExtension: (asset.fileName as NSString).pathExtension),
                    fileURL: fileURL,
                    sizeBytes: sizeBytes,
                    parentPath: parent,
                    replacingID: replacing,
                    thumbnail: companion
                )
                return UploadedObject(
                    assetID: asset.id, version: asset.version,
                    remoteID: remote.id, remoteKey: remote.key, bytes: Int64(sizeBytes)
                )
            }
        }, onDone: { done in
            var originals = self.state?.originals ?? [:]
            originals["\(done.assetID)"] = .init(
                version: done.version, remoteID: done.remoteID, remoteKey: done.remoteKey
            )
            self.state?.originals = originals
            self.progress.originalsUploaded += 1
            self.progress.uploadedBytes += done.bytes
        })

        for key in stale {
            if let record = state?.originals?[key] {
                do { try await client.deleteObject(id: record.remoteID) }
                catch let error as CloudError where error.isNotFound {}
            }
            state?.originals?[key] = nil
        }
        saveState()
    }

    // MARK: index.db + manifest

    private func syncIndexDB(libFolder: String) async throws -> String {
        progress.phase = .index
        publish()

        let snapshotURL = FileManager.default.temporaryDirectory
            .appending(path: "imageindex-snapshot-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: snapshotURL) }
        try db.snapshot(to: snapshotURL)
        let dbHash = try SyncManifest.sha256(ofFileAt: snapshotURL)
        let dbData = try Data(contentsOf: snapshotURL, options: .mappedIfSafe)
        lastSnapshotSize = dbData.count

        if dbHash != state?.lastIndexDBHash || state?.indexDBRemoteID == nil {
            let remote = try await Self.uploadObject(
                client: client,
                name: SyncManifest.indexFileName,
                contentType: "application/octet-stream",
                data: dbData,
                parentPath: libFolder,
                replacingID: state?.indexDBRemoteID
            )
            state?.indexDBRemoteID = remote.id
            state?.lastIndexDBHash = dbHash
            progress.indexDBUploaded = true
            progress.uploadedBytes += Int64(dbData.count)
            saveState()
        }
        return dbHash
    }

    /// Manifest last: it declares a complete, consistent snapshot.
    private func publishManifest(libFolder: String, dbHash: String, assetCount: Int) async throws {
        progress.phase = .manifest
        publish()

        let dirs = try db.dirFingerprints(rootID: rootID)
        let manifest = SyncManifest(
            version: SyncManifest.currentVersion,
            libraryID: state?.libraryID ?? "",
            name: libraryName,
            rootHash: SyncManifest.rootHash(of: dirs),
            dirs: dirs,
            indexDBHash: dbHash,
            indexDBSizeBytes: lastSnapshotSize,
            assetCount: assetCount,
            generatedAt: Date().timeIntervalSince1970,
            thumbs: (state?.thumbs ?? [:]).mapValues(\.remoteID),
            originals: state?.originals?.mapValues { RemoteObjectRef(id: $0.remoteID, key: $0.remoteKey) },
            filesFolder: state?.remoteFilesFolder
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifestData = try encoder.encode(manifest)

        let remote = try await Self.uploadObject(
            client: client,
            name: SyncManifest.fileName,
            contentType: "application/json",
            data: manifestData,
            parentPath: libFolder,
            replacingID: state?.manifestRemoteID
        )
        state?.manifestRemoteID = remote.id
        if let state {
            try state.save(indexDirectory: db.indexDirectory)
        }
    }

    private var lastSnapshotSize = 0

    private func saveState() {
        if let state {
            try? state.save(indexDirectory: db.indexDirectory)
        }
    }

    // MARK: Bounded-concurrency upload loop

    /// Runs `makeTask` thunks (built on the actor, so they may read actor
    /// state) with bounded concurrency; `onDone` runs back on the actor per
    /// completion, checkpointing the ledger periodically.
    private func runUploads<Item: Sendable>(
        items: [Item],
        makeTask: (Item) -> (@Sendable () async throws -> UploadedObject)?,
        onDone: (UploadedObject) -> Void
    ) async throws {
        let tasks = items.compactMap(makeTask)
        try await withThrowingTaskGroup(of: UploadedObject.self) { group in
            var pending = tasks[...]
            var inFlight = 0
            var sinceCheckpoint = 0

            func launchNext(_ group: inout ThrowingTaskGroup<UploadedObject, Error>) {
                guard let next = pending.popFirst() else { return }
                group.addTask { try await next() }
                inFlight += 1
            }

            for _ in 0..<Self.uploadConcurrency {
                launchNext(&group)
            }
            while inFlight > 0 {
                guard let done = try await group.next() else { break }
                inFlight -= 1
                onDone(done)
                publish()
                sinceCheckpoint += 1
                if sinceCheckpoint >= Self.ledgerCheckpointEvery {
                    sinceCheckpoint = 0
                    saveState()
                }
                launchNext(&group)
            }
        }
    }

    // MARK: Building blocks

    /// Upload via the presign → PUT → commit dance, replacing any previous
    /// version. The backend refuses duplicate names, so a replace deletes
    /// first; when the ledger's remote ID is missing or wrong (state file
    /// lost, another machine synced), the collision heals by looking the
    /// name up in the parent folder's listing and deleting that.
    private static func uploadObject(
        client: CloudClient,
        name: String,
        contentType: String,
        data: Data,
        parentPath: String,
        replacingID: Int64?
    ) async throws -> RemoteFile {
        try await replacing(client: client, name: name, parentPath: parentPath, replacingID: replacingID) {
            let ticket = try await client.requestUpload(
                name: name, contentType: contentType, sizeBytes: data.count, parentPath: parentPath
            )
            try await client.putPresigned(ticket.url, data: data, contentType: contentType)
            return try await client.commitFile(
                key: ticket.key, name: name, contentType: contentType,
                sizeBytes: data.count, parentPath: parentPath
            )
        }
    }

    /// Same dance, but streamed from disk and optionally carrying a
    /// web-preview companion for the `thumb/<key>` slot. Internal so the
    /// drag-and-drop uploader shares the exact replace semantics.
    static func uploadFile(
        client: CloudClient,
        name: String,
        contentType: String,
        fileURL: URL,
        sizeBytes: Int,
        parentPath: String,
        replacingID: Int64?,
        thumbnail: (data: Data, contentType: String)?
    ) async throws -> RemoteFile {
        try await replacing(client: client, name: name, parentPath: parentPath, replacingID: replacingID) {
            if sizeBytes > multipartThreshold {
                return try await uploadInParts(
                    client: client, name: name, contentType: contentType, fileURL: fileURL,
                    sizeBytes: sizeBytes, parentPath: parentPath, thumbnail: thumbnail
                )
            }
            let ticket = try await client.requestUpload(
                name: name, contentType: contentType, sizeBytes: sizeBytes, parentPath: parentPath,
                thumbnail: thumbnail.map { (sizeBytes: $0.data.count, contentType: $0.contentType) }
            )
            if let thumbnail, let thumbURL = ticket.thumbnailUrl {
                try await client.putPresigned(thumbURL, data: thumbnail.data, contentType: thumbnail.contentType)
            }
            try await client.putPresignedFile(ticket.url, fileURL: fileURL, contentType: contentType)
            return try await client.commitFile(
                key: ticket.key, name: name, contentType: contentType,
                sizeBytes: sizeBytes, parentPath: parentPath
            )
        }
    }

    private static let multipartThreshold = 100 * 1024 * 1024
    private static let parallelParts = 4
    private static let partAttempts = 3

    private static func uploadInParts(
        client: CloudClient,
        name: String,
        contentType: String,
        fileURL: URL,
        sizeBytes: Int,
        parentPath: String,
        thumbnail: (data: Data, contentType: String)?
    ) async throws -> RemoteFile {
        let ticket = try await client.startMultipart(
            name: name, contentType: contentType, sizeBytes: sizeBytes, parentPath: parentPath,
            thumbnail: thumbnail.map { (sizeBytes: $0.data.count, contentType: $0.contentType) }
        )
        do {
            if let thumbnail, let thumbURL = ticket.thumbnailUrl {
                try await client.putPresigned(thumbURL, data: thumbnail.data, contentType: thumbnail.contentType)
            }
            let parts = try await sendParts(of: fileURL, sizeBytes: sizeBytes, ticket: ticket, client: client)
            try await client.completeMultipart(key: ticket.key, parts: parts)
            return try await client.commitFile(
                key: ticket.key, name: name, contentType: contentType,
                sizeBytes: sizeBytes, parentPath: parentPath
            )
        } catch {
            // detached so a cancelled sync still frees the parts it left behind
            await Task.detached { try? await client.cancelUpload(key: ticket.key) }.value
            throw error
        }
    }

    private static func sendParts(
        of fileURL: URL, sizeBytes: Int, ticket: MultipartTicket, client: CloudClient
    ) async throws -> [UploadedPart] {
        var parts: [UploadedPart] = []
        for firstPart in stride(from: 1, through: ticket.partCount, by: parallelParts) {
            let partNumbers = Array(firstPart...min(firstPart + parallelParts - 1, ticket.partCount))
            let urls = try await client.partURLs(key: ticket.key, partNumbers: partNumbers)
            try await withThrowingTaskGroup(of: UploadedPart.self) { group in
                for partNumber in partNumbers {
                    guard let url = urls[partNumber] else {
                        throw CloudError.invalidResponse("no URL for part \(partNumber)")
                    }
                    let start = (partNumber - 1) * ticket.partSize
                    let length = min(ticket.partSize, sizeBytes - start)
                    group.addTask {
                        let etag = try await sendPart(
                            url: url, fileURL: fileURL, offset: UInt64(start), length: length, client: client
                        )
                        return UploadedPart(partNumber: partNumber, etag: etag)
                    }
                }
                for try await part in group { parts.append(part) }
            }
        }
        return parts.sorted { $0.partNumber < $1.partNumber }
    }

    private static func sendPart(
        url: String, fileURL: URL, offset: UInt64, length: Int, client: CloudClient
    ) async throws -> String {
        var attempt = 1
        while true {
            do {
                return try await client.putPresignedPart(url, fileURL: fileURL, offset: offset, length: length)
            } catch {
                if Task.isCancelled || attempt == partAttempts { throw error }
                attempt += 1
            }
        }
    }

    private static func replacing(
        client: CloudClient, name: String, parentPath: String, replacingID: Int64?,
        upload: () async throws -> RemoteFile
    ) async throws -> RemoteFile {
        if let replacingID {
            do { try await client.deleteObject(id: replacingID) }
            catch let error as CloudError where error.isNotFound {}
        }
        do {
            return try await upload()
        } catch let error as CloudError where error.isAlreadyExists {
            let listing = try await client.list(path: parentPath)
            if let existing = listing.items.first(where: { $0.name == name }) {
                try await client.deleteObject(id: existing.id)
            }
            return try await upload()
        }
    }

    /// Create every missing segment of `path` ("a/b/c" → a, a/b, a/b/c),
    /// for system folders whose names are already server-normalization-safe.
    /// createFolder is idempotent server-side; caching is per-run only.
    private func ensureFolder(_ path: String) async throws {
        guard !ensuredFolders.contains(path) else { return }
        var parent = ""
        for segment in path.split(separator: "/").map(String.init) {
            let full = parent.isEmpty ? segment : "\(parent)/\(segment)"
            if !ensuredFolders.contains(full) {
                _ = try await client.createFolder(name: segment, parentPath: parent)
                ensuredFolders.insert(full)
            }
            parent = full
        }
    }

    /// Create-or-adopt a user-visible folder and return its **actual**
    /// server path. Current backend normalizes folder names in `path`
    /// (lowercase, spaces/hyphens → `_`) while keeping the display `name`
    /// intact, so on "already exists" the parent listing — matched by
    /// display name — is the source of truth. Works unchanged if the
    /// backend later stops normalizing (plan W2).
    private func resolveFolder(name: String, requestedPath: String, parentActual: String) async throws -> String {
        if let cached = resolvedFolders[requestedPath] { return cached }
        var actual = try await client.createFolder(name: name, parentPath: parentActual)
        if actual == nil {
            let listing = try await client.list(path: parentActual)
            actual = listing.items.first(where: { $0.isFolder && $0.name == name })?.path
        }
        guard let actual else {
            throw CloudError.invalidResponse("could not create or find folder “\(requestedPath)”")
        }
        resolvedFolders[requestedPath] = actual
        return actual
    }

    /// Every thumbnail on disk for an asset still present in the index,
    /// with its change-detection version stamp.
    private func localThumbs(presentAssets: Set<Int64>) -> [(assetID: Int64, url: URL, version: String)] {
        let fm = FileManager.default
        var found: [(Int64, URL, String)] = []
        let shards = (try? fm.contentsOfDirectory(
            at: db.thumbsDirectory, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
        )) ?? []
        for shardDir in shards {
            let files = (try? fm.contentsOfDirectory(
                at: shardDir,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: .skipsHiddenFiles
            )) ?? []
            for file in files where file.pathExtension == "heic" {
                guard let assetID = Int64(file.deletingPathExtension().lastPathComponent),
                      presentAssets.contains(assetID),
                      let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let size = values.fileSize,
                      let mtime = values.contentModificationDate
                else { continue }
                found.append((assetID, file, "\(size)-\(Int(mtime.timeIntervalSince1970))"))
            }
        }
        return found
    }

    private static func shard(of assetID: Int64) -> String {
        String(format: "%02x", assetID % 256)
    }

    private static func mimeType(forExtension ext: String) -> String {
        UTType(filenameExtension: ext.lowercased())?.preferredMIMEType ?? "application/octet-stream"
    }

    /// 512px JPEG re-encode of any local image (HEIC thumb or original) —
    /// the web-compatible preview PUT alongside each mirrored image.
    static func jpegPreview(fromImageAt url: URL) -> Data? {
        guard let image = ImageDecoder.downsampled(at: url, maxPixel: 512) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, image,
            [kCGImageDestinationLossyCompressionQuality: 0.72] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
