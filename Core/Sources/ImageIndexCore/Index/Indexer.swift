import Foundation
import CoreGraphics

/// Orchestrates the indexing passes for one library, publishing progress.
/// Every pass is resumable: state lives in per-asset status flags in SQLite,
/// so killing the app mid-index loses at most one batch of work.
public actor Indexer {
    public enum Phase: String, Sendable {
        case idle
        case discovering
        case metadata
        case geocoding
        case embedding
        case faces
        case ocr
        case video
        case sounds
        case done
        case failed
    }

    public struct Progress: Sendable, Equatable {
        public var phase: Phase = .idle
        public var discovered: Int = 0
        public var dirsChecked: Int = 0
        public var dirsChanged: Int = 0
        public var metaDone: Int = 0
        public var metaTotal: Int = 0
        public var geoDone: Int = 0
        public var geoTotal: Int = 0
        public var embedDone: Int = 0
        public var embedTotal: Int = 0
        public var faceDone: Int = 0
        public var faceTotal: Int = 0
        public var ocrDone: Int = 0
        public var ocrTotal: Int = 0
        public var videoDone: Int = 0
        public var videoTotal: Int = 0
        public var soundDone: Int = 0
        public var soundTotal: Int = 0
        public var errorMessage: String?

        public init() {}
    }

    private let db: LibraryDatabase
    private let root: URL
    private let rootID: Int64

    private var progress = Progress()
    private var continuations: [UUID: AsyncStream<Progress>.Continuation] = [:]
    private var paused = false
    private var embedder: (any ImageEmbedding)?
    private var faceEncoder: FaceEncoder?
    private var running = false
    private var options = IndexOptions()
    private var optionsChangedWhileRunning = false

    public init(db: LibraryDatabase, root: URL, rootID: Int64) {
        self.db = db
        self.root = root
        self.rootID = rootID
    }

    /// Install the embedding model before (or during) `run()`. Without one,
    /// the embedding pass is skipped and resumes on a later run.
    public func setEmbedder(_ embedder: any ImageEmbedding) {
        self.embedder = embedder
    }

    public func setFaceEncoder(_ encoder: FaceEncoder) {
        self.faceEncoder = encoder
    }

    public func setOptions(_ options: IndexOptions) {
        self.options = options
        optionsChangedWhileRunning = running
    }

    // MARK: Progress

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

    public func setPaused(_ value: Bool) {
        paused = value
    }

    private func waitWhilePaused() async {
        while paused, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
        }
    }

    // MARK: Pipeline

    public func run() async throws {
        guard !running else { return }
        running = true
        defer { running = false }
        progress = Progress()
        do {
            try await discover()
            try await metadataPass()
            try await geocodePass()
            try await embeddingPass()
            repeat {
                optionsChangedWhileRunning = false
                if options.findsPeople { try await facePass() }
                if options.readsText { try await ocrPass() }
                if options.analyzesVideos { try await videoPass() }
                if options.recognizesSounds { try await soundPass() }
            } while optionsChangedWhileRunning
            progress.phase = .done
            publish()
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            progress.phase = .failed
            progress.errorMessage = "\(error)"
            publish()
            throw error
        }
    }

    public var isRunning: Bool { running }

    /// Merkle-style verification walk: every directory's fingerprint (direct
    /// children names+sizes+mtimes) is compared against the stored tree.
    /// Matching nodes are skipped entirely; only mismatched nodes get their
    /// files re-upserted and re-checked for missing entries. This stays
    /// correct no matter what wrote to the drive — another Mac, an iPhone,
    /// Android, or a camera — because it trusts the filesystem, not an OS
    /// change journal.
    private func discover() async throws {
        progress.phase = .discovering
        publish()

        let scanGen = try db.beginScan(rootID: rootID)
        let storedFingerprints = try db.dirFingerprints(rootID: rootID)
        let (database, rootURL, rootIdentifier) = (db, root, rootID)

        struct DirOutcome: Sendable {
            let changed: Bool
            let fileCount: Int
        }

        let outcomes = AsyncThrowingStream<DirOutcome, Error> { continuation in
            let task = Task.detached(priority: .utility) {
                do {
                    try FileScanner.scanTree(
                        root: rootURL,
                        onDirectory: { scanned in
                            let unchanged = storedFingerprints[scanned.relPath] == scanned.fingerprint
                            if unchanged {
                                try database.touchDirectory(rootID: rootIdentifier, relPath: scanned.relPath, scanGen: scanGen)
                            } else {
                                try database.upsertDiscovered(scanned.files, rootID: rootIdentifier, scanGen: scanGen)
                                try database.upsertDirectory(rootID: rootIdentifier, relPath: scanned.relPath, fingerprint: scanned.fingerprint, scanGen: scanGen)
                                try database.markMissingInDirectory(rootID: rootIdentifier, dirPath: scanned.relPath, scanGen: scanGen)
                            }
                            continuation.yield(DirOutcome(changed: !unchanged, fileCount: scanned.files.count))
                        },
                        shouldContinue: { !Task.isCancelled }
                    )
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }

        for try await outcome in outcomes {
            progress.dirsChecked += 1
            if outcome.changed {
                progress.dirsChanged += 1
                progress.discovered += outcome.fileCount
            }
            if progress.dirsChecked % 25 == 0 || outcome.changed {
                publish()
            }
        }

        // Whole directories that vanished since last time.
        let removed = try db.removeUnseenDirectories(rootID: rootID, scanGen: scanGen)
        progress.dirsChanged += removed
        try db.finishScan(rootID: rootID, scanGen: scanGen)
        publish()
    }

    private func metadataPass() async throws {
        progress.phase = .metadata
        progress.metaTotal = try db.countPendingMetadata()
        progress.metaDone = 0
        publish()

        let rootURL = root
        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let batch = try db.pendingMetadataBatch(limit: 64)
            if batch.isEmpty { break }

            let updates = await Self.readBatch(batch, root: rootURL)
            try db.applyMetadata(updates)

            // Content-hash dedup: renamed/moved/copied files adopt the donor's
            // embeddings, tags, OCR, faces, and flags — plus its thumbnail file.
            let adopted = try db.adoptDerivedWork(forAssets: batch.map(\.id))
            if !adopted.isEmpty {
                let thumbsDir = db.thumbsDirectory
                for pair in adopted {
                    let donorThumb = ThumbnailStore.diskURL(thumbsDir: thumbsDir, assetID: pair.donorID)
                    let newThumb = ThumbnailStore.diskURL(thumbsDir: thumbsDir, assetID: pair.newID)
                    if FileManager.default.fileExists(atPath: donorThumb.path),
                       !FileManager.default.fileExists(atPath: newThumb.path) {
                        try? FileManager.default.createDirectory(at: newThumb.deletingLastPathComponent(), withIntermediateDirectories: true)
                        try? FileManager.default.copyItem(at: donorThumb, to: newThumb)
                    }
                }
            }

            progress.metaDone += updates.count
            publish()
        }
    }

    // MARK: Geocode pass (offline)

    /// GPS → nearest-city names from the bundled GeoNames extract. Fast and
    /// fully offline; the CLGeocoder refiner upgrades names lazily later.
    private func geocodePass() async throws {
        progress.phase = .geocoding
        progress.geoTotal = try db.countPendingGeocode()
        progress.geoDone = 0
        publish()
        guard progress.geoTotal > 0 else { return }

        // ~1s parse of 170k cities, off the actor.
        guard let geocoder = await Task.detached(priority: .utility, operation: { OfflineGeocoder.shared }).value else {
            return
        }

        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let batch = try db.pendingGeocodeBatch(limit: 256)
            if batch.isEmpty { break }

            let assignments = await Task.detached(priority: .utility) {
                batch.compactMap { asset -> (asset: GeoPendingAsset, name: PlaceName)? in
                    geocoder.nearest(lat: asset.lat, lon: asset.lon).map { (asset, $0) }
                }
            }.value

            // Anything unresolvable would loop forever as "pending" — there
            // shouldn't be any (the dataset is global), but guard anyway.
            if assignments.count < batch.count {
                let resolved = Set(assignments.map(\.asset.id))
                let unresolved = batch.filter { !resolved.contains($0.id) }
                try db.assignPlaces(unresolved.map { ($0, PlaceName()) })
            }
            try db.assignPlaces(assignments)

            progress.geoDone += batch.count
            publish()
        }
    }

    // MARK: Embedding pass

    /// One ~1024px decode per photo feeds all per-image work: the 512px
    /// thumbnail backfill, Vision classification + aesthetics, and the CLIP
    /// image encoder (Core ML center-crops to its input size on the ANE).
    /// Newest photos process first, so recent memories become searchable early.
    private func embeddingPass() async throws {
        guard let embedder else { return }
        progress.phase = .embedding
        progress.embedTotal = try db.countPendingML(mlVersion: embedder.mlVersion)
        progress.embedDone = 0
        publish()

        let rootURL = root
        let thumbsDir = db.thumbsDirectory
        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let batch = try db.pendingMLBatch(limit: 32, mlVersion: embedder.mlVersion)
            if batch.isEmpty { break }

            let decoded = await Self.decodeBatch(batch, root: rootURL, thumbsDir: thumbsDir)

            let failedIDs = decoded.filter { $0.image == nil }.map(\.asset.id)
            try db.markMLFailed(failedIDs)
            let thumbedIDs = decoded.filter(\.wroteThumbnail).map(\.asset.id)
            try db.markThumbed(thumbedIDs)

            let good = decoded.filter { $0.image != nil }
            if !good.isEmpty {
                do {
                    let images = good.map { $0.image! }
                    let vectors = try await Self.embedOffActor(embedder: embedder, images: images)
                    let results = zip(good, vectors).map { item, vector in
                        var result = MLResult(assetID: item.asset.id)
                        result.clip = EmbeddingMath.float16Data(vector)
                        result.tags = item.analysis.tags
                        result.aesthetic = item.analysis.aesthetic
                        result.isUtility = item.analysis.isUtility
                        result.mayHaveText = item.analysis.mayHaveText
                        return result
                    }
                    try db.applyMLResults(results, mlVersion: embedder.mlVersion)
                } catch {
                    // A model failure shouldn't wedge the loop: mark and move on.
                    try db.markMLFailed(good.map(\.asset.id))
                }
            }

            progress.embedDone += decoded.count
            publish()
        }
    }

    private struct DecodedAsset: Sendable {
        let asset: PendingAsset
        let image: CGImage?
        let wroteThumbnail: Bool
        let analysis: VisionAnalysis
    }

    private nonisolated static func decodeBatch(
        _ batch: [PendingAsset],
        root: URL,
        thumbsDir: URL
    ) async -> [DecodedAsset] {
        var results: [DecodedAsset] = []
        results.reserveCapacity(batch.count)
        let chunkWidth = 6

        var index = 0
        while index < batch.count {
            let chunk = Array(batch[index ..< min(index + chunkWidth, batch.count)])
            index += chunk.count
            let chunkResults = await withTaskGroup(of: DecodedAsset.self, returning: [DecodedAsset].self) { group in
                for item in chunk {
                    group.addTask {
                        let fileURL = root.appending(path: item.relPath)
                        guard let image = ImageDecoder.downsampled(at: fileURL, maxPixel: 1024) else {
                            return DecodedAsset(asset: item, image: nil, wroteThumbnail: false, analysis: VisionAnalysis())
                        }
                        var wroteThumbnail = false
                        let thumbURL = ThumbnailStore.diskURL(thumbsDir: thumbsDir, assetID: item.id)
                        if !FileManager.default.fileExists(atPath: thumbURL.path),
                           let thumb = ImageDecoder.resized(image, maxPixel: Int(ThumbnailStore.maxPixel)) {
                            wroteThumbnail = (try? ImageDecoder.writeHEIC(thumb, to: thumbURL)) != nil
                        }
                        let analysis = await VisionAnalyzer.analyze(image)
                        return DecodedAsset(asset: item, image: image, wroteThumbnail: wroteThumbnail, analysis: analysis)
                    }
                }
                var out: [DecodedAsset] = []
                out.reserveCapacity(chunk.count)
                for await result in group {
                    out.append(result)
                }
                return out
            }
            results.append(contentsOf: chunkResults)
        }
        return results
    }

    // MARK: Face pass

    /// Vision detects + aligns faces; the FaceEncoder embeds identities; the
    /// clustering step groups them. Skipped (and resumed later) until the
    /// face model has been generated.
    private func facePass() async throws {
        guard let faceEncoder else { return }
        progress.phase = .faces
        progress.faceTotal = try db.countPendingFaces()
        progress.faceDone = 0
        publish()

        let rootURL = root
        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let batch = try db.pendingFaceBatch(limit: 16)
            if batch.isEmpty { break }

            let outcomes = await Self.detectFaces(batch, root: rootURL)
            let failed = outcomes.filter { !$0.decoded }.map(\.asset.id)
            let done = outcomes.filter(\.decoded).map(\.asset.id)
            let allFaces = outcomes.flatMap { outcome in
                outcome.faces.map { (outcome.asset.id, $0) }
            }

            var rows: [(assetID: Int64, rect: CGRect, quality: Float, embedding: Data)] = []
            if !allFaces.isEmpty {
                do {
                    let crops = allFaces.map(\.1.alignedCrop)
                    let vectors = try await Self.embedFacesOffActor(encoder: faceEncoder, crops: crops)
                    rows = zip(allFaces, vectors).map { pair, vector in
                        (pair.0, pair.1.rect, pair.1.quality, EmbeddingMath.float16Data(vector))
                    }
                } catch {
                    // Model failure: mark batch failed rather than wedging.
                    try db.storeFaces([], doneAssetIDs: [], failedAssetIDs: done)
                    progress.faceDone += outcomes.count
                    publish()
                    continue
                }
            }
            try db.storeFaces(rows, doneAssetIDs: done, failedAssetIDs: failed)

            progress.faceDone += outcomes.count
            publish()
        }

        try await clusterPass()
    }

    private struct FaceOutcome: Sendable {
        let asset: PendingAsset
        let decoded: Bool
        let faces: [DetectedFace]
    }

    private nonisolated static func detectFaces(_ batch: [PendingAsset], root: URL) async -> [FaceOutcome] {
        var results: [FaceOutcome] = []
        results.reserveCapacity(batch.count)
        let chunkWidth = 4

        var index = 0
        while index < batch.count {
            let chunk = Array(batch[index ..< min(index + chunkWidth, batch.count)])
            index += chunk.count
            let chunkResults = await withTaskGroup(of: FaceOutcome.self, returning: [FaceOutcome].self) { group in
                for item in chunk {
                    group.addTask {
                        let fileURL = root.appending(path: item.relPath)
                        guard let image = ImageDecoder.downsampled(at: fileURL, maxPixel: 1280) else {
                            return FaceOutcome(asset: item, decoded: false, faces: [])
                        }
                        return FaceOutcome(asset: item, decoded: true, faces: FaceDetector.detectAndAlign(in: image))
                    }
                }
                var out: [FaceOutcome] = []
                out.reserveCapacity(chunk.count)
                for await result in group {
                    out.append(result)
                }
                return out
            }
            results.append(contentsOf: chunkResults)
        }
        return results
    }

    private nonisolated static func embedFacesOffActor(encoder: FaceEncoder, crops: [CGImage]) async throws -> [[Float]] {
        try await Task.detached(priority: .utility) {
            try encoder.embed(crops)
        }.value
    }

    /// Greedy centroid clustering, quality-first: a face joins the nearest
    /// cluster above the similarity threshold or founds a new one. Incremental
    /// by construction — new faces flow into existing clusters.
    static let clusterThreshold: Float = 0.50

    private func clusterPass() async throws {
        struct LiveCluster {
            let id: Int64
            var centroid: [Float]
            var size: Int
            var dirty = false
        }
        var clusters: [LiveCluster] = try db.loadClusters().map {
            LiveCluster(id: $0.id, centroid: EmbeddingMath.floatsFromFloat16Data($0.centroid), size: $0.size)
        }

        while true {
            try Task.checkCancellation()
            let unassigned = try db.unassignedFaces(limit: 2000)
            if unassigned.isEmpty { break }

            var assignments: [(faceID: Int64, clusterID: Int64)] = []
            for face in unassigned {
                let vector = EmbeddingMath.floatsFromFloat16Data(face.embedding)
                var bestIndex = -1
                var bestScore: Float = -1
                for (index, cluster) in clusters.enumerated() {
                    let score = EmbeddingMath.dot(cluster.centroid, vector)
                    if score > bestScore {
                        bestScore = score
                        bestIndex = index
                    }
                }
                if bestIndex >= 0, bestScore >= Self.clusterThreshold {
                    var cluster = clusters[bestIndex]
                    var merged = [Float](repeating: 0, count: vector.count)
                    for i in merged.indices {
                        merged[i] = cluster.centroid[i] * Float(cluster.size) + vector[i]
                    }
                    cluster.centroid = EmbeddingMath.normalized(merged)
                    cluster.size += 1
                    cluster.dirty = true
                    clusters[bestIndex] = cluster
                    assignments.append((face.id, cluster.id))
                } else {
                    let id = try db.createCluster(centroid: face.embedding)
                    clusters.append(LiveCluster(id: id, centroid: vector, size: 1, dirty: true))
                    assignments.append((face.id, id))
                }
            }

            let dirty = clusters.filter(\.dirty).map {
                (clusterID: $0.id, centroid: EmbeddingMath.float16Data($0.centroid), size: $0.size)
            }
            try db.assignFaces(assignments, centroids: dirty)
            for index in clusters.indices {
                clusters[index].dirty = false
            }
        }

        try db.refreshClusterCovers()
        try db.restoreClusterNames()
    }

    // MARK: OCR pass

    /// Trailing pass (needs no downloaded model): text recognition so
    /// screenshots and documents become searchable by their contents. Images
    /// the ML pass found no text in are already marked done.
    private func ocrPass() async throws {
        progress.phase = .ocr
        progress.ocrTotal = try db.countPendingOCR()
        progress.ocrDone = 0
        publish()

        let rootURL = root
        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let batch = try db.pendingOCRBatch(limit: 16)
            if batch.isEmpty { break }

            let outcomes = await Self.ocrBatch(batch, root: rootURL)
            let rows = outcomes.compactMap { outcome -> (assetID: Int64, text: String?)? in
                outcome.decoded ? (outcome.asset.id, outcome.text) : nil
            }
            let failed = outcomes.filter { !$0.decoded }.map(\.asset.id)
            try db.storeOCR(rows, failedIDs: failed)

            progress.ocrDone += batch.count
            publish()
        }
    }

    private struct OCROutcome: Sendable {
        let asset: PendingAsset
        let decoded: Bool
        let text: String?
    }

    private nonisolated static func ocrBatch(_ batch: [PendingAsset], root: URL) async -> [OCROutcome] {
        var results: [OCROutcome] = []
        results.reserveCapacity(batch.count)
        let chunkWidth = 4

        var index = 0
        while index < batch.count {
            let chunk = Array(batch[index ..< min(index + chunkWidth, batch.count)])
            index += chunk.count
            let chunkResults = await withTaskGroup(of: OCROutcome.self, returning: [OCROutcome].self) { group in
                for item in chunk {
                    group.addTask {
                        let fileURL = root.appending(path: item.relPath)
                        // Higher decode resolution than the embed pass: small text matters.
                        guard let image = ImageDecoder.downsampled(at: fileURL, maxPixel: VisionAnalyzer.textDecodeMaxPixel) else {
                            return OCROutcome(asset: item, decoded: false, text: nil)
                        }
                        let text = await VisionAnalyzer.recognizeText(image)
                        return OCROutcome(asset: item, decoded: true, text: text)
                    }
                }
                var out: [OCROutcome] = []
                out.reserveCapacity(chunk.count)
                for await result in group {
                    out.append(result)
                }
                return out
            }
            results.append(contentsOf: chunkResults)
        }
        return results
    }

    // MARK: Video pass

    /// Runs last: it is the slowest work. Models that arrive later (a face
    /// model installed after the first index) only re-read what they need.
    private func videoPass() async throws {
        let mlVersion = embedder?.mlVersion ?? currentMLVersion
        let wantsSegments = embedder != nil
        let wantsFaces = faceEncoder != nil && options.findsPeople
        guard wantsSegments || wantsFaces else { return }

        progress.phase = .video
        progress.videoTotal = try db.countPendingVideos(segments: wantsSegments, faces: wantsFaces, mlVersion: mlVersion)
        progress.videoDone = 0
        publish()

        while let video = try db.nextPendingVideo(segments: wantsSegments, faces: wantsFaces, mlVersion: mlVersion) {
            try Task.checkCancellation()
            await waitWhilePaused()
            do {
                let (segments, faces) = try await analyzeVideo(video)
                try db.storeVideo(assetID: video.id, segments: segments, faces: faces, mlVersion: mlVersion)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try db.markVideoFailed(video)
            }
            progress.videoDone += 1
            publish()
        }

        if wantsFaces { try await clusterPass() }
    }

    private func soundPass() async throws {
        progress.phase = .sounds
        progress.soundTotal = try db.countPendingSounds()
        progress.soundDone = 0
        publish()

        let rootURL = root
        while true {
            let batch = try db.pendingSoundBatch(limit: 16)
            if batch.isEmpty { break }
            for video in batch {
                try Task.checkCancellation()
                await waitWhilePaused()
                let fileURL = rootURL.appending(path: video.relPath)
                let labels = try? await Task.detached(priority: .utility) {
                    try await VideoSounds.labels(in: fileURL)
                }.value
                try db.storeSounds(assetID: video.id, labels: labels)
                progress.soundDone += 1
                publish()
            }
        }
    }

    private func analyzeVideo(_ video: PendingVideo) async throws -> (segments: [VideoSegment]?, faces: [VideoFaceRow]?) {
        let reader = try await VideoFrameReader(url: root.appending(path: video.relPath))
        var segmenter = VideoSegmenter()
        var tracks = VideoFaceTracks<DetectedFace>()

        while true {
            try Task.checkCancellation()
            await waitWhilePaused()

            let frames = try await Self.readFramesOffActor(reader)
            if frames.isEmpty { break }

            if video.needsFaces {
                tracks.add(await Self.faceSightings(in: frames))
            }
            if video.needsSegments, let embedder {
                let vectors = try await Self.embedOffActor(embedder: embedder, images: frames.map(\.image))
                for (frame, vector) in zip(frames, vectors) {
                    guard segmenter.startsNewSegment(time: frame.time, vector: vector) else { continue }
                    let analysis = await VisionAnalyzer.analyze(frame.image)
                    let text = await VisionAnalyzer.recognizeText(frame.image)
                    segmenter.describeLastSegment(tags: analysis.tags, text: text)
                }
            }
        }

        var faces: [VideoFaceRow]?
        if video.needsFaces, let faceEncoder {
            faces = try await Self.faceRows(from: tracks.tracks, encoder: faceEncoder)
        }
        return (video.needsSegments ? segmenter.finish(duration: reader.duration) : nil, faces)
    }

    private nonisolated static func readFramesOffActor(_ reader: VideoFrameReader) async throws -> [VideoFrame] {
        try await Task.detached(priority: .utility) {
            try await reader.nextFrames(8)
        }.value
    }

    private nonisolated static func faceSightings(in frames: [VideoFrame]) async -> [VideoFaceTracks<DetectedFace>.Sighting] {
        await withTaskGroup(of: [VideoFaceTracks<DetectedFace>.Sighting].self) { group in
            for frame in frames {
                group.addTask {
                    FaceDetector.detectAndAlign(in: frame.image).map { face in
                        .init(rect: face.rect, time: frame.time, score: face.quality, face: face)
                    }
                }
            }
            var all: [VideoFaceTracks<DetectedFace>.Sighting] = []
            for await sightings in group {
                all.append(contentsOf: sightings)
            }
            return all.sorted { $0.time < $1.time }
        }
    }

    private nonisolated static func faceRows(
        from tracks: [VideoFaceTracks<DetectedFace>.Track],
        encoder: FaceEncoder
    ) async throws -> [VideoFaceRow] {
        var rows: [VideoFaceRow] = []
        for track in tracks {
            guard let best = track.best.first else { continue }
            let vectors = try await embedFacesOffActor(encoder: encoder, crops: track.best.map(\.face.alignedCrop))
            guard var mean = vectors.first else { continue }
            for vector in vectors.dropFirst() {
                for index in mean.indices { mean[index] += vector[index] }
            }
            rows.append(VideoFaceRow(
                rect: best.rect,
                quality: best.face.quality,
                embedding: EmbeddingMath.float16Data(EmbeddingMath.normalized(mean)),
                time: best.time
            ))
        }
        return rows
    }

    /// Batch prediction runs off-actor so progress/pause stay responsive.
    private nonisolated static func embedOffActor(
        embedder: any ImageEmbedding,
        images: [CGImage]
    ) async throws -> [[Float]] {
        try await Task.detached(priority: .utility) {
            try embedder.embed(images)
        }.value
    }

    /// ImageIO header reads, width-limited so we don't flood the thread pool.
    private nonisolated static func readBatch(_ batch: [PendingAsset], root: URL) async -> [MetadataUpdate] {
        var results: [MetadataUpdate] = []
        results.reserveCapacity(batch.count)
        let chunkWidth = 8

        var index = 0
        while index < batch.count {
            let chunk = Array(batch[index ..< min(index + chunkWidth, batch.count)])
            index += chunk.count
            let chunkResults = await withTaskGroup(of: MetadataUpdate.self, returning: [MetadataUpdate].self) { group in
                for item in chunk {
                    group.addTask {
                        let fileURL = root.appending(path: item.relPath)
                        switch item.kind {
                        case .photo:
                            return MetadataReader.read(assetID: item.id, fileURL: fileURL)
                        case .video:
                            return await VideoMetadataReader.read(assetID: item.id, fileURL: fileURL)
                        }
                    }
                }
                var out: [MetadataUpdate] = []
                out.reserveCapacity(chunk.count)
                for await result in group {
                    out.append(result)
                }
                return out
            }
            results.append(contentsOf: chunkResults)
        }
        return results
    }
}
