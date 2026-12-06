import Foundation
import GRDB

enum Schema {
    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()

        migrator.registerMigration("v1") { db in
            try db.execute(sql: """
                CREATE TABLE roots (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    path_hint TEXT NOT NULL,
                    bookmark BLOB,
                    scan_gen INTEGER NOT NULL DEFAULT 0,
                    created_at REAL NOT NULL,
                    last_scan_at REAL
                );

                CREATE TABLE assets (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    root_id INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
                    rel_path TEXT NOT NULL,
                    file_name TEXT NOT NULL,
                    ext TEXT NOT NULL DEFAULT '',
                    kind INTEGER NOT NULL DEFAULT 0,
                    file_size INTEGER NOT NULL DEFAULT 0,
                    file_mtime REAL NOT NULL DEFAULT 0,
                    width INTEGER,
                    height INTEGER,
                    taken_at REAL,
                    taken_src INTEGER NOT NULL DEFAULT 0,
                    tz_offset_min INTEGER,
                    day_key TEXT,
                    lat REAL,
                    lon REAL,
                    place_id INTEGER,
                    camera TEXT,
                    aesthetic REAL,
                    is_screenshot INTEGER NOT NULL DEFAULT 0,
                    status_meta INTEGER NOT NULL DEFAULT 0,
                    status_ml INTEGER NOT NULL DEFAULT 0,
                    status_face INTEGER NOT NULL DEFAULT 0,
                    ml_version INTEGER NOT NULL DEFAULT 0,
                    thumb_state INTEGER NOT NULL DEFAULT 0,
                    last_seen_gen INTEGER NOT NULL DEFAULT 0,
                    missing_since REAL,
                    UNIQUE (root_id, rel_path)
                );

                CREATE INDEX idx_assets_timeline ON assets (kind, day_key, taken_at, id) WHERE missing_since IS NULL;
                CREATE INDEX idx_assets_meta_pending ON assets (status_meta) WHERE status_meta = 0;
                CREATE INDEX idx_assets_taken ON assets (taken_at);
                """)
        }

        migrator.registerMigration("v2") { db in
            try db.execute(sql: """
                CREATE TABLE embeddings (
                    asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
                    clip BLOB NOT NULL
                );

                CREATE INDEX idx_assets_ml_pending ON assets (status_ml) WHERE status_ml = 0;
                """)
        }

