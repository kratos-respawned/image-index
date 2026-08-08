import Foundation
import UniformTypeIdentifiers

/// Progress for a drag-and-drop import — copying into a local library or
/// uploading to the cloud drive. One shape for both engines so the sidebar
/// status view doesn't care which one ran.
public struct DropImportProgress: Sendable, Equatable {
    public enum Phase: String, Sendable {
        case idle, preparing, copying, uploading, done, failed
    }

    public var phase: Phase = .idle
    /// True when the local import deletes sources after copying (⌥-drop).
    public var moving = false
    /// Files copied or uploaded so far.
    public var filesDone = 0
    public var filesTotal = 0
    /// Items not transferred: identical files already present, sources that
    /// were already inside the library, packages the drive can't hold.
    public var skipped = 0
    public var bytesDone: Int64 = 0
    /// Non-fatal outcome detail ("3 already present · 1 failed — …").
    public var note: String?
    public var errorMessage: String?

    public init() {}
}

/// Expands dropped URLs into a flat transfer plan. Hidden files (which
/// covers `.imageindex` internals) never travel; a source already inside
/// the destination library — or an ancestor of it, which would copy the
/// library into itself — is refused per item.
enum DropImportPlan {
    struct File: Sendable {
        var source: URL
        /// Destination path relative to the import root, e.g. "Trip/a.jpg".
        var relPath: String
        var sizeBytes: Int64
        /// Bundles (.photoslibrary, .app, …) copy as one opaque item
        /// locally and can't become a single drive object at all.
        var isPackage: Bool
    }

    struct Item: Sendable {
        var source: URL
        var files: [File]
    }

    static let resourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isPackageKey, .fileSizeKey,
    ]

    static func make(items: [URL], excludingSubtreesOf root: URL?) -> (items: [Item], refused: Int) {
        let rootPath = root?.standardizedFileURL.resolvingSymlinksInPath().path
        var planned: [Item] = []
        var refused = 0

        for dropped in items {
            let source = dropped.standardizedFileURL
            let sourcePath = source.resolvingSymlinksInPath().path
            if let rootPath,
               sourcePath == rootPath
                || sourcePath.hasPrefix(rootPath + "/")
                || rootPath.hasPrefix(sourcePath + "/") {
                refused += 1
                continue
            }
            guard let values = try? source.resourceValues(forKeys: resourceKeys) else { continue }

            if values.isDirectory == true, values.isPackage != true {
                planned.append(Item(source: source, files: filesUnder(source)))
            } else {
                let file = File(
                    source: source,
                    relPath: source.lastPathComponent,
                    sizeBytes: Int64(values.fileSize ?? 0),
                    isPackage: values.isDirectory == true
                )
                planned.append(Item(source: source, files: [file]))
            }
        }
        return (planned, refused)
    }

    private static func filesUnder(_ directory: URL) -> [File] {
        let basePath = directory.path
        let baseName = directory.lastPathComponent
        guard let enumerator = FileManager.default.enumerator(
            at: directory,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }

        var files: [File] = []
        for case let url as URL in enumerator {
            guard let values = try? url.resourceValues(forKeys: resourceKeys) else { continue }
            let sub = String(url.standardizedFileURL.path.dropFirst(basePath.count).drop { $0 == "/" })
            guard !sub.isEmpty else { continue }
            let isPackage = values.isDirectory == true && values.isPackage == true
            if values.isDirectory == true, !isPackage { continue }
            guard isPackage || values.isRegularFile == true else { continue }
            files.append(File(
                source: url,
                relPath: "\(baseName)/\(sub)",
                sizeBytes: Int64(values.fileSize ?? 0),
                isPackage: isPackage
            ))
        }
        return files.sorted { $0.relPath < $1.relPath }
    }

    /// "Trip/Day 1/a.jpg" → "Trip/Day 1"; "a.jpg" → "".
    static func directory(of relPath: String) -> String {
        guard let idx = relPath.lastIndex(of: "/") else { return "" }
        return String(relPath[..<idx])
    }
}

