import Foundation
import CryptoKit

/// The snapshot descriptor a library publishes to the cloud, stored as
/// `imageindex/<libraryID>/manifest.json` next to the uploaded `index.db`.
///
/// `dirs` carries the same per-directory merkle fingerprints the local
/// rescan diff uses, and `rootHash` folds them into a single value — so a
/// remote reader can tell whether (and where) the tree changed without
/// downloading anything else. `indexDBHash` pins the exact uploaded
/// database: the browse side re-downloads only when it differs from its
/// cached copy, which also catches ML-only progress (new embeddings, faces)
/// that doesn't move any directory fingerprint.
public struct SyncManifest: Codable, Sendable, Hashable {
    public static let currentVersion = 2
    public static let fileName = "manifest.json"
    public static let indexFileName = "index.db"
    /// Top-level drive folder holding one subfolder per synced library.
    /// Dot-prefixed so the backend's hidden-namespace rule (see
    /// IMAGEINDEX-BACKEND-PLAN.md, W1) keeps it out of web listings.
    public static let remoteRootFolder = ".imageindex"

    public var version: Int
    public var libraryID: String
    public var name: String
    public var rootHash: String
    public var dirs: [String: String]
    public var indexDBHash: String
    public var indexDBSizeBytes: Int
    public var assetCount: Int
    public var generatedAt: Double
    /// Asset ID (decimal string) → remote object ID of its uploaded
    /// thumbnail, so browsers resolve thumbs with one presign call and no
    /// folder listings. Optional for forward compatibility.
    public var thumbs: [String: Int64]?
    /// Asset ID (decimal string) → the mirrored original drive file, when
    /// the library syncs originals (gdrive mode). Browsers download the
    /// full-res file by `id`; `key` is kept for key-addressed endpoints.
    public var originals: [String: RemoteObjectRef]?
    /// Actual (server-normalized) drive folder the originals mirror lives
    /// in, e.g. `testlib` — recorded so readers never re-derive it.
    public var filesFolder: String?

    public var remoteFolder: String { "\(Self.remoteRootFolder)/\(libraryID)" }

    /// Merkle root over the directory fingerprints: hash of the sorted
    /// `path → fingerprint` pairs, so it is stable across walk order.
    public static func rootHash(of dirs: [String: String]) -> String {
        var hasher = SHA256()
        for (path, fingerprint) in dirs.sorted(by: { $0.key < $1.key }) {
            hasher.update(data: Data("\(path)\u{0}\(fingerprint)\n".utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// A drive object reference as stored in the manifest.
public struct RemoteObjectRef: Codable, Sendable, Hashable {
    public var id: Int64
    public var key: String?

    public init(id: Int64, key: String?) {
        self.id = id
        self.key = key
    }
}

/// Local-only ledger of what this library has already pushed, stored at
/// `<root>/.imageindex/cloud-sync.json`. Losing it is safe — the sync
/// engine heals by re-listing the remote folder when the server reports a
/// name collision — it just makes the next sync chattier.
public struct CloudSyncState: Codable, Sendable {
    public struct ThumbRecord: Codable, Sendable, Equatable {
        /// `<byteSize>-<mtime>` of the local file when it was uploaded.
        public var version: String
        public var remoteID: Int64
        public var remoteKey: String?

        public init(version: String, remoteID: Int64, remoteKey: String? = nil) {
            self.version = version
            self.remoteID = remoteID
            self.remoteKey = remoteKey
        }
    }

    public var libraryID: String
    public var libraryName: String
    /// Keyed by decimal asset ID (string keys so it round-trips as a JSON object).
    public var thumbs: [String: ThumbRecord]
    /// Same ledger shape for mirrored originals (gdrive mode).
    public var originals: [String: ThumbRecord]?
    /// Resolved (server-normalized) drive folder holding the originals.
    public var remoteFilesFolder: String?
    public var manifestRemoteID: Int64?
    public var indexDBRemoteID: Int64?
    public var lastIndexDBHash: String?
    /// Set once everything this ledger points at was uploaded encrypted.
    public var remoteEncrypted: Bool?

    public static let fileName = "cloud-sync.json"

    public init(libraryID: String, libraryName: String) {
        self.libraryID = libraryID
        self.libraryName = libraryName
        self.thumbs = [:]
        self.remoteEncrypted = true
    }

    /// Forget everything we believe about the remote (it was wiped or
    /// belongs to another server) while keeping the library identity.
    public mutating func resetRemoteKnowledge() {
        thumbs = [:]
        originals = nil
        remoteFilesFolder = nil
        manifestRemoteID = nil
        indexDBRemoteID = nil
        lastIndexDBHash = nil
    }

    /// Fresh state gets a folder-name-safe library ID: the backend
    /// lowercases folder names and rewrites spaces/hyphens, so a plain
    /// hyphenless UUID survives normalization untouched.
    public static func loadOrCreate(indexDirectory: URL, libraryName: String) -> CloudSyncState {
        if let existing = load(indexDirectory: indexDirectory) { return existing }
        let id = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return CloudSyncState(libraryID: id, libraryName: libraryName)
    }

    /// A ledger from before encryption: its remote copy is plaintext.
    public static func hasUnencryptedCopy(indexDirectory: URL) -> Bool {
        load(indexDirectory: indexDirectory).map { $0.remoteEncrypted != true } ?? false
    }

    public static func load(indexDirectory: URL) -> CloudSyncState? {
        let url = indexDirectory.appending(path: fileName)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CloudSyncState.self, from: data)
    }

    public func save(indexDirectory: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        try data.write(to: indexDirectory.appending(path: Self.fileName), options: .atomic)
    }
}
