import Foundation

/// Wire types for the r2-drive-backend API (Hono + better-auth + R2).
///
/// Size units are a backend quirk worth keeping straight: requests that
/// *describe* an upload (`upload-url`, file commit) take **bytes**, while
/// everything the server *stores and returns* (`RemoteFile.size`, the user's
/// quota fields) is **KB** (`ceil(bytes/1024)`).

public struct CloudUser: Codable, Sendable, Hashable {
    public var id: String
    public var email: String
    public var name: String
    public var emailVerified: Bool?
    /// KB. Only present on session responses (customSession plugin).
    public var storageAllocated: Int?
    /// KB. Only present on session responses.
    public var storageUsed: Int?
}

/// One row of the backend's `objects` table: a file or a folder.
/// Folders have `contentType == "folder"` and no R2 object behind them.
public struct RemoteFile: Codable, Sendable, Identifiable, Hashable {
    public var id: Int64
    public var name: String
    public var path: String
    public var parentPath: String?
    /// R2 object key (nil for folders).
    public var key: String?
    /// KB, not bytes.
    public var size: Int
    /// R2 key of the source image when the backend auto-tagged a thumbnail.
    public var thumbnail: String?
    public var contentType: String
    /// 1 when the stored bytes and name are encrypted.
    public var enc: Int?

    public var isFolder: Bool { contentType == "folder" }
}

public struct FileListing: Codable, Sendable {
    public var currentPath: String
    public var parentPath: String?
    public var items: [RemoteFile]
}

/// Presigned PUT ticket from `POST /api/files/upload-url`. The upload isn't
/// visible to anyone until committed with `POST /api/files`.
public struct UploadTicket: Codable, Sendable {
    public var url: String
    public var key: String
    public var thumbnailUrl: String?
}

/// Reply from `POST /api/files/multipart`. The server picks the part size;
/// every part is exactly `partSize` bytes except the last.
public struct MultipartTicket: Codable, Sendable {
    public var key: String
    public var partSize: Int
    public var partCount: Int
    public var thumbnailUrl: String?
}

public struct UploadedPart: Codable, Sendable, Hashable {
    public var partNumber: Int
    public var etag: String
}

public enum CloudError: Error, LocalizedError, Sendable, Equatable {
    case http(status: Int, message: String)
    case notSignedIn
    case locked
    case unencrypted
    case unencryptedCopy
    case reservedName(String)
    case fileChanged(String)
    case invalidResponse(String)

    public var errorDescription: String? {
        switch self {
        case .http(let status, let message): "\(message) (HTTP \(status))"
        case .notSignedIn: "Not signed in."
        case .locked: "Cloud files are encrypted and this Mac doesn't have your key yet. Enter your recovery key in the Cloud pane on the Welcome screen or in Settings."
        case .unencrypted: "This library was synced before encryption. Sync it again from its Mac."
        case .unencryptedCopy: "This library was uploaded without encryption. Use Sync to Cloud and confirm replacing the unencrypted copy."
        case .reservedName(let name): "“\(name)” is reserved for the app's own cloud data. Rename the folder to sync it."
        case .fileChanged(let name): "“\(name)” changed while it was uploading. Sync again to upload the new version."
        case .invalidResponse(let what): "Unexpected server response: \(what)"
        }
    }

    /// The backend rejects a second object with the same name in a folder —
    /// the signal that a replace needs a delete first.
    public var isAlreadyExists: Bool {
        if case .http(_, let message) = self {
            return message.localizedCaseInsensitiveContains("already exists")
        }
        return false
    }

    public var isNotFound: Bool {
        if case .http(let status, _) = self { return status == 404 }
        return false
    }
}