/// Copies (or ⌥-moves) dropped files and folders into a local library root.
/// Re-dropping is a merge, not a duplication: a file whose name and size
/// already match its destination is skipped, a colliding name with
/// different content gets a Finder-style " 2" suffix.
public actor LocalImportEngine {
    private var progress = DropImportProgress()
    private var continuations: [UUID: AsyncStream<DropImportProgress>.Continuation] = [:]
    private var running = false

    public init() {}

    public func progressUpdates() -> AsyncStream<DropImportProgress> {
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

    /// In move mode a source is only deleted after every one of its files
    /// copied cleanly; skipped-as-identical still keeps the original, since
    /// "identical" is judged by name and size, not content.
    @discardableResult
    public func run(items: [URL], into root: URL, move: Bool) async -> DropImportProgress {
        guard !running else { return progress }
        running = true
        defer { running = false }

        progress = DropImportProgress()
        progress.moving = move
        progress.phase = .preparing
        publish()

        let (planned, refused) = DropImportPlan.make(items: items, excludingSubtreesOf: root)
        progress.filesTotal = planned.reduce(0) { $0 + $1.files.count }
        progress.skipped = refused
        progress.phase = .copying
        publish()

        let fm = FileManager.default
        var failures = 0
        var firstError: String?
        var sourcesKept = 0

        for item in planned {
            var itemCopied = 0
            var itemFailed = 0
            var itemSkipped = 0
            for file in item.files {
                if Task.isCancelled { break }
                do {
                    switch try copyOne(file, into: root) {
                    case .copied(let bytes):
                        itemCopied += 1
                        progress.filesDone += 1
                        progress.bytesDone += bytes
                    case .skippedIdentical:
                        itemSkipped += 1
                        progress.skipped += 1
                    }
                } catch {
                    itemFailed += 1
                    failures += 1
                    if firstError == nil { firstError = error.localizedDescription }
                }
                publish()
            }
            if move {
                if itemFailed == 0, itemSkipped == 0, !Task.isCancelled {
                    do { try fm.removeItem(at: item.source) } catch { sourcesKept += 1 }
                } else {
                    sourcesKept += 1
                }
            }
            if Task.isCancelled { break }
        }

        if Task.isCancelled {
            progress.phase = .failed
            progress.errorMessage = "Import cancelled"
        } else if progress.filesTotal > 0, progress.filesDone == 0, failures > 0 {
            progress.phase = .failed
            progress.errorMessage = firstError ?? "Import failed"
        } else {
            progress.phase = .done
            var notes: [String] = []
            if progress.skipped > 0 { notes.append("\(progress.skipped) already present") }
            if failures > 0 { notes.append("\(failures) failed — \(firstError ?? "")") }
            if sourcesKept > 0 { notes.append("originals kept for \(sourcesKept) item\(sourcesKept == 1 ? "" : "s")") }
            progress.note = notes.isEmpty ? nil : notes.joined(separator: " · ")
        }
        publish()
        return progress
    }

    private enum CopyOutcome {
        case copied(Int64)
        case skippedIdentical
    }

    private func copyOne(_ file: DropImportPlan.File, into root: URL) throws -> CopyOutcome {
        let fm = FileManager.default
        var destination = root.appending(path: file.relPath)
        if fm.fileExists(atPath: destination.path) {
            let existingSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]))?.fileSize
            if !file.isPackage, existingSize.map(Int64.init) == file.sizeBytes {
                return .skippedIdentical
            }
            destination = Self.uniqueDestination(for: destination)
        }
        try fm.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try fm.copyItem(at: file.source, to: destination)
        return .copied(file.sizeBytes)
    }

    /// "photo.jpg" taken → "photo 2.jpg", "photo 3.jpg", …
    static func uniqueDestination(for url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)"
            let candidate = dir.appending(path: name)
            if !FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }
}

