import Foundation
import CoreGraphics

public enum AssetKind: Int, Sendable {
    case photo = 0
    case video = 1
}

/// A file found by the discover pass, before any metadata has been read.
public struct DiscoveredFile: Sendable {
    public var relPath: String
    public var dirPath: String
    public var fileName: String
    public var ext: String
    public var kind: AssetKind
    public var fileSize: Int64
    public var mtime: Date

    public init(relPath: String, dirPath: String, fileName: String, ext: String, kind: AssetKind, fileSize: Int64, mtime: Date) {
        self.relPath = relPath
        self.dirPath = dirPath
        self.fileName = fileName
        self.ext = ext
        self.kind = kind
        self.fileSize = fileSize
        self.mtime = mtime
    }
}

/// The lightweight per-asset record the timeline UI works with.
/// One asset as the cloud originals mirror sees it.
public struct AssetSyncCandidate: Sendable, Hashable {
    public let id: Int64
    public let relPath: String
    public let dirPath: String
    public let fileName: String
    public let kind: AssetKind
    public let fileSize: Int64
    public let fileMtime: Double

    /// Change stamp matching the scanner's own change detection.
    public var version: String { "\(fileSize)-\(Int(fileMtime))" }

    public init(id: Int64, relPath: String, dirPath: String, fileName: String, kind: AssetKind, fileSize: Int64, fileMtime: Double) {
        self.id = id
        self.relPath = relPath
        self.dirPath = dirPath
        self.fileName = fileName
        self.kind = kind
        self.fileSize = fileSize
        self.fileMtime = fileMtime
    }
}

public struct AssetStub: Identifiable, Hashable, Sendable {
    public let id: Int64
    public let relPath: String
    public let dayKey: String
    public let takenAt: Date
    public let width: Int?
    public let height: Int?
    public let kind: AssetKind
    public let duration: Double?

    public init(id: Int64, relPath: String, dayKey: String, takenAt: Date, width: Int?, height: Int?, kind: AssetKind = .photo, duration: Double? = nil) {
        self.id = id
        self.relPath = relPath
        self.dayKey = dayKey
        self.takenAt = takenAt
        self.width = width
        self.height = height
        self.kind = kind
        self.duration = duration
    }
}

/// An asset whose current pipeline pass is still pending.
public struct PendingAsset: Sendable {
    public let id: Int64
    public let relPath: String
    public let kind: AssetKind

    public init(id: Int64, relPath: String, kind: AssetKind = .photo) {
        self.id = id
        self.relPath = relPath
        self.kind = kind
    }
}

/// Result of reading one file's EXIF/header metadata.
public struct MetadataUpdate: Sendable {
    public let assetID: Int64
    public var width: Int?
    public var height: Int?
    public var takenAt: Date?
    public var tzOffsetMinutes: Int?
    public var dayKey: String?
    public var lat: Double?
    public var lon: Double?
    public var camera: String?
    /// Cheap content identity (size + head/tail bytes) for move/rename/copy
    /// dedup — matching files adopt already-computed ML work.
    public var contentHash: String?
    public var duration: Double?
    public var failed: Bool = false

    public init(assetID: Int64) {
        self.assetID = assetID
    }
}

public struct ClusterSummary: Sendable, Identifiable, Equatable {
    public let id: Int64           // cluster id
    public let personName: String?
    public let faceCount: Int
    public let photoCount: Int
    public let coverAssetID: Int64
    public let coverRelPath: String
    /// Cover face rect, normalized, top-left origin.
    public let coverRect: CGRect
    /// Seconds into the video when the cover face comes from one.
    public let coverTime: Double?
}

public struct UnassignedFace: Sendable {
    public let id: Int64
    public let embedding: Data
    public let quality: Float
}

/// Everything the unified ML pass produced for one photo.
public struct MLResult: Sendable {
    public let assetID: Int64
    public var clip: Data?
    public var tags: [TagScore] = []
    public var aesthetic: Float?
    public var isUtility: Bool = false
    public var mayHaveText: Bool = true

    public init(assetID: Int64) {
        self.assetID = assetID
    }
}

/// Inclusive day-key range ("YYYY-MM-DD"), used for date-filtered search.
public struct DayRange: Sendable, Equatable, Codable {
    public let start: String
    public let end: String

    public init(start: String, end: String) {
        self.start = start
        self.end = end
    }
}

public struct PlaceSummary: Sendable, Identifiable, Equatable {
    public let id: Int64
    public let name: String
    public let detail: String
    public let count: Int
    public let refined: Bool
}

/// Full per-photo record backing the info inspector.
public struct AssetDetail: Sendable, Equatable {
    public let id: Int64
    public let relPath: String
    public let fileName: String
    public let fileSize: Int64
    public let takenAt: Date?
    public let takenFromExif: Bool
    public let width: Int?
    public let height: Int?
    public let camera: String?
    public let lat: Double?
    public let lon: Double?
    public let place: String?
    public let tags: [TagScore]
    public let aesthetic: Float?
    public let ocrText: String?
    public let kind: AssetKind
    public let duration: Double?
}

public struct PendingVideo: Sendable {
    public let id: Int64
    public let relPath: String
    public let needsSegments: Bool
    public let needsFaces: Bool
}

public struct VideoFaceRow: Sendable {
    public let rect: CGRect
    public let quality: Float
    public let embedding: Data
    public let time: Double
}

public struct GeoPendingAsset: Sendable {
    public let id: Int64
    public let lat: Double
    public let lon: Double
}

public struct LibraryCounts: Sendable, Equatable {
    public var total: Int = 0
    public var photos: Int = 0
    public var videos: Int = 0
    public var metaPending: Int = 0
    public var metaDone: Int = 0
    public var metaFailed: Int = 0
    public var missing: Int = 0

    public init() {}
}
