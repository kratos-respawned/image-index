import Foundation
import GRDB

/// The on-drive SQLite index for one library root.
/// Lives at `<root>/.imageindex/index.db` so the index travels with the drive.
public final class LibraryDatabase: Sendable {
    public static let indexDirectoryName = ".imageindex"

    public let pool: DatabasePool
    public let indexDirectory: URL
    public let thumbsDirectory: URL

    private init(pool: DatabasePool, indexDirectory: URL, thumbsDirectory: URL) {
        self.pool = pool
        self.indexDirectory = indexDirectory
        self.thumbsDirectory = thumbsDirectory
    }

    public static func open(at root: URL) throws -> LibraryDatabase {
        let fm = FileManager.default
        let indexDir = root.appending(path: indexDirectoryName, directoryHint: .isDirectory)
        let thumbsDir = indexDir.appending(path: "thumbs", directoryHint: .isDirectory)
        try fm.createDirectory(at: indexDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: thumbsDir, withIntermediateDirectories: true)

        let pool = try DatabasePool(path: indexDir.appending(path: "index.db").path)
        try Schema.migrator.migrate(pool)
        return LibraryDatabase(pool: pool, indexDirectory: indexDir, thumbsDirectory: thumbsDir)
    }

    // MARK: Roots & scan generations

    /// One library == one root row for now (table kept for future multi-folder libraries).
    public func ensureRoot(pathHint: String) throws -> Int64 {
        try pool.write { db in
            if let id = try Int64.fetchOne(db, sql: "SELECT id FROM roots LIMIT 1") {
                return id
            }
            try db.execute(
                sql: "INSERT INTO roots (path_hint, created_at) VALUES (?, ?)",
                arguments: [pathHint, Date().timeIntervalSince1970]
            )
            return db.lastInsertedRowID
        }
    }

    public func beginScan(rootID: Int64) throws -> Int64 {
        try pool.write { db in
            try db.execute(sql: "UPDATE roots SET scan_gen = scan_gen + 1 WHERE id = ?", arguments: [rootID])
            return try Int64.fetchOne(db, sql: "SELECT scan_gen FROM roots WHERE id = ?", arguments: [rootID]) ?? 0
        }
    }

    /// Upsert a batch of discovered files. Unchanged files (same size+mtime) keep
    /// their pipeline progress; changed files get their stage flags and content
    /// hash reset. EXIF-sourced dates are never clobbered by the file-mtime
    /// fallback.
    public func upsertDiscovered(_ files: [DiscoveredFile], rootID: Int64, scanGen: Int64) throws {
        guard !files.isEmpty else { return }
        try pool.write { db in
            let statement = try db.cachedStatement(sql: """
                INSERT INTO assets (root_id, rel_path, dir_path, file_name, ext, kind, file_size, file_mtime,
                                    taken_at, taken_src, day_key, last_seen_gen)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, 0, ?, ?)
                ON CONFLICT (root_id, rel_path) DO UPDATE SET
                    dir_path = excluded.dir_path,
                    file_name = excluded.file_name,
                    ext = excluded.ext,
                    kind = excluded.kind,
                    last_seen_gen = excluded.last_seen_gen,
                    missing_since = NULL,
                    status_meta = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                       THEN assets.status_meta ELSE 0 END,
                    status_ml   = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                       THEN assets.status_ml ELSE 0 END,
                    status_face = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                       THEN assets.status_face ELSE 0 END,
                    status_ocr  = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                       THEN assets.status_ocr ELSE 0 END,
                    status_video = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                        THEN assets.status_video ELSE 0 END,
                    status_sound = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                        THEN assets.status_sound ELSE 0 END,
                    content_hash = CASE WHEN assets.file_size = excluded.file_size AND assets.file_mtime = excluded.file_mtime
                                        THEN assets.content_hash ELSE NULL END,
                    taken_at = CASE WHEN assets.taken_src = 1 THEN assets.taken_at ELSE excluded.taken_at END,
                    day_key  = CASE WHEN assets.taken_src = 1 THEN assets.day_key ELSE excluded.day_key END,
                    file_size = excluded.file_size,
                    file_mtime = excluded.file_mtime
                """)
            for f in files {
                let mtime = f.mtime.timeIntervalSince1970
                try statement.execute(arguments: [
                    rootID, f.relPath, f.dirPath, f.fileName, f.ext, f.kind.rawValue,
                    f.fileSize, mtime, mtime, DayKey.make(from: f.mtime), scanGen,
                ])
            }
        }
    }