        migrator.registerMigration("v3") { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN status_ocr INTEGER NOT NULL DEFAULT 0;
                CREATE INDEX idx_assets_ocr_pending ON assets (status_ocr) WHERE status_ocr = 0;

                CREATE TABLE tags (
                    asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                    label TEXT NOT NULL,
                    confidence REAL NOT NULL,
                    PRIMARY KEY (asset_id, label)
                ) WITHOUT ROWID;

                CREATE TABLE ocr (
                    asset_id INTEGER PRIMARY KEY REFERENCES assets(id) ON DELETE CASCADE,
                    text TEXT NOT NULL
                );

                -- FTS mirrors keyed by asset id (rowid == asset_id, one row per asset).
                CREATE VIRTUAL TABLE tags_fts USING fts5(labels);
                CREATE VIRTUAL TABLE ocr_fts USING fts5(text);
                """)
        }

        migrator.registerMigration("v4") { db in
            try db.execute(sql: """
                CREATE TABLE places (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    grid_key TEXT NOT NULL UNIQUE,
                    lat REAL NOT NULL,
                    lon REAL NOT NULL,
                    city TEXT,
                    admin TEXT,
                    country TEXT,
                    source INTEGER NOT NULL DEFAULT 0,
                    refined_at REAL
                );

                CREATE INDEX idx_assets_place ON assets (place_id);
                CREATE INDEX idx_assets_geo_pending ON assets (id) WHERE lat IS NOT NULL AND place_id IS NULL;
                """)
        }

        // Migrations only ever append — existing libraries have v1…v4 applied.

        migrator.registerMigration("v5") { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN dir_path TEXT NOT NULL DEFAULT '';
                ALTER TABLE assets ADD COLUMN content_hash TEXT;
                CREATE INDEX idx_assets_dir ON assets (dir_path);
                CREATE INDEX idx_assets_hash ON assets (content_hash) WHERE content_hash IS NOT NULL;

                -- Merkle-style per-directory fingerprints: hash of direct
                -- children (file name|size|mtime + subdir names). The open-time
                -- walk compares these and touches only mismatched nodes.
                CREATE TABLE dirs (
                    root_id INTEGER NOT NULL REFERENCES roots(id) ON DELETE CASCADE,
                    rel_path TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    last_seen_gen INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY (root_id, rel_path)
                ) WITHOUT ROWID;
                """)
            // Backfill parent-directory paths for existing rows.
            let rows = try Row.fetchAll(db, sql: "SELECT id, rel_path FROM assets")
            let update = try db.cachedStatement(sql: "UPDATE assets SET dir_path = ? WHERE id = ?")
            for row in rows {
                let rel: String = row["rel_path"]
                let dir = rel.contains("/") ? String(rel[..<rel.lastIndex(of: "/")!]) : ""
                let id: Int64 = row["id"]
                try update.execute(arguments: [dir, id])
            }
        }

        migrator.registerMigration("v6") { db in
            try db.execute(sql: """
                CREATE TABLE people (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    name TEXT NOT NULL
                );

                CREATE TABLE clusters (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    centroid BLOB NOT NULL,
                    size INTEGER NOT NULL DEFAULT 0,
                    person_id INTEGER REFERENCES people(id),
                    cover_face_id INTEGER
                );

                CREATE TABLE faces (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                    x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL,
                    quality REAL NOT NULL DEFAULT 0,
                    embedding BLOB NOT NULL,
                    cluster_id INTEGER REFERENCES clusters(id)
                );

                CREATE INDEX idx_faces_asset ON faces (asset_id);
                CREATE INDEX idx_faces_cluster ON faces (cluster_id);
                CREATE INDEX idx_faces_unassigned ON faces (cluster_id) WHERE cluster_id IS NULL;
                CREATE INDEX idx_assets_face_pending ON assets (status_face) WHERE status_face = 0;
                """)
        }

        migrator.registerMigration("v7") { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN duration REAL;
                """)
        }

        migrator.registerMigration("v-ocr-accurate") { db in
            try db.execute(sql: "UPDATE assets SET status_ocr = 0 WHERE kind = 0")
        }

        migrator.registerMigration("v-video-segments") { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN status_video INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE faces ADD COLUMN time REAL;

                CREATE TABLE segments (
                    id INTEGER PRIMARY KEY AUTOINCREMENT,
                    asset_id INTEGER NOT NULL REFERENCES assets(id) ON DELETE CASCADE,
                    start REAL NOT NULL,
                    end REAL NOT NULL,
                    clip BLOB NOT NULL,
                    tags TEXT NOT NULL DEFAULT '',
                    text TEXT
                );

                CREATE INDEX idx_segments_asset ON segments (asset_id);
                """)
        }

        migrator.registerMigration("v-faces-sface") { db in
            try db.execute(sql: """
                CREATE TABLE named_faces (
                    asset_id INTEGER NOT NULL,
                    x REAL NOT NULL, y REAL NOT NULL, w REAL NOT NULL, h REAL NOT NULL,
                    person_id INTEGER NOT NULL REFERENCES people(id)
                );

                INSERT INTO named_faces (asset_id, x, y, w, h, person_id)
                SELECT f.asset_id, f.x, f.y, f.w, f.h, c.person_id
                FROM faces f JOIN clusters c ON c.id = f.cluster_id
                WHERE c.person_id IS NOT NULL;

                DELETE FROM faces;
                DELETE FROM clusters;
                UPDATE assets SET status_face = 0;
                """)
        }

        migrator.registerMigration("v-video-sounds") { db in
            try db.execute(sql: """
                ALTER TABLE assets ADD COLUMN status_sound INTEGER NOT NULL DEFAULT 0;
                ALTER TABLE assets ADD COLUMN sounds TEXT;
                """)
        }

        return migrator
    }
}