/// Uploads dropped files and folders to a cloud library's user-visible
/// drive folder, mirroring the sync engine's layout: originals land under
/// `<Library Name>/…` with a JPEG companion at `thumb/<key>` for images so
/// the web drive shows previews. Same-named remote files are replaced.
///
/// The app's own timeline reflects these files only after the machine that
/// owns the library re-indexes and syncs — the drop reaches the drive, not
/// the index snapshot.
public actor CloudDropUploadEngine {
    private static let uploadConcurrency = 3

    private let client: CloudClient
    private let library: RemoteLibrary

    private var progress = DropImportProgress()
    private var continuations: [UUID: AsyncStream<DropImportProgress>.Continuation] = [:]
    private var running = false
    /// requested rel dir → actual (server-normalized) drive path.
    private var resolvedFolders: [String: String] = [:]

    public init(client: CloudClient, library: RemoteLibrary) {
        self.client = client
        self.library = library
    }

    public func progressUpdates() -> AsyncStream<DropImportProgress> {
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

    @discardableResult
    public func run(items: [URL]) async -> DropImportProgress {
        guard !running else { return progress }
        running = true
        defer { running = false }

        progress = DropImportProgress()
        progress.phase = .preparing
        publish()

        let (planned, refused) = DropImportPlan.make(items: items, excludingSubtreesOf: nil)
        let allFiles = planned.flatMap(\.files)
        var files = allFiles.filter { !$0.isPackage }
        files.sort { $0.sizeBytes < $1.sizeBytes } // quick wins first
        progress.filesTotal = files.count
        progress.skipped = refused + (allFiles.count - files.count)
        publish()

        do {
            // Resolve every destination folder up front (the server may
            // normalize names), so upload tasks are pure network calls.
            let base = try await baseFolder()
            var parents: [String: String] = ["": base]
            for dir in Set(files.map { DropImportPlan.directory(of: $0.relPath) }).sorted() {
                guard parents[dir] == nil else { continue }
                var requested = ""
                var parentActual = base
                for segment in dir.split(separator: "/").map(String.init) {
                    requested = requested.isEmpty ? segment : "\(requested)/\(segment)"
                    if let hit = parents[requested] {
                        parentActual = hit
                        continue
                    }
                    let actual = try await resolveFolder(
                        name: segment, cacheKey: requested, parentActual: parentActual
                    )
                    parents[requested] = actual
                    parentActual = actual
                }
            }

            progress.phase = .uploading
            publish()
            await uploadAll(files: files, parents: parents)
        } catch {
            progress.phase = .failed
            progress.errorMessage = error.localizedDescription
        }

        if Task.isCancelled {
            progress.phase = .failed
            progress.errorMessage = "Upload cancelled"
        } else if progress.phase != .failed {
            progress.phase = .done
        }
        publish()
        return progress
    }

    /// The manifest records the actual drive folder when the library ever
    /// synced originals; otherwise create-or-adopt one named after the
    /// library, exactly where a future originals sync would put it.
    private func baseFolder() async throws -> String {
        if let known = library.manifest.filesFolder, !known.isEmpty { return known }
        return try await resolveFolder(name: library.displayName, cacheKey: "", parentActual: "")
    }

    /// Create-or-adopt: the created row's path is the truth; on "already
    /// exists" the parent listing — matched by display name — is.
    private func resolveFolder(name: String, cacheKey: String, parentActual: String) async throws -> String {
        if let cached = resolvedFolders[cacheKey] { return cached }
        var actual = try await client.createFolder(name: name, parentPath: parentActual)
        if actual == nil {
            let listing = try await client.list(path: parentActual)
            actual = listing.items.first(where: { $0.isFolder && $0.name == name })?.path
        }
        guard let actual else {
            throw CloudError.invalidResponse("could not create or find folder “\(name)”")
        }
        resolvedFolders[cacheKey] = actual
        return actual
    }

    private func uploadAll(files: [DropImportPlan.File], parents: [String: String]) async {
        let client = self.client
        var pending = files[...]
        var failures = 0
        var firstError: String?

        await withTaskGroup(of: (bytes: Int64, error: String?).self) { group in
            var inFlight = 0

            func launchNext(_ group: inout TaskGroup<(bytes: Int64, error: String?)>) {
                guard let file = pending.popFirst() else { return }
                let parent = parents[DropImportPlan.directory(of: file.relPath)] ?? parents[""] ?? ""
                group.addTask {
                    do {
                        let type = UTType(filenameExtension: file.source.pathExtension.lowercased())
                        // JPEG companion so the web drive shows a preview
                        // (mirrors what a full sync uploads for each image).
                        let companion: (data: Data, contentType: String)? =
                            type?.conforms(to: .image) == true
                                ? CloudSyncEngine.jpegPreview(fromImageAt: file.source)
                                    .map { (data: $0, contentType: "image/jpeg") }
                                : nil
                        _ = try await CloudSyncEngine.uploadFile(
                            client: client,
                            name: file.source.lastPathComponent,
                            contentType: type?.preferredMIMEType ?? "application/octet-stream",
                            fileURL: file.source,
                            sizeBytes: Int(file.sizeBytes),
                            parentPath: parent,
                            replacingID: nil,
                            thumbnail: companion
                        )
                        return (file.sizeBytes, nil)
                    } catch {
                        return (0, error.localizedDescription)
                    }
                }
                inFlight += 1
            }

            for _ in 0..<Self.uploadConcurrency {
                launchNext(&group)
            }
            while inFlight > 0, let done = await group.next() {
                inFlight -= 1
                if let error = done.error {
                    failures += 1
                    if firstError == nil { firstError = error }
                } else {
                    progress.filesDone += 1
                    progress.bytesDone += done.bytes
                }
                publish()
                if !Task.isCancelled {
                    launchNext(&group)
                }
            }
        }

        if failures > 0 {
            if progress.filesDone == 0 {
                progress.phase = .failed
                progress.errorMessage = firstError ?? "Upload failed"
            } else {
                progress.note = "\(failures) failed — \(firstError ?? "")"
            }
        } else if progress.skipped > 0 {
            progress.note = "\(progress.skipped) skipped"
        }
    }
}