    public func finishScan(rootID: Int64, scanGen _: Int64) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE roots SET last_scan_at = ? WHERE id = ?",
                arguments: [Date().timeIntervalSince1970, rootID]
            )
        }
    }

    // MARK: Directory fingerprints (Merkle-style change ledger)

    public func dirFingerprints(rootID: Int64) throws -> [String: String] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT rel_path, fingerprint FROM dirs WHERE root_id = ?", arguments: [rootID])
            return Dictionary(uniqueKeysWithValues: rows.map { ($0["rel_path"], $0["fingerprint"]) })
        }
    }

    public func upsertDirectory(rootID: Int64, relPath: String, fingerprint: String, scanGen: Int64) throws {
        try pool.write { db in
            try db.execute(sql: """
                INSERT INTO dirs (root_id, rel_path, fingerprint, last_seen_gen) VALUES (?, ?, ?, ?)
                ON CONFLICT (root_id, rel_path) DO UPDATE SET fingerprint = excluded.fingerprint, last_seen_gen = excluded.last_seen_gen
                """, arguments: [rootID, relPath, fingerprint, scanGen])
        }
    }

    /// Bump an unchanged directory's generation so the deleted-dirs diff
    /// (`last_seen_gen < gen`) stays correct without touching its files.
    public func touchDirectory(rootID: Int64, relPath: String, scanGen: Int64) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE dirs SET last_seen_gen = ? WHERE root_id = ? AND rel_path = ?",
                arguments: [scanGen, rootID, relPath]
            )
        }
    }

    /// Files of one rescanned directory that the rescan didn't see → missing.
    public func markMissingInDirectory(rootID: Int64, dirPath: String, scanGen: Int64) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE assets SET missing_since = ?
                WHERE root_id = ? AND dir_path = ? AND last_seen_gen < ? AND missing_since IS NULL
                """, arguments: [Date().timeIntervalSince1970, rootID, dirPath, scanGen])
        }
    }

    /// Directories that vanished entirely (not visited by this walk):
    /// mark their whole subtree missing and drop their fingerprint rows.
    public func removeUnseenDirectories(rootID: Int64, scanGen: Int64) throws -> Int {
        try pool.write { db in
            let gone = try String.fetchAll(
                db,
                sql: "SELECT rel_path FROM dirs WHERE root_id = ? AND last_seen_gen < ?",
                arguments: [rootID, scanGen]
            )
            let now = Date().timeIntervalSince1970
            for dir in gone {
                try db.execute(sql: """
                    UPDATE assets SET missing_since = ?
                    WHERE root_id = ? AND (dir_path = ? OR dir_path LIKE ? || '/%') AND missing_since IS NULL
                    """, arguments: [now, rootID, dir, dir])
            }
            try db.execute(
                sql: "DELETE FROM dirs WHERE root_id = ? AND last_seen_gen < ?",
                arguments: [rootID, scanGen]
            )
            return gone.count
        }
    }

    // MARK: Content-hash dedup

    /// For each just-hashed asset, find a completed donor with identical
    /// content and copy its derived work (embedding, tags, OCR, faces,
    /// aesthetics, stage flags) instead of recomputing. Returns the pairs so
    /// the caller can clone thumbnail files too.
    public func adoptDerivedWork(forAssets ids: [Int64]) throws -> [(newID: Int64, donorID: Int64)] {
        guard !ids.isEmpty else { return [] }
        return try pool.write { db in
            var adopted: [(Int64, Int64)] = []
            let findDonor = try db.cachedStatement(sql: """
                SELECT a2.id FROM assets a1
                JOIN assets a2 ON a2.content_hash = a1.content_hash AND a2.id != a1.id
                WHERE a1.id = ? AND a1.status_ml = 0 AND a1.content_hash IS NOT NULL
                  AND a2.status_ml = 1
                ORDER BY a2.id LIMIT 1
                """)
            // (statement, takesDonorArgument)
            let steps: [(Statement, Bool)] = try [
                (db.cachedStatement(sql: "INSERT OR REPLACE INTO embeddings (asset_id, clip) SELECT ?1, clip FROM embeddings WHERE asset_id = ?2"), true),
                (db.cachedStatement(sql: "DELETE FROM tags WHERE asset_id = ?1"), false),
                (db.cachedStatement(sql: "INSERT INTO tags (asset_id, label, confidence) SELECT ?1, label, confidence FROM tags WHERE asset_id = ?2"), true),
                (db.cachedStatement(sql: "INSERT OR REPLACE INTO ocr (asset_id, text) SELECT ?1, text FROM ocr WHERE asset_id = ?2"), true),
                (db.cachedStatement(sql: "INSERT OR REPLACE INTO ocr_fts (rowid, text) SELECT ?1, text FROM ocr WHERE asset_id = ?2"), true),
                (db.cachedStatement(sql: "DELETE FROM faces WHERE asset_id = ?1"), false),
                (db.cachedStatement(sql: "INSERT INTO faces (asset_id, x, y, w, h, quality, embedding, cluster_id) SELECT ?1, x, y, w, h, quality, embedding, cluster_id FROM faces WHERE asset_id = ?2"), true),
                (db.cachedStatement(sql: """
                    UPDATE clusters SET size = size + (SELECT COUNT(*) FROM faces WHERE asset_id = ?1 AND cluster_id = clusters.id)
                    WHERE id IN (SELECT cluster_id FROM faces WHERE asset_id = ?1 AND cluster_id IS NOT NULL)
                    """), false),
                (db.cachedStatement(sql: """
                    UPDATE assets SET
                        status_ml = (SELECT status_ml FROM assets WHERE id = ?2),
                        ml_version = (SELECT ml_version FROM assets WHERE id = ?2),
                        status_ocr = (SELECT status_ocr FROM assets WHERE id = ?2),
                        status_face = (SELECT status_face FROM assets WHERE id = ?2),
                        aesthetic = (SELECT aesthetic FROM assets WHERE id = ?2),
                        is_screenshot = (SELECT is_screenshot FROM assets WHERE id = ?2),
                        thumb_state = (SELECT thumb_state FROM assets WHERE id = ?2)
                    WHERE id = ?1
                    """), true),
            ]
            for id in ids {
                findDonor.arguments = [id]
                guard let donor = try Int64.fetchOne(findDonor) else { continue }
                for (statement, takesDonor) in steps {
                    try statement.execute(arguments: takesDonor ? [id, donor] : [id])
                }
                try Self.rebuildSearchLabels(db, assetIDs: [id])
                adopted.append((id, donor))
            }
            return adopted
        }
    }

    // MARK: Faces & people

    public func countPendingFaces() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM assets
                WHERE kind = 0 AND missing_since IS NULL AND status_face = 0 AND status_meta <> 0
                """) ?? 0
        }
    }

    public func pendingFaceBatch(limit: Int) throws -> [PendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path FROM assets
                WHERE kind = 0 AND missing_since IS NULL AND status_face = 0 AND status_meta <> 0
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { PendingAsset(id: $0["id"], relPath: $0["rel_path"]) }
        }
    }

    /// rects are normalized with top-left origin.
    public func storeFaces(_ rows: [(assetID: Int64, rect: CGRect, quality: Float, embedding: Data)], doneAssetIDs: [Int64], failedAssetIDs: [Int64]) throws {
        try pool.write { db in
            let insert = try db.cachedStatement(sql: """
                INSERT INTO faces (asset_id, x, y, w, h, quality, embedding) VALUES (?, ?, ?, ?, ?, ?, ?)
                """)
            for row in rows {
                try insert.execute(arguments: [
                    row.assetID, row.rect.origin.x, row.rect.origin.y,
                    row.rect.width, row.rect.height, row.quality, row.embedding,
                ])
            }
            let markDone = try db.cachedStatement(sql: "UPDATE assets SET status_face = 1 WHERE id = ?")
            for id in doneAssetIDs { try markDone.execute(arguments: [id]) }
            let markFailed = try db.cachedStatement(sql: "UPDATE assets SET status_face = 2 WHERE id = ?")
            for id in failedAssetIDs { try markFailed.execute(arguments: [id]) }
        }
    }

    public func unassignedFaces(limit: Int) throws -> [UnassignedFace] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, embedding, quality FROM faces
                WHERE cluster_id IS NULL ORDER BY quality DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { row in
                let quality: Double = row["quality"]
                return UnassignedFace(id: row["id"], embedding: row["embedding"], quality: Float(quality))
            }
        }
    }

    public func loadClusters() throws -> [(id: Int64, centroid: Data, size: Int)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, centroid, size FROM clusters")
                .map { ($0["id"], $0["centroid"], $0["size"]) }
        }
    }

    public func createCluster(centroid: Data) throws -> Int64 {
        try pool.write { db in
            try db.execute(sql: "INSERT INTO clusters (centroid, size) VALUES (?, 0)", arguments: [centroid])
            return db.lastInsertedRowID
        }
    }

    public func assignFaces(_ assignments: [(faceID: Int64, clusterID: Int64)], centroids: [(clusterID: Int64, centroid: Data, size: Int)]) throws {
        try pool.write { db in
            let assign = try db.cachedStatement(sql: "UPDATE faces SET cluster_id = ? WHERE id = ?")
            for a in assignments {
                try assign.execute(arguments: [a.clusterID, a.faceID])
            }
            let update = try db.cachedStatement(sql: "UPDATE clusters SET centroid = ?, size = ? WHERE id = ?")
            for c in centroids {
                try update.execute(arguments: [c.centroid, c.size, c.clusterID])
            }
        }
    }

    /// Cover face = highest quality face of the cluster.
    public func refreshClusterCovers() throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE clusters SET cover_face_id = (
                    SELECT f.id FROM faces f
                    JOIN assets a ON a.id = f.asset_id AND a.missing_since IS NULL
                    WHERE f.cluster_id = clusters.id
                    ORDER BY f.quality DESC LIMIT 1
                )
                """)
        }
    }

    /// Gives each new cluster the person most of its faces had before the face
    /// model changed. Rows wait in `named_faces` until their photo is re-scanned.
    public func restoreClusterNames() throws {
        try pool.write { db in
            let matches = try Row.fetchAll(db, sql: """
                SELECT f.cluster_id, n.person_id, COUNT(*) AS votes
                FROM named_faces n
                JOIN faces f ON f.asset_id = n.asset_id
                    AND abs((f.x + f.w / 2) - (n.x + n.w / 2)) < n.w / 2
                    AND abs((f.y + f.h / 2) - (n.y + n.h / 2)) < n.h / 2
                WHERE f.cluster_id IS NOT NULL
                GROUP BY f.cluster_id, n.person_id
                ORDER BY votes DESC
                """)
            let name = try db.cachedStatement(sql: "UPDATE clusters SET person_id = ? WHERE id = ? AND person_id IS NULL")
            for match in matches {
                try name.execute(arguments: [match["person_id"], match["cluster_id"]])
            }
            let clusterIDs = Set(matches.map { $0["cluster_id"] as Int64 })
            if !clusterIDs.isEmpty {
                let assetIDs = try Int64.fetchAll(db, sql: """
                    SELECT DISTINCT asset_id FROM faces WHERE cluster_id IN (\(clusterIDs.map(String.init).joined(separator: ",")))
                    """)
                try Self.rebuildSearchLabels(db, assetIDs: assetIDs)
            }
            try db.execute(sql: "DELETE FROM named_faces WHERE asset_id NOT IN (SELECT id FROM assets WHERE status_face = 0)")
        }
    }

    public func clusterSummaries(minFaces: Int = 3, limit: Int = 40) throws -> [ClusterSummary] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT c.id, p.name,
                       c.size AS face_count,
                       (SELECT COUNT(DISTINCT f2.asset_id) FROM faces f2
                         JOIN assets a2 ON a2.id = f2.asset_id AND a2.missing_since IS NULL
                         WHERE f2.cluster_id = c.id) AS photo_count,
                       f.x, f.y, f.w, f.h, f.time, a.id AS cover_asset, a.rel_path AS cover_path
                FROM clusters c
                LEFT JOIN people p ON p.id = c.person_id
                JOIN faces f ON f.id = c.cover_face_id
                JOIN assets a ON a.id = f.asset_id AND a.missing_since IS NULL
                WHERE c.size >= ?
                ORDER BY (p.name IS NULL), c.size DESC
                LIMIT ?
                """, arguments: [minFaces, limit])
            return rows.map { row in
                let x: Double = row["x"]; let y: Double = row["y"]
                let w: Double = row["w"]; let h: Double = row["h"]
                return ClusterSummary(
                    id: row["id"],
                    personName: row["name"],
                    faceCount: row["face_count"],
                    photoCount: row["photo_count"],
                    coverAssetID: row["cover_asset"],
                    coverRelPath: row["cover_path"],
                    coverRect: CGRect(x: x, y: y, width: w, height: h),
                    coverTime: row["time"]
                )
            }
        }
    }

    public func stubs(forClusterID clusterID: Int64, limit: Int = 2000) throws -> [AssetStub] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT DISTINCT a.id, a.rel_path, a.day_key, a.taken_at, a.width, a.height, a.kind, a.duration
                FROM assets a JOIN faces f ON f.asset_id = a.id
                WHERE f.cluster_id = ? AND a.missing_since IS NULL
                ORDER BY a.taken_at DESC LIMIT ?
                """, arguments: [clusterID, limit])
            return rows.map(Self.stub(from:))
        }
    }

    /// Name (or rename) the person behind a cluster; person names join the
    /// search labels of every photo containing their faces.
    public func assignPersonName(clusterID: Int64, name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try pool.write { db in
            let personID: Int64
            if let existing = try Int64.fetchOne(
                db, sql: "SELECT id FROM people WHERE name = ? COLLATE NOCASE", arguments: [trimmed]
            ) {
                personID = existing
            } else {
                try db.execute(sql: "INSERT INTO people (name) VALUES (?)", arguments: [trimmed])
                personID = db.lastInsertedRowID
            }
            try db.execute(sql: "UPDATE clusters SET person_id = ? WHERE id = ?", arguments: [personID, clusterID])
            let assetIDs = try Int64.fetchAll(
                db, sql: "SELECT DISTINCT asset_id FROM faces WHERE cluster_id = ?", arguments: [clusterID]
            )
            try Self.rebuildSearchLabels(db, assetIDs: assetIDs)
        }
    }

    public func allPeople() throws -> [(id: Int64, name: String)] {
        try pool.read { db in
            try Row.fetchAll(db, sql: "SELECT id, name FROM people").map { ($0["id"], $0["name"]) }
        }
    }

    /// Photos containing faces of ALL the given people ("javed with gaurav"
    /// = both in one photo).
    public func assetIDs(withAllPersons personIDs: [Int64]) throws -> Set<Int64> {
        guard !personIDs.isEmpty else { return [] }
        return try pool.read { db in
            let marks = databaseQuestionMarks(count: personIDs.count)
            let ids = try Int64.fetchAll(db, sql: """
                SELECT f.asset_id FROM faces f
                JOIN clusters c ON c.id = f.cluster_id
                JOIN assets a ON a.id = f.asset_id AND a.missing_since IS NULL
                WHERE c.person_id IN (\(marks))
                GROUP BY f.asset_id
                HAVING COUNT(DISTINCT c.person_id) = ?
                """, arguments: StatementArguments(personIDs) + [personIDs.count])
            return Set(ids)
        }
    }

    /// Order an explicit candidate set newest-first (person/date browse mode).
    public func newestFirst(ids: Set<Int64>, limit: Int) throws -> [Int64] {
        guard !ids.isEmpty else { return [] }
        return try pool.read { db in
            var dated: [(Int64, Double)] = []
            let allIDs = Array(ids)
            var index = 0
            while index < allIDs.count {
                let chunk = Array(allIDs[index ..< min(index + 900, allIDs.count)])
                index += chunk.count
                let marks = databaseQuestionMarks(count: chunk.count)
                let rows = try Row.fetchAll(db, sql: """
                    SELECT id, taken_at FROM assets WHERE id IN (\(marks)) AND missing_since IS NULL
                    """, arguments: StatementArguments(chunk))
                for row in rows {
                    let takenAt: Double? = row["taken_at"]
                    dated.append((row["id"], takenAt ?? 0))
                }
            }
            return dated.sorted { $0.1 > $1.1 }.prefix(limit).map(\.0)
        }
    }

    public func mergeClusters(_ sourceID: Int64, into targetID: Int64) throws {
        guard sourceID != targetID else { return }
        try pool.write { db in
            guard let source = try Row.fetchOne(db, sql: "SELECT centroid, size, person_id FROM clusters WHERE id = ?", arguments: [sourceID]),
                  let target = try Row.fetchOne(db, sql: "SELECT centroid, size, person_id FROM clusters WHERE id = ?", arguments: [targetID])
            else { return }

            let sourceCentroid = EmbeddingMath.floatsFromFloat16Data(source["centroid"])
            let targetCentroid = EmbeddingMath.floatsFromFloat16Data(target["centroid"])
            let sourceSize: Int = source["size"]
            let targetSize: Int = target["size"]
            var merged = [Float](repeating: 0, count: targetCentroid.count)
            for i in merged.indices {
                merged[i] = (targetCentroid[i] * Float(targetSize) + sourceCentroid[i] * Float(sourceSize))
            }
            let centroid = EmbeddingMath.float16Data(EmbeddingMath.normalized(merged))

            try db.execute(sql: "UPDATE faces SET cluster_id = ? WHERE cluster_id = ?", arguments: [targetID, sourceID])
            let personID: Int64? = (target["person_id"] as Int64?) ?? (source["person_id"] as Int64?)
            try db.execute(
                sql: "UPDATE clusters SET centroid = ?, size = ?, person_id = ? WHERE id = ?",
                arguments: [centroid, targetSize + sourceSize, personID, targetID]
            )
            try db.execute(sql: "DELETE FROM clusters WHERE id = ?", arguments: [sourceID])

            let assetIDs = try Int64.fetchAll(
                db, sql: "SELECT DISTINCT asset_id FROM faces WHERE cluster_id = ?", arguments: [targetID]
            )
            try Self.rebuildSearchLabels(db, assetIDs: assetIDs)
        }
    }

    // MARK: Metadata pass

    public func countPendingMetadata() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE status_meta = 0 AND missing_since IS NULL") ?? 0
        }
    }

    /// Newest-first so recent files get correct dates earliest. Videos are
    /// included — their dates/GPS come from AVFoundation metadata — but they
    /// never enter the ML/OCR/face passes or search.
    public func pendingMetadataBatch(limit: Int) throws -> [PendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path, kind FROM assets
                WHERE status_meta = 0 AND missing_since IS NULL
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { row in
                let kind: Int = row["kind"]
                return PendingAsset(id: row["id"], relPath: row["rel_path"], kind: AssetKind(rawValue: kind) ?? .photo)
            }
        }
    }

    public func applyMetadata(_ updates: [MetadataUpdate]) throws {
        guard !updates.isEmpty else { return }
        try pool.write { db in
            let statement = try db.cachedStatement(sql: """
                UPDATE assets SET
                    width = ?, height = ?,
                    taken_at = COALESCE(?, taken_at),
                    taken_src = CASE WHEN ? IS NULL THEN taken_src ELSE 1 END,
                    tz_offset_min = ?,
                    day_key = COALESCE(?, day_key),
                    lat = ?, lon = ?, camera = ?,
                    content_hash = COALESCE(?, content_hash),
                    duration = COALESCE(?, duration),
                    status_meta = ?
                WHERE id = ?
                """)
            for u in updates {
                let takenAt = u.takenAt?.timeIntervalSince1970
                try statement.execute(arguments: [
                    u.width, u.height, takenAt, takenAt, u.tzOffsetMinutes, u.dayKey,
                    u.lat, u.lon, u.camera, u.contentHash, u.duration, u.failed ? 2 : 1, u.assetID,
                ])
            }
        }
    }

    // MARK: Embedding (ML) pass

    public func countPendingML(mlVersion: Int) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM assets
                WHERE kind = 0 AND missing_since IS NULL
                  AND (status_ml = 0 OR (status_ml = 1 AND ml_version < ?))
                """, arguments: [mlVersion]) ?? 0
        }
    }

    public func pendingMLBatch(limit: Int, mlVersion: Int) throws -> [PendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path FROM assets
                WHERE kind = 0 AND missing_since IS NULL
                  AND (status_ml = 0 OR (status_ml = 1 AND ml_version < ?))
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [mlVersion, limit])
            return rows.map { PendingAsset(id: $0["id"], relPath: $0["rel_path"]) }
        }
    }

    public func storeEmbeddings(_ rows: [(assetID: Int64, clip: Data)], mlVersion: Int) throws {
        guard !rows.isEmpty else { return }
        try pool.write { db in
            let insert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO embeddings (asset_id, clip) VALUES (?, ?)")
            let update = try db.cachedStatement(sql: "UPDATE assets SET status_ml = 1, ml_version = ? WHERE id = ?")
            for row in rows {
                try insert.execute(arguments: [row.assetID, row.clip])
                try update.execute(arguments: [mlVersion, row.assetID])
            }
        }
    }

    /// Single-transaction write of one ML batch: embedding, tags (+FTS mirror
    /// including filename words), aesthetics, and stage flags.
    public func applyMLResults(_ results: [MLResult], mlVersion: Int) throws {
        guard !results.isEmpty else { return }
        try pool.write { db in
            let insertEmbedding = try db.cachedStatement(sql: "INSERT OR REPLACE INTO embeddings (asset_id, clip) VALUES (?, ?)")
            let updateAsset = try db.cachedStatement(sql: """
                UPDATE assets SET status_ml = 1, ml_version = ?, aesthetic = ?, is_screenshot = ? WHERE id = ?
                """)
            let deleteTags = try db.cachedStatement(sql: "DELETE FROM tags WHERE asset_id = ?")
            let insertTag = try db.cachedStatement(sql: "INSERT OR REPLACE INTO tags (asset_id, label, confidence) VALUES (?, ?, ?)")
            let skipOCR = try db.cachedStatement(sql: "UPDATE assets SET status_ocr = 1 WHERE id = ? AND status_ocr = 0")

            for result in results {
                if let clip = result.clip {
                    try insertEmbedding.execute(arguments: [result.assetID, clip])
                }
                try updateAsset.execute(arguments: [mlVersion, result.aesthetic, result.isUtility, result.assetID])
                if !result.mayHaveText {
                    try skipOCR.execute(arguments: [result.assetID])
                }

                try deleteTags.execute(arguments: [result.assetID])
                for tag in result.tags {
                    try insertTag.execute(arguments: [result.assetID, tag.label, tag.confidence])
                }
            }
            // Shared rebuild keeps tag + filename + place words consistent
            // regardless of which pass (geocode/ML/refine) ran last.
            try Self.rebuildSearchLabels(db, assetIDs: results.map(\.assetID))
        }
    }

    // MARK: OCR pass

    public func countPendingOCR() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE kind = 0 AND missing_since IS NULL AND status_ocr = 0") ?? 0
        }
    }

    public func pendingOCRBatch(limit: Int) throws -> [PendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path FROM assets
                WHERE kind = 0 AND missing_since IS NULL AND status_ocr = 0
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { PendingAsset(id: $0["id"], relPath: $0["rel_path"]) }
        }
    }

    /// `text == nil` means "no text found" — still marks the asset done.
    public func storeOCR(_ rows: [(assetID: Int64, text: String?)], failedIDs: [Int64]) throws {
        try pool.write { db in
            let insertText = try db.cachedStatement(sql: "INSERT OR REPLACE INTO ocr (asset_id, text) VALUES (?, ?)")
            let upsertFTS = try db.cachedStatement(sql: "INSERT OR REPLACE INTO ocr_fts (rowid, text) VALUES (?, ?)")
            let markDone = try db.cachedStatement(sql: "UPDATE assets SET status_ocr = 1 WHERE id = ?")
            let markFailed = try db.cachedStatement(sql: "UPDATE assets SET status_ocr = 2 WHERE id = ?")
            for row in rows {
                if let text = row.text {
                    try insertText.execute(arguments: [row.assetID, text])
                    try upsertFTS.execute(arguments: [row.assetID, text])
                }
                try markDone.execute(arguments: [row.assetID])
            }
            for id in failedIDs {
                try markFailed.execute(arguments: [id])
            }
        }
    }

    // MARK: Video pass

    private static let pendingVideoFilter = """
        kind = 1 AND missing_since IS NULL AND status_meta <> 0 AND (
            (?1 AND (status_video = 0 OR (status_video = 1 AND ml_version < ?3)))
            OR (?2 AND status_face = 0)
        )
        """

    public func countPendingVideos(segments: Bool, faces: Bool, mlVersion: Int) throws -> Int {
        try pool.read { db in
            try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM assets WHERE \(Self.pendingVideoFilter)",
                arguments: [segments, faces, mlVersion]
            ) ?? 0
        }
    }

    public func nextPendingVideo(segments: Bool, faces: Bool, mlVersion: Int) throws -> PendingVideo? {
        try pool.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT id, rel_path,
                       ?1 AND (status_video = 0 OR (status_video = 1 AND ml_version < ?3)) AS needs_segments,
                       ?2 AND status_face = 0 AS needs_faces
                FROM assets WHERE \(Self.pendingVideoFilter)
                ORDER BY taken_at DESC LIMIT 1
                """, arguments: [segments, faces, mlVersion])
            return row.map {
                PendingVideo(id: $0["id"], relPath: $0["rel_path"], needsSegments: $0["needs_segments"], needsFaces: $0["needs_faces"])
            }
        }
    }

    /// One transaction per video: a kill mid-video leaves it pending, never half stored.
    public func storeVideo(assetID: Int64, segments: [VideoSegment]?, faces: [VideoFaceRow]?, mlVersion: Int) throws {
        try pool.write { db in
            if let segments {
                try db.execute(sql: "DELETE FROM segments WHERE asset_id = ?", arguments: [assetID])
                for segment in segments {
                    try db.execute(sql: """
                        INSERT INTO segments (asset_id, start, end, clip, tags, text) VALUES (?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            assetID, segment.start, segment.end, EmbeddingMath.float16Data(segment.vector),
                            segment.tags.map(\.label).joined(separator: ","), segment.text,
                        ])
                }

                try db.execute(sql: "DELETE FROM tags WHERE asset_id = ?", arguments: [assetID])
                for tag in VideoSegmenter.videoTags(from: segments) {
                    try db.execute(
                        sql: "INSERT INTO tags (asset_id, label, confidence) VALUES (?, ?, ?)",
                        arguments: [assetID, tag.label, tag.confidence]
                    )
                }

                try db.execute(sql: "DELETE FROM ocr WHERE asset_id = ?", arguments: [assetID])
                try db.execute(sql: "DELETE FROM ocr_fts WHERE rowid = ?", arguments: [assetID])
                let text = segments.compactMap(\.text).joined(separator: " ")
                if !text.isEmpty {
                    try db.execute(sql: "INSERT INTO ocr (asset_id, text) VALUES (?, ?)", arguments: [assetID, text])
                    try db.execute(sql: "INSERT INTO ocr_fts (rowid, text) VALUES (?, ?)", arguments: [assetID, text])
                }
                try db.execute(
                    sql: "UPDATE assets SET status_video = 1, ml_version = ? WHERE id = ?",
                    arguments: [mlVersion, assetID]
                )
                try Self.rebuildSearchLabels(db, assetIDs: [assetID])
            }

            if let faces {
                try db.execute(sql: "DELETE FROM faces WHERE asset_id = ?", arguments: [assetID])
                for face in faces {
                    try db.execute(sql: """
                        INSERT INTO faces (asset_id, x, y, w, h, quality, embedding, time) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                        """, arguments: [
                            assetID, face.rect.origin.x, face.rect.origin.y, face.rect.width, face.rect.height,
                            face.quality, face.embedding, face.time,
                        ])
                }
                try db.execute(sql: "UPDATE assets SET status_face = 1 WHERE id = ?", arguments: [assetID])
            }
        }
    }

    public func markVideoFailed(_ video: PendingVideo) throws {
        try pool.write { db in
            if video.needsSegments {
                try db.execute(sql: "UPDATE assets SET status_video = 2 WHERE id = ?", arguments: [video.id])
            }
            if video.needsFaces {
                try db.execute(sql: "UPDATE assets SET status_face = 2 WHERE id = ?", arguments: [video.id])
            }
        }
    }

    private static let pendingSoundFilter = "kind = 1 AND missing_since IS NULL AND status_sound = 0"

    public func countPendingSounds() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE \(Self.pendingSoundFilter)") ?? 0
        }
    }

    public func pendingSoundBatch(limit: Int) throws -> [PendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path FROM assets WHERE \(Self.pendingSoundFilter)
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { PendingAsset(id: $0["id"], relPath: $0["rel_path"], kind: .video) }
        }
    }

    /// `labels == nil` means the audio could not be read.
    public func storeSounds(assetID: Int64, labels: [String]?) throws {
        try pool.write { db in
            try db.execute(
                sql: "UPDATE assets SET status_sound = ?, sounds = ? WHERE id = ?",
                arguments: [labels == nil ? 2 : 1, labels?.joined(separator: " "), assetID]
            )
            try Self.rebuildSearchLabels(db, assetIDs: [assetID])
        }
    }

    public func segmentRows(afterID: Int64, limit: Int) throws -> [(id: Int64, assetID: Int64, start: Double, clip: Data)] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, asset_id, start, clip FROM segments WHERE id > ? ORDER BY id LIMIT ?
                """, arguments: [afterID, limit])
            return rows.map { (id: $0["id"], assetID: $0["asset_id"], start: $0["start"], clip: $0["clip"]) }
        }
    }

    // MARK: Places

    public func countPendingGeocode() throws -> Int {
        try pool.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE lat IS NOT NULL AND place_id IS NULL AND missing_since IS NULL") ?? 0
        }
    }

    public func pendingGeocodeBatch(limit: Int) throws -> [GeoPendingAsset] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, lat, lon FROM assets
                WHERE lat IS NOT NULL AND place_id IS NULL AND missing_since IS NULL
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { GeoPendingAsset(id: $0["id"], lat: $0["lat"], lon: $0["lon"]) }
        }
    }

    /// Assign offline-geocoded places: one `places` row per ~1km grid cell,
    /// shared by all photos in that cell. Place words join the FTS labels so
    /// "goa" matches photos taken there.
    public func assignPlaces(_ assignments: [(asset: GeoPendingAsset, name: PlaceName)]) throws {
        guard !assignments.isEmpty else { return }
        try pool.write { db in
            let insertPlace = try db.cachedStatement(sql: """
                INSERT OR IGNORE INTO places (grid_key, lat, lon, city, admin, country) VALUES (?, ?, ?, ?, ?, ?)
                """)
            let findPlace = try db.cachedStatement(sql: "SELECT id FROM places WHERE grid_key = ?")
            let updateAsset = try db.cachedStatement(sql: "UPDATE assets SET place_id = ? WHERE id = ?")

            var touchedAssets: [Int64] = []
            for (asset, name) in assignments {
                let gridKey = OfflineGeocoder.gridKey(lat: asset.lat, lon: asset.lon)
                try insertPlace.execute(arguments: [gridKey, asset.lat, asset.lon, name.city, name.admin, name.country])
                findPlace.arguments = [gridKey]
                guard let placeID = try Int64.fetchOne(findPlace) else { continue }
                try updateAsset.execute(arguments: [placeID, asset.id])
                touchedAssets.append(asset.id)
            }
            try Self.rebuildSearchLabels(db, assetIDs: touchedAssets)
        }
    }

    /// Refresh the tags_fts row for these assets: tags + filename words +
    /// place + named people. One shared rebuild keeps every pass consistent.
    static func rebuildSearchLabels(_ db: Database, assetIDs: [Int64]) throws {
        guard !assetIDs.isEmpty else { return }
        let fetch = try db.cachedStatement(sql: """
            SELECT a.file_name, a.sounds,
                   (SELECT group_concat(label, ' ') FROM tags WHERE asset_id = a.id) AS labels,
                   (SELECT group_concat(DISTINCT pe.name) FROM faces f
                      JOIN clusters c ON c.id = f.cluster_id
                      JOIN people pe ON pe.id = c.person_id
                      WHERE f.asset_id = a.id) AS person_names,
                   p.city, p.admin, p.country
            FROM assets a LEFT JOIN places p ON p.id = a.place_id
            WHERE a.id = ?
            """)
        let upsert = try db.cachedStatement(sql: "INSERT OR REPLACE INTO tags_fts (rowid, labels) VALUES (?, ?)")
        for assetID in assetIDs {
            fetch.arguments = [assetID]
            guard let row = try Row.fetchOne(fetch) else { continue }
            let fileName: String = row["file_name"] ?? ""
            let nameWords = fileName.replacingOccurrences(of: "[._\\-]", with: " ", options: .regularExpression)
            let labels: String? = row["labels"]
            let personNames: String? = row["person_names"]
            let parts: [String?] = [labels, row["sounds"], nameWords, personNames?.replacingOccurrences(of: ",", with: " "), row["city"], row["admin"], row["country"]]
            try upsert.execute(arguments: [assetID, parts.compactMap { $0 }.joined(separator: " ")])
        }
    }

    public func placeSummaries(limit: Int = 50) throws -> [PlaceSummary] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.id, p.city, p.admin, p.country, p.source, COUNT(a.id) AS n
                FROM places p JOIN assets a ON a.place_id = p.id AND a.missing_since IS NULL
                GROUP BY p.id HAVING n > 0
                ORDER BY n DESC LIMIT ?
                """, arguments: [limit])
            return rows.map { row in
                let city: String? = row["city"]
                let admin: String? = row["admin"]
                let country: String? = row["country"]
                let name = city ?? admin ?? country ?? "Unknown place"
                let detail = [city == nil ? nil : admin, country].compactMap { $0 }.joined(separator: ", ")
                let source: Int = row["source"]
                return PlaceSummary(id: row["id"], name: name, detail: detail, count: row["n"], refined: source == 1)
            }
        }
    }

    public func stubs(forPlaceID placeID: Int64, limit: Int = 2000) throws -> [AssetStub] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.stubColumns) FROM assets
                WHERE place_id = ? AND missing_since IS NULL
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [placeID, limit])
            return rows.map(Self.stub(from:))
        }
    }

    // MARK: CLGeocoder refinement queue

    /// Most-used unrefined cells first; `refined_at` also marks failed
    /// attempts so one bad cell can't wedge the queue.
    public func placesToRefine(limit: Int) throws -> [(id: Int64, lat: Double, lon: Double)] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT p.id, p.lat, p.lon FROM places p
                WHERE p.source = 0 AND p.refined_at IS NULL
                ORDER BY (SELECT COUNT(*) FROM assets WHERE place_id = p.id) DESC
                LIMIT ?
                """, arguments: [limit])
            return rows.map { ($0["id"], $0["lat"], $0["lon"]) }
        }
    }

    public func applyRefinedPlace(id: Int64, name: PlaceName) throws {
        try pool.write { db in
            try db.execute(sql: """
                UPDATE places SET city = ?, admin = ?, country = ?, source = 1, refined_at = ? WHERE id = ?
                """, arguments: [name.city, name.admin, name.country, Date().timeIntervalSince1970, id])
            let assetIDs = try Int64.fetchAll(db, sql: "SELECT id FROM assets WHERE place_id = ?", arguments: [id])
            try Self.rebuildSearchLabels(db, assetIDs: assetIDs)
        }
    }

    public func markRefineAttempt(id: Int64) throws {
        try pool.write { db in
            try db.execute(sql: "UPDATE places SET refined_at = ? WHERE id = ?", arguments: [Date().timeIntervalSince1970, id])
        }
    }

    // MARK: Inspector

    public func assetDetail(id: Int64) throws -> AssetDetail? {
        try pool.read { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT a.*, p.city, p.admin, p.country,
                       (SELECT text FROM ocr WHERE asset_id = a.id) AS ocr_text
                FROM assets a LEFT JOIN places p ON p.id = a.place_id
                WHERE a.id = ?
                """, arguments: [id]) else { return nil }
            let tagRows = try Row.fetchAll(db, sql: """
                SELECT label, confidence FROM tags WHERE asset_id = ? ORDER BY confidence DESC LIMIT 12
                """, arguments: [id])
            let takenAt: Double? = row["taken_at"]
            let takenSrc: Int = row["taken_src"]
            let place = PlaceName(city: row["city"], admin: row["admin"], country: row["country"]).display
            let aesthetic: Double? = row["aesthetic"]
            let kind: Int = row["kind"]
            return AssetDetail(
                id: id,
                relPath: row["rel_path"],
                fileName: row["file_name"],
                fileSize: row["file_size"],
                takenAt: takenAt.map { Date(timeIntervalSince1970: $0) },
                takenFromExif: takenSrc == 1,
                width: row["width"],
                height: row["height"],
                camera: row["camera"],
                lat: row["lat"],
                lon: row["lon"],
                place: place.isEmpty ? nil : place,
                tags: tagRows.map { TagScore(label: $0["label"], confidence: Float($0["confidence"] as Double)) },
                aesthetic: aesthetic.map { Float($0) },
                ocrText: row["ocr_text"],
                kind: AssetKind(rawValue: kind) ?? .photo,
                duration: row["duration"]
            )
        }
    }

    // MARK: Keyword (FTS) matching & date filtering

    public enum FTSTable: String, Sendable {
        case tags = "tags_fts"
        case ocr = "ocr_fts"
    }

    /// Asset ids matching the query, best first (SQLite bm25: smaller = better).
    /// Joined against live assets so renamed/deleted files' stale FTS rows
    /// never surface.
    public func ftsMatches(in table: FTSTable, query: String, limit: Int = 200) throws -> [Int64] {
        guard let match = Self.ftsQuery(from: query) else { return [] }
        return try pool.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT t.rowid FROM \(table.rawValue) t
                JOIN assets a ON a.id = t.rowid AND a.missing_since IS NULL
                WHERE \(table.rawValue) MATCH ?
                ORDER BY bm25(\(table.rawValue)) LIMIT ?
                """, arguments: [match, limit])
        }
    }

    /// Free text → safe FTS5 query: quoted tokens OR-ed together.
    static func ftsQuery(from text: String) -> String? {
        let tokens = text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { $0.count >= 2 }
        guard !tokens.isEmpty else { return nil }
        return tokens.map { "\"\($0)\"" }.joined(separator: " OR ")
    }

    public func assetIDs(in range: DayRange) throws -> Set<Int64> {
        try pool.read { db in
            let ids = try Int64.fetchAll(db, sql: """
                SELECT id FROM assets
                WHERE kind = 0 AND missing_since IS NULL AND day_key BETWEEN ? AND ?
                """, arguments: [range.start, range.end])
            return Set(ids)
        }
    }

    /// Newest-first browse of a date range (used when a query is dates-only).
    public func assetIDsByDate(in range: DayRange, limit: Int) throws -> [Int64] {
        try pool.read { db in
            try Int64.fetchAll(db, sql: """
                SELECT id FROM assets
                WHERE kind = 0 AND missing_since IS NULL AND day_key BETWEEN ? AND ?
                ORDER BY taken_at DESC LIMIT ?
                """, arguments: [range.start, range.end, limit])
        }
    }

    public func markMLFailed(_ ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            let statement = try db.cachedStatement(sql: "UPDATE assets SET status_ml = 2 WHERE id = ?")
            for id in ids {
                try statement.execute(arguments: [id])
            }
        }
    }

    public func markThumbed(_ ids: [Int64]) throws {
        guard !ids.isEmpty else { return }
        try pool.write { db in
            let statement = try db.cachedStatement(sql: "UPDATE assets SET thumb_state = 1 WHERE id = ?")
            for id in ids {
                try statement.execute(arguments: [id])
            }
        }
    }

    public func embeddingRows(afterAssetID: Int64, limit: Int) throws -> [(assetID: Int64, clip: Data)] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT asset_id, clip FROM embeddings
                WHERE asset_id > ? ORDER BY asset_id LIMIT ?
                """, arguments: [afterAssetID, limit])
            return rows.map { ($0["asset_id"], $0["clip"]) }
        }
    }

    /// Stubs for explicit ids (search results), returned in the order given.
    /// Chunked to stay under SQLite's bound-parameter limit.
    public func stubs(forIDs ids: [Int64]) throws -> [AssetStub] {
        guard !ids.isEmpty else { return [] }
        let fetched: [AssetStub] = try pool.read { db in
            var out: [AssetStub] = []
            out.reserveCapacity(ids.count)
            var index = 0
            while index < ids.count {
                let chunk = Array(ids[index ..< min(index + 900, ids.count)])
                index += chunk.count
                let marks = databaseQuestionMarks(count: chunk.count)
                let rows = try Row.fetchAll(db, sql: """
                    SELECT \(Self.stubColumns) FROM assets
                    WHERE id IN (\(marks)) AND missing_since IS NULL
                    """, arguments: StatementArguments(chunk))
                out.append(contentsOf: rows.map(Self.stub(from:)))
            }
            return out
        }
        let byID = Dictionary(uniqueKeysWithValues: fetched.map { ($0.id, $0) })
        return ids.compactMap { byID[$0] }
    }

    // MARK: Timeline & stats

    static let stubColumns = "id, rel_path, day_key, taken_at, width, height, kind, duration"

    static func stub(from row: Row) -> AssetStub {
        let dayKey: String? = row["day_key"]
        let takenAt: Double? = row["taken_at"]
        let kind: Int = row["kind"]
        return AssetStub(
            id: row["id"],
            relPath: row["rel_path"],
            dayKey: dayKey ?? "0000-00-00",
            takenAt: Date(timeIntervalSince1970: takenAt ?? 0),
            width: row["width"],
            height: row["height"],
            kind: AssetKind(rawValue: kind) ?? .photo,
            duration: row["duration"]
        )
    }

    public func timelineStubs() throws -> [AssetStub] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT \(Self.stubColumns) FROM assets
                WHERE missing_since IS NULL
                ORDER BY day_key ASC, taken_at ASC, id ASC
                """)
            return rows.map(Self.stub(from:))
        }
    }

    // MARK: Cloud sync support

    /// IDs of every asset still on disk (not marked missing) — the set the
    /// sync engine uploads thumbnails for and retires remote strays against.
    public func presentAssetIDs() throws -> Set<Int64> {
        try pool.read { db in
            Set(try Int64.fetchAll(db, sql: "SELECT id FROM assets WHERE missing_since IS NULL"))
        }
    }

    /// Everything the originals mirror needs to know per asset: path parts
    /// for the remote folder tree and size+mtime as the change stamp.
    public func assetSyncCandidates() throws -> [AssetSyncCandidate] {
        try pool.read { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT id, rel_path, dir_path, file_name, kind, file_size, file_mtime
                FROM assets WHERE missing_since IS NULL
                """)
            return rows.map { row in
                AssetSyncCandidate(
                    id: row["id"], relPath: row["rel_path"], dirPath: row["dir_path"],
                    fileName: row["file_name"], kind: AssetKind(rawValue: row["kind"]) ?? .photo,
                    fileSize: row["file_size"], fileMtime: row["file_mtime"]
                )
            }
        }
    }

    /// WAL-safe consistent copy of the whole index database, for uploading
    /// while the indexer may still be writing.
    public func snapshot(to url: URL) throws {
        try? FileManager.default.removeItem(at: url)
        let destination = try DatabaseQueue(path: url.path)
        try pool.backup(to: destination)
        try destination.close()
    }

    public func counts() throws -> LibraryCounts {
        try pool.read { db in
            var c = LibraryCounts()
            c.total = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL") ?? 0
            c.photos = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL AND kind = 0") ?? 0
            c.videos = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL AND kind = 1") ?? 0
            c.metaPending = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL AND kind = 0 AND status_meta = 0") ?? 0
            c.metaDone = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL AND kind = 0 AND status_meta = 1") ?? 0
            c.metaFailed = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NULL AND kind = 0 AND status_meta = 2") ?? 0
            c.missing = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM assets WHERE missing_since IS NOT NULL") ?? 0
            return c
        }
    }
}
